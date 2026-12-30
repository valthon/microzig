//! Runs the state machines of infrared.zig on models of the timers, the DMA channel, the LED and the capture.
//! "DS" is DS40001882L, "ER" DS80000760M.
const std = @import("std");
const clocks = @import("clocks.zig");
const dmac = @import("dmac.zig");
const eic = @import("eic.zig");
const infrared = @import("infrared.zig");
const nec = @import("microzig").drivers.ir.nec;
const testing = std.testing;

const Sender = infrared.Sender(*Output, Output.pulse);

/// The transmitter's hardware. Every access takes one microsecond.
const Output = struct {
    const unit = 562;
    const carrier_period = 26;
    const pulse: u32 = 9;
    const Fault = enum { none, no_clock, stuck_at_start, stuck_timers };

    sender: *Sender = undefined,
    now: u64 = 0,
    masked: bool = false,
    in_handler: bool = false,
    fault: Fault = .none,

    holds: usize = 0,

    /// Otherwise the pin is low.
    connected: bool = false,
    carrier_runs: bool = false,
    /// It stays when the timer stops, like that of the unit timer (DS 31.6.2.4).
    carrier_count: u32 = 0,
    compare: u32 = 0,
    /// Goes to `compare` at the end of a period.
    buffer: ?u32 = null,
    units_run: bool = false,
    unit_count: u32 = 0,
    overflow: bool = false,
    synchronized_at: u64 = 0,

    claimed: bool = false,
    /// Until `stop_transfer` works.
    stuck: bool = false,
    envelope: ?[]const u32 = null,
    beats: usize = 0,
    result: ?dmac.Result = null,
    bus_error_at: ?usize = null,
    /// What each beat of the last transfer brought.
    written: [nec.max_units + 1]u32 = undefined,
    /// Beats without a new overflow.
    early_beats: usize = 0,
    /// Pulses at the pin that had their whole length, and all of them.
    whole_pulses: u32 = 0,
    pulses: u32 = 0,
    high_for: u32 = 0,
    /// Another handler runs then, for longer than a frame.
    preempted_at: ?u64 = null,

    fn access(model: *Output) void {
        model.now += 1;
        if (model.preempted_at == model.now and !model.masked and !model.in_handler) {
            model.in_handler = true;
            defer model.in_handler = false;
            model.run(20 * unit);
        }
        if (model.carrier_runs) {
            model.carrier_count += 1;
            if (model.carrier_count == carrier_period) {
                model.carrier_count = 0;
                if (model.buffer) |value| model.compare = value;
                model.buffer = null;
            }
        }
        model.watch_pin();
        if (model.units_run) {
            model.unit_count += 1;
            if (model.unit_count == unit) {
                model.unit_count = 0;
                model.overflow = true;
                model.beat();
            }
        }
        model.run_handler();
    }

    fn watch_pin(model: *Output) void {
        if (model.is_lit()) {
            if (model.high_for == 0) model.pulses += 1;
            model.high_for += 1;
            if (model.high_for == pulse) model.whole_pulses += 1;
        } else model.high_for = 0;
    }

    fn beat(model: *Output) void {
        const envelope = model.envelope orelse return;
        if (model.bus_error_at == model.beats) {
            model.envelope = null;
            model.result = .bus_error;
            return;
        }
        model.buffer = envelope[model.beats];
        model.written[model.beats] = envelope[model.beats];
        model.beats += 1;
        if (model.beats == envelope.len) {
            model.envelope = null;
            model.result = .done;
        }
    }

    fn run_handler(model: *Output) void {
        if (model.masked or model.in_handler or model.result == null) return;
        model.in_handler = true;
        defer model.in_handler = false;
        model.poll_transfer();
    }

    fn run(model: *Output, us: usize) void {
        for (0..us) |_| model.access();
    }

    fn is_lit(model: *Output) bool {
        return model.connected and model.carrier_runs and model.carrier_count < model.compare;
    }

    fn is_synchronized(model: *Output) bool {
        return model.now >= model.synchronized_at;
    }

    const CriticalSection = struct {
        model: *Output,
        was_masked: bool,

        pub fn leave(cs: CriticalSection) void {
            cs.model.masked = cs.was_masked;
            cs.model.run_handler();
        }
    };

    pub fn enter_critical_section(model: *Output) CriticalSection {
        model.access();
        defer model.masked = true;
        return .{ .model = model, .was_masked = model.masked };
    }

    const Timeout = struct {
        model: *Output,
        end: u64,

        pub fn expired(timer: *Timeout) bool {
            timer.model.access();
            return timer.model.now >= timer.end;
        }
    };

    pub fn timeout(model: *Output, us: u32) Timeout {
        return .{ .model = model, .end = model.now + us };
    }

    pub fn prevent_standby(model: *Output) void {
        model.holds += 1;
    }

    pub fn allow_standby(model: *Output) void {
        model.holds -= 1;
    }

    pub fn start_up(model: *Output) (clocks.Error || error{NoChannel})!void {
        model.access();
        std.debug.assert(model.holds == 1);
        if (model.fault == .no_clock) return error.ChannelInUse;
        std.debug.assert(!model.claimed);
        model.claimed = true;
    }

    pub fn shut_down(model: *Output) void {
        model.access();
        std.debug.assert(model.claimed and model.envelope == null and !model.units_run and !model.connected);
        std.debug.assert(model.holds == 1);
        model.claimed = false;
    }

    pub fn connect_pin(model: *Output, connected: bool) void {
        model.access();
        model.connected = connected;
    }

    pub fn clear_pulse(model: *Output) error{Timeout}!void {
        try model.synchronize();
        model.access();
        model.buffer = null;
        model.compare = 0;
    }

    fn synchronize(model: *Output) error{Timeout}!void {
        if (model.fault == .stuck_timers) return error.Timeout;
        while (!model.is_synchronized()) model.access();
    }

    pub fn clear_overflow(model: *Output) void {
        model.access();
        model.overflow = false;
    }

    pub fn start_transfer(model: *Output, envelope: []const u32) error{Timeout}!void {
        model.access();
        std.debug.assert(model.claimed and model.envelope == null);
        if (model.fault == .stuck_at_start) model.stuck = true;
        if (model.stuck) return error.Timeout;
        model.envelope = envelope;
        model.beats = 0;
        model.result = null;
        // ER 1.16.4.
        if (model.overflow) {
            model.early_beats += 1;
            model.beat();
        }
    }

    pub fn poll_transfer(model: *Output) void {
        const result = model.result orelse return;
        model.result = null;
        const was_masked = model.masked;
        model.masked = true;
        defer model.masked = was_masked;
        model.sender.end(result);
    }

    pub fn stop_transfer(model: *Output) error{Timeout}!void {
        model.access();
        model.envelope = null;
        model.result = null;
        model.stuck = false;
    }

    pub fn start_timers(model: *Output) void {
        model.access();
        model.carrier_runs = true;
        model.access();
        model.units_run = true;
        model.synchronized_at = model.now + 10;
    }

    pub fn stop_timers(model: *Output) error{Timeout}!void {
        try model.synchronize();
        model.access();
        model.units_run = false;
        model.access();
        model.carrier_runs = false;
        model.synchronized_at = model.now + 10;
    }
};

