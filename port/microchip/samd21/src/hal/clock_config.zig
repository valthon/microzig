pub const Config = struct {
    source: enum { osc8m, dfll48m, dfll48m_usb } = .dfll48m,
    fine: u10 = 512,
    min_supply_mv: u16 = 2700,

    pub fn nominal_hz(config: Config) u32 {
        return if (config.source == .osc8m) 8_000_000 else 48_000_000;
    }

    /// The slow end of the oscillator's tolerance.
    pub fn minimum_hz(config: Config) u32 {
        // DS Tables 37-52 and 37-57.
        return if (config.source == .osc8m) 7_800_000 else 45_000_000;
    }

    pub fn maximum_hz(config: Config) u32 {
        // DS Tables 37-52 and 37-57.
        return if (config.source == .osc8m) 8_160_000 else 49_000_000;
    }
};

pub fn wait_states(comptime hz: u32, comptime supply_mv: u16) u2 {
    return comptime table_wait_states(hz, supply_mv) orelse
        @compileError("unsupported SAMD21 clock rate and min_supply_mv (DS Table 37-42)");
}

fn table_wait_states(hz: u32, supply_mv: u16) ?u2 {
    // DS Table 37-42 uses the selected operating frequency.
    if (supply_mv < 1620 or supply_mv > 3630 or hz == 0 or hz > 48_000_000)
        return null;
    if (supply_mv >= 2700) return if (hz <= 24_000_000) 0 else 1;
    return if (hz <= 14_000_000) 0 else if (hz <= 28_000_000) 1 else if (hz <= 42_000_000) 2 else 3;
}

/// The least supply for a CPU clock with this many wait states, or null if there is none.
pub fn least_supply_mv(hz: u32, states: u32) ?u16 {
    for ([_]u16{ 1620, 2700 }) |supply_mv| {
        if ((table_wait_states(hz, supply_mv) orelse return null) <= states) return supply_mv;
    }
    return null;
}

/// Slowest generator that an image may configure.
pub const min_generator_hz = 1_000;

/// Rate of a generator with DIVSEL = DIV1, where 0 also divides by one (DS 15.8.4).
pub fn generator_hz(source_hz: u32, divider: u8) u32 {
    return source_hz / @max(divider, 1);
}

test "flash timing table edges" {
    const expect = @import("std").testing.expectEqual;
    try expect(@as(?u2, 0), table_wait_states(14_000_000, 1620));
    try expect(@as(?u2, 1), table_wait_states(14_000_001, 2699));
    try expect(@as(?u2, 2), table_wait_states(28_000_001, 2699));
    try expect(@as(?u2, 3), table_wait_states(42_000_001, 2699));
    try expect(@as(?u2, 0), table_wait_states(24_000_000, 2700));
    try expect(@as(?u2, 1), table_wait_states(48_000_000, 3630));
    try expect(@as(?u2, null), table_wait_states(48_000_001, 2700));
    try expect(@as(?u2, null), table_wait_states(8_000_000, 1619));
    try expect(@as(?u2, null), table_wait_states(8_000_000, 3631));
}

test "the least supply of a clock rate falls with more wait states" {
    const expect = @import("std").testing.expectEqual;
    try expect(1620, least_supply_mv(8_000_000, 0));
    try expect(2700, least_supply_mv(14_000_001, 0));
    try expect(null, least_supply_mv(24_000_001, 0));
    try expect(2700, least_supply_mv(48_000_000, 1));
    try expect(2700, least_supply_mv(48_000_000, 2));
    try expect(1620, least_supply_mv(48_000_000, 3));
    try expect(1620, least_supply_mv(48_000_000, 15));
    try expect(null, least_supply_mv(48_000_001, 15));
}

test "the range of each oscillator contains its nominal rate" {
    const expect = @import("std").testing.expect;
    for ([_]Config{ .{}, .{ .source = .osc8m } }) |config| {
        try expect(config.minimum_hz() < config.nominal_hz());
        try expect(config.maximum_hz() > config.nominal_hz());
    }
}

test "a 32 kHz source takes dividers up to 32" {
    const std = @import("std");
    try std.testing.expectEqual(32_768, generator_hz(32_768, 0));
    try std.testing.expect(generator_hz(32_768, 32) >= min_generator_hz);
    try std.testing.expect(generator_hz(32_768, 33) < min_generator_hz);
}
