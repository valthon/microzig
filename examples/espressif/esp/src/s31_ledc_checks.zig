//! No-wire PWM qualification on the Waveshare ESP32-S31-Zero.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const p = microzig.chip.peripherals;
const ledc = hal.ledc;
const rmt = hal.rmt;
const systimer = hal.systimer;

const pad0 = hal.gpio.num(35);
const pad1 = hal.gpio.num(54);
const rx_signal = hal.gpio.signals.input.rmt_sig_in0;
const wait_limit = 10_000_000;
/// CHnSTATUS MEM_FULL.
const mem_full = 1 << 26;
const CaptureError = error{ Deadline, WrongLevel, WrongWidth, WrongCompletion };

var group0: ledc.Group(.ledc0) = .{};
var group1: ledc.Group(.ledc1) = .{};
var receiver: rmt.Group = .{};
var rx: rmt.Rx = .{};
var items: [rmt.block_words]rmt.Item = undefined;

pub const Result = struct {
    passed: bool = false,
    stage: []const u8 = "rmt_init",
    /// Error returned at `stage`.
    seen: []const u8 = "-",
    group: u1 = 0,
    expected: u32 = 0,
    measured: u32 = 0,

    fn at(self: *Result, group: u1, stage: []const u8) void {
        self.* = .{ .group = group, .stage = stage };
    }
};

const PadState = struct {
    mux: u32,
    config: u32,
    route: u32,
    enabled: bool,
    level: u1,

    fn save(comptime pin: u6) PadState {
        const mask = @as(u32, 1) << @as(u5, @intCast(pin - 32));
        return .{
            .mux = @field(p.IO_MUX, if (pin == 35) "GPIO35" else "GPIO54").raw,
            .config = @field(p.GPIO, if (pin == 35) "PIN35" else "PIN54").raw,
            .route = hal.gpio.num(pin).get_output_routing().raw,
            .enabled = p.GPIO.ENABLE1.raw & mask != 0,
            .level = @intFromBool(p.GPIO.OUT1.raw & mask != 0),
        };
    }

    fn restore(self: PadState, comptime pin: u6) void {
        const pad = hal.gpio.num(pin);
        pad.set_output_enabled(false);
        pad.put(self.level);
        pad.restore_output_routing(.{ .raw = self.route });
        @field(p.GPIO, if (pin == 35) "PIN35" else "PIN54").raw = self.config;
        @field(p.IO_MUX, if (pin == 35) "GPIO35" else "GPIO54").raw = self.mux;
        pad.set_output_enabled(self.enabled);
    }
};

fn pause(us: u32) CaptureError!void {
    const start = systimer.unit(0).try_read() catch return error.Deadline;
    const ticks = @as(u52, us) * systimer.ticks_per_us();
    for (0..wait_limit) |_| {
        const now = systimer.unit(0).try_read() catch return error.Deadline;
        if (now -% start >= ticks) return;
    }
    return error.Deadline;
}

fn arm(pin: hal.gpio.Pin) rmt.Error!u64 {
    pin.connect_input_to_peripheral(.{ .signal = rx_signal });
    return rx.start(&items);
}

const Widths = struct { high: u15, low: u15 };

