const std = @import("std");
const builtin = @import("builtin");

const microzig = @import("microzig");
const ResetRegs = @TypeOf(microzig.chip.peripherals.RESETS.*);
const RESETS = if (builtin.is_test) &test_registers else microzig.chip.peripherals.RESETS;
const resets_set = if (builtin.is_test) &test_set_registers else hw.set_alias(RESETS);
const resets_clear = if (builtin.is_test) &test_clear_registers else hw.clear_alias(RESETS);
const chip: @import("chip.zig").Chip = if (builtin.is_test) .RP2040 else @import("compatibility.zig").chip;
const hw = @import("hw.zig");
const max_sys_hz = @import("clocks/common.zig").max_sys_hz;

pub const Mask =
    switch (chip) {
        .RP2040 => packed struct(u32) {
            pub inline fn only(tag: std.meta.FieldEnum(Mask)) Mask {
                var empty = std.mem.zeroes(Mask);
                @field(empty, @tagName(tag)) = true;
                return empty;
            }

            adc: bool = true,
            busctrl: bool = true,
            dma: bool = true,
            i2c0: bool = true,
            i2c1: bool = true,
            io_bank0: bool = true,
            io_qspi: bool = true,
            jtag: bool = true,
            pads_bank0: bool = true,
            pads_qspi: bool = true,
            pio0: bool = true,
            pio1: bool = true,
            pll_sys: bool = true,
            pll_usb: bool = true,
            pwm: bool = true,
            rtc: bool = true,
            spi0: bool = true,
            spi1: bool = true,
            syscfg: bool = true,
            sysinfo: bool = true,
            tbman: bool = true,
            timer: bool = true,
            uart0: bool = true,
            uart1: bool = true,
            usbctrl: bool = true,
            padding: u7 = 0,
        },
        .RP2350 => packed struct(u32) {
            pub inline fn only(tag: std.meta.FieldEnum(Mask)) Mask {
                var empty = std.mem.zeroes(Mask);
                @field(empty, @tagName(tag)) = true;
                return empty;
            }

            adc: bool = true,
            busctrl: bool = true,
            dma: bool = true,
            hstx: bool = true,
            i2c0: bool = true,
            i2c1: bool = true,
            io_bank0: bool = true,
            io_qspi: bool = true,
            jtag: bool = true,
            pads_bank0: bool = true,
            pads_qspi: bool = true,
            pio0: bool = true,
            pio1: bool = true,
            pio2: bool = true,
            pll_sys: bool = true,
            pll_usb: bool = true,
            pwm: bool = true,
            sha256: bool = true,
            spi0: bool = true,
            spi1: bool = true,
            syscfg: bool = true,
            sysinfo: bool = true,
            tbman: bool = true,
            timer0: bool = true,
            timer1: bool = true,
            trng: bool = true,
            uart0: bool = true,
            uart1: bool = true,
            usbctrl: bool = true,
            padding: u3 = 0,
        },
    };

const ResetAction = enum { pulse, assert, release };

fn write_reset(comptime action: ResetAction, mask: Mask) void {
    const system_timer = @import("system_timer.zig");
    const may_change_timer = if (chip == .RP2040) action == .pulse or mask.timer else false;
    const cs: ?microzig.interrupt.CriticalSection =
        if (!builtin.is_test and may_change_timer) microzig.interrupt.enter_critical_section() else null;
    defer if (cs) |section| section.leave();

    // A pulse overwrites the entire RESET register, so it can release TIMER
    // even if the mask does not select it (RP2040 §2.14).
    const changes_timer = if (chip == .RP2040 and may_change_timer) switch (action) {
        .pulse => mask.timer or timer_reset_asserted(),
        .assert => !timer_reset_asserted(),
        .release => timer_reset_asserted(),
    } else false;
    if (changes_timer) system_timer.mark_timing_change();
    defer if (changes_timer) system_timer.mark_timing_change();

    const raw_mask: u32 = @bitCast(mask);
    switch (action) {
        .pulse => {
            RESETS.RESET.write_raw(raw_mask);
            RESETS.RESET.write_raw(0);
        },
        .assert => resets_set.RESET.write_raw(raw_mask),
        .release => resets_clear.RESET.write_raw(raw_mask),
    }
}

