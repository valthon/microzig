//! Pure SYSTIMER guard decisions. Counter samples and loads are supplied by the caller.
const std = @import("std");

pub const bracket_limit: u52 = 256;
pub const limit: i53 = 512;
const half_wrap: i53 = 1 << 51;

pub const Unit = enum { unit0, unit1 };

pub const State = struct {
    offset: u52, // Unit 1 minus unit 0, modulo 2^52.
    phase: enum { watching, settling } = .watching,
};

// An out-of-range scalar avoids copying a missing optional from flash
// in the RV32 cache-off path.
pub const missing_sample: u64 = 1 << 52;
pub const Samples = struct {
    unit0_before: u64,
    unit1_before: u64,
    unit0_after: u64,
    unit1_after: u64,
};

pub const Action = union(enum) {
    inconclusive,
    conclusive,
    load: Unit,
};

pub const Decision = struct {
    state: State,
    action: Action,
    loss: u52 = 0,
};

/// The newest count that was read. A read-back without an answer must not discard the
/// count that the tick is serviced from.
pub inline fn latest(previous: u64, before: u64, after: u64) u64 {
    if (after != missing_sample) return after;
    return if (before != missing_sample) before else previous;
}

/// 20 ms of LP_SLOW_CLK. `SLOW_CLK_SEL` 0 is the RC oscillator at a nominal 136 kHz, the others are
/// 32 kHz clocks (C6 TRM v1.2 LP_CLKRST_LP_CLK_CONF_REG).
pub inline fn watchdog_ticks(slow_clk_sel: u2) u48 {
    const hz: u48 = if (slow_clk_sel == 0) 136_000 else 32_768;
    return hz / 50;
}

test "a read-back without an answer keeps the count of the bracket before it" {
    const first = latest(missing_sample, 100, 200);
    try std.testing.expectEqual(200, first);
    try std.testing.expectEqual(first, latest(first, missing_sample, missing_sample));
    try std.testing.expectEqual(300, latest(first, 300, missing_sample));
    try std.testing.expectEqual(missing_sample, latest(missing_sample, missing_sample, missing_sample));
}

test "the LP target stays 20 ms ahead on each slow clock" {
    for ([_]u32{ 136_000, 32_768, 32_768, 32_768 }, 0..) |hz, sel| {
        const us = @as(u64, watchdog_ticks(@intCast(sel))) * 1_000_000 / hz;
        try std.testing.expect(us > 19_900 and us <= 20_000);
    }
}

const Bracket = struct {
    edge: u52,
    width: u52,

    inline fn measure(samples: *const Samples, comptime use_fourth: bool) ?Bracket {
        if (samples.unit0_before >= missing_sample or samples.unit1_before >= missing_sample or
            samples.unit0_after >= missing_sample) return null;

        const unit0_after: u52 = @truncate(samples.unit0_after);
        const unit1_before: u52 = @truncate(samples.unit1_before);
        const width = unit0_after -% @as(u52, @truncate(samples.unit0_before));
        if (width > bracket_limit) return null;
        if (use_fourth) {
            if (samples.unit1_after >= missing_sample) return null;
            if (@as(u52, @truncate(samples.unit1_after)) -% unit1_before > bracket_limit) return null;
        }
        return .{ .edge = unit1_before -% unit0_after, .width = width };
    }
};

pub inline fn initial_offset(samples: *const Samples) u64 {
    const bracket = Bracket.measure(samples, true) orelse return missing_sample;
    return bracket.edge +% bracket.width / 2;
}

pub fn begin(samples: Samples) ?State {
    const offset = initial_offset(&samples);
    return if (offset == missing_sample) null else .{ .offset = @truncate(offset), .phase = .settling };
}

pub const Verdict = enum { inconclusive, agree, unit0_behind, unit1_behind };

pub noinline fn classify(samples: *const Samples, offset: u52, midpoint: *i52) linksection(".ram_text") Verdict {
    return classify_samples(samples, offset, midpoint, true);
}

