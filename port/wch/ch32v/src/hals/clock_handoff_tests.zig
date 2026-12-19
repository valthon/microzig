const std = @import("std");
const microzig = @import("microzig");

pub const test_hal = struct {
    pub const HAL_Options = @import("ch32v30x.zig").HAL_Options;
    pub const hsi_frequency = 8_000_000;
    pub const clocks = struct {
        pub const driver = @import("clocks.zig");
        pub const get_freqs = driver.get_freqs;
        pub const Preset = driver.Preset;
        pub const ensure_ready = driver.ensure_ready;
        pub const is_ready = driver.is_ready;
        pub const is_configured = driver.is_configured;

        pub fn enable_peripheral_clock(_: enum { TIM2 }) void {
            @import("rcc_gate.zig").modify(.APB1PCENR, .{ .TIM2EN = 1 });
        }
    };
    pub const gpio = struct {
        pub const Pin = struct {
            pub fn init(_: u4, _: u4) Pin {
                return .{};
            }
            pub fn enable_clock(_: Pin) void {}
            pub fn put(_: Pin, _: u1) void {}
            pub fn set_output_mode(_: Pin, _: enum { general_purpose_push_pull }, _: enum { max_2MHz }) void {}
        };
    };
    pub const time = @import("time.zig");
    pub const systick_deadline = @import("systick_deadline.zig");
};

const clocks = test_hal.clocks.driver;
const time = test_hal.time;
const peripherals = microzig.chip.peripherals;
const rcc = peripherals.RCC;
const pfic = peripherals.PFIC;
const timer = peripherals.TIM2;

test "standard direct startup falls back from unknown HSE, clears PFIC and locks after a DMA claim" {
    rcc.CFGR0.modify(.{ .SW = 2, .PLLSRC = 1, .PLLMUL = 15, .PPRE1 = 4 });
    rcc.CTLR.modify(.{ .HSEON = 1, .PLLON = 1 });
    rcc.CFGR0.watch_apb1 = true;
    pfic.VTFADDRR3.write_raw(1);
    pfic.ITHRESDR.write_raw(32);
    timer.CTLR1.modify(.{ .CEN = 1, .OPM = 1 });
    timer.SMCFGR.write_raw(7);
    timer.CNT.write_raw(42);
    timer.INTFR.write_raw(1);

    try std.testing.expectError(error.ClockUnavailable, time.PolledClock.init());
    try std.testing.expectError(error.ClockUnavailable, @import("dma.zig").Channel.Ch1.reserve_peripheral());
    const backup = @import("backup.zig");
    const power = @import("power.zig");
    try std.testing.expectError(error.ClockUnconfigured, power.enable_backup_access());
    try std.testing.expectError(error.ClockUnconfigured, backup.configure_tamper(.{ .active_high = true }));
    try std.testing.expectError(error.ClockUnconfigured, backup.write_before(1, 1, .no_deadline));
    try std.testing.expectEqual(0, rcc.APB1PCENR.raw);
    try backup.write(1, 0xabcd);
    try std.testing.expectEqual(0xabcd, backup.read(1));
    try std.testing.expect(!@import("watchdog.zig").reset_cause().iwdg);
    try clocks.init();
    try std.testing.expect(!rcc.CFGR0.removed_pll_prescaler);
    try std.testing.expectEqual(0, rcc.CFGR0.read().SWS);
    try std.testing.expectEqual(0, rcc.CTLR.read().PLLRDY);
    try std.testing.expectEqual(0, pfic.VTFADDRR3.raw);
    try std.testing.expectEqual(0, pfic.ITHRESDR.raw);
    try std.testing.expectEqual(0xffff_5000, pfic.IRER1.raw);
    try std.testing.expectEqual(0, timer.SMCFGR.raw);
    try std.testing.expectEqual(0, timer.CTLR1.read().OPM);
    try std.testing.expectEqual(0, time.get_ticks());
    try std.testing.expectEqual(1_000_000, time.tick_hz());
    try std.testing.expect(!test_hal.systick_deadline.is_running());

    timer.CNT.write_raw(3);
    timer.INTFR.write_raw(1);
    try clocks.init();
    try std.testing.expectEqual(65_539, time.get_ticks());
    time.tim2_handler();
    try std.testing.expectEqual(65_539, time.get_ticks());
    const channel = @import("dma.zig").Channel.Ch1;
    try channel.reserve_peripheral();
    channel.release_peripheral();
    try std.testing.expectError(error.ClockLocked, clocks.init());
}