const OutputBench = struct {
    model: Output = .{},
    sender: Sender = undefined,

    fn start(bench: *OutputBench) !void {
        bench.connect();
        try bench.sender.init();
    }

    fn connect(bench: *OutputBench) void {
        bench.sender = .{ .io = &bench.model };
        bench.model.sender = &bench.sender;
    }

    fn expect_dark(bench: *OutputBench) !void {
        try testing.expectEqual(.idle, bench.sender.phase);
        try testing.expect(!bench.model.connected and !bench.model.is_lit());
        try testing.expect(!bench.model.masked);
        // And it stays so.
        const pulses = bench.model.pulses;
        bench.model.run(3 * Output.unit);
        try testing.expectEqual(pulses, bench.model.pulses);
    }

    fn expect_rest(bench: *OutputBench) !void {
        try bench.expect_dark();
        try testing.expect(!bench.model.carrier_runs and !bench.model.units_run);
    }

    /// Sends a frame, and compares its light with the units.
    fn expect_frame(bench: *OutputBench, units: []const bool) !void {
        const model = &bench.model;
        const pulses = model.pulses;
        const whole_pulses = model.whole_pulses;
        try bench.sender.send(units);
        // Until the first beat there is no light.
        while (bench.sender.phase == .sending and model.beats == 0) model.access();
        try testing.expectEqual(pulses, model.pulses);
        try bench.sender.wait(200_000);
        try bench.expect_beats(units);
        try bench.expect_rest();
        var marks: u32 = 0;
        var edges: u32 = 0;
        for (units, 0..) |lit, i| {
            marks += @intFromBool(lit);
            edges += @intFromBool(lit != (i != 0 and units[i - 1]));
        }
        // The last pulse can be cut.
        try testing.expect(model.pulses - pulses <= model.whole_pulses - whole_pulses + 1);
        // A mark begins and ends with a period of the carrier.
        const expected = marks * Output.unit / Output.carrier_period;
        try testing.expect(model.whole_pulses - whole_pulses + edges + 1 >= expected);
        try testing.expect(model.whole_pulses - whole_pulses <= expected + edges + 1);
    }

    fn expect_beats(bench: *OutputBench, units: []const bool) !void {
        try testing.expectEqual(units.len + 1, bench.model.beats);
        for (units, bench.model.written[0..units.len]) |lit, compare| try testing.expectEqual(if (lit) Output.pulse else 0, compare);
        try testing.expectEqual(0, bench.model.written[units.len]);
        try testing.expectEqual(0, bench.model.early_beats);
    }
};

