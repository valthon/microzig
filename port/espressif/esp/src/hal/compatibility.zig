const std = @import("std");
const microzig = @import("microzig");

pub const Chip = enum {
    esp32_c3,
    esp32_c6,
    esp32_h2,
    esp32_s31,
    esp32_p4,
};

pub const chip: Chip = blk: {
    if (std.mem.eql(u8, microzig.config.chip_name, "ESP32-C3")) {
        break :blk .esp32_c3;
    } else if (std.mem.eql(u8, microzig.config.chip_name, "ESP32-C6")) {
        break :blk .esp32_c6;
    } else if (std.mem.eql(u8, microzig.config.chip_name, "ESP32-H2")) {
        break :blk .esp32_h2;
    } else if (std.mem.eql(u8, microzig.config.chip_name, "ESP32-S31")) {
        break :blk .esp32_s31;
    } else if (std.mem.eql(u8, microzig.config.chip_name, "ESP32-P4")) {
        break :blk .esp32_p4;
    } else {
        @compileError(std.fmt.comptimePrint("Unsupported chip for ESP HAL: \"{s}\"", .{microzig.config.chip_name}));
    }
};

/// Fails compilation when a HAL module that only drives ESP32-C3 registers is used on another
/// chip, instead of failing later on a missing or differently laid out register.
pub fn require_esp32_c3(comptime module: []const u8) void {
    if (@import("builtin").is_test) return;
    if (chip != .esp32_c3)
        @compileError(module ++ " drives ESP32-C3 registers only and is not ported to " ++ @tagName(chip));
}

/// Keep unported HAL namespaces from resolving chip-specific register types on H2.
pub fn require_not_esp32_h2(comptime module: []const u8) void {
    if (chip == .esp32_h2)
        @compileError(module ++ " is not ported to ESP32-H2");
}

/// Reject HAL modules outside the S31 bring-up scope before resolving their registers.
pub fn require_not_esp32_s31(comptime module: []const u8) void {
    if (chip == .esp32_s31)
        @compileError(module ++ " is not ported to ESP32-S31");
}

pub const has_clic = chip == .esp32_s31 or chip == .esp32_p4;

pub fn require_not_esp32_p4(comptime module: []const u8) void {
    if (chip == .esp32_p4)
        @compileError(module ++ " is not ported to ESP32-P4");
}
