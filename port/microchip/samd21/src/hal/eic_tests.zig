//! Runs the state machine of eic.zig on a model of the EIC. "DS" is DS40001882L.
const std = @import("std");
const clocks = @import("clocks.zig");
const eic = @import("eic.zig");
const Pin = @import("gpio.zig").Pin;
const testing = std.testing;

const Lines = eic.Lines(*Model);

const accelerometer: Pin = .{ .port = .a, .number = 13 };
const a4: Pin = .{ .port = .b, .number = 3 };
const a5: Pin = .{ .port = .b, .number = 2 };
const a0: Pin = .{ .port = .a, .number = 2 };

/// Every access takes one cycle.
const Model = struct {
    /// DS Table 21-2.
    const latency = 7;
    const Fault = enum { none, no_clock, stuck_after_reset, stuck_after_enable };

    lines: *Lines = undefined,
    now: u64 = 0,
    masked: bool = false,
    in_handler: bool = false,
    fault: Fault = .none,
    /// The interrupt line in the NVIC. A flag makes it pending, and then it stays so without the flag.
    line_enabled: bool = false,
    line_pending: bool = false,
    handler_runs: usize = 0,

    gate_open: bool = false,
    clock_runs: bool = false,
    enabled: bool = false,
    resets: usize = 0,
    synchronized_at: u64 = 0,
    muxed: [2]u32 = @splat(0),
    levels: u16 = 0,
    sense: [eic.line_count]eic.Sense = @splat(.none),
    events: u16 = 0,
    enables: u16 = 0,
    wakes: u16 = 0,
    flags: u16 = 0,
    /// How often a flag changed from 0 to 1.
    flags_raised: usize = 0,
    /// When the detector sets the flag.
    detected: [eic.line_count]?u64 = @splat(null),
    /// An edge of a line before the access with this number.
    edge_at: ?struct { u64, u4 } = null,

    fn access(model: *Model) void {
        model.now += 1;
        if (model.edge_at) |edge| if (model.now >= edge[0]) {
            model.edge_at = null;
            model.toggle(edge[1]);
        };
        for (&model.detected, 0..) |*detected, line| if (detected.*) |at| if (model.now >= at) {
            detected.* = null;
            if (model.flags & bit(@intCast(line)) == 0) model.flags_raised += 1;
            model.flags |= bit(@intCast(line));
        };
        // DS 21.6.3. The flag comes back while the level lasts.
        for (model.sense, 0..) |sense, line| {
            const is_high = model.levels & bit(@intCast(line)) != 0;
            const has_level = (sense == .high and is_high) or (sense == .low and !is_high);
            if (has_level and model.enabled) model.flags |= bit(@intCast(line));
        }
        model.run_handler();
    }

    fn run_handler(model: *Model) void {
        while (!model.in_handler) {
            if (model.flags & model.enables != 0) model.line_pending = true;
            if (!model.line_enabled or model.masked or !model.line_pending) return;
            model.line_pending = false;
            model.in_handler = true;
            defer model.in_handler = false;
            model.handler_runs += 1;
            model.lines.interrupt();
        }
    }

    fn wait(model: *Model, cycles: usize) void {
        for (0..cycles) |_| model.access();
    }

    fn register(model: *Model) void {
        std.debug.assert(model.gate_open);
        std.debug.assert(model.now >= model.synchronized_at);
        model.access();
    }

    fn toggle(model: *Model, line: u4) void {
        model.levels ^= bit(line);
        const is_high = model.levels & bit(line) != 0;
        const matches = switch (model.sense[line]) {
            .none => false,
            .high => is_high,
            .low => !is_high,
            .rising => is_high,
            .falling => !is_high,
            .both => true,
        };
        if (matches and model.enabled) model.detected[line] = model.now + latency;
    }

    const CriticalSection = struct {
        model: *Model,
        was_masked: bool,

        pub fn leave(cs: CriticalSection) void {
            cs.model.masked = cs.was_masked;
            cs.model.run_handler();
        }
    };

    pub fn enter_critical_section(model: *Model) CriticalSection {
        model.access();
        defer model.masked = true;
        return .{ .model = model, .was_masked = model.masked };
    }

    const Timeout = struct {
        model: *Model,
        end: u64,

        pub fn expired(timer: *Timeout) bool {
            timer.model.access();
            return timer.model.now >= timer.end;
        }
    };

    pub fn timeout(model: *Model, us: u32) Timeout {
        return .{ .model = model, .end = model.now + us };
    }

    pub fn open_bus_gate(model: *Model) void {
        model.access();
        model.gate_open = true;
    }

    pub fn connect_clock(model: *Model) clocks.Error!void {
        model.access();
        std.debug.assert(model.gate_open);
        if (model.fault == .no_clock) return error.ChannelInUse;
        model.clock_runs = true;
    }

    pub fn is_synchronized(model: *Model) bool {
        std.debug.assert(model.gate_open);
        model.access();
        return model.now >= model.synchronized_at;
    }

    pub fn reset(model: *Model) void {
        model.register();
        std.debug.assert(model.clock_runs);
        model.resets += 1;
        model.enabled = false;
        model.sense = @splat(.none);
        model.detected = @splat(null);
        model.events = 0;
        model.enables = 0;
        model.wakes = 0;
        model.flags = 0;
        model.synchronized_at = if (model.fault == .stuck_after_reset) std.math.maxInt(u64) else model.now + 5;
    }

    pub fn enable(model: *Model) void {
        model.register();
        model.enabled = true;
        model.synchronized_at = if (model.fault == .stuck_after_enable) std.math.maxInt(u64) else model.now + 5;
    }

    pub fn enable_interrupt_line(model: *Model) void {
        model.access();
        model.line_enabled = true;
    }

    pub fn is_line_enabled(model: *Model) bool {
        model.access();
        return model.line_enabled;
    }

    pub fn set_line_enabled(model: *Model, enabled: bool) void {
        model.access();
        std.debug.assert(model.masked);
        model.line_enabled = enabled;
    }

    pub fn clear_line_pending(model: *Model) void {
        model.access();
        model.line_pending = false;
    }

    pub fn set_line_pending(model: *Model) void {
        model.access();
        model.line_pending = true;
    }

    /// Whether a WFI would end.
    fn is_awake(model: *const Model) bool {
        return model.line_enabled and model.line_pending;
    }

    pub fn connect_pin(model: *Model, pin: Pin) void {
        model.access();
        // Two pins on one line do not work.
        for ([_]@FieldType(Pin, "port"){ .a, .b }) |port| for (0..32) |number| {
            const other: Pin = .{ .port = port, .number = @intCast(number) };
            std.debug.assert(!model.is_muxed(other) or eic.pin_line(other) != eic.pin_line(pin));
        };
        model.muxed[@backingInt(pin.port)] |= @as(u32, 1) << pin.number;
    }

    pub fn disconnect_pin(model: *Model, pin: Pin) void {
        model.access();
        model.muxed[@backingInt(pin.port)] &= ~(@as(u32, 1) << pin.number);
    }

    fn is_muxed(model: *Model, pin: Pin) bool {
        return model.muxed[@backingInt(pin.port)] >> pin.number & 1 != 0;
    }

    pub fn set_sense(model: *Model, line: u4, sense: eic.Sense) void {
        model.register();
        std.debug.assert(model.masked);
        // The detector for edges takes its own change for one.
        switch (sense) {
            .none, .high, .low => {},
            .rising, .falling, .both => model.detected[line] = model.now + latency,
        }
        model.sense[line] = sense;
    }

    pub fn set_wake(model: *Model, line: u4, enabled: bool) void {
        model.register();
        std.debug.assert(model.masked);
        if (enabled) model.wakes |= bit(line) else model.wakes &= ~bit(line);
    }

    pub fn set_event_output(model: *Model, line: u4, enabled: bool) void {
        model.register();
        std.debug.assert(model.masked);
        if (enabled) model.events |= bit(line) else model.events &= ~bit(line);
    }

    pub fn wait_for_detector(model: *Model) void {
        model.wait(8);
    }

    pub fn clear_flag(model: *Model, line: u4) void {
        model.register();
        model.flags &= ~bit(line);
    }

    pub fn enable_interrupt(model: *Model, line: u4) void {
        model.register();
        model.enables |= bit(line);
    }

    pub fn disable_interrupt(model: *Model, line: u4) void {
        model.register();
        model.enables &= ~bit(line);
    }

    pub fn pending(model: *Model) u16 {
        model.register();
        return model.flags & model.enables;
    }

    fn bit(line: u4) u16 {
        return @as(u16, 1) << line;
    }
};