test "overridden SysTick runs on the same clock as deadlines" {
    try clocks.init();
    try std.testing.expectEqual(0, timer.CTLR1.read().CEN);
    try std.testing.expectEqual(48_000_000, time.tick_hz());
    const foreground = try time.PolledClock.init();
    try std.testing.expectEqual(49, time.tick_deadline_after(.from_us(1)).budget);
    try std.testing.expectEqual(@as(?u64, null), time.boot_tick_limit(.no_deadline));
    const deadline = time.boot_tick_limit(.init_absolute(.from_us(1000))).?;
    pfic.STK_CNTL.write_raw(47_999);
    try std.testing.expect(time.get_ticks() < deadline);
    pfic.STK_CNTL.write_raw(48_000);
    try std.testing.expectEqual(deadline, time.get_ticks());
    try std.testing.expectEqual(1000, foreground.now_us());
    try std.testing.expectError(error.ClockLocked, clocks.init());
}

test "slow SysTick pads a sub-tick deadline for sample phase" {
    rcc.CTLR.modify(.{ .HSION = 1 });
    rcc.CFGR0.modify(.{ .HPRE = 15 });
    try clocks.init();
    try std.testing.expectEqual(15_625, time.tick_hz());
    const deadline = time.deadline_in_us(1);
    pfic.STK_CNTL.write_raw(1);
    try deadline.check(time.get_time_since_boot());
    pfic.STK_CNTL.write_raw(2);
    try std.testing.expectError(error.Timeout, deadline.check(time.get_time_since_boot()));
}

test "USB divider conflict preserves an inherited HSE PLL" {
    rcc.CTLR.modify(.{ .HSEON = 1, .PLLON = 1 });
    rcc.CFGR0.modify(.{ .SW = 2, .PLLSRC = 1, .PLLMUL = 14, .USBPRE = 1 });
    try std.testing.expectError(error.ClockUnavailable, clocks.enable_usbd_clock());
    try clocks.init();
    try std.testing.expectEqual(48_000_000, clocks.get_hclk());
    const gates = rcc.APB1PCENR.raw;
    try std.testing.expectError(error.UnsupportedClock, clocks.enable_usbd_clock());
    try std.testing.expectEqual(gates, rcc.APB1PCENR.raw);
    try std.testing.expectEqual(1, rcc.CFGR0.read().USBPRE);
}

test "explicit null adopts the inherited crystal tree" {
    rcc.CTLR.modify(.{ .HSEON = 1, .PLLON = 1 });
    rcc.CFGR0.modify(.{ .SW = 2, .PLLSRC = 1, .PLLMUL = 4, .PPRE1 = 4 });
    try clocks.init();
    try std.testing.expectEqual(72_000_000, clocks.get_hclk());
    try std.testing.expectEqual(36_000_000, clocks.get_pclk1());
    try std.testing.expectEqual(0, rcc.CTLR.read().HSEBYP);
}

test "explicit null adopts the inherited bypass tree without time" {
    rcc.CTLR.modify(.{ .HSEBYP = 1 });
    rcc.CTLR.modify(.{ .HSEON = 1 });
    rcc.CFGR0.modify(.{ .SW = 1 });
    try clocks.init();
    try std.testing.expectEqual(12_000_000, clocks.get_hclk());
    try std.testing.expectEqual(1, rcc.CTLR.read().HSEBYP);
    try std.testing.expectError(error.ClockUnavailable, time.PolledClock.init());
}

