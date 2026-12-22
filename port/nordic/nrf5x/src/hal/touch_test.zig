//! Host tests of the touch measurement against a model of the pad, GPIO, GPIOTE, PPI and TIMER.
//! Time passes at every register access, and an interrupt can take any time between two of them.
const std = @import("std");
const microzig = @import("microzig");
const touch = @import("touch.zig");
const gpio = @import("gpio.zig");

const testing = std.testing;
const fixture = microzig.fixture;
const Duration = microzig.drivers.time.Duration;

const pin = gpio.num(1, 6);
const channel = 5;
const ppi_channel = 7;
const ticks_per_us = 16;

const TouchSensor = touch.Sensor(.{
    .timer = .timer2,
    .ppi = @fromBackingInt(ppi_channel),
    .gpiote = @fromBackingInt(channel),
});

/// What a measurement does to the hardware, in order.
const Action = enum {
    pull_off,
    timer_start,
    drive_high,
    marker,
    pull_up,
    watch_edge,
    connect,
    ppi_on,
    capture_release,
    ppi_off,
    fork_off,
    input,
    gpiote_off,
    timer_stop,
    timer_shutdown,
    drive_low,
};

const model = struct {
    const Outside = enum {
        resistor,
        held_high,
        held_low,
        /// A resistance so low that the pull-up does not hold the pad high.
        load,
    };

    /// What the pad is connected to besides its resistor.
    var outside: Outside = .resistor;
    /// Ticks that a charged pad stays high once nothing holds it.
    var discharge: u32 = 0;
    /// Ticks since then.
    var floating: u32 = 0;
    var high = false;
    var running = false;
    var broken_timer = false;
    var counter: u32 = 0;
    /// Ticks from START until the timer counts and captures.
    var start_delay: u32 = 0;
    var starting: u32 = 0;
    var edges: usize = 0;
    /// Event mode took the pin over while the chip drove it.
    var handed_over_driven = false;
    /// GPIOTE makes an event when it takes the pin over.
    var event_at_start = false;
    /// The pad fell although the pull-up was on.
    var fell_on_pull = false;
    /// The step at which the pad dips too shortly for software to see it.
    var dip_step: usize = 0;
    var dipped_before_release = false;
    /// Ticks an edge takes to the timer, and how many of them are left.
    var edge_latency: u32 = 0;
    var edge_due: u32 = 0;
    /// The pad falls without an event.
    var lose_event = false;
    var bounces: usize = 0;
    var steps: usize = 0;
    var interrupt_step: usize = 0;
    var interrupt_ticks: u32 = 0;
    var steal_pin_at_charge = false;
    /// The chip drove the pad low against something that held it high.
    var fought = false;
    var configured_while_running = false;
    /// The steps of the last capture of the release and of the write that let go of the pad.
    var capture_step: usize = 0;
    var release_step: usize = 0;
    var release_masked = false;
    var charge_ticks: u32 = 0;
    var actions: [32]Action = undefined;
    var action_count: usize = 0;

    const r = &fixture.timer[2];

    fn reset() void {
        fixture.reset();
        outside = .resistor;
        discharge = 1000;
        floating = 0;
        high = false;
        running = false;
        broken_timer = false;
        counter = 12345;
        start_delay = 0;
        starting = 0;
        edges = 0;
        handed_over_driven = false;
        event_at_start = false;
        fell_on_pull = false;
        dip_step = 0;
        dipped_before_release = false;
        edge_latency = 0;
        edge_due = 0;
        lose_event = false;
        bounces = 0;
        interrupt_ticks = 0;
        interrupt_step = 0;
        steal_pin_at_charge = false;
        fought = false;
        configured_while_running = false;
        begin();
        fixture.on_step = step;
        fixture.on_write = wrote;
    }

    /// Forget what the measurement before did.
    fn begin() void {
        steps = 0;
        charge_ticks = 0;
        action_count = 0;
    }

    fn log(action: Action) void {
        actions[action_count] = action;
        action_count += 1;
    }

    fn step() void {
        steps += 1;
        if (steps == interrupt_step) {
            // A masked interrupt runs when the critical section ends.
            if (fixture.masked) interrupt_step += 1 else advance(interrupt_ticks);
        }
        if (steps == dip_step and event_mode() and high) {
            dipped_before_release = pull() == 3 and fixture.ppi.CHEN.raw != 0;
            falling_edges();
        }
        advance(1);
    }

    fn advance(ticks: u32) void {
        for (0..ticks) |_| {
            if (starting != 0) {
                starting -= 1;
            } else if (running and !broken_timer) {
                counter +%= 1;
                compare();
            }
            if (edge_due != 0) {
                edge_due -= 1;
                if (edge_due == 0) falling_edges();
            }
            update_pad(true);
        }
    }

    fn compare() void {
        for (0..4) |i| {
            if (r.CC[i].raw != counter) continue;
            if (r.SHORTS.raw >> @intCast(i) & 1 != 0) counter = 0;
            if (r.SHORTS.raw >> @intCast(8 + i) & 1 != 0) running = false;
        }
    }

    fn event_mode() bool {
        const config = fixture.gpiote.CONFIG[channel].raw;
        return config & 3 == 1 and config >> 8 & 0x1f == pin.index() and config >> 13 & 1 == pin.port();
    }

    fn pull() u32 {
        return fixture.port[pin.port()].PIN_CNF[pin.index()].raw >> 2 & 3;
    }

    /// Work out the level of the pad, `tick` later if set.
    fn update_pad(tick: bool) void {
        const port = &fixture.port[pin.port()];
        const driven = port.DIR.raw & pin.mask() != 0 and !event_mode();
        const before = high;
        if (driven) {
            high = port.OUT.raw & pin.mask() != 0;
            if (high) floating = 0;
            if (outside == .held_high and !high) fought = true;
            if (outside == .held_low) high = false;
            if (high and tick) charge_ticks += 1;
        } else {
            // The pull-up holds a charged pad against its resistor. That it would also charge
            // one, slowly, is left out: the drive has to do that.
            if (outside == .resistor and pull() == 3) floating = 0 else if (tick) floating +|= 1;
            high = switch (outside) {
                .held_high => true,
                .held_low => false,
                // An internal pull is far stronger than the resistor.
                .resistor, .load => high and floating < discharge and pull() != 1,
            };
            if (handed_over_driven) high = high and floating < ticks_per_us;
        }
        const input_connected = port.PIN_CNF[pin.index()].raw >> 1 & 1 == 0;
        if (high and input_connected) port.IN.raw |= pin.mask() else port.IN.raw &= ~pin.mask();
        if (before and !high and !driven and pull() == 3) fell_on_pull = true;
        // As measured on a board: a pin that is driven when event mode takes it over can fall
        // early and without an event.
        if (before and !high and event_mode() and !handed_over_driven and !lose_event) {
            edge_due = edge_latency;
            if (edge_latency == 0) falling_edges();
        }
    }

    fn falling_edges() void {
        for (0..1 + bounces) |_| falling_edge();
    }

    fn falling_edge() void {
        edges += 1;
        const event = &fixture.gpiote.EVENTS_IN[channel];
        event.raw = 1;
        if (fixture.ppi.CHEN.raw & 1 << ppi_channel == 0) return;
        if (fixture.ppi.CH[ppi_channel].EEP.raw != address(event)) return;
        for ([_]u32{ fixture.ppi.CH[ppi_channel].TEP.raw, fixture.ppi.FORK[ppi_channel].TEP.raw }) |task| {
            if (task == address(&r.TASKS_CAPTURE[1])) r.CC[1].raw = counter;
            if (task == address(&r.TASKS_STOP)) running = false;
        }
    }

    fn address(register: anytype) u32 {
        return @truncate(@intFromPtr(register));
    }

    fn wrote(at: usize, value: u32, previous: u32) void {
        const port = &fixture.port[pin.port()];
        const mask = pin.mask();
        const wrote_to = struct {
            at: usize,
            fn is(w: @This(), register: anytype) bool {
                return w.at == @intFromPtr(register);
            }
        }{ .at = at };

        if (wrote_to.is(&r.TASKS_START)) {
            running = true;
            starting = start_delay;
            log(.timer_start);
        } else if (wrote_to.is(&r.TASKS_STOP)) {
            running = false;
            log(.timer_stop);
        } else if (wrote_to.is(&r.TASKS_SHUTDOWN)) {
            log(.timer_shutdown);
        } else if (wrote_to.is(&r.TASKS_CLEAR)) {
            // Only a started timer is sure to take the task (PS TIMER).
            if (running) counter = 0;
        } else if (wrote_to.is(&r.PRESCALER) or wrote_to.is(&r.BITMODE) or wrote_to.is(&r.MODE)) {
            if (running) configured_while_running = true;
        } else if (wrote_to.is(&r.INTENCLR)) {
            r.INTENSET.raw &= ~value;
        } else if (wrote_to.is(&port.PIN_CNF[pin.index()])) {
            if (previous >> 2 & 3 != 0 and value >> 2 & 3 == 0) {
                log(.pull_off);
                if (event_mode()) {
                    release_step = steps;
                    release_masked = fixture.masked;
                }
            }
            if (previous >> 2 & 3 != 3 and value >> 2 & 3 == 3) log(.pull_up);
        } else if (wrote_to.is(&port.OUTSET)) {
            port.OUT.raw |= value;
        } else if (wrote_to.is(&port.OUTCLR)) {
            port.OUT.raw &= ~value;
        } else if (wrote_to.is(&port.DIRSET)) {
            port.DIR.raw |= value;
            if (port.OUT.raw & mask != 0) {
                log(.drive_high);
                if (steal_pin_at_charge) fixture.gpiote.CONFIG[0].raw = 1 | @as(u32, pin.index()) << 8 | @as(u32, pin.port()) << 13;
            } else log(.drive_low);
        } else if (wrote_to.is(&port.DIRCLR)) {
            port.DIR.raw &= ~value;
            log(.input);
        } else if (wrote_to.is(&fixture.ppi.CHENSET)) {
            fixture.ppi.CHEN.raw |= value;
            log(.ppi_on);
        } else if (wrote_to.is(&fixture.ppi.CHENCLR)) {
            fixture.ppi.CHEN.raw &= ~value;
            log(.ppi_off);
        } else if (wrote_to.is(&fixture.ppi.CH[ppi_channel].EEP)) {
            log(.connect);
        } else if (wrote_to.is(&fixture.ppi.FORK[ppi_channel].TEP)) {
            if (value == 0) log(.fork_off);
        } else if (wrote_to.is(&fixture.gpiote.CONFIG[channel])) {
            if (event_mode()) {
                log(.watch_edge);
                handed_over_driven = port.DIR.raw & mask != 0;
                if (event_at_start) falling_edge();
            } else {
                handed_over_driven = false;
                if (previous != 0) log(.gpiote_off);
            }
        } else for (0..4) |i| if (wrote_to.is(&r.TASKS_CAPTURE[i])) {
            if (starting == 0) r.CC[i].raw = counter;
            if (i == 0) {
                log(.capture_release);
                capture_step = steps;
            }
            if (i == 1) log(.marker);
        };
        update_pad(false);
    }

    /// The measurement has left nothing running, and the pad as it should be.
    fn expect_off() !void {
        const port = &fixture.port[pin.port()];
        try testing.expect(!running and !fixture.masked and !fought and !configured_while_running);
        try testing.expectEqual(0, fixture.ppi.CHEN.raw);
        try testing.expectEqual(0, fixture.ppi.FORK[ppi_channel].TEP.raw);
        try testing.expectEqual(0, fixture.gpiote.CONFIG[channel].raw);
        try testing.expectEqualSlices(Action, &.{ .timer_stop, .timer_shutdown }, timer_off: {
            const shutdown = std.mem.findScalar(Action, actions[0..action_count], .timer_shutdown).?;
            break :timer_off actions[shutdown - 1 ..][0..2];
        });
        try testing.expectEqual(0, port.OUT.raw & pin.mask());
        try testing.expectEqual(0, pull());
        // Driven low, or an input while it is still high.
        try testing.expectEqual(!high, port.DIR.raw & pin.mask() != 0);
    }
};

