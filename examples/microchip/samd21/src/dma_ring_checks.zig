//! The checks of DMA rings for `dma_self_test`. The ring under test stores the number of triggers so far at
//! each beat. So the values in its buffer count up, and a beat that is missing, double or in a wrong place shows.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const trigger_timer = @import("trigger_timer.zig");
const hal = microzig.hal;
const dmac = hal.dmac;

/// Of the core clock, for each beat of a ring. The handlers of both rings need far less than a half.
const beat_cycles = 960;
const half_length = 8;
const half_cycles = beat_cycles * half_length;

/// What can be wrong with a ring. The record has a mask of these for each check.
const Fault = enum(u5) {
    start,
    no_progress,
    /// The halves did not end in turn.
    order,
    /// The values within a half do not count up.
    value,
    /// Triggers without a beat, or beats without a trigger, between two halves, and no pause was reported.
    silent_gap,
    /// The first beat is not in the first half, or is not that of the first trigger after the start.
    first_beat,
    /// What the ring has moved when it stops does not reach up to the last trigger, or is not in one piece.
    stop,
    /// A half has `paused` and must not have it.
    wrong_pause,
    /// A half does not have `paused` and must have it.
    no_pause,
    bus_error,
    after_stop,
    /// A transfer on an ordinary channel went wrong.
    traffic,
    /// The late handlers did not meet each part of the window.
    not_hit,
    /// The DMAC still names a channel as active after its stop.
    still_active,
};

var faults: u32 = 0;

/// Also in the interrupt handler.
fn add_fault(fault: Fault) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const mask: *volatile u32 = &faults;
    mask.* |= @as(u32, 1) << @backingInt(fault);
}

const window_bins = 16;

pub const Results = extern struct {
    /// A mask of `Fault` for each check, in their order.
    faults: [6]u32 = @splat(0xffff_ffff),
    /// Halves of the rings that ran beside other channels without a pause.
    halves: u32 = 0,
    /// Transfers of ordinary channels beside rings that ended, and all that were stopped, also without a ring.
    transfers_done: u32 = 0,
    transfers_stopped: u32 = 0,
    restarts: u32 = 0,
    late_cases: u32 = 0,
    pauses: u32 = 0,
    /// Pauses that lost no trigger.
    pauses_without_loss: u32 = 0,
    /// Cases by the time from the end of the other half to the return of `on_half`, from -512 cycles in steps of
    /// 32. Up to 255 each.
    window: [window_bins]u8 = @splat(0),
    /// The steps with cases that paused, and from bit 16 on those with cases that did not.
    window_outcomes: u32 = 0,
    /// Different values of that time, of 512.
    window_cycles: u32 = 0,
    /// The last such time without a pause, and the first one with it.
    last_without_pause: i32 = std.math.minInt(i32),
    first_with_pause: i32 = std.math.maxInt(i32),
    /// Rings beside a bus error that went on, and from bit 16 on those that reported it.
    ring_errors: u32 = 0,
};

/// xorshift32
var random_state: u32 = 0x2f6b_91d3;

fn random(below: u32) u32 {
    random_state ^= random_state << 13;
    random_state ^= random_state >> 17;
    random_state ^= random_state << 5;
    return (random_state >> 8) % below;
}

fn wait_cycles(cycles: u32) void {
    wait_until(self_test.cycle_counter(), cycles);
}

fn wait_until(start: u32, cycles: u32) void {
    while (self_test.cycles_since(start) < cycles) {}
}

/// Signed, for times less than 100 ms apart.
fn cycles_between(start: u32, end: u32) i32 {
    const period = self_test.cycle_period();
    // The counter runs down.
    const forward = if (start >= end) start - end else start + period - end;
    const cycles: i32 = @intCast(forward);
    return if (forward < period / 2) cycles else cycles - @as(i32, @intCast(period));
}

const End = struct { half: u1 = 0, paused: bool = false, gap: u16 = 0, returned: u32 = 0 };

