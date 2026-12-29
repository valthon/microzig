//! C6 sleep clock transaction. ESP-IDF v5.5.1 rtc_clk.c:174–180,
//! 252–270,335–345; rtc_time.c:35–246. TRM v1.2 §§8.2.4.1,14.3.6.
const std = @import("std");
const shared = @import("shared-registers");
const microzig = @import("microzig");
const p = microzig.chip.peripherals;
const clocks = @import("esp32_c6.zig");
const diag = @import("../pmu_c6.zig");
const analog = @import("../pmu_analog_c6.zig");
const rom = microzig.hal.rom.functions;
const companion = @import("../lp_companion_config.zig");

pub const Saved = struct {
    sys: @TypeOf(p.PCR.SYSCLK_CONF.read()),
    cpu: @TypeOf(p.PCR.CPU_FREQ_CONF.read()),
    ahb: @TypeOf(p.PCR.AHB_FREQ_CONF.read()),
    rom_cpu_ticks_per_us: u32,

    pub fn capture() Saved {
        return .{
            .sys = p.PCR.SYSCLK_CONF.read(),
            .cpu = p.PCR.CPU_FREQ_CONF.read(),
            .ahb = p.PCR.AHB_FREQ_CONF.read(),
            .rom_cpu_ticks_per_us = rom.ets_get_cpu_frequency(),
        };
    }
    pub fn to_xtal(_: Saved) void {
        switch_to_undivided_xtal();
    }

    pub fn switch_to_undivided_xtal() void {
        diag.milestone(0x20, @intFromPtr(&p.PCR.CPU_FREQ_CONF));
        // C6 TRM v1.2 §8.2.4.1: keep CPU an integer multiple of AHB.
        // Speed up CPU first on XTAL. On PLL both LS dividers are inactive,
        // so either order can prepare them before the source switch (compare
        // ESP-IDF v6.1.1 esp32c6/rtc_clk.c: rtc_clk_cpu_freq_to_xtal).
        diag.milestone(0x29, @intFromPtr(&p.PCR.CPU_FREQ_CONF));
        p.PCR.CPU_FREQ_CONF.modify(.{ .CPU_LS_DIV_NUM = 0 });
        diag.milestone(0x29, @intFromPtr(&p.PCR.AHB_FREQ_CONF));
        p.PCR.AHB_FREQ_CONF.modify(.{ .AHB_LS_DIV_NUM = 0 });
        diag.milestone(0x21, @intFromPtr(&p.PCR.SYSCLK_CONF));
        p.PCR.SYSCLK_CONF.modify(.{ .SOC_CLK_SEL = 0 });
        rom.ets_update_cpu_frequency(clocks.xtal_clk_freq / 1_000_000);
    }
    pub fn restore(self: Saved) analog.Error!void {
        const pll = self.sys.SOC_CLK_SEL == 1;
        // Calibrate whatever the saved CPU source: USB Serial/JTAG takes its
        // 48 MHz clock from BBPLL even while the CPU runs on XTAL (C6 TRM
        // v1.2 §32.2), and this runs from the undivided XTAL to_xtal left.
        var calibration: analog.Error!void = {};
        if (clocks.pll_uncalibrated) {
            // HP_ACTIVE can restore power before software restores calibration.
            diag.milestone(0x22, @intFromPtr(&p.PMU.IMM_HP_CK_POWER));
            p.PMU.IMM_HP_CK_POWER.write(.{ .TIE_HIGH_XPD_BB_I2C = 1, .TIE_HIGH_XPD_BBPLL = 1, .TIE_HIGH_XPD_BBPLL_I2C = 1 });
            diag.milestone(0x29, @intFromPtr(&p.PMU.IMM_HP_CK_POWER));
            p.PMU.IMM_HP_CK_POWER.write(.{ .TIE_HIGH_GLOBAL_BBPLL_ICG = 1 });
            calibration = clocks.calibrate_bbpll_on_xtal();
            // A PLL caller stays on XTAL40 with the ROM delay rate to_xtal
            // set; an XTAL caller gets its clock back and the error.
            if (pll) try calibration;
        }
        // Exercise the failed clock handoff with the PLL calibrated, so
        // USB can still reconnect while the CPU remains on XTAL.
        const root = @import("root");
        if (@hasDecl(root, "esp_systimer_guard_bench") and pll and
            root.esp_systimer_guard_bench.fail_restore()) return error.Timeout;

        diag.milestone(0x23, @intFromPtr(&p.PCR.AHB_FREQ_CONF));
        // On XTAL, slow AHB first, then CPU. Keep XTAL undivided while
        // preparing PLL: the saved LS fields are dormant on PLL and need
        // not form a valid XTAL pair.
        diag.milestone(0x29, @intFromPtr(&p.PCR.AHB_FREQ_CONF));
        p.PCR.AHB_FREQ_CONF.modify(.{ .AHB_LS_DIV_NUM = if (pll) 0 else self.ahb.AHB_LS_DIV_NUM, .AHB_HS_DIV_NUM = self.ahb.AHB_HS_DIV_NUM });
        diag.milestone(0x29, @intFromPtr(&p.PCR.CPU_FREQ_CONF));
        p.PCR.CPU_FREQ_CONF.modify(.{ .CPU_LS_DIV_NUM = if (pll) 0 else self.cpu.CPU_LS_DIV_NUM, .CPU_HS_DIV_NUM = self.cpu.CPU_HS_DIV_NUM, .CPU_HS_120M_FORCE = self.cpu.CPU_HS_120M_FORCE });
        diag.milestone(0x29, @intFromPtr(&p.PCR.SYSCLK_CONF));
        p.PCR.SYSCLK_CONF.modify(.{ .SOC_CLK_SEL = self.sys.SOC_CLK_SEL });
        if (pll) {
            diag.milestone(0x29, @intFromPtr(&p.PCR.AHB_FREQ_CONF));
            p.PCR.AHB_FREQ_CONF.modify(.{ .AHB_LS_DIV_NUM = self.ahb.AHB_LS_DIV_NUM });
            diag.milestone(0x29, @intFromPtr(&p.PCR.CPU_FREQ_CONF));
            p.PCR.CPU_FREQ_CONF.modify(.{ .CPU_LS_DIV_NUM = self.cpu.CPU_LS_DIV_NUM });
        }
        // The caller's exact ROM value returns with its clock.
        rom.ets_update_cpu_frequency(self.rom_cpu_ticks_per_us);
        return calibration;
    }
};

