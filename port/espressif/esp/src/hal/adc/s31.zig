const std = @import("std");
const testing = std.testing;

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

pub fn scan_target(channels: usize, words: usize, period_us: u32, timeout_us: u32, poll_limit: u32) error{ InvalidPattern, InvalidFrame, InvalidPeriod, InvalidDeadline }!u12 {
    if (channels == 0 or channels > 16) return error.InvalidPattern;
    if (words == 0 or words > 65535) return error.InvalidFrame;
    if (period_us < 40 or period_us > 1023) return error.InvalidPeriod;
    if (timeout_us <= (words + 1) * period_us or poll_limit == 0) return error.InvalidDeadline;
    return @intCast(4 * period_us);
}

// ESP-IDF v6.1.1 adc_ll.h: adc_ll_digi_set_pattern_table.
pub fn pack_pattern(channels: []const u3) [4]u24 {
    var registers: [4]u24 = @splat(0);
    for (channels, 0..) |channel, i| {
        registers[i / 4] |= @as(u24, channel) << @as(u5, @intCast(20 - 6 * (i % 4)));
    }
    return registers;
}

// ESP-IDF v6.1.1 esp_hal_ana_conv/include/hal/adc_types.h: adc_digi_output_data_t.
pub const ScanWord = struct {
    raw: u17,
    channel: u3,
    unit: u1,

    pub fn decode(word: u32) error{InvalidFrame}!ScanWord {
        const channel: u4 = @truncate(word >> 17);
        return .{
            .raw = @truncate(word),
            .channel = std.math.cast(u3, channel) orelse return error.InvalidFrame,
            .unit = @truncate(word >> 21),
        };
    }
};

pub fn check_frame(unit: u1, channels: []const u3, words: []const u32) error{InvalidFrame}!void {
    for (words, 0..) |word, i| {
        const sample = try ScanWord.decode(word);
        if (sample.unit != unit or sample.channel != channels[i % channels.len]) return error.InvalidFrame;
    }
}

test "scan admission bounds and strict deadline" {
    try testing.expectEqual(160, try scan_target(1, 1, 40, 81, 1));
    try testing.expectEqual(4092, try scan_target(16, 65535, 1023, 65536 * 1023 + 1, 1));
    try testing.expectError(error.InvalidPattern, scan_target(0, 1, 40, 81, 1));
    try testing.expectError(error.InvalidPattern, scan_target(17, 1, 40, 81, 1));
    try testing.expectError(error.InvalidFrame, scan_target(1, 0, 40, 81, 1));
    try testing.expectError(error.InvalidFrame, scan_target(1, 65536, 40, 81, 1));
    try testing.expectError(error.InvalidPeriod, scan_target(1, 1, 39, 81, 1));
    try testing.expectError(error.InvalidPeriod, scan_target(1, 1, 1024, 4000, 1));
    try testing.expectError(error.InvalidDeadline, scan_target(1, 1, 40, 80, 1));
    try testing.expectError(error.InvalidDeadline, scan_target(1, 1, 40, 81, 0));
}

test "scan packs single-ended entries from the high end" {
    try testing.expectEqual([4]u24{ 0x41c204, 0x30c30c, 0x000000, 0x00001c }, pack_pattern(&.{ 4, 7, 2, 1, 3, 3, 3, 3, 0, 0, 0, 0, 0, 0, 0, 7 }));
}

test "scan word tags, reserved bits and repeated partial pattern" {
    const word = 0xffe9abcd;
    try testing.expectEqual(ScanWord{ .unit = 1, .channel = 4, .raw = 0x1abcd }, try ScanWord.decode(word));
    try testing.expectError(error.InvalidFrame, ScanWord.decode(8 << 17));
    try check_frame(1, &.{ 4, 2 }, &.{ word, 0x240000, word });
    try testing.expectError(error.InvalidFrame, check_frame(0, &.{ 4, 2 }, &.{word}));
    try testing.expectError(error.InvalidFrame, check_frame(1, &.{ 4, 2 }, &.{ word, word }));
}
