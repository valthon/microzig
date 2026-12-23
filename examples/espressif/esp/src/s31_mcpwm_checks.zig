//! No-wire MCPWM qualification on the Waveshare ESP32-S31-Zero.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const p = microzig.chip.peripherals;
const mcpwm = hal.mcpwm;
const pcnt = hal.pcnt;
const systimer = hal.systimer;
const input = hal.gpio.signals.input;

const pads = [2]hal.gpio.Pin{ hal.gpio.num(35), hal.gpio.num(54) };
const channels = [2]mcpwm.Channel{ .channel0, .channel1 };
const routes = [_]hal.gpio.InputSignal{
    input.pwm0_cap0_pad_in,   input.pwm0_cap1_pad_in,   input.pwm0_f0_pad_in,
    input.pwm3_cap0_pad_in,   input.pwm3_cap1_pad_in,   input.pwm3_f2_pad_in,
    input.pcnt0_sig_ch0_in0,  input.pcnt0_sig_ch1_in0,  input.pcnt0_ctrl_ch0_in0,
    input.pcnt0_ctrl_ch1_in0, input.pcnt0_rst_in0,      input.pcnt0_sig_ch0_in1,
    input.pcnt0_sig_ch1_in1,  input.pcnt0_ctrl_ch0_in1, input.pcnt0_ctrl_ch1_in1,
    input.pcnt0_rst_in1,
};

const period = 256;
const divider = 256;
const period_ticks = period * divider;
const period_us = (period_ticks + 39) / 40;
const Error = mcpwm.Error || pcnt.Error || error{ Timeout, WrongValue, WrongRefusal };
var counters: pcnt.Group(.pcnt0) = .{};
var group0: mcpwm.Group(.mcpwm0) = .{};
var group3: mcpwm.Group(.mcpwm3) = .{};

pub const Result = struct {
    passed: bool = false,
    stage: []const u8 = "init",
    seen: []const u8 = "-",
    group: u2 = 0,
    unit: u2 = 0,
    expected: ?i64 = null,
    measured: ?i64 = null,

    fn at(self: *Result, group: u2, unit: mcpwm.Unit, stage: []const u8) void {
        self.* = .{ .group = group, .unit = @backingInt(unit), .stage = stage };
    }

    fn check(self: *Result, expected: i64, measured: i64, tolerance: u32) Error!void {
        self.expected = expected;
        self.measured = measured;
        if (@abs(measured - expected) > tolerance) return error.WrongValue;
    }
};

const PadState = struct {
    mux: u32,
    config: u32,
    route: hal.gpio.Pin.OutputRouting,
    enabled: bool,
    level: u1,

    fn save(comptime pin: u6) PadState {
        const mask = @as(u32, 1) << @as(u5, @intCast(pin - 32));
        return .{
            .mux = @field(p.IO_MUX, if (pin == 35) "GPIO35" else "GPIO54").raw,
            .config = @field(p.GPIO, if (pin == 35) "PIN35" else "PIN54").raw,
            .route = hal.gpio.num(pin).get_output_routing(),
            .enabled = p.GPIO.ENABLE1.raw & mask != 0,
            .level = @intFromBool(p.GPIO.OUT1.raw & mask != 0),
        };
    }

    fn restore(self: PadState, comptime pin: u6) void {
        const pad = hal.gpio.num(pin);
        pad.set_output_enabled(false);
        pad.put(self.level);
        pad.restore_output_routing(self.route);
        @field(p.GPIO, if (pin == 35) "PIN35" else "PIN54").write_raw(self.config);
        @field(p.IO_MUX, if (pin == 35) "GPIO35" else "GPIO54").write_raw(self.mux);
        pad.set_output_enabled(self.enabled);
    }
};

fn route(comptime signal: hal.gpio.InputSignal) *volatile u32 {
    return &@field(p.GPIO, std.fmt.comptimePrint("FUNC{d}_IN_SEL_CFG", .{@backingInt(signal)})).raw;
}

fn ticks(us: u32) u32 {
    return us * @as(u32, @intCast(systimer.ticks_per_us()));
}

fn now() error{Timeout}!u52 {
    return systimer.unit(0).try_read();
}

fn pause(us: u32) Error!void {
    try systimer.unit(0).delay_ticks(ticks(us));
}

