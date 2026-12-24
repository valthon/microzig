//! ESP32-C3/C6/H2 watchdogs (C3 TRM v1.4 ch.12; C6 TRM v1.2 ch.15).
//! The caller owns watchdog policy. Protected register transactions mask interrupts.
//! XTAL32K watchdog is intentionally untouched.

const shared = @import("shared-registers");
const chip = @import("compatibility.zig").chip;
const chip_specific = switch (chip) {
    .esp32_c3 => @import("wdt/esp32_c3.zig"),
    .esp32_c6, .esp32_h2, .esp32_s31, .esp32_p4 => @import("wdt/esp32_c6.zig"),
};

const microzig = @import("microzig");
const std = @import("std");
const peripherals = microzig.chip.peripherals;
const timer = @import("timer.zig");
// ESP-IDF v6.1.1 esp_hal_wdt/esp32h2/include/hal/{mwdt,lpwdt}_ll.h.
const key = 0x50d83aa1;

pub const Action = enum(u2) { off, interrupt, reset_cpu, reset_core };
pub const RtcAction = enum(u3) { off, interrupt, reset_cpu, reset_core, reset_system };
pub const Stage = struct { timeout: u32, action: Action = .off };
pub const RtcStage = struct {
    /// Raw HOLD value in RTC slow-clock cycles. Stage 0's effective timeout is
    /// HOLD << (EFUSE_WDT_DELAY_SEL + 1), unlike stages 1–3
    /// (C3 TRM v1.4 §12.2.2.2; C6 TRM v1.2 §15.2.2.2; H2 TRM v1.2 §14.2.2).
    timeout: u32,
    action: RtcAction = .off,
};

