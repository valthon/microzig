//! The rules of the ECC KAT image's feasibility modes (docs/design/esp-ecc-blinding.md, Evidence,
//! F) that need no board: the two modes and their parts, the classes and their fixed scalars, the
//! pair counts, Welch's t of the first and second order from streamed moments with its degenerate
//! case, the cropped statistic, the gates' verdicts, the positive controls' delay and its keying,
//! G3's A/A steps, the controls' delay sweeps, the pass, and the secret qualification's
//! configurations and verdict. `build.zig` imports this file and its `test` step runs the tests
//! below.
const std = @import("std");
const kat_rules = @import("ecc_kat_rules.zig");
const P256 = std.crypto.ecc.P256;

/// |t| at or over this is a timing difference between the two sides (the CC310's threshold,
/// docs/design/nrf-cc310.md, Constant time).
pub const threshold = 4.5;
/// Interleaved fixed-and-random pairs of each G2 series and each F1 class (the CC310's count), and
/// the calibration batch of G3's cropped statistic.
pub const pairs = 256;

/// The images: `main` runs G2, G3, F1, F3 and the Q-window wipe check; `f2` runs F2 and its
/// control, which alone take longer than the rest (docs/design/esp-ecc-blinding.md, F);
/// `qualify` is the secret qualification of a key: G2, G3, F1 and the Q-window check on each
/// one-call configuration's path, then per configuration F2, its control, F3 and the secret
/// holds, and each configuration's `secret_max_us`
/// (docs/design/esp-ecc-blinding.md, Evidence, Qualification, per key).
pub const Mode = enum { main, f2, qualify };

/// How a secret request drives the engine, the secret policies a qualification can measure
/// (docs/design/esp-ecc-blinding.md, Secret policy): `blinded` alone, `blinded_secure` with the
/// H2's `SECURITY_MODE` set in both calls (decision 2; H2 TRM v1.2 §20.4.3), or `secure_only`,
/// one call in that mode given the scalar. `none` has no configuration: F1 is its measurement.
pub const Config = enum {
    blinded,
    blinded_secure,
    secure_only,

    /// The configuration sets the H2's security mode, which the C6 and an H2 before 1.2 lack.
    pub fn security_mode(self: Config) bool {
        return self != .blinded;
    }

    /// The engine is given the scalar in one call, unblinded: the qualification adds F1 and the
    /// Q-window wipe on its path.
    pub fn one_call(self: Config) bool {
        return self == .secure_only;
    }

    /// The path calls `p256_ct.blind_prepare`, the interval Gate G3 times and G2's Prepare
    /// series count. `hal.ecc.multiply_blinded` and `multiply_blinded_security_mode` run
    /// `p256_ct.Blinded.run`, whose draw calls it; `multiply_secure_only` runs
    /// `p256_ct.Direct.run`, which calls `scalar_check` and the scrub and nothing else of the
    /// core (modules/p256-ct/src/blinded.zig). Every path's product goes through the bridge's
    /// curve check, `on_curve`, which G2's point series counts. G1 is the host gate and covers
    /// every path: its callers list names `blind_prepare` under the draw, and `scalar_check`
    /// under both `g1_multiply_blinded` and `g1_multiply_direct` (modules/p256-ct/build.zig).
    pub fn prepares(self: Config) bool {
        return switch (self) {
            .blinded, .blinded_secure => true,
            .secure_only => false,
        };
    }
};

/// The configurations of an image's comma-separated `ecc_configs` build option, in its order,
/// each named once; a qualification measures them interleaved pair by pair on the same inputs.
pub fn parse_configs(comptime list: []const u8) []const Config {
    comptime {
        var parsed: []const Config = &.{};
        var names = std.mem.splitScalar(u8, list, ',');
        while (names.next()) |name| {
            const setting = std.meta.stringToEnum(Config, name) orelse
                @compileError("ecc_configs: no configuration named '" ++ name ++ "'");
            for (parsed) |earlier| if (earlier == setting) @compileError("ecc_configs: '" ++ name ++ "' twice");
            parsed = parsed ++ .{setting};
        }
        const result = parsed[0..parsed.len].*;
        return &result;
    }
}

/// Pairs of each G3 series. Set for bench #18 from a fit that took each control step's t to have
/// unit variance, which G3's noise does not give (docs/design/esp-ecc-blinding.md, G3, Pair
/// count); kept, and no power is claimed for it. Bench #18 detected the smallest step, 4 cycles,
/// at this count.
pub const g3_pairs = 16640;
/// F2's noise in cycles squared, the sum of the two sides' variances: the upper end of the interval
/// that `scripts/ecc_feasibility_power.py` fits to bench #17's F2 control steps, taking each t to
/// have unit variance about its expectation (an assumption that script states and does not test).
pub const f2_design_noise = 540e6;
/// F2's control target in cycles of delay.
pub const f2_control_target_cycles = 4096;
/// Pairs of each F2 class and control step: the fewest multiple of 256 whose expected first-order
/// t at the target is `threshold + power_z` at `f2_design_noise`.
pub const f2_pairs = 5120;
/// One-sided 95% normal quantile: the expected t at which a test of unit-variance t detects with
/// 95% probability.
pub const power_z = 1.645;
/// F2 compares both products of one pair in this many with software's; the counted and timed
/// products of every sample are compared with each other.
pub const f2_software_every = 16;

/// The first-order t a control is expected to reach after `n` pairs: it adds `delta` cycles when
/// bit 0 of k is set, always on the fixed side and on half the random side, so the means differ
/// by delta/2 and the random side gains delta²/4 of variance; `noise` is the sides' base variance
/// sum.
pub fn expected_t(delta: f64, noise: f64, n: f64) f64 {
    return (delta / 2) / @sqrt((noise + delta * delta / 4) / n);
}

/// The CC310's whole-call classes: four fixed scalars against random scalars on one point, and
/// one fixed point against fresh points with random scalars on both sides.
pub const Class = enum { scalar_one, scalar_n_minus_one, low_weight, high_weight, point };

/// What a class is timed through: `engine` is `hal.ecc.multiply` alone (F1), `whole` the whole
/// `mbedtls_ecp_mul` call on the blinded path (F2).
pub const Stage = enum { engine, whole };