/// The time between the count and letting go is part of every result.
fn expect_ticks(expected: u32, reading: touch.Reading) !void {
    try testing.expect(!reading.saturated);
    try testing.expect(reading.ticks >= expected and reading.ticks <= expected + 2);
}

test "touch: a measurement times the discharge, in the order the hardware needs" {
    model.reset();
    fixture.port[1].PIN_CNF[pin.index()].raw = 1 << 2 | 1 << 1; // Pull-down, input buffer off.
    const sensor: TouchSensor = try .init();
    try testing.expectEqual(3, model.r.BITMODE.raw);
    try testing.expectEqual(0, model.r.PRESCALER.raw);
    model.begin();

    try expect_ticks(1000, try sensor.measure(pin, touch.default_timeout));
    try testing.expectEqualSlices(Action, &.{
        .pull_off,       .timer_start,     .drive_high, .marker,
        .pull_up,        .input,           .watch_edge, .connect,
        .ppi_on,         .capture_release, .pull_off,   .ppi_off,
        .fork_off,       .input,           .gpiote_off, .timer_stop,
        .timer_shutdown, .drive_low,
    }, model.actions[0..model.action_count]);
    // Nothing comes between the count and the write that lets go.
    try testing.expect(model.release_masked);
    try testing.expectEqual(model.capture_step + 1, model.release_step);
    try testing.expect(model.charge_ticks >= 10 * ticks_per_us);
    try testing.expectEqual(0, fixture.port[1].PIN_CNF[pin.index()].raw >> 1 & 1);
    try testing.expectEqual(1, model.edges);
    try model.expect_off();

    // The next one starts from the pad driven low.
    model.discharge = 3000;
    model.begin();
    try expect_ticks(3000, try sensor.measure(pin, touch.default_timeout));
    try model.expect_off();
}

