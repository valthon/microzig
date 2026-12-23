//! Synchronous ESP32-H2 light and deep sleep (H2 TRM v1.2 §§11.4–11.6).
//! Foreground owns clocks, flash, sources and pads until return or reset.
//! Quiesce peripherals, radio and console before entering. BLE images cannot enter sleep.
//! Entry during an ECC calculation of another task returns error.Busy.
const microzig = @import("microzig");
const p = microzig.chip.peripherals;
const gpio_regs = @import("gpio/esp32_c6.zig");
const pmu = p.PMU;
const aon = p.LP_AON;
const lp = @import("lp_timer_h2.zig");
const clock = @import("clocks/sleep_h2.zig");
const setup = @import("pmu_h2.zig");
const analog = @import("pmu_analog_h2.zig");
const rom = @import("rom.zig").functions;
const Guard = @import("wdt.zig").H2_SleepGuard;

// ESP32-H2 TRM v1.2 Table 11.4-1 and IDF v6.1.1 pmu_bit_defs.h.
const ext1_bit: u31 = 1 << 1;
const gpio_bit: u31 = 1 << 2;
const timer_bit: u31 = 1 << 4;
const ext1_phys_mask: u32 = 0x7f00;

pub const GPIO_Wake = struct { pin: u5, level: u1 };
/// Physical GPIO numbers 8–14. Set a level bit for active-high.
pub const Ext1Wake = struct { pins: u32, levels: u32 };
pub const Config = struct {
    timer_ticks: ?u48 = null,
    /// Single EXT1 pad. Mutually exclusive with ext1.
    gpio: ?GPIO_Wake = null,
    ext1: ?Ext1Wake = null,
    /// Bank-wide digital GPIO wake in light sleep only. Borrows one pin.
    digital_gpio: ?GPIO_Wake = null,
    bench: ?Bench = null,
    diagnostics: ?*Diagnostics = null,
};

pub const Ext1Checkpoint = enum { selector, hold };

pub const Bench = struct {
    /// RWDT keeps running in HP_SLEEP. Requires timer_ticks as fallback.
    reset_ticks: ?u48 = null,
    watchdog_runs: bool = false,
    /// Mask GPIO and EXT1 reject for intentionally asserted-level wake tests.
    immediate_pin_wake: bool = false,
    force_pll_timeout: bool = false,
    /// Runs in Prepare with interrupts masked and flash usable. Returning false
    /// unwinds preparation. Bench only. The hook must not enter the HAL again.
    before_request: ?*const fn () bool = null,
    ext1_checkpoint: ?*const fn (Ext1Checkpoint) void = null,
};

pub const RestoreStage = enum(u4) { none, xtal, requested, terminal, pll, mspi, bus, cache, pll_reset_armed, pll_retry_failed };
pub const Diagnostics = struct {
    entry_tick: u48 = 0,
    request_tick: u48 = 0,
    terminal_tick: u48 = 0,
    wake: u32 = 0,
    reject: u32 = 0,
    raw_gpio: u32 = 0,
    /// MPCCR delta when the caller enables cycle counting (TRM v1.2 §1.8).
    active_cycles: u32 = 0,
    restore_order: u16 = 0,

    pub const complete_restore_order = (@as(u16, @backingInt(RestoreStage.pll)) << 12) |
        (@as(u16, @backingInt(RestoreStage.mspi)) << 8) |
        (@as(u16, @backingInt(RestoreStage.bus)) << 4) |
        @backingInt(RestoreStage.cache);

    inline fn restore_step(self: *Diagnostics, step: RestoreStage) void {
        self.restore_order = (self.restore_order << 4) | @backingInt(step);
    }
};
pub const WakeCause = struct {
    timer: bool,
    gpio: bool,
    ext1: bool,
    raw: u32,
    gpio_pins: u32,
};
pub const ResetReason = enum(u5) { deep_sleep = 5, cpu_software = 0x0c, rtc_watchdog = 0x10, _ };
pub const BootCause = struct {
    reset: ResetReason,
    wake: WakeCause,
    early_ext1: u8 = 0,
    early_alarm: bool = false,
    early_gpio: u32 = 0,
    late_gpio: u32 = 0,
};
pub const Error = clock.CalibrationError || lp.SleepError || error{
    InvalidTimer,
    TimerExpired,
    InvalidWakeConfig,
    InvalidPin,
    NoWakeSource,
    WatchdogActive,
    AnalogTimeout,
    PadClockTimeout,
    Rejected,
    UnexpectedWake,
    Cancelled,
};