/// A ring that stores counts of triggers. The state belongs to the interrupt handler while the ring runs.
const Counts = struct {
    ring: dmac.Ring,
    buffer: [2][half_length]u16 align(4) = undefined,
    /// The half that ends next, and what its first beat stores.
    next: u1 = 0,
    expected: u16 = 0,
    /// No half has ended since the start, so `expected` is the count before the start, and the first beat
    /// stores that one or up to `start_triggers` more.
    fresh: bool = true,
    start_triggers: u16 = 0,
    ends: u32 = 0,
    pauses: u32 = 0,
    pauses_without_loss: u32 = 0,
    bus_errors: u32 = 0,
    log: [4]End = @splat(.{}),

    fn start(counts: *Counts) !void {
        try counts.start_from(@intFromPtr(trigger_timer.count_register), .to_memory);
    }

    fn start_from(counts: *Counts, register: usize, direction: @FieldType(dmac.Stream, "direction")) !void {
        const window = self_test.quiet();
        defer window.end();
        const ring = counts.ring;
        counts.* = .{ .ring = ring, .expected = trigger_timer.count() };
        // Far from every value that the ring can store.
        for (&counts.buffer) |*half| half.* = @splat(counts.expected +% 0x8000);
        try ring.start(.{
            .buffer = @intFromPtr(&counts.buffer),
            .half_length = half_length,
            .register = register,
            .direction = direction,
            .beat = .half_word,
            .trigger = trigger_timer.trigger,
            .on_half = .{ .function = on_half, .context = counts },
        });
        @as(*volatile u16, &counts.start_triggers).* = trigger_timer.count() -% counts.expected +% 1;
    }

    fn on_half(context: ?*anyopaque, half: dmac.Half) void {
        const counts: *Counts = @ptrCast(@alignCast(context.?));
        switch (half) {
            .bus_error => counts.bus_errors += 1,
            .ended => |ended| counts.check_half(ended.half, ended.paused),
        }
    }

    fn check_half(counts: *Counts, half: u1, paused: bool) void {
        const values: *const volatile [half_length]u16 = &counts.buffer[half];
        const first = values[0];
        if (half != counts.next) add_fault(.order);
        for (1..half_length) |i| {
            if (values[i] != first +% @as(u16, @intCast(i))) add_fault(.value);
        }
        const gap = first -% counts.expected;
        if (counts.fresh) {
            if (gap > counts.start_triggers) add_fault(.first_beat);
            if (paused) add_fault(.wrong_pause);
        } else if (paused) {
            counts.pauses += 1;
            if (gap == 0) counts.pauses_without_loss += 1;
            if (gap >= 0x8000) add_fault(.silent_gap);
        } else if (gap != 0) add_fault(.silent_gap);
        counts.fresh = false;
        counts.next = 1 - half;
        counts.expected = first +% half_length;
        counts.log[counts.ends % counts.log.len] = .{ .half = half, .paused = paused, .gap = gap, .returned = self_test.cycle_counter() };
        counts.ends += 1;
    }

    /// A copy of what the handler writes that is all of one time.
    fn get(counts: *Counts) Counts {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return @as(*volatile Counts, counts).*;
    }

    fn wait_for_ends(counts: *Counts, ends: u32) bool {
        const start_time = hal.time.get_ticks();
        while (true) {
            // Read before the state, so the last look is at a state after the limit.
            const waited = hal.time.get_ticks() - start_time;
            const now: *volatile Counts = counts;
            if (now.bus_errors != 0) return false;
            if (now.ends >= ends) return true;
            if (waited > (@as(u64, ends) + 4) * 4 * half_cycles) return false;
        }
    }

    fn advances(counts: *Counts, halves: u32) bool {
        return counts.wait_for_ends(counts.get().ends + halves);
    }

    /// Stops the ring and checks everything that it has moved since the last end that it reported.
    fn stop(counts: *Counts) void {
        const before = trigger_timer.count();
        counts.ring.stop() catch @panic("a DMA ring does not stop");
        const after = trigger_timer.count();
        if (counts.bus_errors != 0) return add_fault(.bus_error);
        const values: *const volatile [2 * half_length]u16 = @ptrCast(&counts.buffer);
        const first = @as(usize, counts.next) * half_length;
        var expected = counts.expected;
        if (counts.fresh and values[0] -% expected <= counts.start_triggers) expected = values[0];
        // The end of a half can have come after the last interrupt.
        var beats: u16 = 0;
        while (beats < 2 * half_length and values[(first + beats) % values.len] == expected +% beats) beats += 1;
        for (beats..2 * half_length) |i| {
            const distance = values[(first + i) % values.len] -% expected;
            if (distance < 0x4000) add_fault(.stop);
        }
        // A trigger comes half a period after its count, so that of `before` may not have come, but each
        // earlier one must have moved its beat.
        const next = if (counts.fresh and beats == 0) expected +% counts.start_triggers else expected +% beats;
        if (is_below(next, before) or is_below(after +% 1, next)) add_fault(.stop);
    }
};
var rings: [2]Counts = undefined;