test "touch: shortcuts and interrupts of an earlier user of the timer do not matter" {
    for ([_]u32{ 1 << 3, 1 << 11 }) |shortcut| {
        model.reset();
        model.r.CC[3].raw = 500;
        model.r.SHORTS.raw = shortcut;
        model.r.INTENSET.raw = 1 << 19;
        model.running = true;
        const sensor: TouchSensor = try .init();
        try testing.expect(!model.configured_while_running);
        model.begin();
        try expect_ticks(1000, try sensor.measure(pin, touch.default_timeout));
        try testing.expectEqual(0, model.r.INTENSET.raw);
        try model.expect_off();
    }
}

test "touch: the count the timer starts from does not matter" {
    model.reset();
    const sensor: TouchSensor = try .init();
    model.begin();
    const expected = try sensor.measure(pin, touch.default_timeout);
    const started_from = 12345;
    const elapsed = model.r.CC[1].raw - started_from;

    // The count wraps at every tick of the measurement in turn, and after it.
    var captured_the_last_count = false;
    for (0..elapsed + 100) |ticks| {
        errdefer std.debug.print("{d} ticks before the count wraps\n", .{ticks});
        model.reset();
        const again: TouchSensor = try .init();
        model.counter = 0 -% @as(u32, @intCast(ticks));
        model.begin();
        try testing.expectEqual(expected, try again.measure(pin, touch.default_timeout));
        if (model.r.CC[1].raw == 0xffff_ffff) captured_the_last_count = true;
        try model.expect_off();
    }
    try testing.expect(captured_the_last_count);

    // The same without an edge.
    for (0..2200) |ticks| {
        errdefer std.debug.print("{d} ticks before the count wraps, held high\n", .{ticks});
        model.reset();
        model.outside = .held_high;
        const again: TouchSensor = try .init();
        model.counter = 0 -% @as(u32, @intCast(ticks));
        model.begin();
        try testing.expectEqual(
            touch.Reading{ .ticks = 1600, .saturated = true },
            try again.measure(pin, .from_us(100)),
        );
        try model.expect_off();
    }
}