var initialized = false;
var boot_cause: BootCause = .{ .reset = @fromBackingInt(@intCast(0)), .wake = decode(0, 0) };
// Retained LP SRAM outside load and BSS (TRM §§4.3, 11.6). Publish the
// valid word before borrowing a GPIO. No pre-reset pin state needs saving:
// we borrow only an idle detector, whose three changed fields were zero.
const pin_record: *volatile u32 = @ptrFromInt(0x5000_0090);
const pin_tag: u32 = 0x4832_4700;

pub const RegisterProbe = setup.RegisterProbe;

pub fn probe_registers(visit: setup.Visitor) Error!clock.Periods {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const periods = try clock.calibrate();
    const light = try setup.Waits.init(periods, false);
    const deep = try setup.Waits.init(periods, true);
    report_pad_register("LP_PERI.CLK_EN", &p.LP_PERI.CLK_EN, visit);
    report_pad_register("LP_AON.GPIO_MUX", &aon.GPIO_MUX, visit);
    inline for (8..15) |pin|
        report_pad_register("IO_MUX.GPIO" ++ @import("std").fmt.comptimePrint("{d}", .{pin}), gpio_regs.io_mux(@intCast(pin)), visit);
    setup.init(visit);
    setup.configure(.{ .deep = false, .ext1 = false, .guard_runs = false }, light, visit);
    setup.configure(.{ .deep = true, .ext1 = false, .guard_runs = false }, deep, visit);
    return periods;
}

fn report_pad_register(comptime name: []const u8, reg: anytype, visit: setup.Visitor) void {
    const raw = reg.raw;
    visit(.{ .phase = "pads", .name = name, .address = @intFromPtr(reg), .current = raw, .would_write = raw, .mask = 0 });
}

pub const rtc_ticks = lp.now;

pub fn wake_cause() BootCause {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return boot_cause;
}

fn decode(raw: u32, pins: u32) WakeCause {
    return .{
        .raw = raw,
        .timer = raw & timer_bit != 0,
        .gpio = raw & (ext1_bit | gpio_bit) != 0,
        .ext1 = raw & ext1_bit != 0,
        .gpio_pins = pins,
    };
}

/// Default HAL startup calls this before GPIO clients. Custom startup supplies
/// the LP clock profile and invokes this cleanup before handing over the pads.
pub fn startup(release_ext1: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const reset: ResetReason = @fromBackingInt(@intCast(p.LP_CLKRST.RESET_CAUSE.read().RESET_CAUSE));
    const ext = aon.EXT_WAKEUP_CNTL.read();
    const raw = if (reset == .deep_sleep) pmu.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE else 0;
    boot_cause = .{
        .reset = reset,
        .wake = decode(raw, if (raw & ext1_bit != 0) physical_mask(ext.EXT_WAKEUP_STATUS) else 0),
        .early_ext1 = ext.EXT_WAKEUP_STATUS,
        .early_alarm = p.LP_TIMER.INT_RAW.read().SOC_WAKEUP_INT_RAW != 0,
    };

    const marked = pin_record.*;
    // CPU-only reset reasons in ESP-IDF v6.1.1 reset_reasons.h.
    if ((marked & ~@as(u32, 31)) == pin_tag and switch (@backingInt(reset)) {
        0x0b, 0x0c, 0x0d, 0x11, 0x18 => true,
        else => false,
    }) {
        const pin: u5 = @truncate(marked);
        if (valid_pin(pin)) {
            boot_cause.early_gpio = cleanup_gpio(pin);
            boot_cause.late_gpio = p.GPIO.STATUS.read().INTERRUPT;
        }
    }
    pin_record.* = 0;
    if (release_ext1) cleanup_ext1(ext.EXT_WAKEUP_SEL);
    lp.startup();
}

pub fn enter_light_sleep(config: Config) Error!WakeCause {
    return enter(config, false);
}

