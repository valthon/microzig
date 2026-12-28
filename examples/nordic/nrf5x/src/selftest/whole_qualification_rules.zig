//! The rules of the KAT image's whole-multiplication qualification that need no board: the
//! routes and harvest states each operation is timed on, the counts each counted pass must show,
//! and the verdicts (docs/design/nrf-cc310.md, Test plan, Whole multiplication qualification).
const std = @import("std");
const P256 = std.crypto.ecc.P256;
const welch = @import("welch.zig");

/// Calls the qualification times on every route, the rows of the expected-count table.
pub const Operation = enum { generator_mul, sign, peer_mul, ecdh_shared, verify, muladd };
pub const Route = enum { whole, steps, software };
/// The step route's harvest state in a build whose TRNG mode is not `.off`.
pub const Harvest = enum { none, drained, full };
pub const Variant = struct { route: Route, harvest: Harvest = .none };

/// Rounds per operation: each draws new inputs and times every variant on them.
pub const rounds = 4;
/// David's decision, Open question 10.
pub const pairs_per_class = 256;
/// The harvest buffer of the driver (`port/nordic/nrf5x/src/hal/cc310/trng.zig:88`).
pub const harvest_buffer_len = 32;
/// Attempts at a drained-state call that shows a harvest before the state has no sample.
pub const harvest_attempts = 4;

/// The variants of one round, in the order they run: the software reference first, so every
/// hardware result is compared with it.
pub fn variants(comptime trng_on: bool) []const Variant {
    return if (trng_on) &.{
        .{ .route = .software },
        .{ .route = .whole },
        .{ .route = .steps, .harvest = .drained },
        .{ .route = .steps, .harvest = .full },
    } else &.{
        .{ .route = .software },
        .{ .route = .whole },
        .{ .route = .steps },
    };
}

/// What a counted pass ran: whole multiplications per mode and point-hook calls.
pub const Counts = struct { secret: u32 = 0, public: u32 = 0, hooks: u32 = 0 };
pub const Expect = enum { hooks_only, one_secret, one_public, nothing };

pub fn expected(operation: Operation, route: Route) Expect {
    return switch (route) {
        .software => .nothing,
        .steps => .hooks_only,
        .whole => switch (operation) {
            .generator_mul, .sign => .hooks_only,
            // The multiply-add's peer term is the one term taken; its generator term and the
            // sum run in the hardware-free software copy.
            .peer_mul, .ecdh_shared, .muladd => .one_secret,
            .verify => .one_public,
        },
    };
}

pub fn counts_match(expect: Expect, counts: Counts) bool {
    return switch (expect) {
        .hooks_only => counts.secret == 0 and counts.public == 0 and counts.hooks != 0,
        .one_secret => counts.secret == 1 and counts.public == 0 and counts.hooks == 0,
        .one_public => counts.secret == 0 and counts.public == 1 and counts.hooks == 0,
        .nothing => counts.secret == 0 and counts.public == 0 and counts.hooks == 0,
    };
}

/// The driver's harvest counters around one call (`trng.zig:35-50`).
pub const Harvested = struct {
    started: u32 = 0,
    harvested: u32 = 0,
    not_ready: u32 = 0,
    skipped_full: u32 = 0,
    buffered: u8 = 0,
};

pub const Judgement = enum { sample, retake, fail };

/// A row that expects no point hook runs no step bracket, so no harvest counter may move in
/// it. The drained state must show a harvest and is taken again when it shows none; the full
/// state must start full, harvest nothing and skip at least one bracket for the full buffer.
pub fn judge_harvest(expect: Expect, harvest: Harvest, before: Harvested, after: Harvested) Judgement {
    if (expect != .hooks_only) {
        const moved = after.started != before.started or after.harvested != before.harvested or
            after.not_ready != before.not_ready or after.skipped_full != before.skipped_full;
        return if (moved) .fail else .sample;
    }
    return switch (harvest) {
        .none => .sample,
        .drained => if (before.buffered == 0 and after.harvested > before.harvested) .sample else .retake,
        .full => if (before.buffered == harvest_buffer_len and after.harvested == before.harvested and
            after.skipped_full > before.skipped_full) .sample else .fail,
    };
}