const Bench = struct {
    model: Model = .{},
    lines: Lines = undefined,
    /// The lines in the order of their callbacks.
    calls: [32]u4 = undefined,
    call_count: usize = 0,
    /// What the next callback does.
    action: *const fn (*Bench) void = nothing,

    fn start(bench: *Bench) void {
        bench.lines = .{ .io = &bench.model };
        bench.model.lines = &bench.lines;
    }

    fn nothing(_: *Bench) void {}

    fn callback(bench: *Bench, comptime line: u4) eic.Callback {
        const Call = struct {
            fn run(context: ?*anyopaque) void {
                const owner: *Bench = @ptrCast(@alignCast(context));
                owner.calls[owner.call_count] = line;
                owner.call_count += 1;
                const action = owner.action;
                owner.action = nothing;
                action(owner);
            }
        };
        return .{ .function = Call.run, .context = bench };
    }

    fn attach(bench: *Bench, comptime pin: Pin, edge: eic.Edge) eic.Error!void {
        const line = comptime eic.pin_line(pin).?;
        try bench.lines.attach(line, pin, .{ .edge = edge }, bench.callback(line));
    }

    fn detach(bench: *Bench, comptime pin: Pin) void {
        bench.lines.detach(comptime eic.pin_line(pin).?, pin);
    }

    fn toggle(bench: *Bench, comptime pin: Pin) void {
        bench.model.toggle(comptime eic.pin_line(pin).?);
        bench.model.wait(Model.latency + 1);
    }

    fn expect_calls(bench: *Bench, expected: []const u4) !void {
        bench.model.wait(20);
        try testing.expectEqualSlices(u4, expected, bench.calls[0..bench.call_count]);
        bench.call_count = 0;
    }

    fn expect_free(bench: *Bench, comptime pin: Pin) !void {
        const line = comptime eic.pin_line(pin).?;
        try testing.expectEqual(null, bench.lines.table[line]);
        try testing.expectEqual(eic.Sense.none, bench.model.sense[line]);
        const registers = bench.model.enables | bench.model.events | bench.model.flags | bench.model.wakes;
        try testing.expectEqual(0, registers >> line & 1);
        try testing.expect(!bench.model.is_muxed(pin));
        try testing.expect(!bench.model.masked);
    }
};

