//! Run each public reboot entry point in its own host process.
const std = @import("std");
const microzig = @import("microzig");
const rom = @import("rom.zig");
const chip = @import("compatibility.zig").chip;

const RebootArgs = [4]u32;
const arm_bootsel: RebootArgs = .{ 0x0102, 10, 2, 0 };
const riscv_bootsel: RebootArgs = .{ 0x0122, 10, 0x32, 25 };
const pin_mask: u32 = 1 << 25;
const boot_mask: u32 = 3;

var expected: []const RebootArgs = &.{};
var attempts: usize = 0;
var critical: u32 = 0;
var has_otp_lookup = true;
var expect_rp2040_bootsel = false;

pub const rom_test = struct {
    pub var version: u8 = 2;

    pub fn lookup_function(code: rom.Function) ?*const anyopaque {
        return switch (chip) {
            .RP2040 => switch (code) {
                .reset_to_usb_boot => @ptrCast(&reboot_rp2040),
                else => null,
            },
            .RP2350 => switch (code) {
                .reboot => @ptrCast(&reboot_rp2350),
                .get_sys_info => if (has_otp_lookup) @ptrCast(&get_sys_info) else null,
                else => null,
            },
        };
    }

    fn reboot_rp2040(gpio: u32, interfaces: u32) callconv(.c) noreturn {
        if (!expect_rp2040_bootsel or gpio != pin_mask or interfaces != boot_mask) {
            std.debug.print("unexpected RP2040 BOOTSEL call (GPIO mask {x}, interface mask {x})\n", .{ gpio, interfaces });
            std.process.exit(1);
        }
        std.process.exit(0);
    }

    fn get_sys_info(out: [*]u32, len: u32, flags: u32) callconv(.c) i32 {
        if (len != 2 or flags != 2) {
            std.debug.print("unexpected RP2350 OTP query (length {}, flags {x})\n", .{ len, flags });
            std.process.exit(1);
        }
        out[0..2].* = .{ flags, critical };
        return 2;
    }

    fn reboot_rp2350(flags: u32, delay: u32, p0: u32, p1: u32) callconv(.c) i32 {
        const args: RebootArgs = .{ flags, delay, p0, p1 };
        if (attempts >= expected.len or !std.mem.eql(u32, &expected[attempts], &args)) {
            std.debug.print("expected RP2350 ROM calls {any}, got {any} on attempt {}\n", .{ expected, args, attempts + 1 });
            std.process.exit(1);
        }
        attempts += 1;
        if (attempts < expected.len) return -12; // BOOTROM_ERROR_INVALID_STATE.
        std.process.exit(0);
    }
};

const Mode = enum {
    flash,
    bootsel_mask,
    bootsel,
    gpio_zero,
    no_gpio,
    qfn60,
    qfn60_fallback,
    qfn60_no_otp_lookup,
    qfn60_disabled,
    qfn60_secure,
    qfn60_a3,
    qfn60_a4,
    qfn60_riscv,
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.MissingRebootMode;
    const mode = std.meta.stringToEnum(Mode, args[1]) orelse return error.UnknownRebootMode;
    switch (chip) {
        .RP2040 => switch (mode) {
            .flash => {
                microzig.place_psm();
                microzig.expect_flash_reset = true;
                rom.reset_to_flash();
            },
            .bootsel_mask, .bootsel => {
                expect_rp2040_bootsel = true;
                if (mode == .bootsel_mask) rom.reset_to_usb_boot_with_options(pin_mask, boot_mask);
                rom.reset_to_usb_boot_with_gpio(25, 3, true);
            },
            else => return error.WrongChip,
        },
        .RP2350 => switch (mode) {
            .flash => {
                expected = &.{.{ 0x0100, 10, 0, 0 }};
                rom.reset_to_flash();
            },
            .bootsel => {
                expected = &.{.{ 0x0102, 10, 0x32, 47 }};
                rom.reset_to_usb_boot_with_gpio(47, 2, true);
            },
            .gpio_zero => {
                expected = &.{.{ 0x0102, 10, 0x20, 0 }};
                rom.reset_to_usb_boot_with_gpio(0, 0, false);
            },
            .bootsel_mask => {
                expected = &.{.{ 0x0102, 10, 0x23, 25 }};
                rom.reset_to_usb_boot_with_options(pin_mask, boot_mask);
            },
            else => {
                microzig.chip.peripherals.SYSINFO.PACKAGE_SEL.PACKAGE_SEL = 1;
                has_otp_lookup = mode != .qfn60_no_otp_lookup;
                expected = switch (mode) {
                    .no_gpio => &.{.{ 0x0102, 10, 3, 0 }},
                    .qfn60 => &.{riscv_bootsel},
                    .qfn60_fallback, .qfn60_no_otp_lookup => &.{ riscv_bootsel, arm_bootsel },
                    .qfn60_disabled, .qfn60_secure => &.{arm_bootsel},
                    .qfn60_a3, .qfn60_a4, .qfn60_riscv => &.{.{ 0x0102, 10, 0x32, 25 }},
                    else => unreachable,
                };
                critical = switch (mode) {
                    .qfn60_disabled => 1 << 17,
                    .qfn60_secure => 1,
                    else => 0,
                };
                rom_test.version = switch (mode) {
                    .qfn60_a3 => 3,
                    .qfn60_a4 => 4,
                    else => 2,
                };
                if (mode == .no_gpio) rom.reset_to_usb_boot_with_gpio(null, 0x7f, true);
                rom.reset_to_usb_boot_with_gpio(25, 2, true);
            },
        },
    }
}
