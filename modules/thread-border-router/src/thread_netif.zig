const ot_call = @import("ot_call.zig").call;
const std = @import("std");
const Address = @import("routes.zig").Address;
const Router = @import("root.zig").BorderRouter;
const lw = @import("lw.zig");
const c = lw.api;
const openthread = @import("openthread");
const ot = openthread.c;
const packet = @import("packet.zig");

pub fn init(netif: [*c]c.netif) callconv(.c) c.err_t {
    netif.*.name = .{ 't', 'h' };
    netif.*.mtu = packet.mtu;
    netif.*.flags = c.NETIF_FLAG_MLD6;
    netif.*.output_ip6 = output;
    return c.ERR_OK;
}

pub fn output(netif: [*c]c.netif, p: [*c]c.pbuf, _: [*c]const c.ip6_addr_t) callconv(.c) c.err_t {
    const router: *Router = @ptrCast(@alignCast(netif.*.state));
    // OpenThread owns link-layer multicast membership. lwIP's MLD reports
    // for the mirrored memberships stay on this side of the adapter.
    const protocol = c.pbuf_try_get_at(p, 6);
    if (protocol == 0 and c.pbuf_try_get_at(p, 40) == 58) {
        const kind = c.pbuf_try_get_at(p, 48);
        if (kind >= 130 and kind <= 132) {
            router.drops.filtered +%= 1;
            return c.ERR_OK;
        }
    }
    return if (router.enqueue(p, .mesh)) c.ERR_OK else c.ERR_MEM;
}

// On early failure only inspect the destination discriminator, outside lwIP.
fn multicast_message(msg: *ot.otMessage) bool {
    var first: u8 = 0;
    return openthread.multicast_forwarding and ot_call(ot.otMessageRead, .{ msg, 24, &first, 1 }) == 1 and first == 255;
}
pub fn receive(message: ?*ot.otMessage, context: ?*anyopaque) callconv(.c) void {
    const router: *Router = @ptrCast(@alignCast(context.?));
    const msg = message.?;
    defer ot_call(ot.otMessageFree, .{msg});
    const length = ot_call(ot.otMessageGetLength, .{msg});
    if (length > packet.mtu) {
        const group = multicast_message(msg);
        router.lock_core();
        defer router.unlock_core();
        if (openthread.multicast_forwarding and group) router.services.multicast.outbound.counts.filter +%= 1;
        router.drops.invalid +%= 1;
        return;
    }
    router.lock_core();
    const p = c.pbuf_alloc(c.PBUF_LINK, length, c.PBUF_POOL);
    if (p == null) {
        router.drops.no_buffer +%= 1;
        router.unlock_core();
        if (openthread.multicast_forwarding and multicast_message(msg)) {
            router.lock_core();
            router.services.multicast.outbound.counts.buffer +%= 1;
            router.unlock_core();
        }
        return;
    }
    router.unlock_core();

    // The chain is private until ip6_input. Never call OpenThread under the core lock.
    var offset: u16 = 0;
    var part = p;
    while (part != null) : (part = part.*.next) {
        if (ot_call(ot.otMessageRead, .{ msg, offset, part.*.payload, part.*.len }) != part.*.len) break;
        offset += part.*.len;
    }
    const short_group = openthread.multicast_forwarding and offset != length and multicast_message(msg);
    const active = openthread.multicast_forwarding and @import("multicast.zig").primary(router);
    router.lock_core();
    defer router.unlock_core();
    if (offset != length) {
        if (openthread.multicast_forwarding and short_group) router.services.multicast.outbound.counts.buffer +%= 1;
        _ = c.pbuf_free(p);
        router.drops.invalid +%= 1;
        return;
    }
    if (openthread.multicast_forwarding) {
        if (!active) router.services.multicast.open = false;
        @import("multicast.zig").forward(router, p, false);
    }
    _ = c.ip6_input(p, &router.thread);
}

pub fn address_changed(info: *const openthread.abi.Ip6AddressInfo, added: bool, context: ?*anyopaque) callconv(.c) void {
    const router: *Router = @ptrCast(@alignCast(context.?));
    const bytes = info.mAddress.?.mFields.m8;
    if (bytes[0] == 0xff) {
        router.groups_due = true;
        return;
    }
    if (!added) {
        router.addresses_due = true;
        return;
    }
    router.lock_core();
    defer router.unlock_core();
    const ip = lw.address(bytes, &router.thread);
    var slot: i8 = -1;
    if (c.netif_add_ip6_address(&router.thread, &ip, &slot) != c.ERR_OK) {
        router.addresses_due = true;
        return;
    }
    lw.set_static_lifetimes(&router.thread, @intCast(slot));
    c.netif_ip6_addr_set_state(&router.thread, slot, if (info.flags.preferred) c.IP6_ADDR_PREFERRED else c.IP6_ADDR_DEPRECATED);
}