test "lines of DS Table 7-1" {
    // PORT A and PORT B of the 48-pin package. PA08 has the NMI, PA24 and PA25 are left to USB.
    const a = [32]?u4{
        0, 1, 2, 3, 4, 5, 6, 7, null, 9,    10,   11, 12, 13,   14, 15,
        0, 1, 2, 3, 4, 5, 6, 7, null, null, null, 15, 8,  null, 10, 11,
    };
    const b = [32]?u4{
        null, null, 2,    3,    null, null, null, null, 8,    9,    10,   11,   null, null, null, null,
        null, null, null, null, null, null, 6,    7,    null, null, null, null, null, null, null, null,
    };
    for (a, b, 0..) |line_a, line_b, number| {
        try testing.expectEqual(line_a, eic.pin_line(.{ .port = .a, .number = @intCast(number) }));
        try testing.expectEqual(line_b, eic.pin_line(.{ .port = .b, .number = @intCast(number) }));
    }
}

test "each edge setting" {
    const cases = [_]struct { eic.Edge, usize, usize }{ .{ .rising, 1, 0 }, .{ .falling, 0, 1 }, .{ .both, 1, 1 } };
    for (cases) |case| {
        const edge, const rising, const falling = case;
        var bench: Bench = .{};
        bench.start();
        try bench.attach(accelerometer, edge);
        // The flag that the change of the sense raised is gone.
        try bench.expect_calls(&.{});
        for (0..2) |_| {
            bench.toggle(accelerometer);
            try testing.expectEqual(rising, bench.call_count);
            bench.call_count = 0;
            bench.toggle(accelerometer);
            try testing.expectEqual(falling, bench.call_count);
            bench.call_count = 0;
        }
        bench.detach(accelerometer);
        try bench.expect_free(accelerometer);
        bench.toggle(accelerometer);
        try bench.expect_calls(&.{});
        // The block is set up once.
        try bench.attach(accelerometer, edge);
        try testing.expectEqual(1, bench.model.resets);
    }
}

