//! GPIO10 and GPIO11 are driven on chip. GPIO7 is the unbonded negative
//! control (H2 datasheet v1.3 Table 2-1). Run behind the ESP-IDF loader.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const sleep = hal.sleep;
const usj = hal.usb_serial_jtag;
const console = @import("sleep_h2_console.zig");
const p = microzig.chip.peripherals;
const aon = p.LP_AON;
const Periods = @TypeOf(hal.clocks.calibrate_lp() catch unreachable);
const manual = @import("sleep_test_options").stage == 5;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = usj.logger.log, .log_level = .info });
pub const microzig_options: microzig.Options = .{ .hal = .{ .release_ext1_holds_at_startup = !manual } };

comptime {
    _ = microzig.export_startup();
}

const test_name = if (manual) "sleep_h2_wake_manual" else "sleep_h2_wake";
const pin = 10;
const foreign_pin = 11;
const pin_bit = @as(u32, 1) << pin;
const foreign_bit = @as(u32, 1) << foreign_pin;
const channel_bit = @as(u8, 1) << (pin - 7);
const gate = &p.LP_PERI.CLK_EN;

const Phase = enum(u32) { gpio_cpu = 1, ext1_selector, ext1_hold, ext1_deep };
const marker: *volatile [4]u32 = @ptrFromInt(0x5000_00b0);
const signature: u32 = 0x4832_5900;
var pre_ext: @TypeOf(aon.EXT_WAKEUP_CNTL.read()) = undefined;
var pre_holds: u32 = 0;
var pre_wake: u32 = 0;
var pre_tick: u48 = 0;
var pre_alarm: bool = false;
// LP SRAM outside the image load segments (H2 TRM v1.2 §§4.3, 11.6).
const before_deep_wake: *volatile u32 = @ptrFromInt(0x5000_00e8);

pub fn init() void {
    pre_ext = aon.EXT_WAKEUP_CNTL.read();
    pre_holds = aon.GPIO_HOLD0.read().GPIO_HOLD0;
    pre_wake = p.PMU.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE;
    pre_tick = sleep.rtc_ticks();
    pre_alarm = p.LP_TIMER.INT_RAW.read().SOC_WAKEUP_INT_RAW != 0;
    hal.init();
}

fn report(ok: bool) noreturn {
    while (true) {
        std.log.info("SELFTEST {s} DONE pass={d} fail={d}", .{ test_name, @intFromBool(ok), @intFromBool(!ok) });
        hal.rom.delay_us(3_000_000);
    }
}

pub fn main() void {
    run() catch |err| {
        std.log.err("SELFTEST {s} {s}", .{ test_name, @errorName(err) });
        report(false);
    };
    report(true);
}

