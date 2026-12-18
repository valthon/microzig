const std = @import("std");
const microzig = @import("microzig");
const WATCHDOG = microzig.chip.peripherals.WATCHDOG;
const PSM = microzig.chip.peripherals.PSM;
const hw = @import("hw.zig");
const chip = @import("compatibility.zig").chip;
const timer = @import("system_timer.zig").num(0);
const watchdog_time = @import("watchdog_time.zig");

pub const Config =
    switch (chip) {
        .RP2040 => struct {
            // See errata RP2040-E1, duration ends up getting multiplied by 2 reducing the allowable delay range
            duration_us: u23,
            pause_during_debug: bool,
        },
        .RP2350 => struct {
            duration_us: u24,
            pause_during_debug: bool,
        },
    };

var previous_watchdog_delay: ?u24 = null;
// As with the watchdog registers, callers serialize watchdog use across cores.
var rp2040_time: ?watchdog_time.RunTime = null;

/// Configure and enable the watchdog timer
pub fn apply(config: Config) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    previous_watchdog_delay = config.duration_us;

    // Disable WD during changing settings
    disable();

    switch (chip) {
        .RP2040 => hw.set_alias(&PSM.WDSEL).write(.{
            .ROSC = 0,
            .XOSC = 0,
            .CLOCKS = 1,
            .RESETS = 1,
            .BUSFABRIC = 1,
            .ROM = 1,
            .SRAM0 = 1,
            .SRAM1 = 1,
            .SRAM2 = 1,
            .SRAM3 = 1,
            .SRAM4 = 1,
            .SRAM5 = 1,
            .XIP = 1,
            .VREG_AND_CHIP_RESET = 1,
            .SIO = 1,
            .PROC0 = 1,
            .PROC1 = 1,
        }),
        .RP2350 => hw.set_alias(&PSM.WDSEL).write(.{
            .PROC_COLD = 1,
            .OTP = 1,
            .ROSC = 0,
            .XOSC = 0,
            .RESETS = 1,
            .CLOCKS = 1,
            .PSM_READY = 1,
            .BUSFABRIC = 1,
            .ROM = 1,
            .BOOTRAM = 1,
            .SRAM0 = 1,
            .SRAM1 = 1,
            .SRAM2 = 1,
            .SRAM3 = 1,
            .SRAM4 = 1,
            .SRAM5 = 1,
            .SRAM6 = 1,
            .SRAM7 = 1,
            .SRAM8 = 1,
            .SRAM9 = 1,
            .XIP = 1,
            .SIO = 1,
            .ACCESSCTRL = 1,
            .PROC0 = 1,
            .PROC1 = 1,
        }),
    }
    // Tell RESETS hardware to reset everything except ROSC/XOSC on a watchdog reset

    // See errata RP2040-E1, duration needs to be multiplied by 2 for RP2040
    const duration: u24 = if (chip == .RP2040) @as(u24, config.duration_us) << 1 else config.duration_us;
    load(duration);
    WATCHDOG.CTRL.write(.{
        .TIME = 0,
        .PAUSE_JTAG = if (config.pause_during_debug) 1 else 0,
        .PAUSE_DBG0 = if (config.pause_during_debug) 1 else 0,
        .PAUSE_DBG1 = if (config.pause_during_debug) 1 else 0,
        .ENABLE = 0,
        .TRIGGER = 0,
    });

    enable();
}

/// Used in a scratch register to determine if the reboot was due to a user enabled
/// watchdog reset, or ROM code using the watchdog
const WATCHDOG_NON_REBOOT_MAGIC: usize = 0x6ab73121;

/// Enable (resume) the watchdog timer
pub fn enable() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (chip == .RP2040) if (rp2040_time) |*timing| {
        if (timing.started_at == null and timing.timer_unchanged(timer.timing_stamp()))
            timing.started_at = timer.read();
    };
    // Update scratch[4] to distinguish from both the magic number used for rebooting to a
    // specific address, or 0 used to reboot into regular flash path
    WATCHDOG.SCRATCH4.write(.{ .SCRATCH4 = WATCHDOG_NON_REBOOT_MAGIC });

    hw.set_alias(&WATCHDOG.CTRL).write(.{
        .TIME = 0,
        .PAUSE_JTAG = 0,
        .PAUSE_DBG0 = 0,
        .PAUSE_DBG1 = 0,
        .ENABLE = 1,
        .TRIGGER = 0,
    });
}

