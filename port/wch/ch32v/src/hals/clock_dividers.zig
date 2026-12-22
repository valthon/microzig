const std = @import("std");

// RM §3.4.2. Express the divisors as arithmetic so flash-busy clock
// reads have no constant tables for the compiler to place in flash.
pub fn source_uses_hse(sws: u2, pll_uses_hse: bool) bool {
    return sws == 1 or (sws == 2 and pll_uses_hse);
}

test "clock handoff needs the crystal rate for direct and PLL-fed HSE" {
    try std.testing.expect(source_uses_hse(1, false));
    try std.testing.expect(source_uses_hse(2, true));
    try std.testing.expect(!source_uses_hse(0, true));
    try std.testing.expect(!source_uses_hse(2, false));
}

pub inline fn ahb_shift(bits: u4) u4 {
    if (bits < 8) return 0;
    return bits - 7 + @as(u4, @intFromBool(bits >= 12));
}

pub inline fn ahb_frequency(sysclk: u32, bits: u4) u32 {
    const shift = ahb_shift(bits);
    const remainder_mask = (@as(u32, 1) << shift) - 1;
    return (sysclk >> shift) + @as(u32, @intFromBool(sysclk & remainder_mask != 0));
}

pub inline fn apb_shift(bits: u3) u3 {
    return if (bits < 4) 0 else bits - 3;
}

pub inline fn adc_divisor(bits: u2) u32 {
    return (@as(u32, bits) + 1) * 2;
}

pub inline fn main_multiplier_twice(bits: u4, connectivity: bool) u32 {
    const regular = 2 * (@as(u32, bits) + 2);
    if (connectivity) {
        if (bits == 0) return 36;
        if (bits == 13) return 13;
        return regular - @as(u32, @intFromBool(bits >= 14)) * 2;
    }
    return regular + @as(u32, @intFromBool(bits == 15)) * 2;
}

/// Select an exact PLL encoding for the configured HSE input path.
pub fn hse_multiplier(hse: u32, target: u32, input_divisor: u3, connectivity: bool) ?u4 {
    for (0..16) |index| {
        const bits: u4 = @intCast(index);
        if (@as(u64, hse) * main_multiplier_twice(bits, connectivity) ==
            2 * @as(u64, target) * input_divisor) return bits;
    }
    return null;
}

test "PLL presets use the selected HSE divider and reject inexact rates" {
    try std.testing.expectEqual(@as(?u4, 10), hse_multiplier(16_000_000, 48_000_000, 4, false));
    try std.testing.expectEqual(@as(?u4, 15), hse_multiplier(32_000_000, 144_000_000, 4, false));
    try std.testing.expectEqual(null, hse_multiplier(16_000_000, 144_000_000, 4, false));
    try std.testing.expectEqual(@as(?u4, 2), hse_multiplier(12_000_000, 48_000_000, 1, false));
    try std.testing.expectEqual(@as(?u4, 0), hse_multiplier(8_000_000, 144_000_000, 1, true));
    try std.testing.expectEqual(null, hse_multiplier(25_000_000, 48_000_000, 1, true));
}

// RM §3.4.12. Keep the fractional multipliers as ratios and round once,
// after the final stage. Round up so a fractional Hz cannot hide an
// access clock above the flash limit.
pub inline fn connectivity_hse_pll(
    hse: u32,
    main_twice: u32,
    prediv1: u4,
    from_pll2: bool,
    prediv2: u4,
    pll2_bits: u4,
) u32 {
    var numerator = @as(u64, hse) * main_twice;
    var denominator = 2 * (@as(u32, prediv1) + 1);
    if (from_pll2) {
        const pll2_twice = if (pll2_bits < 2)
            @as(u32, 5) + 20 * @as(u32, pll2_bits)
        else
            2 * (@as(u32, pll2_bits) + 2) + 6 * @as(u32, @intFromBool(pll2_bits == 15));
        numerator *= pll2_twice;
        denominator *= 2 * (@as(u32, prediv2) + 1);
    }
    return @intCast(@min((numerator + denominator - 1) / denominator, std.math.maxInt(u32)));
}

test "prescalers cover every hardware encoding" {
    const ahb = [_]u4{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 6, 7, 8, 9 };
    for (ahb, 0..) |shift, bits| try std.testing.expectEqual(shift, ahb_shift(@intCast(bits)));
    try std.testing.expectEqual(60_000_001, ahb_frequency(120_000_001, 8));
    const apb = [_]u3{ 0, 0, 0, 0, 1, 2, 3, 4 };
    for (apb, 0..) |shift, bits| try std.testing.expectEqual(shift, apb_shift(@intCast(bits)));
    for ([_]u32{ 2, 4, 6, 8 }, 0..) |divisor, bits| try std.testing.expectEqual(divisor, adc_divisor(@intCast(bits)));
}

test "connectivity PLL decodes PLL2, direct HSE and fractional multipliers" {
    try std.testing.expectEqual(72_000_000, connectivity_hse_pll(8_000_000, main_multiplier_twice(4, true), 3, true, 0, 4));
    try std.testing.expectEqual(48_000_000, connectivity_hse_pll(8_000_000, main_multiplier_twice(4, true), 0, false, 0, 0));
    try std.testing.expectEqual(144_000_000, connectivity_hse_pll(8_000_000, main_multiplier_twice(0, true), 0, false, 0, 0));
    try std.testing.expectEqual(52_000_000, connectivity_hse_pll(8_000_000, main_multiplier_twice(13, true), 0, false, 0, 0));
    try std.testing.expectEqual(41_666_667, connectivity_hse_pll(8_000_000, main_multiplier_twice(3, true), 0, true, 11, 1));
    try std.testing.expectEqual(36, main_multiplier_twice(15, false));
    try std.testing.expectEqual(80_000_000, connectivity_hse_pll(8_000_000, 4, 0, true, 3, 15));
}

pub const Usbpre11HseDivider = enum { div2, div4 };

pub fn hse_pll_denominator(divided_hse: bool, usbpre: u2, xtpre: u1, startup_divider: ?Usbpre11HseDivider) ?u32 {
    const input_divisor: u32 = if (usbpre == 3)
        switch (startup_divider orelse return null) {
            .div2 => 2,
            .div4 => 4,
        }
    else if (divided_hse) 4 else 1;
    return (2 * input_divisor) << xtpre;
}

test "startup HSE PLL uses the actual USBPRE=11 lot divider" {
    try std.testing.expectEqual(@as(?u32, 4), hse_pll_denominator(true, 3, 0, .div2));
    try std.testing.expectEqual(@as(?u32, 8), hse_pll_denominator(true, 3, 0, .div4));
    try std.testing.expectEqual(null, hse_pll_denominator(true, 3, 0, null));
    try std.testing.expectEqual(@as(?u32, 8), hse_pll_denominator(true, 0, 0, null));
}
