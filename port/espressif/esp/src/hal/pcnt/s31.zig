// ESP32-S31 TRM §§28.4–28.5 and ESP-IDF pcnt_ll.h.
const std = @import("std");

test "s31_pcnt_limit_and_filter_boundaries" {
    const rate = 80_000_000;
    const valid: Settings = .{ .low_limit = -32768, .high_limit = 32767, .thresholds = .{ -32767, 32766 } };
    try std.testing.expectEqual(@as(u10, 0), try filter_cycles(valid, rate));
    try std.testing.expectEqual(@as(u10, 1), try filter_cycles(.{ .filter_ns = 1 }, rate));
    try std.testing.expectEqual(@as(u10, 2), try filter_cycles(.{ .filter_ns = 13 }, rate));
    try std.testing.expectEqual(@as(u10, 1023), try filter_cycles(.{ .filter_ns = 12_787 }, rate));
    for ([_]Settings{
        .{ .filter_ns = 12_788 },
        .{ .filter_ns = 0xffffffff },
        .{ .low_limit = 0 },
        .{ .high_limit = 0 },
        .{ .low_limit = -5, .thresholds = .{ -5, null } },
        .{ .high_limit = 5, .thresholds = .{ null, 5 } },
        .{ .high_limit = 5, .thresholds = .{ 6, null } },
    }) |invalid| try std.testing.expectError(error.InvalidConfig, filter_cycles(invalid, rate));
    try std.testing.expectError(error.InvalidConfig, filter_cycles(valid, 0));
    try std.testing.expectEqual(@as(u10, 0), try filter_cycles(.{ .thresholds = .{ 0, 0 } }, rate));
    try std.testing.expectEqual(@as(u32, 40), settle_us(1023, 53_333_333));
}

test "s31_pcnt_edge_control_and_watchpoints" {
    const modes = [2]Mode{
        .{ .falling = .decrement, .rising = .increment, .high = .hold, .low = .invert },
        .{ .falling = .increment, .rising = .decrement },
    };
    const config: Settings = .{ .low_limit = -5, .high_limit = 7, .thresholds = .{ 3, -2 } };
    const encoded = words(config, 1023, modes);
    try std.testing.expectEqual(@as(u32, 0x0966ffff), encoded.conf0);
    try std.testing.expectEqual(@as(u32, 0xfffe0003), encoded.conf1);
    try std.testing.expectEqual(@as(u32, 0xfffb0007), encoded.conf2);
    try std.testing.expectEqual(@as(u32, 0x3800), words(.{}, 0, @splat(.{})).conf0);
    try std.testing.expectEqual(@as(u32, 0x7800), words(.{ .thresholds = .{ 0, null } }, 0, @splat(.{})).conf0);
    try std.testing.expectEqual(@as(u32, 0xb800), words(.{ .thresholds = .{ null, 0 } }, 0, @splat(.{})).conf0);
    try std.testing.expectEqual(Event{ .low_limit = true, .zero = true }, event(0x51));
    try std.testing.expectEqual(Event{ .high_limit = true, .zero = true }, event(0x60));
    try std.testing.expectEqual(Event{ .threshold0 = true, .threshold1 = true }, event(0x0d));
    try std.testing.expectEqual(Event{ .zero = true }, event(0x40));
}

pub const Settings = struct {
    low_limit: i16 = -32768,
    high_limit: i16 = 32767,
    thresholds: [2]?i16 = @splat(null),
    filter_ns: u32 = 0,
};
pub const EdgeAction = enum(u2) { hold, increment, decrement };
pub const ControlAction = enum(u2) { keep, invert, hold };
pub const Mode = packed struct(u8) {
    falling: EdgeAction = .hold,
    rising: EdgeAction = .hold,
    high: ControlAction = .keep,
    low: ControlAction = .keep,
};
pub const Event = struct {
    threshold0: bool = false,
    threshold1: bool = false,
    low_limit: bool = false,
    high_limit: bool = false,
    zero: bool = false,
};
pub const Words = struct { conf0: u32, conf1: u32, conf2: u32 };

pub fn filter_cycles(settings: Settings, rate_hz: u32) error{InvalidConfig}!u10 {
    if (settings.low_limit >= 0 or settings.high_limit <= 0 or rate_hz == 0) return error.InvalidConfig;
    for (settings.thresholds) |threshold| {
        if (threshold) |value| {
            if (value <= settings.low_limit or value >= settings.high_limit) return error.InvalidConfig;
        }
    }
    const cycles = (@as(u64, settings.filter_ns) * rate_hz + 999_999_999) / 1_000_000_000;
    if (cycles > std.math.maxInt(u10)) return error.InvalidConfig;
    return @intCast(cycles);
}

pub fn settle_us(cycles: u10, rate_hz: u32) u32 {
    if (cycles == 0) return 0;
    return @intCast((@as(u64, cycles) * 2_000_000 + rate_hz - 1) / rate_hz + 1);
}

pub fn words(settings: Settings, cycles: u10, modes: [2]Mode) Words {
    const conf0: packed struct(u32) {
        filter_cycles: u10,
        filter_enabled: bool,
        zero_enabled: bool = true,
        high_limit_enabled: bool = true,
        low_limit_enabled: bool = true,
        threshold0_enabled: bool,
        threshold1_enabled: bool,
        channel0: Mode,
        channel1: Mode,
    } = .{
        .filter_cycles = cycles,
        .filter_enabled = cycles != 0,
        .threshold0_enabled = settings.thresholds[0] != null,
        .threshold1_enabled = settings.thresholds[1] != null,
        .channel0 = modes[0],
        .channel1 = modes[1],
    };
    return .{
        .conf0 = @bitCast(conf0),
        .conf1 = pair(settings.thresholds[0] orelse 0, settings.thresholds[1] orelse 0),
        .conf2 = pair(settings.high_limit, settings.low_limit),
    };
}

fn pair(first: i16, second: i16) u32 {
    const word: packed struct(u32) { first: i16, second: i16 } = .{ .first = first, .second = second };
    return @bitCast(word);
}

pub fn event(status: u32) Event {
    return .{
        .threshold1 = status & (1 << 2) != 0,
        .threshold0 = status & (1 << 3) != 0,
        .low_limit = status & (1 << 4) != 0,
        .high_limit = status & (1 << 5) != 0,
        .zero = status & (1 << 6) != 0,
    };
}