/// The fixed scalar of a scalar class, big-endian; the point class has none. F1 takes 2 where
/// the class says 1 (the design's F1).
pub fn fixed_scalar(stage: Stage, class: Class) ?[32]u8 {
    var bytes: [32]u8 = @splat(0);
    switch (class) {
        .scalar_one => bytes[31] = if (stage == .engine) 2 else 1,
        .scalar_n_minus_one => std.mem.writeInt(u256, &bytes, P256.scalar.field_order - 1, .big),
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

/// The name a line prints for a class at a stage.
pub fn class_name(stage: Stage, class: Class) []const u8 {
    return if (stage == .engine and class == .scalar_one) "scalar_two" else @tagName(class);
}

/// Count, mean and sum of squared deviations (Welford).
pub const Moments = struct {
    count: u32 = 0,
    mean: f64 = 0,
    squared: f64 = 0,

    pub fn add(self: *Moments, value: f64) void {
        self.count += 1;
        const delta = value - self.mean;
        self.mean += delta / @as(f64, @floatFromInt(self.count));
        self.squared += delta * (value - self.mean);
    }

    fn variance_over_n(self: Moments) f64 {
        const n: f64 = @floatFromInt(self.count);
        return self.squared / ((n - 1) * n);
    }
};

/// The samples' moments, or with `centred` the moments of each sample's squared distance from
/// the samples' mean: dudect's second-order test, which sees a difference in spread.
pub fn moments(samples: []const u32, centred: bool) Moments {
    var first: Moments = .{};
    for (samples) |s| first.add(@floatFromInt(s));
    if (!centred) return first;
    var second: Moments = .{};
    for (samples) |s| {
        const d = @as(f64, @floatFromInt(s)) - first.mean;
        second.add(d * d);
    }
    return second;
}

/// A side's count, mean and central moments up to the fourth, updated one sample at a time
/// (Pébay, "Formulas for robust, one-pass parallel computation of covariances and arbitrary-order
/// statistical moments", Sandia SAND2008-6212, 2008), so that both orders of t need no stored
/// samples; and its smallest and largest samples.
pub const Stream = struct {
    count: u32 = 0,
    mean: f64 = 0,
    m2: f64 = 0,
    m3: f64 = 0,
    m4: f64 = 0,
    min: u32 = std.math.maxInt(u32),
    max: u32 = 0,

    pub fn add(self: *Stream, sample: u32) void {
        const value: f64 = @floatFromInt(sample);
        const n1: f64 = @floatFromInt(self.count);
        self.count += 1;
        const n: f64 = @floatFromInt(self.count);
        const delta = value - self.mean;
        const delta_n = delta / n;
        const delta_n2 = delta_n * delta_n;
        const term = delta * delta_n * n1;
        self.mean += delta_n;
        self.m4 += term * delta_n2 * (n * n - 3 * n + 3) + 6 * delta_n2 * self.m2 - 4 * delta_n * self.m3;
        self.m3 += term * delta_n * (n - 2) - 3 * delta_n * self.m2;
        self.m2 += term;
        self.min = @min(self.min, sample);
        self.max = @max(self.max, sample);
    }

    /// The samples' variance (n - 1 in the denominator), NaN below two samples.
    pub fn variance(self: Stream) f64 {
        if (self.count < 2) return std.math.nan(f64);
        return self.m2 / @as(f64, @floatFromInt(self.count - 1));
    }

    /// The samples' moments, as `moments(samples, false)`.
    pub fn first(self: Stream) Moments {
        return .{ .count = self.count, .mean = self.mean, .squared = self.m2 };
    }

    /// The moments of each sample's squared distance from the side's mean, as
    /// `moments(samples, true)`: mean m2/n, squared deviations m4 - m2²/n, which rounding may take
    /// just below zero.
    pub fn second(self: Stream) Moments {
        if (self.count == 0) return .{};
        const n: f64 = @floatFromInt(self.count);
        return .{ .count = self.count, .mean = self.m2 / n, .squared = @max(0, self.m4 - self.m2 * self.m2 / n) };
    }
};

/// Welch's t of two sides, and whether it is degenerate: both sides without spread, so that t
/// would be 0/0 or a difference over zero. A degenerate t compares the means exactly (every
/// sample of a side without spread equals its mean, which the moments then hold exactly): equal
/// means give 0, which passes, and unequal ones an infinity in their own direction, which
/// detects. A side with fewer than two samples gives NaN, which no threshold comparison passes
/// (as the CC310's `welch.zig`).
pub const Welch = struct {
    t: f64,
    degenerate: bool,

    pub fn of(a: Moments, b: Moments) Welch {
        if (a.count < 2 or b.count < 2) return .{ .t = std.math.nan(f64), .degenerate = false };
        const difference = a.mean - b.mean;
        if (a.squared == 0 and b.squared == 0) return .{
            .t = if (difference == 0) 0 else std.math.copysign(std.math.inf(f64), difference),
            .degenerate = true,
        };
        return .{ .t = difference / @sqrt(a.variance_over_n() + b.variance_over_n()), .degenerate = false };
    }
};

pub fn welch(a: Moments, b: Moments) f64 {
    return Welch.of(a, b).t;
}

/// First- and second-order t of the fixed side against the random side, each with whether it is
/// degenerate (`Welch`).
pub const Ts = struct {
    t1: f64,
    t2: f64,
    degenerate1: bool = false,
    degenerate2: bool = false,

    fn of_welch(first: Welch, second: Welch) Ts {
        return .{ .t1 = first.t, .t2 = second.t, .degenerate1 = first.degenerate, .degenerate2 = second.degenerate };
    }

    pub fn of(fixed: []const u32, random: []const u32) Ts {
        return of_welch(
            Welch.of(moments(fixed, false), moments(random, false)),
            Welch.of(moments(fixed, true), moments(random, true)),
        );
    }

    pub fn of_streams(fixed: Stream, random: Stream) Ts {
        return of_welch(Welch.of(fixed.first(), random.first()), Welch.of(fixed.second(), random.second()));
    }

    /// The two orders as printed fields, `<prefix>t1` and `<prefix>t2`.
    pub fn fields(self: Ts, comptime prefix: []const u8) [2]Field {
        return .{
            .{ .name = prefix ++ "t1", .t = self.t1, .degenerate = self.degenerate1 },
            .{ .name = prefix ++ "t2", .t = self.t2, .degenerate = self.degenerate2 },
        };
    }

    /// No difference in either order. NaN does not pass.
    pub fn passes(self: Ts) bool {
        return @abs(self.t1) < threshold and @abs(self.t2) < threshold;
    }

    /// A difference in either order: what a positive control and F1 must show.
    pub fn detects(self: Ts) bool {
        return @abs(self.t1) >= threshold or @abs(self.t2) >= threshold;
    }
};

/// One order of t as a line prints it (`{f}`): `<name>=<t>`, or for a degenerate t, in place of
/// the 0 or infinity it holds, `<name>_degenerate=true <name>_means_equal=<bool>`.
pub const Field = struct {
    name: []const u8,
    t: f64,
    degenerate: bool,

    pub fn format(self: Field, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.degenerate) {
            try writer.print("{s}_degenerate=true {s}_means_equal={}", .{ self.name, self.name, self.t == 0 });
        } else {
            try writer.print("{s}={d:.2}", .{ self.name, self.t });
        }
    }
};

/// G3's cropped statistic (dudect: Reparaz, Balasch and Verbauwhede, "Dude, is my code constant
/// time?", DATE 2017, its post-processing step): the same t over only the samples at or below a
/// percentile of a calibration batch, which drops the rare long samples an event outside the code
/// under test adds. One pre-set percentile; a sample equal to the threshold is kept, so a side
/// whose samples are all equal keeps them all.
pub const crop_percentile = 90;

/// The `crop_percentile`th of the calibration batch, both sides pooled into `scratch`.
pub fn crop_threshold(fixed: []const u32, random: []const u32, scratch: []u32) u32 {
    std.debug.assert(scratch.len == fixed.len + random.len and scratch.len != 0);
    @memcpy(scratch[0..fixed.len], fixed);
    @memcpy(scratch[fixed.len..], random);
    std.mem.sort(u32, scratch, {}, std.sort.asc(u32));
    return scratch[(scratch.len * crop_percentile + 99) / 100 - 1];
}

/// Two streams of one side pair: every sample, and those at or below the crop threshold.
pub const Sides = struct {
    fixed: Stream = .{},
    random: Stream = .{},
    fixed_cropped: Stream = .{},
    random_cropped: Stream = .{},

    pub fn add(self: *Sides, fixed: bool, sample: u32, crop: u32) void {
        if (fixed) self.fixed.add(sample) else self.random.add(sample);
        if (sample > crop) return;
        if (fixed) self.fixed_cropped.add(sample) else self.random_cropped.add(sample);
    }

    pub fn raw(self: Sides) Ts {
        return Ts.of_streams(self.fixed, self.random);
    }

    pub fn cropped(self: Sides) Ts {
        return Ts.of_streams(self.fixed_cropped, self.random_cropped);
    }
};

/// Gate G2's verdict on one series: every sample of both sides counted the same events.
pub const Spread = struct {
    min: u32 = std.math.maxInt(u32),
    max: u32 = 0,
    samples: u32 = 0,

    pub fn add(self: *Spread, value: u32) void {
        self.samples += 1;
        self.min = @min(self.min, value);
        self.max = @max(self.max, value);
    }

    pub fn identical(self: Spread) bool {
        return self.samples != 0 and self.min == self.max;
    }
};

/// The events G2 counts, one per pass (C6 TRM v1.2 §1.5.2 Register 1.22, `mpcer`).
pub const Event = enum { branch_taken, inst, load, store };

/// The injected delays of a positive control, in cycles: doubling from `first`, at most `last`.
pub fn next_delay(delay: u32, last: u32) ?u32 {
    if (delay >= last) return null;
    return @min(delay * 2, last);
}

/// G3's control must detect a delay of a few cycles: the first step it detects must add at most
/// this many, as measured on the chip.
pub const g3_control_max_cycles = 16;
/// G3's control sweep: 1, 2, 4, ... cycles, at most up to bench #17's detection.
pub const g3_sweep = .{ .first = 1, .last = 64 };
/// F2's control sweep: from the largest delay with under half a chance of detection at the
/// design noise to one step past the target, so the line shows a late detection.
pub const f2_sweep = .{ .first = 2048, .last = 2 * f2_control_target_cycles };

/// What decides whether a G3 delay pass spins: bit 0 of the pass's own `k` (`class`, a control
/// step: always on the fixed side, on about half of the random side), or a coin drawn for each
/// pass whatever its side (`coin`, the A/A step: on about half of each side).
pub const Keying = enum { class, coin };

/// The bytes a G3 delay pass reads, built before the timed interval: a copy of `k`, its bit 0
/// replaced by `coin` for the A/A step. Both steps then run the same code on a buffer of the same
/// kind inside the interval, and Prepare still takes the side's own `k`.
pub fn delay_key(keying: Keying, k: *const [32]u8, coin: u1) [32]u8 {
    var key = k.*;
    if (keying == .coin) key[31] = (key[31] & 0xfe) | coin;
    return key;
}

/// The order of every series of timed pairs (G3's base, control and A/A series, F1 and its one-call
/// form through `TwoPaths`, F2 and its control; docs/design/esp-ecc-blinding.md, G3, Pass order).
/// For pair `i`, `engine.prepare(i)` draws its inputs and gives the side timed first, or null to
/// end the series; then `engine.warm_up()` runs the pass's call once on fresh inputs, untimed, or
/// gives false to end the series; then the pair's two timed passes, `engine.pass(side)`, run back
/// to back; then `engine.record(i, samples)` streams, stores or prints them, or gives false to end
/// the series. Nothing runs between the two passes but the loop, so the second pass finds the cache
/// as the first left it: on the ESP32-H2, streaming there sent the second pass cold (bench #23).
/// The warm-up comes last before the first pass, so that each pass follows the same call whichever
/// side is timed first. False when the series ended early.
pub fn run_pairs(comptime Sample: type, engine: anytype, n: usize) bool {
    for (0..n) |i| {
        const first = engine.prepare(i) orelse return false;
        if (!engine.warm_up()) return false;
        var samples: [2]Sample = undefined;
        for ([_]u1{ first, first ^ 1 }) |at| samples[at] = engine.pass(at) orelse return false;
        if (!engine.record(i, samples)) return false;
    }
    return true;
}

/// `run_pairs`' engine for a series whose pairs are each taken by two paths, in a random order,
/// each with its two sides in a random order: F1 on a one-call configuration, whose paths are the
/// configuration's (1) and the plain engine (0). Step `j` is path step `j % 2` of pair `j / 2`, so
/// a series of `n` pairs is `run_pairs` over `2 * n` steps. `ops` gives:
/// - `draw(pair) bool`: the pair's inputs, before its first path step; false ends the series.
/// - `warm_up(path) bool`: one untimed call of `path` on fresh inputs; false ends the series.
/// - `pass(path, side) ?u32`: the timed call of `path` on `side`'s inputs; null ends the series.
/// - `record(path, pair, samples, last) bool`: `path`'s two samples, by side; `last` after the
///   pair's second path. False ends the series.
/// Each path step is a timed pair of its own, with its own warm-up, so that each timed pass
/// follows a call of its own path: the first a warm-up, the second the other side's timed pass,
/// whichever path and side is first.
pub fn TwoPaths(comptime Ops: type) type {
    return struct {
        ops: *Ops,
        random: std.Random,
        path_first: u1 = 0,
        path: u1 = 0,
        pair: usize = 0,

        pub fn prepare(self: *@This(), j: usize) ?u1 {
            const step: u1 = @intCast(j % 2);
            self.pair = j / 2;
            if (step == 0) {
                if (!self.ops.draw(self.pair)) return null;
                self.path_first = self.random.int(u1);
            }
            self.path = self.path_first ^ step;
            return self.random.int(u1);
        }

        pub fn warm_up(self: *@This()) bool {
            return self.ops.warm_up(self.path);
        }

        pub fn pass(self: *@This(), at: u1) ?u32 {
            return self.ops.pass(self.path, at);
        }

        pub fn record(self: *@This(), j: usize, samples: [2]u32) bool {
            return self.ops.record(self.path, self.pair, samples, j % 2 == 1);
        }
    };
}

/// The positive controls' delay: at least `delay` cycles of `Clock.read()` when bit 0 of `key` is
/// set. Every call loads the key's last byte and branches on its bit 0, whatever the delay, so a
/// delay of 0 still runs the load and the branch. `Clock.branch(bit)` is told the bit the branch
/// takes: no code on the chip, a count in the host tests.
pub inline fn delay_on(comptime Clock: type, key: *const [32]u8, delay: u32) void {
    const bit = key[31] & 1;
    Clock.branch(bit);
    if (bit == 0) return;
    const start = Clock.read();
    while (Clock.read() -% start < delay) {}
}

/// The cycles a control step's delay added, as measured on the chip: the least `with - without`
/// over the tries where `with` is not below `without`. When every try measured less with the delay
/// than without, it is 0 and `saturated`: what the step added is unknown, so its detection counts
/// for nothing.
pub const Injected = struct {
    cycles: u32,
    saturated: bool = false,

    pub fn of(with: []const u32, without: []const u32) Injected {
        std.debug.assert(with.len == without.len);
        var least: ?u32 = null;
        for (with, without) |w, wo| {
            if (w < wo) continue;
            least = @min(least orelse w - wo, w - wo);
        }
        return if (least) |cycles| .{ .cycles = cycles } else .{ .cycles = 0, .saturated = true };
    }

    /// Within G3's bound, and measured.
    pub fn within(self: Injected) bool {
        return !self.saturated and self.cycles <= g3_control_max_cycles;
    }
};

/// The first step at which a G3 control statistic detected.
pub const Detection = struct { delay: u32, injected: Injected };

/// One A/A step's two statistics.
pub const Aa = struct {
    raw: Ts,
    cropped: Ts,

    /// Raw and cropped under the threshold in both orders (a degenerate order passes on equal
    /// means).
    pub fn passes(self: Aa) bool {
        return self.raw.passes() and self.cropped.passes();
    }
};

/// G3's control sweep over both statistics, each detection checked by an A/A step at its own
/// delay. Rules set before bench #19:
/// - A control step that detects in a statistic for the first time, having added at most
///   `g3_control_max_cycles` as measured, is followed by an A/A step at the same delay
///   (`Keying.coin`), which must pass raw and cropped. The detection counts only then.
/// - An A/A step that detects voids the sweep: it ends, and neither statistic passes.
/// - The sweep ends once both statistics have detected, after the first step whose injection
///   exceeds the bound (no later detection could pass), or at its last delay.
pub const PrepareSweep = struct {
    raw: ?Detection = null,
    cropped: ?Detection = null,
    /// A/A steps run, and the delay of the one that detected, if any.
    aa_steps: u32 = 0,
    aa_failed_at: ?u32 = null,

    /// Whether a control step's result needs an A/A step at its delay before it can count.
    pub fn needs_aa(self: PrepareSweep, injected: Injected, raw: bool, cropped: bool) bool {
        if (self.aa_failed_at != null or !injected.within()) return false;
        return (raw and self.raw == null) or (cropped and self.cropped == null);
    }

    /// Records one control step and the A/A step that `needs_aa` asked for (null when none ran);
    /// the next delay, or null when the sweep ends.
    pub fn step(self: *PrepareSweep, delay: u32, injected: Injected, raw: bool, cropped: bool, aa: ?Aa) ?u32 {
        if (self.needs_aa(injected, raw, cropped)) {
            if (aa != null) self.aa_steps += 1;
            const passed = if (aa) |a| a.passes() else false;
            if (!passed) {
                self.aa_failed_at = delay;
                return null;
            }
        }
        // A detection outside the bound is kept for the summary line; it never passes. One at a
        // step whose measure saturated is not kept, so that a later step's can count.
        if (!injected.saturated) {
            if (raw and self.raw == null) self.raw = .{ .delay = delay, .injected = injected };
            if (cropped and self.cropped == null) self.cropped = .{ .delay = delay, .injected = injected };
        }
        if (self.raw != null and self.cropped != null) return null;
        if (!injected.saturated and injected.cycles > g3_control_max_cycles) return null;
        return next_delay(delay, g3_sweep.last);
    }

    /// At least one A/A step ran, and none detected.
    pub fn aa_passes(self: PrepareSweep) bool {
        return self.aa_steps != 0 and self.aa_failed_at == null;
    }

    pub fn raw_within(self: PrepareSweep) bool {
        return self.within(self.raw);
    }

    pub fn cropped_within(self: PrepareSweep) bool {
        return self.within(self.cropped);
    }

    fn within(self: PrepareSweep, detection: ?Detection) bool {
        const d = detection orelse return false;
        return self.aa_failed_at == null and d.injected.within();
    }
};

/// F2's control passes when the smallest delay it detected is at most the pre-set target.
pub fn f2_control_passes(smallest: ?u32) bool {
    const delay = smallest orelse return false;
    return delay <= f2_control_target_cycles;
}

/// The smallest delay a sweep detected, or null. `detected(delay)` runs one step; the sweep stops
/// at the first step that detects.
pub fn smallest_detected(first: u32, last: u32, context: anytype, comptime detected: fn (@TypeOf(context), u32) bool) ?u32 {
    var delay = first;
    while (true) {
        if (detected(context, delay)) return delay;
        delay = next_delay(delay, last) orelse return null;
    }
}

/// F3's figures of one operation, in microseconds of the system timer.
pub const Cost = struct {
    samples: u32 = 0,
    sum: u64 = 0,
    max: u64 = 0,

    pub fn add(self: *Cost, value: u64) void {
        self.samples += 1;
        self.sum += value;
        self.max = @max(self.max, value);
    }

    pub fn mean(self: Cost) u64 {
        return if (self.samples == 0) 0 else self.sum / self.samples;
    }
};

/// F3 passes an operation when the blinded mean is below software's; a figure with no samples
/// decides nothing.
pub fn cheaper(blinded: Cost, software: Cost) bool {
    return blinded.samples != 0 and software.samples != 0 and blinded.mean() < software.mean();
}

/// The parts of a run, as a stop's line names them: `gates`, `f1`, `f3` and `q_wipe` in that
/// order in `main`, `f2` and `f2_control` in `f2`; `gates`, `f1` and `q_wipe` when a one-call
/// configuration is measured, then `f2`, `f2_control`, `f3` and `secret_hold` in `qualify`.
pub const Part = enum { gates, f1, f3, q_wipe, f2, f2_control, secret_hold };

/// The parts of the feasibility verdict, each as the design's Pass states it.
pub const Verdict = struct {
    /// Each part ran to its end: a part that ended early may have set some of its results.
    g2_ran: bool = false,
    g3_ran: bool = false,
    f1_ran: bool = false,
    f3_ran: bool = false,
    q_wipe_ran: bool = false,
    f2_ran: bool = false,
    f2_control_ran: bool = false,
    /// G2: every series identical, Prepare's (fixed against random `k`, and `r`) and the curve
    /// check's (fixed against random points); G2's control: not identical.
    g2_prepare: bool = false,
    g2_curve: bool = false,
    g2_control_fails: bool = false,
    /// G3: t under the threshold in both orders, raw and cropped; its A/A steps: at least one
    /// ran and none detected; G3's control: each statistic detected at a step that added at most
    /// `g3_control_max_cycles`, its A/A step at that delay passing.
    g3: bool = false,
    g3_aa_passes: bool = false,
    g3_control_detected: bool = false,
    g3_control_cropped_detected: bool = false,
    /// F1: at least one class at or over the threshold.
    f1_shows_difference: bool = false,
    /// F2: every class under the threshold in both orders; its control within the target.
    f2: bool = false,
    f2_control_detected: bool = false,
    /// Every product compared equalled the one it was compared with. A mismatch clears it.
    results_match: bool = true,
    /// F3: blinded means below software's for every operation.
    f3: bool = false,
    /// The Q-window check: its control left words the count saw; no driver release did.
    q_control_kept: bool = false,
    q_wiped: bool = false,
    /// No P-256 fault or software retry in the provider over the whole run.
    no_faults: bool = false,

    /// The fields a mode's pass needs, each true.
    pub fn needs(comptime mode: Mode) []const []const u8 {
        return switch (mode) {
            .main => gates_every ++ gates_prepare ++ @as([]const []const u8, &.{
                "f1_ran",         "f3_ran",  "q_wipe_ran", "f1_shows_difference", "f3", "results_match",
                "q_control_kept", "q_wiped", "no_faults",
            }),
            .f2 => &.{ "f2_ran", "f2_control_ran", "f2", "f2_control_detected", "results_match", "no_faults" },
            // What every configuration needs of the run; the gates of its own path are
            // `gates_needs`, and its own parts are in `Secret`.
            .qualify => gates_every ++ @as([]const []const u8, &.{ "results_match", "no_faults" }),
        };
    }

    /// The on-chip gates every path runs: G2's curve-check series, with G2's control, which shows
    /// that the counter sees one secret-dependent branch in a counted interval.
    const gates_every: []const []const u8 = &.{ "g2_ran", "g2_curve", "g2_control_fails" };
    /// The on-chip gates of `blind_prepare`, which only a path that `Config.prepares` runs: G2's
    /// Prepare series and G3, which times Prepare alone.
    const gates_prepare: []const []const u8 = &.{
        "g2_prepare", "g3_ran", "g3", "g3_aa_passes", "g3_control_detected", "g3_control_cropped_detected",
    };

    /// The on-chip gates `setting`'s path runs, each of which must pass for it to qualify
    /// (docs/design/esp-ecc-blinding.md, Secret policy, Qualification per value).
    pub fn gates_needs(setting: Config) []const []const u8 {
        return if (setting.prepares()) gates_every ++ gates_prepare else gates_every;
    }

    /// The gates of `setting`'s path passed.
    pub fn gates_pass(self: Verdict, setting: Config) bool {
        for (gates_needs(setting)) |name| if (!self.field(name)) return false;
        return true;
    }

    /// The run's part of `setting`'s qualification: what every configuration needs, and the
    /// gates of its own path. A configuration whose path never calls `blind_prepare` does not
    /// depend on G3, whatever G3 measured.
    pub fn qualify_shared(self: Verdict, setting: Config) bool {
        return self.passes(.qualify) and self.gates_pass(setting);
    }

    fn field(self: Verdict, name: []const u8) bool {
        inline for (@typeInfo(Verdict).@"struct".field_names) |f| {
            if (@TypeOf(@field(self, f)) == bool and std.mem.eql(u8, f, name)) return @field(self, f);
        }
        unreachable;
    }

    /// Every part of the mode ran to its end. In `qualify`, G3 is one of the gates of a path that
    /// prepares (`gates_needs`), not a part every configuration needs.
    pub fn complete(self: Verdict, comptime mode: Mode) bool {
        return switch (mode) {
            .main => self.g2_ran and self.g3_ran and self.f1_ran and self.f3_ran and self.q_wipe_ran,
            .f2 => self.f2_ran and self.f2_control_ran,
            .qualify => self.g2_ran,
        };
    }

    /// The on-chip part of F0, every on-chip gate; G1 is the host gate of `p256-ct`'s `zig build
    /// test`.
    pub fn f0_on_chip(self: Verdict) bool {
        inline for (comptime gates_every ++ gates_prepare) |name| if (!@field(self, name)) return false;
        return true;
    }

    /// The mode's part of feasibility: feasible when both modes pass on one board.
    pub fn passes(self: Verdict, comptime mode: Mode) bool {
        inline for (comptime needs(mode)) |name| if (!@field(self, name)) return false;
        return true;
    }
};

/// One configuration's part of the secret qualification of a key.
pub const Secret = struct {
    /// Each part ran to its end.
    f1_ran: bool = false,
    q_wipe_ran: bool = false,
    f2_ran: bool = false,
    f2_control_ran: bool = false,
    f3_ran: bool = false,
    holds_ran: bool = false,
    /// F2: every class under the threshold in both orders.
    f2: bool = false,
    /// F2's point class under the threshold in both orders: whether the key may take a secret
    /// point at all (docs/design/esp-ecc-blinding.md, Secret point).
    point: bool = false,
    /// F2's control within its target.
    f2_control_detected: bool = false,
    /// F3: blinded means below software's for every operation.
    f3: bool = false,
    /// A one-call configuration's F1: every class of its path under the threshold in both
    /// orders, and the plain engine, its control, at or over it in at least one class.
    f1: bool = false,
    f1_control_detected: bool = false,
    /// A one-call configuration's Q-window check: its control left words the count saw, and no
    /// release of its path did.
    q_control_kept: bool = false,
    q_wiped: bool = false,
    /// The largest interval of one secret `run` on the blinded path, and the largest secret hold
    /// with an injected fault and its software retry, in microseconds.
    run_max_us: u64 = 0,
    retry_max_us: u64 = 0,

    /// The fields `setting`'s qualification needs, each true, besides both cost figures.
    pub fn needs(setting: Config) []const []const u8 {
        const blinded: []const []const u8 = &.{
            "f2_ran", "f2_control_ran", "f3_ran", "holds_ran", "f2", "point", "f2_control_detected", "f3",
        };
        const one_call: []const []const u8 = &.{ "f1_ran", "q_wipe_ran", "f1", "f1_control_detected", "q_control_kept", "q_wiped" };
        return if (setting.one_call()) blinded ++ one_call else blinded;
    }

    /// Every part of `setting`'s qualification ran to its end.
    pub fn complete(self: Secret, setting: Config) bool {
        const blinded = self.f2_ran and self.f2_control_ran and self.f3_ran and self.holds_ran;
        return blinded and (!setting.one_call() or (self.f1_ran and self.q_wipe_ran));
    }

    /// What a record entry would carry, as `public_max_us` (`ecc_kat_rules.cost_us`): the larger
    /// figure, rounded up to a microsecond.
    pub fn secret_max_us(self: Secret) u32 {
        return kat_rules.cost_us(@max(self.run_max_us, self.retry_max_us));
    }

    /// The key qualifies for secret requests in `setting`: `shared`, the run's own parts (F0 on
    /// the chip, every compared result matching, no fault but the injected ones), passed; every
    /// part of the configuration ran to its end; every class, the point class with them, passed
    /// both orders; the control detected; the path was faster than software; both cost figures
    /// were measured; and for a one-call configuration, F1 on its path passed with its control
    /// detecting, and the Q-window check passed with its control.
    pub fn qualifies(self: Secret, shared: bool, setting: Config) bool {
        if (!shared or self.run_max_us == 0 or self.retry_max_us == 0) return false;
        inline for (@typeInfo(Secret).@"struct".field_names) |field| {
            if (@TypeOf(@field(self, field)) == bool and !@field(self, field) and needed(setting, field)) return false;
        }
        return true;
    }

    /// Whether `setting`'s qualification needs the field `name`.
    pub fn needed(setting: Config, name: []const u8) bool {
        for (needs(setting)) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }
};

/// How a run ends before it completes: the operator's abort line on the console, or the
/// wall-clock limit. Either ends it as completion does, in the idle loop that repeats the report
/// with a ready line.
pub const Stop = enum { abort, time_limit };

/// The line that ends a run, whole, after the console trims its blanks. Any other line, a single
/// key included, is ignored.
pub const abort_command = "abort";

/// A mode's wall-clock limit from its start, in microseconds, for `config_count`
/// configurations: well above its expected length (docs/design/esp-ecc-blinding.md, Evidence, F,
/// Stop). Only `qualify` measures more than one configuration.
pub fn time_limit_us(mode: Mode, config_count: usize) u64 {
    const minutes: u64 = switch (mode) {
        .main => 75,
        .f2 => 120,
        .qualify => 210 * @as(u64, config_count),
    };
    return minutes * 60 * std.time.us_per_s;
}

/// Whether the run stops, given the console line read since the last check (null for none), the
/// time since the run started and its limit. The abort line wins over the limit.
pub fn stop_for(line: ?[]const u8, elapsed_us: u64, limit_us: u64) ?Stop {
    if (line) |text| if (std.mem.eql(u8, text, abort_command)) return .abort;
    if (elapsed_us >= limit_us) return .time_limit;
    return null;
}

const testing = std.testing;

fn side(base: u32, flat: bool, out: []u32) void {
    for (out, 0..) |*s, i| s.* = base + if (flat) 0 else @as(u32, @intCast(i % 7));
}

test "fixed scalars are in range, with 2 for the engine's scalar_one" {
    const n = P256.scalar.field_order;
    for (std.enums.values(Stage)) |stage| for (std.enums.values(Class)) |class| {
        const bytes = fixed_scalar(stage, class) orelse {
            try testing.expectEqual(.point, class);
            continue;
        };
        const value = std.mem.readInt(u256, &bytes, .big);
        try testing.expect(value != 0 and value < n);
        switch (class) {
            .scalar_one => try testing.expectEqual(@as(u256, if (stage == .engine) 2 else 1), value),
            .scalar_n_minus_one => try testing.expectEqual(n - 1, value),
            .low_weight => try testing.expect(@popCount(value) == 1 and value > 2),
            .high_weight => try testing.expectEqual(255, @popCount(value)),
            .point => unreachable,
        }
    };
    try testing.expectEqualStrings("scalar_two", class_name(.engine, .scalar_one));
    try testing.expectEqualStrings("scalar_one", class_name(.whole, .scalar_one));
}

test "equal sides pass, a shifted mean fails the first order and a wider spread the second" {
    var a: [64]u32 = undefined;
    var b: [64]u32 = undefined;
    side(1000, false, &a);
    side(1000, false, &b);
    std.mem.rotate(u32, &b, 3);
    try testing.expect(Ts.of(&a, &b).passes());
    var shifted: [64]u32 = undefined;
    side(1100, false, &shifted);
    const t_shift = Ts.of(&shifted, &b);
    try testing.expect(t_shift.t1 >= threshold);
    try testing.expect(!t_shift.passes() and t_shift.detects());
    // Same mean, a spread of ±50 against ±3: only the second order sees it.
    var wide: [64]u32 = undefined;
    for (&wide, 0..) |*s, i| s.* = if (i % 2 == 0) 950 else 1050;
    var narrow: [64]u32 = undefined;
    for (&narrow, 0..) |*s, i| s.* = if (i % 2 == 0) 997 else 1003;
    const t_spread = Ts.of(&wide, &narrow);
    try testing.expect(@abs(t_spread.t1) < threshold);
    try testing.expect(@abs(t_spread.t2) >= threshold);
    try testing.expect(t_spread.detects());
}

test "a difference of either sign fails" {
    var a: [64]u32 = undefined;
    var b: [64]u32 = undefined;
    side(900, false, &a);
    side(1000, false, &b);
    const ts = Ts.of(&a, &b);
    try testing.expect(ts.t1 <= -threshold);
    try testing.expect(!ts.passes());
}

test "flat sides decide by the difference alone, and too few samples never pass" {
    var a: [8]u32 = undefined;
    var b: [8]u32 = undefined;
    side(1000, true, &a);
    side(1000, true, &b);
    try testing.expect(Ts.of(&a, &b).passes());
    try testing.expect(Ts.of(&a, &b).degenerate1 and Ts.of(&a, &b).degenerate2);
    side(1001, true, &a);
    try testing.expectEqual(std.math.inf(f64), Ts.of(&a, &b).t1);
    try testing.expect(Ts.of(&a, &b).degenerate1);
    try testing.expect(Ts.of(&a, &b).detects());
    side(999, true, &a);
    try testing.expectEqual(-std.math.inf(f64), Ts.of(&a, &b).t1);
    const one = [_]u32{1000};
    try testing.expect(std.math.isNan(Ts.of(&one, &b).t1));
    try testing.expect(!Ts.of(&one, &b).degenerate1);
    try testing.expect(!Ts.of(&one, &b).passes());
    try testing.expect(!Ts.of(&one, &b).detects());
    // One side with spread is not degenerate.
    var spread: [8]u32 = undefined;
    side(1000, false, &spread);
    try testing.expect(!Ts.of(&spread, &b).degenerate1 and !Ts.of(&spread, &b).degenerate2);
}

test "a control on a side without spread: the second order is large, not degenerate" {
    // Bench #18's first G3 control step as the cropped sides held it, if Prepare took the same
    // cycles every time: the fixed side always delayed by 4, the random side delayed on about
    // half its samples. Only the random side has spread, in both orders, so neither is degenerate;
    // the second-order t is the random side's spread against none, over a variance of the squared
    // deviations that shrinks with |1 - 2p|.
    var fixed: Stream = .{};
    var random: Stream = .{};
    for (0..16_000) |i| {
        fixed.add(667_032);
        random.add(667_028 + if (i % 2 == 0 or i % 97 == 0) @as(u32, 4) else 0);
    }
    const ts = Ts.of_streams(fixed, random);
    try testing.expect(!ts.degenerate1 and !ts.degenerate2);
    try testing.expect(ts.t1 >= threshold and ts.t2 <= -threshold);
    try testing.expect(@abs(ts.t2) > 10 * @abs(ts.t1));
    try testing.expectEqual(667_028, random.min);
    try testing.expectEqual(0, fixed.variance());
    try testing.expectApproxEqRel(@as(f64, 4), random.variance(), 0.01);
}

test "a degenerate order prints its exact comparison instead of a t" {
    var buffer: [128]u8 = undefined;
    const flat: Ts = .{ .t1 = 0, .t2 = -std.math.inf(f64), .degenerate1 = true, .degenerate2 = true };
    const fields = flat.fields("cropped_");
    try testing.expectEqualStrings("cropped_t1_degenerate=true cropped_t1_means_equal=true", try std.fmt.bufPrint(&buffer, "{f}", .{fields[0]}));
    try testing.expectEqualStrings("cropped_t2_degenerate=true cropped_t2_means_equal=false", try std.fmt.bufPrint(&buffer, "{f}", .{fields[1]}));
    const plain: Ts = .{ .t1 = 112.341, .t2 = -2.806 };
    try testing.expectEqualStrings("t1=112.34", try std.fmt.bufPrint(&buffer, "{f}", .{plain.fields("")[0]}));
    try testing.expectEqualStrings("t2=-2.81", try std.fmt.bufPrint(&buffer, "{f}", .{plain.fields("")[1]}));
}

test "a G2 series is identical only when every sample is" {
    var spread: Spread = .{};
    try testing.expect(!spread.identical());
    for (0..10) |_| spread.add(4711);
    try testing.expect(spread.identical());
    spread.add(4712);
    try testing.expect(!spread.identical());
}

test "a sweep doubles up to its last delay and reports the first that detects" {
    try testing.expectEqual(@as(?u32, 2), next_delay(1, 1024));
    try testing.expectEqual(@as(?u32, 1024), next_delay(512, 1024));
    try testing.expectEqual(@as(?u32, 1000), next_delay(512, 1000));
    try testing.expectEqual(@as(?u32, null), next_delay(1024, 1024));
    const At = struct {
        bound: u32,
        tried: u32 = 0,
        fn detected(self: *@This(), delay: u32) bool {
            self.tried += 1;
            return delay >= self.bound;
        }
    };
    var at: At = .{ .bound = 5 };
    try testing.expectEqual(@as(?u32, 8), smallest_detected(1, 1024, &at, At.detected));
    try testing.expectEqual(4, at.tried);
    var never: At = .{ .bound = 5000 };
    try testing.expectEqual(@as(?u32, null), smallest_detected(1, 1024, &never, At.detected));
    try testing.expectEqual(11, never.tried);
}

test "F3 needs a lower blinded mean and samples on both sides" {
    var blinded: Cost = .{};
    var software: Cost = .{};
    try testing.expect(!cheaper(blinded, software));
    blinded.add(10);
    blinded.add(30);
    try testing.expect(!cheaper(blinded, software));
    software.add(21);
    try testing.expect(cheaper(blinded, software));
    software.add(19);
    try testing.expect(!cheaper(blinded, software));
    try testing.expectEqual(30, blinded.max);
}

test "each mode passes only with every part it needs, each run to its end" {
    inline for (comptime std.enums.values(Mode)) |mode| {
        var all: Verdict = .{};
        inline for (comptime Verdict.needs(mode)) |name| @field(all, name) = true;
        try testing.expect(all.passes(mode));
        try testing.expect(all.complete(mode));
        inline for (comptime Verdict.needs(mode)) |name| {
            var missing = all;
            @field(missing, name) = false;
            try testing.expect(!missing.passes(mode));
        }
        // Each part the mode runs is in its needs, so a part that stopped early fails it.
        inline for (@typeInfo(Verdict).@"struct".field_names) |name| {
            if (comptime std.mem.endsWith(u8, name, "_ran")) {
                var stopped = all;
                @field(stopped, name) = false;
                try testing.expect(stopped.complete(mode) == stopped.passes(mode));
            }
        }
    }
    // Gates that stopped early prove nothing on the chip, whatever they had set.
    var partial: Verdict = .{};
    inline for (comptime Verdict.needs(.main)) |name| @field(partial, name) = true;
    try testing.expect(partial.f0_on_chip());
    partial.g2_ran = false;
    try testing.expect(!partial.f0_on_chip());
    partial.g2_ran = true;
    partial.g3_ran = false;
    try testing.expect(!partial.f0_on_chip());
    partial.g3_ran = true;
    partial.g3_control_cropped_detected = false;
    try testing.expect(!partial.f0_on_chip());
    partial.g3_control_cropped_detected = true;
    partial.g3_aa_passes = false;
    try testing.expect(!partial.f0_on_chip());
}

test "each configuration's verdict needs the gates its path runs: G3 only where it prepares" {
    // Every field of the run passing.
    var all: Verdict = .{};
    inline for (@typeInfo(Verdict).@"struct".field_names) |name| {
        if (@TypeOf(@field(all, name)) == bool) @field(all, name) = true;
    }
    for (std.enums.values(Config)) |setting| try testing.expect(all.qualify_shared(setting));
    // G3 and G2's Prepare series, each failing or not run alone: the paths that call
    // `blind_prepare` lose their verdict, `secure_only`'s (`Direct`, no Prepare) keeps it.
    const prepare_only = [_][]const u8{
        "g2_prepare", "g3_ran", "g3", "g3_aa_passes", "g3_control_detected", "g3_control_cropped_detected",
    };
    inline for (prepare_only) |name| {
        var missing = all;
        @field(missing, name) = false;
        try testing.expect(missing.qualify_shared(.secure_only));
        try testing.expect(!missing.qualify_shared(.blinded));
        try testing.expect(!missing.qualify_shared(.blinded_secure));
        try testing.expect(!missing.f0_on_chip());
        try testing.expect(missing.passes(.qualify));
    }
    // The gates every path runs, and the run's own parts, fail every configuration.
    const every = [_][]const u8{ "g2_ran", "g2_curve", "g2_control_fails", "results_match", "no_faults" };
    inline for (every) |name| {
        var missing = all;
        @field(missing, name) = false;
        for (std.enums.values(Config)) |setting| try testing.expect(!missing.qualify_shared(setting));
    }
    // Nothing else of the run's verdict reaches a configuration's: F1, F2, F3 and the Q window
    // of the run are `main`'s and `f2`'s; a configuration's own are in `Secret`.
    inline for (@typeInfo(Verdict).@"struct".field_names) |name| {
        if (@TypeOf(@field(all, name)) != bool) continue;
        const listed = comptime for (prepare_only ++ every) |n| {
            if (std.mem.eql(u8, n, name)) break true;
        } else false;
        if (listed) continue;
        var missing = all;
        @field(missing, name) = false;
        for (std.enums.values(Config)) |setting| try testing.expect(missing.qualify_shared(setting));
    }
    try testing.expect(Config.blinded.prepares() and Config.blinded_secure.prepares());
    try testing.expect(!Config.secure_only.prepares());
}

test "only the whole abort line or the time limit stops a run" {
    inline for (comptime std.enums.values(Mode)) |mode| for (1..3) |config_count| {
        const limit = time_limit_us(mode, config_count);
        try testing.expectEqual(Stop.abort, stop_for("abort", 0, limit).?);
        try testing.expectEqual(Stop.abort, stop_for("abort", limit, limit).?);
        for ([_][]const u8{ "", "a", "abor", "aborted", "abort now", "ABORT", "stats" }) |line| {
            try testing.expect(stop_for(line, 0, limit) == null);
        }
        try testing.expect(stop_for(null, limit - 1, limit) == null);
        try testing.expectEqual(Stop.time_limit, stop_for(null, limit, limit).?);
        try testing.expectEqual(Stop.time_limit, stop_for("stats", limit, limit).?);
    };
    try testing.expect(time_limit_us(.f2, 1) > time_limit_us(.main, 1));
    try testing.expect(time_limit_us(.qualify, 1) > time_limit_us(.f2, 1));
    try testing.expectEqual(2 * time_limit_us(.qualify, 1), time_limit_us(.qualify, 2));
}

test "an image's configurations are its ecc_configs list, in its order" {
    try testing.expectEqualSlices(Config, &.{.blinded}, comptime parse_configs("blinded"));
    try testing.expectEqualSlices(Config, &.{ .blinded, .blinded_secure }, comptime parse_configs("blinded,blinded_secure"));
    try testing.expectEqualSlices(Config, &.{.secure_only}, comptime parse_configs("secure_only"));
    try testing.expectEqualSlices(Config, &.{ .secure_only, .blinded, .blinded_secure }, comptime parse_configs("secure_only,blinded,blinded_secure"));
    try testing.expect(!Config.blinded.security_mode());
    try testing.expect(Config.blinded_secure.security_mode() and Config.secure_only.security_mode());
    try testing.expect(Config.secure_only.one_call() and !Config.blinded.one_call() and !Config.blinded_secure.one_call());
}

test "a configuration qualifies only with every part, the point class and both costs" {
    const all: Secret = .{
        .f2_ran = true,
        .f2_control_ran = true,
        .f3_ran = true,
        .holds_ran = true,
        .f2 = true,
        .point = true,
        .f2_control_detected = true,
        .f3 = true,
        .run_max_us = 30_000,
        .retry_max_us = 250_000,
    };
    for ([_]Config{ .blinded, .blinded_secure }) |setting| {
        try testing.expect(all.qualifies(true, setting));
        try testing.expect(all.complete(setting));
        try testing.expect(!all.qualifies(false, setting));
    }
    try testing.expectEqual(250_001, all.secret_max_us());
    // Without the one-call parts the secure_only configuration does not qualify.
    try testing.expect(!all.qualifies(true, .secure_only));
    try testing.expect(!all.complete(.secure_only));
    var one_call = all;
    one_call.f1_ran = true;
    one_call.q_wipe_ran = true;
    one_call.f1 = true;
    one_call.f1_control_detected = true;
    one_call.q_control_kept = true;
    one_call.q_wiped = true;
    try testing.expect(one_call.qualifies(true, .secure_only));
    try testing.expect(one_call.complete(.secure_only));
    // Every field a configuration needs, cleared alone, keeps it from qualifying.
    for (std.enums.values(Config)) |setting| {
        const whole = if (setting.one_call()) one_call else all;
        inline for (@typeInfo(Secret).@"struct".field_names) |name| {
            var missing = whole;
            @field(missing, name) = if (@TypeOf(@field(whole, name)) == bool) false else 0;
            const needed = @TypeOf(@field(whole, name)) != bool or Secret.needed(setting, name);
            try testing.expectEqual(!needed, missing.qualifies(true, setting));
        }
    }
    // A failing point class alone keeps the key from secret points, whatever the rest says.
    var no_point = all;
    no_point.point = false;
    try testing.expect(!no_point.qualifies(true, .blinded));
    // The run's interval decides when it is the larger.
    var slow_run = all;
    slow_run.run_max_us = 300_000;
    try testing.expectEqual(300_001, slow_run.secret_max_us());
}

test "streamed moments give the two-pass t of both orders" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var a: [pairs]u32 = undefined;
    var b: [pairs]u32 = undefined;
    // Prepare-sized samples with rare long ones, and whole-call-sized samples with a wide spread.
    for ([_][2]u32{ .{ 667_458, 16 }, .{ 2_100_000, 40_000 } }) |shape| {
        for (&a, &b) |*x, *y| {
            x.* = shape[0] + random.uintLessThan(u32, shape[1]) + if (random.uintLessThan(u8, 64) == 0) @as(u32, 1124) else 0;
            y.* = shape[0] + random.uintLessThan(u32, shape[1] + 3);
        }
        var fa: Stream = .{};
        var fb: Stream = .{};
        for (a) |x| fa.add(x);
        for (b) |y| fb.add(y);
        const two_pass = Ts.of(&a, &b);
        const streamed = Ts.of_streams(fa, fb);
        try testing.expectApproxEqRel(two_pass.t1, streamed.t1, 1e-9);
        try testing.expectApproxEqRel(two_pass.t2, streamed.t2, 1e-6);
        try testing.expectEqual(std.mem.max(u32, &a), fa.max);
    }
    // Equal samples give no spread, as the two-pass moments do, in both orders.
    var flat: Stream = .{};
    for (0..1000) |_| flat.add(667_458);
    try testing.expectEqual(0, flat.first().squared);
    try testing.expectEqual(0, flat.second().squared);
    try testing.expectEqual(0, Ts.of_streams(flat, flat).t1);
    try testing.expectEqual(0, Ts.of_streams(flat, flat).t2);
    try testing.expect(Ts.of_streams(flat, flat).degenerate1 and Ts.of_streams(flat, flat).degenerate2);
    try testing.expectEqual(667_458, flat.min);
    try testing.expectEqual(0, flat.variance());
    try testing.expect(std.math.isNan((Stream{}).variance()));
    try testing.expect(std.math.isNan(Ts.of_streams(.{}, flat).t1));
}

