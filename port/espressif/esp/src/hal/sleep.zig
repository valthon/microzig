//! ESP32-C3 retained-CPU light sleep (TRM v1.4 §§9.3, 9.4, 9.5).
//! Quiesce peripherals before entering; interrupts are masked until clocks are restored.
//! CPU, SRAM, flash supply and digital peripherals remain powered. XTAL and PLL
//! remain powered too, trading power savings for avoiding oscillator startup and
//! flash power sequencing. The RTC FSM gates clocks and stalls the CPU.
//! USB Serial/JTAG cannot be kept working by this sleep mode (TRM v1.4 §30.4).
//! The USB policy controls admission with enabled pads and optional host accounting.
//! Returning sleep reattaches with the PHY clock restored.
//! Use an RTC watchdog to bound a failed wakeup.
//! SYSTIMER-based time may pause; this API does not adjust counters or alarms.
//!
//! Clock/power audit (C3 TRM v1.4): DIG_PWC retains DG_WRAP, CPU_TOP,
//! DG_PERI and SRAM (§9.8 reg 9.29); OPTIONS0 retains XTAL/BBPLL (reg 9.1).
//! CLK_CONF bypasses XTAL gating (reg 9.25), not the sleep FSM's APB/USB
//! PHY clock gates (§30.4). SYSCLK_CONF selects undivided 40 MHz XTAL while
//! awake (§16.3.1, reg 16.10). SYSTEM.PERIP_CLK_EN0.USB_DEVICE_CLK_EN is
//! enabled by system.init; EN1 has no USB_DEVICE control (§16.3.5, §16.4).
//! Neither that enable nor USB.MISC_CONF.CLK_EN (register access force-on,
//! §30.6 reg 30.4) guarantees a running APB or 48 MHz PHY clock in sleep.
//! DIG_ISO is untouched: DG_PAD_FORCE_NOISO concerns pad isolation, not
//! clocks (§9.8 reg 9.30). Forcing it cannot establish USB clock continuity.
//!
//! ESP-IDF v5.4.2 references (https://github.com/espressif/esp-idf/tree/v5.4.2):
//! components/soc/esp32c3/include/soc/soc_caps.h has no
//! SOC_USB_SERIAL_JTAG_SUPPORT_LIGHT_SLEEP. components/esp_hw_support/
//! sleep_modes.c calls sleep_console.c pad disable/restore on such chips;
//! this avoids leakage, not endpoint loss. port/esp32c3/rtc_sleep.c retains
//! XTAL when requested but does not implement USB keepalive. components/hal/
//! esp32c3/include/hal/usb_serial_jtag_ll.h enables the bus via EN0 and
//! declares PHY_DEPENDS_ON_BBPLL. docs/en/api-guides/usb-serial-jtag-console.rst,
//! "Light-sleep", documents gated APB/PHY clocks and possible failure to
//! reconnect. CONFIG_USJ_NO_AUTO_LS_ON_CONNECTION prevents automatic sleep
//! while connected; it does not preserve USB during manual sleep.
const microzig = @import("microzig");
const compatibility = @import("compatibility.zig");
const host_test = @import("builtin").is_test;
const rom = if (host_test) microzig.testing_rom else @import("rom.zig");
const RTC = microzig.chip.peripherals.RTC_CNTL;
const SYSTEM = microzig.chip.peripherals.SYSTEM;
const GPIO = microzig.chip.peripherals.GPIO;
const sleep_gpio = @import("sleep_c3_gpio.zig");
const rsa_owner = &@import("rsa/owner.zig").owner;
pub const usb_serial_jtag = @import("usb_serial_jtag.zig");
const USB = microzig.chip.peripherals.USB_DEVICE;

comptime {
    compatibility.require_esp32_c3("light sleep");
}

pub const GPIO_Wake = struct {
    pin: u5,
    level: u1,
};