fn count() Error![2]i16 {
    return .{ try counters.count(0), try counters.count(1) };
}

fn edges(result: *Result, before: [2]i16, expected: [2]i16) Error!void {
    const after = try count();
    for (before, after, expected) |old, new, want| try result.check(want, new - old, 0);
}

fn levels(result: *Result, a: u1, b: u1) Error!void {
    try result.check(@as(u2, a) | (@as(u2, b) << 1), @as(u2, pads[0].read()) | (@as(u2, pads[1].read()) << 1), 0);
}

fn phase(comptime timer: anytype, result: *Result, target: u16, slack: u16) Error!void {
    const begin = try now();
    result.expected = target;
    for (0..ticks(2 * period_us)) |_| {
        const value = timer.read().TIMER_VALUE;
        result.measured = value;
        if (value -% target <= slack) return;
        if (try now() -% begin >= ticks(2 * period_us)) break;
    }
    return error.Timeout;
}

fn arm(group: anytype, mode: mcpwm.Edges) Error!void {
    for (channels, pads) |channel, pad|
        try group.configure_capture(channel, .{ .pin = pad, .edges = mode });
}

fn next_pair(result: *Result, group: anytype, wanted: mcpwm.Edge) Error![2]u32 {
    var values: [2]?u32 = @splat(null);
    const begin = try now();
    result.expected = @backingInt(wanted);
    result.measured = null;
    for (0..ticks(2 * period_us)) |_| {
        for (channels, &values) |channel, *value| {
            if (value.* != null) continue;
            const sample = try group.read_capture(channel) orelse continue;
            try result.check(@backingInt(wanted), @backingInt(sample.edge), 0);
            value.* = sample.value;
        }
        if (values[0] != null and values[1] != null) return .{ values[0].?, values[1].? };
        if (try now() -% begin >= ticks(2 * period_us)) break;
    }
    return error.Timeout;
}

fn refused(result: *Result, expected: mcpwm.Error, operation: mcpwm.Error!void) Error!void {
    result.expected = @intFromError(expected);
    result.measured = 0;
    if (operation) |_| return error.WrongRefusal else |err| {
        result.measured = @intFromError(err);
        if (err != expected) return error.WrongRefusal;
    }
}

// Observe both channels independently: calibrate the first interval against
// the starting phase, then use capture timestamps for each pulse.
fn first_pulses(result: *Result, comptime timer: anytype, group: anytype, unit: mcpwm.Unit, idle: u1, target: u16, duties: mcpwm.Duties) Error!void {
    try arm(group, .both);
    try phase(timer, result, target, 1);
    const before = try count();
    const start_phase = timer.read().TIMER_VALUE;
    const start_time = try now();
    try group.start(unit, duties);
    const first: mcpwm.Edge = if (idle == 0) .rising else .falling;
    const second: mcpwm.Edge = if (idle == 0) .falling else .rising;
    const first_pair = try next_pair(result, group, first);
    const elapsed_us = (try now() -% start_time) / systimer.ticks_per_us();
    const last_duty = if (idle == 0) 0 else @max(duties.a, duties.b);
    const first_us = (@as(u32, period - start_phase) + last_duty) * divider / 40;
    try result.check(first_us, @intCast(elapsed_us), 30);
    // The time above belongs to the later edge. This ties the other one to it.
    const lag = if (idle == 0) 0 else (@as(i64, duties.b) - duties.a) * divider;
    try result.check(lag, @as(i32, @bitCast(first_pair[1] -% first_pair[0])), 8);
    const second_pair = try next_pair(result, group, second);
    const third_pair = try next_pair(result, group, first);
    for (first_pair, second_pair, third_pair, [_]u32{ duties.a, duties.b }) |x, y, z, duty| {
        const first_interval = if (idle == 0) duty else period - duty;
        try result.check(first_interval * divider, y -% x, 8);
        try result.check(period_ticks, z -% x, 8);
    }
    try edges(result, before, .{ 3, 3 });
}

fn duty_change(result: *Result, comptime timer: anytype, group: anytype, unit: mcpwm.Unit, duties: mcpwm.Duties, expected: [2]i16, a: u1, b: u1) Error!void {
    try phase(timer, result, 200, 2);
    const before = try count();
    try group.set_duty(unit, .a, duties.a);
    try group.set_duty(unit, .b, duties.b);
    try phase(timer, result, 16, 2);
    try phase(timer, result, 200, 2);
    try edges(result, before, expected);
    try levels(result, a, b);
}

