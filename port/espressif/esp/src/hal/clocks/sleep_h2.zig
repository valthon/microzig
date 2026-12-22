//! ESP32-H2 LP clock profile and TIMG0 calibration.
//! ESP-IDF v6.1.1 esp_hw_support/port/esp32h2/{rtc_clk,rtc_time}.c.
const microzig = @import("microzig");
const p = microzig.chip.peripherals;
const rom = @import("../rom.zig");

pub const CalibrationError = error{ UnsupportedClock, CalibrationBusy, CalibrationTimeout };
pub const Periods = struct {
    slow: u32,
    fast: u32,

    /// Periods are in Q13.19 microseconds, as in ESP-IDF rtc_time.c.
    pub fn cycles(period: u32, us: u32) u32 {
        return @intCast((@as(u64, us) << 19) / period);
    }
};

pub fn init_lp_fast() void {
    p.PMU.HP_SLEEP_LP_CK_POWER.modify(.{ .HP_SLEEP_XPD_FOSC_CLK = 1 });
    // ESP-IDF v6.1.1 soc/esp32h2/include/soc/rtc.h.
    rom.delay_us(50);
    p.LP_CLKRST.LP_CLK_CONF.modify(.{ .FAST_CLK_SEL = 0 });
    rom.delay_us(3);
}

pub fn check_profile() error{UnsupportedClock}!void {
    const clk = p.LP_CLKRST.LP_CLK_CONF.read();
    try validate_selectors(clk.SLOW_CLK_SEL, clk.FAST_CLK_SEL, p.PMU.HP_SLEEP_LP_CK_POWER.read().HP_SLEEP_XPD_FOSC_CLK != 0);
}

fn validate_selectors(slow: u2, fast: u2, powered_fast: bool) error{UnsupportedClock}!void {
    if (slow != 0 or fast != 0 or !powered_fast) return error.UnsupportedClock;
}

test "H2 sleep permits only powered RC_FAST and RC_SLOW" {
    const testing = @import("std").testing;
    try validate_selectors(0, 0, true);
    try testing.expectError(error.UnsupportedClock, validate_selectors(0, 0, false));
    for (1..4) |selector| {
        try testing.expectError(error.UnsupportedClock, validate_selectors(0, @intCast(selector), true));
        try testing.expectError(error.UnsupportedClock, validate_selectors(@intCast(selector), 0, true));
    }
}

/// Temporarily borrows TIMG0 calibration. The caller must serialize against
/// any raw user of the calibration engine and keep the CPU clock fixed.
pub fn calibrate() CalibrationError!Periods {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try check_profile();
    const r = p.TIMG0;
    const gate = p.PCR.TIMERGROUP0_CONF.read();
    p.PCR.TIMERGROUP0_CONF.modify(.{ .TG0_CLK_EN = 1, .TG0_RST_EN = 0 });
    defer p.PCR.TIMERGROUP0_CONF.write(gate);
    var cfg = r.RTCCALICFG.read();
    if (cfg.RTC_CALI_START_CYCLING == 0 and cfg.RTC_CALI_START != 0 and
        cfg.RTC_CALI_RDY == 0 and r.RTCCALICFG2.read().RTC_CALI_TIMEOUT == 0)
        return error.CalibrationBusy;
    // IDF rtc_time.c ends inherited continuous calibration by shortening its
    // threshold. Preserve the cycling configuration after the one-shot reads.
    cfg.RTC_CALI_START = 0;
    const timeout = r.RTCCALICFG2.read().RTC_CALI_TIMEOUT_THRES;
    defer {
        r.RTCCALICFG2.modify(.{ .RTC_CALI_TIMEOUT_THRES = timeout });
        r.RTCCALICFG.write(cfg);
    }
    if (cfg.RTC_CALI_START_CYCLING != 0) {
        r.RTCCALICFG2.modify(.{ .RTC_CALI_TIMEOUT_THRES = 1 });
        for (0..100) |_| {
            if (r.RTCCALICFG.read().RTC_CALI_RDY != 0 or r.RTCCALICFG2.read().RTC_CALI_TIMEOUT != 0) break;
            rom.delay_us(250);
        } else return error.CalibrationTimeout;
    }
    const slow = try measure(0, 1024, false);

    const fast_gate = p.LP_CLKRST.CLK_TO_HP.read().ICG_HP_FOSC;
    const tick = p.PCR.CTRL_TICK_CONF.read();
    p.LP_CLKRST.CLK_TO_HP.modify(.{ .ICG_HP_FOSC = 1 });
    defer {
        p.PCR.CTRL_TICK_CONF.write(tick);
        p.LP_CLKRST.CLK_TO_HP.modify(.{ .ICG_HP_FOSC = fast_gate });
    }
    const rev = @import("../efuse_h2.zig").revision();
    const divided = rev.major > 0 or rev.minor >= 2;
    p.PCR.CTRL_TICK_CONF.modify(.{ .FOSC_TICK_NUM = 255, .TICK_ENABLE = @intFromBool(divided) });
    const fast = try measure(1, if (divided) 2048 >> 5 else 2048, divided);
    return .{ .slow = slow, .fast = fast };
}