/// Fail the call before considering any retake of a timing sample.
pub fn judge_call(rc: c_int, faulted: bool, reseeded: bool, retaken: bool) enum { fault, call_error, sample, retake, reseed_again } {
    if (faulted) return .fault;
    if (rc != 0) return .call_error;
    if (!reseeded) return .sample;
    return if (retaken) .reseed_again else .retake;
}

pub fn stack_rng(comptime draw: anytype, buffer: [*c]u8, len: usize) c_int {
    return draw(buffer, @intCast(len));
}

test "stack RNG forwards draw status and request length" {
    const fake = struct {
        fn draw(buffer: [*c]u8, len: u16) c_int {
            buffer[0] = @intCast(len);
            return 7;
        }
    };
    var byte: u8 = 0;
    try std.testing.expectEqual(7, stack_rng(fake.draw, &byte, 42));
    try std.testing.expectEqual(42, byte);
}

/// The timed calls of one route, in DWT cycles.
pub const Figure = struct {
    samples: u32 = 0,
    min: u32 = std.math.maxInt(u32),
    max: u32 = 0,

    pub fn add(self: *Figure, cycles: u32) void {
        self.samples += 1;
        self.min = @min(self.min, cycles);
        self.max = @max(self.max, cycles);
    }
};

/// The whole route is faster when its largest timed call is below the smallest of the route
/// it is compared with. A figure with no samples decides nothing.
pub fn faster(whole: Figure, other: Figure) bool {
    return whole.samples != 0 and other.samples != 0 and whole.max < other.min;
}

/// DWT cycles at 64 MHz, rounded up to a whole microsecond.
pub fn cycles_to_us(cycles: u32) u32 {
    return std.math.divCeil(u32, cycles, 64) catch unreachable;
}

/// The whole-call t-test classes (Constant time, the `secret` check).
pub const Class = enum { scalar_one, scalar_n_minus_one, low_weight, high_weight, point };

/// The fixed scalar of a scalar class, big-endian; the point class has none.
pub fn fixed_scalar(class: Class) ?[32]u8 {
    var bytes: [32]u8 = @splat(0);
    switch (class) {
        .scalar_one => bytes[31] = 1,
        .scalar_n_minus_one => {
            std.mem.writeInt(u256, &bytes, P256.scalar.field_order - 1, .big);
        },
        // One set bit above bit 0: bit 128.
        .low_weight => bytes[15] = 1,
        // Every bit but bit 255 set: 2^255 - 1 is below n.
        .high_weight => {
            bytes = @splat(0xff);
            bytes[0] = 0x7f;
        },
        .point => return null,
    }
    return bytes;
}

/// One class's samples, index 0 the fixed side and 1 the random side, from the same calls: the
/// provider interval of the timed passes, from the entry of `mbedtls_ecp_mul` to its return,
/// and the inner `run` interval of the counted passes.
pub const ClassTimes = struct {
    provider: [2]welch.Stats = @splat(.{}),
    inner: [2]welch.Stats = @splat(.{}),
};

pub const ClassVerdict = struct {
    /// Welch t of the provider interval: the verdict.
    t: f64,
    /// Welch t of the `run` interval: printed, no verdict.
    inner_t: f64,
    passes: bool,
};

/// A class passes when the provider interval, everything this tree's code does for the call,
/// shows no difference between its sides: |t| below the threshold. The sign of the difference
/// is not compared with anything, so a difference either way fails (Constant time).
pub fn judge_class(times: ClassTimes) ClassVerdict {
    const t = welch.Stats.welch(times.provider[0], times.provider[1]);
    return .{
        .t = t,
        .inner_t = welch.Stats.welch(times.inner[0], times.inner[1]),
        .passes = @abs(t) < welch.threshold,
    };
}

/// Samples of one side: `base` plus a jitter of 0 to 6 cycles, or `base` alone when flat.
fn side(base: u32, flat: bool) welch.Stats {
    var stats: welch.Stats = .{};
    for (0..64) |i| stats.add(base + if (flat) 0 else @as(u32, @intCast(i % 7)));
    return stats;
}