/// Diagnostic milestones, emitted before the next potentially blocking operation.
pub const Step = enum(u8) {
    saved = 0x80,
    usb = 0x81,
    power = 0x82,
    clocks = 0x83,
    bias = 0x84,
    cpu_clock = 0x85,
    gpio = 0x86,
    timer = 0x87,
    request = 0x88,
    woke = 0x89,
    restored = 0x8a,
    read_dig_bias = 0x8b,
    write_rtc_bias = 0x8c,
    write_dig_bias = 0x8d,
    restore_dig_bias = 0x8e,
    restore_rtc_bias = 0x8f,
    restore_cpu_clock = 0x90,
    restore_power = 0x91,
    restore_usb = 0x92,
};

pub const USB_Policy = @import("sleep_usb_policy.zig").Policy;

pub const Config = struct {
    usb_policy: USB_Policy = .refuse,
    /// Bus reset wait and caller-owned attachment history for
    /// .detach_and_wait_for_host; pass the same .attachment to every sleep.
    usb_reattach: usb_serial_jtag.ReattachOptions = .{},
    /// Optional diagnostic trace with interrupts masked. Keep it bounded; no
    /// logging or waits on sleep-affected peripherals. GPIO beacons may use
    /// SYSTIMER unit 0, which must keep counting while the CPU runs.
    trace: ?*const fn (Step) void = null,
    /// Captured before acknowledging a wake/reject, including on Rejected or
    /// Timeout. Zero on errors detected before requesting sleep.
    diagnostics: ?*Diagnostics = null,

    /// Relative RTC_SLOW_CLK ticks, 1 .. 2^47-1. Calibrate the slow clock
    /// against an independent clock when a wall-clock duration is required.
    timer_ticks: ?u48 = null,
    /// Configure the pad's input, pull and SLP_SEL before calling. No edge is
    /// required: a level already asserted can wake the chip (§5.10.1, §9.4.3).
    /// The wake pin uses a shared level trigger during the call. GPIO edges on
    /// that pin are not recorded while the sleep trigger is installed.
    gpio: ?GPIO_Wake = null,

    fn mark(self: Config, step: Step) void {
        if (self.trace) |trace| trace(step);
    }
};

/// Multiple enabled sources can assert together; preserve both cause bits.
pub const WakeCause = struct {
    timer: bool,
    gpio: bool,
    raw: u17,
};

pub const Diagnostics = struct {
    wake: u17 = 0,
    reject: u18 = 0,
    interrupt_raw: u32 = 0,
    /// On return, true for a fresh bus reset, false on reset-wait timeout,
    /// and null when no reset wait ran. Also populated on a returning error.
    usb_bus_reset: ?bool = null,
};

pub const Error = error{
    InvalidTimer,
    TimerExpired,
    InvalidPin,
    NoWakeSource,
    UnsupportedClock,
    /// USB pads are enabled and policy or logger ownership prevents detaching.
    UsbSerialJtagActive,
    Rejected,
    Timeout,
    /// Another task is in `hal.rsa`.
    Busy,
};

/// Latch the free-running 48-bit RTC timer (§9.3.3, registers 9.4–9.6).
/// Interrupt exclusion prevents another caller from replacing the snapshot.
pub fn rtc_ticks() u48 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    RTC.TIME_UPDATE.modify(.{ .RTC_TIME_UPDATE = 1 });
    // Allow the APB-to-RTC register bridge to transfer the sample before reading.
    // RTC registers use RTC_FAST_CLK, not the much slower RTC_SLOW_CLK (§9.3.2).
    rom.delay_us(10);
    return (@as(u48, RTC.TIME_HIGH0.read().RTC_TIMER_VALUE0_HIGH) << 32) |
        RTC.TIME_LOW0.read().RTC_TIMER_VALUE0_LOW;
}

noinline fn request_sleep(disconnected: *usb_serial_jtag.Disconnect) linksection(".ram_text") void {
    var state = RTC.STATE0.read();
    state.RTC_SLP_REJECT_CAUSE_CLR = 1;
    state.SLEEP_EN = 1;
    disconnected.drop_pads();
    RTC.STATE0.write(state);
}

