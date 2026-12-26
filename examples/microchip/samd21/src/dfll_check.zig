//! Compares the DFLL48M registers with the mode startup should have left them in. The expected
//! values are literals from DS40001882L §17.8.10 to §17.8.12, independent of the HAL's encoding.
const std = @import("std");

pub const Mode = enum { stopped, open_loop, usb_recovery };

pub const Registers = struct {
    /// DFLLCTRL.
    control: u16,
    /// DFLLMUL.
    multiplier: u32,
    /// DFLLVAL.
    value: u32,
};

pub fn matches(mode: Mode, registers: Registers, coarse: u6, fine: u10) bool {
    return switch (mode) {
        .stopped => registers.control == 0,
        .open_loop => registers.value & 0xffff == @as(u32, coarse) << 10 | fine and
            registers.control == 0x0002, // ENABLE.
        // The loop moves FINE. COARSE stays at the written value (DS 17.6.7.2.2).
        .usb_recovery => registers.control == 0x0126 and // ENABLE, MODE, USBCRM, CCDIS.
            registers.multiplier == 0x1c0a_bb80 and // CSTEP 7, FSTEP 10, MUL 48000.
            registers.value >> 10 & 0x3f == coarse,
    };
}

const usb: Registers = .{ .control = 0x0126, .multiplier = 0x1c0a_bb80, .value = 0x7e00 };
const open_loop: Registers = .{ .control = 0x0002, .multiplier = 0, .value = 0x7e00 };

fn expect_only(mode: Mode, registers: Registers) !void {
    for (std.enums.values(Mode)) |other|
        try std.testing.expectEqual(other == mode, matches(other, registers, 31, 512));
}

test "each DFLL state matches its own mode and no other" {
    try expect_only(.stopped, .{ .control = 0, .multiplier = 0, .value = 0 });
    try expect_only(.open_loop, open_loop);
    try expect_only(.usb_recovery, usb);
}

test "a skipped DFLL startup write is rejected" {
    var registers = usb;
    registers.control = open_loop.control; // Final DFLLCTRL write.
    try std.testing.expect(!matches(.usb_recovery, registers, 31, 512));
    registers = usb;
    registers.multiplier = 0; // DFLLMUL write.
    try std.testing.expect(!matches(.usb_recovery, registers, 31, 512));
    registers = usb;
    registers.value = 0; // DFLLVAL write.
    try std.testing.expect(!matches(.usb_recovery, registers, 31, 512));
    registers = open_loop;
    registers.value = 0;
    try std.testing.expect(!matches(.open_loop, registers, 31, 512));
}

test "USB recovery accepts a FINE value moved by the loop" {
    var registers = usb;
    registers.value = 31 << 10 | 498;
    try std.testing.expect(matches(.usb_recovery, registers, 31, 512));
    try std.testing.expect(!matches(.open_loop, registers, 31, 512));
}