pub fn enter_deep_sleep(config: Config) Error!noreturn {
    _ = try enter(config, true);
    return error.UnexpectedWake;
}

fn enter(config: Config, deep: bool) Error!WakeCause {
    // This path changes the CPU/APB clock profile and can power down the
    // modem (ESP32-H2 TRM v1.2 §§11.4–11.6). BLE has no suspend/resume path.
    if (microzig.options.hal.radio.radios.ble)
        @compileError("ESP32-H2 light and deep sleep are unavailable in a BLE image");
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // Sleep stops the crypto clock, and ECC calculates with interrupts enabled.
    if (@import("ecc/owner.zig").is_owned()) return error.Busy;
    try lp.check_boot();
    try clock.check_profile();
    if (config.timer_ticks == null and config.gpio == null and config.ext1 == null and config.digital_gpio == null)
        return error.NoWakeSource;
    const pads = try Pads.validate(config, deep);
    const start = lp.snapshot();
    const target = if (config.timer_ticks) |ticks| blk: {
        if (ticks < lp.alarm_lead or ticks >= lp.half_range) return error.InvalidTimer;
        break :blk start +% ticks;
    } else null;
    const sources: u31 = (if (target != null) timer_bit else 0) | pads.sources();
    const bench = config.bench orelse Bench{};
    if ((bench.watchdog_runs or bench.reset_ticks != null) and target == null) return error.InvalidTimer;
    const saved = try clock.Saved.capture();

    try lp.acquire_sleep();
    var armed = false;
    const result = prepare_and_request(config, deep, start, saved, pads, target, sources, bench, &armed);
    try lp.release_sleep(armed);
    return result;
}

fn prepare_and_request(config: Config, deep: bool, start: u48, saved: clock.Saved, pads: Pads, target: ?u48, sources: u31, bench: Bench, armed: *bool) Error!WakeCause {
    const periods = try clock.calibrate();
    const waits = try setup.Waits.init(periods, deep);
    if (!initialized) {
        try analog.handoff_regulators();
        setup.init(null);
        initialized = true;
    }
    const bench_timer = if (bench.watchdog_runs or bench.reset_ticks != null) config.timer_ticks else null;
    const guard = try Guard.begin(periods.slow, bench_timer, bench.reset_ticks);
    defer guard.finish();
    setup.configure(.{ .deep = deep, .ext1 = pads.channels != 0, .guard_runs = bench_timer != null }, waits, null);

    const saved_pads = try pads.arm(bench.ext1_checkpoint);
    defer {
        const raw = pads.release(saved_pads);
        if (config.diagnostics) |d| d.raw_gpio = raw;
    }
    if (bench.before_request) |hook| if (!hook()) return error.Cancelled;

    var local: Diagnostics = .{ .entry_tick = start };
    const rejects = if (bench.immediate_pin_wake) sources & ~(gpio_bit | ext1_bit) else sources;
    const original_mode = aon.STORE9.read();
    // H2 IDF lp_aon_ll_inform_wakeup_type, STORE9 bit 0 for ROM.
    aon.STORE9.write(.{ .LP_AON_STORE9 = (original_mode.LP_AON_STORE9 & ~@as(u32, 1)) | @intFromBool(deep) });
    defer aon.STORE9.write(original_mode);
    defer if (config.diagnostics) |d| {
        d.* = local;
    };
    pmu.SLP_WAKEUP_CNTL2.write(.{ .WAKEUP_ENA = sources });
    pmu.SLP_WAKEUP_CNTL1.write(.{ .SLP_REJECT_EN = 1, .SLEEP_REJECT_ENA = rejects });
    defer {
        pmu.SLP_WAKEUP_CNTL2.write(.{ .WAKEUP_ENA = 0 });
        pmu.SLP_WAKEUP_CNTL1.write(.{});
    }
    const completed = request(saved, target, armed, guard, bench.force_pll_timeout, &local);
    if (!completed) return error.TimerExpired;
    defer clear_terminal();
    if (local.reject != 0 or local.wake == 0) return error.Rejected;
    const ext = if (local.wake & ext1_bit != 0) physical_mask(aon.EXT_WAKEUP_CNTL.read().EXT_WAKEUP_STATUS) else 0;
    const gpio = if (local.wake & gpio_bit != 0) (p.GPIO.STATUS.read().INTERRUPT & pads.gpio_mask()) else 0;
    return decode(local.wake, ext | gpio);
}