/// Enter light sleep and resume here. GPIO-only sleep deliberately has no sleep
/// deadline; supply a timer as well when a fallback wakeup is needed. Timeout
/// bounds active polling if the FSM fails to stall the CPU, not time asleep.
/// Consumes the RTC sleep timer and sleep/wakeup flags; do not share them with
/// another sleep manager. TimerExpired means the deadline was too close to enter.
/// Serialize sleep against USB users and shutdown. Quiesce direct and
/// call-driven TX through return. An enabled port that the logger cannot
/// detach, including a service raw TX grant, returns UsbSerialJtagActive.
pub fn enter_light_sleep(config: Config) Error!WakeCause {
    return enter_light_sleep_with_diagnostics(config, config.diagnostics);
}

/// Serialize sleep against USB users and shutdown. Quiesce direct and
/// call-driven TX through return. An enabled port that the logger cannot
/// detach, including a service raw TX grant, returns UsbSerialJtagActive.
pub fn enter_light_sleep_with_diagnostics(config: Config, diagnostic_output: anytype) Error!WakeCause {
    if (diagnostic_output) |diagnostics| diagnostics.* = .{};
    if (config.timer_ticks) |ticks| {
        if (ticks == 0 or ticks >= (@as(u48, 1) << 47)) return error.InvalidTimer;
    }
    if (config.gpio) |gpio| {
        if (gpio.pin >= 22) return error.InvalidPin;
    }
    if (config.timer_ticks == null and config.gpio == null) return error.NoWakeSource;

    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    // Sleep stops the engine's clock, and RSA calculates with interrupts enabled.
    if (rsa_owner.is_owned()) return error.Busy;
    const usb_state = try usb_serial_jtag.Disconnect.admit_sleep(config.usb_policy);

    const sysclk = SYSTEM.SYSCLK_CONF.read();
    if (sysclk.SOC_CLK_SEL > 1) return error.UnsupportedClock;
    const rom_cpu_ticks_per_us = rom.functions.ets_get_cpu_frequency();
    // This chip has no radio refusal in Disconnect.begin.
    var disconnected = usb_serial_jtag.Disconnect.begin_admitted(usb_state, config.usb_reattach, config.usb_policy == .detach_and_wait_for_host) catch unreachable;
    // Registered before clock/power restoration defers: reconnect runs last,
    // while the critical section still excludes the logger and USB ISR.
    defer {
        if (!host_test) config.mark(.restore_usb);
        const reset_seen = disconnected.finish(true);
        if (diagnostic_output) |diagnostics| diagnostics.usb_bus_reset = reset_seen;
    }
    const options = RTC.OPTIONS0.read();
    const power = RTC.DIG_PWC.read();
    const timer1 = RTC.TIMER1.read();
    const reject = RTC.SLP_REJECT_CONF.read();
    const wake = RTC.WAKEUP_STATE.read();
    const clock = RTC.CLK_CONF.read();
    const regulator = RTC.RTC_CNTL.read();
    const bias = RTC.BIAS_CONF.read();
    const sdio = RTC.SDIO_CONF.read();
    config.mark(.saved);
    defer config.mark(.restored);
    config.mark(.usb);
    defer RTC.SDIO_CONF.write(sdio);
    defer RTC.BIAS_CONF.write(bias);
    defer RTC.RTC_CNTL.write(regulator);
    defer RTC.CLK_CONF.write(clock);
    defer RTC.WAKEUP_STATE.write(wake);
    defer RTC.SLP_REJECT_CONF.write(reject);
    defer RTC.TIMER1.write(timer1);
    defer {
        config.mark(.restore_power);
        RTC.DIG_PWC.write(power);
    }
    defer RTC.OPTIONS0.write(options);
    defer {
        config.mark(.restore_cpu_clock);
        SYSTEM.SYSCLK_CONF.write(sysclk);
        rom.functions.ets_update_cpu_frequency(rom_cpu_ticks_per_us);
    }

    // §9.4.2/Table 9.4-1 and §9.5: retain CPU context without retention DMA.
    config.mark(.power);
    RTC.DIG_PWC.modify(.{
        .DG_WRAP_PD_EN = 0,
        .CPU_TOP_PD_EN = 0,
        .DG_PERI_PD_EN = 0,
        .DG_WRAP_FORCE_PD = 0,
        .CPU_TOP_FORCE_PD = 0,
        .DG_PERI_FORCE_PD = 0,
        .DG_WRAP_FORCE_PU = 1,
        .CPU_TOP_FORCE_PU = 1,
        .DG_PERI_FORCE_PU = 1,
        .LSLP_MEM_FORCE_PD = 0,
        .LSLP_MEM_FORCE_PU = 1,
        .RTC_FASTMEM_FORCE_LPD = 0,
        .RTC_FASTMEM_FORCE_LPU = 1,
    });
    // §9.3.4 and registers 9.25, 9.27, 9.29. Retention is needed for the
    // flashless image's IRAM instructions and DRAM stack/data, not just cache.
    // ESP-IDF esp32c3/rtc_sleep.c, rtc_sleep_init, explicitly sets these too.
    config.mark(.clocks);
    RTC.RTC_CNTL.modify(.{ .REGULATOR_FORCE_PD = 0, .REGULATOR_FORCE_PU = 1 });
    RTC.CLK_CONF.modify(.{
        .XTAL_GLOBAL_FORCE_GATING = 0,
        .XTAL_GLOBAL_FORCE_NOGATING = 1,
        .XTAL_FORCE_NOGATING = 1,
        .CK8M_FORCE_PD = 0,
        .CK8M_FORCE_PU = 1,
        .CK8M_FORCE_NOGATING = 1,
    });
    RTC.SDIO_CONF.modify(.{ .SDIO_REG_PD_EN = 0 });
    // Keeping XTAL alive requires the full-voltage sleep configuration, not
    // ROM's reset defaults. The analog fields are not described in the TRM:
    // ESP-IDF esp32c3 rtc_sleep_get_default_config(!RTC_SLEEP_PD_XTAL),
    // rtc_sleep_init and soc/regi2c_dig_reg.h define these as 1.10 V (code 23).
    config.mark(.bias);
    const rtc_sleep_bias = rom.regi2c_read_mask(0x6d, 0, 5, 4, 0);
    config.mark(.read_dig_bias);
    const dig_sleep_bias = rom.regi2c_read_mask(0x6d, 0, 7, 4, 0);
    config.mark(.write_rtc_bias);
    rom.regi2c_write_mask(0x6d, 0, 5, 4, 0, 23);
    config.mark(.write_dig_bias);
    rom.regi2c_write_mask(0x6d, 0, 7, 4, 0, 23);
    defer {
        config.mark(.restore_rtc_bias);
        rom.regi2c_write_mask(0x6d, 0, 5, 4, 0, rtc_sleep_bias);
    }
    defer {
        config.mark(.restore_dig_bias);
        rom.regi2c_write_mask(0x6d, 0, 7, 4, 0, dig_sleep_bias);
    }
    RTC.BIAS_CONF.modify(.{
        .DBG_ATTEN_DEEP_SLP = 0,
        .BIAS_SLEEP_DEEP_SLP = 0,
        .PD_CUR_DEEP_SLP = 0,
        .DG_VDD_DRV_B_SLP_EN = 1,
        .DG_VDD_DRV_B_SLP = 254,
    });
    // §9.3/Fig.9.3-1, register 9.1: leave clock sources powered. Execute on
    // XTAL during the transition and restore the exact previous source/divider.
    config.mark(.cpu_clock);
    RTC.OPTIONS0.modify(.{
        .XTL_FORCE_PD = 0,
        .XTL_FORCE_PU = 1,
        .BBPLL_FORCE_PD = 0,
        .BBPLL_FORCE_PU = 1,
    });
    SYSTEM.SYSCLK_CONF.modify(.{ .PRE_DIV_CNT = 0 });
    SYSTEM.SYSCLK_CONF.modify(.{ .SOC_CLK_SEL = 0 });
    rom.functions.ets_update_cpu_frequency(40);
    RTC.TIMER1.modify(.{ .CPU_STALL_EN = 1 });
    // An already-held GPIO level must wake rather than reject (§9.4.4).
    RTC.SLP_REJECT_CONF.write(.{});

    // Own all GPIO wake enables during this call so an old pin cannot wake us.
    config.mark(.gpio);
    var pins: [22]sleep_gpio.PinConfig = undefined;
    const wake_pin = if (config.gpio) |gpio| gpio.pin else null;
    for (&pins, 0..) |*saved, index| {
        saved.* = GPIO.PIN[index].read();
        var disabled = if (wake_pin == @as(u5, @intCast(index))) sleep_gpio.without_interrupt(saved.*) else saved.*;
        disabled.PIN_WAKEUP_ENABLE = 0;
        GPIO.PIN[index].write(disabled);
    }
    defer for (pins, 0..) |saved, index| {
        GPIO.PIN[index].write(saved);
    };
    var pending: u26 = 0;
    if (config.gpio) |gpio| {
        pending = sleep_gpio.pending_after_mask();
        // The GPIO block shares the wake and interrupt trigger type. Arm
        // level wake with CPU and NMI delivery still disabled (TRM reg 5.14).
        GPIO.PIN[gpio.pin].modify(.{
            .PIN_INT_TYPE = @as(u3, if (gpio.level == 1) 5 else 4),
            .PIN_WAKEUP_ENABLE = 1,
        });
    }
    defer if (wake_pin) |pin| {
        var disabled = sleep_gpio.without_interrupt(pins[pin]);
        disabled.PIN_WAKEUP_ENABLE = 0;
        GPIO.PIN[pin].write(disabled);
        sleep_gpio.clear_new_pending(@as(u26, 1) << pin, pending);
    };

    // §9.4.3/Table 9.4-2: GPIO=0x4, RTC timer=0x8.
    config.mark(.timer);
    RTC.WAKEUP_STATE.write(.{ .RTC_WAKEUP_ENA = @as(u17, if (config.gpio != null) 4 else 0) |
        @as(u17, if (config.timer_ticks != null) 8 else 0) });
    // The write-only alarm strobe cannot cancel the comparator. Replace
    // the owned compare, as deep sleep does, before acknowledging MAIN_TIMER.
    defer if (config.timer_ticks != null) {
        RTC.WAKEUP_STATE.write(.{});
        const parked = rtc_ticks() +% @import("sleep_c3_plan.zig").half_range;
        RTC.SLP_TIMER0.write(.{ .SLP_VAL_LO = @truncate(parked) });
        RTC.SLP_TIMER1.write(.{ .SLP_VAL_HI = @truncate(parked >> 32) });
        RTC.SLP_TIMER1.write(.{
            .SLP_VAL_HI = @truncate(parked >> 32),
            .RTC_MAIN_TIMER_ALARM_EN = 1,
        });
        if (host_test) microzig.fence() else asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
        RTC.INT_CLR_RTC.write(.{ .RTC_MAIN_TIMER_INT_CLR = 1 });
    };
    var timer_target: u48 = 0;
    if (config.timer_ticks) |ticks| {
        const target = rtc_ticks() +% ticks;
        timer_target = target;
        RTC.SLP_TIMER0.write(.{ .SLP_VAL_LO = @truncate(target) });
        RTC.SLP_TIMER1.write(.{ .SLP_VAL_HI = @truncate(target >> 32) });
        // TRM v1.4 §9.8 regs 9.3, 9.14, 9.17: the main timer event
        // (bit 10) is distinct from the sleep-wakeup event (bit 0).
        // Acknowledging only sleep-wakeup leaves the previous alarm latched,
        // so subsequent sleeps can wake immediately. Match ESP-IDF's
        // rtc_timer_ll_set_wakeup_time: target, clear MAIN_TIMER, then arm.
        // ALARM_EN is a WO command, not a readable enable to save/restore;
        // writing a zero target on return does not acknowledge the event.
        RTC.INT_CLR_RTC.write(.{ .RTC_MAIN_TIMER_INT_CLR = 1 });
        RTC.SLP_TIMER1.write(.{
            .SLP_VAL_HI = @truncate(target >> 32),
            .RTC_MAIN_TIMER_ALARM_EN = 1,
        });
        // Do not enter with a deadline already passed: the one-shot alarm may
        // have fired before the sleep request and cannot provide a future wake.
        const remaining = target -% rtc_ticks();
        if (remaining < 4 or remaining >= (@as(u48, 1) << 47)) return error.TimerExpired;
    }

    // Registers 9.7 and 9.17: clear only the owned W1C flags, then request
    // sleep. No WFI: the RTC FSM itself stalls and releases the CPU.
    RTC.INT_CLR_RTC.write(.{ .SLP_WAKEUP_INT_CLR = 1, .SLP_REJECT_INT_CLR = 1 });
    defer RTC.INT_CLR_RTC.write(.{ .SLP_WAKEUP_INT_CLR = 1, .SLP_REJECT_INT_CLR = 1 });
    config.mark(.request);
    // The request trace callback can use up the lead. Refuse here, before
    // the pads drop, instead of requesting an expired sleep.
    if (config.timer_ticks != null) {
        const remaining = timer_target -% rtc_ticks();
        if (remaining < 4 or remaining >= (@as(u48, 1) << 47)) return error.TimerExpired;
    }
    request_sleep(&disconnected);
    defer RTC.STATE0.modify(.{ .SLEEP_EN = 0 });
    // Runs before the interrupt-clear defer, preserving evidence on all
    // requested-sleep paths. Cause registers are RO (§9.8 regs 9.54, 9.56).
    defer if (diagnostic_output) |diagnostics| {
        diagnostics.* = .{
            .wake = RTC.SLP_WAKEUP_CAUSE.read().WAKEUP_CAUSE,
            .reject = RTC.SLP_REJECT_CAUSE.read().REJECT_CAUSE,
            .interrupt_raw = @bitCast(RTC.INT_RAW_RTC.read()),
        };
    };
    for (0..1_000_000) |_| {
        const status = RTC.INT_RAW_RTC.read();
        if (status.SLP_REJECT_INT_RAW == 1) return error.Rejected;
        if (status.SLP_WAKEUP_INT_RAW == 1) {
            config.mark(.woke);
            const cause = RTC.SLP_WAKEUP_CAUSE.read().WAKEUP_CAUSE;
            return .{ .timer = cause & 8 != 0, .gpio = cause & 4 != 0, .raw = cause };
        }
    }
    return error.Timeout;
}

