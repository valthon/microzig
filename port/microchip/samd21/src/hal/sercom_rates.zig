//! Baud and timing arithmetic of the SERCOM drivers. Pure, for use at comptime and in host tests.
//! "DS" is DS40001882L.
//!
//! Results of `@min` and `@max` have explicit types, since at comptime these narrow to the value.
const std = @import("std");

/// A SERCOM core clock. The rate can be anywhere up to `max_hz`, and `nominal_hz` is its name.
pub const Clock = struct { nominal_hz: u32, max_hz: u32 };

pub const Error = error{ TooFast, TooSlow };

pub const SPI_Step = struct {
    baud: u8,
    nominal_hz: u32,
};

/// DS Table 37-67.
const spi_min_period_ps = 84_000;

/// The fastest step that is not above the request and that the pins allow. The nominal rate is
/// `f / (2 * (baud + 1))` (DS Table 25-2).
pub fn spi_step(clock: Clock, requested_hz: u32) error{TooSlow}!SPI_Step {
    const ps_per_s = 1_000_000_000_000;
    const for_pins = div_ceil(spi_min_period_ps * @as(u64, clock.max_hz), 2 * ps_per_s);
    const for_request = if (requested_hz == 0) return error.TooSlow else div_ceil(clock.nominal_hz, 2 * @as(u64, requested_hz));
    const divider: u64 = @max(for_pins, for_request);
    if (divider > 256) return error.TooSlow;
    return .{ .baud = @intCast(divider - 1), .nominal_hz = @intCast(clock.nominal_hz / (2 * divider)) };
}

pub const I2C_Timing = struct {
    baud: u8,
    baud_low: u8,

    /// `TLOW` and `THIGH` in clock cycles (DS 28.6.2.4.1).
    pub fn low_cycles(timing: I2C_Timing) u32 {
        return @as(u32, timing.baud_low) + 5;
    }

    pub fn high_cycles(timing: I2C_Timing) u32 {
        return @as(u32, timing.baud) + 5;
    }

    /// The bus rate at a clock rate and a rise time (DS 28.6.2.4.1).
    pub fn bus_hz(timing: I2C_Timing, clock_hz: u32, rise_ns: u32) u32 {
        const cycles_e9 = @as(u64, timing.low_cycles() + timing.high_cycles()) * 1_000_000_000 + @as(u64, clock_hz) * rise_ns;
        return @intCast(@as(u128, clock_hz) * 1_000_000_000 / cycles_e9);
    }
};

/// The high time gets its minimum and the low time the rest, so that data has the most time to
/// settle. Holds at the fastest clock and without any rise time.
pub fn i2c_timing(clock: Clock, requested_hz: u32) Error!I2C_Timing {
    // UM10204 Table 11.
    const min_high_ns: u64, const min_low_ns: u64 = if (requested_hz <= 100_000)
        .{ 4_000, 4_700 }
    else if (requested_hz <= 400_000)
        .{ 600, 1_300 }
    else
        return error.TooFast;
    if (requested_hz == 0) return error.TooSlow;
    const period = div_ceil(clock.max_hz, requested_hz);
    const high: u64 = @max(div_ceil(min_high_ns * clock.max_hz, 1_000_000_000), 5);
    const low: u64 = @max(div_ceil(min_low_ns * clock.max_hz, 1_000_000_000), period -| high, 6);
    // Both fields have 8 bits.
    const longest = 255 + 5;
    const low_cycles: u64 = @min(low, longest);
    const high_cycles: u64 = @max(high, period -| low_cycles);
    if (high_cycles > longest) return error.TooSlow;
    return .{ .baud = @intCast(high_cycles - 5), .baud_low = @intCast(low_cycles - 5) };
}

/// Sixteen samples per bit.
pub const UART_Baud = struct {
    setting: union(enum) {
        /// `SAMPR` 0.
        arithmetic: u16,
        /// `SAMPR` 1.
        fractional: packed struct(u16) { baud: u13, eighths: u3 },
    },
    /// Of the actual rate against the request, in parts per million.
    error_ppm: i32,
};

