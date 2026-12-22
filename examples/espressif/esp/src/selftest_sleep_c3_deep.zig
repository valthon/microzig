//! Build one selftest_sleep_c3_deep_<case> image. See docs/design/esp32c3-sleep.md
//! for the stimulus and flash-boot qualification for each case.
const std = @import("std");
const microzig = @import("microzig");
const host_test = @import("builtin").is_test;
const hal = if (host_test) microzig.bench_hal else microzig.hal;
const sleep = hal.sleep;
const usj = hal.usb_serial_jtag;
const p = microzig.chip.peripherals;
const rtc = p.RTC_CNTL;

pub const panic = if (host_test) std.debug.FullPanic(std.debug.defaultPanic) else microzig.panic;
pub const std_options: std.Options = if (host_test) .{} else microzig.std_options(.{});
comptime {
    if (!host_test) microzig.export_startup();
}

const verdict_rules = @import("sleep_c3_bench_verdict.zig");
const Case = verdict_rules.Case;
const stage = if (host_test) @backingInt(Case.retain) else @import("sleep_test_options").stage;
const pad_probe = stage == 12;
const selected: Case = if (pad_probe) undefined else @fromBackingInt(@intCast(stage));
const gpio4 = 1 << 4;
const gpio3 = 1 << 3;
const canary = verdict_rules.canary;
const journal_tag: u32 = 0x4333_4a55;

const Journal = struct {
    tag: u32,
    token: u32,
    checksum: u32,
    case_id: u8,
    mode: u8,
    expected_mask: u6,
    requested: ?u48,
    canary_value: u32,
    counter: u32,
    diagnostics: sleep.Diagnostics,

    fn check(self: Journal) u32 {
        const ticks = self.requested orelse 0;
        return journal_tag ^ self.token ^ self.case_id ^ (@as(u32, self.mode) << 16) ^ self.expected_mask ^ self.canary_value ^ self.counter ^
            @as(u32, @truncate(ticks)) ^ @as(u32, @truncate(ticks >> 32));
    }
};

const Result = verdict_rules.Result;

var journal: Journal align(16) linksection(sleep.retained_section()) = undefined;
var request_pending: sleep.Bench.Breadcrumb align(4) linksection(sleep.retained_section()) = undefined;
var app_counter: [3]u32 align(4) linksection(sleep.retained_section()) = undefined;
var bss_sentinel: u32 = 0;
var failure_buffer: [320]u8 = undefined;
var change_buffer: [160]u8 = undefined;

inline fn bits(value: anytype) u32 {
    return @bitCast(value);
}

