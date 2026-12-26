//! Runs the microphone's state machine on a model of the I2S and of a DMA ring.
const std = @import("std");
const dmac = @import("dmac.zig");
const microphone = @import("pdm_microphone.zig");
const testing = std.testing;

const frames = 8;
const words_per_half = 2 * frames;
const start_up_halves = 7;
const Engine = microphone.Engine(*Model, frames, start_up_halves);

/// The scheduled event runs before the access with its number. The model fails the test at the first step
/// that the data sheet forbids.
const Model = struct {
    const Event = enum { end, end_twice, bus_error, overrun };

    works: bool = true,
    attached: bool = false,
    bus_open: bool = false,
    clocks: [2]bool = @splat(false),
    clock_unit_ready: bool = false,
    serializer_ready: bool = false,
    /// Of the last write to `CTRLA`.
    state: microphone.Control = .off,
    /// `is_control_synchronized` is false so many more times.
    busy: usize = 0,
    control_writes: usize = 0,
    /// The synchronization of this write does not end.
    stuck_write: ?usize = null,
    /// The synchronization of this write ends after the driver has given up.
    late_write: ?usize = null,
    overrun: bool = false,

    ring: enum { free, idle, running } = .free,
    stream: dmac.Stream = undefined,
    /// Halves that the DMAC has filled since the start of the ring.
    ended: usize = 0,
    /// Those that the interrupt handler has not reported. With two, nothing receives until it runs.
    waiting: u2 = 0,
    /// The last half that began after such a pause.
    late_half: ?usize = null,
    masked: bool = false,

    claim_error: ?error{ NoChannel, Timeout } = null,
    /// Another user has the clock of this unit.
    taken_clock: ?u1 = null,
    /// This clock starts, but too late for the driver.
    late_clock: ?u1 = null,
    /// This clock does not stop.
    endless_clock: ?u1 = null,
    ring_error: ?error{Timeout} = null,
    ring_never_stops: bool = false,

    accesses: usize = 0,
    event_at: ?usize = null,
    event: Event = undefined,
    /// The end of a half at each access from `event_at` on.
    repeats: bool = false,

    fn access(model: *Model) void {
        if (model.event_at == model.accesses) {
            model.event_at = if (model.repeats) model.accesses + 1 else null;
            model.run(model.event);
        }
        model.accesses += 1;
    }

    fn schedule(model: *Model, after: usize, event: Event) void {
        model.event_at = model.accesses + after;
        model.event = event;
    }

    fn run(model: *Model, event: Event) void {
        switch (event) {
            .end => model.end_half(),
            .end_twice => for (0..2) |_| model.end_half(),
            .overrun => model.overrun = true,
            .bus_error => {
                if (model.ring != .running) return;
                model.ring = .idle;
                model.stream.on_half.function(model.stream.on_half.context, .bus_error);
            },
        }
    }

    /// The DMAC fills the rest of a half and at once the first words of the next one.
    fn end_half(model: *Model) void {
        if (model.ring != .running or model.state != .receiving or model.waiting == 2) return;
        model.fill(model.ended, words_per_half);
        model.ended += 1;
        model.waiting += 1;
        if (model.waiting != 2) model.fill(model.ended, 2);
        if (!model.masked) model.report();
    }

    fn fill(model: *Model, half: usize, count: usize) void {
        const memory: *[2][words_per_half]u32 = @ptrFromInt(model.stream.buffer);
        const words = half_words(half);
        @memcpy(memory[half % 2][0..count], words[0..count]);
    }

    fn report(model: *Model) void {
        const goes_on_late = model.waiting == 2;
        while (model.waiting != 0) {
            const half = model.ended - model.waiting;
            model.waiting -= 1;
            model.stream.on_half.function(model.stream.on_half.context, .{ .ended = .{
                .half = @intCast(half % 2),
                .paused = half == model.late_half,
            } });
        }
        if (goes_on_late) {
            model.late_half = model.ended;
            model.fill(model.ended, 2);
        }
    }

    fn unmask(model: *Model) void {
        model.masked = false;
        model.report();
    }

    pub fn works_on_this_revision(model: *Model) bool {
        return model.works;
    }

    pub fn attach(model: *Model) error{Timeout}!void {
        model.attached = true;
    }

    pub fn detach(model: *Model) void {
        std.debug.assert(!model.bus_open);
        model.attached = false;
    }

    fn clocks_open(model: *const Model) bool {
        return model.bus_open and model.clocks[0] and model.clocks[1];
    }

    pub fn open_bus(model: *Model) void {
        std.debug.assert(model.attached);
        model.bus_open = true;
    }

    pub fn close_bus(model: *Model) void {
        // ER 1.5.1.
        std.debug.assert(!model.clocks[0] and !model.clocks[1]);
        model.bus_open = false;
    }

    pub fn connect_clock(model: *Model, unit: u1) error{ Timeout, ChannelInUse }!void {
        std.debug.assert(model.bus_open);
        if (model.taken_clock == unit) return error.ChannelInUse;
        model.clocks[unit] = true;
        if (model.late_clock == unit) return error.Timeout;
    }

    pub fn disconnect_clock(model: *Model, unit: u1) error{Timeout}!void {
        std.debug.assert(model.taken_clock != unit);
        // Only an I2S that hangs loses its clocks while it is enabled.
        std.debug.assert(model.bus_open and (!model.enabled() or model.busy != 0));
        if (model.endless_clock == unit) return error.Timeout;
        model.clocks[unit] = false;
    }

    pub fn claim_ring(model: *Model) error{ NoChannel, Timeout }!dmac.Ring {
        if (model.claim_error) |err| return err;
        std.debug.assert(model.ring == .free);
        model.ring = .idle;
        return .{ .number = 0 };
    }

    pub fn start_ring(model: *Model, _: dmac.Ring, stream: dmac.Stream) error{ InvalidLength, Timeout }!void {
        // A word that arrives before the ring runs is an overrun soon.
        std.debug.assert(model.ring == .idle and !model.enabled());
        if (model.ring_error) |err| return err;
        std.debug.assert(stream.half_length == words_per_half and stream.beat == .word and stream.direction == .to_memory);
        std.debug.assert(stream.register == model.data_register() and stream.priority == .level2);
        // I2S RX 1, DS 20.8.19.
        std.debug.assert(@backingInt(stream.trigger) == 0x2a);
        model.stream = stream;
        model.ended = 0;
        model.waiting = 0;
        model.late_half = null;
        model.ring = .running;
    }

    pub fn stop_ring(model: *Model, _: dmac.Ring) error{Timeout}!void {
        std.debug.assert(model.ring != .free);
        if (model.ring_never_stops) return error.Timeout;
        model.ring = .idle;
        model.waiting = 0;
    }

    pub fn release_ring(model: *Model, _: dmac.Ring) void {
        std.debug.assert(model.ring == .idle);
        model.ring = .free;
    }

    pub fn data_register(_: *Model) usize {
        return 0x4200_5034;
    }

    fn enabled(model: *const Model) bool {
        return switch (model.state) {
            .off, .reset => false,
            .enabled, .clocked, .receiving => true,
        };
    }

    /// A write that turns off the serializer together with its clock unit and the I2S leaves the serializer's
    /// flag set for ever. The model does this for every write that turns off more than one of them.
    fn turns_off_too_much(model: *const Model, state: microphone.Control) bool {
        return state != .reset and model.enabled() and @backingInt(model.state) > @backingInt(state) + 1;
    }

    pub fn control(model: *Model, state: microphone.Control) void {
        model.access();
        std.debug.assert(model.clocks_open());
        // DS 29.6.10, a bus error.
        std.debug.assert(model.busy == 0);
        // A ring stops before the source of its triggers does.
        std.debug.assert(!model.enabled() or model.ring != .running);
        switch (state) {
            .off => {},
            .enabled, .clocked => std.debug.assert(@backingInt(model.state) > @backingInt(state)),
            .reset => {
                // ER 1.10.5.
                std.debug.assert(!model.enabled());
                model.clock_unit_ready = false;
                model.serializer_ready = false;
            },
            .receiving => std.debug.assert(!model.enabled() and model.clock_unit_ready and model.serializer_ready),
        }
        const stuck = model.stuck_write == model.control_writes or model.turns_off_too_much(state);
        const late = model.late_write == model.control_writes;
        model.busy = if (stuck) std.math.maxInt(usize) else if (late) 15_000 else 3;
        model.state = state;
        model.control_writes += 1;
    }

    pub fn is_control_synchronized(model: *Model) bool {
        model.access();
        std.debug.assert(model.clocks_open());
        if (model.busy == 0) return true;
        model.busy -= 1;
        return false;
    }

    pub fn configure_clock_unit(model: *Model) void {
        std.debug.assert(!model.enabled() and model.busy == 0);
        model.clock_unit_ready = true;
    }

    pub fn configure_serializer(model: *Model) void {
        std.debug.assert(!model.enabled() and model.busy == 0);
        model.serializer_ready = true;
    }

    pub fn has_overrun(model: *Model) bool {
        model.access();
        return model.overrun;
    }

    pub fn clear_overrun(model: *Model) void {
        model.access();
        model.overrun = false;
    }

    pub fn barrier(model: *Model) void {
        model.access();
    }

    const Timeout = struct {
        model: *Model,
        left: u32,

        pub fn expired(timer: *Timeout) bool {
            timer.model.access();
            if (timer.left == 0) return true;
            timer.left -= 1;
            return false;
        }
    };

    /// Counts looks at the time instead of microseconds.
    pub fn timeout(model: *Model, looks: u32) Timeout {
        return .{ .model = model, .left = looks };
    }
};

