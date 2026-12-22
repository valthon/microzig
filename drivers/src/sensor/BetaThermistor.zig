//! Temperature of an NTC in a ratiometric voltage divider.
const std = @import("std");

/// Computes in f32. For a 10 kΩ, Beta 3380 NTC with a 10 kΩ series resistor and
/// a 12-bit converter, the result is within 1 m°C of the exact Beta equation
/// from -40 to 125 °C.
pub const BetaThermistor = struct {
    nominal_ohms: f32,
    nominal_celsius: f32,
    beta_kelvin: f32,
    series_ohms: f32,
    side: enum { supply, ground },

    /// count/full_scale is the fraction of the divider supply. The converter
    /// should map saturation to full_scale, including when that endpoint clips.
    pub fn milli_celsius(self: BetaThermistor, count: u32, full_scale: u32) error{
        InvalidConfig,
        InvalidReading,
        OpenCircuit,
        ShortCircuit,
        OutOfRange,
    }!i32 {
        const nominal_kelvin = self.nominal_celsius + 273.15;
        if (!positive(self.nominal_ohms) or !positive(nominal_kelvin) or
            !positive(self.beta_kelvin) or !positive(self.series_ohms))
            return error.InvalidConfig;
        if (full_scale == 0 or count > full_scale) return error.InvalidReading;
        const ntc_drop = switch (self.side) {
            .supply => full_scale - count,
            .ground => count,
        };
        if (ntc_drop == 0) return error.ShortCircuit;
        if (ntc_drop == full_scale) return error.OpenCircuit;

        const drop: f32 = @floatFromInt(ntc_drop);
        const other_drop: f32 = @floatFromInt(full_scale - ntc_drop);
        const log_ratio = @log(self.series_ohms) - @log(self.nominal_ohms) + @log(drop / other_drop);
        const inverse_kelvin = 1 / nominal_kelvin + log_ratio / self.beta_kelvin;
        if (!positive(inverse_kelvin)) return error.OutOfRange;
        const result = @round((1 / inverse_kelvin - 273.15) * 1000);
        // The result is above -273150 because inverse_kelvin is positive.
        if (result >= 0x1p31) return error.OutOfRange;
        return @intFromFloat(result);
    }

    fn positive(value: f32) bool {
        return std.math.isFinite(value) and value > 0;
    }
};

test "12-bit divider values and mirrored wiring" {
    var ntc: BetaThermistor = .{
        .nominal_ohms = 10_000,
        .nominal_celsius = 25,
        .beta_kelvin = 3380,
        .series_ohms = 10_000,
        .side = .supply,
    };
    // Independent forward calculation from 0, 25 and 50 °C:
    // R = R25 * exp(B * (1/T - 1/T25)), ADC = round(4096 * Rs/(R + Rs)).
    for ([_]u32{ 1072, 2048, 2893 }, [_]i32{ 0, 25_000, 50_000 }) |count, expected| {
        ntc.side = .supply;
        const measured = try ntc.milli_celsius(count, 4096);
        try std.testing.expect(@abs(measured - expected) <= 30);
        ntc.side = .ground;
        try std.testing.expectEqual(measured, try ntc.milli_celsius(4096 - count, 4096));
    }
    try std.testing.expectError(error.OpenCircuit, ntc.milli_celsius(4096, 4096));
    try std.testing.expectError(error.ShortCircuit, ntc.milli_celsius(0, 4096));
    ntc.side = .supply;
    try std.testing.expectError(error.OpenCircuit, ntc.milli_celsius(0, 4096));
    try std.testing.expectError(error.ShortCircuit, ntc.milli_celsius(4096, 4096));
    try std.testing.expectError(error.InvalidReading, ntc.milli_celsius(4097, 4096));
}

test "f32 stays within 1 m°C from -40 to 125 °C" {
    const ntc: BetaThermistor = .{
        .nominal_ohms = 10_000,
        .nominal_celsius = 25,
        .beta_kelvin = 3380,
        .series_ohms = 10_000,
        .side = .supply,
    };
    // Computed with 40-digit decimals from R = Rs * (4096 / count - 1) and
    // 1/T = 1/T25 + ln(R/R25)/B.
    for (
        [_]u32{ 400, 1072, 2048, 2893, 3600 },
        [_]f64{ -23_889.622, 11.555, 25_000, 50_013.562, 88_174.881 },
    ) |count, expected| {
        try std.testing.expect(@abs(milli_celsius_f64(ntc, count, 4096) - expected) < 0.001);
    }

    var checked: struct { lowest: f64 = 0, highest: f64 = 0 } = .{};
    for (1..4096) |i| {
        const count: u32 = @intCast(i);
        const exact = milli_celsius_f64(ntc, count, 4096);
        if (exact < -41_000 or exact > 126_000) continue;
        checked.lowest = @min(checked.lowest, exact);
        checked.highest = @max(checked.highest, exact);
        const result: f64 = @floatFromInt(try ntc.milli_celsius(count, 4096));
        try std.testing.expect(@abs(result - exact) <= 1);
    }
    try std.testing.expect(checked.lowest < -40_000 and checked.highest > 125_000);
}

/// The Beta equation from the NTC resistance, for a supply-side NTC.
fn milli_celsius_f64(ntc: BetaThermistor, count: u32, full_scale: u32) f64 {
    const ratio = @as(f64, @floatFromInt(full_scale)) / @as(f64, @floatFromInt(count));
    const ohms = ntc.series_ohms * (ratio - 1);
    const kelvin = 1 / (1 / (@as(f64, ntc.nominal_celsius) + 273.15) + @log(ohms / ntc.nominal_ohms) / ntc.beta_kelvin);
    return (kelvin - 273.15) * 1000;
}