test "the crop keeps samples at or below the pooled percentile, all of them when equal" {
    var fixed: [10]u32 = undefined;
    var random: [10]u32 = undefined;
    for (&fixed, &random, 0..) |*f, *r, i| {
        f.* = 100 + @as(u32, @intCast(i));
        r.* = 110 + @as(u32, @intCast(i));
    }
    var scratch: [20]u32 = undefined;
    // The 18th of 20 sorted samples, 100..119.
    try testing.expectEqual(117, crop_threshold(&fixed, &random, &scratch));
    @memset(&fixed, 500);
    @memset(&random, 500);
    try testing.expectEqual(500, crop_threshold(&fixed, &random, &scratch));
    var sides: Sides = .{};
    sides.add(true, 500, 500);
    sides.add(false, 500, 500);
    sides.add(false, 1624, 500);
    try testing.expectEqual(1, sides.fixed_cropped.count);
    try testing.expectEqual(1, sides.random_cropped.count);
    try testing.expectEqual(2, sides.random.count);
}

test "the cropped t ignores rare long samples that the raw t sees" {
    var sides: Sides = .{};
    // Bench #17's G3 base as inferred: one side flat, the other flat but for one long sample; a constant
    // difference of 9 cycles on half of one side's samples.
    for (0..4096) |i| {
        const long: u32 = if (i % 512 == 0) 50_000 else 0;
        sides.add(true, 667_458 + 9 + long, 667_467);
        sides.add(false, 667_458 + if (i % 2 == 0) @as(u32, 9) else 0, 667_467);
    }
    try testing.expect(sides.cropped().detects());
    try testing.expect(!sides.raw().detects());
}

