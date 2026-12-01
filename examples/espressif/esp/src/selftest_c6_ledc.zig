//! GPIO0 loops the PWM back into its own input buffer. No wiring required.
//! ESP32-C6 TRM v1.2 §35.3.2–35.3.4 and §7.4.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const is_h2 = hal.compatibility.chip == .esp32_h2;
// ESP32-H2 datasheet v1.3 §§2.3.1–2.3.3: free GPIO pads outside USB and flash.
const pad_a = if (is_h2) 10 else 0;
const ledc = hal.ledc;
const test_name = if (is_h2) "h2_ledc" else "c6_ledc";

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .logFn = hal.usb_serial_jtag.logger.log,
});

comptime {
    _ = microzig.export_startup();
}

const Sample = struct { hz: u64, duty_per_mille: u64 };

fn sample() Sample {
    const pin = hal.gpio.num(pad_a);
    var last = pin.read();
    var rising: u64 = 0;
    var high: u64 = 0;
    var total: u64 = 0;
    const start = hal.time.get_time_since_boot().to_us();
    while (hal.time.get_time_since_boot().to_us() - start < 40_000) {
        const value = pin.read();
        if (value == 1 and last == 0) rising += 1;
        high += value;
        total += 1;
        last = value;
    }
    const elapsed = hal.time.get_time_since_boot().to_us() - start;
    return .{ .hz = rising * 1_000_000 / elapsed, .duty_per_mille = high * 1000 / @max(1, total) };
}

fn checks_duty(measurement: Sample, expected: u64) bool {
    return measurement.duty_per_mille + 50 >= expected and measurement.duty_per_mille <= expected + 50;
}

fn did_succeed(result: anytype) bool {
    if (is_h2) {
        result catch return false;
    }
    return true;
}

fn was_busy(result: anytype) bool {
    if (result) |_| return false else |err| return err == error.Busy;
}

fn observe_h2_fade(channel: ledc.Channel, duty_r: anytype, initial: u21, start: u64) bool {
    // At 1 kHz and one increment per period, two intermediate readings
    // and a roughly 50 ms completion distinguish a ramp from a duty jump.
    var early: ?bool = null;
    var late: ?bool = null;
    while (true) {
        const elapsed = hal.time.get_time_since_boot().to_us() - start;
        const duty = duty_r.read().DUTY_CH_R >> 4;
        if (elapsed >= 15_000 and early == null) early = duty >= initial + 12 and duty <= initial + 18;
        if (elapsed >= 35_000 and late == null) late = duty >= initial + 32 and duty <= initial + 38;
        if (channel.is_duty_fade_done())
            return (early orelse false) and (late orelse false) and
                elapsed >= 48_000 and elapsed <= 54_000 and duty == initial + 50;
        if (elapsed >= 250_000) return false;
    }
}

fn h2_fade(channel: ledc.Channel, duty_r: anytype, initial: u21) bool {
    const began = hal.time.get_time_since_boot().to_us();
    channel.start_duty_fade(initial, .{ .increment = 1, .cycle = 1, .duration = 50 }) catch return false;
    return observe_h2_fade(channel, duty_r, initial, began);
}

fn rejects(result: anytype, expected: anyerror) bool {
    if (result) |_| return false else |err| return err == expected;
}

fn h2_rejects_invalid(ch: ledc.Channel, timer: ledc.Timer) bool {
    const duties_ok = rejects(ch.apply(.{ .timer = timer, .initial_duty = 1025 }), error.InvalidDuty) and
        rejects(ch.set_duty(1025), error.InvalidDuty) and
        rejects(ch.start_duty_fade(1025, .{ .increment = -1, .cycle = 1, .duration = 1 }), error.InvalidDuty) and
        rejects(ch.start_duty_fade(1024, .{ .increment = 1, .cycle = 1, .duration = 1 }), error.InvalidDuty) and
        rejects(ch.fade_duty_blocking(0, .{ .increment = -1, .cycle = 1, .duration = 1 }, 0), error.InvalidDuty);
    const invalid = ledc.Channel.DutyFadeOptions{ .increment = -1024, .cycle = 1, .duration = 1 };
    return duties_ok and rejects(ch.start_duty_fade(1024, invalid), error.InvalidIncrement) and
        rejects(ch.fade_duty_blocking(1024, invalid, 0), error.InvalidIncrement) and ch.is_duty_fade_done();
}

