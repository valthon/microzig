const std = @import("std");

pub fn adc_prescaler(pclk: u32, held: ?u2) error{ ClockTooFast, ClockConflict }!u2 {
    // RCC_CFGR0.ADCPRE (RM §3.4.2).
    const requested: u2 = for ([_]u32{ 2, 4, 6, 8 }, 0..) |divisor, i| {
        if (pclk <= 14_000_000 * divisor) break @intCast(i);
    } else return error.ClockTooFast;
    if (held) |current| {
        if (requested != current) return error.ClockConflict;
    }
    return requested;
}

test "adc: a second owner cannot change the shared prescaler after a PCLK2 change" {
    const first = try adc_prescaler(48_000_000, null);
    try std.testing.expectEqual(1, first);
    try std.testing.expectEqual(first, try adc_prescaler(48_000_000, first));
    try std.testing.expectError(error.ClockConflict, adc_prescaler(16_000_000, first));
    try std.testing.expectEqual(0, try adc_prescaler(16_000_000, null));
    try std.testing.expectError(error.ClockTooFast, adc_prescaler(112_000_001, null));
}

pub const SampleTime = enum(u3) {
    c1_5,
    c7_5,
    c13_5,
    c28_5,
    c41_5,
    c55_5,
    c71_5,
    c239_5,

    // RM §12.3.4. Half-cycles keep the calculation exact.
    pub fn half_cycles(self: SampleTime) u16 {
        return ([8]u16{ 3, 15, 27, 57, 83, 111, 143, 479 })[@backingInt(self)];
    }
};

pub fn cycles_to_ticks(half_cycles: u32, hclk: u32, adcclk: u32) u64 {
    const denominator = @as(u64, adcclk) * 2;
    // Round up fractional ticks and leave one tick for sampling quantization.
    return (@as(u64, half_cycles) * hclk + denominator - 1) / denominator + 1;
}

pub fn sample_time(minimum: SampleTime, buffered: bool, internal: bool, clock_hz: u32) SampleTime {
    var code = @max(@backingInt(minimum), @intFromBool(buffered));
    while (internal and code < @backingInt(SampleTime.c239_5)) : (code += 1) {
        const candidate: SampleTime = @fromBackingInt(code);
        // 17.1 us (DS V2.7 Tables 4-28, 4-30).
        if (@as(u64, candidate.half_cycles()) * 5_000_000 >= @as(u64, clock_hz) * 171) break;
    }
    return @fromBackingInt(code);
}

pub fn temperature_from_word(mv: i32, factory: u32) i32 {
    const reference_mv: u16 = @truncate(factory);
    const reference_c: u16 = @truncate(factory >> 16);
    return @intCast(@as(i64, reference_c) - @divTrunc((@as(i64, mv) - reference_mv) * 10 + 21, 43));
}

pub const Half = enum { first, second };

pub fn last_complete_half(half_len: usize, remaining: u16) Half {
    // In circular mode zero and the reloaded count both mark index zero.
    return if (remaining == 0 or remaining > half_len) .second else .first;
}

test "adc: temperature falls as voltage rises" {
    const factory = (25 << 16) | 1400;
    try std.testing.expectEqual(25, temperature_from_word(1400, factory));
    try std.testing.expectEqual(15, temperature_from_word(1443, factory));
    try std.testing.expectEqual(34, temperature_from_word(1357, factory));
}

test "adc: sample time uses the configured clock and buffer minimum" {
    try std.testing.expectEqual(.c7_5, sample_time(.c1_5, true, false, 14_000_000));
    try std.testing.expectEqual(.c1_5, sample_time(.c1_5, false, false, 14_000_000));
    try std.testing.expectEqual(.c239_5, sample_time(.c1_5, true, true, 14_000_000));
    try std.testing.expectEqual(.c71_5, sample_time(.c1_5, true, true, 4_000_000));
    // Same ADCPRE after PCLK2 changes from 8 to 24 MHz.
    try std.testing.expectEqual(.c239_5, sample_time(.c1_5, true, true, 12_000_000));
    try std.testing.expectEqual(.c55_5, sample_time(.c1_5, true, true, 3_000_000));
    try std.testing.expectEqual(.c239_5, sample_time(.c239_5, true, true, 3_000_000));
}

test "adc: latest selects the completed half across both reload boundaries" {
    try std.testing.expectEqual(.second, last_complete_half(4, 8));
    try std.testing.expectEqual(.second, last_complete_half(4, 5));
    try std.testing.expectEqual(.first, last_complete_half(4, 4));
    try std.testing.expectEqual(.first, last_complete_half(4, 1));
    try std.testing.expectEqual(.second, last_complete_half(4, 0));
}

test "adc: shortest QT Py conversion has a 201-tick hardware budget" {
    const conversion = @as(u32, SampleTime.c1_5.half_cycles()) + 22; // RM §12.2.2
    try std.testing.expectEqual(201, cycles_to_ticks(conversion * 4, 48_000_000, 12_000_000));
}