test "G3's control sweep ends when both statistics detect or the bound is passed" {
    const pass: Aa = .{ .raw = .{ .t1 = 0.5, .t2 = -0.5 }, .cropped = .{ .t1 = 0.5, .t2 = -0.5 } };
    const at = struct {
        fn cycles(n: u32) Injected {
            return .{ .cycles = n };
        }
    }.cycles;
    var both: PrepareSweep = .{};
    try testing.expect(!both.needs_aa(at(4), false, false));
    try testing.expectEqual(@as(?u32, 2), both.step(1, at(4), false, false, null));
    try testing.expect(both.needs_aa(at(9), true, false));
    try testing.expectEqual(@as(?u32, 4), both.step(2, at(9), true, false, pass));
    // Raw has detected: only the cropped statistic's first detection asks for an A/A step.
    try testing.expect(!both.needs_aa(at(9), true, false));
    try testing.expect(both.needs_aa(at(9), true, true));
    try testing.expectEqual(@as(?u32, null), both.step(4, at(9), true, true, pass));
    try testing.expectEqual(Detection{ .delay = 2, .injected = at(9) }, both.raw.?);
    try testing.expectEqual(Detection{ .delay = 4, .injected = at(9) }, both.cropped.?);
    try testing.expectEqual(2, both.aa_steps);
    try testing.expect(both.aa_passes() and both.raw_within() and both.cropped_within());

    // Bench #17's steps: the raw statistic first detects past the bound, which asks for no A/A
    // step and ends the sweep.
    var late: PrepareSweep = .{};
    try testing.expectEqual(@as(?u32, 2), late.step(1, at(4), false, false, null));
    try testing.expectEqual(@as(?u32, 4), late.step(2, at(9), false, false, null));
    try testing.expectEqual(@as(?u32, 8), late.step(4, at(9), false, false, null));
    try testing.expectEqual(@as(?u32, 16), late.step(8, at(13), false, true, pass));
    try testing.expect(!late.needs_aa(at(21), true, true));
    try testing.expectEqual(@as(?u32, null), late.step(16, at(21), true, true, null));
    try testing.expectEqual(Detection{ .delay = 16, .injected = at(21) }, late.raw.?);
    try testing.expect(!late.raw_within());
    try testing.expect(late.cropped_within() and late.aa_passes());

    var never: PrepareSweep = .{};
    var delay: ?u32 = g3_sweep.first;
    var steps: u32 = 0;
    while (delay) |d| : (steps += 1) delay = never.step(d, at(1), false, false, null);
    try testing.expectEqual(7, steps);
    try testing.expect(!never.raw_within() and !never.cropped_within());
    // No A/A step ran, so there is no A/A verdict to pass.
    try testing.expect(!never.aa_passes());
}