inline fn classify_samples(samples: *const Samples, offset: u52, midpoint: *i52, comptime use_fourth: bool) Verdict {
    const bracket = Bracket.measure(samples, use_fourth) orelse return .inconclusive;

    // Add the width in a wider signed type to detect brackets crossing
    // the half wrap before converting their midpoint back to 52 bits.
    const lo: i53 = @as(i52, @bitCast(bracket.edge -% offset));
    const hi = lo + bracket.width;
    if (lo <= -half_wrap + limit or hi >= half_wrap - limit) return .inconclusive;

    midpoint.* = @intCast(lo + @as(i53, bracket.width / 2));
    if (lo >= -limit and hi <= limit) return .agree;
    return if (midpoint.* < 0) .unit1_behind else .unit0_behind;
}

pub fn decide(state: State, samples: Samples) Decision {
    return decide_with_samples(state, samples, true);
}

fn decide_with_samples(state: State, samples: Samples, comptime use_fourth: bool) Decision {
    var midpoint: i52 = 0;
    const verdict = if (use_fourth) classify(&samples, state.offset, &midpoint) else classify_samples(&samples, state.offset, &midpoint, false);
    return switch (verdict) {
        .inconclusive => .{ .state = state, .action = .inconclusive },
        .agree => .{
            .state = if (state.phase == .settling)
                .{ .offset = state.offset +% @as(u52, @bitCast(midpoint)), .phase = .watching }
            else
                state,
            .action = .conclusive,
        },
        .unit0_behind, .unit1_behind => .{
            .state = .{ .offset = state.offset, .phase = .settling },
            .action = .{ .load = if (verdict == .unit1_behind) .unit1 else .unit0 },
            .loss = @abs(midpoint),
        },
    };
}

fn samples_with_loss(start: u52, offset: u52, unit: Unit, loss: u52) Samples {
    // The fault happened before the bracket. Affected samples advance from
    // the damaged count, even if the healthy count wraps during the bracket.
    const unit0 = if (unit == .unit0) start & ~loss else start;
    const unit1 = start +% offset;
    const unit1_before = if (unit == .unit1) unit1 & ~loss else unit1;
    return .{
        .unit0_before = unit0,
        .unit1_before = unit1_before +% 64,
        .unit0_after = unit0 +% 192,
        .unit1_after = unit1_before +% 224,
    };
}

fn expect_settling_retry(result: Decision, old_offset: u52) !void {
    try std.testing.expectEqual(old_offset, result.state.offset);
    try std.testing.expectEqual(.settling, result.state.phase);
    try std.testing.expectEqualDeep(Action{ .load = .unit1 }, result.action);
}

test "settling_rejects_unapplied_small_repair (delayed load)" {
    const old_offset = 80;
    const state: State = .{ .offset = old_offset, .phase = .settling };
    const withheld = decide(state, samples_with_loss(4096 + 1024, old_offset, .unit1, 1 << 10));
    // The original load finally took effect, with 16 counts of load latency.
    const applied = decide(withheld.state, .{
        .unit0_before = 6144,
        .unit1_before = 6144 + old_offset - 16,
        .unit0_after = 6144,
        .unit1_after = 6144 + old_offset - 16,
    });

    try expect_settling_retry(withheld, old_offset);
    try std.testing.expectEqualDeep(Action.conclusive, applied.action);
    try std.testing.expectEqual(.watching, applied.state.phase);
    try std.testing.expectEqual(@as(u52, old_offset - 16), applied.state.offset);
}

test "settling_rejects_unapplied_small_repair (load never takes effect)" {
    const old_offset = 80;
    const state: State = .{ .offset = old_offset, .phase = .settling };
    const first = decide(state, samples_with_loss(4096 + 1024, old_offset, .unit1, 1 << 10));
    const next = decide(first.state, samples_with_loss(8192 + 1024, old_offset, .unit1, 1 << 10));

    try expect_settling_retry(first, old_offset);
    try expect_settling_retry(next, old_offset);
}

fn expect_bit50_repair(unit: Unit, start: u52) !void {
    const state: State = .{ .offset = 32 };
    const result = decide(state, samples_with_loss(start, state.offset, unit, 1 << 50));
    try std.testing.expectEqualDeep(Action{ .load = unit }, result.action);
}

test "half_wrap_loss_identifies_the_affected_unit (unit 0)" {
    try expect_bit50_repair(.unit0, (1 << 50) + 4096);
}

