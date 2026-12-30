const std = @import("std");
const openthread = @import("openthread");
const ot = openthread.c;
const Router = @import("root.zig").BorderRouter;
const lw = @import("lw.zig");
const c = lw.api;
const packet = @import("packet.zig");
const routes = @import("routes.zig");
const thread_netif = @import("thread_netif.zig");

pub const all_routers: routes.Address = .{ 0xff, 2 } ++ @as([13]u8, @splat(0)) ++ .{2};
const icmp6 = 58;
// A full IPv6 Neighbor Discovery message on a standard Ethernet link.
pub const max_payload = 1500 - packet.header_length;

pub fn setup(router: *Router) bool {
    const pcb = c.raw_new_ip_type(c.IPADDR_TYPE_V6, icmp6);
    if (pcb == null) return false;
    c.raw_bind_netif(pcb, router.backbone);
    pcb.*.ttl = 255;
    if (@hasField(c.raw_pcb, "mcast_ttl")) pcb.*.mcast_ttl = 255;
    c.raw_recv(pcb, receive, router);
    router.raw = pcb;
    return true;
}

fn receive(context: ?*anyopaque, _: [*c]c.raw_pcb, p: [*c]c.pbuf, _: [*c]const c.ip_addr_t) callconv(.c) u8 {
    const router: *Router = @ptrCast(@alignCast(context.?));
    var header_bytes: [packet.header_length]u8 = undefined;
    if (c.pbuf_copy_partial(p, &header_bytes, header_bytes.len, 0) != header_bytes.len) return 0;
    const hdr = packet.Header.parse(&header_bytes) orelse return 0;
    const offset = c.ip_data.current_ip_header_tot_len;
    if (offset > p.*.tot_len) return 0;
    const len = p.*.tot_len - offset;
    const kind = c.pbuf_try_get_at(p, offset);
    if (kind != 133 and kind != 134 and kind != 136) return 0;
    var group = all_routers;
    if (kind != 133) group[15] = 1;
    if (!std.mem.eql(u8, &hdr.destination, &group) and !lw.has_address(router.backbone, hdr.destination)) {
        router.drops.invalid +%= 1;
        return 0;
    }
    if (hdr.hop_limit != 255 or !packet.link_local(hdr.source) or len < 8 or len > max_payload) {
        router.drops.invalid +%= 1;
        return 0;
    }
    // Skip extension headers without moving lwIP's own payload pointer.
    // Validate even when the inbox is full so invalid drops stay distinct.
    var skip: u16 = undefined;
    const first = c.pbuf_skip(p, offset, &skip);
    if (first == null) {
        router.drops.invalid +%= 1;
        return 0;
    }
    var payload = first.*;
    if (c.pbuf_remove_header(&payload, skip) != 0) {
        router.drops.invalid +%= 1;
        return 0;
    }
    const source = lw.address(hdr.source, router.backbone);
    const destination = lw.address(hdr.destination, router.backbone);
    if (ip6_chksum_pseudo(&payload, icmp6, len, &source, &destination) != 0) {
        router.drops.invalid +%= 1;
        return 0;
    }
    _ = router.enqueue(&payload, .{ .nd = .{ .source = hdr.source, .epoch = router.backbone_record.epoch } });
    return 0;
}

fn sum_bytes(bytes: []const u8) u32 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 2) sum += std.mem.readInt(u16, bytes[i..][0..2], .big);
    if (i < bytes.len) sum += @as(u32, bytes[i]) << 8;
    return sum;
}

pub fn checksum(source: routes.Address, dest: routes.Address, data: []const u8) u16 {
    return transport_checksum(source, dest, data, icmp6);
}

pub fn transport_checksum(source: routes.Address, dest: routes.Address, data: []const u8, protocol: u8) u16 {
    var sum = sum_bytes(&source) + sum_bytes(&dest) + sum_bytes(data) + @as(u32, @intCast(data.len)) + protocol;
    while (sum >> 16 != 0) sum = (sum & 0xffff) + (sum >> 16);
    return ~@as(u16, @truncate(sum));
}

