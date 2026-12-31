const std = @import("std");
const Router = @import("root.zig").BorderRouter;
const Address = @import("routes.zig").Address;
const ot = @import("openthread").c;
const call = @import("ot_call.zig").call;
const lw = @import("lw.zig");
const c = lw.api;
const packet = @import("packet.zig");
const mesh = @import("thread_netif.zig");

const Bucket = struct {
    // One interval of debt per credit. Once full, idle time earns no credit.
    full_at: u64 = 0,
    fn take(b: *Bucket, now: u64, interval: u32, cap: u8, cost: u8) bool {
        const full_at = @max(now, b.full_at) + @as(u64, interval) * cost;
        if (full_at - now > @as(u64, interval) * cap) return false;
        b.full_at = full_at;
        return true;
    }
};
pub const Counts = struct {
    forwarded: u32 = 0,
    phase: u32 = 0,
    filter: u32 = 0,
    duplicate: u32 = 0,
    rate: u32 = 0,
    queue: u32 = 0,
    buffer: u32 = 0,
    send: u32 = 0,
};
const Direction = struct { counts: Counts = .{}, scans: Bucket = .{}, traffic: Bucket = .{} };
const Entry = struct { hash: u64 = 0, until: u64 = 0 };
pub const State = struct {
    tmf_starting: bool = false,
    physical_input: ?*c.pbuf = null,
    held: [75]Address = @splat(@splat(0)),
    ring: [32]Entry = @splat(.{}),
    next: u5 = 0,
    inbound: Direction = .{},
    outbound: Direction = .{},
    ticket: u64 = 0,
    open: bool = false,
    pending: bool = false,
    disabling: bool = false,
    reports_due: bool = true,
    membership_due: u64 = 0,
    listeners_changed: bool = false,
    was_primary: bool = false,
    could_join: bool = false,
    release_failed: bool = false,
    retry_at: u64 = 0,
    listeners: u8 = 0,
    replies: Bucket = .{},
    general: Bucket = .{},
    specific: Bucket = .{},
    faults: u32 = 0,
    // Keep the empty tables out of the C6 RAM-resident constant section.
    pub noinline fn init(s: *State) void {
        @memset(std.mem.asBytes(s), 0);
        s.reports_due = true;
    }
    pub fn revoke(s: *State) void {
        s.open = false;
        s.ticket +%= 1;
    }
    fn contains(s: *const State, a: Address) bool {
        for (&s.held) |*h| if (std.mem.eql(u8, h, &a)) return true;
        return false;
    }
};
pub fn install_listener_callback(r: *Router) void {
    // Membership may have changed while the callback was absent.
    r.lock_core();
    r.services.multicast.revoke();
    r.services.multicast.listeners_changed = true;
    r.unlock_core();
    call(ot.otBackboneRouterSetMulticastListenerCallback, .{ r.instance, changed, r });
}
fn changed(ctx: ?*anyopaque, event: ot.otBackboneRouterMulticastListenerEvent, group: [*c]const ot.otIp6Address) callconv(.c) void {
    const r: *Router = @ptrCast(@alignCast(ctx.?));
    r.lock_core();
    const s = &r.services.multicast;
    s.listeners_changed = true;
    if (event == ot.OT_BACKBONE_ROUTER_MULTICAST_LISTENER_REMOVED) {
        s.open = false;
        // Stop admitting from the old membership snapshot. Only invalidate
        // the queued copy if its listener vanished, even if later re-added.
        const inbox = &r.inbox;
        for (0..inbox.count) |i| {
            const slot = &inbox.packets[(inbox.head + i) % inbox.packets.len];
            if (slot.kind == .multicast and std.mem.eql(u8, slot.bytes[24..40], &group.*.mFields.m8)) {
                s.revoke();
                break;
            }
        }
    }
    r.unlock_core();
    r.hooks.wake(r.hooks.context);
}
pub fn primary(r: *Router) bool {
    return call(ot.otThreadGetDeviceRole, .{r.instance}) >= ot.OT_DEVICE_ROLE_CHILD and call(ot.otBackboneRouterGetState, .{r.instance}) == ot.OT_BACKBONE_ROUTER_STATE_PRIMARY;
}
fn next(r: *Router, it: *u16) ?Address {
    var info: ot.otBackboneRouterMulticastListenerInfo = undefined;
    if (call(ot.otBackboneRouterMulticastListenerGetNext, .{ r.instance, it, &info }) != ot.OT_ERROR_NONE) return null;
    return info.mAddress.mFields.m8;
}
fn live(r: *Router, a: Address) bool {
    var it: u16 = 0;
    while (next(r, &it)) |g| if (std.mem.eql(u8, &g, &a)) return true;
    return false;
}
// Only retire a failed leave when lwIP has already lost the group.
fn release(r: *Router, h: *Address) bool {
    const ip = lw.address(h.*, r.backbone);
    if (lw.mld6_leavegroup_netif(r.backbone, &ip) != c.ERR_OK) {
        r.services.multicast.faults +%= 1;
        if (mld6_lookfor_group(r.backbone, &ip) != null) return false;
    }
    h.* = @splat(0);
    return true;
}