/// For counts less than half of their range apart.
fn is_below(a: u16, b: u16) bool {
    return a != b and b -% a < 0x8000;
}

/// Transfers on ordinary channels, which start, move beats and stop at random times.
const Traffic = struct {
    slots: [7]Slot = undefined,
    done: u32 = 0,
    stopped: u32 = 0,

    const Slot = struct {
        channel: dmac.Channel,
        running: bool = false,
        by_timer: bool = false,
        count: usize = 0,
        result: ?dmac.Result = null,
        source: [max_beats]u32 = undefined,
        memory: [max_beats + 1]u32 = undefined,
    };
    const max_beats = 24;
    const untouched = 0xa5a5_a5a5;

    fn init(self: *Traffic, channels: []const dmac.Channel) void {
        self.* = .{};
        std.debug.assert(channels.len == self.slots.len);
        for (&self.slots, channels) |*slot, channel| slot.* = .{ .channel = channel };
    }

    fn note_result(context: ?*anyopaque, result: dmac.Result) void {
        const slot: *Slot = @ptrCast(@alignCast(context.?));
        @as(*volatile ?dmac.Result, &slot.result).* = result;
    }

    /// Does something with one of the channels.
    fn step(self: *Traffic) void {
        const slot = &self.slots[random(self.slots.len)];
        if (!slot.running) return start(slot);
        if (take_result(slot)) |result| {
            slot.running = false;
            self.done += 1;
            if (result != .done or moved_beats(slot) != slot.count) add_fault(.traffic);
            return;
        }
        if (random(8) == 0) return self.stop(slot);
        if (!slot.by_timer) slot.channel.trigger();
    }

    fn start(slot: *Slot) void {
        slot.by_timer = random(2) == 0;
        fill(slot, 1 + random(max_beats));
        begin(slot, @fromBackingInt(@as(u2, @intCast(random(4)))), if (random(2) == 0) .init(note_result, slot) else null);
    }

    fn fill(slot: *Slot, count: usize) void {
        slot.count = count;
        for (&slot.source) |*value| value.* = random(1 << 24);
    }

    /// `slot.by_timer` is set.
    fn begin(slot: *Slot, priority: dmac.Priority, on_done: ?dmac.Callback) void {
        slot.result = null;
        @as(*volatile [max_beats + 1]u32, &slot.memory).* = @splat(untouched);
        slot.channel.start(.{
            .source = .{ .increment = @intFromPtr(&slot.source) },
            .destination = .{ .increment = @intFromPtr(&slot.memory) },
            .beat = .word,
            .count = slot.count,
            .trigger = if (slot.by_timer) trigger_timer.trigger else .software,
            .priority = priority,
            .on_done = on_done,
        }) catch return add_fault(.traffic);
        slot.running = true;
    }

    fn take_result(slot: *Slot) ?dmac.Result {
        // With a callback the handler can come between these two.
        return slot.channel.poll() orelse @as(*volatile ?dmac.Result, &slot.result).*;
    }

    fn stop(self: *Traffic, slot: *Slot) void {
        slot.channel.stop() catch @panic("a DMA channel does not stop");
        slot.running = false;
        self.stopped += 1;
        _ = moved_beats(slot);
    }

    /// The memory after them must be untouched.
    fn moved_beats(slot: *const Slot) usize {
        const memory: *const volatile [max_beats + 1]u32 = &slot.memory;
        var beats: usize = 0;
        while (beats < slot.count and memory[beats] == slot.source[beats]) beats += 1;
        for (beats..memory.len) |i| {
            if (memory[i] != untouched) add_fault(.traffic);
        }
        return beats;
    }

    fn stop_all(self: *Traffic) void {
        for (&self.slots) |*slot| {
            if (slot.running) self.stop(slot);
        }
    }
};
var traffic: Traffic = undefined;

