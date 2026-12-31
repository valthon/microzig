//! The free-running counter of the slow clock that also runs the RTC watchdog.
const microzig = @import("microzig");
const hal = microzig.hal;
const p = microzig.chip.peripherals;

pub fn rtc_ticks() u48 {
    if (hal.compatibility.chip != .esp32_h2) return hal.clocks.sleep.rtc_ticks();
    // ESP-IDF v6.1.1 esp_hal_rtc_timer/esp32h2/include/hal/rtc_timer_ll.h:
    // strobe UPDATE, then read the latched counter halves.
    p.LP_TIMER.UPDATE.modify(.{ .MAIN_TIMER_UPDATE = 1 });
    return (@as(u48, p.LP_TIMER.MAIN_BUF0_HIGH.read().MAIN_TIMER_BUF0_HIGH) << 32) |
        p.LP_TIMER.MAIN_BUF0_LOW.read().MAIN_TIMER_BUF0_LOW;
}
