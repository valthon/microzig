//! Linear dependence between bursts of raw RNG words, for
//! `selftest_ieee802154_rng`.
//!
//! The RNG passes statistical tests with or without a noise source, so no test
//! of the words' distribution can tell the two apart. A generator without noise
//! still computes every word from its own state. If it is linear, as shift
//! registers and CRCs are, words read at fixed times are linear functions of
//! the state at the first read, and bursts from any number of moments span no
//! more dimensions than the state has bits, and one more if the function has a
//! constant term. Bits that come from outside between two reads add dimensions.
//!
//! What this cannot show: a nonlinear generator looks like noise, which the
//! negative control has to rule out; and a rank says how many directions the
//! outside bits reached, not how unpredictable they are.
const std = @import("std");
const Verdict = @import("timed_launch_verdict.zig").Verdict;

pub const words = 32;
pub const bursts = 512;
/// A control without a noise source spans at most this much. A generator with a
/// larger state leaves no room to see noise.
pub const control_limit = bursts / 2;
/// Dimensions that a state with a noise source has beyond its control: two
/// outside bits between each two reads of a burst, and two more.
pub const margin = 64;
/// Bursts beyond its rank that a set needs to show that it spans no more:
/// noise would leave this many random bursts dependent once in 2^32.
pub const surplus = 32;

pub const Burst = [words]u32;

/// A set of bursts, reduced to independent ones.
pub const Basis = struct {
    rows: [bursts]Burst = undefined,
    /// The bit that the row at the same index removes from every later burst.
    pivots: [bursts]u16 = undefined,
    rank: usize = 0,
    added: usize = 0,

    pub fn add(self: *Basis, burst: *const Burst) void {
        std.debug.assert(self.added < bursts);
        self.added += 1;
        const row = &self.rows[self.rank];
        row.* = burst.*;
        for (self.rows[0..self.rank], self.pivots[0..self.rank]) |*earlier, pivot| {
            if (row[pivot / 32] >> @intCast(pivot % 32) & 1 != 0) {
                for (row, earlier) |*word, other| word.* ^= other;
            }
        }
        for (row, 0..) |word, i| if (word != 0) {
            self.pivots[self.rank] = @intCast(i * 32 + @ctz(word));
            self.rank += 1;
            return;
        };
    }

    pub fn reading(self: *const Basis) Reading {
        return .{ .rank = self.rank, .bursts = self.added };
    }
};

pub const Reading = struct {
    rank: usize,
    /// The number of bursts that have this rank.
    bursts: usize,

    /// More bursts would not add to the rank.
    fn is_settled(self: Reading) bool {
        return self.bursts >= self.rank + surplus;
    }

    fn is_deficient(self: Reading) bool {
        return self.is_settled() and self.rank <= control_limit;
    }
};

/// The RNG without a source, before and after the states it is compared with.
pub const Control = struct {
    before: ?Reading = null,
    after: ?Reading = null,

    /// The most that the generator itself spans. Null unless both readings show
    /// the missing noise: then no other reading means anything.
    pub fn span(self: Control) ?usize {
        const before = self.before orelse return null;
        const after = self.after orelse return null;
        if (!before.is_deficient() or !after.is_deficient()) return null;
        return @max(before.rank, after.rank);
    }

    /// The control shows no noise, as it has to. A control that spans as much
    /// as noise would is not a driver's failure: the test cannot decide.
    pub fn verdict(self: Control) Verdict {
        return .of(false, self.span() != null);
    }

    /// Whether outside bits reached the RNG in the state of `reading`.
    pub fn judge(self: Control, reading: ?Reading) Verdict {
        const base = self.span() orelse return .no_verdict;
        const measured = reading orelse return .no_verdict;
        const noisy = measured.rank >= base + margin;
        return .of(!noisy and measured.is_settled(), noisy);
    }
};

/// The times of a burst's reads after its first alignment, in CPU cycles.
/// Bursts with different times are different functions of the state, so a set
/// holds one pattern only.
pub const Times = [words]u32;

/// The pattern that most of `candidates` have, and how many have it.
pub fn usual(candidates: []const Times) struct { *const Times, usize } {
    var best: *const Times = &candidates[0];
    var best_count: usize = 0;
    for (candidates) |*candidate| {
        var count: usize = 0;
        for (candidates) |*other| count += @intFromBool(std.mem.eql(u32, candidate, other));
        if (count > best_count) {
            best = candidate;
            best_count = count;
        }
    }
    return .{ best, best_count };
}