/// Called now and then in the checks that take long.
var clear_watchdog: *const fn () void = undefined;

pub fn prepare(both: [2]dmac.Ring, channels: []const dmac.Channel, on_progress: *const fn () void) void {
    clear_watchdog = on_progress;
    for (&rings, both) |*counts, ring| counts.* = .{ .ring = ring };
    traffic.init(channels);
}

/// `check` finds the timer running and leaves only ordinary channels running. Returns whether it found no fault.
pub fn run(results: *Results, index: usize, comptime check: fn (*Results) void) bool {
    faults = 0;
    if (trigger_timer.start(.DIV8, beat_cycles / 8)) |_| {
        check(results);
        traffic.stop_all();
    } else |_| add_fault(.start);
    trigger_timer.stop();
    results.transfers_done = traffic.done;
    results.transfers_stopped = traffic.stopped;
    results.faults[index] = @as(*volatile u32, &faults).*;
    return results.faults[index] == 0;
}

/// Not enabled, so that this register is plain memory.
const relay = &microzig.chip.peripherals.SERCOM3.SPIM.BAUD;
const relay_values: [200]u8 = values: {
    var values: [200]u8 = undefined;
    for (&values, 0..) |*value, i| value.* = @intCast(i);
    break :values values;
};

/// The ring that reads what the other one has written. Its halves are shorter, so that each has other values
/// than the last time.
const Relayed = struct {
    ring: dmac.Ring,
    buffer: [2][32]u8 = undefined,
    ends: u32 = 0,

    fn on_half(context: ?*anyopaque, half: dmac.Half) void {
        const self: *Relayed = @ptrCast(@alignCast(context.?));
        const ended = switch (half) {
            .bus_error => return add_fault(.bus_error),
            .ended => |ended| ended,
        };
        if (ended.paused) add_fault(.wrong_pause);
        if (ended.half != self.ends % 2) add_fault(.order);
        const values: *const volatile [32]u8 = &self.buffer[ended.half];
        for (values, 0..) |value, i| {
            if (value != relay_values[(self.ends * values.len + i) % relay_values.len]) add_fault(.value);
        }
        self.ends += 1;
    }
};
var relayed: Relayed = undefined;

fn on_written_half(context: ?*anyopaque, half: dmac.Half) void {
    const ends: *u32 = @ptrCast(@alignCast(context.?));
    switch (half) {
        .bus_error => add_fault(.bus_error),
        .ended => |ended| {
            if (ended.paused) add_fault(.wrong_pause);
            if (ended.half != ends.* % 2) add_fault(.order);
            ends.* += 1;
        },
    }
}
var written_ends: u32 = 0;

/// One ring writes a register and the other one reads it, both with the same trigger.
pub fn check_from_memory(results: *Results) void {
    for (0..48) |i| {
        trigger_timer.stop();
        const source = rings[i % 2].ring;
        relayed = .{ .ring = rings[1 - i % 2].ring };
        written_ends = 0;
        source.start(.{
            .buffer = @intFromPtr(&relay_values),
            .half_length = relay_values.len / 2,
            .register = @intFromPtr(relay),
            .direction = .from_memory,
            .beat = .byte,
            .trigger = trigger_timer.trigger,
            .priority = .level3,
            .on_half = .{ .function = on_written_half, .context = &written_ends },
        }) catch return add_fault(.start);
        relayed.ring.start(.{
            .buffer = @intFromPtr(&relayed.buffer),
            .half_length = relayed.buffer[0].len,
            .register = @intFromPtr(relay),
            .direction = .to_memory,
            .beat = .byte,
            .trigger = trigger_timer.trigger,
            .on_half = .{ .function = Relayed.on_half, .context = &relayed },
        }) catch {
            add_fault(.start);
            return stop(source);
        };
        trigger_timer.start(.DIV8, beat_cycles / 8) catch add_fault(.start);
        const start = self_test.cycle_counter();
        // More than two turns of the longer buffer.
        const cycles = beat_cycles * (2 * relay_values.len + random(2 * relay_values.len));
        while (self_test.cycles_since(start) < cycles) traffic.step();
        // The other order would let it read the last value twice.
        stop(relayed.ring);
        stop(source);
        traffic.stop_all();
        const beats = cycles / beat_cycles;
        if (relayed.ends + 1 < beats / 32) add_fault(.no_progress);
        if (written_ends + 1 < beats / (relay_values.len / 2)) add_fault(.no_progress);
        results.halves += relayed.ends + written_ends;
    }
}