test "a line has one pin" {
    var bench: Bench = .{};
    bench.start();
    try bench.attach(a0, .both);
    try testing.expectError(error.Busy, bench.attach(a5, .both));
    try testing.expectError(error.Busy, bench.attach(a0, .rising));
    // It is not the owner.
    bench.detach(a5);
    bench.toggle(a0);
    try bench.expect_calls(&.{2});
    bench.detach(a0);
    try bench.expect_free(a0);
    try bench.attach(a5, .both);
    bench.toggle(a5);
    try bench.expect_calls(&.{2});
}

test "a line that gives events has no interrupt" {
    var bench: Bench = .{};
    bench.start();
    const line = comptime eic.pin_line(a4).?;
    try bench.lines.attach(line, a4, .{ .level = .low }, null);
    try testing.expectEqual(eic.Sense.low, bench.model.sense[line]);
    try testing.expectEqual(1 << line, bench.model.events);
    try testing.expectEqual(0, bench.model.enables);
    // The other lines keep their events.
    try bench.attach(accelerometer, .both);
    try testing.expectEqual(1 << line, bench.model.events);
    bench.toggle(accelerometer);
    try bench.expect_calls(&.{13});
    try testing.expectError(error.Busy, bench.attach(a4, .both));
    bench.detach(a4);
    try bench.expect_free(a4);
}

const Sleep = struct {
    /// A level or an edge comes to this line in the access with this number after the start.
    at: ?struct { u64, u4 } = null,
    /// Without a level the sleep ends after this.
    length: usize = 100,
};

/// As `hal.power` does it. Returns the lines, and whether they would have ended the WFI.
fn sleep(bench: *Bench, how: Sleep) struct { u16, bool } {
    const cs = bench.model.enter_critical_section();
    defer cs.leave();
    if (how.at) |at| bench.model.edge_at = .{ bench.model.now + at[0], at[1] };
    bench.lines.arm_wake_lines();
    // DS 21.6.8 does not recommend one without the other.
    std.debug.assert(bench.model.wakes == bench.lines.wake_lines and bench.model.wakes & ~bench.model.enables == 0);
    var is_awake = false;
    for (0..how.length) |_| {
        bench.model.access();
        is_awake = is_awake or bench.model.is_awake();
    }
    return .{ bench.lines.take_wake_lines(), is_awake };
}

test "a line that wakes ends a sleep by its level, also by one that is there already" {
    for ([_]eic.Level{ .low, .high }) |level| for ([_]bool{ false, true }) |is_there| {
        var bench: Bench = .{};
        bench.start();
        const line = comptime eic.pin_line(a4).?;
        if ((level == .high) == is_there) bench.model.levels = 1 << line;
        try bench.lines.attach(line, a4, .{ .wake = level }, null);
        try testing.expect(bench.model.is_muxed(a4));
        for (0..2) |_| {
            // Awake it does nothing.
            bench.model.wait(20);
            try testing.expectEqual(eic.Sense.none, bench.model.sense[line]);
            try testing.expectEqual(0, bench.model.enables | bench.model.wakes | bench.model.events | bench.model.flags);
            const lines, const is_awake = sleep(&bench, .{});
            try testing.expectEqual(if (is_there) Model.bit(line) else 0, lines);
            try testing.expectEqual(is_there, is_awake);
        }
        if (!is_there) {
            // One that comes, and one that is gone before the end.
            for ([_]u64{ 20, 95 }) |at| {
                const lines, _ = sleep(&bench, .{ .at = .{ at, line } });
                try testing.expectEqual(1 << line, lines);
                bench.model.toggle(line);
            }
        }
        try testing.expectEqual(0, bench.model.handler_runs);
        bench.detach(a4);
        try bench.expect_free(a4);
        // It ends no later sleep.
        const lines, const is_awake = sleep(&bench, .{});
        try testing.expect(lines == 0 and !is_awake);
    };
}