fn fence() void {
    if (!host_test) asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

fn sample_hz() u48 {
    const start = sleep.rtc_ticks();
    hal.time.sleep_ms(100);
    return (sleep.rtc_ticks() -% start) * 10;
}

fn arm_watchdog(ticks: u32) bool {
    // TRM v1.4 §§9.8, 12.2.2 and IDF v6.1.1 rwdt_ll.h:92–128.
    const shift = @as(u3, p.EFUSE.RD_REPEAT_DATA1.read().WDT_DELAY_SEL) + 1;
    const hold = (ticks >> shift) + @intFromBool(ticks & ((@as(u32, 1) << shift) - 1) != 0);
    const off: hal.wdt.RtcStage = .{ .action = .off, .timeout = 0 };
    // Set pause before enabling a fresh deadline.
    rtc.WDTWPROTECT.write_raw(0x50d83aa1);
    rtc.WDTCONFIG0.modify(.{ .WDT_PAUSE_IN_SLP = 0, .WDT_CHIP_RESET_EN = 0 });
    rtc.WDTWPROTECT.write_raw(0);
    hal.wdt.Rtc.configure(.{ .{ .action = .reset_system, .timeout = hold }, off, off, off });
    const status = rtc.WDTCONFIG0.read();
    return status.WDT_EN == 1 and status.WDT_FLASHBOOT_MOD_EN == 0 and status.WDT_PAUSE_IN_SLP == 0 and status.WDT_STG0 == 4 and
        status.WDT_STG1 == 0 and status.WDT_STG2 == 0 and status.WDT_STG3 == 0 and
        rtc.WDTCONFIG1.read().WDT_STG0_HOLD == hold;
}

const Console = struct {
    boot: sleep.BootCause,

    pub fn status(self: Console, case: Case) void {
        verdict_rules.send_status(self, case, @backingInt(self.boot.reset), self.boot.wake.raw, self.boot.wake.gpio_mask) catch return;
    }

    pub fn run(self: Console, command: verdict_rules.Command) ?[]const u8 {
        var diagnostics: sleep.Diagnostics = .{};
        const reason = attempt(command, self.boot, &diagnostics) orelse return null;
        const refusal = diagnostics.refusal orelse return reason;
        return std.fmt.bufPrint(&failure_buffer, "{s} check={s} levels=0x{x} gpio_status=0x{x} last_levels={?x} reject=0x{x} int_raw=0x{x}", .{
            reason,             @tagName(refusal.check),   refusal.levels, refusal.gpio_status, refusal.last_levels,
            diagnostics.reject, diagnostics.interrupt_raw,
        }) catch reason;
    }

    pub fn write(_: Console, line: []const u8) error{ Busy, Timeout }!void {
        try usj.logger.write_diagnostic(line, .from_ms(1000));
    }
};

fn timer_failure(entry: Journal, boot_tick: u48) ?[]const u8 {
    const requested = entry.requested orelse return "missing requested timer interval";
    const start = entry.diagnostics.timer_entry_ticks orelse return "missing timer entry snapshot";
    const compare = entry.diagnostics.timer_compare_readback orelse return "missing timer compare readback";
    if (compare != start +% requested) return "timer compare does not match requested target";
    const elapsed = boot_tick -% start;
    if (elapsed < requested or elapsed >= requested + 150_000) return "elapsed RTC ticks outside timer wake window";
    return null;
}

fn consume(boot: sleep.BootCause, boot_tick: u48) ?Result {
    const saved: *volatile Journal = &journal;
    const breadcrumb: *volatile sleep.Bench.Breadcrumb = &request_pending;
    const tag = saved.tag;
    const pending_tag = breadcrumb.tag;
    const pending_token = breadcrumb.token;
    saved.tag = 0;
    breadcrumb.tag = verdict_rules.absent_request;
    fence();
    if (boot.reset != .deep_sleep and boot.reset != .rtc_watchdog) return null;
    if (tag != journal_tag) return if (boot.reset == .deep_sleep)
        .{ .token = null, .failure = "missing deep-wake continuation tag" }
    else
        null;
    const entry = saved.*;
    if (entry.checksum != entry.check()) return .{ .token = null, .failure = "continuation checksum" };
    if (entry.case_id != @backingInt(selected) or !verdict_rules.valid_mode(selected, entry.mode))
        return .{ .token = null, .failure = "continuation case or mode" };
    if (entry.canary_value != canary) return .{ .token = null, .failure = "continuation canary" };

    return .{ .token = entry.token, .failure = wake_failure(boot, boot_tick, entry, pending_tag, pending_token) };
}

fn wake_failure(boot: sleep.BootCause, boot_tick: u48, entry: Journal, pending_tag: u32, pending_token: u32) ?[]const u8 {
    if (boot.reset == .rtc_watchdog) {
        if (selected != .recovery) return "unexpected RTC watchdog reset";
        if (!verdict_rules.matches_request(pending_tag, pending_token, entry.token)) return "recovery request breadcrumb";
        if (boot.wake.raw != 0) return "recovery wake cause is not empty";
    } else {
        if (!verdict_rules.permits_deep_wake(selected, entry.mode)) return "unexpected deep-sleep wake for case and mode";
        if (!verdict_rules.matches_wake(boot.wake.raw, boot.wake.gpio_mask, entry.expected_mask)) return "unexpected wake bitmap or GPIO mask";
        if (entry.expected_mask == 0) {
            if (timer_failure(entry, boot_tick)) |reason| return reason;
        }
    }

    if (rtc.OPTION1.read().FORCE_DOWNLOAD_BOOT != 0) return "FORCE_DOWNLOAD_BOOT remained set";
    if (selected == .retain) {
        const bss: *volatile u32 = &bss_sentinel;
        const counter: *volatile [3]u32 = &app_counter;
        if (bss.* != 0) return "BSS sentinel was not cleared";
        if (verdict_rules.counter_wake_failure(counter, entry.counter)) |reason| return reason;
    }
    if (entry.expected_mask != 0) {
        // TRM v1.4 §5.10.2. Startup must release each hold before app pin setup.
        if (bits(rtc.PAD_HOLD.read()) & entry.expected_mask != 0) return "wake pad hold remained set";
        for (0..6) |index| {
            if (entry.expected_mask & (@as(u6, 1) << @as(u3, @intCast(index))) == 0) continue;
            p.IO_MUX.GPIO[index].modify(.{ .FUN_IE = 1 });
            const enabled = p.IO_MUX.GPIO[index].read().FUN_IE == 1;
            p.IO_MUX.GPIO[index].modify(.{ .FUN_IE = 0 });
            const disabled = p.IO_MUX.GPIO[index].read().FUN_IE == 0;
            if (!enabled or !disabled) return "wake pad input reconfiguration readback";
        }
    }
    return null;
}

pub fn main() void {
    if (pad_probe) {
        run_pad_probe(Console{ .boot = sleep.wake_cause() }) catch |err| {
            std.log.err("pad probe output: {s}", .{@errorName(err)});
        };
        return;
    }
    const boot_tick = sleep.rtc_ticks();
    const boot = sleep.wake_cause();
    const cold = verdict_rules.cold_boot(selected, boot.reset == .power_on, &app_counter);
    var result = consume(boot, boot_tick) orelse cold;
    var line: [48]u8 = undefined;
    var len: usize = 0;
    var overflow = false;
    while (true) {
        if (!usj.rx_fifo_available()) continue;
        const byte = usj.rx_fifo_read();
        if (byte == '\r') continue;
        if (byte != '\n') {
            if (len == line.len) overflow = true;
            if (!overflow) {
                line[len] = byte;
                len += 1;
            }
            continue;
        }
        defer {
            len = 0;
            overflow = false;
        }
        if (overflow) continue;
        verdict_rules.handle_command(selected, line[0..len], &result, Console{ .boot = boot });
    }
}

fn print_pad_sample(console: Console, pin: sleep.PadProbe.Pin, step: []const u8, phase: []const u8, us: u32, sample: sleep.PadProbe.Sample) !void {
    var buffer: [160]u8 = undefined;
    try console.write(try std.fmt.bufPrint(&buffer, "PAD pin={s} step={s} phase={s} us={d} levels=0x{x} mux=0x{x} rtc_status=0x{x}\r\n", .{
        @tagName(pin), step, phase, us, sample.levels, sample.mux, sample.status,
    }));
}

fn run_pad_probe(console: Console) !void {
    // Wait for the capture host so the first sample and the verdict are both visible.
    while (true) {
        if (usj.rx_fifo_available() and usj.rx_fifo_read() == '?') break;
    }

    var passed = true;
    for ([_]sleep.PadProbe.Pin{ .gpio3, .gpio4, .gpio5 }) |pin| {
        const trace = sleep.probe_wake_pad(pin) catch |err| {
            var buffer: [100]u8 = undefined;
            try console.write(try std.fmt.bufPrint(&buffer, "FAIL pin={s} admission={s}\r\n", .{ @tagName(pin), @errorName(err) }));
            passed = false;
            continue;
        };
        try print_pad_sample(console, pin, "initial", "initial", 0, trace.initial);
        for (sleep.PadProbe.steps, trace.trials) |step, trial| {
            for (sleep.PadProbe.times_us, trial.samples) |us, sample| {
                try print_pad_sample(console, pin, @tagName(step), "disarmed", us, sample);
            }
            try print_pad_sample(console, pin, @tagName(step), "armed", 0, trial.armed);
            try print_pad_sample(console, pin, @tagName(step), "armed", 1000, trial.armed_later);
            if (!trial.passes(pin, step)) {
                var buffer: [100]u8 = undefined;
                try console.write(try std.fmt.bufPrint(&buffer, "FAIL pin={s} step={s}\r\n", .{ @tagName(pin), @tagName(step) }));
                passed = false;
            }
        }
    }
    try console.write(if (passed)
        "SELFTEST sleep_c3_deep_pad_probe DONE pass=1 fail=0\r\n"
    else
        "SELFTEST sleep_c3_deep_pad_probe DONE pass=0 fail=1\r\n");
}

fn rejection_failure(config: sleep.Config, expected: sleep.Error, diagnostics: *sleep.Diagnostics, comptime check_admission_state: bool) ?[]const u8 {
    const before = if (check_admission_state) Active.read();
    const admission_before = if (check_admission_state) admission_state();
    var local: sleep.Diagnostics = .{};
    var observed = config;
    observed.diagnostics = &local;
    const err = sleep.enter_deep_sleep(observed) catch |err| err;
    const reason = if (err != expected)
        @errorName(err)
    else if (check_admission_state and (!std.meta.eql(before, Active.read()) or !std.meta.eql(admission_before, admission_state())))
        "admission refusal changed active configuration"
    else if (check_admission_state and local.refusal == null)
        "missing admission refusal snapshot"
    else if (check_admission_state and local.refusal.?.check != .admission)
        "refusal came from a phase after admission"
    else
        return null;
    diagnostics.* = local;
    return reason;
}

/// An expired-timer refusal must restore the stopped bench watchdog's settings and
/// write protection before the bench deadline is armed again.
fn borrowed_watchdog_failure(deadline: u32, diagnostics: *sleep.Diagnostics) ?[]const u8 {
    // TRM v1.4 §9.8. Keep the bench stage and pause settings when stopping RWDT.
    var expected = rtc.WDTCONFIG0.read();
    expected.WDT_EN = 0;
    rtc.WDTWPROTECT.write_raw(0x50d83aa1);
    rtc.WDTCONFIG0.write(expected);
    rtc.WDTWPROTECT.write_raw(0);

    const config = rtc.WDTCONFIG0.read();
    if (config.WDT_EN != 0) return "bench watchdog WDT_EN did not clear";
    if (bits(config) != bits(expected)) return "stopping bench watchdog changed other WDTCONFIG0 bits";
    const hold = bits(rtc.WDTCONFIG1.read());
    const protection = bits(rtc.WDTWPROTECT.read());
    if (protection != 0) return "bench watchdog WDTWPROTECT did not relock";

    const reason = rejection_failure(.{ .timer_ticks = 1, .allow_usb_loss = true }, error.TimerExpired, diagnostics, false);
    const config_changed = bits(rtc.WDTCONFIG0.read()) != bits(config);
    const hold_changed = bits(rtc.WDTCONFIG1.read()) != hold;
    const protection_changed = bits(rtc.WDTWPROTECT.read()) != protection;
    if (config_changed or hold_changed or protection_changed) {
        return std.fmt.bufPrint(&change_buffer, "refusal changed borrowed RTC watchdog registers{s}{s}{s}", .{
            if (config_changed) " WDTCONFIG0" else "",
            if (hold_changed) " WDTCONFIG1" else "",
            if (protection_changed) " WDTWPROTECT" else "",
        }) catch unreachable; // All register names fit in change_buffer.
    }
    if (reason) |failure| return failure;
    if (!arm_watchdog(deadline)) return "RTC watchdog configuration or HOLD readback";
    return null;
}

fn admission_refusals(diagnostics: *sleep.Diagnostics) ?[]const u8 {
    const requests = [_]struct { sleep.Config, sleep.Error }{
        .{ .{ .timer_ticks = 0 }, error.InvalidTimer },
        .{ .{ .timer_ticks = 1 << 47 }, error.InvalidTimer },
        .{ .{ .gpio = .{ .pin = 6, .level = 0 } }, error.InvalidPin },
        .{ .{ .deep_gpio = .{} }, error.InvalidPin },
        .{ .{ .deep_gpio = .{ .high_mask = 1 << 6 } }, error.InvalidPin },
        .{ .{ .deep_gpio = .{ .low_mask = gpio4, .high_mask = gpio4 } }, error.InvalidPin },
        .{ .{ .gpio = .{ .pin = 4, .level = 1 }, .deep_gpio = .{ .high_mask = gpio4 } }, error.InvalidPin },
        .{ .{ .deep_gpio = .{ .high_mask = gpio4, .settle_us = 99 } }, error.InvalidPin },
        .{ .{ .deep_gpio = .{ .high_mask = gpio4, .settle_us = 10_001 } }, error.InvalidPin },
        .{ .{ .deep_gpio = .{ .high_mask = 1 } }, error.InvalidPin },
        .{ .{}, error.NoWakeSource },
        .{ .{ .timer_ticks = 136_000 }, error.UsbSerialJtagActive },
    };
    for (requests) |entry| {
        if (refusal_failure(entry[0], entry[1], diagnostics)) |reason| return reason;
    }
    return held_pad_refusal(diagnostics) orelse later_watchdog_refusal(diagnostics);
}

fn admission_state() [11]u32 {
    // TRM v1.4 registers 9.2–9.3, 9.13, 9.19, 9.24 and 9.31–9.35.
    return .{
        bits(rtc.WAKEUP_STATE.read()), bits(rtc.INT_ENA_RTC.read()),            bits(rtc.SLP_REJECT_CONF.read()),
        bits(rtc.SLP_TIMER0.read()),   bits(rtc.SLP_TIMER1.read()),             bits(rtc.GPIO_WAKEUP.read()) & ~@as(u32, 0x3f),
        bits(rtc.WDTCONFIG2.read()),   bits(rtc.WDTCONFIG3.read()),             bits(rtc.WDTCONFIG4.read()),
        bits(p.GPIO.ENABLE.read()),    bits(p.GPIO.FUNC_OUT_SEL_CFG[4].read()),
    };
}

fn refusal_failure(config: sleep.Config, expected: sleep.Error, diagnostics: *sleep.Diagnostics) ?[]const u8 {
    return rejection_failure(config, expected, diagnostics, true);
}

fn held_pad_refusal(diagnostics: *sleep.Diagnostics) ?[]const u8 {
    // TRM v1.4 §5.10.2. Give the held pad a known inactive input configuration.
    const original_hold = bits(rtc.PAD_HOLD.read());
    if (original_hold & gpio4 != 0) return "GPIO4 was already held";
    const original_mux = bits(p.IO_MUX.GPIO[4].read());
    defer {
        rtc.PAD_HOLD.write_raw(original_hold);
        p.IO_MUX.GPIO[4].write_raw(original_mux);
    }
    p.IO_MUX.GPIO[4].modify(.{ .FUN_IE = 1, .FUN_WPD = 1, .FUN_WPU = 0 });
    hal.time.sleep_ms(1);
    if (hal.gpio.num(4).read() != 0) return "GPIO4 was active before applying the hold";
    rtc.PAD_HOLD.write_raw(original_hold | gpio4);
    if (bits(rtc.PAD_HOLD.read()) & gpio4 == 0) return "GPIO4 hold readback";
    const held_gpio: sleep.Config = .{
        .allow_usb_loss = true,
        .deep_gpio = .{ .high_mask = gpio4 },
        .timer_ticks = 136_000,
    };
    return refusal_failure(held_gpio, error.Rejected, diagnostics);
}

fn later_watchdog_refusal(diagnostics: *sleep.Diagnostics) ?[]const u8 {
    // TRM v1.4 §12.2.2. Keep the independent stage-0 RTC reset deadline live.
    const original = rtc.WDTCONFIG0.read();
    rtc.WDTWPROTECT.write_raw(0x50d83aa1);
    rtc.WDTCONFIG0.modify(.{ .WDT_STG1 = @backingInt(hal.wdt.RtcAction.reset_cpu) });
    rtc.WDTWPROTECT.write_raw(0);
    defer {
        rtc.WDTWPROTECT.write_raw(0x50d83aa1);
        rtc.WDTCONFIG0.write(original);
        rtc.WDTWPROTECT.write_raw(0);
    }
    const status = rtc.WDTCONFIG0.read();
    if (status.WDT_EN != 1 or status.WDT_STG0 != 4 or status.WDT_STG1 != 2 or status.WDT_PAUSE_IN_SLP != 0) return "incompatible watchdog test setup readback";
    const incompatible_watchdog: sleep.Config = .{ .allow_usb_loss = true, .timer_ticks = 136_000 };
    return refusal_failure(incompatible_watchdog, error.Rejected, diagnostics);
}

// Persistent configuration touched by entry or restored by Undo. The sleep
// compare and raw latches are deliberately retired, and TIME_UPDATE and
// WDTFEED are commands rather than configuration.
const Active = struct {
    rtc_words: [20]u32,
    wake: u32,
    interrupts: u32,
    gpio_wake: u32,
    gpio_enable: u32,
    gpio_out: u32,
    gpio_pin: [6]u32,
    mux: [6]u32,
    routing: [6]u32,
    bias: [3]u8,
    sysclk: u32,
    usb: u32,
    request: u1,
    override: u1,

    fn read() Active {
        var active: Active = .{
            .rtc_words = .{
                bits(rtc.OPTIONS0.read()),
                bits(rtc.CLK_CONF.read()),
                bits(rtc.DIG_PWC.read()),
                bits(rtc.DIG_ISO.read()),
                bits(rtc.TIMER1.read()),
                bits(rtc.RTC_CNTL.read()),
                bits(rtc.ANA_CONF.read()),
                bits(rtc.BIAS_CONF.read()),
                bits(rtc.RETENTION_CTRL.read()),
                bits(rtc.SDIO_CONF.read()),
                bits(rtc.EXT_WAKEUP_CONF.read()),
                bits(rtc.SLP_REJECT_CONF.read()),
                bits(rtc.STORE6.read()),
                bits(rtc.PAD_HOLD.read()),
                bits(rtc.WDTCONFIG0.read()),
                bits(rtc.WDTCONFIG1.read()),
                bits(rtc.WDTCONFIG2.read()),
                bits(rtc.WDTCONFIG3.read()),
                bits(rtc.WDTCONFIG4.read()),
                bits(rtc.WDTWPROTECT.read()),
            },
            .wake = bits(rtc.WAKEUP_STATE.read()),
            .interrupts = bits(rtc.INT_ENA_RTC.read()),
            .gpio_wake = bits(rtc.GPIO_WAKEUP.read()) & ~@as(u32, 127),
            .gpio_enable = bits(p.GPIO.ENABLE.read()),
            .gpio_out = bits(p.GPIO.OUT.read()),
            .gpio_pin = undefined,
            .mux = undefined,
            .routing = undefined,
            .bias = .{
                hal.rom.regi2c_read_mask(0x6d, 0, 5, 4, 0),
                hal.rom.regi2c_read_mask(0x6d, 0, 7, 4, 0),
                hal.rom.regi2c_read_mask(0x61, 0, 0, 2, 2),
            },
            .sysclk = bits(p.SYSTEM.SYSCLK_CONF.read()),
            .usb = bits(p.USB_DEVICE.CONF0.read()),
            .request = rtc.STATE0.read().SLEEP_EN,
            .override = rtc.OPTION1.read().FORCE_DOWNLOAD_BOOT,
        };
        for (0..6) |pin| {
            active.gpio_pin[pin] = bits(p.GPIO.PIN[pin].read());
            active.mux[pin] = bits(p.IO_MUX.GPIO[pin].read());
            active.routing[pin] = bits(p.GPIO.FUNC_OUT_SEL_CFG[pin].read());
        }
        return active;
    }

    /// A rollback after a hardware reject restores the caller's configuration but keeps
    /// the retired timer delivery paths masked (docs/design/esp32c3-sleep.md, active
    /// entry step 7). RTC_WAKEUP_ENA bit 3 is the timer trigger, `timer_wake` in hal/sleep_c3_plan.zig.
    fn with_timer_retired(active: Active) Active {
        var retired = active;
        var wake: @TypeOf(rtc.WAKEUP_STATE.read()) = @bitCast(active.wake);
        wake.RTC_WAKEUP_ENA &= ~@as(u17, 8);
        retired.wake = bits(wake);
        var interrupts: @TypeOf(rtc.INT_ENA_RTC.read()) = @bitCast(active.interrupts);
        interrupts.RTC_MAIN_TIMER_INT_ENA = 0;
        retired.interrupts = bits(interrupts);
        return retired;
    }

    /// List the changed fields, with their indices and both values, until `buffer` is full.
    fn changes(before: Active, after: Active, buffer: []u8) ?[]const u8 {
        var len: usize = 0;
        var full = false;
        inline for (@typeInfo(Active).@"struct".field_names) |name| {
            const old = @field(before, name);
            const new = @field(after, name);
            const olds = if (@typeInfo(@TypeOf(old)) == .array) &old else &[1]@TypeOf(old){old};
            const news = if (@typeInfo(@TypeOf(old)) == .array) &new else &[1]@TypeOf(old){new};
            for (olds, news, 0..) |o, n, i| {
                if (full or o == n) continue;
                const separator = if (len == 0) "" else ",";
                const written = if (olds.len == 1)
                    std.fmt.bufPrint(buffer[len..], "{s}{s} 0x{x}->0x{x}", .{ separator, name, o, n })
                else
                    std.fmt.bufPrint(buffer[len..], "{s}{s}[{d}] 0x{x}->0x{x}", .{ separator, name, i, o, n });
                if (written) |text| len += text.len else |_| full = true;
            }
        }
        return if (len == 0) null else buffer[0..len];
    }
};

/// A reason that names the changed fields of the active configuration.
fn changed_reason(reason: []const u8, expected: Active, after: Active) ?[]const u8 {
    var field: [96]u8 = undefined;
    const change = Active.changes(expected, after, &field) orelse return null;
    return std.fmt.bufPrint(&change_buffer, "{s} {s}", .{ reason, change }) catch reason;
}

/// Judge a `Rejected` return. A self-driven attempt must reach the bench handoff and the
/// hardware reject, which happens after the HAL owns the timer. Held-active cases must
/// sample the selected pad active before arming and restore the caller's configuration.
fn rejection_verdict(
    before: Active,
    after: Active,
    self_drive: bool,
    handed_off: bool,
    wake: sleep.Deep_GPIO_Wake,
    diag: sleep.Diagnostics,
) ?[]const u8 {
    const expected = if (self_drive) before.with_timer_retired() else before;
    if (changed_reason("Rejected without restoring active configuration", expected, after)) |reason| return reason;
    if (self_drive) {
        if (!handed_off) return "Rejected before the bench handoff";
        if (diag.reject & 4 == 0 or diag.interrupt_raw & 2 == 0) return "Rejected without GPIO hardware reject diagnostics";
    } else {
        if (diag.reject != 0 or diag.interrupt_raw != 0) return "Rejected with unexpected hardware reject diagnostics";
        const refusal = diag.refusal orelse return "Rejected without a pre-arm level sample";
        if (refusal.check != .pre_arm_level) return "Rejected without a pre-arm level sample";
        if (!wake.asserted(refusal.levels)) return "Rejected without sampling the wake pad active";
    }
    return null;
}

fn seed_alarm() bool {
    // TRM v1.4 §9.8 registers 9.2–9.3, 9.17. Use a real match with delivery masked.
    rtc.WAKEUP_STATE.modify(.{ .RTC_WAKEUP_ENA = 0 });
    rtc.INT_ENA_RTC.modify(.{ .RTC_MAIN_TIMER_INT_ENA = 0 });
    const target = sleep.rtc_ticks() +% 128;
    rtc.SLP_TIMER0.write(.{ .SLP_VAL_LO = @truncate(target) });
    rtc.SLP_TIMER1.write(.{ .SLP_VAL_HI = @truncate(target >> 32), .RTC_MAIN_TIMER_ALARM_EN = 1 });
    fence();
    rtc.INT_CLR_RTC.write(.{ .RTC_MAIN_TIMER_INT_CLR = 1 });
    hal.time.sleep_ms(10);
    return rtc.INT_RAW_RTC.read().RTC_MAIN_TIMER_INT_RAW != 0;
}

fn attempt(command: verdict_rules.Command, boot: sleep.BootCause, diagnostics: *sleep.Diagnostics) ?[]const u8 {
    if (!verdict_rules.valid_mode(selected, command.mode)) return "invalid case mode";
    const boot_kind: verdict_rules.Boot = switch (boot.reset) {
        .power_on => .cold,
        .deep_sleep => .deep_wake,
        else => .other,
    };
    if (verdict_rules.start_check(selected, boot_kind, boot.wake.raw, &app_counter)) |reason| return reason;
    const hz = sample_hz();
    if (hz == 0) return "RTC clock calibration returned zero";
    var config: sleep.Config = .{ .allow_usb_loss = true };
    const timer: ?u48 = switch (selected) {
        .timer, .retain, .expired, .usb => hz * 2,
        .multi => hz * 8,
        else => null,
    };
    config.timer_ticks = timer;
    var expected_mask: u6 = 0;
    switch (selected) {
        .gpio_high, .asserted, .recovery, .pad_settle => {
            config.deep_gpio = .{ .high_mask = gpio4, .settle_us = if (selected == .pad_settle) 10_000 else 1000 };
            expected_mask = gpio4;
            // The self-driven reject arms a low-level pad held inactive by the internal
            // pull-up, so an input-mode stimulus pin cannot make it look active.
            if (selected == .asserted and command.mode == 1) {
                config.deep_gpio = .{ .low_mask = gpio3 };
                expected_mask = gpio3;
            }
        },
        .gpio_low => {
            config.deep_gpio = .{ .low_mask = gpio4, .pull = if (command.mode == 1) .external else .internal };
            expected_mask = gpio4;
        },
        .multi => {
            config.deep_gpio = .{ .low_mask = gpio3, .high_mask = gpio4 };
            expected_mask = switch (command.mode) {
                0 => 0,
                1 => gpio4,
                2 => gpio3,
                else => unreachable, // valid_mode restricts multi to modes 0–2.
            };
        },
        else => {},
    }

    const deadline = @as(u32, 1_500_000) + @as(u32, @intCast(timer orelse 0));
    verdict_rules.send_arm(Console{ .boot = boot }, selected, command.token, hz, deadline) catch |err| return @errorName(err);
    if (!arm_watchdog(deadline)) {
        hal.wdt.Rtc.disable();
        return "RTC watchdog configuration or HOLD readback";
    }
    const boot_override = rtc.OPTION1.read().FORCE_DOWNLOAD_BOOT;
    defer {
        rtc.OPTION1.modify(.{ .FORCE_DOWNLOAD_BOOT = boot_override });
        hal.wdt.Rtc.disable();
    }
    if (selected == .refusals) {
        const before = Active.read();
        if (admission_refusals(diagnostics)) |reason| return reason;
        if (changed_reason("admission suite changed active configuration", before, Active.read())) |reason| return reason;
        return null;
    }
    if (selected == .timer or selected == .asserted)
        rtc.OPTION1.modify(.{ .FORCE_DOWNLOAD_BOOT = 1 });
    if (selected == .expired) {
        if (borrowed_watchdog_failure(deadline, diagnostics)) |reason| return reason;
        if (rejection_failure(.{ .timer_ticks = 1, .allow_usb_loss = true }, error.TimerExpired, diagnostics, false)) |reason| return reason;
        if (!seed_alarm()) return "stale MAIN_TIMER did not latch";
    }
    if (selected == .usb) {
        var no_consent = config;
        no_consent.allow_usb_loss = false;
        if (rejection_failure(no_consent, error.UsbSerialJtagActive, diagnostics, false)) |reason| return reason;
    }
    const counter: *volatile [3]u32 = &app_counter;
    const bss: *volatile u32 = &bss_sentinel;
    const initial_counter = if (selected == .retain) counter[2] else 0;
    if (selected == .retain) bss.* = canary;
    defer if (selected == .retain) {
        counter[2] = initial_counter;
        bss.* = 0;
    };

    const saved: *volatile Journal = &journal;
    var entry: Journal = .{
        .tag = 0,
        .token = command.token,
        .checksum = 0,
        .case_id = @backingInt(selected),
        .mode = command.mode,
        .expected_mask = expected_mask,
        .requested = timer,
        .canary_value = canary,
        .counter = if (selected == .retain) verdict_rules.snapshot_counter(counter) else 0,
        .diagnostics = .{},
    };
    entry.checksum = entry.check();
    const breadcrumb: *volatile sleep.Bench.Breadcrumb = &request_pending;
    breadcrumb.tag = verdict_rules.absent_request;
    fence();
    saved.* = entry;
    fence();
    saved.tag = journal_tag;
    fence();
    config.diagnostics = &journal.diagnostics;
    const before = Active.read();
    const self_drive = selected == .asserted and command.mode == 1;
    const bench: ?sleep.Bench = if (selected == .recovery or self_drive)
        .{
            .request_pending = &request_pending,
            .tag = verdict_rules.present_request,
            .token = command.token,
            .drive_wake_pad = if (self_drive) 3 else null,
        }
    else
        null;
    sleep.enter_deep_sleep_bench(config, bench) catch |err| {
        saved.tag = 0;
        fence();
        const diag = saved.diagnostics;
        diagnostics.* = diag;
        if (err != error.Rejected) return @errorName(err);
        if (selected != .asserted and !(selected == .pad_settle and command.mode == 1)) return @errorName(err);
        const handed_off = breadcrumb.tag == verdict_rules.present_request and breadcrumb.token == command.token;
        return rejection_verdict(before, Active.read(), self_drive, handed_off, config.deep_gpio.?, diag);
    };
}

test "an unrestored configuration names each changed field" {
    const before = std.mem.zeroes(Active);
    var after = before;
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), Active.changes(before, after, &buffer));
    after.mux[3] = 0x1280;
    after.gpio_out = 8;
    after.request = 1;
    try std.testing.expectEqualStrings("gpio_out 0x0->0x8,mux[3] 0x0->0x1280,request 0x0->0x1", Active.changes(before, after, &buffer).?);
    // A full buffer stops the list rather than skipping to a shorter later field.
    var short: [40]u8 = undefined;
    try std.testing.expectEqualStrings("gpio_out 0x0->0x8,mux[3] 0x0->0x1280", Active.changes(before, after, &short).?);
}