fn stop(ring: dmac.Ring) void {
    ring.stop() catch @panic("a DMA ring does not stop");
}

/// Both rings run for long, each at its own phase.
pub fn check_beats(results: *Results) void {
    for (&rings) |*counts| {
        counts.start() catch add_fault(.start);
        wait_cycles(random(half_cycles));
    }
    for (0..100) |_| {
        const start = self_test.cycle_counter();
        while (self_test.cycles_since(start) < 100 * half_cycles) traffic.step();
    }
    for (&rings) |*counts| {
        counts.stop();
        if (counts.ends < 9_900) add_fault(.no_progress);
        if (counts.pauses != 0) add_fault(.wrong_pause);
        results.halves += counts.ends;
    }
}

pub fn check_restarts(results: *Results) void {
    for (0..2_048) |i| {
        const counts = &rings[i / 16 % 2];
        counts.start() catch return add_fault(.start);
        const start = self_test.cycle_counter();
        const cycles = random(3 * half_cycles);
        for (0..random(4)) |_| traffic.step();
        while (self_test.cycles_since(start) < cycles) {}
        counts.stop();
        if (counts.pauses != 0) add_fault(.wrong_pause);
        results.restarts += 1;
        // Now and then the memory is watched, as the ring must not go on by itself.
        if (i % 32 != 0) continue;
        const ends = counts.get().ends;
        const buffer = @as(*volatile [2][half_length]u16, &counts.buffer).*;
        wait_cycles(2 * half_cycles);
        const now = @as(*volatile [2][half_length]u16, &counts.buffer).*;
        if (counts.get().ends != ends or !std.meta.eql(buffer, now)) add_fault(.after_stop);
    }
    stop_in_fetches(results);
}

/// Stops a ring or an ordinary channel at the trigger at which another channel moves its last beat first. The DMAC
/// then reads the descriptor of the stopped one, and has nothing else to do afterwards. The time of the call
/// varies by single cycles over a whole beat, since only a few of them meet the reading.
fn stop_in_fetches(results: *Results) void {
    traffic.stop_all();
    const first = &traffic.slots[0];
    const channel = &traffic.slots[1];
    first.by_timer = true;
    channel.by_timer = true;
    Traffic.fill(first, 2);
    Traffic.fill(channel, Traffic.max_beats);
    for (0..24_576) |i| {
        // It takes longer than the watchdog's period at 8 MHz.
        if (i % 4_096 == 0) clear_watchdog();
        // Before the starts, since a division takes as long as half a beat. A ring must not get to the end of a half.
        const wait = random(beat_cycles);
        const steps = random(delay_steps);
        const ring: ?*Counts = if (i % 2 == 0) &rings[i / 2 % 2] else null;
        if (ring) |counts| {
            counts.start() catch return add_fault(.start);
        } else Traffic.begin(channel, .level2, null);
        Traffic.begin(first, .level3, null);
        const start = self_test.cycle_counter();
        const beat: *const volatile u32 = &first.memory[0];
        while (beat.* == Traffic.untouched and self_test.cycles_since(start) < 2 * beat_cycles) {}
        wait_cycles(wait);
        delay(steps);
        if (ring) |counts| {
            counts.stop();
            results.restarts += 1;
            const buffer = @as(*volatile [2][half_length]u16, &counts.buffer).*;
            wait_cycles(beat_cycles);
            if (active_channel()) |number| {
                if (number / 2 == i / 2 % 2) add_fault(.still_active);
            }
            if (!std.meta.eql(buffer, @as(*volatile [2][half_length]u16, &counts.buffer).*)) add_fault(.after_stop);
        } else {
            traffic.stop(channel);
            const beats = Traffic.moved_beats(channel);
            wait_cycles(beat_cycles);
            if (active_channel() == channel.channel.number) add_fault(.still_active);
            if (beats == 0 or Traffic.moved_beats(channel) != beats) add_fault(.traffic);
        }
        if (first.channel.poll() == .done and Traffic.moved_beats(first) == 2) {
            first.running = false;
        } else {
            add_fault(.traffic);
            traffic.stop(first);
        }
    }
}

