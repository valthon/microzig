//! Host tests of the PWM audio driver against a model of the PWM sequencer. The model moves on
//! between any two steps of the driver, for as long as a test asks, and reports a buffer that is
//! written while EasyDMA can read it.
const std = @import("std");
const microzig = @import("microzig");
const audio = @import("pwm_audio.zig");
const gpio = @import("gpio.zig");

const testing = std.testing;
const fixture = microzig.fixture;
const Digital_IO = microzig.drivers.base.Digital_IO;
const ClockDevice = microzig.drivers.base.ClockDevice;
const Absolute = microzig.drivers.time.Absolute;

const frames = 4;
/// One PWM period for each sample and COUNTERTOP 256, so a sample's high byte is its compare value.
const Output = audio.Output(.{
    .instance = .pwm0,
    .rate_hz = 62_500,
    .frames = frames,
    .queue_capacity = 256,
});
const Words = [frames]u16;
const silence: u16 = 128;

/// The sequencer moves twice in a period: it chooses the next word at the boundary, then applies
/// it. A tick is half a period.
const ticks_per_buffer = 2 * frames;
const tick_us = 8;

/// When EasyDMA reads the pointer of the sequence that comes next. The PS says that SEQSTART takes it
/// into account, but not when that is relative to the SEQEND before it, so both are tested.
const PointerRead = enum { at_start, with_end };

const Delay = struct {
    /// The interrupt call it happens in, counted from 1.
    call: usize,
    /// Before which of that call's steps, counted from 1.
    step: usize,
    ticks: usize,
};

/// A clock that shows zero, then steps at `first_step` and every `ticks` after it.
const CoarseClock = struct {
    first_step: u64,
    ticks: u64,

    fn reading(clock: CoarseClock, now: u64) u64 {
        if (now < clock.first_step) return 0;
        return ((now - clock.first_step) / clock.ticks + 1) * clock.ticks;
    }
};

const Block = struct {
    levels: Words,
    applied: usize,

    fn is_silent(block: Block) bool {
        return std.mem.allEqual(u16, &block.levels, silence);
    }
};