/// What the microphone sends while the DMAC fills this half.
fn half_words(half: usize) [words_per_half]u32 {
    var random: std.Random.DefaultPrng = .init(half);
    var words: [words_per_half]u32 = undefined;
    for (&words) |*word| word.* = random.random().int(u32);
    return words;
}

const Bench = struct {
    model: Model = .{},
    engine: Engine = undefined,

    fn set_up(bench: *Bench) !void {
        bench.engine = .{ .io = &bench.model };
        try bench.engine.init();
    }

    fn start(bench: *Bench) !void {
        try bench.set_up();
        try bench.engine.start();
    }

    /// Up to the first samples.
    fn record(bench: *Bench) !void {
        try bench.start();
        for (0..start_up_halves + 1) |_| bench.model.end_half();
        try bench.expect_samples(start_up_halves, true, 0);
    }

    /// Reads, and expects the samples of this half.
    fn expect_samples(bench: *Bench, half: usize, gap: bool, looks: u32) !void {
        var expected: [frames]i16 = undefined;
        var decimator = bench.engine.decimator;
        decimator.decimate(&half_words(half), &expected);
        var samples: [frames]i16 = undefined;
        const received = try bench.engine.read(&samples, looks);
        try testing.expectEqualSlices(i16, &expected, &samples);
        try testing.expectEqual(gap, received.gap);
    }

    fn expect_stopped(bench: *Bench) !void {
        try testing.expectEqual(.off, bench.engine.status().phase);
        try testing.expect(!bench.model.enabled());
        try bench.expect_no_clocks();
        try testing.expectEqual(.free, bench.model.ring);
    }

    fn expect_no_clocks(bench: *Bench) !void {
        try testing.expectEqual([2]bool{ false, false }, bench.model.clocks);
        try testing.expect(!bench.model.bus_open);
    }
};