inline fn clear_terminal() void {
    pmu.HP_INT_CLR.write(.{ .SOC_WAKEUP_INT_CLR = 1, .SOC_SLEEP_REJECT_INT_CLR = 1 });
    pmu.SLP_WAKEUP_CNTL4.write(.{ .SLP_REJECT_CAUSE_CLR = 1 });
}

noinline fn request(saved: clock.Saved, target: ?u48, armed: *bool, guard: Guard, force_pll_timeout: bool, d: *Diagnostics) linksection(".ram_text") bool {
    const autoload = rom.Cache_Suspend_ICache();
    clock.Saved.switch_to_xtal();
    clock.Saved.mspi_use_xtal();
    if (target) |tick| {
        if (!lp.has_lead(tick)) {
            saved.restore_mspi();
            saved.restore_cpu_and_crypto();
            rom.Cache_Resume_ICache(autoload);
            return false;
        }
        lp.program(tick);
        armed.* = true;
    }
    clear_terminal();
    d.request_tick = lp.snapshot();
    if (target) |tick| {
        const lead = tick -% d.request_tick;
        if (lead < lp.alarm_lead or lead >= lp.half_range) {
            saved.restore_mspi();
            saved.restore_cpu_and_crypto();
            rom.Cache_Resume_ICache(autoload);
            return false;
        }
    }
    guard.milestone(@backingInt(RestoreStage.requested), @intFromPtr(&pmu.SLP_WAKEUP_CNTL0));
    const counter = microzig.cpu.csr.mpccr;
    const cycle_start = counter.read();
    pmu.SLP_WAKEUP_CNTL0.write(.{ .SLEEP_REQ = 1 });
    // Like C6, once strobed only PMU terminal or RWDT reset can release
    // the wake sources. Bench guard is enabled through sleep.
    while (true) {
        const status = pmu.INT_RAW.read();
        if (status.SOC_SLEEP_REJECT_INT_RAW != 0 or status.SOC_WAKEUP_INT_RAW != 0) {
            d.active_cycles = counter.read() -% cycle_start;
            d.terminal_tick = lp.snapshot();
            d.wake = if (status.SOC_SLEEP_REJECT_INT_RAW == 0) pmu.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE else 0;
            d.reject = if (status.SOC_SLEEP_REJECT_INT_RAW != 0) pmu.SLP_WAKEUP_STATUS1.read().REJECT_CAUSE else 0;
            break;
        }
    }
    guard.milestone(@backingInt(RestoreStage.terminal), 0);
    analog.restore_pll(force_pll_timeout) catch reset_after_pll_failure(guard.bench);
    guard.milestone(@backingInt(RestoreStage.pll), 0);
    d.restore_step(.pll);
    saved.restore_mspi();
    guard.milestone(@backingInt(RestoreStage.mspi), 0);
    d.restore_step(.mspi);
    saved.restore_cpu_and_crypto();
    guard.milestone(@backingInt(RestoreStage.bus), 0);
    d.restore_step(.bus);
    rom.Cache_Resume_ICache(autoload);
    guard.milestone(@backingInt(RestoreStage.cache), 0);
    d.restore_step(.cache);
    return true;
}

