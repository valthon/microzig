const std = @import("std");

test "s31_mcpwm_period_duty_boundaries" {
    try std.testing.expectError(error.InvalidConfig, timer_word(0, 2, .{ null, null }));
    try std.testing.expectError(error.InvalidConfig, timer_word(257, 2, .{ null, null }));
    try std.testing.expectError(error.InvalidConfig, timer_word(1, 1, .{ null, null }));
    try std.testing.expectError(error.InvalidConfig, timer_word(1, 65536, .{ null, null }));
    try std.testing.expectError(error.InvalidConfig, timer_word(1, 2, .{ 35, 35 }));
    try std.testing.expectEqual(@as(u32, 0x100), try timer_word(1, 2, .{ null, null }));
    try std.testing.expectEqual(@as(u32, 0xfffeff), try timer_word(256, 65535, .{ 35, 54 }));
    try std.testing.expectEqual(@as(u16, 0), try duty_word(2, 0));
    try std.testing.expectEqual(@as(u16, 2), try duty_word(2, 2));
    try std.testing.expectEqual(@as(u16, 65535), try duty_word(65535, 65535));
    try std.testing.expectError(error.InvalidDuty, duty_word(2, 3));
}

test "s31_mcpwm_force_brake_words" {
    try std.testing.expectEqual(@as(u32, 0x140), idle_force(0));
    try std.testing.expectEqual(@as(u32, 0x280), idle_force(1));
    try std.testing.expectEqual(@as(u32, 1), release_at_zero);
    try std.testing.expectEqual(@as(u32, 0x22), compare_at_period);
    try std.testing.expectEqual(@as(u32, 0x12), waveform(.a));
    try std.testing.expectEqual(@as(u32, 0x42), waveform(.b));
    try std.testing.expectEqual(@as(u32, 0x505080), brake(.unit0, 0));
    try std.testing.expectEqual(@as(u32, 0xa0a040), brake(.unit1, 1));
    try std.testing.expectEqual(@as(u32, 0x505020), brake(.unit2, 0));
    try std.testing.expectEqual(@as(u32, 1 << 26), fault_flag(.unit2));
    try std.testing.expectEqual(@as(u32, 1 << 29), capture_flag(.channel2));
}

pub const Unit = enum(u2) { unit0, unit1, unit2 };
pub const Channel = enum(u2) { channel0, channel1, channel2 };
pub const Output = enum(u1) { a, b };
// MCPWM timer, generator, brake and interrupt words (TRM §§31.3–31.4).
pub const release_at_zero: u32 = 1;
pub const compare_at_period: u32 = (2 << 4) | 2;

pub fn timer_word(divider: u32, period: u32, pads: [2]?u8) error{InvalidConfig}!u32 {
    if (divider == 0 or divider > 256 or period < 2 or period > 65535)
        return error.InvalidConfig;
    if (pads[0] != null and pads[0] == pads[1]) return error.InvalidConfig;
    return ((period - 1) << 8) | (divider - 1);
}

pub fn duty_word(period: u16, duty: u32) error{InvalidDuty}!u16 {
    if (duty > period) return error.InvalidDuty;
    return @intCast(duty);
}

pub fn idle_force(idle: u1) u32 {
    const level = 1 + @as(u32, idle);
    return (level << 6) | (level << 8);
}

pub fn waveform(output: Output) u32 {
    return 2 | (@as(u32, 1) << if (output == .a) @as(u5, 4) else 6);
}

pub fn brake(unit: Unit, idle: u1) u32 {
    const level = 1 + @as(u32, idle);
    // Select the matching fault for OST and hold both outputs in either direction.
    return bit(7 - @as(u5, @backingInt(unit))) |
        (level << 12) | (level << 14) | (level << 20) | (level << 22);
}

pub fn fault_flag(unit: Unit) u32 {
    return bit(24 + @as(u5, @backingInt(unit)));
}

pub fn capture_flag(channel: Channel) u32 {
    return bit(27 + @as(u5, @backingInt(channel)));
}

fn bit(index: u5) u32 {
    return @as(u32, 1) << index;
}