fn clear(r: *Router) bool {
    var done = true;
    for (&r.services.multicast.held) |*h| if (h[0] != 0 and !release(r, h)) {
        done = false;
    };
    return done;
}

pub fn disable(r: *Router) void {
    const s = &r.services.multicast;
    r.lock_core();
    s.revoke();
    if (!clear(r)) s.disabling = true;
    r.unlock_core();
    if (call(ot.otBackboneRouterGetState, .{r.instance}) != 0) {
        call(ot.otBackboneRouterSetEnabled, .{ r.instance, false });
        s.disabling = true;
    }
}
extern fn mld6_report_groups(n: *c.netif) void;
pub fn reconcile(r: *Router, losses: u64) void {
    const s = &r.services.multicast;
    if (s.disabling) {
        if (call(ot.otTaskletsArePending, .{r.instance})) return;
        r.lock_core();
        const done = clear(r);
        s.listeners = 0;
        r.unlock_core();
        if (!done) return;
        call(ot.otBackboneRouterSetMulticastListenerCallback, .{ r.instance, null, null });
        s.disabling = false;
    }
    if (r.phase != .routing and r.phase != .grace) return;
    r.lock_core();
    const ticket = s.ticket;
    const now = r.hooks.now_ms(r.hooks.context);
    const missing = r.services.udp[4].socket == null;
    const ready = r.link_local() != null and r.inbox.stop_place == null and r.backbone_record.losses == losses and r.backbone_record.epoch == r.seen_epoch;
    r.unlock_core();
    const enabled = call(ot.otBackboneRouterGetState, .{r.instance}) != 0;
    // Manager starts the agent only on a BBR notification. Retry a failed
    // bind through a full disable cycle, never during a pending start.
    if (enabled and missing and ready and r.phase == .routing and now >= s.retry_at and !call(ot.otTaskletsArePending, .{r.instance})) {
        disable(r);
        return;
    }
    if (!enabled and ready and r.phase == .routing) {
        s.retry_at = now + 250;
        install_listener_callback(r);
        call(ot.otBackboneRouterSetEnabled, .{ r.instance, true });
    }
    const active = primary(r);
    const can_join = active and ready and r.phase == .routing;
    const retry = s.membership_due != 0 and now >= s.membership_due;
    if (s.listeners_changed or active != s.was_primary or can_join != s.could_join or retry) {
        s.listeners_changed = false;
        s.was_primary = active;
        s.could_join = can_join;
        sync_memberships(r, active, can_join, now);
    }
    r.lock_core();
    defer r.unlock_core();
    if (s.reports_due and r.link_local() != null) {
        mld6_report_groups(r.backbone);
        s.reports_due = false;
    }
    s.open = !s.release_failed and ready and active and r.services.tmf_ready() and ticket == s.ticket and
        r.phase == .routing and !r.route_due and r.link_local() != null and r.inbox.stop_place == null and
        losses == r.backbone_record.losses and r.seen_epoch == r.backbone_record.epoch;
}

fn sync_memberships(r: *Router, active: bool, can_join: bool, now: u64) void {
    const s = &r.services.multicast;
    const may_retry = now >= s.membership_due;
    if (may_retry) s.membership_due = 0;
    var released = true;
    for (&s.held) |*h| {
        if (h[0] == 0 or (active and live(r, h.*))) continue;
        r.lock_core();
        if (!release(r, h)) released = false;
        r.unlock_core();
    }
    var it: u16 = 0;
    var count: u8 = 0;
    while (next(r, &it)) |g| {
        count += 1;
        if (!can_join or !may_retry or !released or s.contains(g)) continue;
        r.lock_core();
        defer r.unlock_core();
        for (&s.held) |*h| if (h[0] == 0) {
            if (lw.mld6_joingroup_netif(r.backbone, &lw.address(g, r.backbone)) == c.ERR_OK) h.* = g else {
                s.faults +%= 1;
                s.membership_due = now + 250;
            }
            break;
        };
    }
    r.lock_core();
    defer r.unlock_core();
    s.listeners = count;
    s.release_failed = !released;
    if (!released) s.membership_due = now + 250;
}

