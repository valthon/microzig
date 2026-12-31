//! The way of a received frame from a Wi-Fi driver callback to lwIP's own task.
const c = @import("include.zig").c;

/// Copies the frame and queues it for `netif`. An error says that a pool or the queue is full.
///
/// This needs no TCP/IP core lock, and must not ask for it: the lock's owner can be sending through
/// the Wi-Fi task that runs this. The pools and the queue have their own short protection.
pub fn deliver(netif: *c.netif, bytes: []const u8) c.err_t {
    const packet = c.pbuf_alloc(c.PBUF_RAW, @intCast(bytes.len), c.PBUF_POOL) orelse return c.ERR_MEM;
    var result = c.pbuf_take(packet, bytes.ptr, @intCast(bytes.len));
    if (result == c.ERR_OK) result = netif.input.?(packet, netif);
    if (result != c.ERR_OK) _ = c.pbuf_free(packet);
    return result;
}

test "a frame reaches lwIP while the core lock is held" {
    const std = @import("std");
    var netif: c.netif = .{ .input = c.RxTest.input };
    c.RxTest.reset();
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    try std.testing.expectEqual(c.ERR_OK, deliver(&netif, "frame"));
    try std.testing.expectEqualStrings("frame", c.RxTest.received(&netif).?);
    try std.testing.expectEqual(@as(usize, 1), c.RxTest.in_use);
}

test "a frame that lwIP refuses gives its buffer back" {
    const std = @import("std");
    var netif: c.netif = .{ .input = c.RxTest.input };
    c.RxTest.reset();
    c.RxTest.queue_full = true;
    try std.testing.expectEqual(c.ERR_MEM, deliver(&netif, "frame"));
    try std.testing.expectEqual(@as(usize, 0), c.RxTest.in_use);
}

const std_atomic = @import("std").atomic;
pub fn charge(bytes: []const u8, len: u16) u32 {
    return if (bytes.len >= 54 and bytes[12] == 0x86 and bytes[13] == 0xdd and bytes[38] == 255 and bytes[39] & 15 >= 4) (@as(u32, len) + 255) / 256 else 0;
}
const Counter = std_atomic.Value(u32);
// The station runs outside the core lock and survives a router restart.
pub const Station = struct {
    outstanding: Counter = .init(0),
    phase: Counter = .init(0),
    filter: Counter = .init(0),
    queue: Counter = .init(0),
    buffer: Counter = .init(0),
    pub fn refuse(counter: *Counter, bytes: []const u8) void {
        if (bytes.len >= 40 and bytes[12] == 0x86 and bytes[13] == 0xdd and bytes[38] == 255) _ = counter.fetchAdd(1, .monotonic);
    }
};
pub fn post(station: *Station, netif: *c.netif, bytes: []const u8, comptime submit: anytype) c.err_t {
    if (bytes.len > 1514) {
        Station.refuse(&station.filter, bytes);
        return c.ERR_MEM;
    }
    const outstanding = &station.outstanding;
    var failure = &station.buffer;
    const len: u16 = @intCast(bytes.len);
    const cost = charge(bytes, len);
    const previous = outstanding.fetchAdd(cost, .monotonic);
    var posted = false;
    defer if (!posted) {
        _ = outstanding.fetchSub(cost, .monotonic);
        Station.refuse(failure, bytes);
    };
    if (previous + cost > 12) return c.ERR_MEM;
    const p = c.pbuf_alloc(c.PBUF_RAW, len, c.PBUF_POOL) orelse return c.ERR_MEM;
    defer if (!posted) {
        _ = c.pbuf_free(p);
    };
    const result = c.pbuf_take(p, bytes.ptr, len);
    if (result != c.ERR_OK) return result;
    failure = &station.queue;
    const status = submit(p, netif);
    posted = status == c.ERR_OK;
    return status;
}

test "multicast station input bounds stalled buffers even on a unicast MAC and refunds failed posts" {
    const std = @import("std");
    var frame: [1515]u8 = @splat(0);
    frame[12..14].* = .{ 0x86, 0xdd };
    frame[14] = 96;
    frame[38..40].* = .{ 255, 5 };
    var used: Station = .{ .outstanding = .init(7) };
    var n: c.netif = .{};
    c.RxTest.reset();
    try std.testing.expectEqual(c.ERR_MEM, post(&used, &n, frame[0..1514], c.RxTest.input));
    try std.testing.expectEqual(0, c.RxTest.in_use);
    used.outstanding.store(6, .monotonic);
    c.RxTest.queue_full = true;
    try std.testing.expectEqual(c.ERR_MEM, post(&used, &n, frame[0..1514], c.RxTest.input));
    try std.testing.expectEqual(6, used.outstanding.load(.monotonic));
    try std.testing.expectEqual(0, c.RxTest.in_use);
    c.RxTest.queue_full = false;
    try std.testing.expectEqual(c.ERR_MEM, post(&used, &n, &frame, c.RxTest.input));
    try std.testing.expectEqual(c.ERR_OK, post(&used, &n, frame[0..1514], c.RxTest.input));
    try std.testing.expectEqual(1, used.filter.load(.monotonic));
    try std.testing.expectEqual(1, used.queue.load(.monotonic));
    try std.testing.expectEqual(1, used.buffer.load(.monotonic));
    try std.testing.expectEqual(12, used.outstanding.load(.monotonic));
    c.RxTest.reset();
}
