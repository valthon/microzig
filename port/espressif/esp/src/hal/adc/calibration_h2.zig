//! ESP-IDF v6.1.1 components/efuse/esp32h2/{esp_efuse_table.csv,esp_efuse_rtc_calib.c}
//! and components/esp_adc/{adc_cali_curve_fitting.c,esp32h2/curve_fitting_coefficients.c}.
const EFUSE = @import("microzig").chip.peripherals.EFUSE;

pub const Calibration = struct {
    init_codes: [4]u12,
    reference_codes: [4]u12,
    channel_deltas: [5]i8,

    pub fn millivolts(self: Calibration, raw: u12, channel: u3, attenuation: u2) i32 {
        const reference_mv = [4]u32{ 750, 1000, 1500, 2800 };
        const delta: i32 = @as(i32, self.channel_deltas[channel]) * (4 - @as(i32, attenuation));
        const code: u32 = @intCast(@min(4095, @max(0, @as(i32, raw) - delta)));
        const scale = 65536;
        const gradient = scale * reference_mv[attenuation] / self.reference_codes[attenuation];
        const voltage: u64 = @as(u64, code) * gradient / scale;
        if (voltage == 0) return 0;

        // IDF truncates each signed polynomial term separately. For the
        // first three ranges the constant terms truncate to 0, 0 and -1.
        const correction: i32 = switch (attenuation) {
            0 => @intCast(voltage * 7_858_995_318_513 / 10_000_000_000_000_000_000),
            1 => @intCast(voltage * 9_025_419_089_179 / 10_000_000_000_000_000_000),
            2 => @as(i32, @intCast(voltage * 8_294_679_249_061 / 10_000_000_000_000_000_000)) - 1,
            3 => @as(i32, @intCast(voltage * voltage * 7_871_689_227 / 10_000_000_000_000_000)) -
                @as(i32, @intCast(voltage * 19_607_259_738_935 / 1_000_000_000_000_000_000)),
        };
        return @as(i32, @intCast(voltage)) - correction;
    }
};

fn signed_magnitude(comptime width: comptime_int, code: @Int(.unsigned, width)) i32 {
    const magnitude: @Int(.unsigned, width - 1) = @truncate(code);
    return if (code >> (width - 1) == 0) magnitude else -@as(i32, magnitude);
}

fn extract(comptime width: comptime_int, block: u128, comptime bit: u7) @Int(.unsigned, width) {
    // The input contains the upper four words of eFuse block 2.
    return @truncate(block >> bit);
}

pub fn read() ?Calibration {
    const block = @as(u128, EFUSE.RD_SYS_PART1_DATA4.read().SYS_DATA_PART1_4) |
        (@as(u128, EFUSE.RD_SYS_PART1_DATA5.read().SYS_DATA_PART1_5) << 32) |
        (@as(u128, EFUSE.RD_SYS_PART1_DATA6.read().SYS_DATA_PART1_6) << 64) |
        (@as(u128, EFUSE.RD_SYS_PART1_DATA7.read().SYS_DATA_PART1_7) << 96);
    return decode(block);
}

fn decode(block: u128) ?Calibration {
    // hal/efuse_hal.c uses major * 100 + minor. H2 accepts 0.2 and later.
    if (extract(2, block, 133 - 128) == 0 and extract(3, block, 130 - 128) < 2) return null;
    var calibration: Calibration = undefined;
    inline for (0..4) |attenuation| {
        calibration.init_codes[attenuation] = @as(u12, extract(10, block, 145 - 128 + attenuation * 10)) + 1600;
        const base: i32 = if (attenuation == 2) 2970 else 2900;
        calibration.reference_codes[attenuation] = @intCast(base + signed_magnitude(10, extract(10, block, 185 - 128 + attenuation * 10)));
    }
    inline for (0..5) |channel| {
        calibration.channel_deltas[channel] = @intCast(signed_magnitude(4, extract(4, block, 225 - 128 + channel * 4)));
    }
    return calibration;
}

test "H2 factory calibration version, cross-word fields and signed compensation" {
    const testing = @import("std").testing;
    const minor_v2 = @as(u128, 2) << (130 - 128);
    const init_atten1 = @as(u128, 1023) << (155 - 128);
    const reference_atten3 = @as(u128, 512 + 17) << (215 - 128);
    const negative_channel0 = @as(u128, 8 + 7) << (225 - 128);
    const block = minor_v2 | init_atten1 | reference_atten3 | negative_channel0;
    try testing.expect(decode(block ^ minor_v2) == null);
    const calibration = decode(block) orelse return error.MissingCalibration;
    try testing.expectEqual([4]u12{ 1600, 2623, 1600, 1600 }, calibration.init_codes);
    try testing.expectEqual([4]u12{ 2900, 2900, 2970, 2883 }, calibration.reference_codes);
    try testing.expectEqual([5]i8{ -7, 0, 0, 0, 0 }, calibration.channel_deltas);
    try testing.expectEqual(calibration.millivolts(2900, 1, 0), calibration.millivolts(2872, 0, 0));
    try testing.expectEqual(@as(i32, 749), calibration.millivolts(2900, 1, 0));
    // Fixed outputs from the IDF integer curve for code 2048 on channel 1.
    for ([_]i32{ 529, 706, 1035, 1986 }, 0..) |mv, attenuation| {
        try testing.expectEqual(mv, calibration.millivolts(2048, 1, @intCast(attenuation)));
    }
}