const Chain = struct {
    p: [*c]c.pbuf,
    len: u16,
    fn byte(v: Chain, i: u16) u8 {
        return c.pbuf_get_at(v.p, i);
    }
    fn word(v: Chain, i: u16) u16 {
        return (@as(u16, v.byte(i)) << 8) | v.byte(i + 1);
    }
    fn data(v: Chain) bool {
        var proto = v.byte(6);
        var i: u16 = 40;
        while (true) {
            const left = v.len - i;
            switch (proto) {
                0, 43, 60, 44, 51 => {
                    if (left < 8) return false;
                    const n: u16 = switch (proto) {
                        44 => 8,
                        51 => (@as(u16, v.byte(i + 1)) + 2) * 4,
                        else => (@as(u16, v.byte(i + 1)) + 1) * 8,
                    };
                    if (n > left) return false;
                    if (proto == 44 and v.word(i + 2) & 0xfff8 != 0) return true;
                    proto = v.byte(i);
                    i += n;
                },
                17 => return (left < 2 or v.word(i) != 5353) and (left < 4 or v.word(i + 2) != 5353),
                58 => return left == 0 or switch (v.byte(i)) {
                    130...137, 143 => false,
                    else => true,
                },
                else => return true,
            }
        }
    }
    fn hash(v: Chain) u64 {
        var h: u64 = 14695981039346656037;
        var p = v.p;
        var i: usize = 0;
        while (i < v.len) : (p = p.*.next) {
            const bytes: [*]const u8 = @ptrCast(p.*.payload);
            for (bytes[0..@min(p.*.len, v.len - i)]) |b| {
                h = (h ^ if (i == 7) @as(u8, 0) else b) *% 1099511628211;
                i += 1;
            }
        }
        return h;
    }
};
pub fn forward(r: *Router, p: [*c]c.pbuf, inbound: bool) void {
    var bytes: [40]u8 = undefined;
    const len = c.pbuf_copy_partial(p, &bytes, 40, 0);
    const h = packet.Header.parse(bytes[0..len]) orelse {
        if (len > 24 and bytes[24] == 255) {
            const direction = if (inbound) &r.services.multicast.inbound else &r.services.multicast.outbound;
            direction.counts.filter +%= 1;
        }
        return;
    };
    const g = h.destination;
    if (g[0] != 255) return;
    const s = &r.services.multicast;
    const d = if (inbound) &s.inbound else &s.outbound;
    const k = &d.counts;
    if (!s.open) {
        k.phase +%= 1;
        return;
    }
    const n = @as(u32, std.mem.readInt(u16, bytes[4..6], .big)) + 40;
    const src = h.source;
    if (n > p.*.tot_len or g[1] & 15 < 4 or (g[1] < 16 and std.mem.allEqual(u8, g[2..15], 0) and (g[15] == 1 or g[15] == 2)) or
        h.hop_limit < 2 or src[0] == 255 or packet.link_local(src) or (std.mem.allEqual(u8, src[0..15], 0) and src[15] <= 1) or r.table.mesh_local(src) or
        (inbound and (n > 1280 or !s.contains(g) or r.table.on_mesh(src) or lw.has_address(&r.thread, src))))
    {
        k.filter +%= 1;
        return;
    }
    const v = Chain{ .p = p, .len = @intCast(n) };
    if (!v.data()) {
        k.filter +%= 1;
        return;
    }
    if (inbound and (s.pending or r.inbox.tail() == null)) {
        k.queue +%= 1;
        return;
    }
    const now = r.hooks.now_ms(r.hooks.context);
    if (!d.scans.take(now * 4, 125, 16, 1)) {
        k.rate +%= 1;
        return;
    }
    const cost: u8 = if (inbound) @intCast((n + 255) / 256) else 1;
    var budget = d.traffic;
    if (!budget.take(now, if (inbound) 500 else 250, if (inbound) 5 else 4, cost)) {
        k.rate +%= 1;
        return;
    }
    const hash = v.hash();
    for (&s.ring) |*entry| if (entry.until != 0 and entry.until >= now and entry.hash == hash) {
        k.duplicate +%= 1;
        return;
    };
    d.traffic = budget;
    s.ring[s.next] = .{ .hash = hash, .until = now + 3000 };
    s.next +%= 1;
    if (inbound) {
        const slot = r.inbox.tail().?;
        if (c.pbuf_copy_partial(p, &slot.bytes, v.len, 0) != v.len) {
            k.buffer +%= 1;
            return;
        }
        slot.bytes[7] -= 1;
        slot.len = v.len;
        slot.kind = .{ .multicast = s.ticket };
        s.pending = true;
        r.inbox.commit();
        r.hooks.wake(r.hooks.context);
        return;
    }
    if (r.hooks.transmit_room) |room| if (!room(r.hooks.context, n)) {
        k.buffer +%= 1;
        return;
    };
    const copy = c.pbuf_alloc(c.PBUF_LINK, v.len, c.PBUF_RAM) orelse {
        k.buffer +%= 1;
        return;
    };
    defer _ = c.pbuf_free(copy);
    if (c.pbuf_copy_partial(p, copy.*.payload, v.len, 0) != v.len) {
        k.buffer +%= 1;
        return;
    }
    @as([*]u8, @ptrCast(copy.*.payload))[7] -= 1;
    if (r.backbone.output_ip6.?(r.backbone, copy, &lw.address(g, r.backbone)) == c.ERR_OK) k.forwarded +%= 1 else k.send +%= 1;
}
pub var test_after_commit: ?*const fn (*Router) void = null;
pub fn deliver(r: *Router, ticket: u64, bytes: []const u8) void {
    const h = packet.Header.parse(bytes).?;
    const ok = primary(r) and live(r, h.destination);
    r.lock_core();
    defer r.unlock_core();
    const s = &r.services.multicast;
    const k = &s.inbound.counts;
    if (!ok or !s.open or ticket != s.ticket) {
        k.phase +%= 1;
        return;
    }
    if (packet.blocked(&r.table, h, lw.has_address(&r.thread, h.source), false)) {
        k.filter +%= 1;
        return;
    }
    r.unlock_core();

    if (@import("builtin").is_test) if (test_after_commit) |pause| pause(r);
    const sent = mesh.send(r, bytes, true);
    r.lock_core();
    switch (sent) {
        .sent => k.forwarded +%= 1,
        .no_buffer => k.buffer +%= 1,
        .failed => k.send +%= 1,
    }
}