// Both outputs must be low at timer phase 200.
fn pulse_widths(result: *Result, comptime timer: anytype, group: anytype, duties: mcpwm.Duties) Error!void {
    try phase(timer, result, 200, 2);
    try arm(group, .both);
    const rising = try next_pair(result, group, .rising);
    const falling = try next_pair(result, group, .falling);
    for (rising, falling, [_]u32{ duties.a, duties.b }) |start, end, duty|
        try result.check(duty * divider, end -% start, 8);
}

fn idle_for_periods(result: *Result, idle: u1) Error!void {
    const before = try count();
    try pause(2 * period_us);
    try levels(result, idle, idle);
    try edges(result, before, .{ 0, 0 });
}

fn waveforms(result: *Result, comptime id: u2, comptime timer: anytype, group: anytype, unit: mcpwm.Unit, idle: u1) Error!void {
    result.at(id, unit, "first_pulse");
    try first_pulses(result, timer, group, unit, idle, 100, .{ .a = 64, .b = 160 });

    result.at(id, unit, "partial_to_limits");
    try duty_change(result, timer, group, unit, .{ .a = 0, .b = period }, .{ 0, 1 }, 0, 1);
    result.at(id, unit, "limits_to_partial");
    try duty_change(result, timer, group, unit, .{ .a = 160, .b = 64 }, .{ 2, 1 }, 0, 0);
    try pulse_widths(result, timer, group, .{ .a = 160, .b = 64 });
    result.at(id, unit, "partial_to_swapped_limits");
    try duty_change(result, timer, group, unit, .{ .a = period, .b = 0 }, .{ 1, 0 }, 1, 0);
    result.at(id, unit, "swap_limits");
    try duty_change(result, timer, group, unit, .{ .a = 0, .b = period }, .{ 1, 1 }, 0, 1);
    result.at(id, unit, "swapped_limits_to_partial");
    try duty_change(result, timer, group, unit, .{ .a = 64, .b = 160 }, .{ 2, 1 }, 0, 0);
    try pulse_widths(result, timer, group, .{ .a = 64, .b = 160 });

    // One tick short of full: the falling edge meets the load of the next duty.
    result.at(id, unit, "partial_to_almost_full");
    try duty_change(result, timer, group, unit, .{ .a = period - 1, .b = period - 1 }, .{ 1, 1 }, 1, 1);
    result.at(id, unit, "almost_full_to_partial");
    try duty_change(result, timer, group, unit, .{ .a = 64, .b = 160 }, .{ 3, 3 }, 0, 0);

    result.at(id, unit, "stop_in_pulse");
    try phase(timer, result, if (idle == 0) 24 else 200, 2);
    try levels(result, 1 - idle, 1 - idle);
    const before_stop = try count();
    try group.stop(unit);
    try pause(3);
    try levels(result, idle, idle);
    try idle_for_periods(result, idle);
    try edges(result, before_stop, .{ 1, 1 });

    result.at(id, unit, "cancel_queued_start");
    try phase(timer, result, 96, 2);
    const before_cancel = try count();
    try group.start(unit, .{ .a = 160, .b = 64 });
    try group.stop(unit);
    try idle_for_periods(result, idle);
    try edges(result, before_cancel, .{ 0, 0 });

    result.at(id, unit, "restart_other_phase");
    try first_pulses(result, timer, group, unit, idle, 176, .{ .a = 160, .b = 64 });
    try group.stop(unit);
    try pause(5);

    result.at(id, unit, "restart_at_zero");
    const before_zero = for (0..8) |_| {
        const before = try count();
        try phase(timer, result, 0, 0);
        try group.start(unit, .{ .a = 0, .b = period });
        // Only a start that returns before the first tick exercises this case.
        if (timer.read().TIMER_VALUE == 0) break before;
        try group.stop(unit);
        try pause(3);
    } else return error.Timeout;
    try phase(timer, result, 16, 2);
    try levels(result, idle, idle);
    try pause(2 * period_us);
    try levels(result, 0, 1);
    try edges(result, before_zero, if (idle == 0) .{ 0, 1 } else .{ 1, 0 });
    try group.stop(unit);
}