test "an A/A step that detects, raw or cropped, or that did not run, voids G3's sweep" {
    const pass: Ts = .{ .t1 = 0.5, .t2 = -0.5 };
    const fail: Ts = .{ .t1 = 4.5, .t2 = 0 };
    for ([_]?Aa{ .{ .raw = fail, .cropped = pass }, .{ .raw = pass, .cropped = fail }, .{ .raw = fail, .cropped = fail }, null }) |aa| {
        var sweep: PrepareSweep = .{};
        try testing.expectEqual(@as(?u32, null), sweep.step(1, .{ .cycles = 4 }, true, true, aa));
        try testing.expectEqual(@as(?u32, 1), sweep.aa_failed_at);
        try testing.expect(!sweep.aa_passes());
        try testing.expect(!sweep.raw_within() and !sweep.cropped_within());
        try testing.expect(!sweep.needs_aa(.{ .cycles = 4 }, true, true));
    }
    // A void sweep stays void after a later A/A step that passed.
    var sweep: PrepareSweep = .{};
    try testing.expectEqual(@as(?u32, null), sweep.step(1, .{ .cycles = 4 }, true, false, .{ .raw = fail, .cropped = pass }));
    _ = sweep.step(2, .{ .cycles = 9 }, false, true, .{ .raw = pass, .cropped = pass });
    try testing.expect(!sweep.raw_within() and !sweep.cropped_within() and !sweep.aa_passes());
    // A degenerate A/A step on equal means passes; on unequal means it detects.
    var flat: Stream = .{};
    for (0..100) |_| flat.add(667_028);
    var shifted: Stream = .{};
    for (0..100) |_| shifted.add(667_029);
    try testing.expect((Aa{ .raw = Ts.of_streams(flat, flat), .cropped = Ts.of_streams(flat, flat) }).passes());
    try testing.expect(!(Aa{ .raw = Ts.of_streams(flat, flat), .cropped = Ts.of_streams(shifted, flat) }).passes());
}