fn measure(select: u2, count: u15, divided: bool) error{CalibrationTimeout}!u32 {
    const r = p.TIMG0;
    r.RTCCALICFG.modify(.{ .RTC_CALI_START = 0, .RTC_CALI_START_CYCLING = 0, .RTC_CALI_CLK_SEL = select, .RTC_CALI_MAX = count });
    r.RTCCALICFG2.modify(.{
        .RTC_CALI_TIMEOUT_THRES = if (select == 0) @as(u25, count) << 10 else 0x1ffffff,
    });
    r.RTCCALICFG.modify(.{ .RTC_CALI_START = 1 });
    defer r.RTCCALICFG.modify(.{ .RTC_CALI_START = 0 });
    for (0..100) |_| {
        if (r.RTCCALICFG2.read().RTC_CALI_TIMEOUT != 0) break;
        if (r.RTCCALICFG.read().RTC_CALI_RDY != 0) {
            var xtal: u64 = r.RTCCALICFG1.read().RTC_CALI_VALUE;
            if (divided) xtal >>= 5;
            if (xtal == 0) break;
            // XTAL is 32 MHz (TRM v1.2 §7.2.4.1). Count XTAL cycles per LP tick.
            const divisor = @as(u64, count) * 32;
            return @intCast(((xtal << 19) + divisor / 2) / divisor);
        }
        rom.delay_us(250);
    }
    return error.CalibrationTimeout;
}

const pcr = p.PCR;
const rrom = rom.functions;

/// Snapshot all clock settings the IRAM transaction borrows. The CPU and bus
/// clocks latch together on BUS_CLK_UPDATE (H2 TRM v1.2 §7.3.1).
pub const Saved = struct {
    cpu: @TypeOf(pcr.CPU_FREQ_CONF.read()),
    ahb: @TypeOf(pcr.AHB_FREQ_CONF.read()),
    apb: @TypeOf(pcr.APB_FREQ_CONF.read()),
    sys: @TypeOf(pcr.SYSCLK_CONF.read()),
    mspi: @TypeOf(pcr.MSPI_CONF.read()),
    mspi_div: @TypeOf(pcr.MSPI_CLK_CONF.read()),
    rom_cpu_ticks_per_us: u32,

    pub fn capture() error{UnsupportedClock}!Saved {
        _ = @import("esp32_h2.zig").read_frequencies() orelse return error.UnsupportedClock;
        return .{
            .cpu = pcr.CPU_FREQ_CONF.read(),
            .ahb = pcr.AHB_FREQ_CONF.read(),
            .apb = pcr.APB_FREQ_CONF.read(),
            .sys = pcr.SYSCLK_CONF.read(),
            .mspi = pcr.MSPI_CONF.read(),
            .mspi_div = pcr.MSPI_CLK_CONF.read(),
            .rom_cpu_ticks_per_us = rrom.ets_get_cpu_frequency(),
        };
    }

    pub inline fn switch_to_xtal() void {
        pcr.CPU_FREQ_CONF.modify(.{ .CPU_DIV_NUM = 0 });
        pcr.AHB_FREQ_CONF.modify(.{ .AHB_DIV_NUM = 0 });
        pcr.APB_FREQ_CONF.modify(.{ .APB_DIV_NUM = 0, .APB_DECREASE_DIV_NUM = 0 });
        pcr.SYSCLK_CONF.modify(.{ .SOC_CLK_SEL = 0 });
        // XTAL / 1 at CPU, AHB and APB. ROM delays hereafter use 32 MHz,
        // including the BBPLL calibration settle interval (IDF rtc_clk.c).
        apply_bus_update(32);
    }

    pub inline fn mspi_use_xtal() void {
        // ESP-IDF v6.1.1 esp_hal_mspi/esp32h2/include/hal/mspi_ll.h.
        pcr.MSPI_CLK_CONF.modify(.{ .MSPI_FAST_DIV_NUM = 0 });
        pcr.MSPI_CONF.modify(.{ .MSPI_CLK_SEL = 0 });
    }

    pub inline fn restore_mspi(saved: Saved) void {
        pcr.MSPI_CLK_CONF.write(saved.mspi_div);
        pcr.MSPI_CONF.write(saved.mspi);
    }

    pub inline fn restore_cpu(saved: Saved) void {
        pcr.CPU_FREQ_CONF.write(saved.cpu);
        pcr.AHB_FREQ_CONF.write(saved.ahb);
        pcr.APB_FREQ_CONF.write(saved.apb);
        pcr.SYSCLK_CONF.write(saved.sys);
        apply_bus_update(saved.rom_cpu_ticks_per_us);
    }
};

inline fn apply_bus_update(rom_cpu_ticks_per_us: u32) void {
    pcr.BUS_CLK_UPDATE.write(.{ .BUS_CLOCK_UPDATE = 1 });
    for (0..1024) |_| {
        if (pcr.BUS_CLK_UPDATE.read().BUS_CLOCK_UPDATE == 0) {
            rrom.ets_update_cpu_frequency(rom_cpu_ticks_per_us);
            return;
        }
    }
    @import("../wdt.zig").H2_SleepGuard.reset_from_iram(0);
}