fn faults(result: *Result, comptime id: u2, group: anytype, unit: mcpwm.Unit, idle: u1) Error!void {
    const pin = pads[1];
    const pwm = pin.get_output_routing();
    defer pin.restore_output_routing(pwm);
    const inactive = idle;
    const active = 1 - idle;

    result.at(id, unit, "fault_running_setup");
    const duty: u32 = if (active == 1) period else 0;
    // Qualify the brake while the PWM output on A is driving against idle.
    // B is temporarily driven by GPIO to supply the independent fault level.
    pin.put(inactive);
    pin.connect_peripheral_to_output(.{ .signal = .gpio });
    try group.start(unit, .{ .a = duty, .b = duty });
    try pause(2 * period_us);
    try levels(result, active, inactive);

    result.at(id, unit, "fault_running");
    const before_trip = try count();
    pin.put(active);
    try pause(5);
    try result.check(1, @intFromBool(try group.faulted(unit)), 0);
    try levels(result, idle, active);
    try edges(result, before_trip, .{ 1, 1 });
    try refused(result, error.Faulted, group.start(unit, .{ .a = duty, .b = duty }));

    result.at(id, unit, "fault_released");
    pin.put(inactive);
    // B stays on the GPIO here, so that it cannot trip the input again.
    try idle_for_periods(result, idle);
    pin.restore_output_routing(pwm);
    try pause(5);
    try result.check(1, @intFromBool(try group.faulted(unit)), 0);
    try idle_for_periods(result, idle);
    try refused(result, error.Faulted, group.start(unit, .{ .a = duty, .b = duty }));

    result.at(id, unit, "clear_released");
    pin.connect_peripheral_to_output(.{ .signal = .gpio });
    try group.clear_fault(unit);
    try result.check(0, @intFromBool(try group.faulted(unit)), 0);
    try idle_for_periods(result, idle);

    result.at(id, unit, "restart_after_clear");
    const before_restart = try count();
    try group.start(unit, .{ .a = duty, .b = duty });
    try pause(2 * period_us);
    try levels(result, active, inactive);
    try edges(result, before_restart, .{ 1, 0 });
    try group.stop(unit);
    try pause(5);

    result.at(id, unit, "fault_stopped");
    pin.put(active);
    try pause(5);
    try result.check(1, @intFromBool(try group.faulted(unit)), 0);
    try levels(result, idle, active);
    try refused(result, error.Faulted, group.start(unit, .{ .a = duty, .b = duty }));
    try refused(result, error.Faulted, group.clear_fault(unit));
    try result.check(1, @intFromBool(try group.faulted(unit)), 0);
    pin.put(inactive);
    try pause(5);
    try group.clear_fault(unit);
    try result.check(0, @intFromBool(try group.faulted(unit)), 0);
    try idle_for_periods(result, idle);
}

// PWM B is the output under test here, and pad A supplies the fault level.
fn brake_b(result: *Result, group: anytype, unit: mcpwm.Unit, idle: u1) Error!void {
    const active = 1 - idle;
    pads[0].put(idle);
    try group.init();
    try group.configure(unit, .{
        .divider = divider,
        .period = period,
        .idle_level = idle,
        .pads = .{ null, pads[1] },
        .fault = .{ .pin = pads[0], .active_level = active },
    });
    const duty: u32 = if (active == 1) period else 0;
    try group.start(unit, .{ .a = duty, .b = duty });
    try pause(2 * period_us);
    try levels(result, idle, active);
    const before = try count();
    pads[0].put(active);
    try pause(5);
    try result.check(1, @intFromBool(try group.faulted(unit)), 0);
    try levels(result, active, idle);
    pads[0].put(idle);
    try pause(2 * period_us);
    try levels(result, idle, idle);
    try edges(result, before, .{ 2, 1 });
    try group.stop(unit);
    try group.deinit();
}