pub fn reset(mask: Mask) void {
    write_reset(.pulse, mask);
    wait_for_reset_done(mask);
}

pub inline fn reset_block(mask: Mask) void {
    write_reset(.assert, mask);
}

pub inline fn unreset_block(mask: Mask) void {
    write_reset(.release, mask);
}

pub fn unreset_block_wait(mask: Mask) void {
    unreset_block(mask);
    wait_for_reset_done(mask);
}

fn timer_reset_asserted() bool {
    const timer_bit: u32 = @bitCast(Mask.only(.timer));
    return RESETS.RESET.raw & timer_bit != 0;
}

/// RP2040 §2.14: RESET_DONE indicates completion of reset release.
pub fn timer_ready() bool {
    return !timer_reset_asserted() and reset_done(.only(.timer));
}

inline fn wait_for_reset_done(mask: Mask) void {
    _ = wait_for_reset_done_bounded(mask, if (builtin.is_test) 1 else max_sys_hz / 100) catch @panic("reset timed out");
}

/// RP2040 §2.14 and RP2350 §7.5: a reset is complete when RESET_DONE is set.
pub fn wait_for_reset_done_bounded(mask: Mask, max_reads: u32) error{Timeout}!u32 {
    const raw_mask: u32 = @bitCast(mask);
    return @import("clocks/common.zig").poll_register(&RESETS.RESET_DONE.raw, raw_mask, raw_mask, max_reads, 10_000);
}

pub fn reset_done(mask: Mask) bool {
    const raw_mask: u32 = @bitCast(mask);

    return @as(u32, @bitCast(RESETS.RESET_DONE.read())) & raw_mask == raw_mask;
}

pub const masks = struct {
    /// Mask of peripherals that should be reset at initialization.
    ///
    /// Used with reset_block(), so "true" in this context means "reset this peripheral"
    pub const init = val: {
        var tmp: Mask = .{};

        tmp.io_qspi = false;
        tmp.pads_qspi = false;
        tmp.pll_usb = false;
        tmp.usbctrl = false;
        tmp.syscfg = false;
        tmp.pll_sys = false;

        break :val tmp;
    };

    /// Mask of all peripherals
    ///
    /// Used with unreset_block(), so "true" in this context means "bring this peripheral out of reset"
    pub const all = Mask{};

    /// Mask of peripherals that are only dependent on sys and ref clocks, meaning
    /// no clock configuration is required for normal operation.
    ///
    /// Used with unreset_block(), so "true" in this context means "bring this peripheral out of reset"
    pub const clocked_by_sys_and_ref = val: {
        var tmp: Mask = .{};

        tmp.adc = false;
        tmp.spi0 = false;
        tmp.spi1 = false;
        tmp.uart0 = false;
        tmp.uart1 = false;
        tmp.usbctrl = false;
        switch (chip) {
            .RP2040 => {
                tmp.rtc = false;
            },
            .RP2350 => {
                tmp.hstx = false;
            },
        }
        break :val tmp;
    };
};

var test_registers: ResetRegs = std.mem.zeroes(ResetRegs);
var test_set_registers: ResetRegs = std.mem.zeroes(ResetRegs);
var test_clear_registers: ResetRegs = std.mem.zeroes(ResetRegs);

