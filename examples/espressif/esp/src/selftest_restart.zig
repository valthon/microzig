const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const p = microzig.chip.peripherals;

// Same LP SRAM location as selftest_rwdt, outside the linked HP image.
// C6 TRM v1.2 §§5.3.2, 8.1.1 and Table 8.1-1: a software CPU reset
// preserves LP SRAM. The next main() consumes this marker.
const journal: *volatile [2]u32 = @ptrFromInt(0x5000_1020);
const marker: u32 = 0xc6_52_53_54;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .logFn = hal.usb_serial_jtag.logger.log,
    .log_level = .info,
});

comptime {
    _ = microzig.export_startup();
}

pub fn main() void {
    // C6 TRM v1.2 Table 8.1-1 and ESP-IDF v6.1.1
    // soc/esp32c6/include/soc/reset_reasons.h.
    const reset_cause = p.LP_CLKRST.RESET_CAUSE.read().RESET_CAUSE;
    const power_on = 0x01;
    const software_cpu_reset = 0x0c;
    // The bench starts images with an RTC-watchdog reset from download mode.
    const rtc_watchdog_system = 0x10;
    // Erratum RES-7080: on revision v0.0 an RWDT reset can report any cause,
    // so the cause can prove neither the start nor the restart. ESP-IDF
    // v6.1.1 efuse_reg.h: WAFER_VERSION_MAJOR is bits 23:22, MINOR 21:18.
    const efuse = p.EFUSE.RD_MAC_SPI_SYS_3.raw;
    if (((efuse >> 22) & 3) == 0 and ((efuse >> 18) & 15) == 0) while (true) {
        std.log.info("SELFTEST restart: INCONCLUSIVE on v0.0 (RES-7080)", .{});
        std.log.info("SELFTEST restart DONE pass=0 fail=0", .{});
        hal.time.sleep_ms(1000);
    };
    const pending = journal[0] == marker and journal[1] == ~marker;
    journal[0] = 0;
    journal[1] = 0;
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });

    if ((reset_cause == power_on or reset_cause == rtc_watchdog_system) and !pending) {
        // Clear any inherited download request (C6 TRM v1.2 §12.10,
        // LP_AON_SYS_CFG_REG), as in selftest_rwdt.
        p.LP_AON.SYS_CFG.modify(.{ .FORCE_DOWNLOAD_BOOT = 0 });
        journal[1] = ~marker;
        journal[0] = marker;
        asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
        std.log.info("SELFTEST restart ARMED marker=0x{x}", .{marker});

        // Enter restart with an elapsed counter and an old reset action.
        // Two seconds exceeds restart's nominal one-second HOLD, while
        // 2^20 raw cycles with eFuse scaling leaves ample time before
        // the old core reset (C6 TRM v1.2 §15.2.2.2).
        hal.usb_serial_jtag.logger.flush(hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(150))) catch {
            // Keep the reset or sleep test bounded with no host reading.
        };
        hal.wdt.Rtc.configure(.{
            .{ .timeout = 1 << 20, .action = .reset_core },
            .{ .timeout = 0 },
            .{ .timeout = 0 },
            .{ .timeout = 0 },
        });
        hal.time.sleep_ms(2000);
        hal.system.restart();
    }

    const passed = reset_cause == software_cpu_reset and pending;
    while (true) {
        std.log.info("SELFTEST restart: {s} reset_cause=0x{x} marker_retained={}", .{
            if (passed) "PASS" else "FAIL", reset_cause, pending,
        });
        std.log.info("SELFTEST restart DONE pass={d} fail={d}", .{
            @intFromBool(passed), @intFromBool(!passed),
        });
        hal.time.sleep_ms(1000);
    }
}
