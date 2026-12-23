//! No-wire ADC qualification on the Waveshare ESP32-S31-Zero.
const microzig = @import("microzig");
const hal = microzig.hal;
const adc = hal.adc;
const p = microzig.chip.peripherals;
const pad = hal.gpio.num(54);
const mux = &p.IO_MUX.GPIO54;
const pad_mask = 1 << (54 - 32);
const timer = hal.systimer.unit(0);
const Error = adc.Error || error{ WrongValue, WrongRefusal, TrngHealth };
var controller: adc.Controller = .{};
var other: adc.Controller = .{};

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
    result.at("rng_powered");
    try rng_check(result, recoveries);

    result.at("driven_low_code");
    const low = try measure(result, .low);
    try result.check(2200, low.code, 75);
    result.at("driven_low_mv");
    try voltage(result, low, 0, 50);

    result.at("both_pulls_code");
    const middle = try measure(result, .both);
    try result.check(670, middle.code, 110);
    result.at("both_pulls_mv");
    try voltage(result, middle, 1500, 120);

    result.at("adc1");
    _ = try controller.read(.adc1, 0);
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
