const std = @import("std");
const thread = @import("openthread");
const ot = thread.c;
const call = @import("ot_call.zig").call;
const Router = @import("root.zig").BorderRouter;
const c = @import("lw.zig").api;
const mtu = @import("packet.zig").mtu;
const open = @import("services.zig").lan_open;

pub const State = struct {
    generation: u64 = 0,
    applied: u64 = 0,
    address: u32 = 0,
    withdraw_at: ?u64 = null,
    enabled: bool = false,
    // The producer cannot overwrite the slot until otMessageAppend finishes.
    bytes: [mtu]u8 = undefined,
    len: u16 = 0,
    queued: u64 = 0,
    epoch: u64 = 0,
    losses: u64 = 0,
    drops: struct { checksum: u32 = 0, full: u32 = 0, oversized: u32 = 0, stale: u32 = 0, buffers: u32 = 0, rejected: u32 = 0, output: u32 = 0 } = .{},
};

export fn otPlatInfraIfDiscoverNat64Prefix(_: ?*ot.otInstance, _: u32) ot.otError {
    return ot.OT_ERROR_NOT_IMPLEMENTED;
}

pub fn clear(r: *Router) void {
    set_enabled(r, false);
    r.translator.withdraw_at = null;
    clear_address(r);
}

// The switch covers both the translator and the prefix in the network data.
fn set_enabled(r: *Router, on: bool) void {
    if (r.translator.enabled == on) return;
    r.translator.enabled = on;
    call(ot.otNat64SetEnabled, .{ r.instance, on });
}

// OpenThread gives its own prefix low preference, and one from the backbone medium.
fn upstream_prefix(r: *Router) bool {
    var prefix: ot.otIp6Prefix = undefined;
    var preference: ot.otRoutePreference = undefined;
    return call(ot.otBorderRoutingGetFavoredNat64Prefix, .{ r.instance, &prefix, &preference }) == ot.OT_ERROR_NONE and
        preference != ot.OT_ROUTE_PREFERENCE_LOW;
}

fn clear_address(r: *Router) void {
    call(ot.otNat64ClearIp4Cidr, .{r.instance});
    r.translator.address = 0;
}

pub fn enable(r: *Router, on: bool) void {
    if (!on) clear(r);
    call(ot.otNat64SetReceiveIp4Callback, .{ r.instance, if (on) &output else null, r });
}

fn word(bytes: []const u8) u16 {
    return std.mem.readInt(u16, bytes[0..2], .big);
}

// The slot contains exactly the copied IPv4 datagram without link padding.
// Borrow its payload for lwIP's IPv4 pseudo-header checksum.
fn valid_checksum(bytes: []u8, offset: u16) bool {
    const body = bytes[offset..];
    if (body.len < 8) return false;
    switch (bytes[9]) {
        1 => return c.inet_chksum(body.ptr, @intCast(body.len)) == 0,
        17 => {
            if (word(body[4..]) != body.len) return false;
            if (word(body[6..]) == 0) return true;
        },
        6 => if (body.len < 20) return false,
        else => unreachable,
    }
    const src: c.ip4_addr_t = .{ .addr = @bitCast(bytes[12..16].*) };
    const dst: c.ip4_addr_t = .{ .addr = @bitCast(bytes[16..20].*) };
    var p: c.pbuf = .{ .payload = body.ptr, .len = @intCast(body.len), .tot_len = @intCast(body.len) };
    return c.inet_chksum_pseudo(&p, bytes[9], p.len, &src, &dst) == 0;
}

export fn microzig_thread_ip4_input(p: [*c]c.pbuf, n: [*c]c.netif) c_int {
    if (!thread.nat64) return 0;
    const r = @import("thread_netif.zig").router_for(n) orelse return 0;
    if (n != r.backbone or !r.active) return 0;
    const own = r.backbone.ip_addr.u_addr.ip4.addr;
    var h: [68]u8 align(4) = undefined;
    const got = c.pbuf_copy_partial(p, &h, @min(h.len, p.*.tot_len), 0);
    if (own == 0 or got < 20 or h[0] >> 4 != 4 or !std.mem.eql(u8, h[16..20], std.mem.asBytes(&own))) return 0;
    const offset = @as(u16, h[0] & 15) * 4;
    const len = word(h[2..]);
    if (offset < 20 or len > p.*.tot_len or word(h[6..]) & 0xbfff != 0) return 0;
    const echo = h[9] == 1;
    if (!echo and h[9] != 6 and h[9] != 17) return 0;
    const need = offset + @as(u16, if (echo) 8 else 4);
    if (got < need or len < need or c.inet_chksum(&h, offset) != 0) return 0;
    const body = h[offset..];
    if (echo and word(body) != 0) return 0;
    if (word(body[if (echo) @as(usize, 4) else 2..]) < 49152) return 0;
    defer _ = c.pbuf_free(p);
    const t = &r.translator;
    if (r.dropping_input or !open(r)) {
        t.drops.stale +%= 1;
    } else if (len > mtu) {
        t.drops.oversized +%= 1;
    } else if (t.len != 0) {
        t.drops.full +%= 1;
    } else if (c.pbuf_copy_partial(p, &t.bytes, len, 0) != len) {
        t.drops.rejected +%= 1;
    } else if (!valid_checksum(t.bytes[0..len], offset)) {
        t.drops.checksum +%= 1;
    } else {
        t.len = len;
        t.epoch = r.backbone_record.epoch;
        t.losses = r.backbone_record.losses;
        t.queued = t.generation;
        r.hooks.wake(r.hooks.context);
    }
    return 1;
}

