const mz = @import("microzig");
const hal = @import("../hal.zig");
const clocks = hal.clocks;
const sequence = @import("watchdog_sequence.zig");
const p = mz.chip.peripherals;
const wdog = p.WDOG0;

pub const Error = sequence.Error;
pub const Period = sequence.Period;

const rate = clocks.kernel_clock(.wdog0);
const fast = rate.source_hz + rate.source_hz * rate.tolerance.high_ppm / 1_000_000;
const slow = rate.source_hz - rate.source_hz * rate.tolerance.low_ppm / 1_000_000;

pub fn period(minimum_us: u32) Error!Period {
    return sequence.choose(minimum_us, slow, fast);
}

/// A budget for `clocks.cpu_deadline` that covers a feed, also with
/// the fastest CPU clock. RM §4.2.4.4.4–5: a command synchronizes in up to four
/// cycles, and the first one after `start` also waits for the enable, up to
/// three. It does not cover a feed after one that timed out, which first waits
/// for that command.
pub const sync_margin_us: u32 = @divFloor(7 * (1_000_000 + @as(u64, clocks.pclk_tolerance.high_ppm)), slow) + 1;

pub fn resources() hal.ownership.Claim {
    return .{ .owner = "watchdog", .resources = &.{.{ .peripheral = .WDOG0 }} };
}

pub fn caused_reset() bool {
    return hal.power.reset_cause & hal.field_mask(&p.EMU.RSTCAUSE, &.{"WDOG0"}) != 0;
}

var state: sequence.State = .closed;

pub fn start(minimum_us: u32, limit: clocks.Deadline) Error!Period {
    return sequence.start(&state, Controller{}, minimum_us, slow, fast, limit);
}

pub fn feed(limit: clocks.Deadline) Error!void {
    if (state != .armed) return error.NotArmed;
    try sequence.feed(Controller{}, limit);
}

pub fn stop(limit: clocks.Deadline) Error!void {
    try sequence.stop(&state, Controller{}, limit);
}

const Controller = struct {
    pub fn clock_locked(_: Controller) bool {
        return @backingInt(p.CMU.STATUS.read().WDOGLOCK) != 0;
    }

    pub fn gate(_: Controller, comptime open: bool) void {
        if (open) clocks.enable(.wdog0) else clocks.disable(.wdog0);
    }

    pub fn select_ulfrco(_: Controller) void {
        clocks.select_kernel_clock(.wdog0);
    }

    pub fn clear_flags(_: Controller) void {
        hal.write_alias_bits(&wdog.IF, .clear, &.{ "TOUT", "WARN", "WIN", "PEM0", "PEM1" });
    }

    pub fn disable_interrupts(_: Controller) void {
        wdog.IEN.write(hal.register_value(&wdog.IEN, .{}));
    }

    pub fn configure(_: Controller, selection: u4) void {
        wdog.CFG.write(hal.register_value(&wdog.CFG, .{
            .EM1RUN = .ENABLE,
            .EM2RUN = .ENABLE,
            .EM3RUN = .ENABLE,
            .PERSEL = selection,
        }));
    }

    pub fn enable(_: Controller) void {
        wdog.EN.write(hal.register_value(&wdog.EN, .{ .EN = 1 }));
    }

    pub fn wait_enabled(_: Controller, limit: clocks.Deadline) error{Timeout}!void {
        if (!clocks.wait_bits(&wdog.EN, &.{"EN"}, true, limit)) return error.Timeout;
    }

    pub fn locked(_: Controller) bool {
        return wdog.STATUS.read().LOCK == .LOCKED;
    }

    pub fn enabled(_: Controller) bool {
        return @backingInt(wdog.EN.read().EN) != 0;
    }

    pub fn drain(_: Controller, limit: clocks.Deadline) error{Timeout}!void {
        if (!clocks.wait_bits(&wdog.SYNCBUSY, &.{"CMD"}, false, limit)) return error.Timeout;
    }

    pub fn disable(_: Controller) void {
        wdog.EN.write(hal.register_value(&wdog.EN, .{}));
    }

    pub fn wait_disabled(_: Controller, limit: clocks.Deadline) error{Timeout}!void {
        if (!clocks.wait_bits(&wdog.EN, &.{ "EN", "DISABLING" }, false, limit)) return error.Timeout;
    }

    pub fn clear(_: Controller) void {
        wdog.CMD.write(hal.register_value(&wdog.CMD, .{ .CLEAR = 1 }));
    }
};