const short_frame = [_]bool{ true, true, false, true, false, false, true };
/// Longer than `short_frame`, as a time-out.
const frame_end_us = 20 * Output.unit;

test "the light of a frame, and after it" {
    var bench: OutputBench = .{};
    try bench.start();
    try bench.expect_frame(&short_frame);
    try bench.expect_frame(&.{});
    var units: [nec.max_units]bool = undefined;
    const used = nec.encode(.{ .address = 0xffff, .command = 0x55 }, &units);
    try testing.expectEqual(nec.max_units, used);
    try bench.expect_frame(&units);
}

test "a late interrupt does not leave the LED on" {
    var bench: OutputBench = .{};
    try bench.start();
    try bench.sender.send(&short_frame);
    bench.model.masked = true;
    bench.model.run((short_frame.len + 2) * Output.unit);
    try testing.expectEqual(.sending, bench.sender.phase);
    const pulses = bench.model.pulses;
    bench.model.run(20 * Output.unit);
    try testing.expectEqual(pulses, bench.model.pulses);
    try testing.expectEqual(pulses, bench.model.whole_pulses);
    try bench.expect_beats(&short_frame);
    bench.model.masked = false;
    // The overflows of this time do not start the next frame early.
    try bench.expect_frame(&short_frame);
}

test "a frame that ends before `send` returns" {
    // Another handler interrupts `send` at each of its accesses.
    for (0..40) |lead| {
        var bench: OutputBench = .{};
        try bench.start();
        try bench.expect_frame(&short_frame);
        bench.model.preempted_at = bench.model.now + lead;
        try bench.sender.send(&short_frame);
        bench.model.preempted_at = null;
        try bench.sender.wait(frame_end_us);
        try bench.expect_beats(&short_frame);
        try bench.expect_rest();
    }
}

test "a wait with interrupts masked" {
    var bench: OutputBench = .{};
    try bench.start();
    bench.model.masked = true;
    try bench.sender.send(&short_frame);
    try testing.expectError(error.Timeout, bench.sender.wait(2 * Output.unit));
    try testing.expectError(error.Busy, bench.sender.send(&short_frame));
    try bench.sender.wait(frame_end_us);
    try testing.expectEqual(.idle, bench.sender.phase);
}