fn class_times(provider_fixed: u32, inner_fixed: u32) ClassTimes {
    return .{
        .provider = .{ side(provider_fixed, false), side(1000, false) },
        .inner = .{ side(inner_fixed, false), side(800, false) },
    };
}

test "a secret class passes with no difference in the provider interval" {
    const verdict = judge_class(class_times(1000, 800));
    try std.testing.expect(verdict.passes);
    try std.testing.expectApproxEqAbs(0, verdict.t, 1e-9);
    try std.testing.expectApproxEqAbs(0, verdict.inner_t, 1e-9);
}

test "a difference in the provider interval outside `run` fails the class" {
    const verdict = judge_class(class_times(1100, 800));
    try std.testing.expect(@abs(verdict.inner_t) < welch.threshold);
    try std.testing.expect(verdict.t >= welch.threshold);
    try std.testing.expect(!verdict.passes);
}

test "a difference of either sign fails the class" {
    // The fixed side faster by 100 cycles: the shape a leak takes when it is opposite in sign to
    // a shift the class shows elsewhere.
    const verdict = judge_class(class_times(900, 800));
    try std.testing.expect(verdict.t <= -welch.threshold);
    try std.testing.expect(!verdict.passes);
}

test "a difference inside `run` fails through the provider interval it lies in" {
    const leak: ClassTimes = .{
        .provider = .{ side(1100, false), side(1000, false) },
        .inner = .{ side(900, false), side(800, false) },
    };
    try std.testing.expect(!judge_class(leak).passes);
    // The inner t is printed only: a provider interval with no difference passes whatever it is.
    const verdict = judge_class(class_times(1000, 900));
    try std.testing.expect(@abs(verdict.inner_t) >= welch.threshold);
    try std.testing.expect(verdict.passes);
}

test "degenerate variance decides by the difference alone" {
    const flat: ClassTimes = .{
        .provider = .{ side(1000, true), side(1000, true) },
        .inner = .{ side(800, true), side(800, true) },
    };
    try std.testing.expect(judge_class(flat).passes);
    var raised = flat;
    raised.provider[0] = side(1001, true);
    try std.testing.expectEqual(std.math.inf(f64), judge_class(raised).t);
    try std.testing.expect(!judge_class(raised).passes);
    var lowered = flat;
    lowered.provider[0] = side(999, true);
    try std.testing.expectEqual(-std.math.inf(f64), judge_class(lowered).t);
    try std.testing.expect(!judge_class(lowered).passes);
    var single = flat;
    single.provider[1] = .{};
    single.provider[1].add(1000);
    try std.testing.expect(std.math.isNan(judge_class(single).t));
    try std.testing.expect(!judge_class(single).passes);
}

test "every counted pass has the count its row expects" {
    const hooks: Counts = .{ .hooks = 9 };
    const secret: Counts = .{ .secret = 1 };
    const public: Counts = .{ .public = 1 };
    for (std.enums.values(Operation)) |operation| {
        try std.testing.expect(counts_match(expected(operation, .steps), hooks));
        try std.testing.expect(counts_match(expected(operation, .software), .{}));
        try std.testing.expect(!counts_match(expected(operation, .software), hooks));
    }
    try std.testing.expect(counts_match(expected(.peer_mul, .whole), secret));
    try std.testing.expect(counts_match(expected(.ecdh_shared, .whole), secret));
    try std.testing.expect(counts_match(expected(.muladd, .whole), secret));
    try std.testing.expect(!counts_match(expected(.muladd, .whole), .{ .secret = 1, .hooks = 1 }));
    try std.testing.expect(!counts_match(expected(.peer_mul, .whole), .{ .secret = 1, .hooks = 1 }));
    try std.testing.expect(counts_match(expected(.verify, .whole), public));
    try std.testing.expect(!counts_match(expected(.verify, .whole), secret));
    for ([_]Operation{ .generator_mul, .sign }) |operation| {
        try std.testing.expect(counts_match(expected(operation, .whole), hooks));
        try std.testing.expect(!counts_match(expected(operation, .whole), .{ .hooks = 9, .secret = 1 }));
    }
}

