const std = @import("std");

pub const frame_max = 1514;
pub const rx_buffer_size = 1524;

// RM §27.1.6.4.1, chained four-word descriptors.
pub const Descriptor = extern struct {
    status: u32 align(4),
    control: u32,
    buffer: u32,
    next: u32,
};

pub const own: u32 = 1 << 31;
pub const tx_chain: u32 = 1 << 20;
pub const rx_control: u32 = (1 << 31) | (1 << 14) | rx_buffer_size;

pub const ChecksumMode = enum(u2) { none = 0, ip_header = 1, full = 3 };
pub const ChecksumStatus = enum { good, bad, unchecked };

pub fn tx_status(mode: ChecksumMode) u32 {
    // FS and LS set, interrupt on completion disabled, DP and DC clear.
    return (1 << 28) | (1 << 29) | tx_chain | (@as(u32, @backingInt(mode)) << 22);
}

pub fn tx_length(len: usize) ?u11 {
    if (len < 14 or len > frame_max) return null;
    return @intCast(len);
}

pub fn rx_length(status: u32, capacity: usize) ?usize {
    const first_last = (1 << 9) | (1 << 8);
    const error_summary = 1 << 15;
    if (status & (own | error_summary | first_last) != first_last) return null;
    const length = (status >> 16) & 0x3fff;
    if (length < 14 + 4 or length > frame_max + 4 or length - 4 > capacity) return null;
    return length - 4;
}

pub fn checksum_status(status: u32) ChecksumStatus {
    // RM Table 27-18, FT-first column order.
    if (status & (1 << 5) == 0) return .unchecked;
    return if (status & ((1 << 7) | 1) == 0) .good else .bad;
}

pub fn next(index: usize, count: usize) usize {
    return (index + 1) % count;
}

pub fn RxCursor(comptime count: usize) type {
    return struct {
        index: usize = 0,
        remaining: usize = count,

        const Self = @This();

        /// Consume a returned descriptor, including one whose frame is dropped.
        /// False ends the batch even if DMA filled an earlier descriptor again.
        pub fn consume(self: *Self) bool {
            self.index = next(self.index, count);
            self.remaining -= 1;
            if (self.remaining != 0) return true;
            self.end_batch();
            return false;
        }

        pub fn end_batch(self: *Self) void {
            self.remaining = count;
        }
    };
}

/// The oldest frame may stay with the DMA this long before the link is
/// recovered. It is timed from queueing, so it covers the oldest frame
/// waiting behind the other queued frame: two frames on a busy half-duplex
/// link, each up to the 500 ms transmitter stop limit in eth.zig.
pub const tx_expiry_ms = 1000;

pub fn TxQueue(comptime count: usize) type {
    return struct {
        head: usize = 0,
        tail: usize = 0,
        pending: usize = 0,
        submitted: [count]u64 = @splat(0),

        const Self = @This();

        pub fn slot(self: Self) ?usize {
            return if (self.pending == count) null else self.head;
        }

        pub fn enqueue(self: *Self, now: u64) void {
            self.submitted[self.head] = now;
            self.head = next(self.head, count);
            self.pending += 1;
        }

        pub fn retire(self: *Self) void {
            self.tail = next(self.tail, count);
            self.pending -= 1;
        }

        pub fn expired(self: Self, now: u64) bool {
            return self.pending != 0 and now - self.submitted[self.tail] >= tx_expiry_ms;
        }
    };
}

/// Whether a frame is multicast, broadcast or for `address`.
pub fn addressed_to(frame: []const u8, address: *const [6]u8) bool {
    return frame[0] & 1 != 0 or std.mem.eql(u8, frame[0..6], address);
}

test "short frames are accepted" {
    try std.testing.expectEqual(@as(?u11, 14), tx_length(14));
    try std.testing.expectEqual(@as(?u11, 42), tx_length(42));
    try std.testing.expectEqual(@as(?u11, frame_max), tx_length(frame_max));
    try std.testing.expectEqual(null, tx_length(13));
    try std.testing.expectEqual(null, tx_length(frame_max + 1));
    try std.testing.expectEqual(@as(u32, 0x30500000), tx_status(.ip_header));
    try std.testing.expectEqual(@as(u32, 0x30d00000), tx_status(.full));
    try std.testing.expectEqual(@as(u32, 0x30100000), tx_status(.none));
}