fn run() !void {
    const phase = if (marker[0] == signature and marker[1] == ~signature)
        std.enums.fromInt(Phase, marker[2])
    else
        null;
    const evidence = marker[3];
    marker[0] = 0;
    marker[1] = 0;
    const boot = sleep.wake_cause();
    hal.rom.delay_us(1_500_000);
    var attachment: usj.Attachment = .{};
    _ = usj.wait_for_host(.from_ms(500), &attachment);

    if (phase) |returned| {
        if (returned != .ext1_deep) _ = usj.reconnect(.{ .attachment = &attachment }) catch |err| switch (err) {};
        try console.check_usb();
        std.log.info("SELFTEST {s} phase={s} reset=0x{x} wake=0x{x} pre_ext=0x{x} pre_holds=0x{x} early_gpio=0x{x} late_gpio=0x{x}", .{
            test_name,                 @tagName(returned), @backingInt(boot.reset), boot.wake.raw,
            pre_ext.EXT_WAKEUP_STATUS, pre_holds,          boot.early_gpio,         boot.late_gpio,
        });
        if (returned == .ext1_deep) {
            const elapsed = @as(u32, @truncate(pre_tick)) -% evidence;
            std.log.info("SELFTEST {s} deep before=0x{x} alarm={} elapsed={d}", .{
                test_name, before_deep_wake.*, pre_alarm, elapsed,
            });
            if (manual) {
                const post = aon.EXT_WAKEUP_CNTL.read();
                if (post.EXT_WAKEUP_SEL != pre_ext.EXT_WAKEUP_SEL or post.EXT_WAKEUP_STATUS != pre_ext.EXT_WAKEUP_STATUS or
                    aon.GPIO_HOLD0.read().GPIO_HOLD0 != pre_holds)
                    return error.ManualExt1Changed;
                aon.EXT_WAKEUP_CNTL.modify(.{ .EXT_WAKEUP_SEL = post.EXT_WAKEUP_SEL & ~channel_bit, .EXT_WAKEUP_STATUS_CLR = 0 });
                aon.GPIO_HOLD0.modify(.{ .GPIO_HOLD0 = pre_holds & ~pin_bit });
                aon.EXT_WAKEUP_CNTL.modify(.{ .EXT_WAKEUP_STATUS_CLR = 1 });
            } else try check_ext1_clean();
            if (boot.reset != .deep_sleep or !pin_cause(boot.wake.raw, before_deep_wake.*, true) or
                pre_wake != boot.wake.raw or pre_alarm or boot.early_ext1 != pre_ext.EXT_WAKEUP_STATUS or
                pre_ext.EXT_WAKEUP_STATUS != channel_bit or boot.wake.gpio_pins != pin_bit)
                return error.DeepExt1Cause;
            if (elapsed > 200_000) return error.DeepExt1Late;

            // A new request in this very boot proves the old latch cannot
            // block another caller. The host acknowledges and arms anew.
            console.wait_for_arm();
            const periods = try hal.clocks.calibrate_lp();
            try light_pin(periods, &attachment, true, 0, 1);
            return;
        }
        if (boot.reset != .cpu_software or boot.wake.raw != 0) return error.CpuResetCause;
        switch (returned) {
            .gpio_cpu => {
                try check_gpio_clean(boot.early_gpio, boot.late_gpio);
                p.GPIO.STATUS_W1TC.write(.{ .STATUS_W1TC = foreign_bit });
                try warm_ext1(.ext1_selector);
            },
            .ext1_selector, .ext1_hold => {
                if (pre_ext.EXT_WAKEUP_SEL != channel_bit or pre_holds & foreign_bit == 0 or
                    (pre_holds & pin_bit != 0) != (returned == .ext1_hold))
                    return error.WarmExt1Evidence;
                try check_ext1_clean();
                if (returned == .ext1_selector) try warm_ext1(.ext1_hold);
                try deep_ext1(try hal.clocks.calibrate_lp(), &attachment);
            },
            .ext1_deep => unreachable,
        }
        return error.ResetReturned;
    }

    console.wait_for_arm();
    std.log.info("SELFTEST {s} initial reset=0x{x} wake=0x{x} ext=0x{x} holds=0x{x} alarm={}", .{
        test_name, @backingInt(boot.reset), pre_wake, @as(u32, @bitCast(pre_ext)), pre_holds, pre_alarm,
    });
    const periods = try hal.clocks.calibrate_lp();
    aon.GPIO_HOLD0.modify(.{ .GPIO_HOLD0 = aon.GPIO_HOLD0.read().GPIO_HOLD0 | foreign_bit });
    if (manual) return deep_ext1(periods, &attachment);

    try invalid_pads();
    try light_pin(periods, &attachment, false, 1, 1);
    try light_pin(periods, &attachment, true, 1, 0);
    try light_pin(periods, &attachment, true, 0, 1);

    flush_logs();
    try drive(1);
    p.GPIO.STATUS_W1TS.write(.{ .STATUS_W1TS = foreign_bit });
    if (sleep.enter_light_sleep(.{
        .timer_ticks = Periods.cycles(periods.slow, 500_000),
        .digital_gpio = .{ .pin = pin, .level = 1 },
        .bench = .{ .before_request = &gpio_cpu_reset },
    }) != error.Cancelled) return error.CpuResetReturned;
    return error.CpuResetWitness;
}

fn drive(level: u1) !void {
    const pad = hal.gpio.num(pin);
    pad.put(level);
    pad.apply(.{ .input_enable = true, .output_enable = true });
    if (pad.read() != level) return error.PadLoopback;
}