noinline fn reset_after_pll_failure(bench: bool) linksection(".ram_text") noreturn {
    const usb_clock = p.PCR.USB_DEVICE_CONF.read();
    // The APB gate is independent of the 48 MHz PHY clock (H2 TRM v1.2
    // registers 7.34, 33.3 and §33.4). Drop the pull-ups before cycling BBPLL.
    if (usb_clock.USB_DEVICE_CLK_EN != 0 and usb_clock.USB_DEVICE_RST_EN == 0) {
        p.USB_DEVICE.CONF0.modify(.{
            .USB_PAD_ENABLE = 0,
            .PAD_PULL_OVERRIDE = 1,
            .DP_PULLUP = 0,
            .DM_PULLUP = 0,
            .DP_PULLDOWN = 1,
            .DM_PULLDOWN = 0,
        });
        asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    }

    analog.power_down_failed_pll();
    // Use the same host detach interval as H2 watchdog startup recovery.
    // CPU, MSPI and crypto are on XTAL, with the ROM delay calibrated for 32 MHz.
    rom.ets_delay_us(100_000);
    analog.restore_pll(false) catch {
        analog.power_down_failed_pll();
        Guard.reset_from_iram(if (bench) @backingInt(RestoreStage.pll_retry_failed) else 0);
    };
    // IDF v6.1.1 esp_restart_noos keeps a working BBPLL for first-stage
    // USB logging. Leave it running and let watchdog startup reset the USB
    // controller and reattach with the PHY clock available.
    Guard.reset_from_iram(if (bench) @backingInt(RestoreStage.pll_reset_armed) else 0);
}

const PadState = struct {
    lp_gate: u1 = 0,
    ext1_levels: u8 = 0,
};

const Pads = struct {
    channels: u8 = 0,
    levels: u8 = 0,
    gpio: ?GPIO_Wake = null,

    fn validate(config: Config, deep: bool) Error!Pads {
        const ext = aon.EXT_WAKEUP_CNTL.read();
        if (ext.EXT_WAKEUP_SEL != 0 or ext.EXT_WAKEUP_STATUS != 0) return error.Busy;
        // GPIO wake is bank-wide even when only one pin was requested.
        for (0..@import("gpio.zig").pin_count) |pin| {
            if (gpio_regs.pin_cfg(@intCast(pin)).read().WAKEUP_ENABLE != 0) return error.Busy;
        }
        if (config.gpio != null and config.ext1 != null) return error.InvalidWakeConfig;
        if (config.digital_gpio != null and (deep or config.gpio != null or config.ext1 != null))
            return error.InvalidWakeConfig;

        const ext1: Ext1Wake = config.ext1 orelse if (config.gpio) |pin| .{
            .pins = @as(u32, 1) << pin.pin,
            .levels = @as(u32, pin.level) << pin.pin,
        } else .{ .pins = 0, .levels = 0 };
        if (ext1.pins & ~ext1_phys_mask != 0) return error.InvalidPin;
        if (ext1.levels & ~ext1.pins != 0 or (config.ext1 != null and ext1.pins == 0))
            return error.InvalidWakeConfig;
        const selection: u8 = @truncate(ext1.pins >> 7);
        if (selection != 0) {
            if (aon.GPIO_HOLD0.read().GPIO_HOLD0 & ext1.pins != 0) return error.Busy;
            if (aon.GPIO_MUX.read().SEL & selection != 0) return error.InvalidPin;
            for (8..15) |pin| {
                const n: u5 = @intCast(pin);
                if (ext1.pins & (@as(u32, 1) << n) != 0)
                    try validate_mux(n, deep);
            }
        }

        const pads: Pads = .{ .channels = selection, .levels = @truncate(ext1.levels >> 7), .gpio = config.digital_gpio };
        if (pads.gpio) |pin| {
            if (!valid_pin(pin.pin)) return error.InvalidPin;
            try validate_mux(pin.pin, false);
            if (pin.pin >= 8 and pin.pin <= 14 and
                physical_mask(aon.GPIO_MUX.read().SEL) & pads.gpio_mask() != 0)
                return error.InvalidPin;
            if (aon.GPIO_HOLD0.read().GPIO_HOLD0 & pads.gpio_mask() != 0) return error.Busy;
            const pin_reg = gpio_regs.pin_cfg(pin.pin).read();
            if (pin_reg.INT_TYPE != 0 or pin_reg.INT_ENA != 0 or
                p.GPIO.STATUS.read().INTERRUPT & pads.gpio_mask() != 0) return error.Busy;
        }
        return pads;
    }

    fn validate_mux(pin: u5, deep: bool) error{InvalidPin}!void {
        const mux = gpio_regs.io_mux(@intCast(pin)).read();
        if (mux.FUN_IE == 0 or (!deep and mux.SLP_SEL != 0 and mux.MCU_IE == 0))
            return error.InvalidPin;
    }

    fn sources(self: Pads) u31 {
        return if (self.channels != 0) ext1_bit else if (self.gpio != null) gpio_bit else 0;
    }

    fn gpio_mask(self: Pads) u32 {
        return if (self.gpio) |pin| @as(u32, 1) << pin.pin else 0;
    }

    fn arm(self: Pads, checkpoint: ?*const fn (Ext1Checkpoint) void) error{PadClockTimeout}!PadState {
        if (self.gpio) |pin| {
            pin_record.* = pin_tag | pin.pin;
            io_fence();
            gpio_regs.pin_cfg(pin.pin).modify(.{ .INT_TYPE = @as(u3, 4) + pin.level, .WAKEUP_ENABLE = 1 });
        }
        if (self.channels == 0) return .{};
        const saved: PadState = .{
            .lp_gate = p.LP_PERI.CLK_EN.read().LP_IO_CK_EN,
            .ext1_levels = aon.EXT_WAKEUP_CNTL.read().EXT_WAKEUP_LV,
        };
        p.LP_PERI.CLK_EN.modify(.{ .LP_IO_CK_EN = 1 });
        for (0..1024) |_| {
            if (p.LP_PERI.CLK_EN.read().LP_IO_CK_EN != 0) break;
        } else {
            p.LP_PERI.CLK_EN.modify(.{ .LP_IO_CK_EN = saved.lp_gate });
            return error.PadClockTimeout;
        }
        aon.EXT_WAKEUP_CNTL.modify(.{
            .EXT_WAKEUP_SEL = self.channels,
            .EXT_WAKEUP_LV = (saved.ext1_levels & ~self.channels) | (self.levels & self.channels),
            .EXT_WAKEUP_STATUS_CLR = 0,
        });
        io_fence();
        if (checkpoint) |hook| hook(.selector);
        aon.GPIO_HOLD0.modify(.{ .GPIO_HOLD0 = aon.GPIO_HOLD0.read().GPIO_HOLD0 | physical_mask(self.channels) });
        io_fence();
        if (checkpoint) |hook| hook(.hold);
        return saved;
    }

    fn release(self: Pads, saved: PadState) u32 {
        if (self.channels != 0) {
            cleanup_ext1(self.channels);
            aon.EXT_WAKEUP_CNTL.modify(.{ .EXT_WAKEUP_LV = saved.ext1_levels, .EXT_WAKEUP_STATUS_CLR = 0 });
            p.LP_PERI.CLK_EN.modify(.{ .LP_IO_CK_EN = saved.lp_gate });
        }
        if (self.gpio) |pin| {
            const raw = cleanup_gpio(pin.pin);
            pin_record.* = 0;
            return raw;
        }
        return 0;
    }
};

