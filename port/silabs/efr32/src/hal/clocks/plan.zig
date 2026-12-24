const std = @import("std");

pub const LfSource = enum { lfxo, lfrco, none };
pub const TimeBase = enum { timer1, none };
pub const Divide = enum(u2) { div1 = 1, div2 = 2 };

pub const Dpll = struct {
    n: u12,
    m: u12,
};

pub const Source = union(enum) {
    fsrco,
    hfxo,
    dpll: Dpll,
};

pub const Custom = struct {
    sysclk: Source,
    em01a: Source,
    em01c: Source,
    pclk_div: Divide,
    rhclk_div: Divide,
};

pub const Config = union(enum) {
    hfxo_dpll_78mhz,
    hfxo_39mhz,
    fsrco_20mhz,
    custom: Custom,
};

pub const Rates = struct {
    cpu: u32,
    pclk: u32,
    rhclk: u32,
    em01a: u32,
    em01c: u32,
};

pub const Tolerance = struct {
    low_ppm: u32,
    high_ppm: u32,

    pub fn minimum(self: Tolerance, nominal: u64) u64 {
        return nominal * (1_000_000 - self.low_ppm) / 1_000_000;
    }

    pub fn maximum(self: Tolerance, nominal: u64) u64 {
        return (nominal * (1_000_000 + self.high_ppm) + 999_999) / 1_000_000;
    }
};

pub fn tolerance(source: Source) Tolerance {
    return switch (source) {
        // DS Table 4.28, relative to the nominal 20 MHz.
        .fsrco => .{ .low_ppm = 140_000, .high_ppm = 60_000 },
        // Board crystal requirement in DS Table 4.25 note 2. In phase lock
        // the DPLL inherits the reference accuracy (RM §9.4.3.2).
        .hfxo, .dpll => .{ .low_ppm = 40, .high_ppm = 40 },
    };
}

pub const Plan = struct {
    config: Custom,
    rates: Rates,
    flash_wait_states: u1,
    timer_prescale: ?u10,
    dpll: ?Dpll,
    hfrco_cal_index: ?u5,
};

pub const Error = error{
    HfxoOutOfRange,
    PresetRequires39MHz,
    DpllNTooSmall,
    DpllOutsideHfrcoBands,
    FractionalDpllRate,
    ConflictingDpllRatios,
    DpllRateTooLarge,
    SysclkTooFast,
    PeripheralGroupTooFast,
    PclkTooFast,
    RhclkTooFast,
    FractionalBusRate,
    FractionalTimerPrescale,
};

pub fn resolve(comptime config: Config, comptime hfxo_hz: u32, comptime time_base: TimeBase) Plan {
    return comptime calculate(config, hfxo_hz, time_base) catch |err|
        @compileError("Invalid EFR32MG24 clock plan: " ++ @errorName(err));
}

fn expand(config: Config) Custom {
    const source: Source = switch (config) {
        .custom => |custom| return custom,
        .hfxo_dpll_78mhz => .{ .dpll = .{ .n = 3839, .m = 1919 } },
        .hfxo_39mhz => .hfxo,
        .fsrco_20mhz => .fsrco,
    };
    const div: Divide = if (config == .hfxo_dpll_78mhz) .div2 else .div1;
    return .{
        .sysclk = source,
        .em01a = source,
        .em01c = source,
        .pclk_div = div,
        .rhclk_div = div,
    };
}

fn source_rate(source: Source, hfxo_hz: u32) Error!u32 {
    if (source == .fsrco) return 20_000_000;
    // DS Table 4.25 specifies the supported HFXO crystal frequencies.
    if (hfxo_hz < 38_000_000 or hfxo_hz > 40_000_000) return error.HfxoOutOfRange;
    if (source == .hfxo) return hfxo_hz;
    // RM §9.4.5.4 requires N > 300 and allows every 12-bit M.
    if (source.dpll.n <= 300) return error.DpllNTooSmall;
    const numerator = @as(u64, hfxo_hz) * (@as(u32, source.dpll.n) + 1);
    const denominator = @as(u32, source.dpll.m) + 1;
    if (numerator % denominator != 0) return error.FractionalDpllRate;
    const hz = std.math.cast(u32, numerator / denominator) orelse return error.DpllRateTooLarge;
    return hz;
}

fn maximum_rate(source: Source, nominal_hz: u32) u32 {
    // DS Table 4.2 rates crystal-derived clocks at nominal frequencies,
    // including the 39 MHz reference and the 78 MHz DPLL operating point.
    // Check RC sources at their worst-case rate (DS Table 4.28).
    return if (source == .fsrco) @intCast(tolerance(source).maximum(nominal_hz)) else nominal_hz;
}

