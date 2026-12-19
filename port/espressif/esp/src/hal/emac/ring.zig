//! ESP32-P4 TRM v1.0 §57.4.3: chained enhanced descriptors.
const std = @import("std");
pub const rx_count = 32;
pub const tx_count = 8;
pub const buffer_size = 1536;
pub const frame_max = 1514;
pub const own: u32 = 1 << 31;
pub const tx_flags: u32 = (1 << 20) | (1 << 28) | (1 << 29); // TCH, FS, LS; CIC=0
pub const rx_control: u32 = (1 << 31) | (1 << 14) | buffer_size; // DIC, RCH

pub const Descriptor = extern struct {
    status: u32 = 0,
    control: u32 = 0,
    buffer: u32 = 0,
    next: u32 = 0,
    extended: u32 = 0,
    reserved: u32 = 0,
    timestamp_low: u32 = 0,
    timestamp_high: u32 = 0,
};

pub fn next(index: usize, count: usize) usize {
    return (index + 1) % count;
}

pub fn construct(desc: []volatile Descriptor, base: u32, buffers: u32, rx: bool) void {
    for (0..desc.len) |i| {
        // No OWN until the caller has prepared the corresponding cache lines.
        desc[i] = .{
            .status = if (rx) 0 else tx_flags,
            .control = if (rx) rx_control else 0,
            .buffer = buffers + @as(u32, @intCast(i * buffer_size)),
            .next = base + @as(u32, @intCast(next(i, desc.len) * @sizeOf(Descriptor))),
        };
    }
}

/// The barrier separates the ownership word from all other descriptor words.
pub fn acquire(desc: *volatile Descriptor, comptime fence: fn () void) bool {
    if (desc.status & own != 0) return false;
    fence();
    return true;
}
pub fn publish(desc: *volatile Descriptor, status: u32, comptime fence: fn () void) void {
    fence();
    desc.status = status | own;
}

pub fn rx_length(status: u32, capacity: usize) ?usize {
    if (status & (own | (1 << 15) | 0x300) != 0x300) return null;
    const length = (status >> 16) & 0x3fff;
    if (length < 18 or length > frame_max + 4 or length - 4 > capacity) return null;
    return length - 4;
}

pub const Check = enum { good, bad, unchecked };
pub fn checksum(status: u32, extended: u32) Check {
    // RDES0 bit 0 indicates extended status is valid. RDES4 bits 3/4
    // are IP header/payload error, bit 5 bypass, 6/7 IPv4/IPv6,
    // and 2:0 payload type (1 UDP, 2 TCP, 3 ICMP).
    if (status & (1 << 15) != 0) return .bad;
    if (status & 1 == 0) return .unchecked;
    if (extended & 0x18 != 0) return .bad;
    if (extended & 0x20 != 0 or extended & 0xc0 == 0) return .unchecked;
    return if (extended & 7 == 0 or extended & 7 > 3) .unchecked else .good;
}

pub fn pause(was_asserted: bool, enabled: bool, free: usize, pending: bool) bool {
    if (!enabled or !pending or free > 21) return false;
    return was_asserted or free < 10;
}

pub const TxQueue = struct {
    head: usize = 0,
    tail: usize = 0,
    pending: usize = 0,
    submitted: [tx_count]u64 = @splat(0),

    pub fn enqueue(self: *TxQueue, now: u64) void {
        std.debug.assert(self.pending < tx_count);
        self.submitted[self.head] = now;
        self.head = next(self.head, tx_count);
        self.pending += 1;
    }
    pub fn retire(self: *TxQueue) void {
        std.debug.assert(self.pending != 0);
        self.tail = next(self.tail, tx_count);
        self.pending -= 1;
    }
    pub fn expired(self: TxQueue, now: u64) bool {
        return self.pending != 0 and now - self.submitted[self.tail] >= 1000;
    }
};

test "enhanced rings chain the final slot back to the cached DMA base" {
    var desc: [rx_count]Descriptor = undefined;
    construct(&desc, 0x4ff20000, 0x4ff21000, true);
    try std.testing.expectEqual(32, @sizeOf(Descriptor));
    for (desc, 0..) |d, i| {
        try std.testing.expectEqual(0, d.status);
        try std.testing.expectEqual(rx_control, d.control);
        try std.testing.expectEqual(0x4ff21000 + i * buffer_size, d.buffer);
        try std.testing.expectEqual(0x4ff20000 + next(i, rx_count) * 32, d.next);
        try std.testing.expectEqual(0, d.extended);
    }
    construct(&desc, 0x4ff20000, 0x4ff21000, false);
    try std.testing.expectEqual(0, desc[0].status & (3 << 22));
    var queue: TxQueue = .{};
    for (0..tx_count) |i| {
        try std.testing.expectEqual(i, queue.head);
        queue.enqueue(i * 10);
    }
    try std.testing.expectEqual(0, queue.head);
    try std.testing.expect(queue.expired(1000));
    queue.retire();
    try std.testing.expect(!queue.expired(1000));
    queue.enqueue(1000);
    for (0..tx_count) |_| queue.retire();
    try std.testing.expectEqual(0, queue.pending);
}

test "rx status decode covers summary header payload bypass and payload type" {
    for (0..2) |summary| for (0..256) |extended| {
        const e: u32 = @intCast(extended);
        const status: u32 = 1 | (@as(u32, @intCast(summary)) << 15);
        const expected: Check = if (summary != 0 or e & 0x18 != 0) .bad else if (e & 0x20 != 0 or e & 0xc0 == 0 or e & 7 == 0 or e & 7 > 3) .unchecked else .good;
        try std.testing.expectEqual(expected, checksum(status, e));
    };
    try std.testing.expectEqual(Check.unchecked, checksum(0, 0xc2));
    const valid = (64 << 16) | 0x300;
    try std.testing.expectEqual(@as(?usize, 60), rx_length(valid, 60));
    for ([_]u32{ own, 1 << 15, 1 << 9, 1 << 8 }) |bit|
        try std.testing.expectEqual(null, rx_length(valid ^ bit, 1536));
    try std.testing.expectEqual(null, rx_length(valid, 59));
}

test "pause watermarks require negotiated pause and queued frames" {
    try std.testing.expect(pause(false, true, 9, true));
    try std.testing.expect(!pause(false, true, 10, true));
    try std.testing.expect(pause(true, true, 21, true));
    try std.testing.expect(!pause(true, true, 22, true));
    try std.testing.expect(!pause(true, false, 0, true));
    try std.testing.expect(!pause(true, true, 0, false));
}

const TestFence = struct {
    var descriptor: *volatile Descriptor = undefined;
    var calls: usize = 0;
    fn barrier() void {
        std.debug.assert(descriptor.status & own == 0);
        calls += 1;
    }
};
test "ownership handoff barriers and DMA return wrap across the ring" {
    var descriptors: [tx_count]Descriptor = undefined;
    construct(&descriptors, 0x4ff20000, 0x4ff21000, false);
    TestFence.calls = 0;
    for (0..tx_count * 3) |i| {
        const d = &descriptors[i % tx_count];
        TestFence.descriptor = d;
        try std.testing.expect(acquire(d, TestFence.barrier));
        d.control = 100;
        publish(d, tx_flags, TestFence.barrier);
        try std.testing.expect(!acquire(d, TestFence.barrier));
        try std.testing.expectEqual(100, d.control);
        d.status &= ~own; // simulated DMA completion
        try std.testing.expect(acquire(d, TestFence.barrier));
    }
    try std.testing.expectEqual(tx_count * 9, TestFence.calls);
}