/// The PWM instance, its interrupt line, the clock and the amplifier's mute pin. PS PWM,
/// "Decoder with EasyDMA".
const Model = struct {
    output: Output,
    shadow: [2][2]Words,
    now: u64,
    /// What the clock shows of `now`.
    coarse: ?CoarseClock,
    /// One clock read during which more time passes, as if an interrupt held it up.
    slow_read: ?struct { read: usize, ticks: usize },
    /// Samples in the queue when that read began.
    queued_at_slow_read: ?usize,
    clock_reads: usize,
    /// How many clock reads one tick takes.
    reads_per_tick: usize,

    playing: ?struct { slot: u1, address: u32, words: Words, applied: usize },
    pointer_read: PointerRead,
    /// The pointer read at the end of the sequence that plays.
    next_address: ?u32,
    /// Sequence 1 has ended without the shortcut: the last value repeats.
    holding: bool,
    start_pending: bool,
    stop_pending: bool,
    /// STOP never takes effect.
    stuck: bool,
    applying: bool,
    interrupts: u32,

    in_interrupt: bool,
    calls: usize,
    steps: usize,
    delay: ?Delay,
    /// Delays at random steps of both contexts.
    random: ?std.Random,

    blocks: std.ArrayList(Block),
    muted: bool,
    refuse_unmute: bool,
    refuse_mute: bool,
    violation: ?[]const u8,

    fn setup(m: *Model) !void {
        m.* = .{
            .output = undefined,
            .shadow = undefined,
            .now = 0,
            .coarse = null,
            .slow_read = null,
            .queued_at_slow_read = null,
            .clock_reads = 0,
            .reads_per_tick = 1,
            .playing = null,
            .pointer_read = .at_start,
            .next_address = null,
            .holding = false,
            .start_pending = false,
            .stop_pending = false,
            .stuck = false,
            .applying = false,
            .interrupts = 0,
            .in_interrupt = false,
            .calls = 0,
            .steps = 0,
            .delay = null,
            .random = null,
            .blocks = .empty,
            .muted = false,
            .refuse_unmute = false,
            .refuse_mute = false,
            .violation = null,
        };
        fixture.reset();
        try m.output.init(.{
            .pin = gpio.num(0, 6),
            .mute = .{ .io = .{ .ptr = m, .vtable = &mute_vtable }, .active = .high },
            .clock = .{ .ptr = m, .vtable = &clock_vtable },
        });
        for (&m.output.buffers, &m.shadow) |*pair, *shadows|
            for (pair, shadows) |*buffer, *copy| {
                buffer.words = @splat(0);
                copy.* = buffer.words;
            };
        fixture.on_step = &on_step;
        fixture.on_write = &on_write;
    }

    fn deinit(m: *Model) void {
        fixture.reset();
        m.blocks.deinit(testing.allocator);
    }

    fn violate(m: *Model, what: []const u8) void {
        if (m.violation == null) m.violation = what;
    }

    fn tick(m: *Model) void {
        m.now += 1;
        m.applying = !m.applying;
        if (m.applying) m.apply_word() else m.end_period();
        if (m.requests_interrupt()) fixture.pending_lines.insert(.PWM0);
    }

    fn end_period(m: *Model) void {
        const playing = &(m.playing orelse {
            if (m.start_pending) {
                m.start_pending = false;
                m.begin_sequence(0);
            }
            return;
        });
        if (m.stop_pending and !m.stuck) {
            m.stop_pending = false;
            m.playing = null;
            m.next_address = null;
            m.holding = false;
            fixture.pwm[0].EVENTS_STOPPED.raw = 1;
            return;
        }
        if (m.holding or playing.applied < frames) return;
        if (playing.slot == 0) return m.begin_sequence(1);
        fixture.pwm[0].EVENTS_LOOPSDONE.raw = 1;
        const shortcuts: @TypeOf(fixture.pwm[0].SHORTS).underlying_type = @bitCast(fixture.pwm[0].SHORTS.raw);
        if (shortcuts.LOOPSDONE_SEQSTART0 == .Enabled) m.begin_sequence(0) else m.holding = true;
    }

    fn begin_sequence(m: *Model, slot: u1) void {
        const address = m.next_address orelse fixture.pwm[0].SEQ[slot].PTR.raw;
        m.next_address = null;
        const words = m.find_buffer(address) orelse return m.violate("a sequence starts from no buffer");
        m.playing = .{ .slot = slot, .address = address, .words = words.*, .applied = 0 };
        var block: Block = .{ .levels = undefined, .applied = 0 };
        for (&block.levels, words) |*level, word| {
            if (word & 0x8000 == 0) m.violate("a word has the wrong polarity");
            level.* = word & 0x7fff;
        }
        m.blocks.append(testing.allocator, block) catch @panic("out of memory");
    }

    fn apply_word(m: *Model) void {
        const playing = &(m.playing orelse return);
        if (m.holding or playing.applied == frames) return;
        const words = m.find_buffer(playing.address).?;
        if (words[playing.applied] != playing.words[playing.applied]) m.violate("a buffer changed while it was played");
        playing.applied += 1;
        m.blocks.items[m.blocks.items.len - 1].applied = playing.applied;
        if (playing.applied == 1) fixture.pwm[0].EVENTS_SEQSTARTED[playing.slot].raw = 1;
        if (playing.applied == frames) {
            fixture.pwm[0].EVENTS_SEQEND[playing.slot].raw = 1;
            if (m.pointer_read == .with_end) m.next_address = fixture.pwm[0].SEQ[1 - playing.slot].PTR.raw;
        }
    }

    fn find_buffer(m: *Model, address: u32) ?*const Words {
        for (&m.output.buffers) |*pair| for (pair) |*buffer|
            if (@as(u32, @truncate(@intFromPtr(&buffer.words))) == address) return &buffer.words;
        return null;
    }

    fn check_buffers(m: *Model) void {
        const stopped = m.playing == null and !m.start_pending;
        for (&m.output.buffers, &m.shadow, &fixture.pwm[0].SEQ) |*pair, *shadows, *seq|
            for (pair, shadows) |*buffer, *copy| {
                if (std.mem.eql(u16, copy, &buffer.words)) continue;
                copy.* = buffer.words;
                if (stopped) continue;
                const address: u32 = @truncate(@intFromPtr(&buffer.words));
                if (seq.PTR.raw == address) m.violate("a buffer was written while its pointer named it");
                if (m.next_address == address) m.violate("a buffer was written after EasyDMA read its pointer");
                if (m.playing) |playing| if (playing.address == address)
                    m.violate("a buffer was written while it was played");
            };
    }

    fn requests_interrupt(m: *Model) bool {
        const Bits = @TypeOf(fixture.pwm[0].INTENSET).underlying_type;
        const enabled: Bits = @bitCast(m.interrupts);
        const r = &fixture.pwm[0];
        return (enabled.STOPPED == .Enabled and r.EVENTS_STOPPED.raw != 0) or
            (enabled.SEQSTARTED0 == .Enabled and r.EVENTS_SEQSTARTED[0].raw != 0) or
            (enabled.SEQSTARTED1 == .Enabled and r.EVENTS_SEQSTARTED[1].raw != 0);
    }

    fn dispatch(m: *Model) void {
        if (m.in_interrupt) return;
        var repeats: usize = 0;
        while (fixture.enabled_lines.contains(.PWM0) and
            (fixture.pending_lines.contains(.PWM0) or m.requests_interrupt())) : (repeats += 1)
        {
            if (repeats == 100) return m.violate("the interrupt does not clear its request");
            fixture.pending_lines.remove(.PWM0);
            m.in_interrupt = true;
            m.calls += 1;
            m.steps = 0;
            m.output.interrupt();
            m.check_buffers();
            m.in_interrupt = false;
        }
    }

    /// Let time pass in the foreground.
    fn advance(m: *Model, ticks: usize) void {
        for (0..ticks) |_| {
            m.tick();
            m.dispatch();
        }
    }

    fn play_blocks(m: *Model, count: usize) !void {
        m.advance(count * ticks_per_buffer);
        try m.check();
    }

    fn check(m: *Model) !void {
        m.check_buffers();
        if (m.violation) |what| {
            std.debug.print("{s}\n", .{what});
            return error.TestUnexpectedResult;
        }
    }
};

