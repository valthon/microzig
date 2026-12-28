//! Synchronous ESP32-H2 light and deep sleep (H2 TRM v1.2 §§11.4–11.6).
//! Foreground owns clocks, flash, sources and pads until return or reset.
//! Quiesce peripherals, radio and console before entering. BLE images cannot enter sleep.
//! Entry during an ECC or RSA calculation of another task returns error.Busy.
const microzig = @import("microzig");
const p = microzig.chip.peripherals;
const gpio_regs = @import("gpio/esp32_c6.zig");
const pmu = p.PMU;
const aon = p.LP_AON;
const lp = @import("lp_timer_h2.zig");
const clock = @import("clocks/sleep_h2.zig");
const setup = @import("pmu_h2.zig");
const analog = @import("pmu_analog_h2.zig");
const rom = if (@hasDecl(microzig, "testing_rom")) microzig.testing_rom else @import("rom.zig").functions;
const usb = @import("usb_serial_jtag.zig");
const Guard = @import("wdt.zig").H2_SleepGuard;
const rsa_owner = &@import("rsa/owner.zig").owner;

// ESP32-H2 TRM v1.2 Table 11.4-1 and IDF v6.1.1 pmu_bit_defs.h.
const ext1_bit: u31 = 1 << 1;
const gpio_bit: u31 = 1 << 2;
const timer_bit: u31 = 1 << 4;
const ext1_phys_mask: u32 = 0x7f00;

