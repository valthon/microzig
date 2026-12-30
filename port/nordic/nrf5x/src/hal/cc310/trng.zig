//! CryptoCell entropy is supplemental. Consumers XOR it into bytes already
//! obtained from the nRF52840 RNG peripheral.
const std = @import("std");
const core = @import("core.zig");
const Trng = @This();

const sample_words = 6;
const ready = 1;
const autocorr_error = 1 << 1;
const hardware_errors = 0x1e;
const window_bits = 1024;
const startup_samples = 22;
const alpha = 0x1p-40;
const entropy_per_bit = 0.5;
const repetition_cutoff = 1 + @as(u16, @intFromFloat(@ceil(-@log2(alpha) / entropy_per_bit)));
const proportion_cutoff = compute_proportion_cutoff();

fn compute_proportion_cutoff() u16 {
    @setEvalBranchQuota(10_000);
    const p = 1 / @sqrt(@as(f128, 2));
    var mass: f128 = 1;
    for (0..window_bits) |_| mass *= p;
    var tail = mass;
    var i: u16 = window_bits;
    while (i > 0) : (i -= 1) {
        mass *= (@as(f128, @floatFromInt(i)) / @as(f128, @floatFromInt(window_bits - i + 1))) * ((1 - p) / p);
        if (tail + mass > alpha) return i;
        tail += mass;
    }
    unreachable;
}

pub const Failure = enum { hardware_discards, repetition, proportion };

pub const Health = struct {
    failure: ?Failure = null,
    started: u32 = 0,
    harvested: u32 = 0,
    not_ready: u32 = 0,
    skipped_full: u32 = 0,
    discarded: u32 = 0,
    start_misses: u32 = 0,
    consecutive_discards: u32 = 0,
    startup_remaining: u8 = startup_samples,
    buffered: u8 = 0,
    rosc_len: u2 = 0,
    sample_cnt: u32 = 0,
    max_discards: u32 = 0,
    wait_bound: u32 = 0,
};

pub const HealthTests = struct {
    last: u1 = 0,
    run: u16 = 0,
    zeros: u16 = 0,
    position: u16 = 0,

    pub fn test_sample(self: *HealthTests, sample: *const [sample_words]u32, cutoff: u16) ?Failure {
        var repetition_failed: u1 = 0;
        var proportion_failed: u1 = 0;
        for (sample) |word| {
            for (0..32) |shift| {
                const bit: u1 = @truncate(word >> @intCast(shift));
                const same = @as(u16, 0) -% @intFromBool(bit == self.last);
                self.run = 1 +| (self.run & same);
                self.last = bit;
                repetition_failed |= @intFromBool(self.run >= cutoff);
            }
            self.zeros += 32 - @popCount(word);
            self.position += 32;
            // The window position depends only on the number of samples.
            if (self.position == window_bits) {
                proportion_failed |= @intFromBool(self.zeros >= proportion_cutoff) |
                    @as(u1, @intFromBool(self.zeros <= window_bits - proportion_cutoff));
                self.zeros = 0;
                self.position = 0;
            }
        }
        if (repetition_failed != 0) return .repetition;
        if (proportion_failed != 0) return .proportion;
        return null;
    }
};

pub const State = struct {
    stats: Health = .{},
    tests: HealthTests = .{},
    buffer: [32]u8 = @splat(0),

    fn latch(self: *State, failure: Failure) void {
        self.stats.failure = failure;
        std.crypto.secureZero(u8, &self.buffer);
        self.stats.buffered = 0;
    }

    fn discard(self: *State, limit: u32) void {
        self.stats.discarded +|= 1;
        self.stats.consecutive_discards +|= 1;
        if (self.stats.consecutive_discards == limit) self.latch(.hardware_discards);
    }

    fn append(self: *State, bytes: []const u8) void {
        const count = @min(self.buffer.len - self.stats.buffered, bytes.len);
        @memcpy(self.buffer[self.stats.buffered..][0..count], bytes[0..count]);
        self.stats.buffered += @intCast(count);
    }

    fn mix(self: *State, out: []u8) usize {
        const before = self.stats.buffered;
        const n = @min(out.len, before);
        for (out[0..n], self.buffer[0..n]) |*dst, trng_byte| dst.* ^= trng_byte;
        const left = before - n;
        std.mem.copyForwards(u8, self.buffer[0..left], self.buffer[n..before]);
        std.crypto.secureZero(u8, self.buffer[left..before]);
        self.stats.buffered = @intCast(left);
        return n;
    }
};