pub const Periods = struct {
    slow: u32, // microseconds, Q13.19, as rtc_clk_cal
    fast: u32,

    pub fn cycles(period: u32, us: u32) u32 {
        return @intCast((@as(u64, us) << 19) / period);
    }
};

/// Own TIMG0 RTC calibration during this operation. It does not alter either
/// selected LP clock. The caller keeps interrupts masked through calibration.
pub fn calibrate() error{Timeout}!Periods {
    std.debug.assert(!microzig.interrupt.globally_enabled());
    const clock = p.PCR.TIMERGROUP0_CONF.read();
    diag.milestone(0x24, @intFromPtr(&p.PCR.TIMERGROUP0_CONF));
    shared.modify(&p.PCR.TIMERGROUP0_CONF, .{ .TG0_CLK_EN = 1, .TG0_RST_EN = 0 });
    defer p.PCR.TIMERGROUP0_CONF.write(clock);
    const source = p.LP_CLKRST.LP_CLK_CONF.read().SLOW_CLK_SEL;
    const to_hp = p.LP_CLKRST.CLK_TO_HP.read();
    const tick = p.PCR.CTRL_TICK_CONF.read();
    const target = p.PCR.CTRL_32K_CONF.read();
    const config0 = if (companion.enabled) p.TIMG0.RTCCALICFG.read() else {};
    const config2 = if (companion.enabled) p.TIMG0.RTCCALICFG2.read() else {};
    defer {
        diag.milestone(0x25, @intFromPtr(&p.LP_CLKRST.CLK_TO_HP));
        p.LP_CLKRST.CLK_TO_HP.write(to_hp);
        diag.milestone(0x29, @intFromPtr(&p.PCR.CTRL_TICK_CONF));
        p.PCR.CTRL_TICK_CONF.write(tick);
        diag.milestone(0x29, @intFromPtr(&p.PCR.CTRL_32K_CONF));
        p.PCR.CTRL_32K_CONF.write(target);
        if (comptime companion.enabled) {
            p.TIMG0.RTCCALICFG2.write(config2);
            var restored = config0;
            restored.RTC_CALI_START = 0;
            p.TIMG0.RTCCALICFG.write(restored);
        }
    }
    // rtc_time.c:67–110: route the selected oscillator to calibration.
    diag.milestone(0x26, @intFromPtr(&p.LP_CLKRST.CLK_TO_HP));
    p.LP_CLKRST.CLK_TO_HP.modify(.{ .ICG_HP_FOSC = 1, .ICG_HP_XTAL32K = 1, .ICG_HP_OSC32K = 1 });
    if (source != 0) p.PCR.CTRL_32K_CONF.modify(.{
        .CLK_32K_SEL = switch (source) {
            1 => @as(u2, 1), // XTAL32K
            2 => @as(u2, 0), // RC32K
            else => @as(u2, 2), // external OSC_SLOW
        },
    });
    const slow = try measure(if (source == 0) 0 else 2, 1024, false);
    const rev: u32 = @bitCast(p.EFUSE.RD_MAC_SPI_SYS_3.read());
    const eco1 = ((rev >> 22) & 3) * 100 + ((rev >> 18) & 15) >= 1;
    diag.milestone(0x27, @intFromPtr(&p.PCR.CTRL_TICK_CONF));
    p.PCR.CTRL_TICK_CONF.modify(.{ .FOSC_TICK_NUM = 255, .TICK_ENABLE = @intFromBool(eco1) });
    const fast = try measure(1, if (eco1) 2048 >> 5 else 2048, eco1);
    // TRM §12.4.2.5: HP PMU waits count LP_FAST, not always RC_FAST.
    const selected_fast = if (companion.enabled or p.LP_CLKRST.LP_CLK_CONF.read().FAST_CLK_SEL == 0)
        fast
    else
        @as(u32, @intCast((@as(u64, 1_000_000) << 19) / (clocks.xtal_clk_freq / 2)));
    return .{ .slow = slow, .fast = selected_fast };
}
/// Leave an application-owned TIMG0 one-shot running (C6 TRM v1.2,
/// TIMG_RTCCALICFG and TIMG_RTCCALICFG2). Continuous calibration is
/// handled as part of the existing oscillator measurement procedure.
pub fn check_calibration_available() error{CalibrationBusy}!void {
    const gate = p.PCR.TIMERGROUP0_CONF.read();
    if (gate.TG0_CLK_EN == 0 or gate.TG0_RST_EN != 0) return;
    const cfg = p.TIMG0.RTCCALICFG.read();
    if (cfg.RTC_CALI_START_CYCLING == 0 and cfg.RTC_CALI_START != 0 and
        cfg.RTC_CALI_RDY == 0 and p.TIMG0.RTCCALICFG2.read().RTC_CALI_TIMEOUT == 0)
        return error.CalibrationBusy;
}

