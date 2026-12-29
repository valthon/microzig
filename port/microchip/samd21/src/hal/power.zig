//! Sleep. See docs/design/samd21-low-power.md. "DS" is DS40001882L.
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const rtc = @import("rtc.zig");
const steps = @import("power_steps.zig");
const time = @import("time.zig");

/// The sleep modes that this driver can enter. Any other one does not compile.
pub const Mode = steps.Mode;
pub const Error = steps.Error;
pub const Slept = steps.Slept;

/// Sleeps until `guard.ready()` returns true, `hal.time` has reached `until`, or an interrupt comes. One call is one
/// sleep, so call it in a loop. In `.idle` SysTick ends it after 262 ms at the latest.
///
/// `guard` is asked with interrupts masked before the CPU stops, so what a handler has announced before is not slept over.
/// `ready` has to be short, and may be asked often. A handler that runs before the CPU stops, or between two parts of the
/// sleep, ends the call only through the guard.
///
/// `until` needs a running `hal.rtc`. The call never returns `.deadline` early.
pub fn sleep(comptime mode: Mode, until: ?microzig.drivers.time.Absolute, guard: anytype) Error!Slept {
    return switch (mode) {
        .idle => steps.sleep(Registers{}, if (until) |end| end.to_us() else null, guard),
    };
}

const Registers = struct {
    const scb = microzig.cpu.peripherals.scb;
    const nvic = microzig.cpu.peripherals.nvic;

    pub fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
        return microzig.interrupt.enter_critical_section();
    }

    pub fn is_foreground(_: Registers) bool {
        return !microzig.cpu.executing_isr() and microzig.interrupt.globally_enabled();
    }

    pub fn now(_: Registers) u64 {
        return time.get_time_since_boot().to_us();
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

    /// Startup has selected Idle 0 in PM.SLEEP and cleared SCR.SLEEPDEEP. A pending interrupt ends WFI with interrupts
    /// masked too: measured in this mode, and DS 16.6.2.8.2 says it for Standby.
    pub fn wait_for_interrupt(_: Registers) void {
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
