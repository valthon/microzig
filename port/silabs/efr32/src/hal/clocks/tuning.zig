const std = @import("std");

pub const HfxoTuning = struct { xi: u8, xo: u8 };

pub fn hfxo(device: ?u8, user_token: u16, board: u8) HfxoTuning {
    const xi = device orelse (std.math.cast(u8, user_token) orelse board);
    // The crystal load is asymmetric on this part (SDK em_cmu.c, ctuneDelta).
    return .{ .xi = xi, .xo = xi +| 40 };
}

test "factory module, manufacturing token, then board tuning" {
    try std.testing.expectEqual(HfxoTuning{ .xi = 1, .xo = 41 }, hfxo(1, 95, 32));
    try std.testing.expectEqual(HfxoTuning{ .xi = 95, .xo = 135 }, hfxo(null, 95, 32));
    try std.testing.expectEqual(HfxoTuning{ .xi = 32, .xo = 72 }, hfxo(null, 256, 32));
    try std.testing.expectEqual(HfxoTuning{ .xi = 32, .xo = 72 }, hfxo(null, 0xffff, 32));
    try std.testing.expectEqual(HfxoTuning{ .xi = 215, .xo = 255 }, hfxo(null, 215, 32));
    try std.testing.expectEqual(HfxoTuning{ .xi = 216, .xo = 255 }, hfxo(216, 95, 32));
}

pub fn lfxo_captune(comptime value: u7) u7 {
    // RM §9.5.5.5. GAIN separately supports all four values (DS Table 4.26).
    if (value > 0x4f) @compileError("LFXO CAPTUNE must be at most 0x4f");
    return value;
}

test "LFXO calibration endpoint" {
    try std.testing.expectEqual(@as(u7, 0x4f), lfxo_captune(0x4f));
}