pub const CollectError = core.Error || error{ NotReady, TrngFailed };
pub const FillError = core.Error || error{ Timeout, TrngFailed };

pub const StepCosts = struct {
    provisional: bool = true,
    opening: u32 = 16,
    power_span: u32 = 16,
    power_tail: u32 = 8,
    start: u32 = 48,
    turn: u32 = 8,
    harvest: u32 = 100,
    off: u32 = 16,
    exit: u32 = 8,
    mix: u32 = 16,
    margin: u32 = 8,

    pub fn power_wait_cycles(self: StepCosts) u32 {
        return 2 * self.power_span * core.cycles_per_us;
    }

    pub fn opening_cost(self: StepCosts) u64 {
        return @as(u64, self.opening) + 2 * @as(u64, self.power_span) + self.power_tail + self.start + self.shutdown();
    }

    pub fn shutdown(self: StepCosts) u64 {
        return @as(u64, self.off) + self.exit;
    }

    pub fn sample_window(self: StepCosts, budget: u32) u64 {
        return @as(u64, budget) -| (2 * quantum + self.margin + self.opening_cost() + self.turn + self.harvest);
    }
};

// cc310_trng, XIAO nRF52840, bench runs 4 and 6. Each measured maximum is
// rounded up to whole microseconds. The start maximum covers all three
// full read-back outcomes, and start plus shutdown covers the miss and
// latch paths through return. The same machine code placed at another
// flash address took longer for start and off, so each is the maximum
// over both placements.
pub const step_costs: StepCosts = .{
    .provisional = false,
    .opening = 6,
    .power_span = 3,
    .power_tail = 2,
    .start = 13,
    .turn = 3,
    .harvest = 71,
    .off = 5,
    .exit = 4,
    .mix = 16,
};

// The calibrated point was ROSC_LEN=0, SAMPLE_CNT=128. The raw sweep
// bounded enable-to-ready at 422 µs rounded up, including polling.
pub const calibrated_collection_us: u32 = 422;
const quantum = 32;

pub fn top_up_budget_fits(costs: StepCosts, budget: u32) bool {
    return budget >= quantum + costs.margin + costs.opening_cost();
}

pub const Span = struct {
    max: u32 = 0,
    n: u32 = 0,

    pub fn record(self: *Span, cycles: u32) void {
        self.max = @max(self.max, cycles);
        self.n +|= 1;
    }
};

pub const StepSpans = struct {
    opening: Span = .{},
    power_span: Span = .{},
    power_tail: Span = .{},
    power_poll: Span = .{},
    start: Span = .{},
    readback: Span = .{},
    full_readback_starts: u32 = 0,
    full_readback_miss: Span = .{},
    full_readback_latch: Span = .{},
    turn: Span = .{},
    harvest: Span = .{},
    off: Span = .{},
    exit: Span = .{},
    mix: Span = .{},
    collection: Span = .{},
};

pub const Step = enum { mix, opening, power_span, power_tail, start, turn, harvest, off, exit };

pub const KindSpans = struct {
    bracket: Span = .{},
    start: Span = .{},
    ready: Span = .{},
    not_ready: Span = .{},
    off: Span = .{},
};

pub const Measurement = struct {
    status: u32 = 0,
    start_turns: u32 = 0,
    wait_turns: u32 = 0,
    start_missed: bool = false,
    collection_cycles: u32 = 0,
    raw: [sample_words]u32 = @splat(0),
};