test "touch: what the capture registers held before the timer counts does not matter" {
    model.reset();
    const sensor: TouchSensor = try .init();
    model.begin();
    const expected = try sensor.measure(pin, touch.default_timeout);
    for (1..40) |delay| for ([_]u32{ 0, 5000, 0x8000_0000, 0xffff_ffff }) |stale| {
        errdefer std.debug.print("a start of {d} ticks, {x} in the registers\n", .{ delay, stale });
        model.reset();
        const again: TouchSensor = try .init();
        for (&model.r.CC) |*cc| cc.raw = stale;
        model.start_delay = @intCast(delay);
        model.begin();
        try testing.expectEqual(expected, try again.measure(pin, touch.default_timeout));
        try testing.expect(model.charge_ticks >= 10 * ticks_per_us);
        try model.expect_off();
    };
}

test "touch: a pull-up that was configured on the pad does not hold it high" {
    model.reset();
    fixture.port[1].PIN_CNF[pin.index()].raw = 3 << 2;
    const sensor: TouchSensor = try .init();
    model.begin();
    try expect_ticks(1000, try sensor.measure(pin, touch.default_timeout));
    try model.expect_off();
}

test "touch: a pad held high is saturated and is not driven low" {
    model.reset();
    model.outside = .held_high;
    const sensor: TouchSensor = try .init();
    model.begin();
    try testing.expectEqual(touch.Reading{ .ticks = 16_000, .saturated = true }, try sensor.measure(pin, touch.default_timeout));
    try model.expect_off();
    try testing.expect(model.high);

    // It is measured again once it is free.
    model.outside = .resistor;
    model.begin();
    try expect_ticks(1000, try sensor.measure(pin, touch.default_timeout));
    try model.expect_off();
}