pub const Main = enum(u1) {
    mwdt0,
    mwdt1,

    fn group(self: Main) timer.Group {
        return @fromBackingInt(@intCast(@backingInt(self)));
    }

    /// Configures all stages, feeds, then enables. Prescaler must be nonzero.
    pub fn configure(self: Main, prescaler: u16, use_xtal: bool, stages: [4]Stage) error{InvalidPrescaler}!void {
        if (prescaler == 0) return error.InvalidPrescaler;
        const g = self.group();
        g.enable_clock();
        const r = g.registers();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        shared.modify(&r.REGCLK, .{ .WDT_CLK_IS_ACTIVE = 1 });
        const protection = shared.unlock(&r.WDTWPROTECT, key);
        defer protection.lock();
        // Commit the disable on the current source before selecting another.
        // H2 TRM v1.2 §13.6: FLASHBOOT can run with WDT_EN cleared.
        if (chip == .esp32_h2)
            shared.modify(&r.WDTCONFIG0, .{ .WDT_EN = 0, .WDT_FLASHBOOT_MOD_EN = 0 })
        else
            shared.modify(&r.WDTCONFIG0, .{ .WDT_EN = 0 });
        shared.modify(&r.WDTCONFIG0, .{ .WDT_CONF_UPDATE_EN = 1 });
        if (chip == .esp32_h2) {
            // ESP-IDF v6.1.1 esp_hal_wdt/esp32h2/include/hal/mwdt_ll.h:
            // the functional gate is independent of the clock mux.
            switch (g) {
                .timg0 => set_h2_clock(r, &peripherals.PCR.TIMERGROUP0_WDT_CLK_CONF, "TG0", use_xtal),
                .timg1 => set_h2_clock(r, &peripherals.PCR.TIMERGROUP1_WDT_CLK_CONF, "TG1", use_xtal),
            }
        }
        r.WDTCONFIG1.write(.{ .WDT_CLK_PRESCALE = prescaler, .WDT_DIVCNT_RST = 1 });
        r.WDTCONFIG2.write(.{ .WDT_STG0_HOLD = stages[0].timeout });
        r.WDTCONFIG3.write(.{ .WDT_STG1_HOLD = stages[1].timeout });
        r.WDTCONFIG4.write(.{ .WDT_STG2_HOLD = stages[2].timeout });
        r.WDTCONFIG5.write(.{ .WDT_STG3_HOLD = stages[3].timeout });
        if (chip == .esp32_h2) {
            shared.modify(&r.WDTCONFIG0, .{
                .WDT_STG0 = @backingInt(stages[0].action),
                .WDT_STG1 = @backingInt(stages[1].action),
                .WDT_STG2 = @backingInt(stages[2].action),
                .WDT_STG3 = @backingInt(stages[3].action),
                .WDT_FLASHBOOT_MOD_EN = 0,
                .WDT_PROCPU_RESET_EN = 1,
                // ESP-IDF v6.1.1 esp_hal_wdt/wdt_hal_iram.c selects
                // 3.2 us reset pulses for both modes.
                .WDT_CPU_RESET_LENGTH = 7,
                .WDT_SYS_RESET_LENGTH = 7,
            });
        } else {
            chip_specific.configure_main(g, use_xtal, stages);
        }
        // TIMG_WDTCONFIG0 update strobe commits buffered configuration
        // (C3 TRM v1.4 §11.5; C6 TRM v1.2 §14.6). Feed is a command.
        shared.modify(&r.WDTCONFIG0, .{ .WDT_CONF_UPDATE_EN = 1 });
        r.WDTFEED.write(.{ .WDT_FEED = 1 });
        self.clear_interrupt();
        shared.modify(&r.WDTCONFIG0, .{ .WDT_EN = 1 });
        shared.modify(&r.WDTCONFIG0, .{ .WDT_CONF_UPDATE_EN = 1 });
    }

    fn set_h2_clock(r: @TypeOf(peripherals.TIMG0), clock: anytype, comptime prefix: []const u8, use_xtal: bool) void {
        var config = clock.read();
        if (@field(config, prefix ++ "_WDT_CLK_EN") == 0) {
            // On first use, let the disable strobe reach the watchdog with
            // the existing selection before changing its rate.
            @field(config, prefix ++ "_WDT_CLK_EN") = 1;
            clock.write(config);
            shared.modify(&r.WDTCONFIG0, .{ .WDT_CONF_UPDATE_EN = 1 });
        }
        // ESP-IDF v6.1.1 mwdt_ll.h selects XTAL at 0 and PLL_F48M at 2.
        @field(config, prefix ++ "_WDT_CLK_SEL") = if (use_xtal) 0 else 2;
        clock.write(config);
    }

    pub fn feed(self: Main) void {
        const r = self.group().registers();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const protection = shared.unlock(&r.WDTWPROTECT, key);
        defer protection.lock();
        r.WDTFEED.write(.{ .WDT_FEED = 1 });
    }

    pub fn disable(self: Main) void {
        shared.disable_main_watchdog(microzig.interrupt, self.group().registers(), key);
    }

    pub fn interrupt_raw(self: Main) bool {
        return self.group().registers().INT_RAW_TIMERS.read().WDT_INT_RAW != 0;
    }

    pub fn set_interrupt_enabled(self: Main, enabled: bool) void {
        // H2 TRM v1.2 §13.6: timer and watchdog enables share this R/W word.
        shared.guarded_modify(microzig.interrupt, &self.group().registers().INT_ENA_TIMERS, .{ .WDT_INT_ENA = @intFromBool(enabled) });
    }

    pub fn clear_interrupt(self: Main) void {
        self.group().registers().INT_CLR_TIMERS.write(.{ .T0_INT_CLR = 0, .WDT_INT_CLR = 1 });
    }
};

pub const Rtc = if (chip == .esp32_h2) struct {
    // H2 shares the RTC watchdog configuration, feed and disable registers
    // (ESP-IDF v6.1.1 esp_hal_wdt/esp32h2/include/hal/lpwdt_ll.h).
    pub const configure = chip_specific.Rtc.configure;
    pub const feed = chip_specific.Rtc.feed;
    pub const disable = chip_specific.Rtc.disable;
    pub const recover_usb_at_startup = recover_h2_usb_at_startup;
} else chip_specific.Rtc;