extern fn mld6_lookfor_group(n: *c.netif, g: *const c.ip6_addr_t) ?*anyopaque;
pub fn local(r: *Router, p: [*c]c.pbuf, n: *c.netif, h: packet.Header) bool {
    const g = h.destination;
    if (g[0] != 255) return true;
    const wide = g[1] & 15 >= 4;
    const size = @as(u32, c.pbuf_get_at(p, 4)) * 256 + c.pbuf_get_at(p, 5) + 40;
    if (size > p.*.tot_len) return false;
    const v = Chain{ .p = p, .len = @intCast(size) };
    var i: u16 = 40;
    var proto = h.next_header;
    var reply = false;
    const s = &r.services.multicast;
    const now = r.hooks.now_ms(r.hooks.context);
    while (true) {
        const left = v.len - i;
        switch (proto) {
            0, 43, 60, 44 => {
                if (left < 8 or (proto == 0 and i != 40)) return false;
                const len: u16 = if (proto == 44) 8 else (@as(u16, v.byte(i + 1)) + 1) * 8;
                if (len > left or (proto == 43 and v.byte(i + 3) != 0) or (proto == 44 and v.word(i + 2) != 0)) return false;
                if (proto == 0 or proto == 60) {
                    var j = i + 2;
                    while (j < i + len) {
                        const opt = v.byte(j);
                        if (opt == 0) {
                            j += 1;
                            continue;
                        }
                        if (j + 1 >= i + len) return false;
                        const step = @as(u16, v.byte(j + 1)) + 2;
                        if (step > i + len - j) return false;
                        if (opt >> 6 == 2) reply = true;
                        if (opt >> 6 == 3) return false;
                        j += step;
                    }
                }
                proto = v.byte(i);
                i += len;
            },
            58 => {
                if (left < 4) return false;
                const kind = v.byte(i);
                if (!reply and (kind == 130 or kind == 131)) {
                    if (n != r.backbone or left < 24 or h.hop_limit != 1 or (kind == 130 and !packet.link_local(h.source))) return false;
                    var named: Address = undefined;
                    if (c.pbuf_copy_partial(p, &named, 16, i + 8) != 16) return false;
                    if (std.mem.allEqual(u8, &named, 0)) return kind == 130 and std.mem.eql(u8, &g, &([_]u8{ 255, 2 } ++ @as([13]u8, @splat(0)) ++ .{1})) and s.general.take(now, 1000, 2, 1);
                    return std.mem.eql(u8, &named, &g) and mld6_lookfor_group(n, &lw.address(g, n)) != null and (kind == 131 or s.specific.take(now, 250, 4, 1));
                }
                if (wide and (kind < 128 or (kind >= 132 and kind <= 137) or kind == 143)) return false;
                reply = reply or kind == 128;
                break;
            },
            else => break,
        }
    }
    if (!wide or !reply) return true;
    if (mld6_lookfor_group(n, &lw.address(g, n)) == null or (n == &r.thread and r.inbox.count != 0) or !s.replies.take(now, 250, 4, 1)) return false;
    if (r.hooks.transmit_room) |room| return room(r.hooks.context, size + 48);
    return true;
}