test "what a control step added saturates at 0 when every try measured less with the delay" {
    try testing.expectEqual(Injected{ .cycles = 4 }, Injected.of(&.{ 109, 104, 200 }, &.{ 100, 100, 100 }));
    // A try with less is left out; it does not wrap to a large figure or pull the least to 0.
    try testing.expectEqual(Injected{ .cycles = 9 }, Injected.of(&.{ 90, 109 }, &.{ 100, 100 }));
    const none = Injected.of(&.{ 90, 99 }, &.{ 100, 100 });
    try testing.expectEqual(Injected{ .cycles = 0, .saturated = true }, none);
    try testing.expect(!none.within());
    try testing.expect((Injected{ .cycles = g3_control_max_cycles }).within());
    try testing.expect(!(Injected{ .cycles = g3_control_max_cycles + 1 }).within());
    // A saturated step's detection asks for no A/A step and is not kept; the sweep goes on, and a
    // later step's detection counts.
    var sweep: PrepareSweep = .{};
    try testing.expect(!sweep.needs_aa(none, true, true));
    try testing.expectEqual(@as(?u32, 2), sweep.step(1, none, true, true, null));
    try testing.expect(sweep.raw == null and sweep.cropped == null);
    const pass: Ts = .{ .t1 = 0, .t2 = 0 };
    try testing.expectEqual(@as(?u32, null), sweep.step(2, .{ .cycles = 9 }, true, true, .{ .raw = pass, .cropped = pass }));
    try testing.expect(sweep.raw_within() and sweep.cropped_within());
}