pub fn Engine(comptime Driver: type, comptime options: core.Options) type {
    comptime {
        std.debug.assert(options.trng_sample_cnt != 0xffff);
        std.debug.assert(options.trng_max_discards > 0);
        std.debug.assert(options.trng_start_turns > 0);
        std.debug.assert((options.trng_repetition_cutoff orelse repetition_cutoff) >= 2);
    }
    return struct {
        const bus = Driver.bus;
        const state = &bus.trng_state;
        pub const Collection = enum { off, missed, running };
        pub const BenchHealth = if (options.trng_bench) HealthTests else void;
        pub const BenchMeasurement = if (options.trng_bench) Measurement else void;
        pub const bench_repetition_cutoff = repetition_cutoff;
        pub const StepCosts = Trng.StepCosts;
        const costs = options.trng_step_costs;
        pub const step_costs = costs;
        pub const start_turn_limit = options.trng_start_turns;
        pub const collection_us = options.trng_collection_us;
        pub const top_up_budget = options.top_up_budget;
        pub var spans: StepSpans = .{};
        pub var kind_spans: std.EnumArray(core.Kind, KindSpans) = .initFill(.{});
        var enabled_at: u32 = 0;
        pub var startup_cycles: u32 = 0;
        var startup_started: u32 = 0;

        pub fn bench_buffer_is_clear() bool {
            if (!options.trng_bench) @compileError("buffer inspection requires a TRNG bench image");
            return std.crypto.timing_safe.eql([32]u8, state.buffer, @splat(0));
        }

        pub fn harvests(comptime kind: core.Kind) bool {
            if (options.disable_harvest) return false;
            if (options.bench_harvest_all) return kind != .trng_measure;
            // cc310_timing with .harvest, XIAO nRF52840, bench run 2:
            // these were the only kinds with a valid ready read-out.
            return kind == .add_mixed or kind == .normalize_jac;
        }

        fn fits(reading: bus.Absolute, deadline_us: u64, cost: u64) bool {
            return reading.to_us() +| (quantum + costs.margin + cost) <= deadline_us;
        }

        fn stamp() u32 {
            return if (options.trng_bench) bus.cycles() else 0;
        }

        pub const trace_steps = options.trng_bench and options.calibrating;
        pub var bench_full_readback = false;
        var force_final_miss = false;
        var miss_handoff_at: u32 = 0;
        var full_miss: enum { none, discarded, latched } = .none;

        pub fn bench_prepare_miss(latch: bool) void {
            if (!trace_steps) @compileError("read-back injection requires TRNG calibration");
            bench_full_readback = true;
            force_final_miss = true;
            if (latch) {
                state.stats.consecutive_discards = options.trng_max_discards - 1;
                // Fill all storage while leaving a collection eligible.
                state.buffer = @splat(0x42);
                state.stats.buffered = state.buffer.len - 1;
            }
        }
        var active_step: ?Step = null;
        var step_at: u32 = 0;

        fn record_step(at: u32) void {
            switch (active_step orelse return) {
                inline else => |phase| @field(spans, @tagName(phase)).record(at -% step_at),
            }
        }

        // Each transition closes its predecessor at the same timestamp.
        // Between admissions the opening and terminal windows are split at
        // handoffs, so bookkeeping and shutdown belong to a measured span.
        pub inline fn step_boundary(next: Step, at: u32) void {
            if (trace_steps and active_step != next) {
                record_step(at);
                active_step = next;
                step_at = at;
            }
        }

        fn turn_boundary(at: u32) void {
            if (trace_steps and active_step != null) {
                record_step(at);
                active_step = .turn;
                step_at = at;
            }
        }

        pub fn bench_finish_steps(at: u32) void {
            if (trace_steps) {
                record_step(at);
                switch (full_miss) {
                    .none => {},
                    .discarded => spans.full_readback_miss.record(at -% miss_handoff_at),
                    .latched => spans.full_readback_latch.record(at -% miss_handoff_at),
                }
                full_miss = .none;
                force_final_miss = false;
                active_step = null;
            }
        }

        /// SVD CC_RNG and TF-M cc3xx_noise_source.c, trng_start and SP 800-90B mode.
        fn configure(rosc_len: u2, sample_cnt: u32, turns: *u32, enable_stamp: ?*u32) Collection {
            bus.write(.rng_clock, 0, 1);
            bus.write(.rng_reset, 0, 1);
            var at = stamp();
            for (0..options.trng_start_turns) |turn| {
                if (options.trng_bench and turn != 0) {
                    const next_at = stamp();
                    spans.readback.record(next_at -% at);
                    at = next_at;
                }
                bus.write(.rng_clock, 0, 1);
                bus.write(.sample_cnt, 0, sample_cnt);
                const configured = bus.read(.sample_cnt, 0) == sample_cnt;
                turns.* += 1;
                // Exercise every retry on a healthy board while still requiring
                // a real matching read-back on the last turn.
                const retry = trace_steps and bench_full_readback and (turn + 1 < options.trng_start_turns or force_final_miss);
                if (configured and !retry) {
                    if (options.trng_bench) spans.readback.record(bus.cycles() -% at);
                    bus.write(.noise_source, 0, 0);
                    bus.write(.rng_icr, 0, 0x3f);
                    bus.write(.trng_config, 0, rosc_len);
                    bus.write(.trng_debug, 0, 0x0a); // Bypass VNC and autocorrelation, keep CRNGT.
                    if (enable_stamp) |time| time.* = bus.cycles();
                    bus.write(.noise_source, 0, 1);
                    return .running;
                }
            }
            if (options.trng_bench) spans.readback.record(bus.cycles() -% at);
            return .missed;
        }

        pub fn start(comptime kind: core.Kind) Collection {
            if (state.stats.failure != null) return .off;
            if (state.stats.buffered == state.buffer.len) {
                state.stats.skipped_full +|= 1;
                return .off;
            }
            const at = stamp();
            if (options.trng_bench and state.stats.started == 0) startup_started = at;
            state.stats.started +|= 1;
            var turns: u32 = 0;
            const collection = configure(options.trng_rosc_len, options.trng_sample_cnt, &turns, if (options.trng_bench) &enabled_at else null);
            if (options.trng_bench) {
                const elapsed = bus.cycles() -% at;
                kind_spans.getPtr(kind).start.record(elapsed);
                if (kind == .trng_collect and collection == .running and turns == options.trng_start_turns)
                    spans.full_readback_starts += 1;
            }
            if (collection == .missed) {
                state.stats.start_misses +|= 1;
                state.discard(options.trng_max_discards);
                if (trace_steps and kind == .trng_collect and active_step == .start and turns == options.trng_start_turns) {
                    miss_handoff_at = step_at;
                    full_miss = if (state.stats.failure != null) .latched else .discarded;
                }
            }
            return collection;
        }

        pub fn stop(comptime kind: core.Kind) void {
            const at = stamp();
            // A deadline can expire immediately after reset gates the clock.
            bus.reset_delay();
            bus.write(.rng_clock, 0, 1);
            bus.write(.noise_source, 0, 0);
            // SVD RNG_ICR: AUTOCORR_ERR cannot be cleared by the W1C register.
            // Check after stopping the oscillator, also on the fault path.
            if (bus.read(.rng_isr, 0) & autocorr_error != 0) {
                bus.write(.rng_reset, 0, 1);
                bus.reset_delay();
                bus.write(.rng_clock, 0, 1);
            }
            bus.write(.rng_icr, 0, 0x3f);
            bus.write(.rng_clock, 0, 0);
            if (options.trng_bench) {
                const elapsed = bus.cycles() -% at;
                kind_spans.getPtr(kind).off.record(elapsed);
            }
        }

        fn read_ehr() [sample_words]u32 {
            var words: [sample_words]u32 = undefined;
            for (&words, 0..) |*word, i| word.* = bus.read(.ehr_data, i);
            return words;
        }

        fn harvest(status: u32, out: []u8) usize {
            if (status & hardware_errors != 0) {
                state.discard(options.trng_max_discards);
                return 0;
            }
            if (status & ready == 0) {
                state.stats.not_ready +|= 1;
                return 0;
            }
            var words = read_ehr();
            defer std.crypto.secureZero(u8, std.mem.asBytes(&words));
            state.stats.consecutive_discards = 0;
            if (state.tests.test_sample(&words, options.trng_repetition_cutoff orelse repetition_cutoff)) |failure| {
                state.latch(failure);
                return 0;
            }
            if (state.stats.startup_remaining != 0) {
                state.stats.startup_remaining -= 1;
                if (options.trng_bench and state.stats.startup_remaining == 0)
                    startup_cycles = bus.cycles() -% startup_started;
                return 0;
            }
            const bytes = std.mem.asBytes(&words);
            const count = @min(out.len, bytes.len);
            for (out[0..count], bytes[0..count]) |*dst, src| dst.* ^= src;
            state.stats.harvested +|= 1;
            state.append(bytes[count..]);
            return count;
        }

        pub fn finish(comptime kind: core.Kind) void {
            const at = stamp();
            const status = bus.read(.rng_isr, 0);
            _ = harvest(status, &.{});
            if (options.trng_bench) {
                const timings = kind_spans.getPtr(kind);
                const elapsed = bus.cycles() -% at;
                if (status & (hardware_errors | ready) == ready) timings.ready.record(elapsed);
                if (status & (hardware_errors | ready) == 0) timings.not_ready.record(elapsed);
            }
        }

        pub fn mix(out: []u8) usize {
            std.debug.assert(bus.thread_mode());
            return state.mix(out);
        }

        pub fn health() Health {
            std.debug.assert(bus.thread_mode());
            var stats = state.stats;
            stats.rosc_len = options.trng_rosc_len;
            stats.sample_cnt = options.trng_sample_cnt;
            stats.max_discards = options.trng_max_discards;
            stats.wait_bound = options.trng_wait_bound;
            return stats;
        }

        const SampleWait = union(enum) { status: u32, deadline, turn_cap };

        fn sample_wait(deadline_us: u64, turns: ?*u32) SampleWait {
            for (0..options.trng_wait_bound) |_| {
                const at = if (trace_steps) bus.cycles() else 0;
                const reading = bus.now();
                if (!fits(reading, deadline_us, costs.turn + @as(u64, costs.harvest) + costs.shutdown())) {
                    if (trace_steps and active_step != null) step_boundary(.off, at);
                    return .deadline;
                }
                turn_boundary(at);
                const status = bus.read(.rng_isr, 0);
                if (turns) |count| count.* += 1;
                if (status & (hardware_errors | ready) != 0) return .{ .status = status };
            }
            return .turn_cap;
        }

        const Retry = struct {
            deadline_us: u64,
            remaining: u64,

            fn init(entry: bus.Absolute, deadline: bus.Absolute) Retry {
                const time_left = deadline.to_us() -| entry.to_us();
                // Charge a full opening reservation per attempted collection.
                // Short discards can otherwise consume no observable RTC ticks.
                const reservation = quantum + costs.margin + costs.opening_cost();
                return .{ .deadline_us = deadline.to_us(), .remaining = time_left / reservation };
            }

            fn collect(self: *Retry, out: []u8) FillError!usize {
                if (self.remaining == 0) return error.Timeout;
                const at = if (trace_steps) bus.cycles() else 0;
                const reading = bus.now();
                if (!fits(reading, self.deadline_us, costs.opening_cost())) return error.Timeout;
                step_boundary(.opening, at);
                self.remaining -= 1;
                var collection: Collect = .{ .deadline_us = self.deadline_us, .out = out };
                try Driver.collect(.trng_collect, Collect.run, .{&collection});
                if (state.stats.failure != null) return error.TrngFailed;
                // A capped wait may mean the RTC stopped. Do not reopen after it.
                if (collection.hit_turn_cap) return error.Timeout;
                return collection.used;
            }
        };

        const Collect = struct {
            deadline_us: u64,
            out: []u8 = &.{},
            used: usize = 0,
            hit_turn_cap: bool = false,

            fn run(collection: *Collection, self: *Collect) void {
                collection.* = start(.trng_collect);
                if (collection.* != .running) return;
                const wait = sample_wait(self.deadline_us, null);
                self.hit_turn_cap = wait == .turn_cap;
                const status = if (wait == .status) wait.status else 0;
                const at = stamp();
                const valid = status & (hardware_errors | ready) == ready;
                if (options.trng_bench and valid) spans.collection.record(at -% enabled_at);
                // The passing turn reserved the entire read-out and shutdown.
                // A handler after it can delay the return without undoing work.
                if (wait == .status) step_boundary(.harvest, at);
                self.used = harvest(status, self.out);
            }
        };

        pub fn top_up() CollectError!void {
            if (options.trng_mode != .collect) @compileError("top_up requires cc310_trng = .collect");
            std.debug.assert(bus.thread_mode());
            if (bus.in_call) return error.Busy;
            if (state.stats.failure != null) return error.TrngFailed;
            if (state.stats.buffered == state.buffer.len) return;

            const before = state.stats.buffered;
            const at = if (trace_steps) bus.cycles() else 0;
            const entry = bus.now();
            step_boundary(.opening, at);
            const deadline_us = entry.to_us() +| top_up_budget;
            // The same reading sets the deadline and admits the opening step.
            // Driver rejects a budget below its reservation at comptime.
            std.debug.assert(fits(entry, deadline_us, costs.opening_cost()));
            var collection: Collect = .{ .deadline_us = deadline_us };
            try Driver.collect(.trng_collect, Collect.run, .{&collection});
            if (state.stats.failure != null) return error.TrngFailed;
            if (state.stats.buffered == before) return error.NotReady;
        }

        pub fn xor_fill(out: []u8, deadline: bus.Absolute) FillError!void {
            if (options.trng_mode != .collect) @compileError("xor_fill requires cc310_trng = .collect");
            std.debug.assert(bus.thread_mode());
            if (bus.in_call) return error.Busy;
            if (state.stats.failure != null) return error.TrngFailed;
            if (out.len == 0) return;
            const mix_at = if (trace_steps) bus.cycles() else 0;
            const entry = bus.now();
            if (!fits(entry, deadline.to_us(), costs.mix)) return error.Timeout;
            step_boundary(.mix, mix_at);
            var rest = out[state.mix(out)..];
            if (rest.len == 0) return;
            var retry = Retry.init(entry, deadline);
            while (rest.len != 0) rest = rest[try retry.collect(rest)..];
        }

        /// Calibrate the first XOR with the maximum buffer occupancy.
        pub fn bench_fill_buffer(deadline: bus.Absolute) FillError!void {
            if (!options.calibrating) @compileError("buffer priming requires the calibration image");
            if (bus.in_call) return error.Busy;
            if (state.stats.failure != null) return error.TrngFailed;
            var retry = Retry.init(bus.now(), deadline);
            while (state.stats.buffered != state.buffer.len) _ = try retry.collect(&.{});
        }

        pub fn measure(comptime rosc_len: u2, comptime sample_cnt: u32) (core.Error || error{Timeout})!Measurement {
            if (!options.trng_bench) @compileError("raw measurement requires a TRNG bench image");
            comptime std.debug.assert(sample_cnt != 0xffff);
            const Action = struct {
                fn run(collection: *Collection, result: *Measurement, deadline_us: u64) void {
                    var start_at: u32 = undefined;
                    collection.* = configure(rosc_len, sample_cnt, &result.start_turns, &start_at);
                    if (collection.* == .missed) {
                        result.start_missed = true;
                        return;
                    }
                    const wait = sample_wait(deadline_us, &result.wait_turns);
                    result.status = if (wait == .status) wait.status else 0;
                    result.collection_cycles = bus.cycles() -% start_at;
                    if (result.status & (hardware_errors | ready) == ready) result.raw = read_ehr();
                }
            };
            const reading = bus.now();
            const deadline_us = reading.to_us() +| 1_000_000;
            if (!fits(reading, deadline_us, costs.opening_cost())) return error.Timeout;
            var result: Measurement = .{};
            try Driver.collect(.trng_measure, Action.run, .{ &result, deadline_us });
            return result;
        }
    };
}