fn measure(select: u2, cycles: u15, divided_fast: bool) error{Timeout}!u32 {
    const t = p.TIMG0;
    diag.milestone(0x28, @intFromPtr(&t.RTCCALICFG));
    if (t.RTCCALICFG.read().RTC_CALI_START_CYCLING != 0) {
        diag.milestone(0x29, @intFromPtr(&t.RTCCALICFG2));
        t.RTCCALICFG2.modify(.{ .RTC_CALI_TIMEOUT_THRES = 1 });
        var n: u32 = 1_000_000;
        while (t.RTCCALICFG.read().RTC_CALI_RDY == 0 and t.RTCCALICFG2.read().RTC_CALI_TIMEOUT == 0) {
            n -= 1;
            if (n == 0) return error.Timeout;
        }
    }
    diag.milestone(0x29, @intFromPtr(&t.RTCCALICFG));
    t.RTCCALICFG.modify(.{ .RTC_CALI_START_CYCLING = 0, .RTC_CALI_START = 0, .RTC_CALI_CLK_SEL = select, .RTC_CALI_MAX = cycles });
    // rtc_time.c:137–147 and soc/rtc.h:52–54: 32 kHz needs four times
    // the RC_SLOW threshold; RC_FAST uses the maximum hardware threshold.
    diag.milestone(0x29, @intFromPtr(&t.RTCCALICFG2));
    t.RTCCALICFG2.modify(.{ .RTC_CALI_TIMEOUT_THRES = switch (select) {
        2 => @as(u25, cycles) << 12,
        1 => @as(u25, 0x1ffffff),
        else => @as(u25, cycles) << 10,
    } });
    diag.milestone(0x29, @intFromPtr(&t.RTCCALICFG));
    t.RTCCALICFG.modify(.{ .RTC_CALI_START = 1 });
    defer t.RTCCALICFG.modify(.{ .RTC_CALI_START = 0 });
    const polls = if (companion.enabled and companion.bench_has("force_calibration_timeout") and select == 1) @as(u32, 0) else 4_000_000;
    for (0..polls) |_| {
        if (t.RTCCALICFG2.read().RTC_CALI_TIMEOUT != 0) return error.Timeout;
        if (t.RTCCALICFG.read().RTC_CALI_RDY != 0) {
            var xtal: u64 = t.RTCCALICFG1.read().RTC_CALI_VALUE;
            if (divided_fast) xtal >>= 5;
            if (xtal == 0) return error.Timeout;
            const divider = @as(u64, clocks.xtal_clk_freq / 1_000_000) * cycles;
            return @intCast(((xtal << 19) + divider / 2 - 1) / divider);
        }
    }
    return error.Timeout;
}
