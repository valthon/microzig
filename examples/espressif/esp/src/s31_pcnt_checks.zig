//! No-wire pulse counter qualification on the Waveshare ESP32-S31-Zero.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const p = microzig.chip.peripherals;
const pcnt = hal.pcnt;
const systimer = hal.systimer;

const pad_a = hal.gpio.num(35);
const pad_b = hal.gpio.num(54);
const test_units = [_]u2{ 0, 3 };
const filter_ns = 19_000;
const Error = pcnt.Error || error{ WrongCount, WrongEvent, WrongRefusal };
var group0: pcnt.Group(.pcnt0) = .{};
var group1: pcnt.Group(.pcnt1) = .{};

const rising: pcnt.Channel = .{ .signal = .{ .pin = pad_a }, .rising = .increment };
const increment: pcnt.Config = .{ .channels = .{ rising, null } };

pub const Result = struct {
    passed: bool = false,
    stage: []const u8 = "init",
    seen: []const u8 = "-",
    group: u1 = 0,
    unit: u2 = 0,
    expected: ?i16 = null,
    measured: ?i16 = null,

    fn at(self: *Result, group: u1, unit: u2, stage: []const u8) void {
        self.* = .{ .group = group, .unit = unit, .stage = stage };
    }

    fn check(self: *Result, group: anytype, count: i16, event: ?pcnt.Event) Error!void {
        self.expected = count;
        self.measured = try group.count(self.unit);
        const measured_event = try group.take_event(self.unit);
        if (self.measured.? != count) return error.WrongCount;
        if (!std.meta.eql(measured_event, event)) return error.WrongEvent;
        if (event != null and try group.take_event(self.unit) != null) return error.WrongEvent;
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

const signals = hal.gpio.signals.input;
const route_bases = [_]hal.gpio.InputSignal{
    signals.pcnt0_sig_ch0_in0,  signals.pcnt0_sig_ch1_in0,
    signals.pcnt0_ctrl_ch0_in0, signals.pcnt0_ctrl_ch1_in0,
    signals.pcnt0_rst_in0,      signals.pcnt1_sig_ch0_in0,
    signals.pcnt1_sig_ch1_in0,  signals.pcnt1_ctrl_ch0_in0,
    signals.pcnt1_ctrl_ch1_in0, signals.pcnt1_rst_in0,
};

fn input_route(comptime base: hal.gpio.InputSignal, comptime unit: u2) *volatile u32 {
    return &@field(p.GPIO, std.fmt.comptimePrint("FUNC{d}_IN_SEL_CFG", .{@as(u8, @backingInt(base)) + unit})).raw;
}

fn pause(us: u32) error{Timeout}!void {
    try systimer.unit(0).delay_ticks(us * @as(u32, @intCast(systimer.ticks_per_us())));
}

fn drive(pad: hal.gpio.Pin, level: u1) error{Timeout}!void {
    pad.put(level);
    try pause(3);
}

fn pulses(n: usize) error{Timeout}!void {
    for (0..n) |_| {
        try drive(pad_a, 1);
        try drive(pad_a, 0);
    }
}

fn short_pulse() void {
    pad_a.put(1);
    pad_a.put(0);
}

fn refused(expected: pcnt.Error, operation: pcnt.Error!void) Error!void {
    if (operation) |_| return error.WrongRefusal else |err| {
        if (err != expected) return err;
    }
}

fn watchpoints(result: *Result, group: anytype, id: u1, unit: u2) Error!void {
    result.at(id, unit, "unconfigured");
    try refused(error.Unavailable, group.start(unit));

    var config = increment;
    config.low_limit = -5;
    config.high_limit = 5;
    config.thresholds = .{ 3, -3 };
    result.at(id, unit, "configure_up");
    try drive(pad_a, 0);
    try group.configure(unit, config);

    result.at(id, unit, "invalid_config");
    var invalid = config;
    invalid.thresholds[0] = 5;
    try refused(error.InvalidConfig, group.configure(unit, invalid));

    result.at(id, unit, "masked_config");
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try refused(error.Busy, group.configure(unit, .{}));
    }
    result.at(id, unit, "threshold_config");
    {
        const interrupt = microzig.cpu.interrupt;
        const previous = interrupt.get_priority_threshold();
        interrupt.set_priority_threshold(.highest);
        defer interrupt.set_priority_threshold(previous);
        try refused(error.Busy, group.configure(unit, .{}));
    }
    result.at(id, unit, "running_refusals");
    try group.start(unit);
    try group.start(unit);
    try refused(error.Busy, group.configure(unit, .{}));
    try refused(error.Busy, group.deinit());

    result.at(id, unit, "before_threshold");
    try pulses(2);
    try result.check(group, 2, null);
    result.at(id, unit, "threshold_after_stop");
    try pulses(1);
    try group.stop(unit);
    try group.stop(unit);
    try pulses(2);
    try result.check(group, 3, .{ .threshold0 = true });

    result.at(id, unit, "restart");
    try group.start(unit);
    try pulses(1);
    try result.check(group, 4, null);
    result.at(id, unit, "high_limit");
    try pulses(1);
    try result.check(group, 0, .{ .high_limit = true, .zero = true });

    result.at(id, unit, "latest_event");
    try pulses(6);
    try result.check(group, 1, .{ .high_limit = true, .zero = true });

    result.at(id, unit, "clear_nonzero");
    try group.clear(unit);
    try result.check(group, 0, null);
    result.at(id, unit, "clear_pending_threshold");
    try pulses(3);
    try group.clear(unit);
    try result.check(group, 0, .{ .threshold0 = true });
    try group.stop(unit);

    result.at(id, unit, "low_threshold");
    config.channels[0].?.rising = .decrement;
    try group.configure(unit, config);
    try group.start(unit);
    try pulses(3);
    try result.check(group, -3, .{ .threshold1 = true });
    result.at(id, unit, "low_limit");
    try pulses(2);
    try result.check(group, 0, .{ .low_limit = true, .zero = true });

    result.at(id, unit, "clear_after_stop");
    try pulses(1);
    try group.stop(unit);
    try result.check(group, -1, null);
    try group.clear(unit);
    try result.check(group, 0, null);
}

fn control_and_quadrature(result: *Result, group: anytype, id: u1, unit: u2) Error!void {
    result.at(id, unit, "control_keep");
    try drive(pad_b, 1);
    var config = increment;
    config.channels[0].?.control = .{ .input = .{ .pin = pad_b }, .low = .invert };
    try group.configure(unit, config);
    try group.start(unit);
    try pulses(1);
    try result.check(group, 1, null);
    result.at(id, unit, "control_invert_zero");
    try drive(pad_b, 0);
    try pulses(1);
    try result.check(group, 0, .{ .zero = true });
    try group.stop(unit);

    result.at(id, unit, "control_hold");
    config.channels[0].?.control.?.high = .hold;
    try drive(pad_b, 1);
    try group.configure(unit, config);
    try group.start(unit);
    try pulses(2);
    try result.check(group, 0, null);
    result.at(id, unit, "control_release");
    try drive(pad_b, 0);
    try pulses(2);
    try result.check(group, -2, null);
    try group.stop(unit);

    result.at(id, unit, "quadrature_forward");
    config.channels = .{
        .{ .signal = .{ .pin = pad_a }, .rising = .decrement, .falling = .increment, .control = .{ .input = .{ .pin = pad_b }, .low = .invert } },
        .{ .signal = .{ .pin = pad_b }, .rising = .increment, .falling = .decrement, .control = .{ .input = .{ .pin = pad_a }, .low = .invert } },
    };
    try group.configure(unit, config);
    try group.start(unit);
    try drive(pad_a, 1);
    try drive(pad_b, 1);
    try drive(pad_a, 0);
    try drive(pad_b, 0);
    try result.check(group, 4, null);

    result.at(id, unit, "quadrature_reverse");
    try group.clear(unit);
    try drive(pad_b, 1);
    try drive(pad_a, 1);
    try drive(pad_b, 0);
    try drive(pad_a, 0);
    try result.check(group, -4, null);
    try group.stop(unit);

    result.at(id, unit, "remove_control");
    try group.configure(unit, increment);
    try group.start(unit);
    try pulses(1);
    try result.check(group, 1, null);
    result.at(id, unit, "remove_channel");
    try drive(pad_b, 1);
    try result.check(group, 1, null);
    try drive(pad_b, 0);
    try result.check(group, 1, null);
    try group.stop(unit);
}

fn filters(result: *Result, group: anytype, id: u1, unit: u2) Error!void {
    // The same pulse must count without the filter.
    result.at(id, unit, "unfiltered_pulse");
    var config = increment;
    try group.configure(unit, config);
    try group.start(unit);
    short_pulse();
    try result.check(group, 1, null);
    try group.stop(unit);

    result.at(id, unit, "short_pulse");
    config.filter_ns = filter_ns;
    try group.configure(unit, config);
    try group.start(unit);
    short_pulse();
    try pause(40);
    try result.check(group, 0, null);

    result.at(id, unit, "long_pulse");
    pad_a.put(1);
    try pause(40);
    pad_a.put(0);
    try pause(40);
    try result.check(group, 1, null);
    try group.stop(unit);

    result.at(id, unit, "settle_low");
    try drive(pad_b, 1);
    config.thresholds = .{ 1, null };
    config.channels[0].?.falling = .increment;
    try group.configure(unit, config);
    try pause(40);
    for ([_]hal.gpio.Pin{ pad_b, pad_a }, [_][]const u8{ "startup_high", "startup_low" }) |pad, stage| {
        result.at(id, unit, stage);
        config.channels[0].?.signal.pin = pad;
        try group.configure(unit, config);
        try group.start(unit);
        try pause(40);
        try result.check(group, 0, null);
        try group.stop(unit);
    }

    result.at(id, unit, "filtered_watchpoint");
    try group.start(unit);
    pad_a.put(1);
    try pause(40);
    try result.check(group, 1, .{ .threshold0 = true });
    pad_a.put(0);
    try pause(40);
    try result.check(group, 2, null);
    try group.stop(unit);
}

fn exercise(result: *Result, group: anytype, id: u1) Error!void {
    var duplicate: @TypeOf(group.*) = .{};
    result.at(id, 0, "duplicate_owner");
    try refused(error.Busy, duplicate.init());
    try duplicate.deinit();
    for (test_units) |unit| {
        try watchpoints(result, group, id, unit);
        try control_and_quadrature(result, group, id, unit);
        try filters(result, group, id, unit);
    }
}

fn qualify(result: *Result) Error!void {
    try group0.init();
    result.at(1, 0, "init");
    try group1.init();
    try exercise(result, &group0, 0);
    try exercise(result, &group1, 1);

    result.at(0, 3, "shared_gate");
    var other_lease: hal.clocks.PeripheralLease = .{};
    try other_lease.claim(.pcnt0, .apb);
    const deinit = group0.deinit();
    try other_lease.deinit();
    try refused(error.Busy, deinit);

    result.at(0, 3, "sibling_before_release");
    try group0.configure(3, increment);
    try group0.start(3);
    try pulses(1);
    try result.check(&group0, 1, null);
    result.at(1, 3, "deinit");
    try group1.deinit();
    result.at(0, 3, "sibling_after_release");
    try pulses(1);
    try result.check(&group0, 2, null);
}

fn cleanup(result: *Result, group: anytype, id: u1) void {
    for (test_units) |unit| group.stop(unit) catch |err| {
        if (err != error.Unavailable and std.mem.eql(u8, result.seen, "-")) {
            result.at(id, unit, "cleanup_stop");
            result.seen = @errorName(err);
        }
    };
    group.deinit() catch |err| {
        if (std.mem.eql(u8, result.seen, "-")) {
            result.at(id, 0, "cleanup_deinit");
            result.seen = @errorName(err);
        }
    };
}

pub fn run() Result {
    var result: Result = .{};
    const saved0 = PadState.save(35);
    const saved1 = PadState.save(54);
    var routes: [route_bases.len][test_units.len]u32 = undefined;
    inline for (route_bases, 0..) |base, i| {
        inline for (test_units, 0..) |unit, j| routes[i][j] = input_route(base, unit).*;
    }
    defer {
        inline for (route_bases, 0..) |base, i| {
            inline for (test_units, 0..) |unit, j| input_route(base, unit).* = routes[i][j];
        }
        saved0.restore(35);
        saved1.restore(54);
    }

    for ([_]hal.gpio.Pin{ pad_a, pad_b }) |pad| {
        pad.set_output_enabled(false);
        pad.put(0);
        pad.apply(.{ .output_enable = true, .input_enable = true });
    }
    qualify(&result) catch |err| {
        result.seen = @errorName(err);
    };
    cleanup(&result, &group1, 1);
    cleanup(&result, &group0, 0);
    result.passed = std.mem.eql(u8, result.seen, "-");
    if (result.passed) result.stage = "done";
    return result;
}
