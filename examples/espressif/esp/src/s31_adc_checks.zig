//! No-wire ADC qualification on the Waveshare ESP32-S31-Zero.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const adc = hal.adc;
const p = microzig.chip.peripherals;
const pad = hal.gpio.num(54);
const mux = &p.IO_MUX.GPIO54;
const pad_mask = 1 << (54 - 32);
const timer = hal.systimer.unit(0);
const overflow_alarm = hal.systimer.alarm(2);
const irq = microzig.cpu.interrupt;
const Error = adc.ScanError || error{ WrongValue, WrongRefusal, TrngHealth };
var sibling: hal.gdma.Channel(.lp_ahb, 1, .tx) = .{};
var controller: adc.Controller = .{};
var other: adc.Controller = .{};

var words: [1026]u32 = undefined;
var descriptors: [4]hal.gdma.Descriptor = undefined;
const sentinel = 0xabcdef98;
var overflow_dwell_complete: std.atomic.Value(bool) = .init(false);

fn arm_overflow_alarm() void {
    overflow_alarm.set_target(timer.read() + 16 * hal.systimer.ticks_per_us());
}

pub fn overflow_handler(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    arm_overflow_alarm();
    overflow_alarm.clear_interrupt();
    if (p.ADC.CTRL2.read().TIMER_EN == 0) return;
    overflow_alarm.set_enabled(false);
    overflow_alarm.set_interrupt_enabled(false);
    // TRM §36.8.2.4: let conversions fill the FIFO after the one-word EOF.
    const dwell = timer.delay_ticks(400 * @as(u32, @intCast(hal.systimer.ticks_per_us())));
    overflow_dwell_complete.store(if (dwell) true else |_| false, .release);
}

fn scan_overflow(result: *Result) Error!void {
    const line = .interrupt23;
    const priority = irq.get_priority(line);
    const threshold = irq.get_priority_threshold();
    overflow_dwell_complete.store(false, .monotonic);
    irq.set_priority_threshold(.zero);
    overflow_alarm.clear_interrupt();
    irq.clear_pending(line);
    irq.set_priority(line, .lowest);
    irq.set_type(line, .level);
    irq.map(overflow_alarm.interrupt_source(), line);
    irq.enable(line);
    defer {
        overflow_alarm.set_enabled(false);
        overflow_alarm.set_interrupt_enabled(false);
        overflow_alarm.clear_interrupt();
        irq.disable(line);
        irq.map(overflow_alarm.interrupt_source(), null);
        irq.clear_pending(line);
        irq.set_priority(line, priority);
        irq.set_priority_threshold(threshold);
    }

    overflow_alarm.set_unit(timer);
    overflow_alarm.set_mode(.target);
    arm_overflow_alarm();
    overflow_alarm.set_interrupt_enabled(true);
    overflow_alarm.set_enabled(true);
    try result.refusal(error.Overflow, if (controller.scan(.adc2, &.{4}, 40, words[1..2], descriptors[1..2], 3000, 100_000)) null else |err| err);
    if (!overflow_dwell_complete.load(.acquire)) return error.Timeout;
}

fn scan_check(result: *Result, unit: adc.Unit, channels: []const u3, expected_pattern: []const u3, period_us: u32, len: usize, expected: ?adc.Sample) Error!void {
    const frame = words[1 .. len + 1];
    const count = hal.gdma.descriptor_count(4 * len);
    @memset(frame, sentinel);
    words[0] = sentinel;
    words[len + 1] = sentinel;
    descriptors[0].control = sentinel;
    descriptors[count + 1].control = sentinel;

    const start = try timer.try_read();
    try controller.scan(unit, channels, period_us, frame, descriptors[1 .. count + 1], @intCast((len + 1) * period_us + 3000), 1_000_000);
    const elapsed = ((try timer.try_read()) -% start) / hal.systimer.ticks_per_us();
    const nominal = len * period_us;
    if (elapsed < nominal - period_us or elapsed > nominal + 3000) {
        result.expected = @intCast(nominal);
        result.measured = @intCast(elapsed);
        return error.WrongValue;
    }

    try result.check(sentinel, words[0], 0);
    try result.check(sentinel, words[len + 1], 0);
    try result.check(sentinel, descriptors[0].control, 0);
    try result.check(sentinel, descriptors[count + 1].control, 0);
    for (frame, 0..) |word, i| {
        const channel = expected_pattern[i % expected_pattern.len];
        try result.check(@as(u32, @backingInt(unit)) << 4 | channel, (word >> 17) & 0x1f, 0);
        const sample = try controller.decode_scan_word(word);
        if (unit == .adc2 and channel == 4) {
            const reference = expected orelse return error.WrongValue;
            try result.check(reference.code, sample.code, 40);
            if (reference.millivolts) |mv| try result.check(mv, sample.millivolts orelse return error.WrongValue, 50);
        }
    }
}