test "init and deinit" {
    var bench: Bench = .{ .model = .{ .works = false } };
    try testing.expectError(error.NotSupported, bench.set_up());
    try bench.engine.deinit();

    bench = .{};
    try bench.start();
    for (0..2) |phase| {
        try testing.expectError(error.Busy, bench.engine.init());
        try testing.expectError(error.Busy, bench.engine.deinit());
        if (phase == 0) bench.model.run(.bus_error);
    }
    try testing.expectEqual(.faulted, bench.engine.status().phase);
    try bench.engine.stop();
    try bench.engine.deinit();
    try testing.expect(!bench.model.attached);
}

test "the samples follow the microphone after its start-up" {
    var bench: Bench = .{};
    try bench.start();
    // A second call changes nothing.
    try bench.engine.start();
    var samples: [frames]i16 = undefined;
    for (0..start_up_halves) |_| {
        try testing.expectError(error.Timeout, bench.engine.read(&samples, 5));
        try testing.expectEqual(.starting, bench.engine.status().phase);
        bench.model.end_half();
    }
    try testing.expectError(error.Timeout, bench.engine.read(&samples, 5));
    try testing.expectEqual(.recording, bench.engine.status().phase);

    for (start_up_halves..start_up_halves + 5) |half| {
        // It ends while `read` waits.
        bench.model.schedule(4, .end);
        try bench.expect_samples(half, half == start_up_halves, 5);
    }
    try testing.expectEqual(microphone.Status{ .phase = .recording, .lost_halves = 0, .overruns = 0 }, bench.engine.status());
}