fn measure(result: *Result, generation: u64, widths: Widths, first_high: bool) (rmt.Error || CaptureError)!void {
    result.expected = widths.high;
    const start = systimer.unit(0).try_read() catch return error.Deadline;
    // A running waveform fills the block without ending reception.
    for (0..wait_limit) |_| {
        if ((try rx.diagnostics()).channel_status & mem_full != 0) break;
        const now = systimer.unit(0).try_read() catch return error.Deadline;
        if (now -% start >= 100_000 * systimer.ticks_per_us()) return error.Deadline;
    } else return error.Deadline;
    try rx.stop(10_000, wait_limit);
    const completion = (try rx.poll()) orelse return error.WrongCompletion;
    // An idle END that latches while RX stops reports a full block as failed;
    // its widths are as good as those of a stopped one.
    if (completion.generation != generation or completion.items != rmt.block_words)
        return error.WrongCompletion;

    var previous: ?u1 = null;
    for (items, 0..) |item, i| {
        for ([_]u15{ item.duration0, item.duration1 }, [_]u1{ item.level0, item.level1 }, 0..) |width, level, half| {
            if (i == 0 and half == 0 and (!first_high or level == 0)) {
                previous = level;
                continue;
            }
            result.expected = if (level == 1) widths.high else widths.low;
            result.measured = width;
            if (previous == level) return error.WrongLevel;
            const delta = @as(i32, width) - @as(i32, @intCast(result.expected));
            if (width == 0 or @abs(delta) > 2) return error.WrongWidth;
            previous = level;
        }
    }
}

fn check_level(result: *Result, pin: hal.gpio.Pin, expected: u1) CaptureError!void {
    result.expected = expected;
    result.measured = pin.read();
    if (result.measured != expected) return error.WrongLevel;
}

/// The pad must keep `expected` for `us`, longer than a PWM period.
fn hold_level(result: *Result, pin: hal.gpio.Pin, expected: u1, us: u32) CaptureError!void {
    const start = systimer.unit(0).try_read() catch return error.Deadline;
    const ticks = @as(u52, us) * systimer.ticks_per_us();
    for (0..wait_limit) |_| {
        try check_level(result, pin, expected);
        const now = systimer.unit(0).try_read() catch return error.Deadline;
        if (now -% start >= ticks) return;
    }
    return error.Deadline;
}

fn endpoints(result: *Result, group: anytype, id: u1, pin: hal.gpio.Pin, channel: u3, resolution: u5, settle_us: u32) (ledc.Error || CaptureError)!void {
    result.at(id, if (channel == 0) "zero" else "zero_wide");
    try group.set_duty(channel, 0);
    try pause(settle_us);
    try hold_level(result, pin, 0, settle_us);
    result.at(id, if (channel == 0) "full" else "full_wide");
    try group.set_duty(channel, @as(u32, 1) << resolution);
    try pause(settle_us);
    try hold_level(result, pin, 1, settle_us);
}

/// Start channel 1 at the first moment the driver allows it, at most two
/// periods of the slow timer after its stop.
fn restart(group: anytype, config: ledc.StartConfig) (ledc.Error || CaptureError)!void {
    const start = systimer.unit(0).try_read() catch return error.Deadline;
    for (0..wait_limit) |_| {
        if (group.start(1, config)) |_| return else |err| if (err != error.Busy) return err;
        const now = systimer.unit(0).try_read() catch return error.Deadline;
        if (now -% start >= 110_000 * systimer.ticks_per_us()) break;
    }
    return error.Deadline;
}