/// Disable (pause) the watchdog timer
pub inline fn disable() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    hw.clear_alias(&WATCHDOG.CTRL).write(.{
        .TIME = 0,
        .PAUSE_JTAG = 0,
        .PAUSE_DBG0 = 0,
        .PAUSE_DBG1 = 0,
        .ENABLE = 1,
        .TRIGGER = 0,
    });
    if (chip == .RP2040) if (rp2040_time) |*timing| {
        if (timing.started_at != null) {
            if (timing.timer_unchanged(timer.timing_stamp())) {
                timing.pause(timer.read());
            } else {
                timing.started_at = null;
            }
        }
    };
}

/// Update the watchdog delay (pet the watchdog), this should be called periodically
/// to keep the watchdog from triggering
///
/// null for new_delay uses the previously configured delay from apply()
pub fn update(delay_us: ?u24) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    var duration_us: u24 = if (delay_us) |nd| nd else if (previous_watchdog_delay) |pd| pd else std.debug.panic("update() called before watchdog configured with apply()", .{});

    // See errata RP2040-E1, duration needs to be multiplied by 2 for RP2040
    if (chip == .RP2040) duration_us = duration_us << 1;
    load(duration_us);
}

fn load(ticks: u24) void {
    // Sample before the write to keep the remaining budget conservative.
    if (chip == .RP2040) {
        const stamp = timer.timing_stamp();
        const started_at = if (stamp != null and WATCHDOG.CTRL.read().ENABLE != 0) timer.read() else null;
        rp2040_time = .{
            .loaded_us = ticks / 2,
            .started_at = started_at,
            .timer_stamp = if (timer.timing_stamp() == stamp) stamp else null,
        };
    }
    WATCHDOG.LOAD.write(.{ .LOAD = ticks });
}

/// Force a watchdog processor reset to occur
///
/// WARNING: Will reset the MCU!
pub inline fn force() void {
    hw.set_alias(&WATCHDOG.CTRL).write(.{
        .TIME = 0,
        .PAUSE_JTAG = 0,
        .PAUSE_DBG0 = 0,
        .PAUSE_DBG1 = 0,
        .ENABLE = 0,
        .TRIGGER = 1,
    });
}

/// RP2040 D6: whether the elapsed-time record is tracking a running watchdog.
pub fn tracks_enabled() bool {
    return if (rp2040_time) |timing| timing.started_at != null and timing.timer_unchanged(timer.timing_stamp()) else false;
}

/// The remaining microseconds until a watchdog triggers.
/// RP2040 §4.7.2 and erratum E1: retain the programmed LOAD in
/// microseconds and subtract elapsed TIMER ticks. CTRL.TIME is unreliable
/// (Pico SDK hardware/watchdog.h). Explicit HAL pauses stop accumulating
/// elapsed time. Debug halts can make the estimate conservative.
pub fn remaining_us() u24 {
    return switch (chip) {
        .RP2040 => remaining: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const timing = rp2040_time orelse break :remaining 0;
            if (!timing.timer_unchanged(timer.timing_stamp())) break :remaining 0;
            const now = if (timing.started_at != null) timer.read() else 0;
            if (!timing.timer_unchanged(timer.timing_stamp())) break :remaining 0;
            break :remaining timing.remaining_us(now);
        },
        .RP2350 => WATCHDOG.CTRL.read().TIME,
    };
}

const TriggerType = enum {
    UserInitiatedTimer,
    UserInitiatedForce,
    RomInitiatedTimer,
    RomInitiatedForce,
};

/// Check if the watchdog was the reason for the last reboot
///
/// TODO: RP2350 SDK masks this with a ROM function:
///       return watchdog_hw->reason && rom_get_last_boot_type() == BOOT_TYPE_NORMAL;
pub fn caused_reboot() ?TriggerType {
    const scratch4 = WATCHDOG.SCRATCH4.read();
    const reason = WATCHDOG.REASON.read();
    if (reason.TIMER == 0 and reason.FORCE == 0) return null;
    if (scratch4.SCRATCH4 == WATCHDOG_NON_REBOOT_MAGIC) {
        return if (reason.TIMER == 1) .UserInitiatedTimer else .UserInitiatedForce;
    } else {
        return if (reason.TIMER == 1) .RomInitiatedTimer else .RomInitiatedForce;
    }
}