fn cleanup_ext1(pins: u8) void {
    aon.EXT_WAKEUP_CNTL.modify(.{ .EXT_WAKEUP_SEL = 0, .EXT_WAKEUP_STATUS_CLR = 0 });
    io_fence();
    if (pins != 0)
        aon.GPIO_HOLD0.modify(.{ .GPIO_HOLD0 = aon.GPIO_HOLD0.read().GPIO_HOLD0 & ~physical_mask(pins) });
    aon.EXT_WAKEUP_CNTL.modify(.{ .EXT_WAKEUP_STATUS_CLR = 1 });
}

fn cleanup_gpio(pin: u5) u32 {
    gpio_regs.pin_cfg(@intCast(pin)).modify(.{ .INT_ENA = 0, .WAKEUP_ENABLE = 0, .INT_TYPE = 0 });
    io_fence();
    const raw = p.GPIO.STATUS.read().INTERRUPT;
    p.GPIO.STATUS_W1TC.write(.{ .STATUS_W1TC = @as(u32, 1) << pin });
    io_fence();
    return raw;
}

fn valid_pin(pin: u5) bool {
    // H2 datasheet v1.3 Table 2-1. The intervening numbers are unbonded.
    return switch (pin) {
        0...5, 8...14, 22...27 => true,
        else => false,
    };
}

fn physical_mask(channels: u8) u32 {
    return @as(u32, channels) << 7;
}

inline fn io_fence() void {
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

test {
    _ = clock;
    _ = lp;
}