pub fn sync_addresses(router: *Router) void {
    const addresses = ot_call(openthread.abi.otIp6GetUnicastAddresses, .{router.instance});
    router.lock_core();
    defer router.unlock_core();
    router.addresses_due = false;
    for (&router.thread.ip6_addr, router.thread.ip6_addr_state, 0..) |*slot, state, index| {
        if (!lw.valid(state)) continue;
        const current = lw.bytes(lw.ip6(slot));
        var next = addresses;
        while (next) |address| : (next = address.mNext) {
            if (std.mem.eql(u8, &current, &address.mAddress.mFields.m8)) break;
        } else lw.invalidate_address(&router.thread, index);
    }
    var next = addresses;
    while (next) |address| : (next = address.mNext) {
        const ip = lw.address(address.mAddress.mFields.m8, &router.thread);
        if (c.netif_get_ip6_addr_match(&router.thread, &ip) >= 0) continue;
        var index: i8 = -1;
        if (c.netif_add_ip6_address(&router.thread, &ip, &index) != c.ERR_OK) {
            router.drops.address +%= 1;
            router.addresses_due = true;
        } else {
            lw.set_static_lifetimes(&router.thread, @intCast(index));
            c.netif_ip6_addr_set_state(&router.thread, index, if (address.flags.preferred) c.IP6_ADDR_PREFERRED else c.IP6_ADDR_DEPRECATED);
        }
    }
}

pub fn send_to_mesh(router: *Router, bytes: []const u8) bool {
    return send(router, bytes, false) == .sent;
}
pub fn send(router: *Router, bytes: []const u8, comptime wide: bool) enum { sent, no_buffer, failed } {
    var info: ot.otBufferInfo = undefined;
    ot_call(ot.otMessageGetBufferInfo, .{ router.instance, &info });
    // One head for metadata, then 128 bytes less the link pointer per
    // continuation. Keep a full mDNS pass free (kPassBuffers in mdns.cpp).
    const data_bytes = 128 - @sizeOf(usize);
    const packet_buffers = 1 + (bytes.len + data_bytes - 1) / data_bytes;
    if (info.mFreeBuffers < 64 + (if (wide) 3 * packet_buffers + 3 else packet_buffers)) return .no_buffer;
    const message = ot_call(ot.otIp6NewMessageFromBuffer, .{ router.instance, bytes.ptr, @as(u16, @intCast(bytes.len)), null }) orelse return .no_buffer;
    // The C API takes ownership even when it returns an error.
    return if (ot_call(ot.otIp6Send, .{ router.instance, message }) == ot.OT_ERROR_NONE) .sent else .failed;
}

pub fn sync_groups(router: *Router) void {
    var desired: [router.groups.len]?Address = @splat(null);
    var count: usize = 0;
    var group = ot_call(ot.otIp6GetMulticastAddresses, .{router.instance});
    while (group != null and count < desired.len) : (group = group.*.mNext) {
        const address = group.*.mAddress.mFields.m8;
        desired[count] = address;
        count += 1;
    }

    router.lock_core();
    defer router.unlock_core();
    for (&router.groups) |*stored| {
        const address = stored.* orelse continue;
        if (contains(&desired, address)) continue;
        leave(router, address);
        stored.* = null;
    }
    for (desired[0..count]) |value| {
        const address = value.?;
        if (contains(&router.groups, address)) continue;
        const ip = lw.address(address, &router.thread);
        if (lw.mld6_joingroup_netif(&router.thread, &ip) != c.ERR_OK) {
            router.drops.address +%= 1;
            router.groups_due = true;
            continue;
        }
        for (&router.groups) |*stored| {
            if (stored.* == null) {
                stored.* = address;
                break;
            }
        }
    }
}

fn contains(list: []const ?Address, address: Address) bool {
    for (list) |candidate| {
        if (candidate) |ip| {
            if (std.mem.eql(u8, &ip, &address)) return true;
        }
    }
    return false;
}

fn leave(router: *Router, address: Address) void {
    const ip = lw.address(address, &router.thread);
    if (lw.mld6_leavegroup_netif(&router.thread, &ip) != c.ERR_OK)
        std.log.err("leave Thread multicast group failed", .{});
}

pub fn clear_groups(router: *Router) void {
    router.lock_core();
    defer router.unlock_core();
    for (&router.groups) |*stored| {
        if (stored.*) |address| leave(router, address);
        stored.* = null;
    }
}

// Hooks run with the lwIP core locked. The netif list owns the association.
pub fn router_for(backbone: ?*c.netif) ?*Router {
    var cursor = c.netif_list;
    while (cursor != null) : (cursor = cursor.*.next) {
        if (cursor.*.output_ip6 == output) {
            const self: *Router = @ptrCast(@alignCast(cursor.*.state));
            if (backbone == null or backbone == self.backbone) return self;
        }
    }
    return null;
}