fn invalid_pads() !void {
    try drive(1);
    const saved_gate = gate.read().LP_IO_CK_EN;
    const cfg: sleep.Config = .{ .gpio = .{ .pin = pin, .level = 1 } };
    const before = p.PMU.HP_SLEEP_HP_SYS_CNTL.raw;
    if (sleep.enter_light_sleep(.{ .gpio = .{ .pin = 7, .level = 1 } }) != error.InvalidPin)
        return error.AcceptedUnbonded;
    aon.GPIO_MUX.modify(.{ .SEL = aon.GPIO_MUX.read().SEL | channel_bit });
    if (sleep.enter_light_sleep(cfg) != error.InvalidPin) return error.AcceptedLpMux;
    aon.GPIO_MUX.modify(.{ .SEL = aon.GPIO_MUX.read().SEL & ~channel_bit });
    p.IO_MUX.GPIO10.modify(.{ .FUN_IE = 0 });
    if (sleep.enter_light_sleep(cfg) != error.InvalidPin) return error.AcceptedInputOff;
    p.IO_MUX.GPIO10.modify(.{ .FUN_IE = 1, .SLP_SEL = 1, .MCU_IE = 0, .MCU_OE = 1 });
    if (sleep.enter_light_sleep(cfg) != error.InvalidPin or sleep.enter_light_sleep(.{
        .digital_gpio = .{ .pin = pin, .level = 1 },
    }) != error.InvalidPin) return error.AcceptedSleepInputOff;
    if (gate.read().LP_IO_CK_EN != saved_gate or p.PMU.HP_SLEEP_HP_SYS_CNTL.raw != before)
        return error.ValidationWrotePmu;
    p.IO_MUX.GPIO10.modify(.{ .MCU_IE = 1, .SLP_SEL = 0 });
}

fn light_pin(periods: Periods, attachment: *usj.Attachment, ext: bool, level: u1, gate_state: u1) !void {
    try drive(level);
    p.IO_MUX.GPIO10.modify(.{ .SLP_SEL = 1, .MCU_IE = 1, .MCU_OE = 1 });
    defer p.IO_MUX.GPIO10.modify(.{ .SLP_SEL = 0 });
    gate.modify(.{ .LP_IO_CK_EN = gate_state });
    if (!ext) p.GPIO.STATUS_W1TS.write(.{ .STATUS_W1TS = foreign_bit });
    defer if (!ext) p.GPIO.STATUS_W1TC.write(.{ .STATUS_W1TC = foreign_bit });
    const source: sleep.GPIO_Wake = .{ .pin = pin, .level = level };
    var d: sleep.Diagnostics = .{};
    const fallback = Periods.cycles(periods.slow, 500_000);
    // Disconnect requires interrupts masked from begin() through finish().
    const usb_cs = microzig.interrupt.enter_critical_section();
    const usb = usj.Disconnect.begin(.{ .attachment = attachment }) catch |err| switch (err) {};
    const before = p.PMU.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE;
    const result = sleep.enter_light_sleep(.{
        .timer_ticks = fallback,
        .gpio = if (ext) source else null,
        .digital_gpio = if (ext) null else source,
        .bench = .{ .immediate_pin_wake = true, .before_request = if (ext) &ext1_ready else null },
        .diagnostics = &d,
    });
    _ = usb.finish();
    usb_cs.leave();
    try console.check_usb();
    const wake = try result;
    const elapsed = d.terminal_tick -% d.entry_tick;
    std.log.info("SELFTEST {s} ext1={} level={d} gate={d} wake=0x{x} pads=0x{x} raw_gpio=0x{x} ticks={d} before=0x{x}", .{
        test_name, ext, level, gate_state, wake.raw, wake.gpio_pins, d.raw_gpio, elapsed, before,
    });
    if (!pin_cause(wake.raw, before, ext) or wake.gpio_pins != pin_bit or elapsed >= fallback)
        return error.PinWake;
    if (gate.read().LP_IO_CK_EN != gate_state) return error.LpIoGate;
    if (ext) try check_ext1_clean() else try check_gpio_clean(d.raw_gpio, p.GPIO.STATUS.read().INTERRUPT);
}

fn pin_cause(raw: u32, before: u32, ext: bool) bool {
    // H2 TRM v1.2 Table 11.4-1 and register 11.32. Req-054 read EXT1,
    // GPIO and timer bits before the request. Check the newly reported
    // bits as well as the independent pad and elapsed-time evidence.
    const ext1_bit: u32 = 2;
    const gpio_bit: u32 = 4;
    const timer_bit: u32 = 16;
    const expected = if (ext) ext1_bit else gpio_bit;
    const retained = before & (ext1_bit | gpio_bit | timer_bit);
    // Req-029 also recorded GPIO alongside EXT1 with GPIO wake disabled.
    const allowed = expected | retained | if (ext) gpio_bit else 0;
    return raw & expected != 0 and raw & ~allowed == 0;
}

