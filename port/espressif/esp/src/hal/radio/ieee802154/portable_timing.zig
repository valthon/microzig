//! Conversion at the C6 MAC register boundary. The reducer uses the same
//! rounding when allocating the terminal deadline, in SYSTIMER microseconds.
const std = @import("std");

// ESP-IDF v6.1.1 ieee802154_common_ll.h:set_ack_timeout/set_ed_duration,
// C6 soc/ieee802154_reg.h:ACK_TIMEOUT/ED_SCAN_DURATION, and dev.c:
// CCA_DETECTION_TIME. IEEE 802.15.4-2020 §6.3 gives 16 µs per C6 PHY symbol.
const symbol_us = 16;

pub const cca_us = 8 * symbol_us;

/// From ED_START to the energy detection: the receiver's ramp (ESP-IDF v6.1.1
/// esp_ieee802154_dev.h:IEEE802154_RX_RAMPUP_TIME_US).
pub const ed_ramp_us = 146;

/// An energy scan runs as detections of this length, 63 symbols
/// (docs/design/esp-ieee802154.md, "Energy scans in pieces").
pub const scan_piece_us = 63 * symbol_us;
/// The longest last piece: a piece and 512 us.
const scan_last_us = scan_piece_us + 512;

pub const ScanPiece = struct { duration: u32, last: bool };

/// The piece that starts with `rest` us of a scan left, or null when a
/// detection no longer fits.
pub inline fn scan_piece(rest: i64) ?ScanPiece {
    if (rest < cca_us) return null;
    return if (rest <= scan_last_us)
        .{ .duration = @intCast(@divTrunc(rest, symbol_us) * symbol_us), .last = true }
    else
        .{ .duration = scan_piece_us, .last = false };
}

pub inline fn symbols(us: u32) u32 {
    return us / symbol_us + @intFromBool(us % symbol_us != 0);
}

pub inline fn rounded_symbols_us(us: u32) u32 {
    return symbols(us) * symbol_us;
}

/// ESP-IDF v6.1.1 esp_ieee802154_timer.c:timer{0,1}_fire_at
/// uses elapsed microseconds directly in the 32-bit compare registers.
/// No sub-microsecond input reaches this boundary.
pub inline fn compare_us(now: u64, target: u64) ?u32 {
    const remaining: i64 = @bitCast(target -% now);
    if (remaining <= 0) return null;
    std.debug.assert(remaining <= std.math.maxInt(i32));
    return @intCast(remaining);
}

test "a scan piece is 63 symbols, and the last one takes at most 95" {
    try std.testing.expectEqual(@as(u32, 63), symbols(scan_piece_us));
    try std.testing.expectEqual(@as(?ScanPiece, null), scan_piece(-1));
    try std.testing.expectEqual(@as(?ScanPiece, null), scan_piece(127));
    for ([_]i64{ 128, 143, 144, 1520 }, [_]u16{ 128, 128, 144, 1520 }) |rest, duration|
        try std.testing.expectEqual(ScanPiece{ .duration = duration, .last = true }, scan_piece(rest).?);
    for ([_]i64{ 1521, 65_535_000 }) |rest|
        try std.testing.expectEqual(ScanPiece{ .duration = 1008, .last = false }, scan_piece(rest).?);
}

test "ED and ACK use whole symbols and timers use microseconds" {
    for ([_]u32{ 1, 16, 17, 128, 129, 65_535, 65_536, 65_535_000 }, [_]u32{ 1, 1, 2, 8, 9, 4096, 4096, 4_095_938 }) |us, count| {
        try std.testing.expectEqual(count, symbols(us));
        try std.testing.expectEqual(count * 16, rounded_symbols_us(us));
    }
    try std.testing.expectEqual(@as(u32, 8), symbols(cca_us));
    try std.testing.expectEqual(@as(u32, 54), symbols(864));
    try std.testing.expectEqual(@as(u32, 282), symbols(4512));
    try std.testing.expectEqual(@as(?u32, null), compare_us(100, 99));
    try std.testing.expectEqual(@as(?u32, null), compare_us(100, 100));
    try std.testing.expectEqual(@as(?u32, 1), compare_us(100, 101));
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(i32)), compare_us(0, std.math.maxInt(i32)));
    try std.testing.expectEqual(@as(?u32, 4), compare_us(std.math.maxInt(u64) - 1, 2));
}