var model: Model = undefined;

/// Runs before every register access and at every barrier.
fn on_step() void {
    const m = &model;
    m.check_buffers();
    if (m.random) |random| if (random.uintLessThan(u32, 48) == 0) {
        const ticks = random.uintLessThan(usize, 3 * ticks_per_buffer);
        if (!m.in_interrupt) return m.advance(ticks);
        for (0..ticks) |_| m.tick();
    };
    if (!m.in_interrupt) return m.dispatch();
    m.steps += 1;
    const delay = m.delay orelse return;
    if (delay.call != m.calls or delay.step != m.steps) return;
    for (0..delay.ticks) |_| m.tick();
}

fn on_write(address: usize, value: u32, _: u32) void {
    const m = &model;
    const r = &fixture.pwm[0];
    if (address == @intFromPtr(&r.TASKS_STOP)) {
        if (m.playing != null or m.start_pending) m.stop_pending = true;
    } else if (address == @intFromPtr(&r.TASKS_SEQSTART[0])) {
        if (m.playing != null or m.start_pending) m.violate("a start while the instance runs");
        m.start_pending = true;
    } else if (address == @intFromPtr(&r.INTENSET)) {
        m.interrupts |= value;
    } else if (address == @intFromPtr(&r.INTENCLR)) {
        m.interrupts &= ~value;
    } else if (address == @intFromPtr(&r.ENABLE)) {
        if (m.playing != null or m.start_pending) m.violate("the instance was disabled while it runs");
    }
}

const mute_vtable: Digital_IO.VTable = .{
    .set_direction_fn = undefined,
    .set_bias_fn = undefined,
    .write_fn = write_mute,
    .read_fn = undefined,
};

fn write_mute(ctx: *anyopaque, state: Digital_IO.State) Digital_IO.WriteError!void {
    const m: *Model = @ptrCast(@alignCast(ctx));
    if (state == .high and m.refuse_mute) return error.IoError;
    if (state == .low and m.refuse_unmute) return error.IoError;
    m.muted = state == .high;
}