test "a wait looks once more after its time-out" {
    // Another handler interrupts it at each of its accesses, until after the frame.
    for (1..11) |lead| {
        var bench: OutputBench = .{};
        try bench.start();
        try bench.sender.send(&short_frame);
        bench.model.preempted_at = bench.model.now + lead;
        try bench.sender.wait(10);
    }
}

test "stop at any time" {
    for ([_]bool{ false, true }) |masked| {
        var delay: usize = 0;
        while (delay < (short_frame.len + 3) * Output.unit) : (delay += 97) {
            var bench: OutputBench = .{};
            try bench.start();
            try bench.sender.send(&short_frame);
            bench.model.masked = masked;
            bench.model.run(delay);
            bench.sender.stop();
            bench.model.masked = false;
            try bench.expect_rest();
            try bench.sender.wait(0);
            // Without a pulse that the cut frame left.
            try bench.expect_frame(&short_frame);
        }
    }
}

test "a bus error in a mark" {
    for (0..short_frame.len + 1) |beat| {
        var bench: OutputBench = .{};
        try bench.start();
        bench.model.bus_error_at = beat;
        try bench.sender.send(&short_frame);
        try testing.expectError(error.BusError, bench.sender.wait(frame_end_us));
        try bench.expect_rest();
        try bench.sender.wait(0);
        bench.model.bus_error_at = null;
        try bench.expect_frame(&short_frame);
    }
}

test "the next frame drops an old bus error" {
    var bench: OutputBench = .{};
    try bench.start();
    bench.model.bus_error_at = 1;
    try bench.sender.send(&short_frame);
    bench.model.run(5 * Output.unit);
    bench.model.bus_error_at = null;
    try bench.sender.send(&short_frame);
    bench.sender.stop();
    try bench.sender.wait(0);
}

test "calls of the transmitter in each phase" {
    var bench: OutputBench = .{};
    bench.connect();
    const sender = &bench.sender;
    try testing.expectError(error.NotReady, sender.send(&short_frame));
    try testing.expectError(error.NotReady, sender.wait(0));
    sender.stop();
    try sender.deinit();
    try testing.expect(!bench.model.claimed);
    try testing.expectEqual(0, bench.model.holds);

    try sender.init();
    try sender.init();
    try testing.expectEqual(1, bench.model.holds);
    const too_long: [nec.max_units + 1]bool = @splat(true);
    try testing.expectError(error.TooLong, sender.send(&too_long));
    try sender.wait(0);
    sender.stop();
    try bench.expect_rest();

    try sender.send(&short_frame);
    try testing.expectError(error.Busy, sender.init());
    try testing.expectError(error.Busy, sender.send(&short_frame));
    try testing.expectError(error.Busy, sender.deinit());
    try sender.wait(frame_end_us);
    try bench.expect_rest();

    try testing.expectEqual(1, bench.model.holds);
    try sender.deinit();
    try testing.expect(!bench.model.claimed);
    try testing.expectEqual(0, bench.model.holds);
    try testing.expectError(error.NotReady, sender.send(&short_frame));
    try sender.init();
    try bench.expect_frame(&short_frame);
}

test "failures of the transmitter's hardware" {
    var bench: OutputBench = .{};
    bench.connect();
    bench.model.fault = .no_clock;
    try testing.expectError(error.ChannelInUse, bench.sender.init());
    try testing.expectEqual(.off, bench.sender.phase);
    try testing.expectEqual(0, bench.model.holds);
    bench.model.fault = .none;
    try bench.sender.init();
    for ([_]Output.Fault{ .stuck_at_start, .stuck_timers }) |fault| {
        bench.model.fault = fault;
        try testing.expectError(error.Timeout, bench.sender.send(&short_frame));
        try bench.expect_rest();
        bench.model.fault = .none;
        try bench.expect_frame(&short_frame);
    }
    // The LED goes dark even if the timers do not stop.
    try bench.sender.send(&short_frame);
    bench.model.run(3 * Output.unit / 2);
    bench.model.fault = .stuck_timers;
    bench.sender.stop();
    try bench.expect_dark();
    try testing.expect(bench.model.carrier_runs);
    bench.model.fault = .none;
    try bench.expect_frame(&short_frame);
}

