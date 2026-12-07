//! ESP32-C6 companion bench recovery policy (TRM v1.2 §§8.1, 15.2.2, 15.6).

const microzig = @import("microzig");
const shared = @import("shared-registers");
const fence = @import("../lp_companion_shared.zig").fence;
const p = microzig.chip.peripherals;
const rtc = p.LP_WDT;
const key = 0x50d83aa1;
const reset_system = @backingInt(@import("../wdt.zig").RtcAction.reset_system);

pub const recovery_ticks = 1_200_000;

pub fn start() callconv(.c) void {
    // Runs before BSS initialization, taking over the bootloader's RWDT.
    arm(recovery_ticks);
}

pub fn require_armed() void {
    const config = rtc.CONFIG0.read();
    if (config.WDT_EN != 1 or config.WDT_STG0 != reset_system or config.WDT_PAUSE_IN_SLP != 0 or
        rtc.CONFIG1.read().WDT_STG0_HOLD == 0)
        @panic("missing companion bench RTC watchdog deadline");
}

pub fn refresh() void {
    require_armed();
    arm(recovery_ticks);
}

pub fn refresh_for_sleep(ticks: u32) error{InvalidTimer}!void {
    if (ticks == 0) return error.InvalidTimer;
    require_armed();
    arm(ticks);
}

pub fn feed() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    require_armed();
    feed_while_masked();
}

// The reset path already owns the armed RWDT with interrupts masked. Keep
// the feed inline so it still runs after the instruction cache is disabled.
pub inline fn feed_while_masked() void {
    const protection = shared.unlock(&rtc.WPROTECT, key);
    defer protection.lock();
    rtc.FEED.write(.{ .RTC_WDT_FEED = 1 });
}

fn arm(ticks: u32) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const protection = shared.unlock(&rtc.WPROTECT, key);
    defer protection.lock();
    const shift: u5 = @as(u5, p.EFUSE.RD_REPEAT_DATA1.read().WDT_DELAY_SEL) + 1;
    const quantum = @as(u64, 1) << shift;
    // Feed before shortening HOLD. Preserve enable and stage 0 throughout
    // the transaction when a running deadline was inherited.
    rtc.FEED.write(.{ .RTC_WDT_FEED = 1 });
    fence();
    rtc.CONFIG1.write(.{ .WDT_STG0_HOLD = @intCast((ticks + quantum - 1) >> shift) });
    rtc.CONFIG0.write(.{
        .WDT_EN = 1,
        .WDT_FLASHBOOT_MOD_EN = 0,
        .WDT_PAUSE_IN_SLP = 0,
        .WDT_STG0 = reset_system,
        .WDT_STG1 = 0,
        .WDT_STG2 = 0,
        .WDT_STG3 = 0,
        .WDT_CHIP_RESET_EN = 0,
        .WDT_CHIP_RESET_WIDTH = 0,
        .WDT_PROCPU_RESET_EN = 1,
        .WDT_CPU_RESET_LENGTH = 7,
        .WDT_SYS_RESET_LENGTH = 7,
    });
    rtc.INT_ENA.modify(.{ .LP_WDT_INT_ENA = 0 });
    rtc.INT_CLR.write(.{ .LP_WDT_INT_CLR = 1 });
    fence();
    require_armed();
}