fn calibration(hz: u32) Error!u5 {
    // Combine the HFRCODPLL factory indices (RM Table 9.1) with their
    // undivided band limits (DS Table 4.27). Use the 80 MHz calibration
    // for the 78 MHz preset as well, within its calibrated point's ±3%.
    const bands = [_]struct { nominal_mhz: u8, index: u5, low_khz: u32, high_khz: u32 }{
        .{ .nominal_mhz = 4, .index = 0, .low_khz = 3710, .high_khz = 5240 },
        .{ .nominal_mhz = 7, .index = 3, .low_khz = 6220, .high_khz = 9010 },
        .{ .nominal_mhz = 13, .index = 6, .low_khz = 11500, .high_khz = 17000 },
        .{ .nominal_mhz = 16, .index = 7, .low_khz = 14100, .high_khz = 20900 },
        .{ .nominal_mhz = 19, .index = 8, .low_khz = 16400, .high_khz = 24700 },
        .{ .nominal_mhz = 26, .index = 10, .low_khz = 22700, .high_khz = 34900 },
        .{ .nominal_mhz = 32, .index = 11, .low_khz = 28600, .high_khz = 44400 },
        .{ .nominal_mhz = 38, .index = 12, .low_khz = 33000, .high_khz = 51000 },
        .{ .nominal_mhz = 48, .index = 13, .low_khz = 42200, .high_khz = 64600 },
        .{ .nominal_mhz = 56, .index = 14, .low_khz = 48800, .high_khz = 74800 },
        .{ .nominal_mhz = 64, .index = 15, .low_khz = 57600, .high_khz = 87400 },
        .{ .nominal_mhz = 80, .index = 16, .low_khz = 77600, .high_khz = 82400 },
    };
    var best: ?u5 = null;
    var distance: u64 = std.math.maxInt(u64);
    for (bands) |band| {
        if (hz < band.low_khz * 1000 or hz > band.high_khz * 1000) continue;
        const error_hz = @abs(@as(i64, band.nominal_mhz) * 1_000_000 - hz);
        if (error_hz < distance) {
            distance = error_hz;
            best = band.index;
        }
    }
    return best orelse error.DpllOutsideHfrcoBands;
}

fn calculate(config: Config, hfxo_hz: u32, time_base: TimeBase) Error!Plan {
    if ((config == .hfxo_39mhz or config == .hfxo_dpll_78mhz) and hfxo_hz != 39_000_000)
        return error.PresetRequires39MHz;
    const selected = expand(config);
    var dpll: ?Dpll = null;
    for ([_]Source{ selected.sysclk, selected.em01a, selected.em01c }) |source| {
        if (source != .dpll) continue;
        if (dpll) |previous| {
            if (previous.n != source.dpll.n or previous.m != source.dpll.m)
                return error.ConflictingDpllRatios;
        }
        dpll = source.dpll;
    }

    const cpu = try source_rate(selected.sysclk, hfxo_hz);
    const em01a = try source_rate(selected.em01a, hfxo_hz);
    const em01c = try source_rate(selected.em01c, hfxo_hz);
    const max_cpu = maximum_rate(selected.sysclk, cpu);
    const pdiv = @backingInt(selected.pclk_div);
    const rdiv = @backingInt(selected.rhclk_div);

    // DS Table 4.2 at VSCALE2. HCLK is left at SYSCLK.
    if (max_cpu > 78_000_000) return error.SysclkTooFast;
    if (maximum_rate(selected.em01a, em01a) > 78_000_000 or
        maximum_rate(selected.em01c, em01c) > 78_000_000) return error.PeripheralGroupTooFast;
    if (max_cpu > @as(u32, pdiv) * 40_000_000) return error.PclkTooFast;
    if (max_cpu > @as(u32, rdiv) * 40_000_000) return error.RhclkTooFast;

    if (cpu % pdiv != 0 or cpu % rdiv != 0) return error.FractionalBusRate;

    // RM §19.5.2 TIMER_CFG divides the EM01 A group clock by PRESC+1.
    const prescale: ?u10 = if (time_base == .timer1) blk: {
        if (em01a % 1_000_000 != 0) return error.FractionalTimerPrescale;
        break :blk @intCast(em01a / 1_000_000 - 1);
    } else null;

    return .{
        .config = selected,
        .rates = .{ .cpu = cpu, .pclk = cpu / pdiv, .rhclk = cpu / rdiv, .em01a = em01a, .em01c = em01c },
        .flash_wait_states = @intFromBool(max_cpu > 40_000_000),
        .timer_prescale = prescale,
        .dpll = dpll,
        .hfrco_cal_index = if (dpll) |ratio| try calibration(try source_rate(.{ .dpll = ratio }, hfxo_hz)) else null,
    };
}