/// The more exact of the two settings of DS Table 25-2.
pub fn uart_baud(clock: Clock, requested_hz: u32) error{ TooFast, TooSlow, Inexact }!UART_Baud {
    const f: i128 = clock.nominal_hz;
    const wanted: i128 = requested_hz;
    if (wanted == 0) return error.TooSlow;
    if (wanted * 16 > f) return error.TooFast;

    // f / 16 * steps / 65536, with steps = 65536 - BAUD.
    const steps = div_round(wanted << 20, f);
    const arithmetic_ppb: ?i128 = if (steps == 0) null else div_round(f * steps * 1_000_000_000, wanted << 20) - 1_000_000_000;
    // f / (16 * eighths / 8), with eighths = 8 * BAUD + FP.
    const eighths = div_round(f, 2 * wanted);
    const fractional_ppb: ?i128 = if (eighths > std.math.maxInt(u16)) null else div_round(f * 1_000_000_000, 2 * eighths * wanted) - 1_000_000_000;

    const use_arithmetic = if (arithmetic_ppb) |arithmetic|
        if (fractional_ppb) |fractional| @abs(arithmetic) <= @abs(fractional) else true
    else
        false;
    const ppb = (if (use_arithmetic) arithmetic_ppb else fractional_ppb) orelse return error.TooSlow;
    if (@abs(ppb) > 10_000_000) return error.Inexact;
    return .{
        .setting = if (use_arithmetic)
            .{ .arithmetic = @intCast(65536 - steps) }
        else
            .{ .fractional = .{ .baud = @intCast(@divFloor(eighths, 8)), .eighths = @intCast(@mod(eighths, 8)) } },
        .error_ppm = @intCast(div_round(ppb, 1_000)),
    };
}

fn div_ceil(a: u64, b: u64) u64 {
    return (a + b - 1) / b;
}

fn div_round(a: i128, b: i128) i128 {
    return @divFloor(2 * a + b, 2 * b);
}

const testing = std.testing;
// DS Tables 37-52 and 37-57.
const dfll: Clock = .{ .nominal_hz = 48_000_000, .max_hz = 49_000_000 };
const osc8m: Clock = .{ .nominal_hz = 8_000_000, .max_hz = 8_160_000 };

test "SPI steps" {
    const Case = struct { Clock, u32, u8, u32 };
    for ([_]Case{
        .{ dfll, 50_000_000, 2, 8_000_000 },
        .{ dfll, 8_000_000, 2, 8_000_000 },
        .{ dfll, 7_999_999, 3, 6_000_000 },
        .{ dfll, 5_000_000, 4, 4_800_000 },
        .{ dfll, 4_000_000, 5, 4_000_000 },
        // The NeoPixels.
        .{ dfll, 3_000_000, 7, 3_000_000 },
        .{ dfll, 93_750, 255, 93_750 },
        .{ osc8m, 50_000_000, 0, 4_000_000 },
        .{ osc8m, 3_000_000, 1, 2_000_000 },
    }) |case| {
        const clock, const requested, const baud, const hz = case;
        const step = try spi_step(clock, requested);
        try testing.expectEqual(baud, step.baud);
        try testing.expectEqual(hz, step.nominal_hz);
    }
    try testing.expectError(error.TooSlow, spi_step(dfll, 93_749));
    try testing.expectError(error.TooSlow, spi_step(dfll, 0));
}

test "no SPI step is shorter than the pins allow, or faster than the request" {
    for ([_]Clock{ dfll, osc8m }) |clock| {
        var requested: u32 = 100_000;
        while (requested < 60_000_000) : (requested += 37_003) {
            const step = try spi_step(clock, requested);
            try testing.expect(step.nominal_hz <= requested);
            const period_ps = 2 * (@as(u64, step.baud) + 1) * 1_000_000_000_000 / clock.max_hz;
            try testing.expect(period_ps >= 84_000);
        }
    }
}

test "I2C settings and rates of the design doc" {
    const Case = struct { Clock, u32, u32, u8, u8, [4]u32 };
    // The rates are for 0, 215 and 300 ns of rise time, then 300 ns at the slowest clock (DS Tables
    // 37-52, 37-57 and 37-68).
    for ([_]Case{
        .{ dfll, 45_000_000, 400_000, 25, 88, .{ 390, 360, 349, 330 } },
        .{ dfll, 45_000_000, 100_000, 225, 255, .{ 98, 96, 95, 89 } },
        .{ osc8m, 7_800_000, 400_000, 0, 11, .{ 381, 352, 342, 334 } },
        .{ osc8m, 7_800_000, 100_000, 28, 44, .{ 98, 96, 95, 92 } },
    }) |case| {
        const clock, const min_hz, const requested, const baud, const baud_low, const khz = case;
        const timing = try i2c_timing(clock, requested);
        try testing.expectEqual(I2C_Timing{ .baud = baud, .baud_low = baud_low }, timing);
        for ([_]u32{ 0, 215, 300 }, khz[0..3]) |rise, want|
            try testing.expectEqual(want, (timing.bus_hz(clock.nominal_hz, rise) + 500) / 1000);
        try testing.expectEqual(khz[3], (timing.bus_hz(min_hz, 300) + 500) / 1000);
    }
}