/// The host's clock for `delay_on`: one cycle per read, and a count of each part of the path.
const PathCount = struct {
    var clock: u32 = 0;
    var branches: u32 = 0;
    var taken: u32 = 0;
    var reads: u32 = 0;

    fn reset() void {
        clock = 0;
        branches = 0;
        taken = 0;
        reads = 0;
    }

    fn branch(bit: u8) void {
        branches += 1;
        taken += bit;
    }

    fn read() u32 {
        reads += 1;
        clock += 1;
        return clock;
    }
};

/// One G3 delay step's passes as the image runs them: per pair, a warm-up pass on a fresh `k`,
/// then both sides; each pass's key built by `delay_key`, then `delay_on`. Spins per side.
fn delay_passes(keying: Keying, delay: u32, n: u32, random: std.Random) [2]u32 {
    var spins: [2]u32 = .{ 0, 0 };
    const fixed = fixed_scalar(.whole, .high_weight).?;
    for (0..n) |_| {
        var fresh: [32]u8 = undefined;
        random.bytes(&fresh);
        const warm = delay_key(keying, &fresh, random.int(u1));
        delay_on(PathCount, &warm, delay);
        for ([_]u1{ 0, 1 }) |s| {
            var k = fixed;
            if (s == 1) random.bytes(&k);
            const key = delay_key(keying, &k, random.int(u1));
            const before = PathCount.taken;
            delay_on(PathCount, &key, delay);
            spins[s] += PathCount.taken - before;
        }
    }
    return spins;
}

test "G3's A/A step counts the control's branches and clock reads, its spins independent of the side" {
    var prng = std.Random.DefaultPrng.init(0xa1a);
    const n = 4096;
    for ([_]u32{ 0, 1, 8 }) |delay| {
        var paths: [2]struct { branches: u32, taken: u32, reads: u32, spins: [2]u32 } = undefined;
        for ([_]Keying{ .class, .coin }, &paths) |keying, *path| {
            PathCount.reset();
            const spins = delay_passes(keying, delay, n, prng.random());
            path.* = .{ .branches = PathCount.branches, .taken = PathCount.taken, .reads = PathCount.reads, .spins = spins };
        }
        for (paths) |path| {
            // Every pass, a delay of 0 included, branches on the key.
            try testing.expectEqual(3 * n, path.branches);
            // Every pass that spins reads the clock delay + 1 times (one read to start, then until
            // `delay` have passed; a delay of 0 still reads twice), so a spin costs the same in both
            // steps.
            try testing.expectEqual(path.taken * (delay + 1 + @intFromBool(delay == 0)), path.reads);
            // Both steps spin on about half the random side.
            try testing.expect(path.spins[1] > n * 45 / 100 and path.spins[1] < n * 55 / 100);
        }
        // The control spins on every fixed pass (its k has bit 0 set); the A/A step on about half,
        // as on the random side: its sides differ in k, not in how often they spin.
        try testing.expectEqual(n, paths[0].spins[0]);
        try testing.expect(paths[1].spins[0] > n * 45 / 100 and paths[1].spins[0] < n * 55 / 100);
    }
    // The key keeps the rest of k: only bit 0 comes from the coin.
    const k: [32]u8 = @splat(0xa5);
    const key = delay_key(.coin, &k, 0);
    try testing.expectEqualSlices(u8, k[0..31], key[0..31]);
    try testing.expectEqual(0xa4, key[31]);
    try testing.expectEqual(0xa5, delay_key(.coin, &k, 1)[31]);
    try testing.expectEqual(0xa5, delay_key(.class, &k, 0)[31]);
}

/// A series' engine for the tests that logs every call: what a timed gate's prepare, warm-up,
/// pass and record would do on the chip.
const CallLog = struct {
    const Call = union(enum) { prepare: usize, warm_up, pass: u1, record: [2]u32 };

    calls: [64]Call = undefined,
    len: usize = 0,
    firsts: []const u1,
    /// The pair whose prepare, or whose pass on this side, gives null; or whose warm-up or record
    /// gives false.
    fail_prepare: ?usize = null,
    fail_warm_up: ?usize = null,
    fail_pass: ?struct { pair: usize, side: u1 } = null,
    fail_record: ?usize = null,
    pair: usize = 0,

    fn log(self: *CallLog, call: Call) void {
        self.calls[self.len] = call;
        self.len += 1;
    }

    pub fn prepare(self: *CallLog, i: usize) ?u1 {
        self.log(.{ .prepare = i });
        self.pair = i;
        if (self.fail_prepare == i) return null;
        return self.firsts[i];
    }

    pub fn warm_up(self: *CallLog) bool {
        self.log(.warm_up);
        return self.fail_warm_up != self.pair;
    }

    pub fn pass(self: *CallLog, which: u1) ?u32 {
        self.log(.{ .pass = which });
        if (self.fail_pass) |at| if (at.pair == self.pair and at.side == which) return null;
        // A sample that names its pair and side, so that the test sees where it was recorded.
        return @as(u32, @intCast(self.pair)) * 10 + which;
    }

    pub fn record(self: *CallLog, i: usize, samples: [2]u32) bool {
        std.debug.assert(i == self.pair);
        self.log(.{ .record = samples });
        return self.fail_record != i;
    }
};