pub const Result = struct {
    passed: bool = false,
    stage: []const u8 = "init",
    seen: []const u8 = "-",
    cleanup_error: []const u8 = "-",
    expected: ?i64 = null,
    measured: ?i64 = null,

    fn at(self: *Result, stage: []const u8) void {
        self.* = .{ .stage = stage };
    }

    fn check(self: *Result, expected: i64, measured: i64, tolerance: u32) Error!void {
        self.expected = expected;
        self.measured = measured;
        if (@abs(measured - expected) > tolerance) return error.WrongValue;
    }

    fn refusal(self: *Result, expected: Error, measured: ?Error) Error!void {
        self.expected = @intFromError(expected);
        self.measured = if (measured) |err| @intFromError(err) else null;
        if ((measured orelse return error.WrongRefusal) != expected) return error.WrongRefusal;
    }
};

fn rng_check(result: *Result, recoveries: u32) Error!void {
    const first = hal.rng.random_u32();
    const second = hal.rng.random_u32();
    const actual = hal.rng.recovery_result().recoveries;
    result.expected = recoveries;
    result.measured = actual;
    if (actual != recoveries) return error.TrngHealth;
    if (first == second) {
        result.expected = first;
        result.measured = second;
        return error.WrongValue;
    }
}

fn measure(result: *Result, state: enum { high, low, both }) Error!adc.Sample {
    pad.set_output_enabled(false);
    const both = @intFromBool(state == .both);
    mux.modify(.{ .FUN_WPU = both, .FUN_WPD = both });
    if (state != .both) {
        pad.put(@intFromBool(state == .high));
        pad.set_output_enabled(true);
    }
    try timer.delay_ticks(100 * @as(u32, @intCast(hal.systimer.ticks_per_us())));
    const sample = try controller.read(.adc2, 4);
    result.measured = sample.code;
    return sample;
}

fn voltage(result: *Result, sample: adc.Sample, expected: i64, tolerance: u32) Error!void {
    if (sample.millivolts) |mv| try result.check(expected, mv, tolerance);
}