test "half_wrap_loss_identifies_the_affected_unit (unit 1)" {
    try expect_bit50_repair(.unit1, (1 << 50) + 4096);
}

test "half_wrap_loss_identifies_the_affected_unit (unit 0 across wrap)" {
    try expect_bit50_repair(.unit0, std.math.maxInt(u52) - 127);
}

test "half_wrap_loss_identifies_the_affected_unit (unit 1 across wrap)" {
    try expect_bit50_repair(.unit1, std.math.maxInt(u52) - 127);
}

test "slow_tick_guard_measures_first_attempt_and_retry" {
    const Model = struct {
        const tick_period_ms = 1000;
        const target_period_ms = 20; // Nominal LP interval from design table 5.

        state: State = .{ .offset = 32 },
        target0: u32 = target_period_ms,
        now_ms: u32 = 0,

        fn fire_target0(self: *@This(), samples: Samples) Action {
            self.now_ms = self.target0;
            const result = decide(self.state, samples);
            self.state = result.state;
            self.target0 = self.now_ms + target_period_ms;
            return result.action;
        }
    };

    var model: Model = .{};
    const start: u52 = (1 << 25) + 4096;
    const lost = 1 << 25;
    var first = samples_with_loss(start + 20 * 16_000, model.state.offset, .unit1, lost);
    first.unit0_before = missing_sample;
    const first_action = model.fire_target0(first);
    const first_attempt = model.now_ms;
    const next_target = model.target0;
    const retry = model.fire_target0(samples_with_loss(start + 40 * 16_000, model.state.offset, .unit1, lost));

    // Neither attempt is serviced by the 1 Hz tick. The first LP interrupt
    // leaves another compare armed even when it has no usable sample pair.
    try std.testing.expectEqualDeep(Action.inconclusive, first_action);
    try std.testing.expectEqual(@as(u32, 20), first_attempt);
    try std.testing.expectEqual(@as(u32, 40), next_target);
    try std.testing.expectEqual(next_target, model.now_ms);
    try std.testing.expect(model.now_ms < Model.tick_period_ms);
    try std.testing.expectEqualDeep(Action{ .load = .unit1 }, retry);
}

test "both units repair each captured bit and groups from either side of wrap" {
    for ([_]u52{ 1024, 0 -% @as(u52, 1024) }) |offset| {
        const state: State = .{ .offset = offset };
        for ([_]u52{ (1 << 51) - 1, std.math.maxInt(u52) - 63 }) |count| {
            for ([_]Unit{ .unit0, .unit1 }) |unit| {
                // Set the bits before clearing them in samples_with_loss.
                const affected = (if (unit == .unit0) count else count +% offset) | ((1 << 51) - 1);
                const start = if (unit == .unit0) affected else affected -% offset;
                for (10..51) |bit| {
                    const loss = @as(u52, 1) << @as(u6, @intCast(bit));
                    try std.testing.expectEqualDeep(Action{ .load = unit }, decide(state, samples_with_loss(start, offset, unit, loss)).action);
                }
                const group = (1 << 50) | (1 << 32) | (1 << 10);
                try std.testing.expectEqualDeep(Action{ .load = unit }, decide(state, samples_with_loss(start, offset, unit, group)).action);
            }
        }
    }
}

test "settling repeats a bit 10 load only for a usable bracket" {
    const state: State = .{ .offset = 80, .phase = .settling };
    for (0..bracket_limit + 33) |width_usize| {
        const width: u52 = @intCast(width_usize);
        for (0..width_usize + 1) |position_usize| {
            const position: u52 = @intCast(position_usize);
            const lower: u52 = 4096;
            const samples: Samples = .{
                .unit0_before = lower + 1024,
                .unit1_before = lower + state.offset + position,
                .unit0_after = lower + 1024 + width,
                .unit1_after = lower + state.offset + width,
            };
            const result = decide(state, samples);
            if (width <= bracket_limit) {
                try expect_settling_retry(result, state.offset);
            } else {
                try std.testing.expectEqualDeep(Decision{ .state = state, .action = .inconclusive }, result);
            }
        }
    }
    var missing = samples_with_loss(5120, state.offset, .unit1, 1024);
    missing.unit1_after = missing_sample;
    try std.testing.expectEqualDeep(Decision{ .state = state, .action = .inconclusive }, decide(state, missing));
}