test "a timed pair's two passes run back to back after one warm-up, recorded only after the second" {
    const firsts = [_]u1{ 1, 0, 1 };
    var engine: CallLog = .{ .firsts = &firsts };
    try testing.expect(run_pairs(u32, &engine, firsts.len));
    try testing.expectEqual(5 * firsts.len, engine.len);
    for (firsts, 0..) |first, i| {
        const calls = engine.calls[5 * i ..][0..5];
        try testing.expectEqual(CallLog.Call{ .prepare = i }, calls[0]);
        // One untimed warm-up, the last call before the first pass, so that the first pass
        // follows the pass's own call as the second does, whichever side is first.
        try testing.expectEqual(CallLog.Call.warm_up, calls[1]);
        // The two passes, in the pair's order, with nothing between them: no record, which is
        // where the samples are streamed, no prepare and no second warm-up.
        try testing.expectEqual(CallLog.Call{ .pass = first }, calls[2]);
        try testing.expectEqual(CallLog.Call{ .pass = first ^ 1 }, calls[3]);
        // Both samples, by side whatever the order they were taken in.
        const pair: u32 = @intCast(i);
        try testing.expectEqual(CallLog.Call{ .record = .{ pair * 10, pair * 10 + 1 } }, calls[4]);
    }
}

test "a series of timed pairs ends at a failed prepare, warm-up, pass or record, recording no partial pair" {
    const firsts = [_]u1{ 0, 1, 0 };
    {
        var engine: CallLog = .{ .firsts = &firsts, .fail_prepare = 1 };
        try testing.expect(!run_pairs(u32, &engine, firsts.len));
        try testing.expectEqual(6, engine.len);
        try testing.expectEqual(CallLog.Call{ .prepare = 1 }, engine.calls[5]);
    }
    {
        // Pair 1's warm-up fails: neither of its passes runs.
        var engine: CallLog = .{ .firsts = &firsts, .fail_warm_up = 1 };
        try testing.expect(!run_pairs(u32, &engine, firsts.len));
        try testing.expectEqual(7, engine.len);
        try testing.expectEqual(CallLog.Call.warm_up, engine.calls[6]);
    }
    {
        // The second pass of pair 1 fails: its first sample is never recorded.
        var engine: CallLog = .{ .firsts = &firsts, .fail_pass = .{ .pair = 1, .side = 0 } };
        try testing.expect(!run_pairs(u32, &engine, firsts.len));
        try testing.expectEqual(9, engine.len);
        try testing.expectEqual(CallLog.Call{ .pass = 1 }, engine.calls[7]);
        try testing.expectEqual(CallLog.Call{ .pass = 0 }, engine.calls[8]);
    }
    {
        var engine: CallLog = .{ .firsts = &firsts, .fail_record = 0 };
        try testing.expect(!run_pairs(u32, &engine, firsts.len));
        try testing.expectEqual(5, engine.len);
    }
}

/// `TwoPaths`' ops for the tests, logging every call.
const PathLog = struct {
    const Call = union(enum) {
        draw: usize,
        warm_up: u1,
        pass: struct { path: u1, side: u1 },
        record: struct { path: u1, pair: usize, samples: [2]u32, last: bool },
    };

    calls: [256]Call = undefined,
    len: usize = 0,
    fail_draw: ?usize = null,
    fail_warm_up: ?struct { pair: usize, path: u1 } = null,
    pair: usize = 0,

    fn log(self: *PathLog, call: Call) void {
        self.calls[self.len] = call;
        self.len += 1;
    }

    pub fn draw(self: *PathLog, pair: usize) bool {
        self.log(.{ .draw = pair });
        self.pair = pair;
        return self.fail_draw != pair;
    }

    pub fn warm_up(self: *PathLog, path: u1) bool {
        self.log(.{ .warm_up = path });
        if (self.fail_warm_up) |at| if (at.pair == self.pair and at.path == path) return false;
        return true;
    }

    pub fn pass(self: *PathLog, path: u1, at: u1) ?u32 {
        self.log(.{ .pass = .{ .path = path, .side = at } });
        // A sample that names its pair, path and side.
        return @as(u32, @intCast(self.pair)) * 100 + @as(u32, path) * 10 + at;
    }

    pub fn record(self: *PathLog, path: u1, pair: usize, samples: [2]u32, last: bool) bool {
        self.log(.{ .record = .{ .path = path, .pair = pair, .samples = samples, .last = last } });
        return true;
    }
};

test "each path of a two-path pair warms up before its passes, so each pass follows its own path's call" {
    const n = 24;
    var ops: PathLog = .{};
    var prng = std.Random.DefaultPrng.init(0x6f6e_6563_616c_6c31);
    var engine: TwoPaths(PathLog) = .{ .ops = &ops, .random = prng.random() };
    try testing.expect(run_pairs(u32, &engine, 2 * n));
    // Per pair: its draw, then per path a warm-up, two passes and a record.
    try testing.expectEqual(9 * n, ops.len);
    // Which path came first, and which side first on each path, over the series.
    var path_orders: [2]bool = @splat(false);
    var side_orders: [2][2]bool = @splat(@splat(false));
    for (0..n) |pair| {
        const calls = ops.calls[9 * pair ..][0..9];
        try testing.expectEqual(PathLog.Call{ .draw = pair }, calls[0]);
        const first_path = calls[1].warm_up;
        path_orders[first_path] = true;
        for (0..2) |step| {
            const at = 1 + 4 * step;
            const path = first_path ^ @as(u1, @intCast(step));
            // The step's warm-up is its own path's, last before its first pass.
            try testing.expectEqual(PathLog.Call{ .warm_up = path }, calls[at]);
            const first_side = calls[at + 1].pass.side;
            side_orders[path][first_side] = true;
            try testing.expectEqual(PathLog.Call{ .pass = .{ .path = path, .side = first_side } }, calls[at + 1]);
            // The second pass follows the first, of the same path, with nothing between.
            try testing.expectEqual(PathLog.Call{ .pass = .{ .path = path, .side = first_side ^ 1 } }, calls[at + 2]);
            const base: u32 = @as(u32, @intCast(pair)) * 100 + @as(u32, path) * 10;
            try testing.expectEqual(PathLog.Call{ .record = .{ .path = path, .pair = pair, .samples = .{ base, base + 1 }, .last = step == 1 } }, calls[at + 3]);
        }
    }
    // The order held under every path order and every side order on each path.
    try testing.expect(path_orders[0] and path_orders[1]);
    for (side_orders) |orders| try testing.expect(orders[0] and orders[1]);
    // Every timed pass's predecessor is a call of its own path: a warm-up or a timed pass.
    for (ops.calls[0..ops.len], 0..) |call, k| switch (call) {
        .pass => |p| switch (ops.calls[k - 1]) {
            .warm_up => |path| try testing.expectEqual(p.path, path),
            .pass => |q| try testing.expect(q.path == p.path and q.side != p.side),
            else => return error.TestUnexpectedResult,
        },
        else => {},
    };
}

test "a two-path series ends at a failed draw or warm-up, before that step's passes" {
    var prng = std.Random.DefaultPrng.init(1);
    {
        var ops: PathLog = .{ .fail_draw = 1 };
        var engine: TwoPaths(PathLog) = .{ .ops = &ops, .random = prng.random() };
        try testing.expect(!run_pairs(u32, &engine, 6));
        try testing.expectEqual(10, ops.len);
        try testing.expectEqual(PathLog.Call{ .draw = 1 }, ops.calls[9]);
    }
    // Pair 1's warm-up on either path fails: the series ends there, and none of that path's
    // passes in the pair runs.
    for ([_]u1{ 0, 1 }) |path| {
        var ops: PathLog = .{ .fail_warm_up = .{ .pair = 1, .path = path } };
        var engine: TwoPaths(PathLog) = .{ .ops = &ops, .random = prng.random() };
        try testing.expect(!run_pairs(u32, &engine, 6));
        try testing.expectEqual(PathLog.Call{ .warm_up = path }, ops.calls[ops.len - 1]);
        for (ops.calls[9..ops.len]) |call| switch (call) {
            .pass => |p| try testing.expect(p.path != path),
            else => {},
        };
    }
}

test "F2's control passes at or below its target" {
    try testing.expect(!f2_control_passes(null));
    try testing.expect(f2_control_passes(f2_sweep.first));
    try testing.expect(f2_control_passes(f2_control_target_cycles));
    try testing.expect(!f2_control_passes(f2_sweep.last));
}

test "F2's pair count is the fewest multiple of 256 at the goal at the design noise" {
    const goal = threshold + power_z;
    try testing.expectEqual(0, f2_pairs % 256);
    try testing.expect(expected_t(f2_control_target_cycles, f2_design_noise, f2_pairs) >= goal);
    try testing.expect(expected_t(f2_control_target_cycles, f2_design_noise, f2_pairs - 256) < goal);
    // The first F2 control step is below even chances at the design noise; the target is above.
    try testing.expect(expected_t(f2_sweep.first, f2_design_noise, f2_pairs) < threshold);
    try testing.expectEqual(0, g3_pairs % 256);
}