fn run_checks(result: *Result) Error!void {
    result.at("budget_start");
    const start = try timer.try_read();
    const recoveries = hal.rng.recovery_result().recoveries;
    result.at("rng_before");
    try rng_check(result, recoveries);
    result.at("read_before_init");
    try result.refusal(error.Unavailable, if (controller.read(.adc2, 4)) |_| null else |err| err);

    result.at("scan_before_init");
    try result.refusal(error.Unavailable, if (controller.scan(.adc2, &.{4}, 40, words[1..2], descriptors[1..2], 3000, 100_000)) null else |err| err);
    try result.refusal(error.Unavailable, if (controller.decode_scan_word(0)) |_| null else |err| err);

    result.at("init");
    try controller.init();
    result.at("second_controller");
    try result.refusal(error.Busy, if (other.init()) |_| null else |err| err);
    result.at("non_owner_read");
    try result.refusal(error.Unavailable, if (other.read(.adc2, 4)) |_| null else |err| err);

    result.at("driven_high_code");
    const high = try measure(result, .high);
    try result.check(0, high.code, 16);
    result.at("driven_high_mv");
    try voltage(result, high, 2150, 40);
    result.at("scan_adc2_high");
    try scan_check(result, .adc2, &.{4}, &.{4}, 40, 1, high);
    result.at("rng_powered");
    try rng_check(result, recoveries);

    result.at("driven_low_code");
    const low = try measure(result, .low);
    try result.check(2200, low.code, 75);
    result.at("driven_low_mv");
    try voltage(result, low, 0, 50);

    result.at("scan_adc2_low");
    try scan_check(result, .adc2, &.{4}, &.{4}, 1023, 5, low);

    result.at("both_pulls_code");
    const middle = try measure(result, .both);
    try result.check(670, middle.code, 110);
    result.at("both_pulls_mv");
    try voltage(result, middle, 1500, 120);

    result.at("scan_adc2_max_pattern");
    const pattern: [16]u3 = .{ 4, 1, 4, 0, 2, 4, 3, 5, 4, 6, 7, 4, 3, 2, 4, 1 };
    try scan_check(result, .adc2, &pattern, &pattern, 40, 1024, middle);

    result.at("adc1");
    _ = try controller.read(.adc1, 0);
    result.at("scan_adc1_single");
    try scan_check(result, .adc1, &.{0}, &.{0}, 40, 3, null);
    result.at("scan_adc1_pattern_alias");
    const aliased: *[3]u3 = @ptrCast(&descriptors[1]);
    aliased.* = .{ 3, 5, 7 };
    try scan_check(result, .adc1, aliased, &.{ 3, 5, 7 }, 40, 7, null);

    result.at("scan_refusals");
    try result.refusal(error.InvalidPeriod, if (controller.scan(.adc2, &.{4}, 39, words[1..2], descriptors[1..2], 3000, 100_000)) null else |err| err);
    try result.refusal(error.InvalidDeadline, if (controller.scan(.adc2, &.{4}, 40, words[1..2], descriptors[1..2], 80, 100_000)) null else |err| err);
    try result.refusal(error.InsufficientDescriptors, if (controller.scan(.adc2, &.{4}, 40, words[1..1025], descriptors[1..2], 50_000, 100_000)) null else |err| err);
    try result.refusal(error.InvalidFrame, if (controller.decode_scan_word(8 << 17)) |_| null else |err| err);
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try result.refusal(error.Busy, if (controller.scan(.adc2, &.{4}, 40, words[1..2], descriptors[1..2], 3000, 100_000)) null else |err| err);
        try result.refusal(error.Busy, if (controller.decode_scan_word(0)) |_| null else |err| err);
    }

    result.at("scan_timeout");
    try result.refusal(error.Timeout, if (controller.scan(.adc2, &.{4}, 1023, words[1..4], descriptors[1..2], 6000, 1)) null else |err| err);
    result.at("scan_after_timeout");
    try scan_check(result, .adc1, &.{ 2, 1 }, &.{ 2, 1 }, 40, 7, null);
    // A claimed sibling rules out a block reset, so the RX channel reset alone
    // must give the buffers back.
    result.at("scan_timeout_sibling");
    try sibling.claim(null);
    defer sibling.deinit() catch {};
    try result.refusal(error.Timeout, if (controller.scan(.adc2, &.{4}, 1023, words[1..4], descriptors[1..2], 6000, 2)) null else |err| err);
    result.at("scan_after_timeout_sibling");
    try scan_check(result, .adc1, &.{ 2, 1 }, &.{ 2, 1 }, 40, 7, null);

    result.at("scan_overflow");
    try scan_overflow(result);
    result.at("scan_after_overflow");
    const new_high = try measure(result, .high);
    try scan_check(result, .adc2, &.{ 6, 4 }, &.{ 6, 4 }, 40, 7, new_high);
    try rng_check(result, recoveries);

    result.at("deinit");
    try controller.deinit();
    result.at("read_after_deinit");
    try result.refusal(error.Unavailable, if (controller.read(.adc2, 4)) |_| null else |err| err);

    result.at("reinit");
    try controller.init();
    result.at("both_pulls_repeat_code");
    const repeat = try measure(result, .both);
    try result.check(middle.code, repeat.code, 32);
    if (middle.millivolts) |expected| {
        result.at("both_pulls_repeat_mv");
        result.expected = expected;
        try result.check(expected, repeat.millivolts orelse return error.WrongValue, 35);
    }
    result.at("scan_after_reinit");
    try scan_check(result, .adc2, &.{4}, &.{4}, 40, 3, repeat);
    result.at("final_deinit");
    try controller.deinit();
    result.at("rng_after");
    try rng_check(result, recoveries);
    result.at("budget_end");
    const elapsed = (try timer.try_read()) -% start;
    result.expected = 1_000_000;
    result.measured = @intCast(elapsed / hal.systimer.ticks_per_us());
    if (elapsed >= 1_000_000 * hal.systimer.ticks_per_us()) return error.Timeout;
}

fn cleanup(result: *Result, handle: *adc.Controller) void {
    handle.deinit() catch |err| {
        if (result.cleanup_error.len == 1) result.cleanup_error = @errorName(err);
    };
}

pub fn run() Result {
    const saved_mux = mux.read();
    const config = p.GPIO.PIN54.read();
    const route = pad.get_output_routing();
    const enabled = p.GPIO.ENABLE1.raw & pad_mask != 0;
    const level: u1 = @intFromBool(p.GPIO.OUT1.raw & pad_mask != 0);
    defer {
        pad.set_output_enabled(false);
        pad.put(level);
        pad.restore_output_routing(route);
        p.GPIO.PIN54.write(config);
        mux.write(saved_mux);
        pad.set_output_enabled(enabled);
    }
    pad.set_output_enabled(false);
    pad.apply(.{ .input_enable = true });

    var result: Result = .{};
    run_checks(&result) catch |err| {
        result.seen = @errorName(err);
        cleanup(&result, &other);
        cleanup(&result, &controller);
        return result;
    };
    return .{ .passed = true, .stage = "complete" };
}