pub fn lookup_context(instance: ?*ot.otInstance, index: u32) ?*Router {
    const raw = @import("ot_call.zig").call(openthread.border_router_context, .{instance.?}).* orelse return null;
    const router: *Router = @ptrCast(@alignCast(raw));
    return if (index == router.index) router else null;
}

pub export fn otPlatInfraIfHasAddress(instance: ?*ot.otInstance, index: u32, ip: [*c]const ot.otIp6Address) bool {
    const router = lookup_context(instance, index) orelse return false;
    router.lock_core();
    defer router.unlock_core();
    return lw.has_address(router.backbone, ip.*.mFields.m8);
}

pub export fn otPlatGetInfraIfLinkLayerAddress(instance: ?*ot.otInstance, index: u32, address: [*c]ot.otPlatInfraIfLinkLayerAddress) ot.otError {
    const router = lookup_context(instance, index) orelse return ot.OT_ERROR_FAILED;
    router.lock_core();
    defer router.unlock_core();
    const len = router.backbone.hwaddr_len;
    if (len == 0 or len > address.*.mAddress.len) return ot.OT_ERROR_FAILED;
    @memcpy(address.*.mAddress[0..len], router.backbone.hwaddr[0..len]);
    address.*.mLength = len;
    return ot.OT_ERROR_NONE;
}

pub export fn otPlatInfraIfSendIcmp6Nd(instance: ?*ot.otInstance, index: u32, destination: [*c]const ot.otIp6Address, data: [*c]const u8, len: u16) ot.otError {
    const router = lookup_context(instance, index) orelse return ot.OT_ERROR_FAILED;
    router.lock_core();
    defer router.unlock_core();
    const destination_bytes = destination.*.mFields.m8;
    const valid = len >= 8 and len <= max_payload;
    const result = if (valid) transmit_locked(router, destination_bytes, data[0..len]) else ot.OT_ERROR_FAILED;
    const sent = result == ot.OT_ERROR_NONE;
    if (valid and router.phase == .stopping and data[0] == 134 and
        router.withdrawal_allowed_locked() and router.scratch == .idle)
    {
        const now_ms = router.hooks.now_ms(router.hooks.context);
        router.scratch = .{ .withdrawal = .{
            .destination = destination_bytes,
            .length = len,
            .bytes = undefined,
            .left = if (sent) Advertisement.copies - 1 else Advertisement.copies,
            .due_ms = if (sent) now_ms +| Advertisement.interval_ms else now_ms,
        } };
        @memcpy(router.scratch.withdrawal.bytes[0..len], data[0..len]);
    } else if (!sent) {
        router.drops.nd_send +%= 1;
    }
    if (sent) {
        // Hosts that hear a new prefix may use it at once.
        router.route_due = true;
    }
    return result;
}

/// The last router advertisement. The LAN may lose a multicast frame unnoticed, so it goes out more than once.
pub const Advertisement = struct {
    /// RFC 4861 section 10: MAX_FINAL_RTR_ADVERTISEMENTS and MIN_DELAY_BETWEEN_RAS.
    const copies = 3;
    pub const interval_ms = 3000;

    destination: routes.Address,
    length: u16,
    bytes: [max_payload]u8,
    left: u8,
    due_ms: u64,

    pub fn started(self: *const Advertisement) bool {
        return self.left < copies;
    }
};

pub fn transmit(router: *Router, destination: routes.Address, data: []const u8) ot.otError {
    router.lock_core();
    defer router.unlock_core();
    return transmit_locked(router, destination, data);
}

pub fn transmit_locked(router: *Router, destination: routes.Address, data: []const u8) ot.otError {
    if (router.seen_epoch != router.backbone_record.epoch or
        (router.phase == .stopping and (data[0] != 134 or !router.withdrawal_allowed_locked()))) return ot.OT_ERROR_FAILED;
    const source = router.link_local() orelse return ot.OT_ERROR_FAILED;
    if (data[0] == 134) learn_prefixes(router, source, data);
    const dest = lw.ip6_as_ip(lw.address(destination, router.backbone));
    const src = lw.ip6_as_ip(lw.address(source, router.backbone));
    const len: u16 = @intCast(data.len);
    const p = c.pbuf_alloc(c.PBUF_IP, len, c.PBUF_RAM);
    if (p == null) return ot.OT_ERROR_NO_BUFS;
    defer _ = c.pbuf_free(p);
    if (c.pbuf_take(p, data.ptr, len) != c.ERR_OK) return ot.OT_ERROR_FAILED;
    c.pbuf_put_at(p, 2, 0);
    c.pbuf_put_at(p, 3, 0);
    set_checksum(p, lw.ip6(&src), lw.ip6(&dest));
    router.owned_output = p;
    defer router.owned_output = null;
    if (c.raw_sendto_if_src(router.raw, p, &dest, router.backbone, &src) != c.ERR_OK)
        return ot.OT_ERROR_FAILED;
    return ot.OT_ERROR_NONE;
}