pub const GPIO_Wake = struct { pin: u5, level: u1 };
/// Physical GPIO numbers 8–14. Set a level bit for active-high.
pub const Ext1Wake = struct { pins: u32, levels: u32 };
pub const USB_Policy = @import("sleep_usb_policy.zig").Policy;
pub const Config = struct {
    usb_policy: USB_Policy = .refuse,
    /// Bus reset timeout and attachment history for .detach_and_wait_for_host.
    usb_reattach: usb.ReattachOptions = .{},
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
    /// On return, true for a fresh bus reset, false on reset-wait timeout,
    /// and null when no reset wait ran. Also populated on a returning error.
    usb_bus_reset: ?bool = null,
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
    /// USB pads are enabled and policy or logger ownership prevents detaching.
    UsbSerialJtagActive,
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
const pin_record: *volatile u32 = if (@hasDecl(microzig, "test_pin_record")) &microzig.test_pin_record else @ptrFromInt(0x5000_0090);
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

/// Serialize sleep against USB users and shutdown. Quiesce direct and
/// call-driven TX through return. An enabled port that the logger cannot
/// detach, including a service raw TX grant, returns UsbSerialJtagActive.
pub fn enter_light_sleep(config: Config) Error!WakeCause {
    return enter(config, false);
}

/// Serialize sleep against USB users and shutdown. Quiesce direct and
/// call-driven TX through return. An enabled port that the logger cannot
/// detach, including a service raw TX grant, returns UsbSerialJtagActive.
pub fn enter_deep_sleep(config: Config) Error!noreturn {
    _ = try enter(config, true);
    return error.UnexpectedWake;
}

fn enter(config: Config, deep: bool) Error!WakeCause {
    if (config.diagnostics) |d| d.* = .{};
    // This path changes the CPU/APB clock profile and can power down the
    // modem (ESP32-H2 TRM v1.2 §§11.4–11.6). BLE has no suspend/resume path.
    if (microzig.options.hal.radio.radios.ble)
        @compileError("ESP32-H2 light and deep sleep are unavailable in a BLE image");
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // Sleep stops the crypto clock, and ECC and RSA calculate with interrupts enabled.
    if (@import("ecc/owner.zig").is_owned() or rsa_owner.is_owned()) return error.Busy;
    try lp.check_boot();
    try clock.check_profile();
    if (config.timer_ticks == null and config.gpio == null and config.ext1 == null and config.digital_gpio == null)
        return error.NoWakeSource;
    const pads = try Pads.validate(config, deep);
    if (config.timer_ticks) |ticks|
        if (ticks < lp.alarm_lead or ticks >= lp.half_range) return error.InvalidTimer;
    const sources: u31 = (if (config.timer_ticks != null) timer_bit else 0) | pads.sources();
    const bench = config.bench orelse Bench{};
    if ((bench.watchdog_runs or bench.reset_ticks != null) and config.timer_ticks == null) return error.InvalidTimer;
    const saved = try clock.Saved.capture();
    try clock.check_calibration_available();
    try Guard.admit(watchdog_fallback(config, bench), bench.reset_ticks);

    const usb_state = try usb.Disconnect.admit_sleep(config.usb_policy);
    try lp.acquire_sleep();
    // This chip has no radio refusal in Disconnect.begin.
    var disconnected = usb.Disconnect.begin_admitted(usb_state, config.usb_reattach, config.usb_policy == .detach_and_wait_for_host) catch unreachable;
    defer {
        const reset_seen = disconnected.finish(true);
        if (config.diagnostics) |d| d.usb_bus_reset = reset_seen;
    }
    const start = lp.snapshot();
    const target = if (config.timer_ticks) |ticks| start +% ticks else null;
    var armed = false;
    const result = prepare_and_request(config, deep, start, saved, pads, target, sources, bench, &armed, &disconnected);
    // The temporary watchdog has been released. The LP alarm drain has its
    // own timeout and can retain timer ownership as uncertain. Either way,
    // the bounded attempt precedes USB recovery.
    try lp.release_sleep(armed);
    return result;
}

fn watchdog_fallback(config: Config, bench: Bench) ?u48 {
    return if (bench.watchdog_runs or bench.reset_ticks != null) config.timer_ticks else null;
}

fn prepare_and_request(config: Config, deep: bool, start: u48, saved: clock.Saved, pads: Pads, target: ?u48, sources: u31, bench: Bench, armed: *bool, disconnected: *usb.Disconnect) Error!WakeCause {
    const periods = try clock.calibrate();
    const waits = try setup.Waits.init(periods, deep);
    if (!initialized) {
        try analog.handoff_regulators();
        setup.init(null);
        initialized = true;
    }
    const bench_timer = watchdog_fallback(config, bench);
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
    var completed = false;
    pmu.SLP_WAKEUP_CNTL2.write(.{ .WAKEUP_ENA = sources });
    pmu.SLP_WAKEUP_CNTL1.write(.{ .SLP_REJECT_EN = 1, .SLEEP_REJECT_ENA = rejects });
    defer {
        pmu.SLP_WAKEUP_CNTL2.write(.{ .WAKEUP_ENA = 0 });
        pmu.SLP_WAKEUP_CNTL1.write(.{});
        if (completed) clear_terminal();
    }
    completed = request(saved, target, armed, guard, bench.force_pll_timeout, &local, disconnected);
    if (!completed) return error.TimerExpired;
    if (local.reject != 0 or local.wake == 0) return error.Rejected;
    const ext = if (local.wake & ext1_bit != 0) physical_mask(aon.EXT_WAKEUP_CNTL.read().EXT_WAKEUP_STATUS) else 0;
    const gpio = if (local.wake & gpio_bit != 0) (p.GPIO.STATUS.read().INTERRUPT & pads.gpio_mask()) else 0;
    return decode(local.wake, ext | gpio);
}

inline fn clear_terminal() void {
    pmu.HP_INT_CLR.write(.{ .SOC_WAKEUP_INT_CLR = 1, .SOC_SLEEP_REJECT_INT_CLR = 1 });
    pmu.SLP_WAKEUP_CNTL4.write(.{ .SLP_REJECT_CAUSE_CLR = 1 });
}

noinline fn request(saved: clock.Saved, target: ?u48, armed: *bool, guard: Guard, force_pll_timeout: bool, d: *Diagnostics, disconnected: *usb.Disconnect) linksection(".ram_text") bool {
    const autoload = rom.Cache_Suspend_ICache();
    clock.Saved.switch_to_xtal();
    clock.Saved.mspi_use_xtal();
    const cycle_start = arm_and_strobe(target, armed, d, Request_IO{ .guard = guard, .disconnected = disconnected }) orelse {
        saved.restore_mspi();
        saved.restore_cpu_and_crypto();
        rom.Cache_Resume_ICache(autoload);
        return false;
    };
    const counter = microzig.cpu.csr.mpccr;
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

const Request_IO = struct {
    guard: Guard,
    disconnected: *usb.Disconnect,

    inline fn snapshot(_: Request_IO) u48 {
        return lp.snapshot();
    }

    inline fn program(_: Request_IO, target: u48) void {
        lp.program(target);
    }

    inline fn clear(_: Request_IO) void {
        clear_terminal();
    }

    inline fn before_strobe(self: Request_IO) u32 {
        self.guard.milestone(@backingInt(RestoreStage.requested), @intFromPtr(&pmu.SLP_WAKEUP_CNTL0));
        return microzig.cpu.csr.mpccr.read();
    }

    inline fn drop_pads(self: Request_IO) void {
        self.disconnected.drop_pads();
    }

    inline fn strobe(_: Request_IO) void {
        pmu.SLP_WAKEUP_CNTL0.write(.{ .SLEEP_REQ = 1 });
    }
};

inline fn alarm_has_lead(now: u48, target: u48) bool {
    const lead = target -% now;
    return lead >= lp.alarm_lead and lead < lp.half_range;
}

inline fn arm_and_strobe(target: ?u48, armed: *bool, d: *Diagnostics, io: anytype) ?u32 {
    if (target) |tick| {
        if (!alarm_has_lead(io.snapshot(), tick)) return null;
        io.program(tick);
        armed.* = true;
    }
    io.clear();
    d.request_tick = io.snapshot();
    if (target) |tick|
        if (!alarm_has_lead(d.request_tick, tick)) return null;

    const cycle_start = io.before_strobe();
    io.drop_pads();
    io.strobe();
    return cycle_start;
}

noinline fn reset_after_pll_failure(bench: bool) linksection(".ram_text") noreturn {
    analog.power_down_failed_pll();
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
    if (!@hasDecl(microzig, "usb_sleep_trace")) asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

test {
    _ = clock;
    _ = lp;
}

const RequestTrace = struct {
    const Event = enum { snapshot, program, clear, before_strobe, drop_pads, strobe };
    events: [7]Event = undefined,
    count: usize = 0,
    ticks: [2]u48,
    snapshots: usize = 0,
    pads_enabled: bool = true,
    pads_at_request: ?bool = null,

    fn append(self: *RequestTrace, event: Event) void {
        self.events[self.count] = event;
        self.count += 1;
    }

    fn snapshot(self: *RequestTrace) u48 {
        self.append(.snapshot);
        defer self.snapshots += 1;
        return self.ticks[self.snapshots];
    }

    fn program(self: *RequestTrace, _: u48) void {
        self.append(.program);
    }

    fn clear(self: *RequestTrace) void {
        self.append(.clear);
    }

    fn before_strobe(self: *RequestTrace) u32 {
        self.append(.before_strobe);
        return 12;
    }

    fn drop_pads(self: *RequestTrace) void {
        self.append(.drop_pads);
        self.pads_enabled = false;
    }

    fn strobe(self: *RequestTrace) void {
        self.append(.strobe);
        self.pads_at_request = self.pads_enabled;
    }
};

test "sleep never requests with the pads enabled" {
    const expect = @import("std").testing;
    var trace: RequestTrace = .{ .ticks = .{ 0, 1 } };
    var armed = false;
    var diag: Diagnostics = .{};
    try expect.expectEqual(12, arm_and_strobe(1 + lp.alarm_lead, &armed, &diag, &trace).?);
    try expect.expectEqual(@as(?bool, false), trace.pads_at_request);
    try expect.expect(armed);
    try expect.expectEqualSlices(RequestTrace.Event, &.{
        .snapshot, .program, .clear, .snapshot, .before_strobe, .drop_pads, .strobe,
    }, trace.events[0..trace.count]);
}

test "a return before the request never drops the pads and never waits" {
    const expect = @import("std").testing;
    const target = 1 + lp.alarm_lead;
    for ([_][2]u48{ .{ 2, 2 }, .{ 1, 2 } }, 0..) |ticks, scenario| {
        var trace: RequestTrace = .{ .ticks = ticks };
        var armed = false;
        var diag: Diagnostics = .{};
        try expect.expectEqual(null, arm_and_strobe(target, &armed, &diag, &trace));
        try expect.expectEqual(scenario == 1, armed);
        try expect.expect(trace.pads_enabled);
        try expect.expectEqual(null, trace.pads_at_request);
        const events: []const RequestTrace.Event = if (scenario == 0) &.{.snapshot} else &.{ .snapshot, .program, .clear, .snapshot };
        try expect.expectEqualSlices(RequestTrace.Event, events, trace.events[0..trace.count]);
    }
}

test "H2 public light and deep sleep release the alarm and guard before both USB waits" {
    const expect = @import("std").testing;
    for ([_]bool{ false, true }) |deep| {
        microzig.setup_sleep_fixture();
        usb.test_record_sleep(true);
        lp.startup();
        var diag: Diagnostics = .{};
        const config: Config = .{ .timer_ticks = 20, .usb_policy = .detach_and_wait_for_host, .diagnostics = &diag };
        if (deep) {
            try expect.expectError(error.Rejected, enter_deep_sleep(config));
        } else {
            try expect.expectError(error.Rejected, enter_light_sleep(config));
        }
        try expect.expectEqual(@as(?bool, true), diag.usb_bus_reset);
        try microzig.expect_usb_recovery(true);
    }
}

test "H2 public sleep late refusals preserve USB" {
    const expect = @import("std").testing;
    for ([_]u48{ lp.alarm_lead, lp.alarm_lead + 1 }) |ticks| {
        microzig.setup_sleep_fixture();
        usb.test_record_sleep(true);
        lp.startup();
        var diag: Diagnostics = .{};
        try expect.expectError(error.TimerExpired, enter_light_sleep(.{ .timer_ticks = ticks, .usb_policy = .detach_and_wait_for_host, .diagnostics = &diag }));
        try expect.expectEqual(null, diag.usb_bus_reset);
        try microzig.expect_usb_untouched();
    }
}

test "H2 returns alarm quiescence unknown after the disarm attempt and USB recovery" {
    const expect = @import("std").testing;
    microzig.setup_sleep_fixture();
    usb.test_record_sleep(true);
    lp.startup();
    microzig.stall_alarm_after_request = true;
    var diag: Diagnostics = .{};
    try expect.expectError(error.AlarmQuiescenceUnknown, enter_light_sleep(.{ .timer_ticks = 20, .usb_policy = .detach_and_wait_for_host, .diagnostics = &diag }));
    try expect.expectEqual(@as(?bool, true), diag.usb_bus_reset);
    try microzig.expect_usb_recovery(true);
    try expect.expect(!microzig.alarm_drained);
}

fn cancel_for_test() bool {
    return false;
}

test "H2 public light and deep sleep classify every error by its USB effects" {
    for ([_]bool{ false, true }) |pending_reset| {
        for ([_]usb.TestSleepLoggerMode{ .call_driven, .service, .zero_hold }) |mode| {
            const zero = mode == .zero_hold;
            const expect = @import("std").testing;
            inline for (@typeInfo(Error).error_set.error_names.?) |entry| {
                const err: Error = @field(Error, entry);
                const AlarmPhase = enum { before_begin, before_request, after_request };
                const alarm_phases: []const AlarmPhase = if (err == error.AlarmQuiescenceUnknown)
                    &.{ .before_begin, .before_request, .after_request }
                else
                    &.{.after_request};
                for (alarm_phases) |alarm_phase| {
                    for ([_]bool{ false, true }) |deep| {
                        microzig.setup_sleep_fixture();
                        usb.test_record_sleep_without_host();
                        lp.test_reset_boot();
                        if (err != error.BootDrainFailed) lp.startup();
                        initialized = true;
                        var diag: Diagnostics = .{
                            .entry_tick = 1 << 40,
                            .request_tick = 1 << 40,
                            .terminal_tick = 1 << 40,
                            .wake = 127,
                            .reject = 127,
                            .raw_gpio = 0xffff_ffff,
                            .usb_bus_reset = true,
                            .active_cycles = 0xffff_ffff,
                            .restore_order = 0xffff,
                        };
                        var config: Config = .{ .timer_ticks = 20, .usb_policy = .detach_and_wait_for_host, .diagnostics = &diag };
                        const stage: enum { admission, preparation, request } = switch (err) {
                            error.BootDrainFailed => .admission,
                            error.NoWakeSource => stage: {
                                config.timer_ticks = null;
                                break :stage .admission;
                            },
                            error.UsbSerialJtagActive => stage: {
                                if (zero) {
                                    config.usb_policy = .refuse;
                                } else {
                                    if (deep) config.usb_policy = .detach;
                                    usb.test_sleep_raw_grant();
                                }
                                break :stage .admission;
                            },
                            error.InvalidTimer => stage: {
                                config.bench = .{ .reset_ticks = 20 };
                                break :stage .admission;
                            },
                            error.UnsupportedClock => stage: {
                                pmu.HP_SLEEP_LP_CK_POWER.modify(.{ .HP_SLEEP_XPD_FOSC_CLK = 0 });
                                break :stage .admission;
                            },
                            error.Busy => stage: {
                                p.LP_TIMER.INT_ENA.modify(.{ .SOC_WAKEUP_INT_ENA = 1 });
                                break :stage .admission;
                            },
                            error.InvalidPin => stage: {
                                config.ext1 = .{ .pins = 1, .levels = 1 };
                                break :stage .admission;
                            },
                            error.InvalidWakeConfig => stage: {
                                config.ext1 = .{ .pins = 0, .levels = 0 };
                                break :stage .admission;
                            },
                            error.CalibrationBusy => stage: {
                                p.TIMG0.RTCCALICFG.modify(.{ .RTC_CALI_START = 1, .RTC_CALI_RDY = 0 });
                                break :stage .admission;
                            },
                            error.CalibrationTimeout => stage: {
                                p.TIMG0.RTCCALICFG2.modify(.{ .RTC_CALI_TIMEOUT = 1 });
                                break :stage .preparation;
                            },
                            error.WatchdogActive => stage: {
                                config.bench = .{ .watchdog_runs = true };
                                p.LP_WDT.CONFIG0.modify(.{ .WDT_EN = 1 });
                                break :stage .admission;
                            },
                            error.Cancelled => stage: {
                                config.bench = .{ .before_request = &cancel_for_test };
                                break :stage .preparation;
                            },
                            error.AnalogTimeout => stage: {
                                initialized = false;
                                p.I2C_ANA_MST.I2C1_CTRL.modify(.{ .BUSY = 1 });
                                break :stage .preparation;
                            },
                            error.PadClockTimeout => stage: {
                                config.gpio = .{ .pin = 8, .level = 1 };
                                gpio_regs.io_mux(8).modify(.{ .FUN_IE = 1 });
                                microzig.block_pad_clock = true;
                                break :stage .preparation;
                            },
                            error.TimerExpired => stage: {
                                config.timer_ticks = lp.alarm_lead;
                                break :stage .preparation;
                            },
                            error.Rejected => .request,
                            error.AlarmQuiescenceUnknown => stage: {
                                switch (alarm_phase) {
                                    .before_begin => {
                                        p.LP_TIMER.INT_RAW.modify(.{ .SOC_WAKEUP_INT_RAW = 1 });
                                        microzig.stall_alarm = true;
                                        break :stage .admission;
                                    },
                                    .before_request => {
                                        config.timer_ticks = lp.alarm_lead + 1;
                                        microzig.expire_and_stall_after_arm = true;
                                        break :stage .preparation;
                                    },
                                    .after_request => {
                                        microzig.stall_alarm_after_request = true;
                                        break :stage .request;
                                    },
                                }
                            },
                            error.UnexpectedWake => stage: {
                                if (!deep) continue; // Light sleep returns the wake cause.
                                microzig.terminal_wake = true;
                                pmu.SLP_WAKEUP_STATUS0.modify(.{ .WAKEUP_CAUSE = timer_bit });
                                break :stage .request;
                            },
                        };
                        const selections_unowned = stage == .admission or (stage == .preparation and err != error.TimerExpired and
                            err != error.AlarmQuiescenceUnknown);
                        const terminal_unowned = selections_unowned or err == error.TimerExpired;
                        if (terminal_unowned) {
                            pmu.INT_RAW.modify(.{ .SOC_WAKEUP_INT_RAW = 1, .SOC_SLEEP_REJECT_INT_RAW = 1 });
                            pmu.SLP_WAKEUP_STATUS0.modify(.{ .WAKEUP_CAUSE = timer_bit });
                            pmu.SLP_WAKEUP_STATUS1.modify(.{ .REJECT_CAUSE = timer_bit });
                        }
                        if (selections_unowned) {
                            pmu.SLP_WAKEUP_CNTL2.modify(.{ .WAKEUP_ENA = timer_bit });
                            pmu.SLP_WAKEUP_CNTL1.modify(.{ .SLP_REJECT_EN = 1, .SLEEP_REJECT_ENA = timer_bit });
                        }
                        usb.test_sleep_logger(mode, stage != .request and pending_reset);
                        const usb_before = usb.test_sleep_snapshot();
                        const before = usb.test_sleep_usb_time();
                        if (deep) {
                            try expect.expectError(err, enter_deep_sleep(config));
                        } else {
                            try expect.expectError(err, enter_light_sleep(config));
                        }
                        if (stage != .request) try expect.expectEqualDeep(usb_before, usb.test_sleep_snapshot());
                        if (selections_unowned) {
                            try expect.expectEqual(timer_bit, pmu.SLP_WAKEUP_CNTL2.read().WAKEUP_ENA);
                            try expect.expectEqual(timer_bit, pmu.SLP_WAKEUP_CNTL1.read().SLEEP_REJECT_ENA);
                            try expect.expectEqual(1, pmu.SLP_WAKEUP_CNTL1.read().SLP_REJECT_EN);
                        }
                        if (terminal_unowned) {
                            try expect.expectEqual(1, pmu.INT_RAW.read().SOC_WAKEUP_INT_RAW);
                            try expect.expectEqual(1, pmu.INT_RAW.read().SOC_SLEEP_REJECT_INT_RAW);
                            try expect.expectEqual(timer_bit, pmu.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE);
                            try expect.expectEqual(timer_bit, pmu.SLP_WAKEUP_STATUS1.read().REJECT_CAUSE);
                        }
                        try expect.expect(diag.wake != 127 and diag.reject != 127);
                        try expect.expect(diag.entry_tick != 1 << 40 and diag.request_tick != 1 << 40 and diag.terminal_tick != 1 << 40);
                        try expect.expect(diag.raw_gpio != 0xffff_ffff and diag.active_cycles != 0xffff_ffff and diag.restore_order != 0xffff);
                        if (stage == .admission) try expect.expectEqualDeep(Diagnostics{}, diag);
                        try expect.expectEqual(null, diag.usb_bus_reset);
                        try expect.expectEqual(stage != .admission, usb.test_sleep_usb_prepared());
                        if (stage == .admission) {
                            try usb.test_expect_no_usb_aux_accesses();
                            try expect.expectEqual(before, usb.test_sleep_usb_time());
                            try expect.expectEqual(@as(usize, @intFromBool(err == error.UsbSerialJtagActive)), microzig.conf0_reads);
                        }
                        if (stage == .request) {
                            try microzig.expect_usb_recovery(false);
                        } else {
                            try microzig.expect_usb_untouched();
                        }
                    }
                }
            }
            microzig.setup_sleep_fixture();
            lp.test_reset_boot();
            lp.startup();
        }
    }
}

test "H2 late pad wake latches are retired before USB recovery" {
    const expect = @import("std").testing;
    for ([_]enum { light_ext1, deep_ext1, digital_gpio }{ .light_ext1, .deep_ext1, .digital_gpio }) |path| {
        const digital = path == .digital_gpio;
        microzig.setup_sleep_fixture();
        usb.test_record_sleep(true);
        lp.startup();
        gpio_regs.io_mux(8).modify(.{ .FUN_IE = 1 });
        microzig.inject_ext1_at_request = !digital;
        microzig.inject_gpio_at_request = digital;
        var diagnostics: Diagnostics = .{};
        const config: Config = .{
            .timer_ticks = 20,
            .gpio = if (digital) null else .{ .pin = 8, .level = 1 },
            .digital_gpio = if (digital) .{ .pin = 8, .level = 1 } else null,
            .usb_policy = .detach_and_wait_for_host,
            .diagnostics = &diagnostics,
        };
        if (path == .deep_ext1) {
            try expect.expectError(error.Rejected, enter_deep_sleep(config));
        } else {
            try expect.expectError(error.Rejected, enter_light_sleep(config));
        }
        try expect.expectEqual(@as(?bool, true), diagnostics.usb_bus_reset);
        try microzig.expect_usb_recovery(true);
        if (digital) try expect.expectEqual(@as(u32, 1 << 9), p.GPIO.STATUS.read().INTERRUPT);
    }
}

test "H2 sleep is refused during an RSA operation" {
    const expect = @import("std").testing;
    microzig.setup_sleep_fixture();
    usb.test_record_sleep(false);
    lp.startup();
    try rsa_owner.acquire();
    defer rsa_owner.release();
    const config: Config = .{ .usb_policy = .detach_and_wait_for_host, .timer_ticks = 20 };
    try expect.expectError(error.Busy, enter_light_sleep(config));
    try expect.expectError(error.Busy, enter_deep_sleep(config));
    try microzig.expect_usb_untouched();
}

test "H2 refuses busy timer ownership before sampling USB" {
    const expect = @import("std").testing;
    for ([_]bool{ false, true }) |owned| {
        microzig.setup_sleep_fixture();
        usb.test_record_sleep(false);
        lp.startup();
        var token: lp.Token = .{};
        if (owned) {
            try lp.arm_after(&token, 40);
        } else {
            p.LP_TIMER.INT_ENA.modify(.{ .SOC_WAKEUP_INT_ENA = 1 });
        }
        const config: Config = .{ .usb_policy = .detach_and_wait_for_host, .timer_ticks = 20 };
        const before = usb.test_sleep_usb_time();
        try expect.expectError(error.Busy, enter_light_sleep(config));
        try expect.expectError(error.Busy, enter_deep_sleep(config));
        try expect.expectEqual(before, usb.test_sleep_usb_time());
        try microzig.expect_usb_untouched();
        if (owned) try lp.disable(&token);
    }
}

test "H2 pads-off sleep and reconnect read only CONF0" {
    for ([_]bool{ false, true }) |zero| {
        const expect = @import("std").testing;
        for ([_]bool{ false, true }) |busy| {
            inline for (@typeInfo(USB_Policy).@"enum".field_values) |value| {
                for ([_]bool{ false, true }) |deep| {
                    microzig.setup_sleep_fixture();
                    p.USB_DEVICE.CONF0.write(.{ .USB_PAD_ENABLE = 0 });
                    usb.test_record_sleep_without_host();
                    usb.test_sleep_zero_hold(zero);
                    usb.test_sleep_busy_logger(busy);
                    defer usb.test_sleep_busy_logger(false);
                    lp.startup();
                    const before = usb.test_sleep_usb_time();
                    const config: Config = .{ .timer_ticks = 20, .usb_policy = @fromBackingInt(@intCast(value)) };
                    if (deep) {
                        try expect.expectError(error.Rejected, enter_deep_sleep(config));
                    } else {
                        try expect.expectError(error.Rejected, enter_light_sleep(config));
                    }
                    try expect_h2_pads_off(before);
                }
            }
        }
        microzig.setup_sleep_fixture();
        p.USB_DEVICE.CONF0.write(.{ .USB_PAD_ENABLE = 0 });
        usb.test_record_sleep_without_host();
        usb.test_sleep_zero_hold(zero);
        const before = usb.test_sleep_usb_time();
        try expect.expectEqual(null, try usb.reconnect(.{}));
        try expect_h2_pads_off(before);
    }
}

fn expect_h2_pads_off(before: u64) !void {
    const expect = @import("std").testing;
    try expect.expectEqual(1, microzig.conf0_reads);
    try expect.expectEqual(before, usb.test_sleep_usb_time());
    try microzig.expect_usb_no_writes_or_waits(1);
    try usb.test_expect_no_usb_aux_accesses();
}

test "H2 implicit watchdog overflow is refused before USB accounting" {
    const expect = @import("std").testing;
    for ([_]bool{ false, true }) |deep| {
        microzig.setup_sleep_fixture();
        usb.test_record_sleep_without_host();
        lp.startup();
        const before = usb.test_sleep_usb_time();
        const config: Config = .{ .timer_ticks = 0x1fffffffe, .bench = .{ .watchdog_runs = true }, .usb_policy = .detach_and_wait_for_host };
        if (deep) {
            try expect.expectError(error.InvalidTimer, enter_deep_sleep(config));
        } else {
            try expect.expectError(error.InvalidTimer, enter_light_sleep(config));
        }
        try expect.expectEqual(0, microzig.conf0_reads);
        try expect.expectEqual(before, usb.test_sleep_usb_time());
        try usb.test_expect_no_usb_aux_accesses();
        try microzig.expect_usb_untouched();
    }
}
