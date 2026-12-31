//! Measuring ranges of the C3, C6 and H2 die temperature sensor. An analog DAC selects the range, and
//! the radio library changes it when the die leaves the current one (libphy `phy_get_tsens_value`), so
//! a reading must be converted with the range that the DAC holds.
const std = @import("std");

/// DAC codes of ESP-IDF v6.1.1 esp_hal_ana_conv/esp32{c3,c6,h2}/temperature_sensor_periph.c, which are
/// the same on the three chips and in libphy.
pub const Range = enum(u4) {
    /// 50..125 °C.
    hot = 5,
    /// 20..100 °C.
    warm = 7,
    /// -10..80 °C.
    default = 15,
    /// -30..50 °C.
    cool = 11,
    /// -40..20 °C.
    cold = 10,

    /// ESP32-C3 TRM v1.4 §34.3.3, ESP32-C6 TRM v1.2 §39.3.3, and temperature_sensor_ll.h for the H2.
    pub fn celsius(self: Range, raw: u8) f32 {
        const offset: f32 = switch (self) {
            .hot => -2,
            .warm => -1,
            .default => 0,
            .cool => 1,
            .cold => 2,
        };
        return 0.4386 * @as(f32, @floatFromInt(raw)) - 27.88 * offset - 20.52;
    }
};

/// `dac` is null if the analog bus is unavailable or did not answer.
pub const Sample = struct { dac: ?u4, raw: u8 };

/// Read a sensor whose range another user can change at any time. `settled` holds the range of the last
/// reading, which also stands in for a range that cannot be read. `Env` provides, as declarations:
/// - `settle_us: u64`, the time that the output needs to follow a range change;
/// - `sample() Sample`, the range and the output taken together;
/// - `sleep_us(u64) void`.
pub fn read(comptime Env: type, settled: *Range) f32 {
    var seen = settled.*;
    while (true) {
        const sample = Env.sample();
        const range = if (sample.dac) |dac| std.enums.fromInt(Range, dac) orelse seen else seen;
        if (range == seen) {
            settled.* = seen;
            return range.celsius(sample.raw);
        }
        seen = range;
        Env.sleep_us(Env.settle_us);
    }
}

test "a range change moves the output by one step, not the temperature" {
    // The same 37.65 °C in three ranges.
    try std.testing.expectApproxEqAbs(@as(f32, 37.65), Range.default.celsius(133), 0.25);
    try std.testing.expectApproxEqAbs(@as(f32, 37.65), Range.warm.celsius(69), 0.25);
    try std.testing.expectApproxEqAbs(@as(f32, 37.65), Range.cool.celsius(196), 0.25);
    // Every range covers its documented limits.
    for ([_]Range{ .hot, .warm, .default, .cool, .cold }, [_]f32{ 50, 20, -10, -30, -40 }, [_]f32{ 125, 100, 80, 50, 20 }) |range, low, high| {
        try std.testing.expect(range.celsius(0) <= low);
        try std.testing.expect(range.celsius(255) >= high);
    }
}

/// A die at a fixed temperature. The output follows a range change `settle_us` later.
const TestEnv = struct {
    /// Unlike any chip's.
    pub const settle_us = 1234;

    var now: u64 = 0;
    var dac: u4 = 15;
    var changed_at: u64 = 0;
    var old_raw: u8 = 0;
    var slept: u64 = 0;
    /// Range changes that another user makes during the coming waits.
    var pending: []const u4 = &.{};
    var fail = false;
    /// The register holds a code that selects no range.
    var unreadable = false;

    fn reset() void {
        now = 1_000_000;
        dac = 15;
        changed_at = 0;
        old_raw = 0;
        slept = 0;
        pending = &.{};
        fail = false;
        unreadable = false;
    }

    fn settled_raw(code: u4) u8 {
        return switch (code) {
            7 => 69,
            15 => 133,
            11 => 196,
            else => 0,
        };
    }

    fn change(code: u4) void {
        old_raw = settled_raw(dac);
        dac = code;
        changed_at = now;
    }

    fn sample() Sample {
        return .{ .dac = if (fail) null else if (unreadable) 0 else dac, .raw = if (now - changed_at < TestEnv.settle_us) old_raw else settled_raw(dac) };
    }

    fn sleep_us(us: u64) void {
        if (pending.len != 0) {
            change(pending[0]);
            pending = pending[1..];
        }
        now += us;
        slept += us;
    }
};

test "a reading follows a range change of the radio library" {
    TestEnv.reset();
    var settled: Range = .default;
    for ([_]u4{ 7, 15, 11, 15 }) |code| {
        TestEnv.change(code);
        try std.testing.expectApproxEqAbs(@as(f32, 37.65), read(TestEnv, &settled), 0.25);
    }
}

test "a reading waits again when the range changes during its wait" {
    TestEnv.reset();
    var settled: Range = .default;
    TestEnv.change(7);
    TestEnv.pending = &.{11};
    try std.testing.expectApproxEqAbs(@as(f32, 37.65), read(TestEnv, &settled), 0.25);
    try std.testing.expectEqual(Range.cool, settled);
}

test "a reading in an unchanged range does not wait" {
    TestEnv.reset();
    var settled: Range = .default;
    _ = read(TestEnv, &settled);
    try std.testing.expectEqual(@as(u64, 0), TestEnv.slept);
    TestEnv.change(7);
    _ = read(TestEnv, &settled);
    TestEnv.slept = 0;
    _ = read(TestEnv, &settled);
    try std.testing.expectEqual(@as(u64, 0), TestEnv.slept);
}

test "a range that cannot be read is taken as unchanged" {
    TestEnv.reset();
    var settled: Range = .default;
    TestEnv.change(7);
    _ = read(TestEnv, &settled);
    TestEnv.fail = true;
    try std.testing.expectApproxEqAbs(@as(f32, 37.65), read(TestEnv, &settled), 0.25);
    TestEnv.fail = false;
    TestEnv.unreadable = true;
    try std.testing.expectApproxEqAbs(@as(f32, 37.65), read(TestEnv, &settled), 0.25);
    try std.testing.expectEqual(Range.warm, settled);
}