const clock_vtable: ClockDevice.VTable = .{ .get_time_since_boot = read_clock, .sleep = sleep };

fn read_clock(ctx: *anyopaque) Absolute {
    const m: *Model = @ptrCast(@alignCast(ctx));
    m.clock_reads += 1;
    if (m.slow_read) |slow| if (slow.read == m.clock_reads) {
        m.queued_at_slow_read = m.output.queue.len();
        m.advance(slow.ticks);
    };
    if (m.clock_reads % m.reads_per_tick == 0) m.advance(1);
    const shown = if (m.coarse) |clock| clock.reading(m.now) else m.now;
    return @fromBackingInt(shown * tick_us);
}

fn sleep(ctx: *anyopaque, time_us: u64) void {
    const m: *Model = @ptrCast(@alignCast(ctx));
    m.advance(std.math.divCeil(usize, time_us, tick_us) catch unreachable);
}

/// The compare value of the `n`th sample of the test signal: every value but silence, in turn.
fn level_of(n: usize) u16 {
    const k: u16 = @intCast(n % 254);
    return if (k < silence - 1) k + 1 else k + 2;
}

fn sample_of(n: usize) i16 {
    return (@as(i16, @intCast(level_of(n))) - silence) * 256;
}

/// Queue samples of the test signal from number `from` on. Return the number after the last.
fn write_signal(from: usize, count: usize) usize {
    for (from..from + count) |n|
        if (model.output.write(&.{sample_of(n)}) == 0) return n;
    return from + count;
}

const Heard = struct {
    /// The number of the sample after the last one heard.
    next: usize = 0,
    /// Samples that were skipped, or cut off by a stop.
    lost: usize = 0,
    /// Buffers heard again.
    replays: usize = 0,
};

/// Follow the test signal through what was played. Every block is silence, the samples that come
/// next, perhaps after some lost ones, or a whole block already played.
fn listen(blocks: []const Block) !Heard {
    var heard: Heard = .{};
    for (blocks, 0..) |block, i| {
        if (block.is_silent()) continue;
        const skipped = for (0..200) |distance| {
            if (level_of(heard.next + distance) == block.levels[0]) break distance;
        } else {
            for (blocks[0..i]) |earlier| {
                if (earlier.applied == frames and std.mem.eql(u16, &earlier.levels, &block.levels)) break;
            } else {
                std.debug.print("block {d} {any} is neither next nor a replay\n", .{ i, block.levels });
                return error.TestUnexpectedResult;
            }
            heard.replays += 1;
            continue;
        };
        for (block.levels, 0..) |level, k|
            try testing.expectEqual(level_of(heard.next + skipped + k), level);
        // The last block is still playing.
        const cut = if (i + 1 == blocks.len) 0 else frames - block.applied;
        heard.lost += skipped + cut;
        heard.next += skipped + frames;
    }
    return heard;
}

test "pwm audio: the format is the nearest one with the most amplitude steps" {
    const cases = [_]struct { rate: u32, repeats: u8, countertop: u15 }{
        .{ .rate = 8_000, .repeats = 8, .countertop = 250 },
        .{ .rate = 11_025, .repeats = 6, .countertop = 242 },
        .{ .rate = 16_000, .repeats = 4, .countertop = 250 },
        .{ .rate = 22_050, .repeats = 3, .countertop = 242 },
        .{ .rate = 44_100, .repeats = 3, .countertop = 121 },
        .{ .rate = 48_000, .repeats = 3, .countertop = 111 },
        .{ .rate = 62_500, .repeats = 1, .countertop = 256 },
    };
    for (cases) |case| {
        const format = try audio.choose_format(case.rate, 62_500);
        try testing.expectEqual(audio.Format{ .repeats = case.repeats, .countertop = case.countertop }, format);
        // Half a percent.
        try testing.expect(@abs(@as(i64, format.rate_hz()) - case.rate) * 200 <= case.rate);
        try testing.expect(16_000_000 / @as(u32, format.countertop) >= 62_500);
    }
    // The most and the fewest cycles a sample can have.
    for ([_]u32{ 0, 900, 3_000_000, 6_000_000 }) |rate|
        try testing.expectError(error.UnsupportedRate, audio.choose_format(rate, 62_500));
    try testing.expectEqual(audio.Format{ .repeats = 64, .countertop = 256 }, try audio.choose_format(977, 62_500));
}

