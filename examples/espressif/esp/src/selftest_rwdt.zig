//! C3/C6/H2 RWDT core-reset test. Run from flash, using image boot or direct boot;
//! never RAM-load it. Build with -Dexample=selftest_rwdt. Flash the selected
//! esp32_c3[_direct_boot]_selftest_rwdt or esp32_c6[_direct_boot]_selftest_rwdt
//! or esp32_h2_selftest_rwdt using the target's normal flash layout.
//! Keep the USB monitor reading: no host step occurs between the two boots.
//! C3 USB pads stay attached. C6 and H2 recover USB after cause 0x09.
//! The monitor must follow re-enumeration without resetting the board: a host
//! reset replaces the cause and invalidates the test. RWDT fires after about 2 s.
//!
//! Expected output after the autonomous second boot (repeated once per second):
//! SELFTEST rwdt core_reset: PASS reset_cause=0x9 journal=true
//! SELFTEST rwdt DONE pass=1 fail=0
//! PASS requires BOTH the pending journal and RWDT core-reset cause 0x09:
//! C3 TRM v1.4 §6.1.4 Table 6.1-1, RTC_CNTL_RESET_STATE_REG 0x60008038
//! (Register 9.12); C6 TRM v1.2 §8.1.4 Table 8.1-1, LP_CLKRST.RESET_CAUSE.
//! CPU reset (C3 0x0d/C6 0x0d) and system reset (0x10) cannot pass.
//! A 6.5 s wait disables RWDT and reports FAIL if it did not reset.
//!
//! Journal: volatile SRAM at 0x50001020 (H2: 0x50000040), outside HP linked memory
//! and startup BSS/data; no LP firmware is loaded. C3 RTC FAST SRAM retention
//! through core reset: TRM v1.4 §§3.3.2, 6.1.1; C6 LP SRAM: TRM v1.2
//! §§5.3.2, 8.1.1. Magic plus complement is consumed before any new arm.
//! True chip reset has no retention guarantee; stale SRAM alone cannot pass.
//! Stage-0 HOLD compensates for the eFuse multiplier (C3 §12.2.2.2;
//! C6 §15.2.2.2; H2 §14.2.2). The slow clock is measured against awake system time.

const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const p = microzig.chip.peripherals;
const is_h2 = hal.compatibility.chip == .esp32_h2;
const is_c3 = hal.compatibility.chip == .esp32_c3;
// Retained SRAM, not a peripheral register.
// ESP-IDF v6.1.1 soc/esp32h2/include/soc/soc.h gives H2 only 4 KiB
// of retained LP SRAM. Stay below the bootloader reserve at the top
// (esp_system/ld/esp32h2/memory.ld.in).
const journal: *volatile [5]u32 = @ptrFromInt(if (is_h2) 0x50000040 else 0x50001020);
const magic: u32 = if (is_h2) 0x42_72_77_d7 else if (is_c3) 0xc3_72_77_d7 else 0xc6_72_77_d7;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .logFn = hal.usb_serial_jtag.logger.log,
    .log_level = .info,
});

comptime {
    _ = microzig.export_startup();
}

fn report(passed: bool, reset_cause: u32, pending: bool, witness: u32) noreturn {
    while (true) {
        std.log.info("SELFTEST rwdt core_reset: {s} reset_cause=0x{x} journal={} witness_ticks={d}", .{
            if (passed) "PASS" else "FAIL", reset_cause, pending, witness,
        });
        std.log.info("SELFTEST rwdt DONE pass={d} fail={d}", .{
            @intFromBool(passed), @intFromBool(!passed),
        });
        hal.time.sleep_ms(1000);
    }
}

fn rtc_ticks() u48 {
    if (!is_h2) return hal.clocks.sleep.rtc_ticks();
    // ESP-IDF v6.1.1 esp_hal_rtc_timer/esp32h2/include/hal/rtc_timer_ll.h:
    // strobe UPDATE, then read the latched counter halves.
    p.LP_TIMER.UPDATE.modify(.{ .MAIN_TIMER_UPDATE = 1 });
    return (@as(u48, p.LP_TIMER.MAIN_BUF0_HIGH.read().MAIN_TIMER_BUF0_HIGH) << 32) |
        p.LP_TIMER.MAIN_BUF0_LOW.read().MAIN_TIMER_BUF0_LOW;
}