test "watchdog stamp is invalid after TIMER reset" {
    if (!@import("i2c-test-options").use_fake_registers) return error.SkipZigTest;
    const timer = @import("system_timer.zig").num(0);
    const RunTime = @import("watchdog_time.zig").RunTime;
    const timer_mask: Mask = .only(.timer);
    const timer_bit: u32 = @bitCast(timer_mask);
    const adc_mask: Mask = .only(.adc);
    const adc_bit: u32 = @bitCast(adc_mask);
    test_registers = std.mem.zeroes(ResetRegs);
    test_registers.RESET_DONE.write_raw(timer_bit | adc_bit);

    const timing: RunTime = .{ .timer_stamp = timer.timing_stamp() };
    reset(adc_mask);
    try std.testing.expect(timing.timer_unchanged(timer.timing_stamp()));
    reset(timer_mask);
    try std.testing.expect(timer.timing_stamp() != null);
    try std.testing.expect(!timing.timer_unchanged(timer.timing_stamp()));

    const before: RunTime = .{ .timer_stamp = timer.timing_stamp() };
    // Model the hardware after assertion, independently of the alias writes above.
    test_registers.RESET.write_raw(timer_bit);
    try std.testing.expectEqual(null, timer.timing_stamp());
    reset(adc_mask);
    try std.testing.expect(timer.timing_stamp() != null);
    try std.testing.expect(!before.timer_unchanged(timer.timing_stamp()));

    test_registers.RESET_DONE.write_raw(adc_bit);
    try std.testing.expectEqual(null, timer.timing_stamp());
    test_registers.RESET_DONE.write_raw(timer_bit | adc_bit);
}

test "TIMER reset aliases write the requested mask and invalidate on transitions" {
    if (!@import("i2c-test-options").use_fake_registers) return error.SkipZigTest;
    const timer = @import("system_timer.zig").num(0);
    const timer_mask: Mask = .only(.timer);
    const timer_bit: u32 = @bitCast(timer_mask);
    test_registers.RESET.write_raw(0);
    test_registers.RESET_DONE.write_raw(timer_bit);
    test_set_registers.RESET.write_raw(0);
    test_clear_registers.RESET.write_raw(0);

    const before_assert = timer.timing_stamp().?;
    reset_block(timer_mask);
    try std.testing.expectEqual(timer_bit, test_set_registers.RESET.raw);
    try std.testing.expectEqual(0, test_clear_registers.RESET.raw);
    // The fake alias registers record writes. Sample in the ready state
    // to isolate the assertion's effect on the stamp.
    try std.testing.expect(before_assert != timer.timing_stamp().?);

    inline for (.{ unreset_block, unreset_block_wait }) |release| {
        const before_release = timer.timing_stamp().?;
        test_registers.RESET.write_raw(timer_bit);
        test_set_registers.RESET.write_raw(0);
        test_clear_registers.RESET.write_raw(0);
        release(timer_mask);
        try std.testing.expectEqual(timer_bit, test_clear_registers.RESET.raw);
        try std.testing.expectEqual(0, test_set_registers.RESET.raw);
        test_registers.RESET.write_raw(0);
        try std.testing.expect(before_release != timer.timing_stamp().?);
    }
}

test "releasing an already-running TIMER preserves its watchdog stamp" {
    if (!@import("i2c-test-options").use_fake_registers) return error.SkipZigTest;
    const timer = @import("system_timer.zig").num(0);
    const timer_mask: Mask = .only(.timer);
    const timer_bit: u32 = @bitCast(timer_mask);
    test_registers.RESET.write_raw(0);
    test_registers.RESET_DONE.write_raw(timer_bit);

    inline for (.{ unreset_block, unreset_block_wait }) |release| {
        const before = timer.timing_stamp().?;
        test_clear_registers.RESET.write_raw(0);
        release(timer_mask);
        try std.testing.expectEqual(timer_bit, test_clear_registers.RESET.raw);
        try std.testing.expectEqual(before, timer.timing_stamp().?);
    }
}

test "asserting an already-reset TIMER preserves the timing generation" {
    if (!@import("i2c-test-options").use_fake_registers) return error.SkipZigTest;
    const timer = @import("system_timer.zig").num(0);
    const timer_mask: Mask = .only(.timer);
    const timer_bit: u32 = @bitCast(timer_mask);
    test_registers.RESET.write_raw(0);
    test_registers.RESET_DONE.write_raw(timer_bit);
    const before = timer.timing_stamp().?;

    test_registers.RESET.write_raw(timer_bit);
    test_set_registers.RESET.write_raw(0);
    reset_block(timer_mask);
    try std.testing.expectEqual(timer_bit, test_set_registers.RESET.raw);
    try std.testing.expectEqual(null, timer.timing_stamp());
    // Restore readiness in the fake registers to inspect the generation.
    test_registers.RESET.write_raw(0);
    try std.testing.expectEqual(before, timer.timing_stamp().?);
}