test "brackets near the half wrap are ambiguous and keep the old offset" {
    for ([_]Unit{ .unit0, .unit1 }) |unit| {
        const state: State = .{ .offset = 40, .phase = .settling };
        const loss: u52 = half_wrap - 64;
        const victim: u52 = (1 << 51) - 1;
        const base = if (unit == .unit0) victim else victim - state.offset;
        try std.testing.expectEqualDeep(Decision{ .state = state, .action = .inconclusive }, decide(state, samples_with_loss(base, state.offset, unit, loss)));
    }
}

test "a startup loss becomes the constant without turning time back, then either unit can be repaired" {
    var fold: @import("systimer_read.zig").State = .{};
    try std.testing.expectEqual(5120, fold.fold(5120));
    // Unit 0 clears bit 10 after its first read. Unit 1 was just
    // started and the later snapshots have spans of only 16 counts.
    try std.testing.expectEqual(5120, fold.fold(4096));
    const start = begin(.{
        .unit0_before = 5120,
        .unit1_before = 1032,
        .unit0_after = 5136,
        .unit1_after = 1048,
    }).?;
    try std.testing.expectEqual(.settling, start.phase);
    const confirmation = decide(start, .{
        .unit0_before = 5152,
        .unit1_before = 1064,
        .unit0_after = 5168,
        .unit1_after = 1080,
    });
    try std.testing.expectEqualDeep(Action.conclusive, confirmation.action);
    try std.testing.expectEqual(.watching, confirmation.state.phase);
    try std.testing.expectEqual(0 -% @as(u52, 4096), confirmation.state.offset);
    try std.testing.expectEqual(5168, fold.fold(5168));

    const count = 5120 + 8192;
    for ([_]Unit{ .unit0, .unit1 }) |unit| {
        const repaired = decide(confirmation.state, samples_with_loss(count, confirmation.state.offset, unit, 1024));
        try std.testing.expectEqualDeep(Action{ .load = unit }, repaired.action);
        const unit0 = count + 256;
        const unit1 = unit0 +% repaired.state.offset;
        const readback = decide(repaired.state, .{
            .unit0_before = unit0,
            .unit1_before = unit1 + 8,
            .unit0_after = unit0 + 16,
            .unit1_after = unit1 + 24,
        });
        try std.testing.expectEqualDeep(Action.conclusive, readback.action);
        try std.testing.expectEqual(confirmation.state, readback.state);
    }
}

