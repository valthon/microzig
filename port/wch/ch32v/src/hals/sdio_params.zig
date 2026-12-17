const std = @import("std");

pub const DataPins = enum { auto, pc8_pc9, pb14_pb15 };
pub const Route = enum { pc8_pc9, pb14_pb15 };

pub fn route_for(pins: DataPins, ethmac_enabled: bool) error{PinsRoutedToEthernet}!Route {
    return switch (pins) {
        .auto => if (ethmac_enabled) .pb14_pb15 else .pc8_pc9,
        .pc8_pc9 => if (ethmac_enabled) error.PinsRoutedToEthernet else .pc8_pc9,
        .pb14_pb15 => .pb14_pb15,
    };
}

pub const Clock = struct {
    divider: u8,
    hz: u32,
    timer_hz: u32,
};

// RM §28.6.2. Round the divider up so the physical frequency never exceeds max_hz.
pub fn clock_for(hclk: u32, max_hz: u32) error{UnsupportedClock}!Clock {
    if (hclk == 0 or max_hz == 0) return error.UnsupportedClock;
    const divisor = @max(3, (@as(u64, hclk) + max_hz - 1) / max_hz);
    if (divisor > 257) return error.UnsupportedClock;
    return .{
        .divider = @intCast(divisor - 2),
        .hz = @intCast(hclk / divisor),
        // Round up for timer budgets and down for idle clock waits.
        .timer_hz = @intCast((hclk + divisor - 1) / divisor),
    };
}

// At the highest supported HCLK (102.8 MHz), 160 × 750 ms at HCLK/3
// fits the 32-bit DTIMER as well as the 16-bit word count.
pub const max_blocks = 160;

pub const Transfer = struct {
    words: u16,
    block_shift: u4,
    timer: u32,
};

// RM §§11.3.4, 28.6.7–9. Round the timer up to cover a fractional cycle.
pub fn transfer_for(bytes: usize, block_bytes: u16, timeout_us: u64, clock_hz: u32) error{IoError}!Transfer {
    const shift: u4 = switch (block_bytes) {
        8 => 3,
        64 => 6,
        512 => 9,
        else => return error.IoError,
    };
    if (bytes == 0 or bytes % block_bytes != 0 or bytes / block_bytes > max_blocks)
        return error.IoError;
    if (clock_hz == 0 or timeout_us == 0) return error.IoError;
    const product = std.math.mul(u64, timeout_us, clock_hz) catch return error.IoError;
    if (product > @as(u64, std.math.maxInt(u32)) * 1_000_000) return error.IoError;
    return .{
        .words = @intCast(bytes / 4),
        .block_shift = shift,
        .timer = @intCast((product + 999_999) / 1_000_000),
    };
}

test "all combinations of SD pin preference and ETHMACEN" {
    const expect = std.testing.expectEqual;
    try expect(.pc8_pc9, try route_for(.auto, false));
    try expect(.pb14_pb15, try route_for(.auto, true));
    try expect(.pc8_pc9, try route_for(.pc8_pc9, false));
    try std.testing.expectError(error.PinsRoutedToEthernet, route_for(.pc8_pc9, true));
    try expect(.pb14_pb15, try route_for(.pb14_pb15, false));
    try expect(.pb14_pb15, try route_for(.pb14_pb15, true));
}

test "divider limits and YD board speeds" {
    const expect = std.testing.expectEqual;
    try expect(Clock{ .divider = 238, .hz = 400_000, .timer_hz = 400_000 }, try clock_for(96_000_000, 400_000));
    try expect(Clock{ .divider = 2, .hz = 24_000_000, .timer_hz = 24_000_000 }, try clock_for(96_000_000, 25_000_000));
    try expect(Clock{ .divider = 1, .hz = 32_000_000, .timer_hz = 32_000_000 }, try clock_for(96_000_000, 50_000_000));
    try expect(Clock{ .divider = 255, .hz = 400_000, .timer_hz = 400_000 }, try clock_for(102_800_000, 400_000));
    try expect(Clock{ .divider = 239, .hz = 398_340, .timer_hz = 398_341 }, try clock_for(96_000_001, 400_000));
    for ([_]u32{ 0, 102_800_001, 144_000_000 }) |hclk|
        try std.testing.expectError(error.UnsupportedClock, clock_for(hclk, 400_000));
    try std.testing.expectError(error.UnsupportedClock, clock_for(96_000_000, 0));
}

test "each divider is the fastest possible without exceeding the request" {
    const hclk = 96_000_000;
    for (1..256) |divider| {
        const divisor: u32 = @intCast(divider + 2);
        const requested = (hclk + divisor - 1) / divisor;
        const result = try clock_for(hclk, requested);
        try std.testing.expectEqual(divider, result.divider);
        try std.testing.expect(result.hz * divisor <= hclk);
        try std.testing.expect(result.timer_hz * divisor >= hclk);
    }
}

test "transfer arithmetic for SCR, switch status and block I/O" {
    const expect = std.testing.expectEqual;
    const bad = std.testing.expectError;
    try expect(Transfer{ .words = 2, .block_shift = 3, .timer = 40_000 }, try transfer_for(8, 8, 100_000, 400_000));
    try expect(Transfer{ .words = 16, .block_shift = 6, .timer = 41 }, try transfer_for(64, 64, 101, 400_000));
    try expect(Transfer{ .words = 128, .block_shift = 9, .timer = 2_400_000 }, try transfer_for(512, 512, 100_000, 24_000_000));
    try expect(Transfer{ .words = 20_480, .block_shift = 9, .timer = 4_112_000_040 }, try transfer_for(max_blocks * 512, 512, max_blocks * 750_000, 34_266_667));
    for ([_]usize{ 0, 513, (max_blocks + 1) * 512 }) |bytes|
        try bad(error.IoError, transfer_for(bytes, 512, 100_000, 24_000_000));
    try bad(error.IoError, transfer_for(16, 16, 100_000, 400_000));
    try bad(error.IoError, transfer_for(512, 512, 0, 32_000_000));
    try bad(error.IoError, transfer_for(512, 512, 750_000, 0));
    try bad(error.IoError, transfer_for(512, 512, 150_000_000, 32_000_000));
    try bad(error.IoError, transfer_for(512, 512, std.math.maxInt(u64), 32_000_000));
}