test "preset replaces inherited HSE mode" {
    rcc.CTLR.modify(.{ .HSEBYP = @intFromBool(clocks.board_preset().?.hse_mode != .bypass) });
    rcc.CTLR.modify(.{ .HSEON = 1, .PLLON = 1 });
    rcc.CFGR0.modify(.{ .SW = 2, .PLLSRC = 1, .PPRE1 = 4 });
    try clocks.init();
    try std.testing.expectEqual(12_000_000, clocks.get_hclk());
    try std.testing.expectEqual(@intFromBool(clocks.board_preset().?.hse_mode == .bypass), rcc.CTLR.read().HSEBYP);
}

test "preset fails if inherited HSE never stops" {
    rcc.CTLR.modify(.{ .HSEON = 1 });
    rcc.CTLR.hse_stuck = true;
    try std.testing.expectError(error.StartupTimeout, clocks.init());
    try std.testing.expect(!clocks.is_ready());
    try std.testing.expectError(error.ClockUnavailable, clocks.init());
}

test "direct startup sees pending CSS and refuses an HSE preset" {
    rcc.INTR.raw.CSSF = 1;
    rcc.CTLR.modify(.{ .CSSON = 1 });
    try std.testing.expectError(error.HseFailed, clocks.init());
    try std.testing.expectEqual(0, rcc.INTR.raw.CSSF);
    try std.testing.expectEqual(0, rcc.CTLR.read().CSSON);
}

test "CPU startup shares the handoff and leaves time stopped until Ready" {
    pfic.ITHRESDR.write_raw(32);
    pfic.VTFADDRR0.write_raw(1);
    rcc.INTR.raw.CSSF = 1;
    clocks.css_nmi();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    clocks.cpu_startup();
    try std.testing.expectEqual(0, pfic.ITHRESDR.raw);
    try std.testing.expectEqual(0, pfic.VTFADDRR0.raw);
    try std.testing.expectEqual(0, timer.CTLR1.read().CEN);
    try std.testing.expectError(error.HseFailed, clocks.init());
}

test "YD board default preserves a foreground application's TIM2" {
    timer.CTLR1.modify(.{ .OPM = 1 });
    const clock = microzig.board.init();
    try std.testing.expectEqual(1, timer.CTLR1.read().OPM);
    try std.testing.expectEqual(96_000_000, time.tick_hz());
    try std.testing.expectEqual(0, clock.now_us());
}

test "YD board reuses implicit or explicitly selected TIM2" {
    try clocks.init();
    timer.CNT.write_raw(42);
    _ = microzig.board.init();
    try std.testing.expectEqual(42, time.get_ticks());
    try std.testing.expectEqual(1, timer.DMAINTENR.read().UIE);
    try std.testing.expectError(error.ClockLocked, clocks.init());
}