test "a hardware reject expects only the retired timer delivery paths masked" {
    var before = std.mem.zeroes(Active);
    var wake: @TypeOf(rtc.WAKEUP_STATE.read()) = @bitCast(@as(u32, 0));
    wake.RTC_WAKEUP_ENA = 0xc; // Timer and GPIO triggers, as the bench read after reset.
    before.wake = bits(wake);
    var interrupts: @TypeOf(rtc.INT_ENA_RTC.read()) = @bitCast(@as(u32, 0));
    interrupts.RTC_MAIN_TIMER_INT_ENA = 1;
    before.interrupts = bits(interrupts);
    const rejected: sleep.Diagnostics = .{ .reject = 4, .interrupt_raw = 2 };
    const driven_pad: sleep.Deep_GPIO_Wake = .{ .low_mask = gpio3 };
    const retired = before.with_timer_retired();
    try std.testing.expect(retired.wake != before.wake and retired.interrupts != before.interrupts);

    try std.testing.expectEqual(@as(?[]const u8, null), rejection_verdict(before, retired, true, true, driven_pad, rejected));
    try std.testing.expectStringStartsWith(rejection_verdict(before, before, true, true, driven_pad, rejected).?, "Rejected without restoring active configuration wake");
    var other = retired;
    other.gpio_out = 8;
    try std.testing.expectStringStartsWith(rejection_verdict(before, other, true, true, driven_pad, rejected).?, "Rejected without restoring active configuration gpio_out");
    try std.testing.expectEqualStrings("Rejected before the bench handoff", rejection_verdict(before, retired, true, false, driven_pad, rejected).?);
    try std.testing.expectEqualStrings("Rejected without GPIO hardware reject diagnostics", rejection_verdict(before, retired, true, true, driven_pad, .{}).?);

    // A software refusal happens before timer ownership and restores everything.
    const held_pad: sleep.Deep_GPIO_Wake = .{ .high_mask = gpio4 };
    const sampled: sleep.Diagnostics = .{ .refusal = .{ .check = .pre_arm_level, .levels = gpio4, .gpio_status = 0 } };
    try std.testing.expectEqual(@as(?[]const u8, null), rejection_verdict(before, before, false, false, held_pad, sampled));
    try std.testing.expectStringStartsWith(rejection_verdict(before, retired, false, false, held_pad, sampled).?, "Rejected without restoring active configuration wake");
    try std.testing.expectEqualStrings("Rejected with unexpected hardware reject diagnostics", rejection_verdict(before, before, false, false, held_pad, rejected).?);
}