fn learn_prefixes(router: *Router, source: routes.Address, ra: []const u8) void {
    var offset: usize = 16;
    while (offset + 2 <= ra.len) {
        const length = @as(usize, ra[offset + 1]) * 8;
        if (length == 0 or length > ra.len - offset) break;
        const option = ra[offset..][0..length];
        offset += length;
        if (option[0] != 3 or length != 32 or option[2] != 64) continue;
        const prefix = option[16..32].*;
        if (packet.link_local(prefix) or prefix[0] == 0xff) continue;
        const valid = std.mem.readInt(u32, option[4..8], .big);
        const preferred = std.mem.readInt(u32, option[8..12], .big);
        if (option[3] & 0x80 != 0) {
            var available: ?*lw.PrefixEntry = null;
            for (&lw.prefix_list) |*entry| {
                if (entry.netif == router.backbone and std.mem.eql(u8, lw.bytes(&entry.prefix)[0..8], prefix[0..8])) {
                    available = entry;
                    break;
                }
                if (entry.netif == null and available == null) available = entry;
            }
            if (available) |entry| {
                const ip = prefix[0..8].* ++ @as([8]u8, @splat(0));
                if ((entry.netif != null) != (valid != 0)) lw.nd6_clear_destination_cache();
                entry.* = .{ .prefix = lw.address(ip, router.backbone), .netif = if (valid != 0) router.backbone else null, .invalidation_timer = valid };
            }
        }
        if (option[3] & 0x40 == 0 or preferred > valid) continue;
        const address = lw.address(prefix[0..8].* ++ source[8..16].*, router.backbone);
        var index = c.netif_get_ip6_addr_match(router.backbone, &address);
        const new_address = index < 0;
        if (new_address) {
            if (router.backbone.ip6_autoconfig_enabled == 0 or valid == 0) continue;
            if (c.netif_add_ip6_address(router.backbone, &address, &index) != c.ERR_OK) {
                router.drops.address +%= 1;
                continue;
            }
        } else if (router.backbone.ip6_addr_valid_life[@intCast(index)] == 0) continue;
        const slot: usize = @intCast(index);
        // RFC 4862 section 5.5.3(e), as for a received PIO.
        const remaining = router.backbone.ip6_addr_valid_life[slot];
        if (new_address or valid > 7200 or valid > remaining) {
            router.backbone.ip6_addr_valid_life[slot] = valid;
        } else if (remaining > 7200) {
            router.backbone.ip6_addr_valid_life[slot] = 7200;
        }
        router.backbone.ip6_addr_pref_life[slot] = preferred;
        const state = router.backbone.ip6_addr_state[slot];
        if (lw.valid(state)) c.netif_ip6_addr_set_state(router.backbone, index, if (preferred == 0) c.IP6_ADDR_DEPRECATED else c.IP6_ADDR_PREFERRED);
    }
}