test "C3 light sleep leaves no interrupt from an already high wake pin" {
    const expect = @import("std").testing;
    const bit = 1 << 4;
    const trigger: @TypeOf(GPIO.PIN[0].read()) = .{ .PIN_INT_TYPE = 1, .PIN_INT_ENA = 1 };
    for ([_]enum { timer_expired, rejected, woken }{ .timer_expired, .rejected, .woken }) |outcome| {
        microzig.reset();
        const rom_ticks_per_us = 41;
        microzig.rom_cpu_ticks_per_us = rom_ticks_per_us;
        microzig.seed(&GPIO.IN, bit);
        microzig.seed(&GPIO.PIN[4], @as(u32, @bitCast(trigger)));
        microzig.sleep_status = if (outcome == .rejected) 2 else 1;
        const result = enter_light_sleep(.{
            .timer_ticks = if (outcome == .timer_expired) 1 else null,
            .gpio = .{ .pin = 4, .level = 1 },
        });
        switch (outcome) {
            .timer_expired => try expect.expectError(error.TimerExpired, result),
            .rejected => try expect.expectError(error.Rejected, result),
            .woken => _ = try result,
        }
        try expect.expectEqual(@as(u32, rom_ticks_per_us), microzig.rom_cpu_ticks_per_us);
        try expect.expectEqual(@as(u32, 0), microzig.peek(&GPIO.STATUS));
        try expect.expectEqual(@as(u32, @bitCast(trigger)), microzig.peek(&GPIO.PIN[4]));

        const masked = try microzig.next(0, &GPIO.PIN[4], true);
        const snapshot = try microzig.next(masked + 1, &GPIO.STATUS, false);
        const armed = try microzig.next(snapshot + 1, &GPIO.PIN[4], true);
        const config: @TypeOf(trigger) = @bitCast(microzig.log[armed].value);
        try expect.expectEqual(@as(u3, 5), config.PIN_INT_TYPE);
        try expect.expectEqual(@as(u1, 1), config.PIN_WAKEUP_ENABLE);
        try expect.expectEqual(@as(u5, 0), config.PIN_INT_ENA);
        const disarmed = try microzig.next(armed + 1, &GPIO.PIN[4], true);
        const cleared = try microzig.next(disarmed + 1, &GPIO.STATUS_W1TC, true);
        _ = try microzig.next(cleared + 1, &GPIO.PIN[4], true);
    }
}

