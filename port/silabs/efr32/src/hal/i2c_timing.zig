const std = @import("std");

pub const Mode = enum { standard, fast };
pub const Ratio = enum(u2) { balanced, asymmetric, fast };

pub const Config = struct {
    mode: Mode = .standard,
    rise_ns: u32,
    fall_ns: u32,
};

pub const Timing = struct {
    ratio: Ratio,
    divider: u9,
    /// Nominal SCL frequency with zero added rise/fall cycles.
    nominal_hz: u32,
    period_cycles: u32,
    minimum_kernel_hz: u32,

    pub const AddressPhases = enum(u2) { none, single, combined };

    /// Wire allowance for one transaction, including address bytes, START,
    /// STOP, bus-free time, optional repeated START and caller-estimated
    /// stretching. Add any foreground service gaps to the caller's deadline.
    pub fn wire_time_us(
        self: Timing,
        phases: AddressPhases,
        data_bytes: usize,
        stretch_us: u32,
    ) error{Overflow}!u32 {
        if (phases == .none) return 0;
        // Nine SCL periods per byte, plus one per framing interval.
        const bytes = @as(u128, data_bytes) + @backingInt(phases);
        const periods = bytes * 9 + 3 + @as(u32, @intFromBool(phases == .combined));
        const us = ceil_div(u128, periods * self.period_cycles * 1_000_000, self.minimum_kernel_hz);
        return std.math.cast(u32, us + stretch_us) orelse error.Overflow;
    }
};

pub fn choose(nominal: u32, minimum: u32, maximum: u32, config: Config) error{InvalidTiming}!Timing {
    // UM10204 §6 Table 10, EFR32MG24 DS §§4.22.1–2.
    const spec: struct { hz: u32, low_ns: u32, high_ns: u32, rise_ns: u32 } = switch (config.mode) {
        .standard => .{ .hz = 100_000, .low_ns = 4700, .high_ns = 4000, .rise_ns = 1000 },
        .fast => .{ .hz = 400_000, .low_ns = 1300, .high_ns = 600, .rise_ns = 300 },
    };
    if (minimum == 0 or maximum < nominal or nominal < minimum or
        config.rise_ns > spec.rise_ns or config.fall_ns > 300) return error.InvalidTiming;

    // EFR32xG24 RM §22.3.5 and CTRL.CLHR. Minimum high/low and maximum
    // frequency must hold even when the hardware adds no synchronization cycles.
    const min_period = ceil_div(u64, maximum, spec.hz);
    const min_low = ceil_div(u64, @as(u64, maximum) * spec.low_ns, 1_000_000_000);
    const min_high = ceil_div(u64, @as(u64, maximum) * spec.high_ns, 1_000_000_000);
    const edges = ceil_div(u64, @as(u64, config.rise_ns) * maximum, 1_000_000_000) +
        ceil_div(u64, @as(u64, config.fall_ns) * maximum, 1_000_000_000);

    var best: ?Timing = null;
    for ([_]Ratio{ .balanced, .asymmetric, .fast }, [_]u64{ 4, 6, 11 }, [_]u64{ 4, 3, 6 }) |ratio, low, high| {
        const prescale = @max(1, ceil_div(u64, min_period -| 8, low + high), ceil_div(u64, min_low -| 4, low), ceil_div(u64, min_high -| 4, high));
        if (prescale > 512) continue;
        const divider: u9 = @intCast(prescale - 1);
        if (best) |previous| if (previous.divider <= divider) continue;
        const period: u32 = @intCast((low + high) * prescale + 8);
        best = .{
            .ratio = ratio,
            .divider = divider,
            .nominal_hz = nominal / period,
            .period_cycles = period + @as(u32, @intCast(edges)),
            .minimum_kernel_hz = minimum,
        };
    }
    return best orelse error.InvalidTiming;
}

fn ceil_div(comptime T: type, numerator: T, denominator: T) T {
    return numerator / denominator + @intFromBool(numerator % denominator != 0);
}