/// The two registers of a TCC that a reset uses. A write to `CTRLA` takes some looks at the clock to synchronize.
const ControlTimer = struct {
    const swrst = 1 << 0;
    const enable = 1 << 1;
    /// Of all other registers.
    const others = 0x7_fffc;

    CTRLA: struct {
        fn timer(control: *@This()) *ControlTimer {
            return @alignCast(@fieldParentPtr("CTRLA", control));
        }

        pub fn write_raw(control: *@This(), value: u32) void {
            const self = control.timer();
            std.debug.assert(self.SYNCBUSY.raw & (swrst | enable) == 0);
            // DS 31.6.2.2.
            if (value & swrst != 0) std.debug.assert(!self.enabled);
            self.enabled = value & enable != 0;
            self.resetting = value & swrst != 0;
            self.SYNCBUSY.raw |= value & swrst | enable;
            self.looks = 3;
        }
    } = .{},
    SYNCBUSY: struct { raw: u32 },
    enabled: bool = true,
    resetting: bool = false,
    looks: u32 = 0,
    resets: u32 = 0,
    /// A bit that never clears.
    stuck: u32 = 0,

    pub fn timeout(self: *ControlTimer, us: u32) Timeout {
        return .{ .timer = self, .left = us };
    }

    const Timeout = struct {
        timer: *ControlTimer,
        left: u32,

        pub fn expired(self: *Timeout) bool {
            self.left -= 1;
            const timer = self.timer;
            timer.looks -|= 1;
            if (timer.looks == 0) {
                if (timer.resetting) {
                    timer.resetting = false;
                    timer.resets += 1;
                    timer.SYNCBUSY.raw = 0;
                }
                timer.SYNCBUSY.raw = timer.SYNCBUSY.raw & ~@as(u32, enable) | timer.stuck;
            }
            return self.left == 0;
        }
    };
};

test "a control timer whose synchronization bits stick after a standby can be reset" {
    // ER 1.16.7: until the reset.
    for ([_]u32{ 0, 1 << 2, 1 << 7, ControlTimer.others }) |sticking| {
        var timer: ControlTimer = .{ .SYNCBUSY = .{ .raw = sticking } };
        try infrared.reset_control_timer(&timer, &timer);
        try testing.expectEqual(1, timer.resets);
        try testing.expectEqual(0, timer.SYNCBUSY.raw);
    }
    // These two bits belong to the reset itself.
    for ([_]u32{ ControlTimer.swrst, ControlTimer.enable }) |bit| {
        var timer: ControlTimer = .{ .SYNCBUSY = .{ .raw = bit }, .stuck = bit };
        try testing.expectError(error.Timeout, infrared.reset_control_timer(&timer, &timer));
        try testing.expectEqual(0, timer.resets);
    }
}

/// Ticks of the capturing timer in a microsecond.
const ticks_per_us = 3;
const Listener = infrared.Listener(*Input, nec.Decoder, 16 * ticks_per_us * 1_000_000);

