//! Cancels RTC timer target 1. Internal: lp_timer.disable and the LP companion
//! call it after their own ownership checks.
const microzig = @import("microzig");
const p = microzig.chip.peripherals;

/// TAR_EN1 is a write trigger (ESP-IDF v6.1.1 lp_timer_reg.h; the TRM lists
/// it as R/W), so clearing it does not cancel a loaded compare. Move the
/// compare to the end of the counter's range instead.
pub inline fn park() void {
    p.LP_TIMER.TAR1_HIGH.write(.{ .MAIN_TIMER_TAR_HIGH1 = 0xffff, .MAIN_TIMER_TAR_EN1 = 1 });
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}