fn ext1_ready() bool {
    return gate.read().LP_IO_CK_EN != 0 and p.GPIO.PIN10.read().WAKEUP_ENABLE == 0;
}

fn check_gpio_clean(early: u32, late: u32) !void {
    const state = p.GPIO.PIN10.read();
    if (state.INT_TYPE != 0 or state.WAKEUP_ENABLE != 0 or state.INT_ENA != 0)
        return error.GpioDetector;
    if (early & (pin_bit | foreign_bit) != (pin_bit | foreign_bit) or late & (pin_bit | foreign_bit) != foreign_bit)
        return error.GpioPending;
}

fn check_ext1_clean() !void {
    const ext = aon.EXT_WAKEUP_CNTL.read();
    if (ext.EXT_WAKEUP_SEL != 0 or ext.EXT_WAKEUP_STATUS != 0 or
        aon.GPIO_HOLD0.read().GPIO_HOLD0 & (pin_bit | foreign_bit) != foreign_bit)
        return error.Ext1Cleanup;
}

fn mark(phase: Phase, evidence: u32) void {
    marker[2] = @backingInt(phase);
    marker[3] = evidence;
    marker[0] = signature;
    marker[1] = ~signature;
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

fn cpu_reset(phase: Phase) void {
    mark(phase, 0);
    // ESP32-H2 TRM v1.2 Table 7.1-1 and register 7.90.
    aon.CPUCORE0_CFG.modify(.{ .CPU_CORE0_SW_RESET = 1 });
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    for (0..1024) |_| asm volatile ("nop");
}

fn gpio_cpu_reset() bool {
    for (0..1024) |_| {
        if (p.GPIO.STATUS.read().INTERRUPT & (pin_bit | foreign_bit) == (pin_bit | foreign_bit)) {
            cpu_reset(.gpio_cpu);
            break;
        }
    }
    return false;
}

var reset_on: sleep.Ext1Checkpoint = .selector;

fn ext1_reset_hook(stage: sleep.Ext1Checkpoint) void {
    if (stage != reset_on) return;
    cpu_reset(if (stage == .selector) .ext1_selector else .ext1_hold);
}

fn cancel_if_returned() bool {
    return false;
}

fn flush_logs() void {
    usj.logger.flush(hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(150))) catch {
        // Keep the reset or sleep test bounded with no host reading.
    };
}

fn warm_ext1(phase: Phase) !void {
    try drive(1);
    reset_on = if (phase == .ext1_selector) .selector else .hold;
    flush_logs();
    _ = sleep.enter_light_sleep(.{
        .gpio = .{ .pin = pin, .level = 1 },
        .bench = .{ .ext1_checkpoint = &ext1_reset_hook, .before_request = &cancel_if_returned },
    }) catch |err| {
        if (err != error.Cancelled) return err;
        return error.CpuResetReturned;
    };
    return error.UnexpectedWake;
}

fn deep_ext1(periods: Periods, attachment: *usj.Attachment) !void {
    try drive(1);
    std.log.info("SELFTEST {s} DEEP EXT1", .{test_name});
    flush_logs();
    // Disconnect requires interrupts masked from begin() through finish().
    const usb_cs = microzig.interrupt.enter_critical_section();
    const usb = usj.Disconnect.begin(.{ .attachment = attachment }) catch |err| switch (err) {};
    before_deep_wake.* = p.PMU.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE;
    mark(.ext1_deep, @truncate(sleep.rtc_ticks()));
    const result = sleep.enter_deep_sleep(.{
        .timer_ticks = Periods.cycles(periods.slow, 2_000_000),
        .ext1 = .{ .pins = pin_bit, .levels = pin_bit },
        .bench = .{ .immediate_pin_wake = true, .before_request = &ext1_ready },
    });
    marker[0] = 0;
    marker[1] = 0;
    _ = usb.finish();
    usb_cs.leave();
    try console.check_usb();
    std.log.info("SELFTEST {s} deep returned ext=0x{x} holds=0x{x} gpio10=0x{x} lp_timer_ena=0x{x} lp_timer_route=0x{x}", .{
        test_name,              aon.EXT_WAKEUP_CNTL.raw,                     aon.GPIO_HOLD0.raw, p.GPIO.PIN10.raw,
        p.LP_TIMER.INT_ENA.raw, p.INTERRUPT_CORE0.LP_RTC_TIMER_INTR_MAP.raw,
    });
    return result catch |err| err;
}
