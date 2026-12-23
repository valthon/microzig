const testing = @import("std").testing;

test "s31_adc_weight_fold" {
    var differences: Differences = @splat(@splat(0));
    differences[0][0] = 64;
    const weights = calibrate(&differences);
    try testing.expectEqual(665000, weights[10]);
    try testing.expectEqual(67, fold(1 << 10, &weights));
    try testing.expectEqual(0, fold(0, &weights));
}

test "s31_adc_voltage_fit" {
    const s31_zero_adc2: u42 = (0x2c7 << 32) | (0x31c << 21) | (0x7d << 11) | 0x310;
    const fields = @as(u128, s31_zero_adc2) << 84;
    const fits = decode_fits(5, false, fields, 1);
    try testing.expectEqual(@as(?i32, 2152), fits.millivolts(0, 4));
    try testing.expectEqual(@as(?i32, 1500), fits.millivolts(666, 4));
    try testing.expectEqual(@as(?i32, 1), fits.millivolts(2197, 4));
    try testing.expectEqual(@as(?i32, -1), fits.millivolts(2196, 3));
    try testing.expectEqual(null, decode_fits(1, false, fields, 1).millivolts(0, 4));
    try testing.expectEqual(null, decode_fits(5, true, fields, 1).millivolts(0, 4));
    try testing.expectEqual(null, decode_fits(5, false, 0, 1).millivolts(0, 4));
}

const scale = 10000;
pub const samples_per_polarity = 64;
pub const Weights = [17]i64;
pub const Differences = [7][17]i8;

// ESP-IDF adc_hal_sw_weight.c, nominal weights and iterative correction.
pub fn calibrate(differences: *const Differences) Weights {
    var weights: Weights = .{ 1, 0, 2, 2, 4, 8, 8, 16, 32, 32, 64, 128, 256, 256, 512, 1024, 2048 };
    for (&weights) |*w| w.* *= scale;
    for (0..5) |_| {
        for (differences, 10..) |row, bit| {
            var delta: i64 = 0;
            for (weights, row) |weight, count| delta += @as(i64, weight) * count;
            weights[bit] += @divTrunc(delta, 2 * samples_per_polarity);
        }
    }
    return weights;
}

pub fn fold(raw: u17, weights: *const Weights) u16 {
    var sum: i64 = 0;
    for (weights, 0..) |weight, bit| {
        if (raw & (@as(u17, 1) << @as(u5, @intCast(bit))) != 0) sum += weight;
    }
    return @intCast(@divTrunc(@max(sum, 0) + scale / 2, scale));
}

const Fit = struct { k: i32, b: i32 };

pub const Fits = struct {
    positive: ?Fit = null,
    negative: ?Fit = null,

    pub fn millivolts(self: Fits, code: u16, channel: u3) ?i32 {
        const negative = channel & 1 == 0;
        const fit = (if (negative) self.negative else self.positive) orelse return null;
        const adjusted: i64 = if (negative) 4394 - @as(i64, @min(code, 2197)) else code;
        const num = (adjusted * 4000 - 2000 * 4393) * scale - @as(i64, fit.b) * 4393;
        const den = @as(i64, fit.k) * 4393;
        return @intCast(@divTrunc(num + if (num >= 0) @divTrunc(den, 2) else -@divTrunc(den, 2), den));
    }
};

// ESP-IDF esp_efuse_table.csv, block SYS_DATA_PART2.
pub fn decode_fits(version: u9, protected: bool, fields: u128, unit: u1) Fits {
    if (protected or version < 2 or version >= 100) return .{};
    const payload = fields >> (21 + @as(u7, unit) * 63);
    return .{
        .positive = decode_fit(@truncate(payload)),
        .negative = decode_fit(@truncate(payload >> 21)),
    };
}

fn decode_fit(field: u21) ?Fit {
    if (field == 0) return null;
    const k: u11 = @truncate(field);
    const magnitude: u9 = @truncate(field >> 11);
    return .{
        .k = @as(i32, k) + 8500,
        .b = if (field >> 20 == 0) magnitude else -@as(i32, magnitude),
    };
}
