const std = @import("std");
const microzig = @import("microzig");
const compatibility = @import("compatibility.zig");
const chip: @import("chip.zig").Chip = if (@import("builtin").is_test) .RP2040 else compatibility.chip;

pub fn num(n: u1) Timer {
    if (chip == .RP2040) std.debug.assert(n == 0);
    return @fromBackingInt(n);
}

// Callers serialize TIMER writes, pauses and resets across cores.
var timing_generation: u32 = 0;

/// Mark both sides of RP2040 counter changes with local interrupts masked
/// so watchdog readers can detect an overlap.
pub fn mark_timing_change() void {
    if (chip == .RP2040) {
        const generation = @atomicLoad(u32, &timing_generation, .seq_cst);
        @atomicStore(u32, &timing_generation, generation +% 1, .seq_cst);
    }
}

pub const Timer = enum(u1) {
    _,

    /// Reads the current value of the timer (multicore safe).
    pub fn read(timer: Timer) u64 {
        const regs = timer.get_regs();

        var high_word = regs.TIMERAWH.read().TIMERAWH;
        return while (true) {
            const low_word = regs.TIMERAWL.read().TIMERAWL;
            const next_high_word = regs.TIMERAWH.read().TIMERAWH;
            if (next_high_word == high_word)
                break @as(u64, @intCast(high_word)) << 32 | low_word;

            high_word = next_high_word;
        } else unreachable;
    }

    /// Reads the current value of the low word of the timer. Use this when
    /// scheduling alarms.
    pub fn read_low(timer: Timer) u32 {
        return timer.get_regs().TIMERAWL.read().TIMERAWL;
    }

    /// Overrides the current timer value. WARN: **The use of this function on
    /// timer 0 is not recommended as it is used by the time hal (aka it is
    /// used in time.sleep_us/ms).**
    pub fn write(timer: Timer, value: u64) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        mark_timing_change();
        defer mark_timing_change();
        const regs = timer.get_regs();
        regs.TIMELW.write(.{ .TIMELW = @truncate(value) });
        regs.TIMEHW.write(.{ .TIMEHW = @truncate(value >> 32) });
    }

    /// Pause or resume the counter. On RP2040, use this instead of
    /// writing PAUSE directly while relying on the watchdog time estimate.
    pub fn set_paused(timer: Timer, paused: bool) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const regs = timer.get_regs();
        if ((regs.PAUSE.read().PAUSE != 0) == paused) return;
        mark_timing_change();
        defer mark_timing_change();
        regs.PAUSE.write(.{ .PAUSE = @intFromBool(paused) });
    }

    pub fn timing_stamp(timer: Timer) ?u32 {
        const generation = @atomicLoad(u32, &timing_generation, .seq_cst);
        if (generation & 1 != 0) return null;
        if (chip == .RP2040 and !@import("resets.zig").timer_ready()) return null;
        if (timer.get_regs().PAUSE.read().PAUSE != 0) return null;
        if (chip == .RP2040 and @atomicLoad(u32, &timing_generation, .seq_cst) != generation) return null;
        return generation;
    }

    /// Enables or disables the interrupt for the given alarm.
    pub fn set_interrupt_enabled(timer: Timer, alarm: Alarm, enable: bool) void {
        const regs = timer.get_regs();
        switch (alarm) {
            .alarm0 => regs.INTE.modify(.{ .ALARM_0 = @intFromBool(enable) }),
            .alarm1 => regs.INTE.modify(.{ .ALARM_1 = @intFromBool(enable) }),
            .alarm2 => regs.INTE.modify(.{ .ALARM_2 = @intFromBool(enable) }),
            .alarm3 => regs.INTE.modify(.{ .ALARM_3 = @intFromBool(enable) }),
        }
    }

    /// Clears the interrupt flag for the given alarm.
    pub fn clear_interrupt(timer: Timer, alarm: Alarm) void {
        const regs = timer.get_regs();
        regs.INTR.write_raw(@as(u4, 1) << @backingInt(alarm));
    }

    /// Schedules an alarm to be triggered when the low word of the timer
    /// reaches the given value.
    pub fn schedule_alarm(timer: Timer, alarm: Alarm, at: u32) void {
        const regs = timer.get_regs();
        switch (alarm) {
            .alarm0 => regs.ALARM0.write(.{ .ALARM0 = at }),
            .alarm1 => regs.ALARM1.write(.{ .ALARM1 = at }),
            .alarm2 => regs.ALARM2.write(.{ .ALARM2 = at }),
            .alarm3 => regs.ALARM3.write(.{ .ALARM3 = at }),
        }
    }

    /// Stop an alarm before it triggers.
    pub fn stop_alarm(timer: Timer, alarm: Alarm) void {
        const regs = timer.get_regs();
        regs.ARMED.write(.{ .ARMED = @as(u4, 1) << @backingInt(alarm) });
    }

    pub fn get_regs(timer: Timer) *volatile Regs {
        return switch (chip) {
            .RP2040 => switch (@backingInt(timer)) {
                0 => if (@import("builtin").is_test) &test_registers else microzig.chip.peripherals.TIMER,
                else => @panic("only timer 0 is available on RP2040"),
            },
            .RP2350 => switch (@backingInt(timer)) {
                0 => microzig.chip.peripherals.TIMER0,
                1 => microzig.chip.peripherals.TIMER1,
            },
        };
    }
};

pub const Alarm = enum(u2) {
    alarm0,
    alarm1,
    alarm2,
    alarm3,
};

pub const Regs = switch (chip) {
    .RP2040 => microzig.chip.types.peripherals.TIMER,
    .RP2350 => microzig.chip.types.peripherals.TIMER0,
};

var test_registers: Regs = std.mem.zeroes(Regs);