pub fn output(netif: [*c]c.netif, p: [*c]c.pbuf, dest: [*c]const c.ip6_addr_t) callconv(.c) c.err_t {
    const self = thread_netif.router_for(netif) orelse return c.ERR_IF;
    if (!self.backbone_record.open()) {
        if (p != self.owned_output) self.drops.closed +%= 1;
        return c.ERR_IF;
    }
    const original = self.original_output orelse return c.ERR_IF;
    var bytes: [64]u8 = undefined;
    const length = c.pbuf_copy_partial(p, &bytes, bytes.len, 0);
    const header = packet.Header.parse(bytes[0..length]) orelse return c.ERR_VAL;
    // ip6_forward keeps the input header. Nested local output (such as ND)
    // shares the input netif but has its own header.
    const input_header: ?*anyopaque = @ptrCast(c.ip_data.current_ip6_header);
    if (c.ip_data.current_input_netif == &self.thread and p.*.payload == input_header and
        (packet.link_local(header.source) or packet.link_local(header.destination) or
            self.table.mesh_local(header.source) or self.table.mesh_local(header.destination) or header.destination[0] == 0xff))
    {
        self.drops.filtered +%= 1;
        return c.ERR_RTE;
    }
    if (self.advertise_router.load(.acquire) and header.next_header == 58 and length == bytes.len and bytes[40] == 136) {
        const copy = c.pbuf_clone(c.PBUF_LINK, c.PBUF_RAM, p);
        if (copy == null) {
            self.drops.no_buffer +%= 1;
            return c.ERR_MEM;
        }
        defer _ = c.pbuf_free(copy);
        packet.set_router_flag(bytes[40..]);
        if (c.pbuf_take_at(copy, bytes[40..].ptr, 24, 40) != c.ERR_OK) return c.ERR_BUF;
        const result = original(netif, copy, dest);
        if (result != c.ERR_OK and p != self.owned_output) self.drops.output +%= 1;
        return result;
    }
    const result = original(netif, p, dest);
    if (result != c.ERR_OK and p != self.owned_output) self.drops.output +%= 1;
    return result;
}

export fn microzig_thread_ip6_input(p: [*c]c.pbuf, netif: [*c]c.netif) c_int {
    const self = thread_netif.router_for(null) orelse return 0;
    if (!openthread.multicast_forwarding and netif == &self.thread) return 0;
    const on_backbone = netif == self.backbone;
    if (on_backbone and !self.backbone_record.open()) {
        if (openthread.multicast_forwarding and c.pbuf_try_get_at(p, 24) == 255) self.services.multicast.inbound.counts.phase +%= 1;
        self.drops.closed +%= 1;
        _ = c.pbuf_free(p);
        return 1;
    }
    var bytes: [packet.header_length]u8 = undefined;
    const length = c.pbuf_copy_partial(p, &bytes, bytes.len, 0);
    if (packet.Header.parse(bytes[0..length])) |hdr| {
        if (openthread.multicast_forwarding and netif == &self.thread) return local_input(self, p, netif, hdr);
        if (!packet.blocked(&self.table, hdr, on_backbone and lw.has_address(&self.thread, hdr.source), lw.has_address(netif, hdr.destination))) {
            if (!on_backbone) return 0;
            if (openthread.multicast_forwarding and hdr.destination[0] == 255) {
                const physical = if (@hasDecl(c, "MICROZIG_MULTICAST")) self.services.multicast.physical_input == p else p.*.flags & c.PBUF_FLAG_LLMCAST != 0;
                if (physical) {
                    @import("multicast.zig").forward(self, p, true);
                } else self.services.multicast.inbound.counts.filter +%= 1;
                return local_input(self, p, netif, hdr);
            }
            const total = @as(u32, std.mem.readInt(u16, bytes[4..6], .big)) + packet.header_length;
            const loopback = @as([15]u8, @splat(0)) ++ .{1};
            if (total <= packet.mtu or total > p.*.tot_len or p.*.len < packet.header_length or
                hdr.hop_limit <= 1 or packet.link_local(hdr.source) or hdr.source[0] == 0xff or
                std.mem.eql(u8, &hdr.source, &(@as(routes.Address, @splat(0)))) or
                std.mem.eql(u8, &hdr.source, &loopback))
                return 0;
            // Ask the same route hook as lwIP. It excludes addresses of this
            // host, and the Thread netif has no routes for multicast groups.
            const route = self.table.lookup(hdr.destination) orelse return 0;
            if (std.mem.eql(u8, &hdr.destination, &loopback)) return 0;
            if (hdr.destination[0] == 0xff or packet.link_local(hdr.destination)) return 0;
            var local = c.netif_list;
            while (local != null) : (local = local.*.next) {
                if (lw.has_address(local, hdr.destination)) return 0;
            }
            switch (route.via) {
                .mesh_local, .on_mesh, .external_mesh => {},
                else => return 0,
            }
            self.drops.oversized +%= 1;
            if (may_send_error(p, hdr.next_header, @intCast(total))) send_too_big(self, p, hdr.source);
            _ = c.pbuf_free(p);
            return 1;
        }
    }
    if (openthread.multicast_forwarding and on_backbone and length > 24 and bytes[24] == 255) self.services.multicast.inbound.counts.filter +%= 1;
    self.drops.filtered +%= 1;
    _ = c.pbuf_free(p);
    return 1;
}