test "C3 light sleep preserves an edge just before masking" {
    const expect = @import("std").testing;
    const bit = 1 << 4;
    const sibling = 1 << 5;
    const trigger: @TypeOf(GPIO.PIN[0].read()) = .{ .PIN_INT_TYPE = 1, .PIN_INT_ENA = 1 };
    microzig.reset();
    microzig.seed(&GPIO.STATUS, sibling);
    microzig.seed(&GPIO.IN, bit);
    microzig.seed(&GPIO.PIN[4], @as(u32, @bitCast(trigger)));
    microzig.rising_edge_before_pin_write = 4;

    try expect.expectError(error.TimerExpired, enter_light_sleep(.{
        .timer_ticks = 1,
        .gpio = .{ .pin = 4, .level = 1 },
    }));
    try expect.expectEqual(@as(u32, bit | sibling), microzig.peek(&GPIO.STATUS));
    try expect.expectEqual(@as(usize, 0), microzig.writes(&GPIO.STATUS_W1TC));
}

test "C3 light sleep refuses a timer that expires in the request trace, before the pads drop" {
    const expect = @import("std").testing;
    microzig.reset();
    microzig.seed(&USB.CONF0, @bitCast(@as(@TypeOf(USB.CONF0.read()), .{ .USB_PAD_ENABLE = 1 })));
    usb_serial_jtag.test_record_sleep(false);
    const Late = struct {
        fn step(at: Step) void {
            if (at == .request) microzig.ticks +%= 1 << 20;
        }
    };
    try expect.expectError(error.TimerExpired, enter_light_sleep(.{
        .usb_policy = .detach,
        .timer_ticks = 32,
        .trace = Late.step,
    }));
    try expect.expectEqual(@as(usize, 0), microzig.writes(&RTC.STATE0));
    try expect.expectEqual(1, USB.CONF0.read().USB_PAD_ENABLE);
}