test "a first read long after the start gets the newest half" {
    var bench: Bench = .{};
    try bench.start();
    for (0..20) |_| bench.model.end_half();
    try bench.expect_samples(19, true, 0);
    try testing.expectEqual(0, bench.engine.status().lost_halves);
}

test "a late read gets the newest half and reports the gap" {
    for (2..6) |new| {
        var bench: Bench = .{};
        try bench.record();
        for (0..new) |_| bench.model.end_half();
        try bench.expect_samples(start_up_halves + new, true, 0);
        try testing.expectEqual(new - 1, bench.engine.status().lost_halves);
        bench.model.end_half();
        try bench.expect_samples(start_up_halves + new + 1, false, 0);
    }
}

test "a half that is overwritten at any time during read is not returned" {
    var thrown_away: usize = 0;
    for ([_]Model.Event{ .end, .end_twice }) |event| {
        const step: usize = if (event == .end) 1 else 2;
        for (0..12) |after| {
            var bench: Bench = .{};
            try bench.record();
            bench.model.end_half();
            var decimator = bench.engine.decimator;
            bench.model.schedule(after, event);
            var samples: [frames]i16 = undefined;
            const received = try bench.engine.read(&samples, 5);

            const half = bench.engine.taken - 1;
            const first = start_up_halves + 1;
            try testing.expect(half == first or half == first + step);
            var expected: [frames]i16 = undefined;
            decimator.decimate(&half_words(half), &expected);
            try testing.expectEqualSlices(i16, &expected, &samples);
            try testing.expectEqual(half != first, received.gap);
            try testing.expectEqual(half - first, bench.engine.status().lost_halves);
            if (half != first and after > 0) thrown_away += 1;
        }
    }
    try testing.expect(thrown_away != 0);
}

test "a read that is overtaken each time ends with its time-out" {
    var bench: Bench = .{};
    try bench.record();
    bench.model.schedule(0, .end);
    bench.model.repeats = true;
    var samples: [frames]i16 = undefined;
    try testing.expectError(error.Timeout, bench.engine.read(&samples, 5));
    bench.model.repeats = false;
    bench.model.event_at = null;
    bench.model.end_half();
    try bench.expect_samples(bench.model.ended - 1, true, 0);
}

test "with interrupts masked a read ends with its time-out" {
    var bench: Bench = .{};
    try bench.record();
    bench.model.masked = true;
    bench.model.schedule(1, .end);
    var samples: [frames]i16 = undefined;
    try testing.expectError(error.Timeout, bench.engine.read(&samples, 5));
    bench.model.unmask();
    try bench.expect_samples(start_up_halves + 1, false, 0);
    // The ring pauses after two.
    bench.model.masked = true;
    for (0..3) |_| bench.model.end_half();
    bench.model.unmask();
    try bench.expect_samples(start_up_halves + 3, true, 0);
    try testing.expectEqual(1, bench.engine.status().lost_halves);
    // Words are missing before this one, although no half is lost.
    bench.model.end_half();
    try bench.expect_samples(start_up_halves + 4, true, 0);
    bench.model.end_half();
    try bench.expect_samples(start_up_halves + 5, false, 0);
    try testing.expectEqual(1, bench.engine.status().lost_halves);
}