test "a line that wakes needs no handler, and leaves the NVIC as it was" {
    for ([_]bool{ false, true }) |has_handler| {
        var bench: Bench = .{};
        bench.start();
        const line = comptime eic.pin_line(a4).?;
        bench.model.levels = 1 << line;
        // Without a line that wakes nothing is touched, not even the block without its clock.
        _ = sleep(&bench, .{});
        try testing.expectEqual(0, bench.model.resets);
        try bench.lines.attach(line, a4, .{ .wake = .high }, null);
        // As the image without the handler has it.
        bench.model.line_enabled = has_handler;
        const lines, const is_awake = sleep(&bench, .{});
        try testing.expectEqual(1 << line, lines);
        try testing.expect(is_awake);
        bench.model.wait(20);
        try testing.expectEqual(has_handler, bench.model.line_enabled);
        try testing.expect(!bench.model.line_pending);
        try testing.expectEqual(0, bench.model.handler_runs);
    }
}

test "a line that wakes is taken for every other use" {
    var bench: Bench = .{};
    bench.start();
    const line = comptime eic.pin_line(a5).?;
    try bench.lines.attach(line, a5, .{ .wake = .low }, null);
    try testing.expectError(error.Busy, bench.lines.attach(line, a5, .{ .wake = .low }, null));
    try testing.expectError(error.Busy, bench.lines.attach(line, a5, .{ .level = .low }, null));
    try testing.expectError(error.Busy, bench.attach(a5, .both));
    try testing.expectError(error.Busy, bench.attach(a0, .both));
    bench.detach(a0);
    try testing.expect(bench.lines.table[line] != null);
    bench.detach(a5);
    try bench.expect_free(a5);
    try bench.attach(a0, .both);
    try testing.expectError(error.Busy, bench.lines.attach(line, a5, .{ .wake = .low }, null));
    bench.toggle(a0);
    try bench.expect_calls(&.{line});
}

test "a flag that an earlier use of the line has left ends no sleep" {
    var bench: Bench = .{};
    bench.start();
    const line = comptime eic.pin_line(a4).?;
    for (0..12) |at| {
        try bench.attach(a4, .both);
        bench.model.edge_at = .{ bench.model.now + at, line };
        bench.detach(a4);
        bench.model.levels = 0;
        try bench.lines.attach(line, a4, .{ .wake = .high }, null);
        bench.model.edge_at = null;
        bench.model.levels = 0;
        const lines, _ = sleep(&bench, .{});
        try testing.expectEqual(0, lines);
        bench.detach(a4);
        bench.call_count = 0;
    }
}

test "an edge of another line at any access of a sleep still gives its callback" {
    const wake_line = comptime eic.pin_line(a4).?;
    const edge_line = comptime eic.pin_line(accelerometer).?;
    for ([_]bool{ false, true }) |has_level| for (0..130) |at| {
        var bench: Bench = .{};
        bench.start();
        if (has_level) bench.model.levels = 1 << wake_line;
        try bench.lines.attach(wake_line, a4, .{ .wake = .high }, null);
        try bench.attach(accelerometer, .rising);
        const lines, _ = sleep(&bench, .{ .at = .{ at, edge_line } });
        // It is not a line that wakes.
        try testing.expectEqual(if (has_level) Model.bit(wake_line) else 0, lines);
        try bench.expect_calls(&.{edge_line});
        try testing.expect(bench.model.line_enabled and !bench.model.line_pending);
    };
}

test "a level at any access of a sleep is found or gone, and leaves nothing behind" {
    const line = comptime eic.pin_line(a4).?;
    var found: usize = 0;
    for (0..160) |at| {
        var bench: Bench = .{};
        bench.start();
        try bench.lines.attach(line, a4, .{ .wake = .high }, null);
        const lines, const is_awake = sleep(&bench, .{ .at = .{ at, line } });
        if (is_awake) try testing.expectEqual(1 << line, lines);
        found += @intFromBool(lines != 0);
        bench.model.wait(20);
        try testing.expectEqual(0, bench.model.flags);
        try testing.expect(!bench.model.line_pending);
        try testing.expectEqual(0, bench.model.handler_runs);
    }
    try testing.expect(found > 100 and found < 160);
}