fn selection(result: *Result, comptime id: u2, group: anytype, unit: mcpwm.Unit) Error!void {
    for (channels, pads) |channel, pin| {
        pin.put(0);
        pin.connect_peripheral_to_output(.{ .signal = .gpio });
        try group.configure_capture(channel, .{ .pin = pin, .edges = .both });
    }
    for ([_]mcpwm.Edge{ .rising, .falling }) |edge| {
        result.at(id, unit, if (edge == .rising) "capture_rising" else "capture_falling");
        const active: u1 = if (edge == .rising) 1 else 0;
        for (pads) |pin| pin.put(active);
        try pause(5);
        try arm(group, if (edge == .rising) .rising else .falling);
        const before = try count();
        for (pads, channels) |pin, channel| {
            pin.put(1 - active);
            try pause(5);
            try result.check(0, @intFromBool(try group.read_capture(channel) != null), 0);
            pin.put(active);
        }
        _ = try next_pair(result, group, edge);
        try edges(result, before, .{ 2, 2 });
    }
    result.at(id, unit, "capture_disable");
    pads[0].put(1);
    try pause(5);
    pads[0].put(0);
    try pause(5);
    try group.configure_capture(.channel0, null);
    const flags = @field(p, std.fmt.comptimePrint("MCPWM{d}", .{id})).INT_RAW.raw;
    try result.check(0, (flags >> 27) & 1, 0);
    if (group.read_capture(.channel0)) |_| return error.WrongRefusal else |err| {
        if (err != error.Unavailable) return err;
    }
    try group.configure_capture(.channel0, .{ .pin = pads[0], .edges = .both });
    try result.check(0, @intFromBool(try group.read_capture(.channel0) != null), 0);
}

fn qualify(result: *Result, comptime id: u2, comptime timer: anytype, group: anytype, unit: mcpwm.Unit, idle: u1) Error!void {
    result.at(id, unit, "configure_waveform");
    try group.init();
    try group.configure(unit, .{ .divider = divider, .period = period, .idle_level = idle, .pads = .{ pads[0], pads[1] } });
    try waveforms(result, id, timer, group, unit, idle);
    try group.deinit();

    result.at(id, unit, "configure_fault");
    try group.init();
    try group.configure(unit, .{
        .divider = divider,
        .period = period,
        .idle_level = idle,
        .pads = .{ pads[0], pads[1] },
        .fault = .{ .pin = pads[1], .active_level = 1 - idle },
    });
    try faults(result, id, group, unit, idle);
    try selection(result, id, group, unit);
    try group.deinit();

    result.at(id, unit, "fault_brakes_b");
    try brake_b(result, group, unit, idle);

    result.at(id, unit, "enable_with_active_fault");
    pads[1].put(1 - idle);
    try group.init();
    try group.configure(unit, .{
        .divider = divider,
        .period = period,
        .idle_level = idle,
        .pads = .{ pads[0], null },
        .fault = .{ .pin = pads[1], .active_level = 1 - idle },
    });
    try pause(5);
    try result.check(1, @intFromBool(try group.faulted(unit)), 0);
    try refused(result, error.Faulted, group.start(unit, .{ .a = period, .b = period }));
    // With the input released, only the hardware flag can still report the trip.
    pads[1].put(idle);
    try pause(5);
    try result.check(1, @intFromBool(try group.faulted(unit)), 0);
    try group.deinit();

    result.at(id, unit, "short_period");
    try group.init();
    try group.configure(unit, .{ .divider = 1, .period = 2, .idle_level = idle, .pads = .{ pads[0], pads[1] } });
    for (0..32) |i| {
        const a: u1 = @truncate(i);
        const b = 1 - a;
        const before = try count();
        try group.start(unit, .{ .a = @as(u32, a) * 2, .b = @as(u32, b) * 2 });
        try pause(3);
        try levels(result, a, b);
        try group.stop(unit);
        try pause(3);
        // Constants keep their exact edge totals even when capture cannot
        // resolve the timer period.
        try levels(result, idle, idle);
        try edges(result, before, .{ @as(i16, a ^ idle) * 2, @as(i16, b ^ idle) * 2 });
    }
    try group.deinit();
}

fn next_sample(result: *Result, group: anytype, channel: mcpwm.Channel, wanted: mcpwm.Edge) Error!u32 {
    const begin = try now();
    for (0..ticks(2 * period_us)) |_| {
        if (try group.read_capture(channel)) |sample| {
            try result.check(@backingInt(wanted), @backingInt(sample.edge), 0);
            return sample.value;
        }
        if (try now() -% begin >= ticks(2 * period_us)) break;
    }
    return error.Timeout;
}