test "a pause that read sees at any time is a gap in the half after it" {
    var after: usize = 0;
    while (true) : (after += 1) {
        var bench: Bench = .{};
        try bench.record();
        bench.model.masked = true;
        for (0..2) |_| bench.model.end_half();
        bench.model.unmask();
        try bench.expect_samples(start_up_halves + 2, true, 0);
        // The late half ends between any two accesses of a `read`, or after it.
        bench.model.schedule(after, .end);
        var samples: [frames]i16 = undefined;
        const received = bench.engine.read(&samples, 0) catch |err| blk: {
            try testing.expectEqual(error.Timeout, err);
            break :blk null;
        };
        const inside = bench.model.event_at == null;
        if (received) |result| {
            try testing.expect(result.gap);
        } else if (inside) {
            try bench.expect_samples(start_up_halves + 3, true, 0);
        } else break;
        bench.model.end_half();
        try bench.expect_samples(start_up_halves + 4, false, 0);
    }
    try testing.expect(after > 0);
}

test "pauses during the start-up are no gap later" {
    var bench: Bench = .{};
    try bench.start();
    for (0..start_up_halves) |_| {
        bench.model.masked = true;
        for (0..2) |_| bench.model.end_half();
        bench.model.unmask();
    }
    bench.model.end_half();
    try bench.expect_samples(2 * start_up_halves, true, 0);
    bench.model.end_half();
    try bench.expect_samples(2 * start_up_halves + 1, false, 0);
}

test "an overrun is a gap in two results, since the word can be missing in either" {
    var bench: Bench = .{};
    try bench.start();
    // The start-up does not count.
    bench.model.overrun = true;
    for (0..start_up_halves + 1) |_| bench.model.end_half();
    try bench.expect_samples(start_up_halves, true, 0);
    try testing.expectEqual(0, bench.engine.status().overruns);

    bench.model.end_half();
    bench.model.schedule(1, .overrun);
    try bench.expect_samples(start_up_halves + 1, true, 0);
    try testing.expectEqual(1, bench.engine.status().overruns);
    bench.model.end_half();
    try bench.expect_samples(start_up_halves + 2, true, 0);
    bench.model.end_half();
    try bench.expect_samples(start_up_halves + 3, false, 0);
    try testing.expectEqual(1, bench.engine.status().overruns);
}

test "a DMA error in each phase" {
    for (0..start_up_halves + 3) |halves| {
        var bench: Bench = .{};
        try bench.start();
        for (0..halves) |_| bench.model.end_half();
        var samples: [frames]i16 = undefined;
        if (halves > start_up_halves) _ = try bench.engine.read(&samples, 0);
        bench.model.schedule(1, .bus_error);
        try testing.expectError(error.BusError, bench.engine.read(&samples, 5));
        try testing.expectError(error.BusError, bench.engine.start());
        try testing.expectEqual(.faulted, bench.engine.status().phase);
        try bench.engine.stop();
        try bench.expect_stopped();
        try testing.expectError(error.NotRunning, bench.engine.read(&samples, 5));
        try bench.engine.start();
        for (0..start_up_halves + 1) |_| bench.model.end_half();
        try bench.expect_samples(start_up_halves, true, 0);
    }
}

test "stop in each phase" {
    var bench: Bench = .{};
    try bench.set_up();
    var samples: [frames]i16 = undefined;
    try testing.expectError(error.NotRunning, bench.engine.read(&samples, 5));
    try bench.engine.stop();
    try bench.engine.start();
    try bench.engine.stop();
    try bench.expect_stopped();

    try bench.record();
    for (0..2) |_| bench.model.end_half();
    bench.model.overrun = true;
    try bench.expect_samples(start_up_halves + 2, true, 0);
    try testing.expectEqual(microphone.Status{ .phase = .recording, .lost_halves = 1, .overruns = 1 }, bench.engine.status());
    for (0..2) |_| bench.model.end_half();
    try bench.engine.stop();
    try bench.expect_stopped();
    // Nothing of the last run is left.
    try bench.engine.start();
    try testing.expectEqual(microphone.Status{ .phase = .starting, .lost_halves = 0, .overruns = 0 }, bench.engine.status());
    for (0..start_up_halves + 1) |_| bench.model.end_half();
    try testing.expectEqual(0, bench.engine.decimator.average);
    try bench.expect_samples(start_up_halves, true, 0);
}