test "pwm audio: a lower carrier limit gives fewer and finer periods" {
    try testing.expectEqual(audio.Format{ .repeats = 2, .countertop = 500 }, try audio.choose_format(16_000, 32_000));
    // The sample rate itself, and a limit that COUNTERTOP cannot reach.
    try testing.expectEqual(audio.Format{ .repeats = 1, .countertop = 1000 }, try audio.choose_format(16_000, 1));
    try testing.expectEqual(audio.Format{ .repeats = 2, .countertop = 20_000 }, try audio.choose_format(400, 1));
    try testing.expectError(error.UnsupportedRate, audio.choose_format(16_000, 0));
    try testing.expectError(error.UnsupportedRate, audio.choose_format(16_000, 5_400_000));
}

test "pwm audio: a sample is a compare value around mid-scale that never reaches a limit" {
    try testing.expectEqual(0x8000 | 125, audio.sample_word(250, 0));
    try testing.expectEqual(0x8000 | 1, audio.sample_word(250, -32768));
    try testing.expectEqual(0x8000 | 249, audio.sample_word(250, 32767));
    try testing.expectEqual(0x8000 | 187, audio.sample_word(250, 16384));
    try testing.expectEqual(0x8000 | 1, audio.sample_word(3, -32768));
    try testing.expectEqual(0x8000 | 2, audio.sample_word(3, 32767));
}

test "pwm audio: a sample is reached in equal steps from the one before it" {
    var words: [4]u16 = undefined;
    audio.interpolate(250, 0, 16384, &words);
    try testing.expectEqualSlices(u16, &.{ 0x8000 | 140, 0x8000 | 156, 0x8000 | 171, 0x8000 | 187 }, &words);
    audio.interpolate(250, 32767, -32768, &words);
    try testing.expectEqualSlices(u16, &.{ 0x8000 | 187, 0x8000 | 125, 0x8000 | 62, 0x8000 | 1 }, &words);
}

test "pwm audio: samples queued before and after the start are heard in order" {
    const m = &model;
    try m.setup();
    defer m.deinit();
    var next = write_signal(0, 40);
    try m.output.start(.from_us(400));
    try testing.expect(!m.muted);
    try testing.expectEqual(40, m.output.status().queued);
    for (0..100) |_| {
        next = write_signal(next, 40);
        try m.play_blocks(1);
    }
    const heard = try listen(m.blocks.items);
    try testing.expect(heard.next > 380);
    try testing.expectEqual(0, heard.lost);
    try testing.expectEqual(0, heard.replays);
    const status = m.output.status();
    try testing.expectEqual(0, status.underruns);
    try testing.expectEqual(0, status.resyncs);
    try testing.expectEqual(0, status.dropped);
}

/// Play with one delay. Return the driver's status and what was heard.
fn play_delayed(pointer_read: PointerRead, delay: Delay) !struct { audio.Status, Heard } {
    const m = &model;
    try m.setup();
    defer m.deinit();
    m.pointer_read = pointer_read;
    m.delay = delay;
    _ = write_signal(0, 240);
    try m.output.start(.from_us(0));
    try m.play_blocks(24);
    const status = m.output.status();
    const heard = try listen(m.blocks.items);

    try testing.expect(heard.lost <= status.dropped);
    try testing.expect(heard.replays == 0 or status.resyncs > 0);
    // Playback recovered: what was heard last is fresh and close to what has been taken.
    try testing.expect(240 - status.queued - heard.next <= 3 * frames);
    return .{ status, heard };
}

fn sweep_delays(calls_from: usize, calls_to: usize) !void {
    for (std.enums.values(PointerRead)) |pointer_read|
        for (calls_from..calls_to) |call| for (1..48) |step| for (0..5 * ticks_per_buffer + 2) |ticks| {
            errdefer std.debug.print("{t}, call {d}, step {d}, {d} ticks\n", .{ pointer_read, call, step, ticks });
            const status, _ = try play_delayed(pointer_read, .{ .call = call, .step = step, .ticks = ticks });
            try testing.expect(status.resyncs <= 1);
            if (ticks < ticks_per_buffer - 2) try testing.expectEqual(0, status.resyncs);
            if (ticks > 3 * ticks_per_buffer and step <= 2) try testing.expectEqual(1, status.resyncs);
        };
}