fn rejects_h2_clock(timer: ledc.Timer) bool {
    // ESP-IDF v6.1.1 esp_hal_ledc/esp32h2/include/hal/ledc_ll.h maps
    // selector 1 to RC_FAST. Keep SCLK gated for this readback check.
    const reg = &microzig.chip.peripherals.PCR.LEDC_SCLK_CONF;
    const saved = reg.read();
    defer reg.write(saved);
    reg.modify(.{ .LEDC_SCLK_EN = 0, .LEDC_SCLK_SEL = 1 });
    const config: ledc.Timer.Config = .{ .clock_config = hal.clock_config, .frequency = 1000, .precision = 10 };
    return rejects(ledc.get_clock_source(), error.UnsupportedClockSource) and
        rejects(timer.apply_runtime(config), error.UnsupportedClockSource);
}

const Extra = struct { pwm: bool = false, busy: bool = false };

fn exercise_channel5(timer: ledc.Timer, pin: hal.gpio.Pin) Extra {
    const ch = ledc.channel(5) catch unreachable; // H2 LEDC has channels 0–5.
    ch.connect_pin(pin);
    ch.apply(.{ .timer = timer, .initial_duty = 512 }) catch return .{};
    hal.time.sleep_ms(5);
    const measurement = sample();
    const pwm = measurement.hz >= 900 and measurement.hz <= 1100 and checks_duty(measurement, 500);
    const options: ledc.Channel.DutyFadeOptions = .{ .increment = 1, .cycle = 1, .duration = 50 };
    const started = hal.time.get_time_since_boot().to_us();
    ch.start_duty_fade(512, options) catch return .{ .pwm = pwm };
    const busy_apply = was_busy(ch.apply(.{ .timer = timer, .initial_duty = 320 }));
    const busy_duty = was_busy(ch.set_duty(320));
    const busy_start = was_busy(ch.start_duty_fade(320, options));
    const busy_blocking = was_busy(ch.fade_duty_blocking(320, options, 0));
    const duty_r = &microzig.chip.peripherals.LEDC.CH5_DUTY_R;
    const completed = observe_h2_fade(ch, duty_r, 512, started);
    return .{ .pwm = pwm, .busy = busy_apply and busy_duty and busy_start and busy_blocking and completed };
}