pub fn main() void {
    const reset_cause: u32 = if (is_c3)
        p.RTC_CNTL.RESET_STATE.read().RESET_CAUSE_PROCPU
    else
        p.LP_CLKRST.RESET_CAUSE.read().RESET_CAUSE;
    const pending = journal[0] == magic and journal[1] == ~magic;
    const witness = if (is_h2) journal[2] else 0;
    const window_ok = !is_h2 or (witness != 0 and witness >= journal[3] and witness <= journal[4]);
    journal[0] = 0;
    journal[1] = 0;
    asm volatile ("fence iorw, iorw");
    // Clear inherited forced-download state before any watchdog can fire.
    // C3 TRM §9.8 OPTION1; C6 TRM §12.10 Register 12.61 LP_AON_SYS_CFG_REG.
    if (is_c3) {
        p.RTC_CNTL.OPTION1.modify(.{ .FORCE_DOWNLOAD_BOOT = 0 });
    } else {
        // ESP-IDF v6.1.1 soc/esp32h2/register/soc/lp_aon_reg.h.
        p.LP_AON.SYS_CFG.modify(.{ .FORCE_DOWNLOAD_BOOT = 0 });
    }
    hal.time.sleep_ms(1500);
    // H2 reset reason: ESP-IDF v6.1.1 esp32h2/rom/rtc.h, RTCWDT_SYS_RESET.
    if (pending or reset_cause == 0x09)
        report(pending and reset_cause == 0x09 and window_ok, reset_cause, pending, witness);

    const rtc_before = rtc_ticks();
    const us_before = hal.time.get_time_since_boot().to_us();
    hal.time.sleep_ms(100);
    const rtc_elapsed = rtc_ticks() -% rtc_before;
    const us_elapsed = hal.time.get_time_since_boot().to_us() - us_before;
    if (us_elapsed == 0 or rtc_elapsed == 0) report(false, reset_cause, false, 0);
    const slow_hz = @as(u64, rtc_elapsed) * 1_000_000 / us_elapsed;
    // ESP-IDF v6.1.1 esp_hal_wdt/esp32h2/include/hal/lpwdt_ll.h, stage 0.
    const shift: u5 = @as(u5, p.EFUSE.RD_REPEAT_DATA1.read().WDT_DELAY_SEL) + 1;
    const hold = (slow_hz * 2) >> shift;
    if (hold == 0 or hold > std.math.maxInt(u32)) report(false, reset_cause, false, 0);

    std.log.info("SELFTEST rwdt ARMING slow_hz={d} hold={d}; no host step", .{ slow_hz, hold });
    if (is_h2) {
        journal[2] = 0;
        // With 10 ms sampling, the last pre-reset stamp should land within
        // 100 ms of the two-second stage even with slow-clock drift.
        journal[3] = @intCast(@min(slow_hz * 19 / 10, std.math.maxInt(u32)));
        journal[4] = @intCast(@min(slow_hz * 21 / 10, std.math.maxInt(u32)));
    }
    journal[1] = ~magic;
    journal[0] = magic;
    asm volatile ("fence iorw, iorw");
    // ESP-IDF v6.1.1 esp_system/port/soc/esp32h2/system_internal.c
    // configures digital core reset first and RTC-domain reset as fallback.
    hal.usb_serial_jtag.logger.flush(hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(150))) catch {
        // Keep the reset or sleep test bounded with no host reading.
    };
    const armed_at = if (is_h2) rtc_ticks() else 0;
    hal.wdt.Rtc.configure(.{
        .{ .timeout = @intCast(hold), .action = .reset_core },
        if (is_h2)
            .{ .timeout = @intCast(@min(slow_hz, std.math.maxInt(u32))), .action = .reset_system }
        else
            .{ .timeout = 0 },
        .{ .timeout = 0 },
        .{ .timeout = 0 },
    });
    if (is_h2) {
        for (0..650) |_| {
            hal.time.sleep_ms(10);
            // Record the last elapsed value on this side of reset. ROM/app
            // boot time cannot make an immediate expiry look timely.
            journal[2] = @intCast(@min(rtc_ticks() -% armed_at, std.math.maxInt(u32)));
            asm volatile ("fence iorw, iorw");
        }
    } else {
        hal.time.sleep_ms(6500);
    }
    hal.wdt.Rtc.disable();
    journal[0] = 0;
    journal[1] = 0;
    report(false, reset_cause, false, 0);
}