test "the step route is timed in both harvest states only with the TRNG on" {
    var drained = false;
    var full = false;
    for (variants(true)) |variant| {
        if (variant.route != .steps) try std.testing.expectEqual(.none, variant.harvest);
        drained = drained or variant.harvest == .drained;
        full = full or variant.harvest == .full;
    }
    try std.testing.expect(drained and full);
    for (variants(false)) |variant| try std.testing.expectEqual(.none, variant.harvest);
    try std.testing.expectEqual(.software, variants(true)[0].route);
    try std.testing.expectEqual(.software, variants(false)[0].route);
}

test "harvest evidence of a timed call" {
    const quiet: Harvested = .{ .started = 3, .harvested = 2 };
    try std.testing.expectEqual(.sample, judge_harvest(.one_secret, .none, quiet, quiet));
    try std.testing.expectEqual(.fail, judge_harvest(.one_secret, .none, quiet, .{ .started = 4, .harvested = 2 }));
    try std.testing.expectEqual(.fail, judge_harvest(.nothing, .none, quiet, .{ .started = 3, .harvested = 2, .skipped_full = 1 }));
    try std.testing.expectEqual(.sample, judge_harvest(.hooks_only, .drained, .{}, .{ .harvested = 1 }));
    try std.testing.expectEqual(.retake, judge_harvest(.hooks_only, .drained, .{}, .{}));
    try std.testing.expectEqual(.retake, judge_harvest(.hooks_only, .drained, .{ .buffered = 4 }, .{ .harvested = 1 }));
    const full: Harvested = .{ .buffered = harvest_buffer_len };
    try std.testing.expectEqual(.sample, judge_harvest(.hooks_only, .full, full, .{ .skipped_full = 2 }));
    try std.testing.expectEqual(.fail, judge_harvest(.hooks_only, .full, full, .{ .skipped_full = 2, .harvested = 1 }));
    try std.testing.expectEqual(.fail, judge_harvest(.hooks_only, .full, full, .{}));
    try std.testing.expectEqual(.fail, judge_harvest(.hooks_only, .full, .{ .buffered = 31 }, .{ .skipped_full = 1 }));
}

test "a reseeded call is taken again once" {
    try std.testing.expectEqual(.sample, judge_call(0, false, false, false));
    try std.testing.expectEqual(.retake, judge_call(0, false, true, false));
    try std.testing.expectEqual(.reseed_again, judge_call(0, false, true, true));
    try std.testing.expectEqual(.sample, judge_call(0, false, false, true));
}

test "the whole route must beat every timed call of the other route" {
    var whole: Figure = .{};
    var steps: Figure = .{};
    try std.testing.expect(!faster(whole, steps));
    whole.add(100);
    try std.testing.expect(!faster(whole, steps));
    steps.add(150);
    steps.add(101);
    try std.testing.expect(faster(whole, steps));
    whole.add(101);
    try std.testing.expect(!faster(whole, steps));
    try std.testing.expectEqual(2, cycles_to_us(65));
    try std.testing.expectEqual(1, cycles_to_us(64));
}

test "fixed scalars are in range and have the class's weight" {
    const n = P256.scalar.field_order;
    for (std.enums.values(Class)) |class| {
        const bytes = fixed_scalar(class) orelse continue;
        const value = std.mem.readInt(u256, &bytes, .big);
        try std.testing.expect(value != 0 and value < n);
        switch (class) {
            .scalar_one => try std.testing.expectEqual(1, value),
            .scalar_n_minus_one => try std.testing.expectEqual(n - 1, value),
            .low_weight => try std.testing.expect(@popCount(value) == 1 and value > 1),
            .high_weight => try std.testing.expectEqual(255, @popCount(value)),
            .point => unreachable,
        }
    }
    try std.testing.expectEqual(null, fixed_scalar(.point));
}

test "faults and nonzero status take precedence over timing retakes" {
    try std.testing.expectEqual(.fault, judge_call(0, true, true, false));
    try std.testing.expectEqual(.fault, judge_call(7, true, true, false));
    try std.testing.expectEqual(.call_error, judge_call(7, false, true, false));
}