test "touch: an interrupt at any point does not change the result" {
    model.reset();
    const sensor: TouchSensor = try .init();
    model.begin();
    const undisturbed = try sensor.measure(pin, touch.default_timeout);
    const steps = model.steps;
    for ([_]u32{ 1, 50, 990, 5000, 40_000 }) |ticks| {
        for (1..steps + 1) |at| {
            model.reset();
            const again: TouchSensor = try .init();
            model.begin();
            model.interrupt_step = at;
            model.interrupt_ticks = ticks;
            try testing.expectEqual(undisturbed, try again.measure(pin, touch.default_timeout));
            try model.expect_off();
        }
    }
}

test "touch: the captured count decides the timeout, not when software looks" {
    const limit = 100 * ticks_per_us;
    for ([_]u32{ 0, 1, 12, 40 }) |latency| {
        // Find the constant offset, then put the edge just around the limit.
        model.reset();
        const sensor: TouchSensor = try .init();
        model.edge_latency = latency;
        model.begin();
        const offset = (try sensor.measure(pin, touch.default_timeout)).ticks - model.discharge;
        for ([_]u32{ 0, 3000 }) |late| {
            for ([_]u32{ limit - 1, limit, limit + 1, limit + 8, limit + 16, limit + 100, 1_000_000 }) |ticks| {
                model.reset();
                const again: TouchSensor = try .init();
                model.edge_latency = latency;
                model.discharge = ticks - offset;
                model.begin();
                // Late in the wait, long after the pad was let go.
                model.interrupt_step = 800;
                model.interrupt_ticks = late;
                try testing.expectEqual(
                    touch.Reading{ .ticks = @min(ticks, limit), .saturated = ticks > limit },
                    try again.measure(pin, .from_us(100)),
                );
                try model.expect_off();
            }
        }
    }
}

test "touch: a pad that falls without an event is an error, not a touch" {
    for ([_]u32{ 100, 1000, 1590 }) |discharge| {
        model.reset();
        const sensor: TouchSensor = try .init();
        model.lose_event = true;
        model.discharge = discharge;
        model.begin();
        try testing.expectError(error.EdgeMissed, sensor.measure(pin, .from_us(100)));
        try model.expect_off();

        // The next measurement is not affected.
        model.lose_event = false;
        model.begin();
        try expect_ticks(discharge, try sensor.measure(pin, touch.default_timeout));
        try model.expect_off();
    }
}

test "touch: a pad that falls around the timeout is never a missed edge" {
    const limit = 100 * ticks_per_us;
    for ([_]u32{ 0, 1, 12, 40 }) |latency| for ([_]u32{ limit - 2, limit, limit + 1, limit + 8, limit + 17, limit + 39 }) |discharge| {
        model.reset();
        const sensor: TouchSensor = try .init();
        model.edge_latency = latency;
        model.discharge = discharge;
        model.begin();
        const undisturbed = try sensor.measure(pin, .from_us(100));
        const steps = model.steps;
        // At every point near the end, also between a look at the count and one at the pad.
        for (steps -| 150..steps + 1) |at| for ([_]u32{ 1, 30, 5000 }) |ticks| {
            errdefer std.debug.print("latency {d}, falls after {d}, an interrupt of {d} ticks at step {d}\n", .{ latency, discharge, ticks, at });
            model.reset();
            const again: TouchSensor = try .init();
            model.edge_latency = latency;
            model.discharge = discharge;
            model.begin();
            model.interrupt_step = at;
            model.interrupt_ticks = ticks;
            try testing.expectEqual(undisturbed, try again.measure(pin, .from_us(100)));
            try model.expect_off();
        };
    };
}