test "a held-active GPIO refusal requires a matching pre-arm sample" {
    const active = std.mem.zeroes(Active);
    const held_pad: sleep.Deep_GPIO_Wake = .{ .high_mask = gpio4 };
    var diag: sleep.Diagnostics = .{
        .refusal = .{ .check = .admission, .levels = gpio4, .gpio_status = 0 },
    };
    try std.testing.expectEqualStrings("Rejected without a pre-arm level sample", rejection_verdict(active, active, false, false, held_pad, diag).?);
    try std.testing.expectEqualStrings("Rejected without a pre-arm level sample", rejection_verdict(active, active, false, false, held_pad, .{}).?);
    diag.refusal.?.check = .pre_arm_level;
    diag.refusal.?.levels = gpio3;
    try std.testing.expectEqualStrings("Rejected without sampling the wake pad active", rejection_verdict(active, active, false, false, held_pad, diag).?);
    const low_pad: sleep.Deep_GPIO_Wake = .{ .low_mask = gpio4 };
    try std.testing.expectEqual(@as(?[]const u8, null), rejection_verdict(active, active, false, false, low_pad, diag));
}

test "first retain attempt detects a cleared counter on wake" {
    const Fixture = struct {
        var clear_counter: bool = false;
        var wake_result: ?Result = null;
        const cold: sleep.BootCause = .{ .reset = .power_on, .wake = .{ .raw = 0, .gpio = false, .timer = false } };

        fn wake(config: sleep.Config) void {
            const ticks = config.timer_ticks.?;
            config.diagnostics.?.timer_entry_ticks = 100;
            config.diagnostics.?.timer_compare_readback = 100 + ticks;
            bss_sentinel = 0;
            if (clear_counter) app_counter[2] = 0;
            wake_result = consume(.{ .reset = .deep_sleep, .wake = .{ .raw = 8, .gpio = false, .timer = true } }, 100 + ticks);
        }
    };
    for ([_]bool{ false, true }) |clear_counter| {
        microzig.reset();
        Fixture.clear_counter = clear_counter;
        Fixture.wake_result = null;
        sleep.on_entry = Fixture.wake;
        var pending = verdict_rules.cold_boot(.retain, true, &app_counter);
        verdict_rules.handle_command(.retain, "S 2a 0", &pending, Console{ .boot = Fixture.cold });
        const result = Fixture.wake_result orelse return error.MissingWakeVerdict;
        try std.testing.expectEqual(@as(?u32, 42), result.token);
        if (clear_counter) {
            try std.testing.expectEqualStrings("retained counter tag, canary or value changed during sleep", result.failure orelse return error.MissingCounterFailure);
        } else {
            try std.testing.expectEqual(@as(?[]const u8, null), result.failure);
        }
    }
}

