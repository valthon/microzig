//! Sleep. See docs/design/samd21-low-power.md. "DS" is DS40001882L.
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const dmac = @import("dmac.zig");
const eic = @import("eic.zig");
const power_holds = @import("power_holds.zig");
const rtc = @import("rtc.zig");
const steps = @import("power_steps.zig");
const time = @import("time.zig");

pub const Hold = power_holds.Hold;
pub const Holds = power_holds.Holds;
/// Keeps every standby at idle until the `release` of the same kind. The drivers hold for themselves. A program that uses
/// a block without a driver takes `.application`.
pub const hold = power_holds.hold;
pub const release = power_holds.release;

/// The sleep modes that this driver can enter. Any other one does not compile.
pub const Mode = steps.Mode;
pub const Error = steps.Error;
pub const Slept = steps.Slept;

/// Sleeps until `guard.ready()` returns true, `hal.time` has reached `until`, or an interrupt comes. One call is one
/// sleep, so call it in a loop. In `.idle` SysTick ends it after 262 ms at the latest, and in `.standby` an overflow of the
/// RTC after 47 h.
///
/// In `.standby` only the RTC, the watchdog, their interrupts and the lines of `eic.attach_wake` go on. While something
/// holds, or a DMA channel is enabled, it is an idle, and `Slept.held_by` says why. `hal.time` gains the least time that can
/// have passed: without `rtc.calibrate` it falls behind by up to 49 %, and `until` comes later by as much.
///
/// `guard` is asked with interrupts masked before the CPU stops, so what a handler has announced before is not slept over.
/// `ready` has to be short, and may be asked often. A handler that runs before the CPU stops, or between two parts of the
/// sleep, ends the call only through the guard.
///
/// `until` and `.standby` need a running `hal.rtc`. The call never returns `.deadline` early.
pub fn sleep(comptime mode: Mode, until: ?microzig.drivers.time.Absolute, guard: anytype) Error!Slept {
    return steps.sleep(Registers{}, mode, if (until) |end| end.to_us() else null, guard);
}

const Registers = struct {
    const scb = microzig.cpu.peripherals.scb;
    const nvic = microzig.cpu.peripherals.nvic;
    const systick = microzig.cpu.peripherals.systick;

    pub fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
        return microzig.interrupt.enter_critical_section();
    }

    pub fn is_foreground(_: Registers) bool {
        return !microzig.cpu.executing_isr() and microzig.interrupt.globally_enabled();
    }

    pub fn now(_: Registers) u64 {
        return time.get_time_since_boot().to_us();
    }

    pub fn time_offset(_: Registers) u64 {
        return time.get_offset();
    }

    pub fn cycles_per_us(_: Registers) u32 {
        return clocks.main_hz / 1_000_000;
    }

    pub fn rtc_is_running(_: Registers) bool {
        return rtc.is_running();
    }

    pub fn stamp(_: Registers) !rtc.Stamp {
        return rtc.stamp();
    }

    pub fn holds(_: Registers) Holds {
        var found = power_holds.all();
        found.dma = dmac.has_enabled_channel();
        return found;
    }

    /// Whether a write is on its way.
    pub fn watchdog_is_busy(_: Registers) bool {
        return microzig.chip.peripherals.WDT.STATUS.read().SYNCBUSY != 0;
    }

    pub fn arm_wake_lines(_: Registers) void {
        eic.arm_wake_lines();
    }

    pub fn take_wake_lines(_: Registers) u16 {
        return eic.take_wake_lines();
    }

    /// Whether SysTick has wrapped since the last read of its register, which clears that (ARM B3.3.1).
    pub fn take_wrap(_: Registers) bool {
        return systick.CTRL.read().COUNTFLAG != 0;
    }

    /// Writes the register whole. A read would take the wrap.
    pub fn set_wrap_interrupt(_: Registers, enabled: bool) void {
        systick.CTRL.write_raw(if (enabled) 0b111 else 0b101);
    }

    pub fn is_wrap_pending(_: Registers) bool {
        return scb.ICSR.read().PENDSTSET != 0;
    }

    pub fn count_wrap(_: Registers) void {
        time.count_wrap();
    }

    pub fn advance(_: Registers, us: u64) void {
        time.advance(us);
    }

    pub fn fastest_rate(_: Registers) u32 {
        return rtc.fastest_rate();
    }

    pub fn slowest_rate(_: Registers) u32 {
        return rtc.slowest_rate();
    }

    pub fn set_sleep_end(_: Registers, count: u64) !void {
        try rtc.set_sleep_end(count);
    }

    pub fn clear_sleep_end(_: Registers) void {
        rtc.clear_sleep_end();
    }

    pub fn has_sleep_end(_: Registers) bool {
        return rtc.has_sleep_end();
    }

    /// Startup has selected Idle 0 in PM.SLEEP and cleared SCR.SLEEPDEEP, which selects Standby (DS 16.6.2.8). A
    /// pending interrupt ends WFI with interrupts masked too: measured in both modes, and DS 16.6.2.8.2 says it for
    /// Standby.
    pub fn wait_for_interrupt(_: Registers, mode: Mode) void {
        const sleep_deep = 1 << 2;
        if (mode == .standby) scb.SCR.write_raw(sleep_deep);
        defer if (mode == .standby) scb.SCR.write_raw(0);
        asm volatile (
            \\ dsb
            \\ wfi
            \\ isb
            ::: .{ .memory = true });
    }

    /// Whether nothing else than an early compare of the RTC waits for its handler.
    pub fn is_only_early_compare(_: Registers) bool {
        const system = scb.ICSR.read();
        if (system.PENDSTSET != 0 or system.PENDSVSET != 0) return false;
        const rtc_line = 1 << @backingInt(microzig.cpu.Interrupt.RTC);
        return nvic.ISPR & nvic.ISER == rtc_line and rtc.is_early_compare();
    }
};