test "touch: an edge has 4 us to arrive after the pad reads low" {
    const bound = 4 * ticks_per_us;
    // Software looks at the pad once the timeout is over. Without an event, a pad that falls before
    // the look is a missed edge and one that falls after it saturates.
    var last_before_look: u32 = 100 * ticks_per_us;
    while (true) : (last_before_look += 1) {
        _ = late_edge(last_before_look + 1, 0, true) catch |err| {
            try testing.expectEqual(error.EdgeMissed, err);
            continue;
        };
        break;
    }

    const saturated: touch.Reading = .{ .ticks = 100 * ticks_per_us, .saturated = true };
    try testing.expectEqual(saturated, try late_edge(last_before_look, bound, false));
    // One round of the wait takes a few ticks of the model.
    try testing.expectError(error.EdgeMissed, late_edge(last_before_look, bound + 8, false));
}

/// Measure a pad whose edge takes `latency` ticks to the timer, or never arrives.
fn late_edge(discharge: u32, latency: u32, lost: bool) !touch.Reading {
    model.reset();
    const sensor: TouchSensor = try .init();
    model.discharge = discharge;
    model.edge_latency = latency;
    model.lose_event = lost;
    model.begin();
    const reading = sensor.measure(pin, .from_us(100));
    try model.expect_off();
    return reading;
}

test "touch: a slow edge that makes several events counts once" {
    model.reset();
    const sensor: TouchSensor = try .init();
    model.bounces = 3;
    model.begin();
    try expect_ticks(1000, try sensor.measure(pin, touch.default_timeout));
    try model.expect_off();
}

test "touch: a pad shorted to ground is reported" {
    model.reset();
    model.outside = .held_low;
    const sensor: TouchSensor = try .init();
    model.begin();
    try testing.expectError(error.PadLow, sensor.measure(pin, touch.default_timeout));
    try model.expect_off();
}

test "touch: a pad that the pull-up does not hold high is reported" {
    for ([_]u32{ 0, 1, 12 }) |latency| for (1..60) |discharge| {
        model.reset();
        const sensor: TouchSensor = try .init();
        model.outside = .load;
        model.edge_latency = latency;
        model.discharge = @intCast(discharge);
        model.begin();
        _ = sensor.measure(pin, touch.default_timeout) catch |err| try testing.expectEqual(error.PadLow, err);
        const steps = model.steps;
        // Not after the timeout.
        try testing.expect(steps < 1000);

        for (0..steps + 1) |at| for ([_]u32{ 1, 5, 50, 40_000 }) |ticks| {
            errdefer std.debug.print("latency {d}, falls after {d} ticks, an interrupt of {d} ticks at step {d}\n", .{ latency, discharge, ticks, at });
            model.reset();
            const again: TouchSensor = try .init();
            model.outside = .load;
            model.edge_latency = latency;
            model.discharge = @intCast(discharge);
            model.begin();
            model.interrupt_step = at;
            model.interrupt_ticks = ticks;
            if (again.measure(pin, touch.default_timeout)) |reading| {
                // It was still high when it was let go, and fell soon after.
                try testing.expect(!model.fell_on_pull);
                try testing.expect(!reading.saturated and reading.ticks <= discharge + latency + 1);
            } else |err| try testing.expectEqual(error.PadLow, err);
            try model.expect_off();
        };
    };
}