pub fn main() void {
    const pin = hal.gpio.num(pad_a);
    const timer = ledc.timer(0);
    // H2 channel 4 follows the original waveform/fade checks. Channel 5
    // later runs a distinct waveform and must finish its own fade.
    const channel = if (is_h2) ledc.channel(4) catch unreachable else ledc.channel(0);
    const duty_r = if (is_h2)
        &microzig.chip.peripherals.LEDC.CH4_DUTY_R
    else
        &microzig.chip.peripherals.LEDC.CH0_DUTY_R;
    pin.apply(.{ .input_enable = true, .output_enable = true });
    const clock_started = did_succeed(ledc.apply(.xtal_clk));
    const clock_rejected = if (is_h2) rejects_h2_clock(timer) else false;
    const timer_started = did_succeed(timer.apply(.{ .clock_config = hal.clock_config, .frequency = 1000, .precision = 10 }, .xtal_clk));
    channel.connect_pin(pin);
    const applied = clock_started and timer_started and did_succeed(channel.apply(.{ .timer = timer, .initial_duty = 256 }));
    hal.time.sleep_ms(5);
    const quarter = sample();
    const quarter_duty = duty_r.read().DUTY_CH_R >> 4;
    const updated = did_succeed(channel.set_duty(768));
    hal.time.sleep_ms(5);
    const three_quarters = sample();
    const three_quarters_duty = duty_r.read().DUTY_CH_R >> 4;
    // Verify both supported PCR clock sources with the same pad loopback.
    const pll_source: ledc.ClockSource = if (is_h2) .pll_f96m_clk else .pll_f80m_clk;
    const clock_changed = did_succeed(ledc.set_clock_source(pll_source));
    const timer_config: ledc.Timer.Config = .{ .clock_config = hal.clock_config, .frequency = 1000, .precision = 10 };
    const pll_configured = if (is_h2) blk: {
        timer.apply_runtime(timer_config) catch break :blk false;
        break :blk true;
    } else blk: {
        timer.apply(timer_config, pll_source);
        break :blk true;
    };
    hal.time.sleep_ms(5);
    const pll = sample();
    // Fifty increments from 150 to 200 at one increment per PWM period.
    const fade_completed = if (is_h2)
        h2_fade(channel, duty_r, 150)
    else if (channel.fade_duty_blocking(150, .{ .increment = 1, .cycle = 1, .duration = 50 }, 250_000)) |_| true else |_| false;
    const final_duty = duty_r.read().DUTY_CH_R >> 4;
    const checks = [_]bool{
        applied and quarter.hz >= 900 and quarter.hz <= 1100,
        applied and quarter.duty_per_mille >= 200 and quarter.duty_per_mille <= 300,
        updated and three_quarters.duty_per_mille >= 700 and three_quarters.duty_per_mille <= 800,
        fade_completed and final_duty == 200,
        applied and quarter_duty == 256 and (!is_h2 or checks_duty(quarter, 250)),
        updated and three_quarters_duty == 768 and (!is_h2 or checks_duty(three_quarters, 750)),
        clock_changed and pll_configured and updated and pll.hz >= 900 and pll.hz <= 1100 and (!is_h2 or checks_duty(pll, 750)),
    };
    const names = [_][]const u8{ "frequency", "duty_25", "duty_75", "fade", "latched_duty_25", "latched_duty_75", "pll_frequency" };
    const expected = [_]u64{ 1000, 250, 750, 200, 256, 768, 1000 };
    const actual = [_]u64{ quarter.hz, quarter.duty_per_mille, three_quarters.duty_per_mille, final_duty, quarter_duty, three_quarters_duty, pll.hz };
    const validated = if (is_h2) fade_completed and h2_rejects_invalid(channel, timer) and duty_r.read().DUTY_CH_R >> 4 == 200 else false;
    const extra = if (is_h2) exercise_channel5(timer, pin) else Extra{};
    pin.apply(.{});
    hal.time.sleep_ms(1500);
    while (true) {
        var passed: usize = 0;
        for (checks, names, expected, actual) |pass, name, want, got| {
            if (pass) passed += 1;
            std.log.info("SELFTEST " ++ test_name ++ " {s}: {s} expected={} actual={}", .{ name, if (pass) @as([]const u8, "PASS") else "FAIL", want, got });
        }
        if (is_h2) {
            std.log.info("SELFTEST " ++ test_name ++ " channel5_pwm: {s}", .{if (extra.pwm) @as([]const u8, "PASS") else "FAIL"});
            std.log.info("SELFTEST " ++ test_name ++ " channel5_busy: {s}", .{if (extra.busy) @as([]const u8, "PASS") else "FAIL"});
            std.log.info("SELFTEST " ++ test_name ++ " duty_validation: {s}", .{if (validated) @as([]const u8, "PASS") else "FAIL"});
            std.log.info("SELFTEST " ++ test_name ++ " unsupported_clock: {s}", .{if (clock_rejected) @as([]const u8, "PASS") else "FAIL"});
            passed += @as(usize, @intFromBool(extra.pwm)) + @intFromBool(extra.busy) +
                @intFromBool(validated) + @intFromBool(clock_rejected);
        }
        const total = checks.len + if (is_h2) @as(usize, 4) else 0;
        std.log.info("SELFTEST " ++ test_name ++ " DONE pass={} fail={}", .{ passed, total - passed });
        hal.time.sleep_ms(1000);
    }
}