test "edges with interrupts masked give one call" {
    var bench: Bench = .{};
    bench.start();
    try bench.attach(a4, .both);
    const cs = bench.model.enter_critical_section();
    bench.toggle(a4);
    bench.toggle(a4);
    try testing.expectEqual(0, bench.call_count);
    cs.leave();
    try bench.expect_calls(&.{3});
}

test "an edge at every point of the handler gives a call" {
    const Actions = struct {
        fn wait(bench: *Bench) void {
            bench.model.wait(4);
        }
    };
    var both = false;
    for (0..24) |offset| {
        var bench: Bench = .{};
        bench.start();
        try bench.attach(a4, .both);
        bench.action = Actions.wait;
        bench.model.flags_raised = 0;
        bench.model.edge_at = .{ bench.model.now + offset, 3 };
        bench.toggle(a4);
        bench.model.wait(40);
        try testing.expectEqual(null, bench.model.edge_at);
        try testing.expectEqual(bench.model.flags_raised, bench.call_count);
        try testing.expectEqual(0, bench.model.flags);
        both = both or bench.call_count == 2;
    }
    try testing.expect(both);
}

test "an edge during the callback gives another call" {
    const Actions = struct {
        fn toggle(bench: *Bench) void {
            bench.toggle(a4);
        }
    };
    var bench: Bench = .{};
    bench.start();
    try bench.attach(a4, .both);
    bench.action = Actions.toggle;
    bench.toggle(a4);
    try bench.expect_calls(&.{ 3, 3 });
    // Each entry of the handler makes one pass.
    try testing.expectEqual(2, bench.model.handler_runs);
}

test "detach drops a pending flag" {
    var bench: Bench = .{};
    bench.start();
    try bench.attach(a4, .both);
    const cs = bench.model.enter_critical_section();
    bench.toggle(a4);
    bench.detach(a4);
    cs.leave();
    try bench.expect_calls(&.{});
    try bench.expect_free(a4);
}

test "a callback changes the lines" {
    const Actions = struct {
        fn detach_self(bench: *Bench) void {
            bench.detach(a4);
        }

        fn detach_other(bench: *Bench) void {
            bench.detach(accelerometer);
        }

        fn replace_other(bench: *Bench) void {
            bench.detach(accelerometer);
            bench.attach(accelerometer, .both) catch unreachable;
        }
    };
    const cases = [_]struct { *const fn (*Bench) void, []const u4 }{
        .{ Bench.nothing, &.{ 3, 13 } },
        .{ Actions.detach_self, &.{ 3, 13 } },
        .{ Actions.detach_other, &.{3} },
        // The new owner of the line does not get the old one's edge.
        .{ Actions.replace_other, &.{3} },
    };
    for (cases) |case| {
        var bench: Bench = .{};
        bench.start();
        try bench.attach(a4, .both);
        try bench.attach(accelerometer, .both);
        bench.action = case[0];
        const cs = bench.model.enter_critical_section();
        bench.toggle(accelerometer);
        bench.toggle(a4);
        cs.leave();
        try bench.expect_calls(case[1]);
    }
}

test "a first attach that fails takes no line, and the next one works" {
    for ([_]Model.Fault{ .no_clock, .stuck_after_reset, .stuck_after_enable }) |fault| {
        var bench: Bench = .{};
        bench.start();
        bench.model.fault = fault;
        const expected: eic.Error = if (fault == .no_clock) error.ChannelInUse else error.Timeout;
        try testing.expectError(expected, bench.attach(a4, .both));
        try testing.expect(bench.model.now < eic.synchronization_timeout_us + 100);
        try testing.expect(!bench.model.masked and !bench.model.line_enabled);
        try testing.expectEqual(null, bench.lines.table[3]);
        // Inherited synchronization, as after a handoff.
        bench.model.fault = .none;
        bench.model.synchronized_at = bench.model.now + 50;
        try bench.attach(a4, .both);
        bench.toggle(a4);
        try bench.expect_calls(&.{3});
    }
}