test "a start that fails leaves everything off" {
    const Failure = union(enum) {
        claim: error{ NoChannel, Timeout },
        taken_clock: u1,
        late_clock: u1,
        write: usize,
        late_write: usize,
        ring: error{Timeout},
    };
    for ([_]Failure{
        .{ .claim = error.NoChannel },
        .{ .claim = error.Timeout },
        .{ .taken_clock = 0 },
        .{ .taken_clock = 1 },
        .{ .late_clock = 0 },
        .{ .late_clock = 1 },
        .{ .write = 0 },
        .{ .write = 1 },
        .{ .late_write = 0 },
        .{ .late_write = 1 },
        .{ .ring = error.Timeout },
    }) |failure| {
        var bench: Bench = .{};
        try bench.set_up();
        const expected: anyerror = switch (failure) {
            .claim => |err| blk: {
                bench.model.claim_error = err;
                break :blk err;
            },
            .taken_clock => |unit| blk: {
                bench.model.taken_clock = unit;
                break :blk error.ChannelInUse;
            },
            .late_clock => |unit| blk: {
                bench.model.late_clock = unit;
                break :blk error.Timeout;
            },
            .write => |number| blk: {
                bench.model.stuck_write = number;
                break :blk error.Timeout;
            },
            .late_write => |number| blk: {
                bench.model.late_write = number;
                break :blk error.Timeout;
            },
            .ring => |err| blk: {
                bench.model.ring_error = err;
                break :blk err;
            },
        };
        try testing.expectError(expected, bench.engine.start());
        try testing.expectEqual(.off, bench.engine.status().phase);
        try bench.expect_no_clocks();
        try testing.expectEqual(.free, bench.model.ring);

        // The last write of a failed `start` can have left the I2S on.
        bench.model = .{ .attached = true, .state = bench.model.state };
        try bench.engine.start();
        for (0..start_up_halves + 1) |_| bench.model.end_half();
        try bench.expect_samples(start_up_halves, true, 0);
    }
}

test "another stop goes on where one failed" {
    for (0..3) |write| {
        var bench: Bench = .{};
        try bench.record();
        const first = bench.model.control_writes;
        bench.model.stuck_write = first + write;
        try testing.expectError(error.Timeout, bench.engine.stop());
        try testing.expectError(error.Timeout, bench.engine.stop());
        try testing.expectEqual(first + write + 1, bench.model.control_writes);
        try testing.expect(bench.engine.status().phase != .off);

        bench.model.busy = 0;
        try bench.engine.stop();
        // The serializer, its clock unit and the I2S, each once.
        try testing.expectEqual(first + 3, bench.model.control_writes);
        try bench.expect_stopped();
        try bench.engine.start();
    }
}

test "a clock that does not stop keeps the bus gate open" {
    for (0..2) |unit| {
        var bench: Bench = .{};
        try bench.set_up();
        bench.model.endless_clock = @intCast(unit);
        bench.model.ring_error = error.Timeout;
        // The model asserts that the gate does not close (ER 1.5.1).
        try testing.expectError(error.Timeout, bench.engine.start());
        try testing.expect(bench.model.bus_open);

        bench.model.ring_error = null;
        try bench.engine.start();
        try testing.expectError(error.Timeout, bench.engine.stop());
        try testing.expect(bench.model.bus_open);
        bench.model.endless_clock = null;
        try bench.engine.stop();
        try bench.expect_stopped();
    }
}

test "a ring that does not stop is not given back" {
    // In `start`, nobody gets it.
    var bench: Bench = .{};
    try bench.set_up();
    bench.model.ring_error = error.Timeout;
    bench.model.ring_never_stops = true;
    try testing.expectError(error.Timeout, bench.engine.start());
    try testing.expectEqual(.idle, bench.model.ring);

    // `stop` can be tried again.
    bench = .{};
    try bench.record();
    bench.model.ring_never_stops = true;
    try testing.expectError(error.Timeout, bench.engine.stop());
    try testing.expectError(error.Busy, bench.engine.deinit());
    bench.model.ring_never_stops = false;
    try bench.engine.stop();
    try bench.expect_stopped();
}