test "an admission subtest rejects a refusal from a later phase" {
    const Fixture = struct {
        var check: @typeInfo(@FieldType(sleep.Diagnostics, "refusal")).optional.child.Check = .admission;
        fn refuse(config: sleep.Config) void {
            config.diagnostics.?.refusal = .{ .check = check, .levels = 0, .gpio_status = 0 };
        }
    };
    microzig.reset();
    sleep.on_entry = Fixture.refuse;
    var diagnostics: sleep.Diagnostics = .{};
    Fixture.check = .admission;
    try std.testing.expectEqual(@as(?[]const u8, null), refusal_failure(.{}, error.Rejected, &diagnostics));
    Fixture.check = .pre_arm_level;
    try std.testing.expectEqualStrings("refusal came from a phase after admission", refusal_failure(.{}, error.Rejected, &diagnostics).?);
    sleep.on_entry = struct {
        fn no_snapshot(_: sleep.Config) void {}
    }.no_snapshot;
    try std.testing.expectEqualStrings("missing admission refusal snapshot", refusal_failure(.{}, error.Rejected, &diagnostics).?);
}

test "expected refusal does not publish diagnostics for a later subtest failure" {
    const Fixture = struct {
        fn refuse(config: sleep.Config) void {
            config.diagnostics.?.refusal = .{ .check = .admission, .levels = gpio4, .gpio_status = gpio4 };
        }
    };
    sleep.on_entry = Fixture.refuse;
    var diagnostics: sleep.Diagnostics = .{};
    try std.testing.expectEqual(@as(?[]const u8, null), rejection_failure(.{}, error.Rejected, &diagnostics, false));
    try std.testing.expectEqual(null, diagnostics.refusal);

    try std.testing.expectEqualStrings("Rejected", rejection_failure(.{}, error.InvalidPin, &diagnostics, false).?);
    try std.testing.expectEqual(@as(u32, gpio4), diagnostics.refusal.?.levels);
}