test "TIM2 RTC startup commits its prescaler on every init and admits only foreground callers" {
    const rtc = @import("rtc.zig");
    const backup = @import("backup.zig");
    const power = @import("power.zig");
    try clocks.init();
    try std.testing.expect(time.uses_tim2());
    try std.testing.expect(time.is_usable());
    try std.testing.expectEqual(0, rcc.BDCTLR.read().RTCEN);
    const deadline = time.deadline_after(.from_ms(1));
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try std.testing.expectError(error.ClockUnconfigured, rtc.Rtc.init(.{ .source = .lsi }, .from_ms(1)));
        try std.testing.expectError(error.ClockUnconfigured, backup.read_before(1, deadline));
        try std.testing.expectError(error.ClockUnconfigured, backup.write_before(1, 1, deadline));
        try std.testing.expectError(error.ClockUnconfigured, power.enable_backup_access_before(deadline));
        try std.testing.expectEqual(0, peripherals.PWR.CTLR.read().DBP);
        try std.testing.expectEqual(0, rcc.BDCTLR.read().RTCEN);
    }
    const device = try rtc.Rtc.init(.{ .source = .lsi }, .from_ms(1));
    try std.testing.expectEqual(1, rcc.BDCTLR.read().RTCEN);
    try std.testing.expectEqual(2, rcc.BDCTLR.read().RTCSEL);
    try std.testing.expectEqual(38_999, peripherals.RTC.PSCRL.read().PRL);

    _ = try device.resync();
    try device.set_alarm(42, .from_ms(1));
    try std.testing.expectEqual(42, peripherals.RTC.ALRML.read().ALR);
    try device.set_counter(123, .from_ms(1));
    try std.testing.expectEqual(123, try device.counter());

    // A running RTC takes a new prescaler on the next init and keeps its count.
    device.deinit();
    const warm = try rtc.Rtc.init(.{ .source = .lsi, .prescaler = 4_874 }, .from_ms(1));
    try std.testing.expectEqual(4_874, peripherals.RTC.PSCRL.read().PRL);
    try std.testing.expectEqual(123, try warm.counter());
    warm.deinit();

    // An interrupted init can leave RTCSEL set with RTCEN clear.
    rcc.BDCTLR.modify(.{ .RTCEN = 0 });
    try std.testing.expectError(error.SourceLocked, rtc.Rtc.init(.{ .source = .lse }, .from_ms(1)));
    const resumed = try rtc.Rtc.init(.{ .source = .lsi }, .from_ms(1));
    try std.testing.expectEqual(1, rcc.BDCTLR.read().RTCEN);
    try std.testing.expectEqual(38_999, peripherals.RTC.PSCRL.read().PRL);

    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try std.testing.expectError(error.ClockUnconfigured, resumed.resync());
    try std.testing.expectError(error.ClockUnconfigured, resumed.set_alarm(0, .from_ms(1)));
    try std.testing.expectError(error.ClockUnconfigured, resumed.set_counter(0, .from_ms(1)));
    try std.testing.expectError(error.ClockUnconfigured, resumed.counter());
    try std.testing.expectEqual(42, peripherals.RTC.ALRML.read().ALR);
    try std.testing.expectEqual(123, peripherals.RTC.CNTL.read().CNT);
}

test "TIM2 admitted recovery deadline and USB delays can sample under the mask" {
    try clocks.init();
    try std.testing.expect(time.uses_tim2());
    try std.testing.expect(time.is_usable());

    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try std.testing.expect(!time.is_usable());
    const deadline = time.deadline_after_admitted(.from_ms(2));
    try deadline.check(time.get_time_since_boot());
    timer.CNT.write_raw(2001);
    try std.testing.expectError(error.Timeout, deadline.check(time.get_time_since_boot()));

    timer.CNT.advance_on_read = 1;
    const start = time.get_ticks();
    time.delay_us_admitted(2);
    time.delay_us_admitted(20_000);
    try std.testing.expect(time.get_ticks() - start >= 20_002);
    try std.testing.expect(!microzig.interrupt.globally_enabled());
}

test {
    _ = @import("can.zig");
    _ = @import("flash.zig");
}

test "TIM2 IWDG startup admits before writing LSI or watchdog registers" {
    const iwdg = @import("watchdog.zig").iwdg;
    const config: iwdg.Config = .{ .timeout_us = 100_000, .bound = .at_least };
    try clocks.init();
    try std.testing.expect(time.uses_tim2());
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try std.testing.expectError(error.ClockUnconfigured, iwdg.start(config));
        try std.testing.expectEqual(0, rcc.RSTSCKR.read().LSION);
        try std.testing.expectEqual(0, peripherals.IWDG.CTLR.raw);
    }
    try iwdg.start(config);
    try std.testing.expectEqual(1, rcc.RSTSCKR.read().LSION);
    try std.testing.expectEqual(0xcccc, peripherals.IWDG.CTLR.raw);
}