/// The receiver's hardware: a pin whose edges are known in advance, and the capture of DS 30.6.2.7.2.
/// Every access takes one tick.
const Input = struct {
    const Edge = struct { at: u64, is_mark: bool };

    listener: *Listener = undefined,
    now: u64 = 0,
    masked: bool = false,
    in_handler: bool = false,
    /// From the interrupt to its handler.
    handler_delay: u64 = 0,
    line_taken: bool = false,
    holds: usize = 0,

    edges: [600]Edge = undefined,
    edge_count: usize = 0,
    next_edge: usize = 0,

    running: bool = false,
    enabled: bool = false,
    restarted_at: u64 = 0,
    wraps_at: u64 = std.math.maxInt(u64),
    captures: [2]u16 = @splat(0),
    captured: [2]bool = @splat(false),
    overflow: bool = false,
    capture_lost: bool = false,
    raised_at: u64 = 0,
    /// The interrupt controller keeps an interrupt whose enable goes away.
    latched: bool = false,

    /// Appends the edges of a frame that starts at this time.
    fn schedule(model: *Input, units: []const bool, start_us: u64) void {
        var last = false;
        for (units, 0..) |lit, i| {
            if (lit != last) model.add_edge(start_us * ticks_per_us + i * nec.unit_ns * ticks_per_us / 1_000, lit);
            last = lit;
        }
        if (last) model.add_edge(start_us * ticks_per_us + units.len * nec.unit_ns * ticks_per_us / 1_000, false);
    }

    fn add_edge(model: *Input, at: u64, is_mark: bool) void {
        model.edges[model.edge_count] = .{ .at = at, .is_mark = is_mark };
        model.edge_count += 1;
    }

    fn run_until_us(model: *Input, us: u64) void {
        while (model.now < us * ticks_per_us) {
            // Nothing happens in between.
            var next = @min(us * ticks_per_us, model.wraps_at);
            if (model.next_edge < model.edge_count) next = @min(next, model.edges[model.next_edge].at);
            if (model.captured[1]) next = @min(next, model.raised_at + model.handler_delay);
            model.now = @max(next, model.now + 1) - 1;
            model.access();
        }
    }

    fn access(model: *Input) void {
        model.now += 1;
        if (model.running and model.now >= model.wraps_at) {
            model.overflow = true;
            model.wraps_at += 0x1_0000;
        }
        while (model.next_edge < model.edge_count and model.edges[model.next_edge].at <= model.now) {
            const is_mark = model.edges[model.next_edge].is_mark;
            model.next_edge += 1;
            if (!model.running) continue;
            model.capture(@intFromBool(is_mark));
            if (is_mark) model.restart();
        }
        model.run_handler();
    }

    fn restart(model: *Input) void {
        model.restarted_at = model.now;
        model.wraps_at = model.now + 0x1_0000;
    }

    fn capture(model: *Input, channel: u1) void {
        if (model.captured[channel]) {
            model.capture_lost = true;
            return;
        }
        model.captures[channel] = @truncate(model.now - model.restarted_at);
        model.captured[channel] = true;
        if (channel == 1) model.raised_at = model.now;
    }

    fn run_handler(model: *Input) void {
        while (!model.in_handler) {
            if (model.enabled and model.captured[1]) model.latched = true;
            const due = model.now >= model.raised_at + model.handler_delay;
            if (!model.latched or !due or model.masked) return;
            model.latched = false;
            model.in_handler = true;
            defer model.in_handler = false;
            model.listener.interrupt();
        }
    }

    const CriticalSection = struct {
        model: *Input,
        was_masked: bool,

        pub fn leave(cs: CriticalSection) void {
            cs.model.masked = cs.was_masked;
            cs.model.run_handler();
        }
    };

    pub fn enter_critical_section(model: *Input) CriticalSection {
        model.access();
        defer model.masked = true;
        return .{ .model = model, .was_masked = model.masked };
    }

    pub fn prevent_standby(model: *Input) void {
        model.holds += 1;
    }

    pub fn allow_standby(model: *Input) void {
        model.holds -= 1;
    }

    pub fn start_up(model: *Input) eic.Error!void {
        model.access();
        std.debug.assert(model.holds == 1);
        if (model.line_taken) return error.Busy;
        std.debug.assert(!model.running and !model.enabled);
        model.captured = @splat(false);
        model.overflow = false;
        model.capture_lost = false;
        model.running = true;
        model.restart();
    }

    pub fn shut_down(model: *Input) void {
        model.access();
        std.debug.assert(!model.enabled and model.holds == 1);
        model.running = false;
        model.wraps_at = std.math.maxInt(u64);
    }

    pub fn enable_interrupt(model: *Input) void {
        model.access();
        model.enabled = true;
    }

    pub fn disable_interrupt(model: *Input) void {
        model.access();
        model.enabled = false;
    }

    pub fn read_mark(model: *Input) u16 {
        defer model.access();
        model.captured[0] = false;
        return model.captures[0];
    }

    pub fn read_period(model: *Input) u16 {
        defer model.access();
        model.captured[1] = false;
        return model.captures[1];
    }

    pub fn flags(model: *Input) infrared.CaptureFlags {
        defer model.access();
        return .{ .overflow = model.overflow, .capture_lost = model.capture_lost };
    }

    pub fn clear_flags(model: *Input, set: infrared.CaptureFlags) void {
        model.access();
        if (set.overflow) model.overflow = false;
        if (set.capture_lost) model.capture_lost = false;
    }
};