fn may_send_error(p: [*c]c.pbuf, first: u8, total: u16) bool {
    var protocol: u8 = first;
    var offset: usize = packet.header_length;
    while (offset < total) {
        switch (protocol) {
            58 => return c.pbuf_get_at(p, @intCast(offset)) >= 128,
            0, 43, 60, 44, 51 => {
                var header: [4]u8 = undefined;
                if (offset + header.len > total or c.pbuf_copy_partial(p, &header, header.len, @intCast(offset)) != header.len) return false;
                const length: usize = switch (protocol) {
                    44 => blk: {
                        if (offset + 8 > total) return false;
                        if (std.mem.readInt(u16, header[2..4], .big) & 0xfff8 != 0) {
                            // The fragment identifies the next protocol, but cannot
                            // tell us the ICMPv6 type or what follows an extension.
                            return switch (header[0]) {
                                0, 43, 44, 50, 51, 58, 60, 108, 135, 139, 140, 253, 254, 255 => false,
                                else => true,
                            };
                        }
                        break :blk 8;
                    },
                    51 => (@as(usize, header[1]) + 2) * 4,
                    else => (@as(usize, header[1]) + 1) * 8,
                };
                offset += length;
                protocol = header[0];
            },
            50 => return false, // The encrypted payload type is unknown.
            else => return true,
        }
    }
    return false;
}

fn send_too_big(router: *Router, invoking: [*c]c.pbuf, sender: routes.Address) void {
    const destination = lw.address(sender, router.backbone);
    const selected = c.ip6_select_source_address(router.backbone, &destination);
    if (selected == null) return;
    const source = lw.ip6(selected);
    // The invoking packet exceeds the Thread MTU, so the quote always fills it.
    const len = packet.mtu - packet.header_length;
    var header = [8]u8{ 2, 0, 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u32, header[4..8], packet.mtu, .big);
    const p = c.pbuf_alloc(c.PBUF_IP, len, c.PBUF_POOL);
    if (p == null) {
        router.drops.no_buffer +%= 1;
        return;
    }
    defer _ = c.pbuf_free(p);
    router.owned_output = p;
    defer router.owned_output = null;
    if (p.*.len < header.len or c.pbuf_take(p, &header, header.len) != c.ERR_OK or
        c.pbuf_copy_partial_pbuf(p, invoking, len - header.len, header.len) != c.ERR_OK)
    {
        router.drops.invalid +%= 1;
        return;
    }
    set_checksum(p, source, &destination);
    if (c.ip6_output_if_src(p, source, &destination, 64, 0, icmp6, router.backbone) != c.ERR_OK)
        router.drops.invalid +%= 1;
}

extern fn ip6_chksum_pseudo(p: *c.pbuf, proto: u8, len: u16, src: *const c.ip6_addr_t, dest: *const c.ip6_addr_t) u16;

fn set_checksum(p: *c.pbuf, src: *const c.ip6_addr_t, dest: *const c.ip6_addr_t) void {
    const bytes: [2]u8 = @bitCast(ip6_chksum_pseudo(p, icmp6, p.tot_len, src, dest));
    c.pbuf_put_at(p, 2, bytes[0]);
    c.pbuf_put_at(p, 3, bytes[1]);
}

// Distinguish a hook refusal from a later lwIP discard in host tests.
pub var test_local_refusals: usize = 0;

fn local_input(r: *Router, p: [*c]c.pbuf, n: *c.netif, h: packet.Header) c_int {
    if (@import("multicast.zig").local(r, p, n, h)) return 0;
    if (@import("builtin").is_test) test_local_refusals += 1;
    _ = c.pbuf_free(p);
    return 1;
}