fn recover_h2_usb_at_startup() void {
    const p = peripherals;
    // ESP-IDF v6.1.1 soc/esp32h2/include/soc/reset_reasons.h.
    switch (p.LP_CLKRST.RESET_CAUSE.read().RESET_CAUSE) {
        0x07, 0x08, 0x09, 0x0b, 0x0d, 0x10, 0x11, 0x12 => {},
        else => return,
    }
    const saved = p.USB_DEVICE.CONF0.read();
    if (saved.USB_PAD_ENABLE == 0) return;

    // ESP-IDF v6.1.1 esp_system/port/soc/esp32h2/system_internal.c keeps
    // BBPLL running across orderly CPU restart. An autonomous watchdog can
    // reset the digital core without that preparation. Startup restores
    // clocks first, then resets the USJ block and forces a host disconnect.
    // esp_hal_usb/esp32h2/include/hal/usb_serial_jtag_ll.h gives the PCR
    // reset pulse. soc/esp32h2/register/soc/usb_serial_jtag_reg.h defines
    // the pad and pull override controls.
    var detached = saved;
    detached.USB_PAD_ENABLE = 0;
    detached.PAD_PULL_OVERRIDE = 1;
    detached.DP_PULLUP = 0;
    detached.DM_PULLUP = 0;
    detached.DP_PULLDOWN = 0;
    detached.DM_PULLDOWN = 0;
    p.USB_DEVICE.CONF0.write(detached);
    @import("system.zig").peripheral_reset(.{ .usb_device = true });
    p.USB_DEVICE.CONF0.write(detached);
    // USB recovery must also finish after a watchdog triggered by a stalled
    // SYSTIMER counter. The ROM delay runs from the configured CPU clock.
    @import("rom.zig").delay_us(100_000);
    p.USB_DEVICE.CONF0.write(saved);
}

pub const Super = if (chip == .esp32_h2) struct {
    pub fn feed() void {
        command(false, true);
    }

    pub fn disable() void {
        command(true, false);
    }

    fn command(disable_watchdog: bool, feed_watchdog: bool) void {
        // H2 TRM v1.2 §14.6 RTC_WDT_SWD_CONFIG_REG mixes persistent
        // settings, status and write triggers. Preserve only settings.
        const r = peripherals.LP_WDT;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const protection = shared.unlock(&r.SWD_WPROTECT, key);
        defer protection.lock();
        const config = r.SWD_CONFIG.read();
        r.SWD_CONFIG.write(.{
            .SWD_AUTO_FEED_EN = config.SWD_AUTO_FEED_EN,
            .SWD_SIGNAL_WIDTH = config.SWD_SIGNAL_WIDTH,
            .SWD_DISABLE = if (disable_watchdog) 1 else config.SWD_DISABLE,
            .SWD_FEED = @intFromBool(feed_watchdog),
        });
    }
} else chip_specific.Super;

pub fn disable_at_boot() void {
    @import("primary_guard.zig").require_primary();
    if (chip != .esp32_h2) return chip_specific.disable_at_boot();

    // ESP32-H2 TRM v1.2 §§13.6, 14.6. Keep startup's MWDT update
    // strobe and clear flash-boot mode before applying the clock config.
    inline for (.{ peripherals.TIMG0, peripherals.TIMG1 }) |r| {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const protection = shared.unlock(&r.WDTWPROTECT, key);
        defer protection.lock();
        r.WDTCONFIG0.write_raw(0);
        var disabled: @TypeOf(r.WDTCONFIG0.read()) = @bitCast(@as(u32, 0));
        disabled.WDT_CONF_UPDATE_EN = 1;
        r.WDTCONFIG0.write(disabled);
    }
    Rtc.disable();
    Super.disable();
}

/// C6 sleep owns this temporary RWDT only when no application RWDT is active.
/// IDF v5.5.1 sleep_modes.c:1557–1565 uses stage 0 RESET_RTC at one second.
/// Bench mode additionally runs through HP_SLEEP and allows the requested sleep
/// plus five seconds for setup/restore, unless reset_ticks requests an earlier
/// bench deadline with a later timer fallback. TRM v1.2 §15.2.2.2 Table 15.2-1:
/// action 4 resets PMU and RTC as well as HP, unlike a core-only reset.
/// §8.1.1 preserves internal memory on system reset, including this LP marker.
/// The caller holds the interrupt critical section until finish().
pub const C6_SleepGuard = SleepGuard(.esp32_c6);
pub const H2_SleepGuard = SleepGuard(.esp32_h2);