test "touch: a pad that falls right after the release is timed or reported, whatever interrupts" {
    for (1..40) |discharge| {
        model.reset();
        const sensor: TouchSensor = try .init();
        model.discharge = @intCast(discharge);
        model.begin();
        const undisturbed = sensor.measure(pin, touch.default_timeout);
        if (undisturbed) |reading| {
            try expect_ticks(@intCast(discharge), reading);
        } else |err| {
            // Low already when software looks at it.
            try testing.expectEqual(error.PadLow, err);
            try testing.expect(discharge <= 2);
        }
        const steps = model.steps;
        for (1..steps + 1) |at| for ([_]u32{ 50, 40_000 }) |ticks| {
            errdefer std.debug.print("a discharge of {d} ticks, an interrupt of {d} ticks at step {d}\n", .{ discharge, ticks, at });
            model.reset();
            const again: TouchSensor = try .init();
            model.discharge = @intCast(discharge);
            model.begin();
            model.interrupt_step = at;
            model.interrupt_ticks = ticks;
            try testing.expectEqual(undisturbed, again.measure(pin, touch.default_timeout));
            try model.expect_off();
        };
    }
}

test "touch: an edge before the release is never taken for the discharge" {
    model.reset();
    const sensor: TouchSensor = try .init();
    model.begin();
    const undisturbed = try sensor.measure(pin, touch.default_timeout);
    const steps = model.steps;
    var before_release = false;
    for (1..steps + 1) |at| {
        errdefer std.debug.print("a dip at step {d}\n", .{at});
        model.reset();
        const again: TouchSensor = try .init();
        model.begin();
        model.dip_step = at;
        const result = again.measure(pin, touch.default_timeout);
        if (model.dipped_before_release) {
            before_release = true;
            try testing.expectError(error.PadLow, result);
        } else {
            const reading = try result;
            try testing.expect(!reading.saturated and reading.ticks <= undisturbed.ticks);
        }
        try model.expect_off();
    }
    try testing.expect(before_release);
}

test "touch: an event from the switch to event mode is not an edge" {
    model.reset();
    model.event_at_start = true;
    const sensor: TouchSensor = try .init();
    model.begin();
    try expect_ticks(1000, try sensor.measure(pin, touch.default_timeout));
    try model.expect_off();
}

test "touch: an edge that is still on its way when the pad reads low is not lost" {
    for (1..16) |latency| {
        model.reset();
        const sensor: TouchSensor = try .init();
        model.edge_latency = @intCast(latency);
        model.begin();
        const undisturbed = try sensor.measure(pin, touch.default_timeout);
        try testing.expect(!undisturbed.saturated);
        const steps = model.steps;
        for ([_]u32{ 0, 1, 7, 50, 990, 40_000 }) |ticks| for (1..steps + 1) |at| {
            errdefer std.debug.print("latency {d}, an interrupt of {d} ticks at step {d}\n", .{ latency, ticks, at });
            model.reset();
            const again: TouchSensor = try .init();
            model.edge_latency = @intCast(latency);
            model.begin();
            model.interrupt_step = at;
            model.interrupt_ticks = ticks;
            try testing.expectEqual(undisturbed, try again.measure(pin, touch.default_timeout));
            try model.expect_off();
        };
    }
}

test "touch: a timer that does not count ends in an error" {
    model.reset();
    const sensor: TouchSensor = try .init();
    model.broken_timer = true;
    model.begin();
    try testing.expectError(error.Timeout, sensor.measure(pin, touch.default_timeout));
    try model.expect_off();
}

test "touch: channels in use are refused before anything is driven" {
    model.reset();
    fixture.ppi.CHEN.raw = 1 << ppi_channel;
    try testing.expectError(error.Busy, TouchSensor.init());
    model.reset();
    fixture.gpiote.CONFIG[channel].raw = 3;
    try testing.expectError(error.Busy, TouchSensor.init());

    model.reset();
    const sensor: TouchSensor = try .init();
    model.begin();
    try testing.expectError(error.InvalidPin, sensor.measure(gpio.num(1, 16), touch.default_timeout));
    for ([_]Duration{ .from_us(0), .from_ms(1001) }) |timeout|
        try testing.expectError(error.InvalidTimeout, sensor.measure(pin, timeout));
    fixture.gpiote.CONFIG[2].raw = 1 | @as(u32, pin.index()) << 8 | 1 << 13;
    try testing.expectError(error.PinInUse, sensor.measure(pin, touch.default_timeout));
    try testing.expectEqual(0, model.action_count);

    // Taken by somebody else during the charge.
    fixture.gpiote.CONFIG[2].raw = 0;
    model.steal_pin_at_charge = true;
    try testing.expectError(error.PinInUse, sensor.measure(pin, touch.default_timeout));
    try model.expect_off();
}