const InputBench = struct {
    model: Input = .{},
    listener: Listener = undefined,

    fn start(bench: *InputBench) !void {
        bench.connect();
        try bench.listener.init();
    }

    fn connect(bench: *InputBench) void {
        bench.listener = .{ .io = &bench.model };
        bench.model.listener = &bench.listener;
    }

    /// The first `count` units of a frame.
    fn schedule(bench: *InputBench, frame: nec.Frame, count: usize, start_us: u64) void {
        var units: [nec.max_units]bool = undefined;
        const used = nec.encode(frame, &units);
        bench.model.schedule(units[0..@min(used, count)], start_us);
    }

    fn expect_status(bench: *InputBench, dropped: u32, overruns: u32) !void {
        try testing.expectEqual(infrared.Status{ .dropped = dropped, .overruns = overruns }, bench.listener.status());
    }
};

const all_units = nec.max_units;
const first: nec.Frame = .{ .address = 0x04, .command = 0x1a };
const second: nec.Frame = .{ .address = 0xbeef, .command = 0x80 };
/// From the start of a frame to the next.
const spacing_us = 108_000;

test "frames, once each" {
    // The time from `init` to the first mark can look like anything.
    for ([_]u64{ 10, 1_125, 13_500, 21_000, 22_000, 90_000 }) |start_us| {
        var bench: InputBench = .{};
        try bench.start();
        bench.schedule(first, all_units, start_us);
        bench.schedule(second, all_units, start_us + spacing_us);
        for ([_]nec.Frame{ first, second }, 0..) |frame, i| {
            try testing.expectEqual(null, bench.listener.poll());
            bench.model.run_until_us(start_us + (i + 1) * spacing_us - 100);
            try testing.expectEqual(frame, bench.listener.poll());
            try testing.expectEqual(null, bench.listener.poll());
        }
        try bench.expect_status(0, 0);
    }
}

test "a frame that is not taken" {
    var bench: InputBench = .{};
    try bench.start();
    bench.schedule(first, all_units, 1_000);
    bench.schedule(second, all_units, 1_000 + spacing_us);
    bench.model.run_until_us(3 * spacing_us);
    try bench.expect_status(0, 1);
    try testing.expectEqual(first, bench.listener.poll());
    try testing.expectEqual(null, bench.listener.poll());
}

test "a frame that breaks off, with a gap after it" {
    var bench: InputBench = .{};
    try bench.start();
    // The header alone is no interval yet.
    bench.schedule(second, 30, 1_000);
    // A wrap and 1.125 ms after the last mark, like a bit.
    const wrap_us = 0x1_0000 / ticks_per_us;
    const last_mark_us = bench.model.edges[bench.model.edge_count - 2].at / ticks_per_us;
    bench.schedule(first, all_units, last_mark_us + wrap_us + 1_125);
    bench.model.run_until_us(2 * spacing_us);
    try testing.expectEqual(first, bench.listener.poll());
    try bench.expect_status(1, 0);
}

