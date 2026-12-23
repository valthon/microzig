//! Conversion at the C6 MAC register boundary. The reducer uses the same
//! rounding when allocating the terminal deadline, in SYSTIMER microseconds.
const std = @import("std");

// ESP-IDF v6.1.1 ieee802154_common_ll.h:set_ack_timeout/set_ed_duration,
// C6 soc/ieee802154_reg.h:ACK_TIMEOUT/ED_SCAN_DURATION, and dev.c:
// CCA_DETECTION_TIME. IEEE 802.15.4-2020 §6.3 gives 16 µs per C6 PHY symbol.
const symbol_us = 16;

pub const cca_us = 8 * symbol_us;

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
