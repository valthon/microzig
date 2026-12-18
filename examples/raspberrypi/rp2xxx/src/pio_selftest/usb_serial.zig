const std = @import("std");
const microzig = @import("microzig");
const String = microzig.core.usb.descriptor.String;

const prefix = "PIOSELFTEST-";
const serial_len = prefix.len + 16;
var descriptor: [2 + 2 * serial_len]u8 = undefined;

/// Initialise before starting CDC. The same board identifier survives both
/// USB re-enumeration and a POWMAN restart.
pub fn init() void {
    const hex = std.fmt.bytesToHex(microzig.hal.get_board_id(), .upper);
    var serial: [serial_len]u8 = undefined;
    serial[0..prefix.len].* = prefix.*;
    serial[prefix.len..].* = hex;
    descriptor = String.encode_ascii(serial_len, &serial);
}

pub fn get() String {
    return .{ .data = &descriptor };
}