const RepairModel = struct {
    count: [2]u52,
    victim: Unit,
    loss: u52,
    lost: bool = false,

    fn advance(self: *RepairModel, ticks: u52) void {
        for (&self.count) |*count| count.* +%= ticks;
    }

    fn lose(self: *RepairModel) void {
        self.count[@backingInt(self.victim)] -%= self.loss;
        self.lost = true;
    }

    fn bracket(self: *RepairModel, rand: std.Random, slow: bool, loss_inside: bool, try_to_hide_loss: bool) Samples {
        const caps = [_]u52{ 40, 120, if (slow) 1100 else 120 };
        var gaps: [3]u52 = undefined;
        for (&gaps) |*gap| gap.* = rand.intRangeAtMost(u52, 0, caps[rand.uintLessThan(usize, caps.len)]);
        if (loss_inside and try_to_hide_loss) {
            const total = self.loss + rand.intRangeAtMost(u52, 0, 200);
            gaps[0] = rand.intRangeAtMost(u52, 0, total);
            gaps[1] = total - gaps[0];
        }
        const loss_at = if (loss_inside) rand.intRangeAtMost(u52, 0, gaps[0] + gaps[1] + gaps[2]) else null;
        const sample_units = [_]usize{ 0, 1, 0, 1 };
        var values: [4]u52 = undefined;
        var time: u52 = 0;
        values[0] = self.count[0];
        for (gaps, sample_units[1..], values[1..]) |gap, unit, *value| {
            if (loss_at) |at| {
                if (!self.lost and at <= time + gap) {
                    self.advance(at - time);
                    self.lose();
                    self.advance(time + gap - at);
                } else self.advance(gap);
            } else self.advance(gap);
            time += gap;
            value.* = self.count[unit];
        }
        return .{ .unit0_before = values[0], .unit1_before = values[1], .unit0_after = values[2], .unit1_after = values[3] };
    }

    fn run(rand: std.Random, comptime use_fourth: bool) bool {
        const start = if (rand.boolean()) std.math.maxInt(u52) - rand.intRangeAtMost(u52, 0, 5000) else rand.int(u52);
        const offsets = [_]u52{ 0, 1024, 0 -% @as(u52, 1024), rand.int(u52) };
        var true_offset = offsets[rand.uintLessThan(usize, offsets.len)];
        var model: RepairModel = .{
            .count = .{ start, start +% true_offset },
            .victim = if (rand.boolean()) .unit0 else .unit1,
            .loss = if (rand.boolean())
                @as(u52, 1) << rand.intRangeAtMost(u6, 10, 50)
            else
                rand.intRangeLessThan(u52, 1024, half_wrap - 2000),
        };
        var state: State = .{
            .offset = true_offset +% @as(u52, @bitCast(rand.intRangeAtMost(i52, -128, 128))),
            .phase = if (rand.boolean()) .settling else .watching,
        };
        const try_to_hide_loss = rand.boolean();
        if (try_to_hide_loss) model.loss = rand.intRangeAtMost(u52, 1024, 1200);
        var loss_inside = try_to_hide_loss or rand.boolean();
        if (!loss_inside) model.lose();

        // The reference model tests startup only with the short losses. It
        // treats a loss already absorbed into the offset as part of startup.
        if (try_to_hide_loss and rand.intRangeLessThan(u8, 0, 10) < 3) {
            const samples = model.bracket(rand, true, true, true);
            const first = Bracket.measure(&samples, use_fourth) orelse return true;
            state = .{
                .offset = first.edge +% first.width / 2,
                .phase = .settling,
            };
            loss_inside = false;
            const actual = model.count[1] -% model.count[0];
            if (@abs(@as(i52, @bitCast(state.offset -% actual))) <= 300) true_offset = actual;
        }

        for (0..60) |attempt| {
            const during_attempt = attempt == 0 and loss_inside;
            const samples = model.bracket(rand, rand.boolean(), during_attempt, try_to_hide_loss);
            const decision = if (use_fourth) decide(state, samples) else decide_with_samples(state, samples, false);
            const actual = model.count[1] -% model.count[0];
            const error_from_true = @abs(@as(i52, @bitCast(actual -% true_offset)));
            const error_from_estimate = @abs(@as(i52, @bitCast(actual -% state.offset)));
            switch (decision.action) {
                .inconclusive => {},
                .conclusive => {
                    if (error_from_true > 600 and !during_attempt) return false;
                    if (error_from_true <= 600 and model.lost) {
                        const remaining = @abs(@as(i52, @bitCast(actual -% decision.state.offset)));
                        return remaining <= @as(u52, if (state.phase == .settling) 130 else 640);
                    }
                },
                .load => |unit| {
                    if (error_from_estimate <= 128 or unit != model.victim) return false;
                    if (rand.intRangeLessThan(u8, 0, 10) < 7) {
                        const loaded = switch (unit) {
                            .unit0 => model.count[1] -% state.offset,
                            .unit1 => model.count[0] +% state.offset,
                        };
                        model.advance(rand.intRangeAtMost(u52, 0, 100));
                        model.count[@backingInt(unit)] = loaded;
                    }
                },
            }
            state = decision.state;
            model.advance(rand.intRangeAtMost(u52, 0, 20_000));
        }
        return false;
    }
};

test "fixed-seed repair model rejects wrong repairs and detects the three-sample control" {
    var four = std.Random.DefaultPrng.init(2);
    var three = std.Random.DefaultPrng.init(2);
    var control_failures: usize = 0;
    for (0..12_000) |_| {
        try std.testing.expect(RepairModel.run(four.random(), true));
        if (!RepairModel.run(three.random(), false)) control_failures += 1;
    }
    try std.testing.expect(control_failures > 0);
}