fn exercise(result: *Result, group: anytype, id: u1, pin: hal.gpio.Pin, idle: u1, config: ledc.TimerConfig, period: u15) (ledc.Error || rmt.Error || CaptureError)!void {
    const quarter = @as(u32, 1) << (config.resolution - 2);
    result.at(id, "live_duty");
    try group.set_duty(0, quarter * 3);
    try pause(2500);
    try measure(result, try arm(pin), .{ .high = period / 4 * 3, .low = period / 4 }, false);
    result.at(id, "duty_twice");
    try group.set_duty(0, quarter);
    try group.set_duty(0, quarter * 2);
    try pause(2500);
    try measure(result, try arm(pin), .{ .high = period / 2, .low = period / 2 }, false);
    result.at(id, "retune_busy");
    if (group.configure_timer(0, config)) |_| return error.WrongCompletion else |err| if (err != error.Busy) return err;

    try endpoints(result, group, id, pin, 0, config.resolution, 2500);
    if (idle == 1) {
        result.at(id, "before_stop");
        try group.set_duty(0, 0);
        try pause(2500);
        try check_level(result, pin, 0);
    }
    result.at(id, "stop_level");
    try group.stop(0);
    try check_level(result, pin, idle);

    result.at(id, "retune");
    // A channel new to the timer starts while the old period still runs. A low
    // starting pad makes the first captured high a complete pulse.
    try group.configure_timer(0, .{ .frequency_hz = 20_000, .resolution = 6 });
    pin.put(0);
    const generation = try arm(pin);
    try group.start(2, .{ .timer = 0, .pin = pin, .duty = 16, .idle_level = 0 });
    try measure(result, generation, .{ .high = 25, .low = 75 }, true);
    try group.stop(2);

    result.at(id, "wide_start");
    try group.configure_timer(1, .{ .frequency_hz = 38, .resolution = 20 });
    try group.start(1, .{ .timer = 1, .pin = pin, .duty = 0, .idle_level = idle });
    try endpoints(result, group, id, pin, 1, 20, 55_000);
    result.at(id, "wide_stop");
    try group.stop(1);

    // One tick of this timer takes 24 us, so a restart that comes before the
    // rollover shows the old full duty on the pad.
    result.at(id, "restart_full");
    const slow: ledc.StartConfig = .{ .timer = 1, .pin = pin, .duty = 1 << 11, .idle_level = 0 };
    try group.configure_timer(1, .{ .frequency_hz = 20, .resolution = 11 });
    pin.set_interrupt_type(.rising_edge);
    pin.clear_interrupt();
    try restart(group, slow);
    try pause(110_000);
    try check_level(result, pin, 1);
    // The latch must see this edge, or it proves nothing below.
    if (!pin.interrupt_status()) return error.WrongLevel;
    pin.clear_interrupt();
    result.at(id, "restart_busy");
    // Stop while an earlier duty change is most likely still in its period.
    try group.set_duty(1, slow.duty);
    try pause(60_000);
    try group.stop(1);
    var zero = slow;
    zero.duty = 0;
    if (group.start(1, zero)) |_| return error.WrongCompletion else |err| if (err != error.Busy) return err;
    result.at(id, "restart_zero");
    try restart(group, zero);
    try hold_level(result, pin, 0, 110_000);
    if (pin.interrupt_status()) return error.WrongLevel;
    pin.set_interrupt_type(.disabled);
    try group.stop(1);

    // Here a stop completes within a few instructions of its request.
    result.at(id, "restart_fast");
    try group.configure_timer(1, .{ .frequency_hz = 5_000_000, .resolution = 3 });
    try pause(110_000);
    for (0..100) |_| {
        try group.start(1, .{ .timer = 1, .pin = pin, .duty = 4 });
        try group.stop(1);
        try pause(5);
    }

    // The end of an earlier duty change must not pass for the stop. The varying
    // delay spreads the stops over the timer period.
    result.at(id, "restart_after_duty");
    try group.configure_timer(1, .{ .frequency_hz = 100_000, .resolution = 8 });
    try pause(20);
    const full: ledc.StartConfig = .{ .timer = 1, .pin = pin, .duty = 1 << 8, .idle_level = 0 };
    zero = full;
    zero.duty = 0;
    pin.set_interrupt_type(.rising_edge);
    for (0..4000) |trial| {
        try restart(group, full);
        try pause(25);
        try group.set_duty(1, full.duty);
        try pause(10);
        for (0..trial % 400) |_| std.atomic.spinLoopHint();
        try group.stop(1);
        pin.clear_interrupt();
        try restart(group, zero);
        try pause(15);
        if (pin.interrupt_status()) {
            result.measured = trial;
            return error.WrongLevel;
        }
        try group.stop(1);
    }
    pin.set_interrupt_type(.disabled);
}

fn cleanup_failure(result: *Result, id: u1, stage: []const u8) void {
    if (result.passed) result.at(id, stage);
}