pub fn process(r: *Router, now: u64) void {
    const t = &r.translator;
    r.lock_core();
    const gen = t.generation;
    const addr = r.backbone.ip_addr.u_addr.ip4.addr;
    const ready = r.phase == .routing and open(r);
    const len = t.len;
    const valid = ready and addr != 0 and t.queued == gen and t.epoch == r.seen_epoch and t.losses == r.backbone_record.losses;
    r.unlock_core();
    // A loss followed by reacquisition of the same address between task
    // turns must still retire the previous mappings.
    if (t.address != addr or gen != t.applied) {
        if (t.address != 0) {
            clear_address(r);
            t.withdraw_at = now +| @import("backbone.zig").grace_ms;
        }
        t.applied = gen;
        if ((ready or r.phase == .grace) and addr != 0) {
            const cidr: ot.otIp4Cidr = .{ .mAddress = .{ .mFields = .{ .m8 = @bitCast(addr) } }, .mLength = 32 };
            if (call(ot.otNat64SetIp4Cidr, .{ r.instance, &cidr }) == ot.OT_ERROR_NONE) {
                t.address = addr;
                t.withdraw_at = null;
            }
        }
    }
    // Without IPv4 there is only the backbone's own translator to announce.
    // The grace time keeps this router's own prefix, so it ends where the
    // backbone's was in use: OpenThread would fall back to the own one.
    const upstream = (ready or r.phase == .grace) and upstream_prefix(r);
    if (t.withdraw_at) |deadline| {
        if (now >= deadline or upstream) t.withdraw_at = null;
    }
    set_enabled(r, t.address != 0 or t.withdraw_at != null or upstream);
    if (len == 0) return;
    defer {
        r.lock_core();
        t.len = 0;
        r.unlock_core();
    }
    if (!valid or t.address == 0) {
        r.lock_core();
        t.drops.stale +%= 1;
        r.unlock_core();
        return;
    }
    var info: ot.otBufferInfo = undefined;
    call(ot.otMessageGetBufferInfo, .{ r.instance, &info });
    // Keep the 64-buffer mDNS pass available after appending the packet.
    const data_bytes = 128 - @sizeOf(usize);
    if (info.mFreeBuffers < 65 + (len + data_bytes - 1) / data_bytes) {
        t.drops.buffers +%= 1;
        return;
    }
    const msg = call(ot.otIp4NewMessage, .{ r.instance, null }) orelse {
        t.drops.buffers +%= 1;
        return;
    };
    if (call(ot.otMessageAppend, .{ msg, &t.bytes, len }) != ot.OT_ERROR_NONE) {
        call(ot.otMessageFree, .{msg});
        t.drops.buffers +%= 1;
        return;
    }
    if (call(ot.otNat64Send, .{ r.instance, msg }) != ot.OT_ERROR_NONE) {
        r.lock_core();
        t.drops.rejected +%= 1;
        r.unlock_core();
    }
}

fn output(message: ?*ot.otMessage, context: ?*anyopaque) callconv(.c) void {
    const r: *Router = @ptrCast(@alignCast(context.?));
    const msg = message.?;
    defer call(ot.otMessageFree, .{msg});
    if (!transmit(r, msg)) r.translator.drops.output +%= 1;
}

fn transmit(r: *Router, msg: *ot.otMessage) bool {
    const len = call(ot.otMessageGetLength, .{msg});
    if (len < 20 or len > mtu or r.scratch != .idle) return false;
    r.scratch = .{ .outgoing = undefined };
    defer r.scratch = .idle;
    const bytes = &r.scratch.outgoing;
    if (call(ot.otMessageRead, .{ msg, 0, bytes, len }) != len) return false;
    r.lock_core();
    defer r.unlock_core();
    const t = &r.translator;
    if (!open(r) or t.applied != t.generation or t.address == 0 or t.address != r.backbone.ip_addr.u_addr.ip4.addr or !std.mem.eql(u8, bytes[12..16], std.mem.asBytes(&t.address))) return false;
    if (r.hooks.transmit_room) |room| if (!room(r.hooks.context, len)) return false;
    const p = c.pbuf_alloc(c.PBUF_LINK, len, c.PBUF_RAM);
    if (p == null) return false;
    defer _ = c.pbuf_free(p);
    return c.pbuf_take(p, bytes, len) == c.ERR_OK and c.ip4_output_if(p, null, null, 0, 0, 0, r.backbone) == c.ERR_OK;
}