test "pwm audio: a slot that starts just before its pointer is written does not reorder samples" {
    // Every step of several hand-overs, held up for up to five buffers.
    try sweep_delays(3, 7);
}

test "pwm audio: a hand-over held up right after the start is recovered" {
    try sweep_delays(1, 3);
}

test "pwm audio: a hand-over is late from one period before the end of the buffer" {
    // SEQEND of the buffer that plays comes at its last word.
    const last_word = ticks_per_buffer - 2;
    for (std.enums.values(PointerRead)) |pointer_read| for (0..3 * ticks_per_buffer) |ticks| {
        errdefer std.debug.print("{t}, {d} ticks\n", .{ pointer_read, ticks });
        const status, const heard = try play_delayed(pointer_read, .{ .call = 4, .step = 1, .ticks = ticks });
        try testing.expectEqual(@intFromBool(ticks >= last_word), status.resyncs);
        // The old buffer is heard again once its slot starts, in the next half period.
        try testing.expectEqual(ticks > last_word, heard.replays > 0);
    };
}

test "pwm audio: a delay during the muted start-up loses nothing queued before start" {
    for (std.enums.values(PointerRead)) |pointer_read| for (1..4) |call| for (0..5 * ticks_per_buffer) |ticks| {
        errdefer std.debug.print("{t}, call {d}, {d} ticks\n", .{ pointer_read, call, ticks });
        const m = &model;
        try m.setup();
        defer m.deinit();
        m.pointer_read = pointer_read;
        m.delay = .{ .call = call, .step = 1, .ticks = ticks };
        _ = write_signal(0, 40);
        const settle_ticks = 10 * ticks_per_buffer;
        try m.output.start(.from_us(settle_ticks * tick_us));
        try testing.expectEqual(40, m.output.status().queued);
        for (m.blocks.items) |block| try testing.expect(block.is_silent());

        try m.play_blocks(6);
        const heard = try listen(m.blocks.items);
        try testing.expect(heard.next >= 3 * frames);
        try testing.expectEqual(0, heard.lost);
        try testing.expectEqual(0, m.output.status().dropped);
    };
}

/// Whether a buffer with sample `n` was played to its end.
fn whole_block_with(n: usize) bool {
    return for (model.blocks.items) |block| {
        if (block.applied == frames and std.mem.findScalar(u16, &block.levels, level_of(n)) != null) break true;
    } else false;
}

test "pwm audio: flush waits until the last sample has been heard" {
    for (1..5 * frames) |count| {
        errdefer std.debug.print("{d} samples\n", .{count});
        const m = &model;
        try m.setup();
        defer m.deinit();
        try m.output.flush(.from_ms(1));
        _ = write_signal(0, count);
        try testing.expectError(error.NotPlaying, m.output.flush(.from_ms(1)));
        try m.output.start(.from_us(0));
        try testing.expectError(error.Timeout, m.output.flush(.from_us(8)));
        try m.output.flush(.from_ms(10));
        try m.check();

        try testing.expect(whole_block_with(count - 1));
    }
}

/// Clock steps of 8 µs, 1 ms, which is the bound of a stop, and 10 ms.
const coarse_ticks = [_]u64{ 1, 125, 1250 };

test "pwm audio: a clock that steps during a flush does not end it early" {
    for (coarse_ticks) |ticks| for (1..12) |first_step| {
        errdefer std.debug.print("a step of {d} ticks after {d}\n", .{ ticks, first_step });
        const m = &model;
        try m.setup();
        defer m.deinit();
        _ = write_signal(0, frames);
        try m.output.start(.from_us(0));
        m.coarse = .{ .first_step = m.now + first_step, .ticks = ticks };
        try m.output.flush(.from_ms(1));
        try testing.expect(whole_block_with(frames - 1));
    };
}

