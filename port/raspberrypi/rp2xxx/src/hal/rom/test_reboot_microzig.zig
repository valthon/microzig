//! Host ROM and reset MMIO fixtures for the public reboot entry points.
const std = @import("std");
pub const config = @import("rom-test-config");

pub const chip = struct {
    pub const peripherals = struct {
        pub const SYSINFO = &sysinfo;
        pub const WATCHDOG = &watchdog;
        /// Placed by `place_psm` before the flash reset runs.
        pub var PSM: *Psm = undefined;
    };
};

const PackageSelect = struct {
    PACKAGE_SEL: u1 = 0,

    pub fn read(self: *const @This()) @This() {
        return self.*;
    }
};

var sysinfo: struct { PACKAGE_SEL: PackageSelect = .{} } = .{};

pub var expect_flash_reset = false;
const Phase = enum { running, stopped, domains_selected, scratch_cleared };
var phase: Phase = .running;

fn require(ok: bool, message: []const u8) void {
    if (!expect_flash_reset) {
        std.debug.print("unexpected RP2040 watchdog activity outside flash mode\n", .{});
        std.process.exit(1);
    }
    if (!ok) {
        std.debug.print("RP2040 watchdog: {s}\n", .{message});
        std.process.exit(1);
    }
}

const Control = struct {
    pub const underlying_type = struct {
        TIME: u24,
        PAUSE_JTAG: u1,
        PAUSE_DBG0: u1,
        PAUSE_DBG1: u1,
        ENABLE: u1,
        TRIGGER: u1,
    };

    pub fn write(_: *@This(), value: underlying_type) void {
        require(value.ENABLE == 0 and value.TIME == 0 and
            value.PAUSE_JTAG == 0 and value.PAUSE_DBG0 == 0 and value.PAUSE_DBG1 == 0, "expected countdown and debug pauses off");
        if (value.TRIGGER == 0) {
            require(phase == .running, "unexpected watchdog stop");
            phase = .stopped;
            return;
        }
        require(phase == .scratch_cleared and watchdog.SCRATCH4.value == 0, "trigger before clearing boot magic");
        std.process.exit(0);
    }
};

const Scratch = struct {
    value: u32 = 0xb007c0d3,

    pub fn write_raw(self: *@This(), value: u32) void {
        require(phase == .domains_selected, "boot magic cleared before selecting reset domains");
        self.value = value;
        phase = .scratch_cleared;
    }
};

const WatchdogSelect = extern struct {
    raw: u32 = 0,

    pub fn write(self: *@This(), bits: anytype) void {
        require(self == &chip.peripherals.PSM.wdsel_set, "expected WDSEL SET alias");
        require(phase == .stopped, "reset domains selected before stopping the watchdog");
        require(bits.ROSC == 0 and bits.XOSC == 0 and bits.CLOCKS == 1 and bits.RESETS == 1 and
            bits.BUSFABRIC == 1 and bits.ROM == 1 and bits.SRAM0 == 1 and bits.SRAM1 == 1 and
            bits.SRAM2 == 1 and bits.SRAM3 == 1 and bits.SRAM4 == 1 and bits.SRAM5 == 1 and
            bits.XIP == 1 and bits.VREG_AND_CHIP_RESET == 1 and bits.SIO == 1 and
            bits.PROC0 == 1 and bits.PROC1 == 1, "wrong watchdog reset domains");
        phase = .domains_selected;
    }
};

var watchdog: struct { CTRL: Control = .{}, SCRATCH4: Scratch = .{} } = .{};
const Psm = extern struct {
    WDSEL: WatchdogSelect = .{},
    padding: [0x2000 - @sizeOf(WatchdogSelect)]u8 = @splat(0),
    wdsel_set: WatchdogSelect = .{},
};

/// The HAL reaches the SET alias by ORing 0x2000 into the WDSEL address, so
/// `wdsel_set` is the alias only when that bit of the WDSEL address is clear.
/// A static `align(0x4000)` cannot promise that: on x86_64-windows a global
/// aligned above 4 KiB can land on any 4 KiB boundary. Place the fixture at
/// run time instead, in the half of this buffer whose address has bit 13 clear.
var psm_storage: [0x2000 + @sizeOf(Psm)]u8 align(@alignOf(Psm)) = undefined;

pub fn place_psm() void {
    const base = @intFromPtr(&psm_storage);
    const offset: usize = if (base & 0x2000 == 0) 0 else 0x2000;
    const psm: *Psm = @ptrCast(@alignCast(psm_storage[offset..][0..@sizeOf(Psm)]));
    psm.* = .{};
    chip.peripherals.PSM = psm;
    if (@intFromPtr(&psm.WDSEL) | 0x2000 != @intFromPtr(&psm.wdsel_set)) {
        std.debug.print("RP2040 watchdog fixture: WDSEL at {x} has no SET alias slot\n", .{@intFromPtr(&psm.WDSEL)});
        std.process.exit(1);
    }
}