test "C3 GPIO wake retires its timer fallback before USB recovery" {
    const expect = @import("std").testing;
    microzig.reset();
    microzig.sleep_status = 1;
    microzig.seed(&RTC.SLP_WAKEUP_CAUSE, @bitCast(@as(@TypeOf(RTC.SLP_WAKEUP_CAUSE.read()), .{ .WAKEUP_CAUSE = 4 })));
    microzig.seed(&USB.CONF0, @bitCast(@as(@TypeOf(USB.CONF0.read()), .{ .USB_PAD_ENABLE = 1 })));
    usb_serial_jtag.test_record_sleep(false);
    const wake = try enter_light_sleep(.{
        .usb_policy = .detach,
        .timer_ticks = 32,
        .gpio = .{ .pin = 4, .level = 1 },
    });
    try expect.expect(wake.gpio);
    const strobe = try microzig.next(0, &RTC.STATE0, true);
    const retired = try microzig.next(strobe + 1, &RTC.SLP_TIMER0, true);
    var cleared = false;
    for (microzig.log[retired + 1 .. microzig.len]) |access| {
        if (access.address == @intFromPtr(&RTC.INT_CLR_RTC) and access.write and access.value & (1 << 10) != 0)
            cleared = true;
        if (access.address == microzig.delay_address and access.value == 10_000) {
            try expect.expect(cleared);
            try expect.expectEqual(0, microzig.peek(&RTC.INT_RAW_RTC) & (1 << 10));
            return;
        }
    }
    return error.MissingDetachHold;
}