test "RX delivers one complete frame and removes only the FCS" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Descriptor));
    try std.testing.expectEqual(@as(usize, 4), @alignOf(Descriptor));
    try std.testing.expectEqual(@as(u32, 0x800045f4), rx_control);
    try std.testing.expectEqual(@as(usize, 0), next(3, 4));
    const valid = (64 << 16) | (1 << 9) | (1 << 8);
    try std.testing.expectEqual(@as(?usize, 60), rx_length(valid, 60));
    try std.testing.expectEqual(null, rx_length(valid, 59));
    try std.testing.expectEqual(null, rx_length(valid | own, frame_max));
    try std.testing.expectEqual(null, rx_length(valid | (1 << 15), frame_max));
    try std.testing.expectEqual(null, rx_length(valid ^ (1 << 9), frame_max));
    try std.testing.expectEqual(null, rx_length(valid ^ (1 << 8), frame_max));
    try std.testing.expectEqual(null, rx_length((17 << 16) | 0x300, frame_max));
    try std.testing.expectEqual(null, rx_length(((frame_max + 5) << 16) | 0x300, rx_buffer_size));
}

test "RX checksum status follows the FT-first table" {
    for (0..8) |i| {
        const status: u32 = (if (i & 4 != 0) @as(u32, 1 << 5) else 0) |
            (if (i & 2 != 0) @as(u32, 1 << 7) else 0) | @as(u32, @intCast(i & 1));
        const expected: ChecksumStatus = if (i < 4) .unchecked else if (i == 4) .good else .bad;
        try std.testing.expectEqual(expected, checksum_status(status));
    }
}

test "TX stays FIFO when full and the oldest deadline wraps with the ring" {
    var queue: TxQueue(2) = .{};
    try std.testing.expectEqual(@as(?usize, 0), queue.slot());
    queue.enqueue(1000);
    try std.testing.expectEqual(@as(?usize, 1), queue.slot());
    queue.enqueue(1800);
    try std.testing.expectEqual(null, queue.slot());
    try std.testing.expect(!queue.expired(1999));
    try std.testing.expect(queue.expired(2000));
    queue.retire();
    try std.testing.expectEqual(@as(?usize, 0), queue.slot());
    try std.testing.expect(!queue.expired(2000));
    queue.enqueue(2000);
    try std.testing.expectEqual(@as(usize, 1), queue.tail);
    try std.testing.expect(queue.expired(2800));
    queue.retire();
    try std.testing.expectEqual(@as(usize, 0), queue.tail);
    try std.testing.expect(!queue.expired(2999));
    try std.testing.expect(queue.expired(3000));
    queue.retire();
    try std.testing.expect(!queue.expired(3010));
}

test "RX batch stops after one ring and resets on an early stop" {
    var rx: RxCursor(4) = .{};
    for (0..3) |i| {
        try std.testing.expectEqual(i, rx.index);
        try std.testing.expect(rx.consume());
    }
    try std.testing.expect(!rx.consume());
    try std.testing.expectEqual(0, rx.index);

    try std.testing.expect(rx.consume());
    rx.end_batch();
    for (0..3) |_| try std.testing.expect(rx.consume());
    try std.testing.expect(!rx.consume());
    try std.testing.expectEqual(1, rx.index);
}

test "unicast frames for other addresses are refused" {
    const own_address = [6]u8{ 0x38, 0x3b, 0x26, 1, 2, 3 };
    try std.testing.expect(addressed_to(&own_address, &own_address));
    try std.testing.expect(addressed_to(&@as([6]u8, @splat(0xff)), &own_address));
    try std.testing.expect(addressed_to(&.{ 0x01, 0, 0x5e, 0, 0, 1 }, &own_address));
    try std.testing.expect(!addressed_to(&.{ 0x38, 0x3b, 0x26, 1, 2, 4 }, &own_address));
}