test "pwm audio: a clock that steps during a stop does not end it early" {
    for (coarse_ticks) |ticks| for (1..12) |first_step| for (0..2) |half_period| {
        errdefer std.debug.print("a step of {d} ticks after {d}\n", .{ ticks, first_step });
        const m = &model;
        try m.setup();
        defer m.deinit();
        try m.output.start(.from_us(0));
        m.advance(3 * ticks_per_buffer + half_period);
        m.coarse = .{ .first_step = m.now + first_step, .ticks = ticks };
        m.reads_per_tick = 8;
        try m.output.stop();
        try testing.expect(m.playing == null);
    };
}

test "pwm audio: flush looks again before it gives up" {
    for (2..80) |read| {
        errdefer std.debug.print("clock read {d}\n", .{read});
        const m = &model;
        try m.setup();
        defer m.deinit();
        _ = write_signal(0, frames + 1);
        try m.output.start(.from_us(0));
        m.clock_reads = 0;
        m.slow_read = .{ .read = read, .ticks = 1000 };
        const result = m.output.flush(.from_ms(1));
        try m.check();
        // Held up after the queue ran empty, for longer than the timeout and the rest of playback.
        if (m.queued_at_slow_read == 0) try result;
    }
}

test "pwm audio: flush reports samples a resync dropped" {
    var dropped: usize = 0;
    for (std.enums.values(PointerRead)) |pointer_read|
        for (3..9) |call| for (1..30) |step| for ([_]usize{ 6, 7, 8, 9, 20 }) |ticks| {
            errdefer std.debug.print("{t}, call {d}, step {d}, {d} ticks\n", .{ pointer_read, call, step, ticks });
            const m = &model;
            try m.setup();
            defer m.deinit();
            m.pointer_read = pointer_read;
            m.delay = .{ .call = call, .step = step, .ticks = ticks };
            const count = 5 * frames;
            _ = write_signal(0, count);
            try m.output.start(.from_us(0));
            const result = m.output.flush(.from_ms(10));
            try m.check();
            const lost = m.output.status().dropped != 0;
            if (lost) {
                dropped += 1;
                try testing.expectError(error.SamplesDropped, result);
                // Reported once.
                try m.output.flush(.from_ms(10));
            } else {
                try result;
                try testing.expect(whole_block_with(count - 1));
            }
        };
    try testing.expect(dropped > 0);
}

test "pwm audio: random delays in both contexts never tear or reorder the signal" {
    var prng: std.Random.DefaultPrng = .init(0x6e52_3834_3000);
    var resyncs: usize = 0;
    for (0..400) |round| {
        const m = &model;
        try m.setup();
        defer m.deinit();
        m.pointer_read = if (round % 2 == 0) .at_start else .with_end;
        m.random = prng.random();
        var next = write_signal(0, 100);
        m.output.start(.from_us(100)) catch unreachable;
        for (0..100) |_| {
            next = write_signal(next, 60);
            try m.play_blocks(2);
        }
        const status = m.output.status();
        const heard = try listen(m.blocks.items);
        try testing.expect(heard.lost <= status.dropped);
        try testing.expectEqual(0, status.underruns);
        resyncs += status.resyncs;
        try m.output.stop();
        try m.check();
        try testing.expect(m.playing == null and !m.start_pending);
    }
    try testing.expect(resyncs > 400);
}

test "pwm audio: an empty queue fades to silence and counts underruns" {
    const m = &model;
    try m.setup();
    defer m.deinit();
    _ = write_signal(0, 5);
    try m.output.start(.from_us(0));
    try m.play_blocks(60);
    const status = m.output.status();
    try testing.expect(status.underruns > 10);
    try testing.expectEqual(0, status.resyncs);
    try testing.expect(m.blocks.items[m.blocks.items.len - 1].is_silent());
    // The queue still works.
    _ = write_signal(5, 16);
    try m.output.flush(.from_ms(10));
    try m.check();
}

