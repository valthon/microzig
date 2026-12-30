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