pub fn uart_divider(comptime clock: u32, comptime accuracy: Tolerance, comptime baud: u32) u20 {
    // RM §20.3.2.3: 16x oversampling, fraction units of 1/32.
    if (comptime baud == 0 or @as(u64, baud) * 16 > accuracy.minimum(clock))
        @compileError("USART baud exceeds its 16x sampling clock");
    const divisor = comptime (@as(u64, clock) * 2 + baud / 2) / baud;
    if (divisor - 32 > 0xfffff) @compileError("USART baud divider does not fit");
    // Leave 2% error budget for the peer when receiving an 8N1 frame
    // (RM §20.3.2.11). Allow at most 2% error at either local clock limit.
    const target = baud * divisor;
    if (comptime accuracy.minimum(clock) * 200 < target * 98 or accuracy.maximum(clock) * 200 > target * 102)
        @compileError("USART worst-case baud error exceeds 2 percent");
    return @intCast(divisor - 32);
}

test "FSRCO tolerance and XIAO USART divider" {
    const rc = tolerance(.fsrco);
    try std.testing.expectEqual(@as(u64, 17_200_000), rc.minimum(20_000_000));
    try std.testing.expectEqual(@as(u64, 21_200_000), rc.maximum(20_000_000));
    try std.testing.expectEqual(@as(u20, 645), uart_divider(39_000_000, tolerance(.hfxo), 115_200));
}

test "clock presets and VSCALE2 wait states" {
    const dpll = comptime resolve(.hfxo_dpll_78mhz, 39_000_000, .timer1);
    try std.testing.expectEqual(Rates{ .cpu = 78_000_000, .pclk = 39_000_000, .rhclk = 39_000_000, .em01a = 78_000_000, .em01c = 78_000_000 }, dpll.rates);
    try std.testing.expectEqual(@as(u1, 1), dpll.flash_wait_states);
    try std.testing.expectEqual(@as(?u10, 77), dpll.timer_prescale);
    try std.testing.expectEqual(@as(?u5, 16), dpll.hfrco_cal_index);
    const crystal = comptime resolve(.hfxo_39mhz, 39_000_000, .timer1);
    try std.testing.expectEqual(@as(u32, 39_000_000), crystal.rates.cpu);
    try std.testing.expectEqual(@as(u1, 0), crystal.flash_wait_states);
    const rc = comptime resolve(.fsrco_20mhz, 0, .timer1);
    try std.testing.expectEqual(@as(u32, 20_000_000), rc.rates.cpu);
    try std.testing.expectEqual(@as(u1, 0), rc.flash_wait_states);
}

test "custom clocks use independent groups and may leave TIMER1 free" {
    var custom = expand(.hfxo_39mhz);
    const max_hfxo = try calculate(.{ .custom = custom }, 40_000_000, .timer1);
    try std.testing.expectEqual(@as(u1, 0), max_hfxo.flash_wait_states);
    try std.testing.expectEqual(@as(u32, 40_000_000), max_hfxo.rates.pclk);

    custom.em01a = .fsrco;
    const rc_timer = try calculate(.{ .custom = custom }, 39_500_000, .timer1);
    try std.testing.expectEqual(@as(u32, 39_500_000), rc_timer.rates.cpu);
    try std.testing.expectEqual(@as(u32, 39_500_000), rc_timer.rates.em01c);
    try std.testing.expectEqual(@as(?u10, 19), rc_timer.timer_prescale);
    try std.testing.expectEqual(@as(?u10, null), (try calculate(.{ .custom = custom }, 39_500_000, .none)).timer_prescale);
}

test "clock limits use nominal crystal rates and the RC upper limit" {
    const crystal = try calculate(.{ .custom = expand(.hfxo_39mhz) }, 40_000_000, .timer1);
    try std.testing.expectEqual(@as(u1, 0), crystal.flash_wait_states);
    try std.testing.expectEqual(@as(u32, 40_000_000), crystal.rates.pclk);
    try std.testing.expectEqual(@as(u32, 78_000_000), maximum_rate(.{ .dpll = .{ .n = 3839, .m = 1919 } }, 78_000_000));
    try std.testing.expectEqual(@as(u32, 21_200_000), maximum_rate(.fsrco, 20_000_000));
}