test "pwm audio: stop mutes, drops the queue and can start again" {
    const m = &model;
    try m.setup();
    defer m.deinit();
    for (0..5) |_| {
        const first_block = m.blocks.items.len;
        _ = write_signal(0, 100);
        try m.output.start(.from_us(0));
        try testing.expectError(error.Busy, m.output.start(.from_us(0)));
        try testing.expectError(error.Busy, m.output.deinit());
        try m.play_blocks(5);
        try testing.expect((try listen(m.blocks.items[first_block..])).next > 0);
        try m.output.stop();
        try m.check();
        try testing.expect(m.muted);
        try testing.expect(m.playing == null);
        try testing.expectEqual(0, m.interrupts);
        try testing.expect(!fixture.enabled_lines.contains(.PWM0));
        try testing.expect(!fixture.pending_lines.contains(.PWM0));
        try testing.expectEqual(.off, m.output.status().phase);
        try testing.expectEqual(0, m.output.status().queued);
        m.output.interrupt();
        try testing.expectEqual(0, m.interrupts);
    }
    try m.output.deinit();
    try testing.expectEqual(0, fixture.pwm[0].ENABLE.raw);
    try m.check();
}

test "pwm audio: stop at any moment of a resync only waits for it" {
    for (std.enums.values(PointerRead)) |pointer_read| for (0..4 * ticks_per_buffer) |ticks| {
        const m = &model;
        try m.setup();
        defer m.deinit();
        m.pointer_read = pointer_read;
        m.delay = .{ .call = 4, .step = 1, .ticks = ticks_per_buffer };
        _ = write_signal(0, 100);
        try m.output.start(.from_us(0));
        m.advance(3 * ticks_per_buffer + ticks);
        try m.output.stop();
        try m.check();
        try testing.expect(m.playing == null and !m.start_pending and !m.stop_pending);
        m.advance(3 * ticks_per_buffer);
        try testing.expect(m.playing == null);
    };
}

test "pwm audio: a stop that never completes keeps the instance until it does" {
    const m = &model;
    try m.setup();
    defer m.deinit();
    try m.output.start(.from_us(0));
    m.stuck = true;
    for (0..2) |_| try testing.expectError(error.Timeout, m.output.stop());
    try testing.expectEqual(.stopping, m.output.status().phase);
    try testing.expectEqual(0, m.output.write(&.{1}));
    try testing.expectError(error.NotPlaying, m.output.flush(.from_ms(1)));
    try testing.expectError(error.Busy, m.output.start(.from_us(0)));
    try testing.expectError(error.Busy, m.output.deinit());
    m.stuck = false;
    try m.output.stop();
    try testing.expectEqual(.off, m.output.status().phase);
    try m.check();
}

test "pwm audio: a mute that fails is reported and the instance still stops" {
    const m = &model;
    try m.setup();
    defer m.deinit();

    m.refuse_unmute = true;
    try testing.expectError(error.IoError, m.output.start(.from_us(0)));
    try testing.expectEqual(.off, m.output.status().phase);
    try testing.expect(m.muted and m.playing == null);

    m.refuse_unmute = false;
    try m.output.start(.from_us(0));
    m.refuse_mute = true;
    try testing.expectError(error.IoError, m.output.stop());
    try testing.expectEqual(.off, m.output.status().phase);
    try testing.expect(!m.muted and m.playing == null);
    try testing.expectError(error.IoError, m.output.start(.from_us(0)));
    try testing.expect(m.playing == null and !m.start_pending);

    m.refuse_mute = false;
    try m.output.stop();
    try testing.expect(m.muted);
    try m.check();
}

test "pwm audio: an interrupt enable left by an earlier user is gone after init" {
    const m = &model;
    try m.setup();
    defer m.deinit();
    try m.output.deinit();
    m.interrupts |= 1 << 7; // LOOPSDONE, which every pair of buffers latches.
    try m.output.init(.{
        .pin = gpio.num(0, 6),
        .mute = null,
        .clock = .{ .ptr = m, .vtable = &clock_vtable },
    });
    try testing.expectEqual(0, m.interrupts);
}

test "pwm audio: start needs the crystal oscillator" {
    const m = &model;
    try m.setup();
    defer m.deinit();
    fixture.set_crystal_running(false);
    try testing.expectError(error.ClockNotRunning, m.output.start(.from_us(0)));
    try testing.expect(m.muted and !m.start_pending);
}