/// A shift register with 128 bits of state, clocked `steps` times per word.
const Model = struct {
    state: u128,
    steps: u32,
    noise: ?std.Random = null,

    fn burst(self: *Model) Burst {
        var out: Burst = undefined;
        for (&out) |*word| {
            for (0..self.steps) |_| {
                // x^128 + x^7 + x^2 + x + 1 is primitive.
                const carry: u1 = @truncate(self.state >> 127);
                self.state = self.state << 1 ^ if (carry == 1) @as(u128, 0x87) else 0;
            }
            if (self.noise) |random| self.state ^= random.int(u8);
            word.* = @truncate(self.state >> 40);
        }
        return out;
    }

    fn rank(self: *Model, basis: *Basis, gap: u32) usize {
        basis.* = .{};
        for (0..bursts) |i| {
            // Bursts start at arbitrary moments.
            self.steps = 1;
            for (0..i % 5) |_| _ = self.burst();
            self.steps = gap;
            basis.add(&self.burst());
        }
        return basis.reading().rank;
    }
};

var test_basis: Basis = undefined;

test "a shift register spans its state and noise spans more" {
    var prng: std.Random.DefaultPrng = .init(1);
    var quiet: Model = .{ .state = 0x1234_5678_9abc, .steps = 1 };
    const control = quiet.rank(&test_basis, 37);
    try std.testing.expect(control <= 128);
    // Its words look random: half of their bits are set.
    var ones: usize = 0;
    for (0..64) |_| for (quiet.burst()) |word| {
        ones += @popCount(word);
    };
    try std.testing.expect(@abs(@as(i64, @intCast(ones)) - 32 * 1024) < 1024);
    // The slowest source, the SAR ADC, gives about eight bits in a long
    // interval between two reads.
    var noisy: Model = .{ .state = 0x1234_5678_9abc, .steps = 1, .noise = prng.random() };
    const measured = noisy.rank(&test_basis, 37);
    const quiet_reading: Reading = .{ .rank = control, .bursts = bursts };
    const readings: Control = .{ .before = quiet_reading, .after = quiet_reading };
    try std.testing.expectEqual(.pass, readings.judge(.{ .rank = measured, .bursts = bursts }));
    try std.testing.expectEqual(.fail, readings.judge(quiet_reading));
}

test "dependent and empty bursts add no rank" {
    var basis: Basis = .{};
    var a: Burst = @splat(0);
    a[0] = 0b0110;
    var b: Burst = @splat(0);
    b[0] = 0b0100;
    b[31] = 0x8000_0000;
    var sum: Burst = undefined;
    for (&sum, a, b) |*word, x, y| word.* = x ^ y;
    for ([_]Burst{ a, b, sum, @splat(0), b }) |burst| basis.add(&burst);
    try std.testing.expectEqual(2, basis.rank);
    try std.testing.expectEqual(5, basis.reading().bursts);
}

test "independent bursts fill the basis" {
    var prng: std.Random.DefaultPrng = .init(2);
    test_basis = .{};
    for (0..bursts) |_| {
        var burst: Burst = undefined;
        prng.random().bytes(std.mem.asBytes(&burst));
        test_basis.add(&burst);
    }
    try std.testing.expectEqual(bursts, test_basis.reading().rank);
}

test "nothing is decided without two controls that show the missing noise" {
    const low: Reading = .{ .rank = 64, .bursts = 64 + surplus };
    const high: Reading = .{ .rank = bursts, .bursts = bursts };
    for ([_]Control{
        .{},
        .{ .before = low },
        .{ .after = low },
        .{ .before = high, .after = low },
        .{ .before = low, .after = high },
        .{ .before = low, .after = .{ .rank = control_limit + 1, .bursts = bursts } },
        // Too few bursts to know what they span.
        .{ .before = low, .after = .{ .rank = 0, .bursts = 0 } },
        .{ .before = low, .after = .{ .rank = 64, .bursts = 64 + surplus - 1 } },
    }) |control| {
        try std.testing.expectEqual(.no_verdict, control.verdict());
        try std.testing.expectEqual(.no_verdict, control.judge(high));
        try std.testing.expectEqual(.no_verdict, control.judge(low));
    }
    const control: Control = .{ .before = low, .after = .{ .rank = 70, .bursts = bursts } };
    try std.testing.expectEqual(.pass, control.verdict());
    try std.testing.expectEqual(.no_verdict, control.judge(null));
    try std.testing.expectEqual(.fail, control.judge(.{ .rank = 70 + margin - 1, .bursts = bursts }));
    try std.testing.expectEqual(.no_verdict, control.judge(.{ .rank = 70, .bursts = 70 + surplus - 1 }));
    // Noise shows without a full set.
    try std.testing.expectEqual(.pass, control.judge(.{ .rank = 70 + margin, .bursts = 70 + margin }));
}

test "the usual pattern is the most frequent one" {
    const a: Times = @splat(1);
    const b: Times = @splat(2);
    const pattern, const count = usual(&.{ a, b, b, a, b });
    try std.testing.expectEqual(b, pattern.*);
    try std.testing.expectEqual(3, count);
    try std.testing.expectEqual(a, usual(&.{a})[0].*);
}