fn active_channel() ?u5 {
    const active = microzig.chip.peripherals.DMAC.ACTIVE.read();
    return if (active.ABUSY != 0) active.ID else null;
}

const delay_steps = 32;

/// `steps` cycles and a fixed number more. Not inline, since the compiler takes the assembly for shorter than it is.
noinline fn delay(steps: u32) void {
    asm volatile (
        \\ adr r1, 1f
        \\ adds r1, r1, %[skipped]
        \\ adds r1, #1
        \\ bx r1
        \\ .balign 4
        \\ 1:
        \\ .rept 32
        \\ nop
        \\ .endr
        :
        : [skipped] "l" (2 * (delay_steps - steps)),
        : .{ .r1 = true, .apsr = true });
}

/// The interrupt of one half comes late, at a chosen time.
const Aim = enum {
    /// So that the driver arms the channel again at about the time at which the other half ends.
    window,
    /// The interrupt itself comes when the other half ends.
    other_end,
    /// The interrupt comes when its own half ends.
    own_end,
    /// After the end of the other half, up to four halves later.
    long,
};

const window_step = 32;
const window_start = -window_bins * window_step;
var window_hits: std.StaticBitSet(window_bins * window_step) = .empty;

pub fn check_late(results: *Results) void {
    window_hits = .empty;
    var latency: i32 = 0;
    for (0..4) |round| {
        clear_watchdog();
        const counts = &rings[round % 2];
        const other = if (round >= 2) &rings[1 - round % 2] else null;
        if (other) |ring| ring.start() catch return add_fault(.start);
        counts.start() catch return add_fault(.start);
        if (!counts.wait_for_ends(1)) add_fault(.no_progress);
        var pauses: u32 = 0;
        for (0..1_216) |i| {
            for (0..random(6)) |_| traffic.step();
            const aim: Aim = switch (i % 19) {
                0, 1, 2 => .other_end,
                3, 4 => .own_end,
                5, 6 => .long,
                else => .window,
            };
            pauses += @intFromBool(run_late(results, counts, aim, &latency) orelse {
                add_fault(.no_progress);
                break;
            });
            results.late_cases += 1;
        }
        // A half that still began before the pause has another start than `stop` expects.
        if (other) |ring| {
            if (!ring.advances(2)) add_fault(.no_progress);
            ring.stop();
        }
        counts.stop();
        // `run_late` has seen each of them.
        if (counts.pauses != pauses) add_fault(.wrong_pause);
        results.pauses += counts.pauses;
        results.pauses_without_loss += counts.pauses_without_loss;
    }
    results.window_cycles = @intCast(window_hits.count());
    for (results.window) |cases| {
        if (cases < 32) add_fault(.not_hit);
    }
    // The window must hold the change from one outcome to the other.
    if (results.window_outcomes >> 16 & 1 == 0 or results.window_outcomes >> window_bins - 1 & 1 == 0) add_fault(.not_hit);
}