fn sibling(result: *Result) Error!void {
    result.at(3, .unit2, "sibling_setup");
    try group3.init();
    try group3.configure(.unit2, .{ .divider = divider, .period = period, .pads = .{ null, pads[1] } });
    try group3.configure_capture(.channel1, .{ .pin = pads[1], .edges = .both });
    try phase(&p.MCPWM3.TIMER2_STATUS, result, 96, 2);
    try group3.start(.unit2, .{ .a = 0, .b = 64 });
    try phase(&p.MCPWM3.TIMER2_STATUS, result, 16, 2);
    const first = (try group3.read_capture(.channel1)) orelse return error.WrongValue;
    const before = try count();

    result.at(0, .unit0, "sibling_pad_conflict");
    try group0.init();
    try refused(result, error.Busy, group0.configure(.unit0, .{ .divider = divider, .period = period, .pads = .{ pads[1], null } }));
    try group0.configure(.unit0, .{ .divider = divider, .period = period, .pads = .{ pads[0], null } });

    result.at(3, .unit2, "sibling_timing");
    var previous = first.value;
    for (0..6) |i| {
        if (i < 4) {
            try group0.start(.unit0, .{ .a = period, .b = 0 });
            try group0.stop(.unit0);
        } else if (i == 4) try group0.deinit();
        const falling = try next_sample(result, &group3, .channel1, .falling);
        try result.check(64 * divider, falling -% previous, 8);
        const rising = try next_sample(result, &group3, .channel1, .rising);
        try result.check(period_ticks, rising -% previous, 8);
        previous = rising;
    }
    const after = try count();
    try result.check(12, after[1] - before[1], 0);
    try group3.stop(.unit2);
    try group3.deinit();
}

fn run_checks(result: *Result) Error!void {
    try counters.init();
    for (pads, 0..) |pad, i| {
        const unit: u2 = @intCast(i);
        try counters.configure(unit, .{
            .channels = .{ .{ .signal = .{ .pin = pad }, .rising = .increment, .falling = .increment }, null },
        });
        try counters.start(unit);
    }
    try qualify(result, 0, &p.MCPWM0.TIMER0_STATUS, &group0, .unit0, 0);
    try qualify(result, 3, &p.MCPWM3.TIMER2_STATUS, &group3, .unit2, 1);
    try sibling(result);
}

fn record_cleanup(result: *Result, group: u2, unit: mcpwm.Unit, stage: []const u8, err: Error) void {
    if (!std.mem.eql(u8, result.seen, "-")) return;
    result.at(group, unit, stage);
    result.seen = @errorName(err);
}

fn cleanup(result: *Result, group: anytype, id: u2, unit: mcpwm.Unit) void {
    group.stop(unit) catch |err| {
        if (err != error.Unavailable) record_cleanup(result, id, unit, "cleanup_stop", err);
    };
    group.deinit() catch |err| record_cleanup(result, id, unit, "cleanup_deinit", err);
}

pub fn run() Result {
    var result: Result = .{};
    const saved0 = PadState.save(35);
    const saved1 = PadState.save(54);
    var saved_routes: [routes.len]u32 = undefined;
    inline for (routes, 0..) |signal, i| saved_routes[i] = route(signal).*;
    defer {
        inline for (routes, 0..) |signal, i| route(signal).* = saved_routes[i];
        saved0.restore(35);
        saved1.restore(54);
    }

    for (pads) |pad| {
        pad.set_output_enabled(false);
        pad.put(0);
        pad.connect_peripheral_to_output(.{ .signal = .gpio });
        pad.apply(.{ .output_enable = true, .input_enable = true });
    }
    run_checks(&result) catch |err| {
        result.seen = @errorName(err);
    };
    cleanup(&result, &group0, 0, .unit0);
    cleanup(&result, &group3, 3, .unit2);
    for (0..2) |i| {
        counters.stop(@intCast(i)) catch |err| {
            if (err != error.Unavailable) record_cleanup(&result, 0, .unit0, "cleanup_counter_stop", err);
        };
    }
    counters.deinit() catch |err| record_cleanup(&result, 0, .unit0, "cleanup_counter_deinit", err);
    result.passed = std.mem.eql(u8, result.seen, "-");
    if (result.passed) result.stage = "done";
    return result;
}