fn release(result: *Result, group: anytype, id: u1) void {
    for (0..4) |channel| group.stop(@intCast(channel)) catch cleanup_failure(result, id, "stop");
    group.deinit() catch cleanup_failure(result, id, "deinit");
}

fn clean_rx(result: *Result) void {
    rx.stop(10_000, wait_limit) catch {
        cleanup_failure(result, result.group, "rx_stop");
        rx.recover() catch cleanup_failure(result, result.group, "rx_recover");
    };
    _ = rx.poll() catch poll: {
        cleanup_failure(result, result.group, "rx_poll");
        break :poll null;
    };
    rx.deinit() catch cleanup_failure(result, result.group, "rx_deinit");
}

pub fn run() Result {
    var result: Result = .{};
    const saved0 = PadState.save(35);
    const saved1 = PadState.save(54);
    const input_route = p.GPIO.FUNC246_IN_SEL_CFG.raw;
    defer {
        p.GPIO.FUNC246_IN_SEL_CFG.raw = input_route;
        saved0.restore(35);
        saved1.restore(54);
    }
    pad0.set_input_enabled(true);
    pad1.set_input_enabled(true);
    pad0.set_input_filter_enabled(false);
    pad1.set_input_filter_enabled(false);
    qualify(&result) catch |err| {
        result.seen = @errorName(err);
    };
    return result;
}

fn qualify(result: *Result) (ledc.Error || rmt.Error || CaptureError)!void {
    try receiver.init(null);
    defer receiver.deinit() catch cleanup_failure(result, result.group, "rmt_deinit");
    result.at(0, "rx_claim");
    try rx.claim(&receiver, 0, .{ .divider = 20, .idle_threshold = 5000 });
    defer clean_rx(result);

    result.at(0, "init");
    try group0.init();
    defer release(result, &group0, 0);
    result.at(1, "init");
    try group1.init();
    var group1_owned = true;
    defer if (group1_owned) release(result, &group1, 1);

    const integer: ledc.TimerConfig = .{ .frequency_hz = 25_000, .resolution = 6 };
    const fractional: ledc.TimerConfig = .{ .frequency_hz = 1000, .resolution = 10 };
    result.at(0, "integer");
    try group0.configure_timer(0, integer);
    try group0.start(0, .{ .timer = 0, .pin = pad0, .duty = 16 });
    result.at(1, "fractional");
    try group1.configure_timer(0, fractional);
    try group1.start(0, .{ .timer = 0, .pin = pad1, .duty = 256, .idle_level = 1 });
    try pause(2500);
    try measure(result, try arm(pad1), .{ .high = 500, .low = 1500 }, false);
    result.at(0, "integer");
    try measure(result, try arm(pad0), .{ .high = 20, .low = 60 }, false);

    result.at(0, "pad_busy");
    if (group0.start(1, .{ .timer = 0, .pin = pad1, .duty = 16 })) |_| return error.WrongCompletion else |err| if (err != error.Busy) return err;

    try exercise(result, &group1, 1, pad1, 1, fractional, 2000);
    // Group 0 is captured while group 1 is released.
    result.at(0, "group_isolation");
    const isolation = try arm(pad0);
    result.at(1, "deinit");
    try group1.deinit();
    group1_owned = false;
    result.at(0, "group_isolation");
    try measure(result, isolation, .{ .high = 20, .low = 60 }, false);
    try exercise(result, &group0, 0, pad0, 0, integer, 80);

    result.at(0, "shared_timer");
    try group0.start(0, .{ .timer = 0, .pin = pad0, .duty = 16 });
    try group0.start(3, .{ .timer = 0, .pin = pad1, .duty = 32 });
    try pause(2500);
    const sibling = try arm(pad1);
    try group0.stop(0);
    try measure(result, sibling, .{ .high = 50, .low = 50 }, false);
    result.passed = true;
    result.stage = "done";
}