fn SleepGuard(comptime variant: @import("compatibility.zig").Chip) type {
    return struct {
        const Self = @This();
        installed: bool,
        bench: bool,
        saved_config: u32,
        saved_hold: u32,
        saved_interrupt: u32,
        saved_chip_reset: if (variant == .esp32_h2) u1 else void,

        const p = peripherals;
        const magic: u32 = if (variant == .esp32_c6) 0xc6_51_ee_90 else 0x42_51_ee_90;
        // C6 uses the existing milestone reservation. H2 LP SRAM lies
        // outside image load and BSS (H2 TRM v1.2 §§4.3, 11.6).
        const record: *volatile [4]u32 = @ptrFromInt(if (variant == .esp32_c6) 0x5000_3fe0 else 0x5000_0080);

        pub const Recovery = struct { reset: u5, marker: u32, milestone: u32, address: u32 };

        /// Consume before another sleep or LP firmware load. RESET_RTC is code 0x10
        /// (TRM §8.1 Table 8.1-1); code 5 with a marker is normal deep-sleep wake.
        pub fn take_recovery() ?Recovery {
            const cs = if (comptime variant == .esp32_c6 and @import("lp_companion_config.zig").enabled)
                microzig.interrupt.enter_critical_section()
            else {};
            defer if (comptime variant == .esp32_c6 and @import("lp_companion_config.zig").enabled) cs.leave();
            if (comptime variant == .esp32_c6 and @import("lp_companion_config.zig").enabled)
                @import("lp_companion_hp.zig").require_hp_owned_lp_access();
            if (record[2] != magic or record[3] != ~magic) return null;
            const result: Recovery = .{
                .reset = @intCast(p.LP_CLKRST.RESET_CAUSE.read().RESET_CAUSE),
                .marker = record[2],
                .milestone = record[0],
                .address = record[1],
            };
            record[2] = 0;
            record[3] = 0;
            return result;
        }

        const period_scale = @as(u64, 1_000_000) << 19;
        const bench_grace_seconds = 5;
        // Conservative ceiling for the sleep slow clocks, including C6's
        // external 32 kHz source (C6 TRM v1.2 §8.2.4.2, H2 TRM v1.2 §7.2.4.1).
        const max_slow_hz = 1_000_000;

        /// Check configuration and ownership under the same mask as begin.
        /// The calibrated slow-clock period is needed only for a derived hold.
        pub fn admit(bench_ticks: ?u48, reset_ticks: ?u48) error{ InvalidTimer, WatchdogActive }!void {
            std.debug.assert(!microzig.interrupt.globally_enabled());
            if (reset_ticks) |ticks| {
                const fallback = bench_ticks orelse return error.InvalidTimer;
                if (comptime variant == .esp32_c6 and @import("lp_companion_config.zig").enabled) {
                    // The companion passes one deadline as both arguments.
                    if (ticks == 0 or ticks != fallback) return error.InvalidTimer;
                } else {
                    if (ticks == 0 or ticks >= fallback) return error.InvalidTimer;
                }
            }
            if (bench_ticks) |fallback| {
                const worst_ticks = if (reset_ticks) |ticks| @as(u64, ticks) else @as(u64, fallback) + max_slow_hz * bench_grace_seconds;
                if (rounded_hold(worst_ticks, true) > 0xffff_ffff) return error.InvalidTimer;
                if (p.LP_WDT.CONFIG0.read().WDT_EN != 0) return error.WatchdogActive;
            }
        }

        fn rounded_hold(ticks: u64, bench: bool) u64 {
            const shift: u5 = @as(u5, p.EFUSE.RD_REPEAT_DATA1.read().WDT_DELAY_SEL) + 1;
            // IDF divides the effective stage-0 duration by the eFuse factor.
            const quantum = @as(u64, 1) << shift;
            return if (bench) (ticks + quantum - 1) >> shift else ticks >> shift;
        }

        pub fn begin(slow_period: u32, bench_ticks: ?u48, reset_ticks: ?u48) error{ InvalidTimer, WatchdogActive }!Self {
            if (chip != variant)
                @compileError("Sleep guard used on the wrong chip");
            try admit(bench_ticks, reset_ticks);
            if (slow_period == 0) return error.InvalidTimer;
            const rtc = p.LP_WDT;
            const enabled = rtc.CONFIG0.read().WDT_EN != 0;
            const saved: Self = .{
                .installed = !enabled,
                .bench = bench_ticks != null,
                .saved_config = @bitCast(rtc.CONFIG0.read()),
                .saved_hold = @bitCast(rtc.CONFIG1.read()),
                .saved_interrupt = @bitCast(rtc.INT_ENA.read()),
                .saved_chip_reset = if (variant == .esp32_h2) rtc.CONFIG5.read().CHIP_RESET_EN else {},
            };
            if (enabled) return saved; // Preserve the user's policy, as IDF does.
            const hz = period_scale / slow_period;
            // A bad measurement is a preparation failure. For a valid
            // measurement the implicit hold is bounded by admission.
            if (bench_ticks != null and reset_ticks == null and hz > max_slow_hz) return error.InvalidTimer;
            const ticks = if (reset_ticks) |ticks| @as(u64, ticks) else if (bench_ticks) |sleep_ticks| @as(u64, sleep_ticks) + hz * bench_grace_seconds else hz;
            // Round bench time upward so the recovery deadline is never shortened.
            const hold = rounded_hold(ticks, bench_ticks != null);
            if (hold == 0 or hold > 0xffff_ffff) return error.InvalidTimer;
            const protection = shared.unlock(&rtc.WPROTECT, key);
            defer protection.lock();
            if (variant == .esp32_h2) {
                shared.modify(&rtc.CONFIG5, .{ .CHIP_RESET_EN = 0 });
                shared.modify(&rtc.CONFIG0, .{
                    .WDT_EN = 0,
                    .WDT_FLASHBOOT_MOD_EN = 0,
                    .WDT_STG0 = 4,
                    .WDT_STG1 = 0,
                    .WDT_STG2 = 0,
                    .WDT_STG3 = 0,
                    .WDT_PAUSE_IN_SLP = @intFromBool(bench_ticks == null),
                    .WDT_PROCPU_RESET_EN = 1,
                    .WDT_CPU_RESET_LENGTH = 7,
                    .WDT_SYS_RESET_LENGTH = 7,
                });
            } else {
                shared.modify(&rtc.CONFIG0, .{
                    .WDT_EN = 0,
                    .WDT_FLASHBOOT_MOD_EN = 0,
                    .WDT_STG0 = 4,
                    .WDT_STG1 = 0,
                    .WDT_STG2 = 0,
                    .WDT_STG3 = 0,
                    .WDT_PAUSE_IN_SLP = @intFromBool(bench_ticks == null),
                    .WDT_CHIP_RESET_EN = 0,
                    .WDT_CHIP_RESET_WIDTH = 0,
                    .WDT_PROCPU_RESET_EN = 1,
                    .WDT_CPU_RESET_LENGTH = 7,
                    .WDT_SYS_RESET_LENGTH = 7,
                });
            }
            rtc.INT_CLR.write(.{ .LP_WDT_INT_CLR = 1 });
            shared.modify(&rtc.INT_ENA, .{ .LP_WDT_INT_ENA = 0 });
            rtc.CONFIG1.write(.{ .WDT_STG0_HOLD = @intCast(hold) });
            if (!@hasDecl(microzig, "usb_sleep_trace") and bench_ticks != null) {
                if (variant == .esp32_h2) {
                    record[0] = 0;
                    record[1] = 0;
                }
                record[2] = magic;
                record[3] = ~magic;
                asm volatile ("fence iorw, iorw");
            }
            rtc.FEED.write(.{ .RTC_WDT_FEED = 1 });
            shared.modify(&rtc.CONFIG0, .{ .WDT_EN = 1 });
            return saved;
        }

        pub inline fn milestone(self: Self, step: u32, address: usize) void {
            if (!@hasDecl(microzig, "usb_sleep_trace") and variant == .esp32_h2 and self.bench) {
                record[0] = step;
                record[1] = address;
                asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
            }
        }

        /// Sleep calls this when it cannot safely resume flash access. The LP
        /// watchdog uses RTC_SLOW_CLK independently of the failed HP clock.
        /// Zero leaves the record alone. Pass the witness as a scalar because
        /// the compiler can pass an optional integer by address in flash.
        pub noinline fn reset_from_iram(witness: u32) linksection(".ram_text") noreturn {
            if (@hasDecl(microzig, "usb_sleep_trace")) @panic("unexpected H2 sleep guard reset");
            if (variant != .esp32_h2)
                @compileError("This terminal reset sequence is for ESP32-H2");
            const rtc = p.LP_WDT;
            rtc.WPROTECT.write(.{ .WDT_WKEY = key });
            rtc.CONFIG0.write_raw(0);
            // Let the disable reach RTC_SLOW_CLK before shortening the live
            // hold. APB readback alone did not establish expiry on rev v1.2.
            // A 1 ms ROM delay spans many RC_SLOW edges even if the CPU
            // clock changed during a failed bus update (H2 TRM v1.2 §14.2.2.1).
            asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
            @import("rom.zig").functions.ets_delay_us(1000);
            rtc.CONFIG5.modify(.{ .CHIP_RESET_EN = 0 });
            // Stage action 4 resets HP and LP. A hold of 1024 remains well
            // below the normal guard even after the eFuse scaling
            // (TRM v1.2 §§7.1.4, 14.2.2, 14.6).
            const hold = 1024;
            rtc.CONFIG1.write(.{ .WDT_STG0_HOLD = hold });
            rtc.FEED.write(.{ .RTC_WDT_FEED = 1 });
            rtc.CONFIG0.write(.{
                .WDT_EN = 1,
                .WDT_STG0 = @backingInt(RtcAction.reset_system),
                // Both fields default to 1 in the generated register type.
                // Flash-boot protection has an independent system reset
                // action (TRM v1.2 §14.2.2.4, ESP-IDF v6.1.1 lpwdt_ll.h).
                .WDT_FLASHBOOT_MOD_EN = 0,
                .WDT_PAUSE_IN_SLP = 0,
                .WDT_PROCPU_RESET_EN = 1,
                .WDT_CPU_RESET_LENGTH = 7,
                .WDT_SYS_RESET_LENGTH = 7,
            });
            rtc.WPROTECT.write(.{ .WDT_WKEY = 0 });
            asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
            if (witness != 0) {
                const config = rtc.CONFIG0.read();
                if (config.WDT_EN != 0 and config.WDT_FLASHBOOT_MOD_EN == 0 and config.WDT_PAUSE_IN_SLP == 0 and
                    config.WDT_STG0 == @backingInt(RtcAction.reset_system) and
                    rtc.CONFIG1.read().WDT_STG0_HOLD == hold)
                {
                    record[0] = witness;
                    record[1] = 0;
                    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
                }
            }
            // Keep executing from IRAM until reset. The fault path does
            // not need another CPU idle transition or an interrupt.
            while (true) asm volatile ("nop");
        }

        pub fn finish(self: Self) void {
            std.debug.assert(!microzig.interrupt.globally_enabled());
            if (!self.installed) return;
            const rtc = p.LP_WDT;
            const protection = shared.unlock(&rtc.WPROTECT, key);
            defer protection.lock();
            shared.modify(&rtc.CONFIG0, .{ .WDT_EN = 0 });
            rtc.CONFIG1.write_raw(self.saved_hold);
            rtc.INT_ENA.write_raw(self.saved_interrupt);
            if (variant == .esp32_h2)
                shared.modify(&rtc.CONFIG5, .{ .CHIP_RESET_EN = self.saved_chip_reset });
            rtc.CONFIG0.write_raw(self.saved_config);
            if (!@hasDecl(microzig, "usb_sleep_trace") and self.bench) {
                record[2] = 0;
                record[3] = 0;
            }
        }
    };
}

pub const CompanionApi = struct {
    pub const CompanionBench = if (@import("lp_companion_config.zig").hp_bench)
        struct {
            const bench = @import("wdt/companion_bench.zig");
            pub const recovery_ticks = bench.recovery_ticks;
            pub const refresh = bench.refresh;
            pub const feed = bench.feed;
        }
    else
        void;
    pub const Action = impl.Action;
    pub const RtcAction = impl.RtcAction;
    pub const Stage = impl.Stage;
    pub const RtcStage = impl.RtcStage;
    pub const Main = impl.Main;
    pub const Rtc = impl.Rtc;
    pub const Super = impl.Super;
    pub const C6_SleepGuard = struct {
        pub const Recovery = impl.C6_SleepGuard.Recovery;
        pub const take_recovery = impl.C6_SleepGuard.take_recovery;
    };
};
const impl = @This();
