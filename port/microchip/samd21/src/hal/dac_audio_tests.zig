//! Runs the output's state machine on a model of the DAC, its timer, the amplifier and a DMA ring.
const std = @import("std");
const microzig = @import("microzig");
const dmac = @import("dmac.zig");
const dac_audio = @import("dac_audio.zig");
const Digital_IO = microzig.drivers.base.Digital_IO;
const testing = std.testing;

const frames = 4;
const queue_frames = 16;
const settle_ms = 50;
const Engine = dac_audio.Engine(*Model, frames, queue_frames);
/// The samples that the DAC makes of a half. It drops the lower six bits.
const Half = [frames]i16;
const silence: Half = @splat(0);

/// The scheduled event runs before the access with its number. The model fails the test at the first step
/// that the data sheet forbids or that could be heard.
const Model = struct {
    const Event = enum { end, pause, bus_error };

    // The amplifier.
    holds: usize = 0,
    has_direction: bool = false,
    is_loud: bool = true,
    amplifier_writes: usize = 0,
    /// The writes from here on fail.
    amplifier_breaks_at: ?usize = null,

    // The DAC and its timer.
    buses_open: bool = false,
    timer_clock: bool = false,
    dac_clock: bool = false,
    dac: enum { unknown, reset, configured, on, off } = .unknown,
    level: ?u16 = null,
    pin: bool = false,
    timer: enum { unknown, off, reset, on } = .unknown,
    has_period: bool = false,
    /// `is_synchronized` is false so many more times.
    busy: std.enums.EnumArray(dac_audio.Block, usize) = .initFill(0),
    writes: usize = 0,
    /// The synchronization of this write to either block does not end.
    stuck_write: ?usize = null,
    timer_clock_error: ?error{ Timeout, ChannelInUse } = null,
    dac_clock_error: ?error{ Timeout, ChannelInUse } = null,
    dac_clock_never_stops: bool = false,

    // The ring.
    ring: enum { free, idle, running, stuck } = .free,
    stream: dmac.Stream = undefined,
    /// Halves that have ended since the start of the ring.
    ended: usize = 0,
    /// Those that the handler has not served yet. With two, the DMAC plays nothing until it has.
    waiting: usize = 0,
    /// The half that began after the last such pause.
    late_half: ?usize = null,
    is_masked: bool = false,
    in_handler: bool = false,
    /// The other half ends while the handler fills the next one.
    is_slow: bool = false,
    claim_error: ?dmac.ClaimRingError = null,
    ring_error: ?error{Timeout} = null,
    ring_never_stops: bool = false,

    /// Each half that the DMAC has begun since the start of the ring, and what the last one holds.
    played: [128]Half = undefined,
    played_count: usize = 0,
    playing: [frames]u16 = undefined,
    /// Milliseconds since the DAC left mid-scale or took a value from the CPU, and since the amplifier went off.
    settled_ms: u32 = 0,
    quiet_ms: u32 = 0,

    accesses: usize = 0,
    event_at: ?usize = null,
    event: Event = undefined,
    /// Accesses from one event to the next. Null is for a single event.
    period: ?usize = null,

    fn access(model: *Model) void {
        if (model.event_at == model.accesses and !model.in_handler) {
            model.event_at = if (model.period) |period| model.accesses + period else null;
            model.run(model.event);
        }
        if (!model.in_handler) model.accesses += 1;
    }

    fn schedule(model: *Model, after: usize, event: Event) void {
        model.event_at = model.accesses + after;
        model.event = event;
    }

    fn run(model: *Model, event: Event) void {
        if (model.ring != .running or model.timer != .on) return;
        switch (event) {
            .end => model.end_half(),
            .pause => {
                model.is_masked = true;
                for (0..2) |_| model.end_half();
                model.unmask();
            },
            .bus_error => {
                model.ring = .idle;
                model.call(.bus_error);
            },
        }
    }

    fn memory(model: *const Model) *const [2][frames]u16 {
        return @ptrFromInt(model.stream.buffer);
    }

    fn end_half(model: *Model) void {
        if (model.waiting == 2) return;
        // The half was the DMAC's.
        std.debug.assert(std.mem.eql(u16, &model.playing, &model.memory()[model.ended % 2]));
        model.ended += 1;
        model.waiting += 1;
        if (model.waiting != 2) model.begin_half();
        if (!model.is_masked and !model.in_handler) model.report();
    }

    fn begin_half(model: *Model) void {
        model.playing = model.memory()[model.ended % 2];
        for (&model.played[model.played_count], model.playing) |*sample, level|
            sample.* = @bitCast((level & 0xffc0) ^ 0x8000);
        model.played_count += 1;
        model.level = model.playing[frames - 1];
        for (model.playing) |level| if (level != 0x8000) {
            model.settled_ms = 0;
        };
    }

    /// The ring's handler. If both halves have ended when it could arm the first one, it serves the other
    /// one too and starts again with the first.
    fn report(model: *Model) void {
        const half = model.ended - model.waiting;
        model.call(.{ .ended = .{ .half = @intCast(half % 2), .paused = half == model.late_half } });
        const has_paused = model.waiting == 2;
        if (has_paused) {
            model.call(.{ .ended = .{ .half = @intCast((half + 1) % 2), .paused = false } });
            model.late_half = model.ended;
        }
        model.waiting = 0;
        if (has_paused) model.begin_half();
    }

    fn unmask(model: *Model) void {
        model.is_masked = false;
        if (model.waiting != 0) model.report();
    }

    fn call(model: *Model, half: dmac.Half) void {
        std.debug.assert(!model.in_handler);
        model.in_handler = true;
        defer model.in_handler = false;
        model.stream.on_half.function(model.stream.on_half.context, half);
    }

    fn halves(model: *const Model) []const Half {
        return model.played[0..model.played_count];
    }

    fn amplifier(model: *Model) dac_audio.Amplifier {
        const vtable = struct {
            const table: Digital_IO.VTable = .{
                .set_direction_fn = set_direction,
                .set_bias_fn = undefined,
                .write_fn = write_amplifier,
                .read_fn = undefined,
            };
        };
        return .{ .enable = .{ .ptr = model, .vtable = &vtable.table }, .active = .low };
    }

    fn set_direction(context: *anyopaque, direction: Digital_IO.Direction) Digital_IO.SetDirError!void {
        const model: *Model = @ptrCast(@alignCast(context));
        // The level is right before the pin drives it.
        std.debug.assert(!model.is_loud and direction == .output);
        model.has_direction = true;
    }

    fn write_amplifier(context: *anyopaque, state: Digital_IO.State) Digital_IO.WriteError!void {
        const model: *Model = @ptrCast(@alignCast(context));
        model.access();
        // An interrupt handler must not use it.
        std.debug.assert(!model.in_handler);
        defer model.amplifier_writes += 1;
        if (model.amplifier_breaks_at) |first| if (model.amplifier_writes >= first) return error.IoError;
        const on = state == .low;
        if (on) {
            // An error just before this leaves the DAC at mid-scale.
            std.debug.assert(model.has_direction and model.ring != .free);
            std.debug.assert(model.dac == .on and model.pin and model.settled_ms >= settle_ms);
            for (model.halves()) |half| std.debug.assert(std.mem.eql(i16, &half, &silence));
        } else if (model.is_loud) model.quiet_ms = 0;
        model.is_loud = on;
    }

    /// A step of the output, which the amplifier would make audible.
    fn expect_quiet(model: *const Model) void {
        std.debug.assert(!model.is_loud or model.amplifier_breaks_at != null);
    }

    pub fn prevent_standby(model: *Model) void {
        model.holds += 1;
    }

    pub fn allow_standby(model: *Model) void {
        model.holds -= 1;
    }

    pub fn open_buses(model: *Model) void {
        std.debug.assert(model.holds == 1);
        model.buses_open = true;
    }

    pub fn close_dac_bus(model: *Model) void {
        std.debug.assert(model.holds == 1);
        // ER 1.5.1.
        std.debug.assert(!model.dac_clock);
        model.buses_open = false;
    }

    pub fn connect_timer_clock(model: *Model) error{ Timeout, ChannelInUse }!void {
        std.debug.assert(model.buses_open);
        if (model.timer_clock_error) |err| return err;
        model.timer_clock = true;
    }

    pub fn connect_dac_clock(model: *Model) error{ Timeout, ChannelInUse }!void {
        std.debug.assert(model.buses_open);
        if (model.dac_clock_error) |err| {
            // It starts too late for the driver.
            if (err == error.Timeout) model.dac_clock = true;
            return err;
        }
        model.dac_clock = true;
    }

    pub fn disconnect_dac_clock(model: *Model) error{Timeout}!void {
        std.debug.assert(model.dac_clock_error != @as(?error{ Timeout, ChannelInUse }, error.ChannelInUse));
        std.debug.assert(model.buses_open);
        if (model.dac_clock_never_stops) return error.Timeout;
        model.dac_clock = false;
    }

    fn write_block(model: *Model, block: dac_audio.Block) void {
        model.access();
        std.debug.assert(model.buses_open);
        std.debug.assert(if (block == .dac) model.dac_clock else model.timer_clock);
        // DS 35.6.7 for the DAC.
        std.debug.assert(model.busy.get(block) == 0);
        model.busy.set(block, if (model.stuck_write == model.writes) std.math.maxInt(usize) else 3);
        model.writes += 1;
    }

    pub fn is_synchronized(model: *Model, comptime block: dac_audio.Block) bool {
        model.access();
        std.debug.assert(model.buses_open);
        const left = model.busy.getPtr(block);
        if (left.* == 0) return true;
        left.* -= 1;
        return false;
    }

    pub fn control_dac(model: *Model, state: dac_audio.Control) void {
        model.write_block(.dac);
        model.expect_quiet();
        model.settled_ms = 0;
        model.dac = switch (state) {
            .reset => .reset,
            .off => .off,
            .on => blk: {
                std.debug.assert(model.dac == .configured);
                break :blk .on;
            },
        };
        if (state != .on) model.level = null;
    }

    pub fn configure_dac(model: *Model) void {
        // DS 35.6.2.1.
        std.debug.assert(model.dac == .reset and model.busy.get(.dac) == 0);
        model.dac = .configured;
    }

    pub fn write_dac(model: *Model, level: u16) void {
        model.write_block(.dac);
        model.expect_quiet();
        std.debug.assert(model.dac == .on and (model.ring == .free or model.ring == .idle));
        model.level = level;
        model.settled_ms = 0;
    }

    pub fn set_pin(model: *Model, connected: bool) void {
        model.expect_quiet();
        if (connected) std.debug.assert(model.level == 0x8000);
        model.pin = connected;
    }

    pub fn control_timer(model: *Model, state: dac_audio.Control) void {
        // The handler stops it without a look at the synchronization.
        if (!model.in_handler) model.write_block(.timer);
        // A ring stops before the source of its triggers does.
        if (state != .on) std.debug.assert(model.ring != .running);
        switch (state) {
            .off => model.timer = .off,
            .reset => {
                // DS 30.6.2.2.
                std.debug.assert(model.timer == .off);
                model.timer = .reset;
                model.has_period = false;
            },
            .on => {
                std.debug.assert(model.timer == .off and model.has_period);
                // It finds the ring ready.
                std.debug.assert(model.ring == .running);
                model.timer = .on;
            },
        }
    }

    pub fn set_timer_period(model: *Model) void {
        model.write_block(.timer);
        std.debug.assert(model.timer == .off);
        model.has_period = true;
    }

    pub fn claim_ring(model: *Model) dmac.ClaimRingError!dmac.Ring {
        if (model.claim_error) |err| return err;
        std.debug.assert(model.ring == .free);
        model.ring = .idle;
        return .{ .number = 1 };
    }

    pub fn start_ring(model: *Model, ring: dmac.Ring, stream: dmac.Stream) error{ InvalidLength, Timeout }!void {
        std.debug.assert(model.ring == .idle and ring.number == 1 and model.timer == .off);
        if (model.ring_error) |err| return err;
        std.debug.assert(stream.half_length == frames and stream.beat == .half_word and stream.direction == .from_memory);
        std.debug.assert(stream.register == model.data_register() and stream.priority == .level2);
        // TC5 overflow, DS 20.8.19.
        std.debug.assert(@backingInt(stream.trigger) == 0x1e);
        model.stream = stream;
        model.ring = .running;
        model.ended = 0;
        model.waiting = 0;
        model.late_half = null;
        model.played_count = 0;
        model.begin_half();
    }

    pub fn stop_ring(model: *Model, ring: dmac.Ring) error{Timeout}!void {
        model.access();
        std.debug.assert(model.ring != .free and ring.number == 1);
        if (model.ring_never_stops) {
            model.ring = .stuck;
            return error.Timeout;
        }
        if (model.ring == .running) {
            model.expect_quiet();
            // The DMAC may just have written a sample.
            model.busy.set(.dac, 3);
        }
        model.ring = .idle;
        model.waiting = 0;
    }

    pub fn release_ring(model: *Model, ring: dmac.Ring) void {
        std.debug.assert(model.ring == .idle and ring.number == 1);
        model.ring = .free;
    }

    pub fn data_register(_: *Model) usize {
        return 0x4200_4808;
    }

    /// In the handler it has filled a half.
    pub fn barrier(model: *Model) void {
        if (!model.in_handler) return model.access();
        if (model.is_slow) model.end_half();
        model.is_slow = false;
    }

    pub fn sleep_ms(model: *Model, ms: u32) void {
        model.access();
        model.settled_ms += ms;
        model.quiet_ms += ms;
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

const Bench = struct {
    model: Model = .{},
    engine: Engine = undefined,

    fn set_up(bench: *Bench) void {
        bench.engine = .{ .io = &bench.model, .amplifier = bench.model.amplifier(), .settle_ms = settle_ms };
    }

    fn init(bench: *Bench) !void {
        bench.set_up();
        try bench.engine.init();
    }

    fn start(bench: *Bench) !void {
        try bench.init();
        try bench.engine.start();
    }

    fn expect_phase(bench: *const Bench, phase: dac_audio.Phase) !void {
        try testing.expectEqual(phase, bench.engine.status().phase);
        try testing.expectEqual(@intFromBool(phase != .off), bench.model.holds);
    }

    fn expect_ready(bench: *Bench) !void {
        try bench.expect_phase(.ready);
        try testing.expect(!bench.model.is_loud and bench.model.pin);
        try testing.expectEqual(0x8000, bench.model.level);
        try testing.expectEqual(.off, bench.model.timer);
        try testing.expectEqual(.free, bench.model.ring);
    }

    fn expect_off(bench: *Bench) !void {
        try bench.expect_phase(.off);
        try testing.expect(!bench.model.is_loud and !bench.model.pin);
        try testing.expect(!bench.model.buses_open and !bench.model.dac_clock);
    }

    fn expect_played(bench: *const Bench, first: usize, wanted: []const i16) !void {
        try testing.expectEqualSlices(i16, wanted, @as([]const i16, @ptrCast(bench.model.halves()[first..]))[0..wanted.len]);
    }
};

/// The DAC has all of their bits, so that nothing is rounded.
const tune: [3 * frames]i16 = .{ 64, -64, 32704, -32768, 320, 384, 448, 512, 576, 640, 704, 768 };

test "rates and lengths" {
    const main_hz = 48_000_000;
    for ([_]struct { u32, u32, u32 }{
        .{ 8_000, 6_000, 64 },
        .{ 11_025, 4_354, 128 },
        .{ 16_000, 3_000, 128 },
        .{ 22_050, 2_177, 256 },
        .{ 44_100, 1_088, 512 },
        .{ 48_000, 1_000, 512 },
    }) |case| {
        const rate_hz, const count, const length = case;
        try testing.expectEqual(count, dac_audio.clocks_per_sample_at(main_hz, rate_hz));
        try testing.expectEqual(length, dac_audio.default_frames(main_hz, count));
    }
    // 2816 is the microphone's.
    try testing.expectEqual(256, dac_audio.default_frames(main_hz, 2_816));
    try testing.expectEqual(null, dac_audio.clocks_per_sample_at(main_hz, 0));
    // 8 MHz / 23 is 0.6 % off, and 8 MHz / 181 is 0.2 % off.
    try testing.expectEqual(null, dac_audio.clocks_per_sample_at(8_000_000, 350_000));
    try testing.expectEqual(181, dac_audio.clocks_per_sample_at(8_000_000, 44_100));
}

test "each call in each phase" {
    var bench: Bench = .{};
    bench.set_up();
    const engine = &bench.engine;

    try bench.expect_phase(.off);
    try testing.expectEqual(0, engine.write(&tune));
    try testing.expectError(error.NotReady, engine.start());
    try engine.flush(0);
    try engine.stop();
    try engine.deinit();

    try engine.init();
    try bench.expect_ready();
    try engine.init();
    try engine.stop();
    try engine.flush(0);
    try testing.expectEqual(tune.len, engine.write(&tune));
    try testing.expectError(error.NotPlaying, engine.flush(0));
    try bench.expect_ready();

    try engine.start();
    try bench.expect_phase(.playing);
    try testing.expect(bench.model.is_loud);
    try testing.expectError(error.Busy, engine.init());
    try testing.expectError(error.Busy, engine.start());
    try testing.expectError(error.Busy, engine.deinit());
    try testing.expectError(error.Timeout, engine.flush(5));
    try testing.expectEqual(tune.len, engine.status().queued);
    try testing.expectEqual(queue_frames - tune.len, engine.write(&tune));

    bench.model.run(.bus_error);
    try bench.expect_phase(.faulted);
    try testing.expectEqual(.off, bench.model.timer);
    try testing.expectError(error.Busy, engine.init());
    try testing.expectError(error.BusError, engine.start());
    try testing.expectError(error.Busy, engine.deinit());
    try testing.expectError(error.BusError, engine.flush(5));
    // Not even with room in the queue.
    var taken: [tune.len]i16 = undefined;
    _ = engine.queue.take(&taken);
    try testing.expectEqual(0, engine.write(&tune));

    try engine.stop();
    try bench.expect_ready();
    try testing.expectEqual(0, engine.status().queued);
    try engine.deinit();
    try bench.expect_off();
    try engine.init();
    try bench.expect_ready();
}

test "plays the queue after the silence, then fades" {
    var bench: Bench = .{};
    try bench.init();
    try testing.expectEqual(tune.len, bench.engine.write(&tune));
    // Halves end while the output settles.
    bench.model.schedule(0, .end);
    bench.model.period = 1;
    try bench.engine.start();
    bench.model.event_at = null;
    const silent = bench.model.played_count;
    try testing.expect(silent > 2);
    try testing.expectEqual(0, bench.engine.status().pauses);
    try testing.expectEqual(0, bench.engine.status().underruns);

    for (0..6) |_| bench.model.run(.end);
    // The next half was already silent when the queue was released.
    try bench.expect_played(silent, &silence);
    try bench.expect_played(silent + 1, &tune);
    // From 768 by a sixteenth and 1 each: 719, 674, 631, 591.
    try bench.expect_played(silent + 4, &.{ 704, 640, 640, 576 });
    const status = bench.engine.status();
    try testing.expectEqual(0, status.queued);
    try testing.expectEqual(3, status.underruns);
    try testing.expectEqual(silent - 1 + 6, status.halves);

    // The counts begin again.
    for (0..2) |_| bench.model.run(.pause);
    try testing.expectEqual(1, bench.engine.status().pauses);
    try bench.engine.stop();
    try bench.engine.start();
    try testing.expectEqual(dac_audio.Status{ .phase = .playing, .queued = 0, .underruns = 0, .halves = 0, .pauses = 0 }, bench.engine.status());

    // So does the silence.
    try bench.engine.stop();
    _ = bench.engine.write(&tune);
    bench.model.schedule(0, .end);
    bench.model.period = 1;
    try bench.engine.start();
    try testing.expectEqual(tune.len, bench.engine.status().queued);
}

test "flush returns when the last sample has been heard" {
    for ([_]Model.Event{ .end, .pause }) |event| {
        for (0..2) |half| {
            for (1..2 * frames + 1) |count| {
                for (0..12) |after| {
                    var bench: Bench = .{};
                    try bench.start();
                    for (0..half) |_| bench.model.run(.end);
                    const samples = tune[0..count];
                    _ = bench.engine.write(samples);
                    bench.model.schedule(after, event);
                    // Longer than a look of `flush` at the queue and the ends.
                    bench.model.period = 5;
                    try bench.engine.flush(60);

                    const place = (std.mem.find(i16, @ptrCast(bench.model.halves()), samples).? + count - 1) / frames;
                    switch (event) {
                        // The half that plays now is the next one.
                        .end => try testing.expectEqual(bench.model.ended - 1, place),
                        // Two halves end at once.
                        else => try testing.expect(place < bench.model.ended and place + 4 >= bench.model.ended),
                    }
                }
            }
        }
    }
}

test "the output goes on after a pause without the loss of a sample" {
    const Cause = enum { masked, slow_handler };
    for ([_]Cause{ .masked, .slow_handler }) |cause| {
        for (0..6) |before| {
            var bench: Bench = .{};
            try bench.start();
            var ramp: Ramp = .{};
            for (0..before) |_| {
                ramp.fill(&bench.engine);
                bench.model.run(.end);
            }
            ramp.fill(&bench.engine);
            const pause = bench.model.ended;
            switch (cause) {
                .masked => {
                    bench.model.is_masked = true;
                    // Nothing moves after the second.
                    for (0..5) |_| bench.model.run(.end);
                    try testing.expectEqual(pause + 2, bench.model.played_count);
                    bench.model.unmask();
                },
                .slow_handler => {
                    bench.model.is_slow = true;
                    bench.model.run(.end);
                },
            }
            // Only the end of the half that began late tells of it.
            try testing.expectEqual(0, bench.engine.status().pauses);
            try testing.expectEqual(pause + 2, bench.engine.status().halves);
            for (0..5) |_| {
                ramp.fill(&bench.engine);
                bench.model.run(.end);
                try testing.expectEqual(1, bench.engine.status().pauses);
            }
            try testing.expectEqual(pause + 7, bench.engine.status().halves);
            try testing.expectEqual(0, bench.engine.status().underruns);
            // The ring starts with two silent halves.
            for (@as([]const i16, @ptrCast(bench.model.halves()[2..])), 0..) |sample, i|
                try testing.expectEqual(Ramp.at(i), sample);
        }
    }
}

test "each pause counts" {
    var bench: Bench = .{};
    try bench.start();
    for (0..3) |_| bench.model.run(.pause);
    try testing.expectEqual(2, bench.engine.status().pauses);
    bench.model.run(.end);
    try testing.expectEqual(3, bench.engine.status().pauses);
    try testing.expectEqual(7, bench.engine.status().halves);
}

const Ramp = struct {
    next: usize = 0,

    fn at(i: usize) i16 {
        return @intCast(64 * (i + 1));
    }

    fn fill(ramp: *Ramp, engine: *Engine) void {
        while (engine.write(&.{at(ramp.next)}) == 1) ramp.next += 1;
    }
};

test "the DAC's rounding error goes on into the next sample" {
    var random: std.Random.DefaultPrng = .init(1);
    var bench: Bench = .{};
    try bench.start();
    var samples: [40 * frames]i16 = undefined;
    for (&samples) |*sample| sample.* = random.random().intRangeAtMost(i16, -200, 200);
    var written: usize = 0;
    var fades: microzig.drivers.audio.SampleQueue(256) = .empty;
    _ = fades.write(&samples);
    for (0..60) |_| {
        written += bench.engine.write(samples[written..]);
        bench.model.run(.end);
    }
    try testing.expectEqual(samples.len, written);

    // The sum of what was played never differs from the sum of the samples by a step of the DAC.
    var wanted: [58 * frames]i16 = undefined;
    _ = fades.take(&wanted);
    var difference: i32 = 0;
    const played: []const i16 = @ptrCast(bench.model.halves()[2..60]);
    for (played, wanted) |sample, sum| {
        difference += @as(i32, sum) - sample;
        try testing.expect(difference >= 0 and difference < 64);
    }
    // Then it is silent, and the error that is left does not move the DAC.
    try testing.expectEqualSlices(i16, &(silence ++ silence ++ silence), played[played.len - 3 * frames ..]);
    try testing.expect(difference != 0);
}

test "a sum above full scale stays there" {
    var bench: Bench = .{};
    try bench.start();
    _ = bench.engine.write(&.{ 32767, 32767, 32767, 32704, 32767, -32768, -32768, -32768 });
    for (0..4) |_| bench.model.run(.end);
    try bench.expect_played(2, &.{ 32704, 32704, 32704, 32704, 32704, -32768, -32768, -32768 });
}

test "a start begins without a rounding error" {
    var bench: Bench = .{};
    try bench.start();
    _ = bench.engine.write(&@as([frames]i16, @splat(63)));
    bench.model.run(.end);
    try bench.engine.stop();
    _ = bench.engine.write(&@as([frames]i16, @splat(1)));
    try bench.engine.start();
    for (0..2) |_| bench.model.run(.end);
    try bench.expect_played(2, &silence);
}

test "an event at any time during start" {
    for (std.enums.values(Model.Event)) |event| {
        var failures: usize = 0;
        var after: usize = 0;
        while (true) : (after += 1) {
            var bench: Bench = .{};
            try bench.init();
            _ = bench.engine.write(&tune);
            bench.model.schedule(after, event);
            if (bench.engine.start()) |_| {
                try testing.expect(bench.model.is_loud);
            } else |err| {
                try testing.expectEqual(error.BusError, err);
                try testing.expect(!bench.model.is_loud);
                try bench.expect_phase(.faulted);
                failures += 1;
            }
            try testing.expectEqual(tune.len, bench.engine.status().queued);
            try bench.engine.stop();
            try bench.expect_ready();
            // There are no more accesses.
            if (bench.model.event_at != null) break;
        }
        try testing.expect(after > 5);
        try testing.expectEqual(event == .bus_error, failures != 0);
    }
}

test "an event at any time during stop" {
    for (std.enums.values(Model.Event)) |event| {
        for ([_]bool{ false, true }) |is_masked| {
            var after: usize = 0;
            while (true) : (after += 1) {
                var bench: Bench = .{};
                try bench.start();
                _ = bench.engine.write(&tune);
                for (0..2) |_| bench.model.run(.end);
                // `stop` discards an end that waits.
                bench.model.is_masked = is_masked;
                bench.model.schedule(after, event);
                bench.model.quiet_ms = 0;
                try bench.engine.stop();
                const is_over = bench.model.event_at != null;
                try testing.expect(bench.model.quiet_ms >= settle_ms);
                try bench.expect_ready();
                try testing.expectEqual(0, bench.engine.status().queued);
                // Nothing of it is left.
                bench.model.event_at = null;
                bench.model.is_masked = false;
                try bench.engine.start();
                for (0..4) |_| bench.model.run(.end);
                try bench.expect_played(0, &@as([4 * frames]i16, @splat(0)));
                try bench.expect_phase(.playing);
                if (is_over) break;
            }
            try testing.expect(after > 5);
        }
    }
}

test "an amplifier that cannot be switched" {
    // `init` changes nothing without it.
    var bench: Bench = .{ .model = .{ .amplifier_breaks_at = 0 } };
    bench.set_up();
    try testing.expectError(error.IoError, bench.engine.init());
    try bench.expect_phase(.off);
    try testing.expect(!bench.model.buses_open);

    bench = .{};
    try bench.init();
    _ = bench.engine.write(&tune);
    bench.model.amplifier_breaks_at = bench.model.amplifier_writes;
    try testing.expectError(error.IoError, bench.engine.start());
    // A second write tried to turn it off.
    try testing.expectEqual(3, bench.model.amplifier_writes);
    try bench.expect_ready();
    try testing.expectEqual(tune.len, bench.engine.status().queued);
    bench.model.amplifier_breaks_at = null;
    try bench.engine.start();

    // `stop` goes on.
    bench.model.amplifier_breaks_at = bench.model.amplifier_writes;
    try testing.expectError(error.IoError, bench.engine.stop());
    bench.model.is_loud = false;
    try bench.expect_ready();
}

test "without an amplifier" {
    var bench: Bench = .{ .model = .{ .is_loud = false } };
    bench.engine = .{ .io = &bench.model, .amplifier = null, .settle_ms = settle_ms };
    try bench.engine.init();
    try bench.engine.start();
    bench.model.run(.end);
    try bench.engine.stop();
    try bench.engine.deinit();
    try bench.expect_off();
}

test "an init that fails leaves everything off" {
    const Failure = union(enum) {
        timer_clock: error{ Timeout, ChannelInUse },
        dac_clock: error{ Timeout, ChannelInUse },
        write: usize,
    };
    var failures: [4 + 7]Failure = undefined;
    failures[0..4].* = .{
        .{ .timer_clock = error.Timeout },
        .{ .timer_clock = error.ChannelInUse },
        .{ .dac_clock = error.Timeout },
        .{ .dac_clock = error.ChannelInUse },
    };
    for (failures[4..], 0..) |*failure, write| failure.* = .{ .write = write };
    for (failures) |failure| {
        var bench: Bench = .{};
        bench.set_up();
        const expected: anyerror = switch (failure) {
            .timer_clock => |err| blk: {
                bench.model.timer_clock_error = err;
                break :blk err;
            },
            .dac_clock => |err| blk: {
                bench.model.dac_clock_error = err;
                break :blk err;
            },
            .write => |write| blk: {
                bench.model.stuck_write = write;
                break :blk error.Timeout;
            },
        };
        try testing.expectError(expected, bench.engine.init());
        try bench.expect_off();

        bench.model = .{};
        try bench.engine.init();
        try bench.expect_ready();
    }
    // There are no more writes.
    var bench: Bench = .{ .model = .{ .stuck_write = failures.len - 4 } };
    try bench.init();
}

test "a DAC clock that does not stop" {
    var bench: Bench = .{};
    try bench.init();
    bench.model.dac_clock_never_stops = true;
    // The model asserts that the bus gate stays open.
    try testing.expectError(error.Timeout, bench.engine.deinit());
    try testing.expect(bench.model.buses_open);
    try bench.expect_phase(.off);
    bench.model.dac_clock_never_stops = false;
    try bench.engine.init();
    try bench.engine.deinit();
    try bench.expect_off();
}

test "a start that fails leaves the output ready" {
    const Failure = union(enum) { claim: dmac.ClaimRingError, ring, lost_ring, timer };
    for ([_]Failure{
        .{ .claim = error.NoChannel },
        .{ .claim = error.Timeout },
        .{ .claim = error.ChannelInUse },
        .{ .claim = error.ChannelLocked },
        .ring,
        .lost_ring,
        .timer,
    }) |failure| {
        var bench: Bench = .{};
        try bench.init();
        _ = bench.engine.write(&tune);
        switch (failure) {
            .claim => |err| bench.model.claim_error = err,
            .ring => bench.model.ring_error = error.Timeout,
            .lost_ring => {
                bench.model.ring_error = error.Timeout;
                bench.model.ring_never_stops = true;
            },
            .timer => bench.model.stuck_write = bench.model.writes,
        }
        const expected: dac_audio.StartError = if (failure == .claim) failure.claim else error.Timeout;
        try testing.expectError(expected, bench.engine.start());
        try bench.expect_phase(.ready);
        try testing.expect(!bench.model.is_loud);
        try testing.expectEqual(tune.len, bench.engine.status().queued);
        switch (failure) {
            .claim, .ring => {},
            .lost_ring => {
                try testing.expectEqual(.stuck, bench.model.ring);
                continue;
            },
            .timer => continue, // The timer hangs, and the ring with it is lost.
        }

        try bench.expect_ready();
        bench.model.claim_error = null;
        bench.model.ring_error = null;
        try bench.engine.start();
        bench.model.run(.end);
        bench.model.run(.end);
        try bench.expect_played(2, tune[0..frames]);
    }
}

test "a stop that fails can be tried again" {
    var bench: Bench = .{};
    try bench.start();
    bench.model.ring_never_stops = true;
    try testing.expectError(error.Timeout, bench.engine.stop());
    try testing.expect(!bench.model.is_loud);
    // Nothing triggers the ring any more.
    try testing.expectEqual(.off, bench.model.timer);
    try bench.expect_phase(.playing);
    try testing.expectError(error.Busy, bench.engine.deinit());
    bench.model.ring_never_stops = false;
    try bench.engine.stop();
    try bench.expect_ready();

    for (0..2) |write| {
        bench = .{};
        try bench.start();
        bench.model.stuck_write = bench.model.writes + write;
        try testing.expectError(error.Timeout, bench.engine.stop());
        try testing.expect(!bench.model.is_loud);
        bench.model.busy = .initFill(0);
        try bench.engine.stop();
        try bench.expect_ready();
    }
}
