//! A query owns its request until cancellation, answer or router shutdown.
//! Only its connected endpoint is visible to the lwIP receive callback.
const std = @import("std");
const questions_match = @import("dns_wire.zig").questions_match;
const ot = @import("openthread").c;
const call = @import("ot_call.zig").call;
const Router = @import("root.zig").BorderRouter;
const udp = @import("services.zig");
const c = @import("lw.zig").api;

extern fn dns_getserver(index: u8) *const c.ip_addr_t;

const turn_ms = @min(1500, 5000 / c.DNS_MAX_SERVERS);

fn server(index: u8) ?c.ip_addr_t {
    const ip = dns_getserver(index);
    if (ip.type == c.IPADDR_TYPE_V4 and ip.u_addr.ip4.addr != 0) return ip.*;
    if (ip.type == c.IPADDR_TYPE_V6 and !std.mem.allEqual(u32, &ip.u_addr.ip6.addr, 0)) return ip.*;
    return null;
}

pub const Query = struct {
    endpoint: udp.Endpoint = .{ .kind = .dns },
    transaction: *ot.otPlatDnsUpstreamQuery = undefined,
    message: ?*ot.otMessage = null,
    wire_id: [2]u8 = undefined,
    order: [c.DNS_MAX_SERVERS]u8 = undefined,
    count: usize = 0,
    current: usize = 0,
    next_at: u64 = 0,
    turn_until: u64 = 0,

    pub const Mode = enum { stop, complete };

    pub fn available() bool {
        for (0..c.DNS_MAX_SERVERS) |i| if (server(@intCast(i)) != null) return true;
        return false;
    }

    pub fn start(self: *Query, router: *Router, transaction: *ot.otPlatDnsUpstreamQuery, message: *const ot.otMessage) bool {
        const now = router.hooks.now_ms(router.hooks.context);
        if (call(ot.otMessageGetLength, .{message}) > udp.max_payload) {
            _ = udp.count_oversized(router);
            return false;
        }
        const saved = call(ot.otMessageClone, .{message});
        router.lock_core();
        self.count = 0;
        for (0..c.DNS_MAX_SERVERS) |offset| {
            const index: u8 = @intCast((router.services.preferred_dns + offset) % c.DNS_MAX_SERVERS);
            if (server(index) == null) continue;
            self.order[self.count] = index;
            self.count += 1;
        }
        if (saved == null) router.services.counts.no_buffer +%= 1;
        router.unlock_core();
        if (self.count == 0 or saved == null) {
            if (saved) |m| call(ot.otMessageFree, .{m});
            return false;
        }
        self.message = saved;
        self.transaction = transaction;
        self.current = 0;
        self.turn_until = now +| turn_ms;
        self.transmit(router, now);
        return true;
    }

    pub fn transmit(self: *Query, router: *Router, now: u64) void {
        var storage: [udp.max_payload]u8 = undefined;
        const bytes = udp.read_message(self.message.?, &storage) orelse return;
        if (bytes.len < 12) return self.retire(router, .complete, null);
        var random: [4]u8 = undefined;
        const entropy = call(ot.otRandomCryptoFillBuffer, .{ &random, random.len });
        router.lock_core();
        defer router.unlock_core();
        const entry = &self.endpoint;
        while (now >= self.turn_until and self.current + 1 < self.count) {
            udp.close(entry);
            self.current += 1;
            self.turn_until +|= turn_ms;
        }
        const deadline = if (self.current + 1 == self.count) now +| 2000 else self.turn_until;
        self.next_at = @min(now +| 100, deadline);
        if (!udp.lan_open(router) or router.dropping_input) return;
        if (entry.pcb == null) {
            if (entropy != ot.OT_ERROR_NONE) return;
            const ip = server(self.order[self.current]) orelse return;
            const peer = udp.to_ip(udp.from_ip(&ip), router.backbone);
            var any = std.mem.zeroes(c.ip_addr_t);
            any.type = peer.type;
            self.wire_id = random[0..2].*;
            const port = 32768 + (std.mem.readInt(u16, random[2..4], .big) & 0x3fff);
            if (udp.bind_pcb(entry, router, .{ .local = any, .port = port, .netif = router.backbone, .peer = peer, .peer_port = 53 }) != c.ERR_OK) {
                udp.close(entry);
                router.services.counts.send_failed +%= 1;
                return;
            }
        }
        bytes[0..2].* = self.wire_id;
        if (udp.send(entry, router.backbone, &entry.pcb.*.remote_ip, null, 53, bytes) == ot.OT_ERROR_NONE) self.next_at = deadline;
    }

    pub fn answer(self: *Query, router: *Router, received_ms: u64, response: []u8) void {
        var request: [12 + 2 * (255 + 4)]u8 = undefined;
        const len = call(ot.otMessageRead, .{ self.message.?, 0, &request, request.len });
        if ((self.current + 1 < self.count and received_ms >= self.turn_until) or
            response[2] & 0x80 == 0 or !std.mem.eql(u8, response[0..2], &self.wire_id) or
            !questions_match(request[0..@intCast(len)], response))
        {
            router.lock_core();
            router.services.counts.invalid +%= 1;
            router.unlock_core();
            return;
        }
        router.services.preferred_dns = self.order[self.current];
        response[0..2].* = request[0..2].*;
        self.retire(router, .complete, response);
    }

    pub fn retire(self: *Query, router: *Router, mode: Mode, response: ?[]const u8) void {
        router.lock_core();
        udp.close(&self.endpoint);
        router.unlock_core();
        call(ot.otMessageFree, .{self.message.?});
        self.message = null;
        if (mode == .stop) return;
        const reply = if (response) |bytes| udp.new_message(router, bytes) else null;
        if (response != null) {
            router.lock_core();
            if (reply == null) router.services.counts.no_buffer +%= 1 else router.services.counts.received +%= 1;
            router.unlock_core();
        }
        call(ot.otPlatDnsUpstreamQueryDone, .{ router.instance, self.transaction, reply });
    }
};