/// Lets the interrupt of one half come late, and returns whether the ring paused. `latency` is the time from
/// the target to the return of `on_half`, as the last case had it.
fn run_late(results: *Results, counts: *Counts, aim: Aim, latency: *i32) ?bool {
    const window = self_test.quiet();
    defer window.end();
    var before: Counts = undefined;
    var other_end: u32 = undefined;
    var unmasked: u32 = undefined;
    for (0..1_000) |_| {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        before = @as(*volatile Counts, counts).*;
        if (before.bus_errors != 0) return null;
        const beat: *const volatile u16 = &counts.buffer[before.next][half_length - 2];
        const old = beat.*;
        // The beat has come before, and the interrupt is due.
        if (old == before.expected +% half_length - 2) continue;
        const start = self_test.cycle_counter();
        while (beat.* == old) {
            if (self_test.cycles_since(start) > 2 * half_cycles) return null;
        }
        const last_beat_but_one = self_test.cycle_counter();
        const from_there = beat_cycles + half_cycles;
        const target: u32 = @intCast(from_there + switch (aim) {
            .window => window_start + @as(i32, @intCast(random(window_bins * window_step))) - latency.*,
            .other_end => @as(i32, @intCast(random(96))) - 48,
            .own_end => @as(i32, @intCast(random(96))) - 48 - half_cycles,
            .long => @as(i32, @intCast(random(4 * half_cycles))),
        });
        wait_until(last_beat_but_one, target);
        unmasked = later(last_beat_but_one, target);
        other_end = later(last_beat_but_one, from_there);
        break;
    } else return null;
    // The late half, the other one, and the one that has to have `paused` if the ring has paused.
    if (!counts.wait_for_ends(before.ends + 3)) return null;
    const log = counts.get().log;
    const late = log[before.ends % log.len];
    const other = log[(before.ends + 1) % log.len];
    const next = log[(before.ends + 2) % log.len];
    if (late.half != before.next) add_fault(.order);
    if (late.paused or other.paused) add_fault(.wrong_pause);
    latency.* = cycles_between(unmasked, late.returned);

    const distance = cycles_between(other_end, late.returned);
    if (distance > 48 and !next.paused) add_fault(.no_pause);
    if (distance < 2 * window_start and next.paused) add_fault(.wrong_pause);
    if (next.paused) {
        results.first_with_pause = @min(results.first_with_pause, distance);
    } else {
        results.last_without_pause = @max(results.last_without_pause, distance);
    }
    if (distance >= window_start and distance < 0) {
        const offset: usize = @intCast(distance - window_start);
        window_hits.set(offset);
        const bin = offset / window_step;
        results.window[bin] +|= 1;
        results.window_outcomes |= @as(u32, 1) << @intCast(if (next.paused) bin else bin + window_bins);
    }
    return next.paused;
}

/// A value of `self_test.cycle_counter` at a later time.
fn later(start: u32, cycles: u32) u32 {
    return if (start >= cycles) start - cycles else start + self_test.cycle_period() - cycles;
}

/// Starts and stops the rings in each order. The one that is left goes on.
pub fn check_order(results: *Results) void {
    for (0..256) |i| {
        const first = &rings[i % 2];
        const second = &rings[1 - i % 2];
        first.start() catch return add_fault(.start);
        wait_cycles(random(2 * half_cycles));
        second.start() catch {
            add_fault(.start);
            return first.stop();
        };
        for (0..random(8)) |_| traffic.step();
        if (!first.advances(1) or !second.advances(1)) add_fault(.no_progress);
        wait_cycles(random(half_cycles));
        const stopped, const left = if (i / 2 % 2 == 0) .{ first, second } else .{ second, first };
        stopped.stop();
        if (!left.advances(2)) add_fault(.no_progress);
        left.stop();
        if (first.pauses + second.pauses != 0) add_fault(.wrong_pause);
        results.halves += first.ends + second.ends;
    }
}

/// `fail` causes a bus error on an ordinary channel. A ring beside it goes on without a fault or ends with
/// `bus_error`, and a ring that uses `reserved_address` ends with it. Then the rings work again.
pub fn check_bus_errors(results: *Results, reserved_address: usize, fail: anytype) void {
    for (0..64) |i| {
        const counts = &rings[i % 2];
        const other = &rings[1 - i % 2];
        const both = i / 2 % 2 == 0;
        counts.start() catch return add_fault(.start);
        if (both) other.start() catch return add_fault(.start);
        wait_cycles(random(3 * half_cycles));
        if (!fail.run()) add_fault(.bus_error);
        for ([_]*Counts{ counts, other }, [_]bool{ true, both }) |ring, runs| {
            if (!runs) continue;
            const goes_on = ring.advances(2);
            const errors = ring.get().bus_errors;
            if (goes_on == (errors == 1)) add_fault(.no_progress);
            results.ring_errors += if (goes_on) @as(u32, 1) else 1 << 16;
            if (goes_on) ring.stop() else stop(ring.ring);
            if (ring.pauses != 0) add_fault(.wrong_pause);
        }

        counts.start_from(reserved_address, if (i / 4 % 2 == 0) .from_memory else .to_memory) catch return add_fault(.start);
        if (counts.wait_for_ends(1) or counts.get().bus_errors != 1) add_fault(.no_progress);
        stop(counts.ring);

        for ([_]*Counts{ counts, other }) |ring| {
            ring.start() catch return add_fault(.start);
            if (!ring.advances(2)) add_fault(.no_progress);
            ring.stop();
        }
    }
}