test "cc310 trng: health tests fire at their cutoffs" {
    try std.testing.expectEqual(@as(u16, 81), repetition_cutoff);
    try std.testing.expectEqual(@as(u16, 824), proportion_cutoff);
    const alternating: [sample_words]u32 = @splat(0xaaaaaaaa);
    var tests: HealthTests = .{ .run = repetition_cutoff - 2 };
    try std.testing.expectEqual(null, tests.test_sample(&alternating, repetition_cutoff));
    tests = .{ .run = repetition_cutoff - 1 };
    try std.testing.expectEqual(.repetition, tests.test_sample(&alternating, repetition_cutoff));

    const within = [_]u16{ window_bits - proportion_cutoff + 1, proportion_cutoff - 1 };
    const outside = [_]u16{ window_bits - proportion_cutoff, proportion_cutoff };
    for (within, outside) |pass, fail| {
        tests = .{ .zeros = pass - sample_words * 16, .position = window_bits - sample_words * 32 };
        try std.testing.expectEqual(null, tests.test_sample(&alternating, repetition_cutoff));
        tests = .{ .zeros = fail - sample_words * 16, .position = window_bits - sample_words * 32 };
        try std.testing.expectEqual(.proportion, tests.test_sample(&alternating, repetition_cutoff));
    }
}

test "cc310 trng: discard threshold is the least count at the sweep confidence bound" {
    const upper = 1.0 - std.math.pow(f64, 0.05, 1.0 / 64.0);
    const count = (core.Options{}).trng_max_discards;
    try std.testing.expect(std.math.pow(f64, upper, @floatFromInt(count)) <= alpha);
    try std.testing.expect(std.math.pow(f64, upper, @floatFromInt(count - 1)) > alpha);
}