test "I2C times stay inside the limits of the bus over the clock's range" {
    for ([_]Clock{ dfll, osc8m }) |clock| {
        for ([_]u32{ 95_000, 100_000, 101_000, 250_000, 399_000, 400_000 }) |requested| {
            const timing = try i2c_timing(clock, requested);
            const fast = requested > 100_000;
            const min_high: u64 = if (fast) 600 else 4_000;
            const min_low: u64 = if (fast) 1_300 else 4_700;
            // A slower clock makes every time longer.
            try testing.expect(timing.high_cycles() * @as(u64, 1_000_000_000) >= min_high * clock.max_hz);
            try testing.expect(timing.low_cycles() * @as(u64, 1_000_000_000) >= min_low * clock.max_hz);
            try testing.expect(timing.bus_hz(clock.max_hz, 0) <= requested);
        }
        try testing.expectError(error.TooFast, i2c_timing(clock, 400_001));
        try testing.expectError(error.TooSlow, i2c_timing(clock, 0));
    }
    // 49 MHz / 520 cycles.
    try testing.expectError(error.TooSlow, i2c_timing(dfll, 94_230));
    _ = try i2c_timing(dfll, 94_231);
}

test "UART settings of the design doc" {
    const Case = struct { Clock, u32, @FieldType(UART_Baud, "setting"), i32 };
    // The error is in units of 0.01 %.
    for ([_]Case{
        .{ dfll, 9_600, .{ .fractional = .{ .baud = 312, .eighths = 4 } }, 0 },
        .{ osc8m, 9_600, .{ .arithmetic = 64_278 }, -2 },
        .{ dfll, 31_250, .{ .fractional = .{ .baud = 96, .eighths = 0 } }, 0 },
        .{ osc8m, 31_250, .{ .arithmetic = 61_440 }, 0 },
        .{ dfll, 115_200, .{ .arithmetic = 63_019 }, 2 },
        .{ osc8m, 115_200, .{ .arithmetic = 50_437 }, 0 },
        .{ dfll, 460_800, .{ .arithmetic = 55_470 }, 0 },
        .{ osc8m, 460_800, .{ .arithmetic = 5_138 }, 0 },
        .{ dfll, 1_000_000, .{ .fractional = .{ .baud = 3, .eighths = 0 } }, 0 },
        .{ dfll, 3_000_000, .{ .arithmetic = 0 }, 0 },
    }) |case| {
        const clock, const requested, const setting, const hundredths = case;
        const baud = try uart_baud(clock, requested);
        try testing.expectEqual(setting, baud.setting);
        try testing.expectEqual(hundredths, div_round(baud.error_ppm, 100));
    }
    try testing.expectError(error.TooFast, uart_baud(osc8m, 1_000_000));
    try testing.expectError(error.TooFast, uart_baud(dfll, 3_000_001));
    // 1 MHz, a generator fed by OSC8M.
    _ = try uart_baud(.{ .nominal_hz = 1_000_000, .max_hz = 1_020_000 }, 62_500);
    try testing.expectError(error.TooSlow, uart_baud(dfll, 0));
    // One arithmetic step at this clock is 45.8 baud.
    try testing.expectError(error.Inexact, uart_baud(dfll, 70));
}

test "every accepted UART rate is within one percent" {
    var requested: u32 = 300;
    while (requested <= 3_000_000) : (requested += 1 + requested / 97) {
        const baud = uart_baud(dfll, requested) catch |err| {
            try testing.expectEqual(error.Inexact, err);
            continue;
        };
        const f: f64 = 48_000_000;
        const actual = switch (baud.setting) {
            .arithmetic => |value| f / 16 * (1 - @as(f64, @floatFromInt(value)) / 65536),
            .fractional => |value| f / (16 * (@as(f64, @floatFromInt(value.baud)) + @as(f64, @floatFromInt(value.eighths)) / 8)),
        };
        const wanted: f64 = @floatFromInt(requested);
        const relative = actual / wanted - 1;
        try testing.expect(@abs(relative) <= 0.01001);
        try testing.expect(@abs(relative * 1e6 - @as(f64, @floatFromInt(baud.error_ppm))) < 1.5);
    }
}

test "the drivers use the same results at comptime" {
    inline for (.{ dfll, osc8m }) |clock| {
        inline for (.{ 8_000_000, 6_000_000, 3_000_000, 100_000 }) |requested|
            try testing.expectEqual(spi_step(clock, requested), comptime spi_step(clock, requested));
        inline for (.{ 400_000, 100_000 }) |requested|
            try testing.expectEqual(i2c_timing(clock, requested), comptime i2c_timing(clock, requested));
        inline for (.{ 9_600, 31_250, 115_200, 460_800 }) |requested|
            try testing.expectEqual(uart_baud(clock, requested), comptime uart_baud(clock, requested));
    }
}