test "a handler that comes late" {
    // Up to several marks.
    var delay: u64 = 0;
    while (delay < 6_000 * ticks_per_us) : (delay += 7) {
        var bench: InputBench = .{};
        try bench.start();
        bench.model.handler_delay = delay;
        bench.schedule(first, all_units, 1_000);
        bench.model.run_until_us(spacing_us);
        const frame = bench.listener.poll();
        // Before the end of the mark that it announces.
        if (delay < 560 * ticks_per_us) {
            try testing.expectEqual(first, frame);
            try bench.expect_status(0, 0);
        } else {
            // No wrong frame in any case.
            if (frame) |complete| try testing.expectEqual(first, complete);
        }
        bench.model.handler_delay = 0;
        bench.model.run_until_us(2 * spacing_us);
        bench.schedule(second, all_units, 2 * spacing_us + 1_000);
        bench.model.run_until_us(3 * spacing_us);
        try testing.expectEqual(second, bench.listener.poll());
    }
}

test "interrupts masked in the middle of a frame" {
    var bench: InputBench = .{};
    try bench.start();
    bench.schedule(first, all_units, 1_000);
    bench.schedule(second, all_units, 1_000 + spacing_us);
    // As long as an erase of the flash.
    bench.model.run_until_us(30_000);
    bench.model.masked = true;
    bench.model.run_until_us(36_000);
    bench.model.masked = false;
    bench.model.run_until_us(spacing_us);
    try testing.expectEqual(null, bench.listener.poll());
    try bench.expect_status(1, 0);
    bench.model.run_until_us(2 * spacing_us);
    try testing.expectEqual(second, bench.listener.poll());
    try bench.expect_status(1, 0);
}

test "noise" {
    var bench: InputBench = .{};
    try bench.start();
    var random: std.Random.DefaultPrng = .init(1);
    var at: u64 = 100;
    for (0..100) |_| {
        for ([_]bool{ true, false }) |is_mark| {
            bench.model.add_edge(at, is_mark);
            at += random.random().intRangeAtMost(u64, 30, 3_000);
        }
    }
    const start_us = at / ticks_per_us + 1_000;
    bench.schedule(first, all_units, start_us);
    bench.model.run_until_us(start_us);
    try testing.expectEqual(null, bench.listener.poll());
    bench.model.run_until_us(start_us + spacing_us);
    try testing.expectEqual(first, bench.listener.poll());
    try bench.expect_status(0, 0);
}

test "calls of the receiver in each phase" {
    var bench: InputBench = .{};
    bench.connect();
    const listener = &bench.listener;
    try testing.expectEqual(null, listener.poll());
    listener.deinit();
    try bench.expect_status(0, 0);
    bench.model.line_taken = true;
    try testing.expectError(error.Busy, listener.init());
    try testing.expect(!listener.on);
    try testing.expectEqual(0, bench.model.holds);
    bench.model.line_taken = false;

    try listener.init();
    try listener.init();
    try testing.expectEqual(1, bench.model.holds);
    bench.schedule(first, all_units, 1_000);
    bench.schedule(second, all_units, 1_000 + spacing_us);
    bench.model.run_until_us(2 * spacing_us);
    listener.deinit();
    try testing.expectEqual(0, bench.model.holds);
    try testing.expectEqual(null, listener.poll());
    try bench.expect_status(0, 1);

    // Half a frame does not reach into the next session.
    try listener.init();
    try bench.expect_status(0, 0);
    bench.schedule(first, 60, 2 * spacing_us + 1_000);
    bench.model.run_until_us(2 * spacing_us + 60_000);
    listener.deinit();
    try listener.init();
    bench.schedule(second, all_units, 3 * spacing_us);
    bench.model.run_until_us(4 * spacing_us);
    try testing.expectEqual(second, listener.poll());
    try bench.expect_status(0, 0);
}

test "a frame that is complete right before `deinit`" {
    // The interrupt comes at any access of `deinit`.
    var units: [nec.max_units]bool = undefined;
    const used = nec.encode(first, &units);
    const end = 1_000 * ticks_per_us + (used - 1) * nec.unit_ns * ticks_per_us / 1_000;
    for (0..12) |lead| {
        var bench: InputBench = .{};
        try bench.start();
        bench.schedule(first, all_units, 1_000);
        bench.model.run_until_us((end - 9) / ticks_per_us);
        for (0..lead) |_| bench.model.access();
        bench.listener.deinit();
        try testing.expectEqual(null, bench.listener.poll());
    }
}
