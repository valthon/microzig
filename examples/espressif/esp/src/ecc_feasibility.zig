//! The ECC KAT image's feasibility modes on the ESP32-C6 (docs/design/esp-ecc-blinding.md,
//! Evidence, F) and its secret qualification on the ESP32-C6 and ESP32-H2 (Evidence,
//! Qualification, per key), run once after the node's `init`, inside its scope. Three images,
//! one mode each, because F2 alone takes longer than the rest:
//! - `openthread_ecc_feasibility` (`main`):
//!   1. Gate G2: with interrupts masked, the performance counter counts `BRANCH_TAKEN`, `INST`,
//!      `LOAD` and `STORE`, one per pass, around Prepare (fixed against random `k`, and fixed
//!      against random `r`) and around the curve check (fixed against random points); every count
//!      must be the same. Its positive control adds a branch on a bit of `k` inside the interval.
//!   2. Gate G3: Prepare timed in cycles with interrupts masked, `rules.g3_pairs` pairs of fixed
//!      against random `k`, each pair after an untimed warm-up pass and in a random order; Welch's
//!      t of the first and second order, raw and cropped; its positive control sweeps a
//!      `k`-dependent delay, and each step that first detects is followed by an A/A step at the
//!      same delay, keyed to a coin instead of `k`, which must pass. Each series prints its sides'
//!      least and largest sample, mean and variance.
//!   3. F1: `hal.ecc.multiply` alone, timed in cycles over the CC310's classes, each pair after
//!      an untimed warm-up multiplication.
//!   4. F3: blinded key generation, peer multiplication and signing against software, and the
//!      cost of Prepare alone.
//!   5. The Q-window wipe check: what `hal.ecc`'s release leaves in the C6's QX, QY and QZ.
//! - `openthread_ecc_feasibility_f2` (`f2`): F2, the blinded path through the whole
//!   `mbedtls_ecp_mul` call with the image's RNG over `rules.f2_pairs` pairs per class, and its
//!   positive control's delay sweep, each pair after an untimed warm-up pass.
//! - `openthread_ecc_qualify` (`qualify`), on either chip: G2 and G3 as in `main`, then for each
//!   configuration (`rules.configs`) F2 and its control, F3, and the secret holds, a blinded
//!   request that reports a fault once computed so that software recomputes it, timed as one
//!   hold; each configuration's `ESPECC qualify secret` line gives the `secret_max_us` a record
//!   entry would carry. The configurations are the image's `ecc_configs` build option
//!   (`rules.parse_configs`), interleaved pair by pair on the same inputs:
//!   `openthread_ecc_qualify_secure`, an H2 image, measures blinding alone and blinding with the
//!   H2's `SECURITY_MODE`; `openthread_ecc_qualify_secure_only`, also the H2's, the one-call
//!   request in that mode, given the scalar, for which the run adds F1 on its path beside the
//!   plain engine and the Q-window wipe check after it, before F2. No other image sets the
//!   security mode. A configuration the chip's revision cannot run fails the run before its
//!   parts.
//! G1, the listing gate, is a host gate: `zig build test` in `modules/p256-ct`.
//! Its one input is the console's abort line (`rules.abort_command`); it also stops at the mode's
//! `rules.time_limit_us`. Either ends the run where it is, as completion does. Every line goes
//! through `print`; the image repeats the report once the run has returned. The console is read
//! only between pairs and samples, never inside a timed or counted call; the run reports the
//! longest time between two such reads and the parts it began and ended in.
const std = @import("std");
const microzig = @import("microzig");
const ot = @import("openthread");
const rules = @import("ecc_feasibility_rules.zig");
const kat_rules = @import("ecc_kat_rules.zig");
const kat = @import("ecc_kat.zig");
const adapter = @import("ecc_provider.zig");
const cycles = @import("cycle_counter.zig");
const root = @import("root");
const c = ot.c;
const provider = ot.crypto_provider;
const hal = microzig.hal;
const ecc = hal.ecc;
const core = ecc.blinding_core;
const csr = microzig.cpu.csr;
const Ts = rules.Ts;
const pairs = rules.pairs;
const Mode = rules.Mode;

/// The configurations this image measures, in its `ecc_configs` order; `at` below is a position
/// in it.
const configs = adapter.configs;
/// Whether the image measures a one-call configuration, which adds F1 and the Q-window check.
const one_call = for (configs) |setting| {
    if (setting.one_call()) break true;
} else false;
const config_names = names: {
    var text: []const u8 = "";
    for (configs, 0..) |setting, at| text = text ++ (if (at == 0) "" else ",") ++ @tagName(setting);
    break :names text;
};

/// The position of the configuration the secret path runs in, set between calls, never inside
/// one.
var config_at: usize = 0;

fn use(at: usize) void {
    config_at = at;
    if (@TypeOf(adapter.config) != void) adapter.config = configs[at];
}

/// Each configuration's part of the qualification; F2, its control and F3 also fill the first
/// in `f2` and `main`.
var secrets: [configs.len]rules.Secret = @splat(.{});
/// Faults the run reported on purpose (the secret holds), which the provider's fault and retry
/// counts must equal.
var injected_faults: u32 = 0;

extern fn otPlatCryptoRandomGet(buffer: [*c]u8, size: u16) c_int;
extern fn microzig_sw_ecp_mul([*c]c.mbedtls_ecp_group, [*c]c.mbedtls_ecp_point, [*c]const c.mbedtls_mpi, [*c]const c.mbedtls_ecp_point, ?*const c.mbedtls_f_rng_t, ?*anyopaque) c_int;

/// The class fixed point and the curve check's fixed point: the CAVP ECC CDH peer of `ecc_kat.zig`.
const peer: [64]u8 = kat.cdh_qx ++ kat.cdh_qy;
/// Fixed scalars of the gates: `k` with bit 0 set, so the controls' bit is set on the fixed side
/// and set on about half of the random side; `r` any valid value other than `k`.
const gate_k = rules.fixed_scalar(.whole, .high_weight).?;
const gate_r = rules.fixed_scalar(.whole, .scalar_n_minus_one).?;

/// An F1 class's samples, and the calibration batch of a G3 series' crop.
var fixed_side: [pairs]u32 = undefined;
var random_side: [pairs]u32 = undefined;
var pooled: [2 * pairs]u32 = undefined;

fn now_us() u64 {
    return hal.time.get_time_since_boot().to_us();
}

/// How the run ended early, if it did.
var stopped: ?rules.Stop = null;
var run_start_us: u64 = 0;
var limit_us: u64 = 0;
var last_poll_us: u64 = 0;
var read_line: *const fn () ?[]const u8 = undefined;
/// How often the console is read, at most: rarely enough that the reads do not crowd the gates'
/// short pairs, often enough that an abort lands soon after the measurement in progress.
const poll_interval_us = 100 * std.time.us_per_ms;

/// The part the run is in, for a stop's line and the longest gap between checks.
var part: rules.Part = .gates;
var last_check: struct { us: u64 = 0, part: rules.Part = .gates } = .{};
/// The longest time between two calls of `stopping`, and the parts of its two ends: an abort
/// waits at most this plus `poll_interval_us` to be read.
var longest_gap: struct { us: u64 = 0, from: rules.Part = .gates, to: rules.Part = .gates } = .{};

/// Whether the run is to stop. Called only between measurements, never inside a timed or counted
/// call, so host traffic on the port never falls in a sample.
fn stopping() bool {
    if (stopped != null) return true;
    const now = now_us();
    const gap = now -% last_check.us;
    if (gap > longest_gap.us) longest_gap = .{ .us = gap, .from = last_check.part, .to = part };
    last_check = .{ .us = now, .part = part };
    if (now -% last_poll_us < poll_interval_us) return false;
    last_poll_us = now;
    stopped = rules.stop_for(read_line(), now - run_start_us, limit_us);
    return stopped != null;
}

/// `none`, `abort` or `time_limit`, for the idle loop's ready line.
pub fn stop_name() []const u8 {
    return if (stopped) |reason| @tagName(reason) else "none";
}

fn max_of(samples: []const u32) u32 {
    var m: u32 = 0;
    for (samples) |s| m = @max(m, s);
    return m;
}

/// A random scalar of the gates' `r`, which Prepare accepts: 2 ≤ r < n.
fn draw_r(random: std.Random) [32]u8 {
    while (true) {
        const r = kat_rules.scalar(random);
        if (std.mem.readInt(u256, &r, .big) >= 2) return r;
    }
}

/// x ‖ y of a random point, multiplied on the accelerator as a `public` request would be.
fn random_point(random: std.Random, generator: ecc.Point(.p256)) ?[64]u8 {
    const product = ecc.multiply(.p256, kat_rules.scalar(random), generator) catch return null;
    return product.x ++ product.y;
}

// ---- Gates G2 and G3: the core on the chip ----

/// Selects one event for the counter and starts it from zero (C6 TRM v1.2 §1.5.2 Registers
/// 1.22-1.24; the H2's are the same, H2 TRM v1.2 §1.5.2 Registers 1.22-1.24); null selects
/// `CYCLE`, as `cycle_counter.zig` does.
fn select(event: ?rules.Event) void {
    csr.mpcmr.write(.{ .count_en = 0, .count_sat = 0 });
    if (event) |e| switch (e) {
        .branch_taken => csr.mpcer.write(.{ .branch_taken = 1 }),
        .inst => csr.mpcer.write(.{ .inst = 1 }),
        .load => csr.mpcer.write(.{ .load = 1 }),
        .store => csr.mpcer.write(.{ .store = 1 }),
    } else csr.mpcer.write(.{ .cycle = 1 });
    csr.mpccr.write_raw(0);
    csr.mpcmr.write(.{ .count_en = 1, .count_sat = 0 });
}

/// G2's positive control: one branch on bit 0 of `k`, which the counts must show.
noinline fn branch_on_k(k: *const [32]u8) void {
    if ((k[31] & 1) != 0) asm volatile ("nop");
}

/// The cycle counter as `rules.delay_on` reads it. `branch` is the hook the host tests count with
/// and emits no code here; what `delay_on`'s own branch costs on the chip is not measured apart
/// (see `injected_cycles`).
const ChipClock = struct {
    pub inline fn branch(_: u8) void {}

    pub inline fn read() u32 {
        return cycles.read();
    }
};

/// The positive controls' delay: at least `delay` cycles when bit 0 of `key` is set.
noinline fn delay_on_key(key: *const [32]u8, delay: u32) void {
    rules.delay_on(ChipClock, key, delay);
}

const Interval = enum { prepare, prepare_branch, prepare_delay, curve_check };

/// The selected event over one interval, with interrupts masked. For the curve check `k` and `r`
/// are the point's x and y. `key` is what the delay reads (`rules.delay_key`).
fn count(comptime interval: Interval, k: *const [32]u8, r: *const [32]u8, key: *const [32]u8, delay: u32) u32 {
    var s: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &s);
    const one: [32]u8 = @as([31]u8, @splat(0)) ++ .{1};
    const section = microzig.interrupt.enter_critical_section();
    const start = csr.mpccr.read_raw();
    const mask = switch (interval) {
        .prepare => core.blind_prepare(k, r, &s),
        .prepare_branch => mask: {
            const m = core.blind_prepare(k, r, &s);
            branch_on_k(k);
            break :mask m;
        },
        .prepare_delay => mask: {
            const m = core.blind_prepare(k, r, &s);
            delay_on_key(key, delay);
            break :mask m;
        },
        .curve_check => core.on_curve(k, r, &one),
    };
    const elapsed = csr.mpccr.read_raw() -% start;
    section.leave();
    std.mem.doNotOptimizeAway(mask);
    return elapsed;
}

const Series = enum { k, r, point };

/// The inputs of one side of one pair: the fixed value or a fresh random one in the series' slot.
const Pair = struct {
    first: u1,
    k: [2][32]u8,
    r: [2][32]u8,

    /// Fixed against random `k`, a random `r` on each side.
    fn of_k(random: std.Random) Pair {
        return .{
            .first = random.int(u1),
            .k = .{ gate_k, kat_rules.scalar(random) },
            .r = .{ draw_r(random), draw_r(random) },
        };
    }

    fn draw(series: Series, random: std.Random, generator: ecc.Point(.p256)) ?Pair {
        var pair: Pair = .{ .first = random.int(u1), .k = undefined, .r = undefined };
        switch (series) {
            .k => return of_k(random),
            .r => {
                pair.k = .{ kat_rules.scalar(random), kat_rules.scalar(random) };
                pair.r = .{ gate_r, draw_r(random) };
            },
            .point => {
                const fresh = random_point(random, generator) orelse return null;
                pair.k = .{ peer[0..32].*, fresh[0..32].* };
                pair.r = .{ peer[32..].*, fresh[32..].* };
            },
        }
        return pair;
    }
};

/// G2 over one interval and series: the spread of each event over both sides of every pair.
fn g2_series(comptime print: anytype, comptime interval: Interval, series: Series, prng: *std.Random.DefaultPrng, generator: ecc.Point(.p256)) ?bool {
    var spreads: [std.enums.values(rules.Event).len]rules.Spread = @splat(.{});
    for (std.enums.values(rules.Event), &spreads) |event, *spread| {
        for (0..pairs) |_| {
            if (stopping()) return null;
            const pair = Pair.draw(series, prng.random(), generator) orelse return null;
            for ([_]u1{ pair.first, pair.first ^ 1 }) |side| {
                select(event);
                spread.add(count(interval, &pair.k[side], &pair.r[side], &pair.k[side], 0));
            }
        }
    }
    var identical = true;
    for (spreads) |spread| identical = identical and spread.identical();
    print("ESPECC g2 {s} series={s} branch_taken={d}..{d} inst={d}..{d} load={d}..{d} store={d}..{d} identical={}\r\n", .{
        @tagName(interval), @tagName(series),
        spreads[0].min,     spreads[0].max,
        spreads[1].min,     spreads[1].max,
        spreads[2].min,     spreads[2].max,
        spreads[3].min,     spreads[3].max,
        identical,
    });
    return identical;
}

/// One G3 series: every sample, and those at or below the crop threshold of its first `pairs`
/// pairs.
const PrepareSeries = struct { sides: rules.Sides, crop: u32 };

/// G3: Prepare timed in cycles, fixed against random `k`, over `rules.g3_pairs` pairs; with
/// `.prepare_delay`, followed by `delay` cycles on bit 0 of the key `keying` gives each pass
/// (`rules.delay_key`: the pass's `k` for a control step, a coin for an A/A step). Before each
/// pair both passes' keys, then one untimed pass on fresh inputs, so that neither side pays for
/// fetching the core again after the console's read between pairs and each timed pass follows a
/// pass. The pair's two passes then run back to back (`rules.run_pairs`); only after the second
/// are its samples kept or streamed: the first `pairs` pairs are kept to set the crop threshold,
/// then streamed as the rest are; every sample also goes to `figure`, when given.
fn g3_series(comptime interval: Interval, keying: rules.Keying, delay: u32, prng: *std.Random.DefaultPrng, figure: ?*kat_rules.Figure) ?PrepareSeries {
    select(null);
    const Engine = struct {
        random: std.Random,
        keying: rules.Keying,
        delay: u32,
        figure: ?*kat_rules.Figure,
        series: PrepareSeries = .{ .sides = .{}, .crop = std.math.maxInt(u32) },
        pair: Pair = undefined,
        keys: [2][32]u8 = undefined,

        pub fn prepare(self: *@This(), _: usize) ?u1 {
            if (stopping()) return null;
            self.pair = Pair.of_k(self.random);
            const first = self.pair.first;
            for ([_]u1{ first, first ^ 1 }) |side| self.keys[side] = rules.delay_key(self.keying, &self.pair.k[side], self.random.int(u1));
            return first;
        }

        pub fn warm_up(self: *@This()) bool {
            const k = kat_rules.scalar(self.random);
            const r = draw_r(self.random);
            const key = rules.delay_key(self.keying, &k, self.random.int(u1));
            _ = count(interval, &k, &r, &key, self.delay);
            return true;
        }

        pub fn pass(self: *@This(), side: u1) ?u32 {
            return count(interval, &self.pair.k[side], &self.pair.r[side], &self.keys[side], self.delay);
        }

        pub fn record(self: *@This(), i: usize, samples: [2]u32) bool {
            if (self.figure) |prepare_figure| for (samples) |sample| prepare_figure.add(sample);
            if (i < pairs) {
                fixed_side[i] = samples[0];
                random_side[i] = samples[1];
            } else {
                self.series.sides.add(true, samples[0], self.series.crop);
                self.series.sides.add(false, samples[1], self.series.crop);
            }
            if (i == pairs - 1) {
                self.series.crop = rules.crop_threshold(&fixed_side, &random_side, &pooled);
                for (fixed_side, random_side) |f, r| {
                    self.series.sides.add(true, f, self.series.crop);
                    self.series.sides.add(false, r, self.series.crop);
                }
            }
            return true;
        }
    };
    var engine: Engine = .{ .random = prng.random(), .keying = keying, .delay = delay, .figure = figure };
    if (!rules.run_pairs(u32, &engine, rules.g3_pairs)) return null;
    return engine.series;
}

/// The cycles the control's delay adds when the bit is set, over a few tries (`rules.Injected`):
/// passes with the bit set alternate with passes with it clear, so this is the cost of taking the
/// branch and spinning against not, under that alternation. It does not measure what the branch
/// costs when one side always takes it and the other at random, as in a control step.
fn injected_cycles(delay: u32) rules.Injected {
    var set = gate_k;
    set[31] |= 1;
    var clear = gate_k;
    clear[31] &= 0xfe;
    var with: [8]u32 = undefined;
    var without: [8]u32 = undefined;
    for (&with, &without) |*w, *wo| {
        w.* = count(.prepare_delay, &set, &gate_r, &set, delay);
        wo.* = count(.prepare_delay, &clear, &gate_r, &clear, delay);
    }
    return .of(&with, &without);
}

/// The gates G2, then G3, each part's `_ran` set when it ran to its end. G3 runs only after G2
/// has: an early end of G2 ends the gates.
fn gates(comptime print: anytype, verdict: *rules.Verdict, prng: *std.Random.DefaultPrng, generator: ecc.Point(.p256), prepare: *kat_rules.Figure) void {
    defer cycles.start();
    verdict.g2_ran = g2(print, verdict, prng, generator);
    if (!verdict.g2_ran or stopped != null) return;
    verdict.g3_ran = g3(print, verdict, prng, prepare);
}

/// G2: Prepare's series and the curve check's, and the control.
fn g2(comptime print: anytype, verdict: *rules.Verdict, prng: *std.Random.DefaultPrng, generator: ecc.Point(.p256)) bool {
    const k = g2_series(print, .prepare, .k, prng, generator) orelse return false;
    const r = g2_series(print, .prepare, .r, prng, generator) orelse return false;
    const point = g2_series(print, .curve_check, .point, prng, generator) orelse return false;
    verdict.g2_prepare = k and r;
    verdict.g2_curve = point;
    const control = g2_series(print, .prepare_branch, .k, prng, generator) orelse return false;
    verdict.g2_control_fails = !control;
    print("ESPECC g2_control prepare_branch identical={} fails={}\r\n", .{ control, !control });
    return true;
}

/// G3: Prepare timed in cycles, its control sweep and A/A steps.
fn g3(comptime print: anytype, verdict: *rules.Verdict, prng: *std.Random.DefaultPrng, prepare: *kat_rules.Figure) bool {
    const base = g3_series(.prepare, .class, 0, prng, prepare) orelse return false;
    const raw = base.sides.raw();
    const cropped = base.sides.cropped();
    verdict.g3 = raw.passes() and cropped.passes();
    print("ESPECC g3 prepare n={d} {f} {f} fixed_max_cycles={d} random_max_cycles={d} crop_cycles={d} cropped_fixed_n={d} cropped_random_n={d} {f} {f} passes={}\r\n", .{
        rules.g3_pairs,                 raw.fields("")[0],               raw.fields("")[1],
        base.sides.fixed.max,           base.sides.random.max,           base.crop,
        base.sides.fixed_cropped.count, base.sides.random_cropped.count, cropped.fields("cropped_")[0],
        cropped.fields("cropped_")[1],  verdict.g3,
    });
    g3_stats(print, "base", 0, base);

    var sweep: rules.PrepareSweep = .{};
    var delay: ?u32 = rules.g3_sweep.first;
    while (delay) |d| {
        const step = g3_series(.prepare_delay, .class, d, prng, null) orelse return false;
        const injected = injected_cycles(d);
        const step_raw = step.sides.raw();
        const step_cropped = step.sides.cropped();
        print("ESPECC g3_control delay_cycles={d} injected_cycles={d} injected_saturated={} {f} {f} crop_cycles={d} {f} {f} detects={} cropped_detects={}\r\n", .{
            d,
            injected.cycles,
            injected.saturated,
            step_raw.fields("")[0],
            step_raw.fields("")[1],
            step.crop,
            step_cropped.fields("cropped_")[0],
            step_cropped.fields("cropped_")[1],
            step_raw.detects(),
            step_cropped.detects(),
        });
        g3_stats(print, "control", d, step);
        // The A/A step at this delay, when the step's detection needs one to count.
        var aa: ?rules.Aa = null;
        if (sweep.needs_aa(injected, step_raw.detects(), step_cropped.detects())) {
            const aa_series = g3_series(.prepare_delay, .coin, d, prng, null) orelse return false;
            const result: rules.Aa = .{ .raw = aa_series.sides.raw(), .cropped = aa_series.sides.cropped() };
            print("ESPECC g3_aa delay_cycles={d} keying=coin {f} {f} crop_cycles={d} {f} {f} passes={} cropped_passes={}\r\n", .{
                d,
                result.raw.fields("")[0],
                result.raw.fields("")[1],
                aa_series.crop,
                result.cropped.fields("cropped_")[0],
                result.cropped.fields("cropped_")[1],
                result.raw.passes(),
                result.cropped.passes(),
            });
            g3_stats(print, "aa", d, aa_series);
            aa = result;
        }
        delay = sweep.step(d, injected, step_raw.detects(), step_cropped.detects(), aa);
    }
    verdict.g3_aa_passes = sweep.aa_passes();
    verdict.g3_control_detected = sweep.raw_within();
    verdict.g3_control_cropped_detected = sweep.cropped_within();
    print("ESPECC g3_control bound_cycles={d} aa_steps={d} aa_failed_delay_cycles={?d} aa_passes={} detected_injected_cycles={?d} cropped_detected_injected_cycles={?d} within_bound={} cropped_within_bound={}\r\n", .{
        rules.g3_control_max_cycles,
        sweep.aa_steps,
        sweep.aa_failed_at,
        sweep.aa_passes(),
        if (sweep.raw) |at| at.injected.cycles else null,
        if (sweep.cropped) |at| at.injected.cycles else null,
        verdict.g3_control_detected,
        verdict.g3_control_cropped_detected,
    });
    return true;
}

/// One G3 series' sides, raw and cropped: count, least and largest sample, mean and variance
/// (n - 1), in cycles.
fn g3_stats(comptime print: anytype, comptime series: []const u8, delay: u32, sides: PrepareSeries) void {
    const Stat = struct { name: []const u8, fixed: rules.Stream, random: rules.Stream };
    for ([_]Stat{
        .{ .name = "raw", .fixed = sides.sides.fixed, .random = sides.sides.random },
        .{ .name = "cropped", .fixed = sides.sides.fixed_cropped, .random = sides.sides.random_cropped },
    }) |stat| {
        print("ESPECC g3_stats series=" ++ series ++ " delay_cycles={d} stat={s} fixed_n={d} fixed_min={?d} fixed_max={?d} fixed_mean={d:.3} fixed_var={d:.3} random_n={d} random_min={?d} random_max={?d} random_mean={d:.3} random_var={d:.3}\r\n", .{
            delay,
            stat.name,
            stat.fixed.count,
            if (stat.fixed.count == 0) null else stat.fixed.min,
            if (stat.fixed.count == 0) null else stat.fixed.max,
            stat.fixed.mean,
            stat.fixed.variance(),
            stat.random.count,
            if (stat.random.count == 0) null else stat.random.min,
            if (stat.random.count == 0) null else stat.random.max,
            stat.random.mean,
            stat.random.variance(),
        });
    }
}

// ---- F1: the unblinded engine ----

/// F1: `hal.ecc.multiply` timed in cycles over the CC310's classes, `pairs` pairs a class. Each
/// pair is a timed pair (`rules.run_pairs`): its inputs, then one untimed multiplication of a
/// fresh scalar, then its two timed passes back to back.
fn f1(comptime print: anytype, verdict: *rules.Verdict, prng: *std.Random.DefaultPrng, generator: ecc.Point(.p256)) bool {
    const fixed_point: ecc.Point(.p256) = .{ .x = kat.cdh_qx, .y = kat.cdh_qy };
    const Engine = struct {
        random: std.Random,
        generator: ecc.Point(.p256),
        class: rules.Class,
        scalars: [2][32]u8 = undefined,
        points: [2]ecc.Point(.p256) = .{ fixed_point, fixed_point },

        fn failed(self: *const @This(), err: anyerror) void {
            print("ESPECC f1 {s}: {s}\r\n", .{ rules.class_name(.engine, self.class), @errorName(err) });
        }

        pub fn prepare(self: *@This(), _: usize) ?u1 {
            if (stopping()) return null;
            const first = self.random.int(u1);
            self.scalars = .{ rules.fixed_scalar(.engine, self.class) orelse kat_rules.scalar(self.random), kat_rules.scalar(self.random) };
            if (self.class == .point) {
                const fresh = random_point(self.random, self.generator) orelse return null;
                self.points[1] = .{ .x = fresh[0..32].*, .y = fresh[32..].* };
            }
            return first;
        }

        pub fn warm_up(self: *@This()) bool {
            var scalar = kat_rules.scalar(self.random);
            defer std.crypto.secureZero(u8, &scalar);
            const product = ecc.multiply(.p256, scalar, fixed_point) catch |err| {
                self.failed(err);
                return false;
            };
            std.mem.doNotOptimizeAway(product);
            return true;
        }

        pub fn pass(self: *@This(), side: u1) ?u32 {
            const start = cycles.read();
            const product = ecc.multiply(.p256, self.scalars[side], self.points[side]) catch |err| {
                self.failed(err);
                return null;
            };
            const elapsed = cycles.read() -% start;
            std.mem.doNotOptimizeAway(product);
            return elapsed;
        }

        pub fn record(self: *@This(), i: usize, samples: [2]u32) bool {
            std.crypto.secureZero(u8, std.mem.asBytes(&self.scalars));
            fixed_side[i] = samples[0];
            random_side[i] = samples[1];
            return true;
        }
    };
    for (std.enums.values(rules.Class)) |class| {
        var engine: Engine = .{ .random = prng.random(), .generator = generator, .class = class };
        defer std.crypto.secureZero(u8, std.mem.asBytes(&engine.scalars));
        if (!rules.run_pairs(u32, &engine, pairs)) return false;
        const ts = Ts.of(&fixed_side, &random_side);
        verdict.f1_shows_difference = verdict.f1_shows_difference or ts.detects();
        print("ESPECC f1 {s} n={d} {f} {f} fixed_max_cycles={d} random_max_cycles={d} detects={}\r\n", .{
            rules.class_name(.engine, class), pairs, ts.fields("")[0], ts.fields("")[1], max_of(&fixed_side), max_of(&random_side), ts.detects(),
        });
    }
    return true;
}

// ---- The wrapper `run` enters while F2 and F3 hold it ----

/// What the counted wrapper saw since the last `reset`.
const Seen = struct {
    secret_requests: u32 = 0,
    secret_done: u32 = 0,
    public_requests: u32 = 0,
    /// Cycles of the last secret `blinded_run`.
    inner: u32 = 0,
};
var seen: Seen = .{};
/// F2's positive control: the delay its timed wrapper adds after the blinded call.
var control_delay: u32 = 0;

/// The counted passes: secret requests on the blinded path in the current configuration, timed
/// inside in cycles and in microseconds, the largest of which is the configuration's
/// `run_max_us`; public requests on the deployed path.
fn counted_run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, rng: provider.Rng) ?provider.Failure {
    if (secrecy == .public) {
        seen.public_requests += 1;
        return adapter.deployed_run(out, scalar, point, secrecy, adapter.no_rng);
    }
    seen.secret_requests += 1;
    const start_us = now_us();
    const start = cycles.read();
    const failure = adapter.blinded_run(out, scalar, point, rng);
    seen.inner = cycles.read() -% start;
    const elapsed_us = now_us() - start_us;
    if (failure == null) {
        seen.secret_done += 1;
        const figure = &secrets[config_at].run_max_us;
        figure.* = @max(figure.*, elapsed_us);
    }
    return failure;
}

/// The timed passes: the same paths, counted as the counted passes are but not timed inside, and
/// the control's delay.
fn timed_run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, rng: provider.Rng) ?provider.Failure {
    if (secrecy == .public) {
        seen.public_requests += 1;
        return adapter.deployed_run(out, scalar, point, secrecy, adapter.no_rng);
    }
    seen.secret_requests += 1;
    const failure = adapter.blinded_run(out, scalar, point, rng);
    if (failure == null) seen.secret_done += 1;
    if (control_delay != 0) delay_on_key(scalar, control_delay);
    return failure;
}

// ---- F2: the blinded path through the whole call ----

/// One mbedtls scalar and point.
const Term = struct {
    m: c.mbedtls_mpi,
    p: c.mbedtls_ecp_point,

    fn init(self: *Term) void {
        c.mbedtls_mpi_init(&self.m);
        c.mbedtls_ecp_point_init(&self.p);
    }

    fn free(self: *Term) void {
        c.mbedtls_mpi_free(&self.m);
        c.mbedtls_ecp_point_free(&self.p);
    }

    fn load(self: *Term, group: *const c.mbedtls_ecp_group, scalar: *const [32]u8, point: *const [64]u8) bool {
        const encoded = [1]u8{4} ++ point.*;
        return c.mbedtls_mpi_read_binary(&self.m, scalar, scalar.len) == 0 and
            c.mbedtls_ecp_point_read_binary(group, &self.p, &encoded, encoded.len) == 0;
    }
};

fn encode(group: *const c.mbedtls_ecp_group, point: *const c.mbedtls_ecp_point, bytes: *[65]u8) bool {
    var len: usize = 0;
    return c.mbedtls_ecp_point_write_binary(group, point, c.MBEDTLS_ECP_PF_UNCOMPRESSED, &len, bytes, bytes.len) == 0;
}

const Whole = struct { provider: u32, inner: u32 };

/// The timed pass of one term: `mbedtls_ecp_mul` on the hardware group, taken once more when an
/// entropy reseed fell in it. A sample counts only when its one secret request finished on the
/// blinded path: one the provider declined ran in software and is no sample of it. The product
/// goes to `bytes`.
fn timed_whole(comptime print: anytype, group: *c.mbedtls_ecp_group, term: *const Term, bytes: *[65]u8) ?u32 {
    adapter.kat_run = timed_run;
    var out: c.mbedtls_ecp_point = undefined;
    c.mbedtls_ecp_point_init(&out);
    defer c.mbedtls_ecp_point_free(&out);
    var retaken = false;
    while (true) {
        const entropy_before = root.entropy_calls;
        const faults_before = provider.counts(.p256).faults;
        seen = .{};
        const start = cycles.read();
        const rc = c.mbedtls_ecp_mul(group, &out, &term.m, &term.p, kat.stack_rng, null);
        const elapsed = cycles.read() -% start;
        const faulted = provider.counts(.p256).faults != faults_before;
        switch (kat_rules.judge_call(rc, faulted, root.entropy_calls != entropy_before, retaken)) {
            .sample => {
                if (seen.secret_requests != 1 or seen.secret_done != 1 or seen.public_requests != 0) {
                    print("ESPECC whole timed: secret={d}/{d} public={d}\r\n", .{ seen.secret_done, seen.secret_requests, seen.public_requests });
                    return null;
                }
                return if (encode(group, &out, bytes)) elapsed else null;
            },
            .retake => retaken = true,
            .fault, .call_error, .reseed_again => {
                print("ESPECC whole timed: rc={d} faulted={} retaken={}\r\n", .{ rc, faulted, retaken });
                return null;
            },
        }
    }
}

/// One side of one F2 pair: the counted pass, whose one secret request must finish on the
/// blinded path, then the timed pass, whose products must be equal. The counted product goes to
/// `counted` for software's check after the pair, and `equal` says whether the two matched.
fn whole_sample(comptime print: anytype, groups: kat.Groups, scalar: *const [32]u8, point: *const [64]u8, counted: *[65]u8, equal: *bool) ?Whole {
    var term: Term = undefined;
    term.init();
    defer term.free();
    if (!term.load(groups.hardware, scalar, point)) return null;
    var timed: [65]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &timed);

    var out: c.mbedtls_ecp_point = undefined;
    c.mbedtls_ecp_point_init(&out);
    defer c.mbedtls_ecp_point_free(&out);
    adapter.kat_run = counted_run;
    seen = .{};
    const faults_before = provider.counts(.p256).faults;
    const rc = c.mbedtls_ecp_mul(groups.hardware, &out, &term.m, &term.p, kat.stack_rng, null);
    if (rc != 0 or seen.secret_requests != 1 or seen.secret_done != 1 or seen.public_requests != 0 or
        provider.counts(.p256).faults != faults_before or !encode(groups.hardware, &out, counted))
    {
        print("ESPECC whole counted: rc={d} secret={d}/{d} public={d}\r\n", .{ rc, seen.secret_done, seen.secret_requests, seen.public_requests });
        return null;
    }
    const inner = seen.inner;
    const elapsed = timed_whole(print, groups.hardware, &term, &timed) orelse return null;
    equal.* = std.mem.eql(u8, counted, &timed);
    return .{ .provider = elapsed, .inner = inner };
}

/// F2's warm-up: one timed pass of `scalar` and `point`, its time and product discarded, loaded
/// and freed as `whole_sample` loads and frees its term, so that the counted pass after it follows
/// what the second side's counted pass follows. False when the pass failed.
fn warm_whole(comptime print: anytype, group: *c.mbedtls_ecp_group, scalar: *const [32]u8, point: *const [64]u8) bool {
    var term: Term = undefined;
    term.init();
    defer term.free();
    if (!term.load(group, scalar, point)) return false;
    var bytes: [65]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &bytes);
    return timed_whole(print, group, &term, &bytes) != null;
}

/// Whether software's product of `scalar` and `point` is `counted`; null when software failed.
fn software_matches(groups: kat.Groups, scalar: *const [32]u8, point: *const [64]u8, counted: *const [65]u8) ?bool {
    var term: Term = undefined;
    term.init();
    defer term.free();
    if (!term.load(groups.hardware, scalar, point)) return null;
    var reference_bytes: [65]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &reference_bytes);
    var reference: c.mbedtls_ecp_point = undefined;
    c.mbedtls_ecp_point_init(&reference);
    defer c.mbedtls_ecp_point_free(&reference);
    if (microzig_sw_ecp_mul(groups.reference, &reference, &term.m, &term.p, kat.stack_rng, null) != 0 or
        !encode(groups.reference, &reference, &reference_bytes)) return null;
    return std.mem.eql(u8, counted, &reference_bytes);
}

/// The inputs of one side of an F2 or control pair.
fn class_inputs(class: rules.Class, random: std.Random, generator: ecc.Point(.p256), scalars: *[2][32]u8, points: *[2][64]u8) bool {
    scalars.* = .{ rules.fixed_scalar(.whole, class) orelse kat_rules.scalar(random), kat_rules.scalar(random) };
    points.* = .{ peer, peer };
    if (class == .point) points[1] = random_point(random, generator) orelse return false;
    return true;
}

/// F2 in every configuration: each pair's inputs are drawn once and taken by each configuration
/// in a random order, each with its two sides in a random order. Each configuration's two sides
/// are one timed pair (`rules.run_pairs`): a warm-up, one timed pass of a fresh scalar in the
/// configuration (`warm_whole`), then each side's counted pass and its timed pass; the software
/// check of every `rules.f2_software_every`th pair and the streaming run after the pair's second
/// side. Sets each configuration's `f2` and `point`.
fn f2(comptime print: anytype, verdict: *rules.Verdict, groups: kat.Groups, prng: *std.Random.DefaultPrng, generator: ecc.Point(.p256)) bool {
    const Engine = struct {
        groups: kat.Groups,
        random: std.Random,
        generator: ecc.Point(.p256),
        class: rules.Class,
        matches: *bool,
        outer: [configs.len][2]rules.Stream = @splat(.{ .{}, .{} }),
        inner: [configs.len][2]rules.Stream = @splat(.{ .{}, .{} }),
        software_checked: [configs.len]u32 = @splat(0),
        scalars: [2][32]u8 = undefined,
        points: [2][64]u8 = undefined,
        counted: [2][65]u8 = undefined,
        equal: [2]bool = undefined,
        software: bool = false,
        first_config: usize = 0,
        at: usize = 0,
        pair: usize = 0,
        /// A sample or software's check failed, rather than the run stopping or a draw failing.
        failed: bool = false,

        fn wipe(self: *@This()) void {
            std.crypto.secureZero(u8, std.mem.asBytes(&self.scalars));
            std.crypto.secureZero(u8, std.mem.asBytes(&self.counted));
        }

        /// Step `j` is configuration step `j % configs.len` of pair `j / configs.len`.
        pub fn prepare(self: *@This(), j: usize) ?u1 {
            const step = j % configs.len;
            self.pair = j / configs.len;
            if (step == 0) {
                if (stopping()) return null;
                self.software = self.pair % rules.f2_software_every == 0;
                if (!class_inputs(self.class, self.random, self.generator, &self.scalars, &self.points)) return null;
                self.first_config = self.random.uintLessThan(usize, configs.len);
            }
            self.at = (self.first_config + step) % configs.len;
            use(self.at);
            return self.random.int(u1);
        }

        /// In the configuration just set, so that the first side's counted pass follows a timed
        /// pass, as the second side's does.
        pub fn warm_up(self: *@This()) bool {
            var scalar = kat_rules.scalar(self.random);
            defer std.crypto.secureZero(u8, &scalar);
            self.failed = !warm_whole(print, self.groups.hardware, &scalar, &peer);
            return !self.failed;
        }

        pub fn pass(self: *@This(), side: u1) ?Whole {
            const sample = whole_sample(print, self.groups, &self.scalars[side], &self.points[side], &self.counted[side], &self.equal[side]);
            self.failed = sample == null;
            return sample;
        }

        pub fn record(self: *@This(), _: usize, samples: [2]Whole) bool {
            var equal = self.equal[0] and self.equal[1];
            if (self.software) for (0..2) |side| {
                const same = software_matches(self.groups, &self.scalars[side], &self.points[side], &self.counted[side]) orelse {
                    self.failed = true;
                    return false;
                };
                equal = equal and same;
            };
            std.crypto.secureZero(u8, std.mem.asBytes(&self.counted));
            if (!equal) {
                if (self.matches.*) print("ESPECC whole: a product differs (software compared: {})\r\n", .{self.software});
                self.matches.* = false;
            }
            for (samples, 0..) |sample, side| {
                self.outer[self.at][side].add(sample.provider);
                self.inner[self.at][side].add(sample.inner);
            }
            self.software_checked[self.at] += 2 * @as(u32, @intFromBool(self.software));
            return true;
        }
    };
    var every_class: [configs.len]bool = @splat(true);
    var point_class: [configs.len]bool = @splat(false);
    for (std.enums.values(rules.Class)) |class| {
        var engine: Engine = .{ .groups = groups, .random = prng.random(), .generator = generator, .class = class, .matches = &verdict.results_match };
        defer engine.wipe();
        if (!rules.run_pairs(Whole, &engine, rules.f2_pairs * configs.len)) {
            if (engine.failed) print("ESPECC whole_ttest_provider {s} config={s}: pair {d} failed\r\n", .{ @tagName(class), @tagName(configs[engine.at]), engine.pair });
            return false;
        }
        for (configs, 0..) |setting, at| {
            const ts = Ts.of_streams(engine.outer[at][0], engine.outer[at][1]);
            const inner_ts = Ts.of_streams(engine.inner[at][0], engine.inner[at][1]);
            every_class[at] = every_class[at] and ts.passes();
            if (class == .point) point_class[at] = ts.passes();
            print("ESPECC whole_ttest_provider {s} config={s} n={d} t1={d:.2} t2={d:.2} inner_t={d:.2} fixed_max_cycles={d} random_max_cycles={d} software_checked={d} passes={}\r\n", .{
                @tagName(class),         @tagName(setting),       rules.f2_pairs,              ts.t1,       ts.t2, inner_ts.t1,
                engine.outer[at][0].max, engine.outer[at][1].max, engine.software_checked[at], ts.passes(),
            });
        }
    }
    for (&secrets, every_class, point_class) |*secret, every, point| {
        secret.f2 = every;
        secret.point = point;
    }
    return true;
}

/// F2's positive control: the timed passes of `scalar_one` with `delay` cycles after the
/// blinded call when bit 0 of `k` is set (always on the fixed side, k = 1). Both sides' terms and
/// a warm-up term of a fresh scalar are loaded before the pair; the warm-up term's timed pass,
/// untimed, comes last before the pair's two timed passes, so that each follows a timed pass
/// whichever side is first, and the two run back to back (`rules.run_pairs`); the samples are
/// streamed after them.
fn f2_control_step(comptime print: anytype, groups: kat.Groups, prng: *std.Random.DefaultPrng, generator: ecc.Point(.p256), delay: u32) ?Ts {
    control_delay = delay;
    defer control_delay = 0;
    const Engine = struct {
        groups: kat.Groups,
        random: std.Random,
        generator: ecc.Point(.p256),
        sides: [2]rules.Stream = .{ .{}, .{} },
        scalars: [2][32]u8 = undefined,
        points: [2][64]u8 = undefined,
        warm_scalar: [32]u8 = undefined,
        /// The two sides', then the warm-up's.
        terms: [3]Term = undefined,
        bytes: [3][65]u8 = undefined,
        loaded: bool = false,

        /// Frees the pair's terms and zeroes its secrets.
        fn release(self: *@This()) void {
            if (self.loaded) for (&self.terms) |*term| term.free();
            self.loaded = false;
            std.crypto.secureZero(u8, std.mem.asBytes(&self.scalars));
            std.crypto.secureZero(u8, &self.warm_scalar);
            std.crypto.secureZero(u8, std.mem.asBytes(&self.bytes));
        }

        pub fn prepare(self: *@This(), _: usize) ?u1 {
            if (stopping()) return null;
            const first = self.random.int(u1);
            if (!class_inputs(.scalar_one, self.random, self.generator, &self.scalars, &self.points)) return null;
            for (&self.terms) |*term| term.init();
            self.loaded = true;
            for (self.terms[0..2], &self.scalars, &self.points) |*term, *scalar, *point| {
                if (!term.load(self.groups.hardware, scalar, point)) return null;
            }
            self.warm_scalar = kat_rules.scalar(self.random);
            if (!self.terms[2].load(self.groups.hardware, &self.warm_scalar, &peer)) return null;
            return first;
        }

        pub fn warm_up(self: *@This()) bool {
            return timed_whole(print, self.groups.hardware, &self.terms[2], &self.bytes[2]) != null;
        }

        pub fn pass(self: *@This(), side: u1) ?u32 {
            return timed_whole(print, self.groups.hardware, &self.terms[side], &self.bytes[side]);
        }

        pub fn record(self: *@This(), _: usize, samples: [2]u32) bool {
            self.release();
            for (&self.sides, samples) |*side, sample| side.add(sample);
            return true;
        }
    };
    var engine: Engine = .{ .groups = groups, .random = prng.random(), .generator = generator };
    defer engine.release();
    if (!rules.run_pairs(u32, &engine, rules.f2_pairs)) return null;
    return Ts.of_streams(engine.sides[0], engine.sides[1]);
}

/// F2's control in configuration `at`: sets its `f2_control_detected`.
fn f2_control(comptime print: anytype, groups: kat.Groups, prng: *std.Random.DefaultPrng, generator: ecc.Point(.p256), at: usize) bool {
    use(at);
    const Sweep = struct {
        groups: kat.Groups,
        prng: *std.Random.DefaultPrng,
        generator: ecc.Point(.p256),
        failed: *bool,
        fn detected(self: @This(), delay: u32) bool {
            const ts = f2_control_step(print, self.groups, self.prng, self.generator, delay) orelse {
                self.failed.* = true;
                return true;
            };
            print("ESPECC whole_ttest_control scalar_one config={s} n={d} delay_cycles={d} t1={d:.2} t2={d:.2} detects={}\r\n", .{ @tagName(configs[config_at]), rules.f2_pairs, delay, ts.t1, ts.t2, ts.detects() });
            return ts.detects();
        }
    };
    var failed = false;
    const smallest = rules.smallest_detected(rules.f2_sweep.first, rules.f2_sweep.last, Sweep{
        .groups = groups,
        .prng = prng,
        .generator = generator,
        .failed = &failed,
    }, Sweep.detected);
    if (failed) return false;
    secrets[at].f2_control_detected = rules.f2_control_passes(smallest);
    print("ESPECC whole_ttest_control config={s} smallest_detected_cycles={?d} target_cycles={d} within_target={}\r\n", .{
        @tagName(configs[at]), smallest, rules.f2_control_target_cycles, secrets[at].f2_control_detected,
    });
    return true;
}

// ---- F3: cost ----

const cost_samples = 16;
const cost_operations = [_]kat_rules.Operation{ .keygen, .peer_mul, .sign };

/// One call of `operation` on the secret path in the configuration at `setting` (route `whole`,
/// the counted wrapper, which must see one secret request finish) or, with null, in software
/// (route `steps`, no wrapper), in microseconds.
fn cost_call(comptime print: anytype, comptime operation: kat_rules.Operation, setting: ?usize, groups: kat.Groups, in: *const kat.Inputs, bytes: *[65]u8) ?u64 {
    const blinded = setting != null;
    if (setting) |at| use(at);
    ot.set_ecp_route(if (blinded) .whole else .steps);
    adapter.kat_run = if (blinded) counted_run else null;
    defer ot.set_ecp_route(.whole);
    var out: kat.Output = undefined;
    out.init();
    defer out.free();
    seen = .{};
    const faults_before = provider.counts(.p256).faults;
    const start = now_us();
    const rc = kat.entry(operation, false, groups.hardware, in, &out);
    const elapsed = now_us() - start;
    const want: u32 = if (blinded) 1 else 0;
    if (rc != 0 or seen.secret_requests != want or seen.secret_done != want or seen.public_requests != 0 or
        provider.counts(.p256).faults != faults_before or !out.encode(operation, groups.hardware, bytes))
    {
        print("ESPECC cost {s} config={s}: rc={d} secret={d}/{d} public={d}\r\n", .{ @tagName(operation), if (setting) |at| @tagName(configs[at]) else "software", rc, seen.secret_done, seen.secret_requests, seen.public_requests });
        return null;
    }
    return elapsed;
}

/// F3: each sample's inputs taken in software and in every configuration, in a random order.
/// Sets each configuration's `f3`.
fn f3(comptime print: anytype, verdict: *rules.Verdict, groups: kat.Groups, prng: *std.Random.DefaultPrng, prepare: kat_rules.Figure) bool {
    var in: kat.Inputs = undefined;
    in.init();
    defer in.free();
    // Index 0 is software, index 1 + `at` configuration `at`.
    const sides = configs.len + 1;
    var cheaper: [configs.len]bool = @splat(true);
    inline for (cost_operations) |operation| {
        var figures: [sides]rules.Cost = @splat(.{});
        for (0..cost_samples) |sample| {
            if (stopping()) return false;
            if (!in.draw(groups, prng.random())) {
                print("ESPECC cost inputs failed\r\n", .{});
                return false;
            }
            var encoded: [sides][65]u8 = @splat(@splat(0));
            defer std.crypto.secureZero(u8, std.mem.asBytes(&encoded));
            const first = prng.random().uintLessThan(usize, sides);
            for (0..sides) |step| {
                const side = (first + step) % sides;
                const setting: ?usize = if (side == 0) null else side - 1;
                const us = cost_call(print, operation, setting, groups, &in, &encoded[side]) orelse return false;
                figures[side].add(us);
            }
            if (operation != .keygen) for (encoded[1..], configs) |*bytes, setting| {
                // The first difference of the run is printed, so that the report keeps its room.
                if (!std.mem.eql(u8, &encoded[0], bytes)) {
                    if (verdict.results_match) print("ESPECC cost {s} config={s} sample {d}: the path and software differ\r\n", .{ @tagName(operation), @tagName(setting), sample });
                    verdict.results_match = false;
                }
            };
        }
        for (configs, 0..) |setting, at| {
            const ok = rules.cheaper(figures[at + 1], figures[0]);
            cheaper[at] = cheaper[at] and ok;
            print("ESPECC cost {s} config={s} n={d} path_mean_us={d} path_max_us={d} software_mean_us={d} software_max_us={d} cheaper={}\r\n", .{
                @tagName(operation), @tagName(setting), cost_samples, figures[at + 1].mean(), figures[at + 1].max, figures[0].mean(), figures[0].max, ok,
            });
        }
    }
    print("ESPECC cost prepare n={d} mean_cycles={d} max_cycles={d}\r\n", .{ prepare.samples, prepare.mean(), prepare.max });
    for (&secrets, cheaper) |*secret, ok| secret.f3 = ok;
    return true;
}

// ---- The secret holds ----

/// The secret holds' wrapper: the counted pass's blinded request, then, once it has computed, a
/// fault in place of its product, so that the dispatcher recomputes the request in software with
/// the caller's RNG.
fn faulting_run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, rng: provider.Rng) ?provider.Failure {
    const failure = counted_run(out, scalar, point, secrecy, rng);
    if (secrecy == .public or failure != null) return failure;
    injected_faults += 1;
    return .hardware_fault;
}

/// One secret hold in the current configuration: `mbedtls_ecp_mul` of `term` on the hardware
/// group with the faulting wrapper, so validation, the blinded call and the software
/// recomputation, timed in microseconds as the one hold they make; taken once more when an
/// entropy reseed fell in it. Null when the call fails, the provider did not count exactly one
/// fault and one retry, or the product differs from software's.
fn secret_hold(comptime print: anytype, groups: kat.Groups, term: *const Term, verdict: *rules.Verdict) ?u64 {
    adapter.kat_run = faulting_run;
    defer adapter.kat_run = null;
    var out: c.mbedtls_ecp_point = undefined;
    c.mbedtls_ecp_point_init(&out);
    defer c.mbedtls_ecp_point_free(&out);
    var retaken = false;
    while (true) {
        seen = .{};
        const entropy_before = root.entropy_calls;
        const before = provider.counts(.p256);
        const injected_before = injected_faults;
        const start = now_us();
        const rc = c.mbedtls_ecp_mul(groups.hardware, &out, &term.m, &term.p, kat.stack_rng, null);
        const elapsed = now_us() - start;
        const after = provider.counts(.p256);
        const one_retry = injected_faults - injected_before == 1 and after.faults -% before.faults == 1 and
            after.retries -% before.retries == 1 and seen.secret_requests == 1 and seen.secret_done == 1 and
            seen.public_requests == 0;
        if (rc != 0 or !one_retry) {
            print("ESPECC qualify secret_hold config={s}: rc={d} secret={d}/{d} public={d} injected={d} faults={d} retries={d}\r\n", .{
                @tagName(configs[config_at]),      rc,                            seen.secret_done,                seen.secret_requests, seen.public_requests,
                injected_faults - injected_before, after.faults -% before.faults, after.retries -% before.retries,
            });
            return null;
        }
        // The first difference of the run is printed, so that the report keeps its room.
        const matched = verdict.results_match;
        if (!same_as_software(groups, term, &out, verdict) and matched)
            print("ESPECC qualify secret_hold config={s}: the product differs from software's\r\n", .{@tagName(configs[config_at])});
        if (root.entropy_calls == entropy_before) return elapsed;
        if (retaken) {
            print("ESPECC qualify secret_hold config={s}: reseeded twice\r\n", .{@tagName(configs[config_at])});
            return null;
        }
        retaken = true;
    }
}

/// Whether `product` is software's `term` product; a difference clears `results_match`.
fn same_as_software(groups: kat.Groups, term: *const Term, product: *const c.mbedtls_ecp_point, verdict: *rules.Verdict) bool {
    var reference: c.mbedtls_ecp_point = undefined;
    c.mbedtls_ecp_point_init(&reference);
    defer c.mbedtls_ecp_point_free(&reference);
    var expected: [65]u8 = @splat(0);
    var got: [65]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &expected);
    defer std.crypto.secureZero(u8, &got);
    const same = microzig_sw_ecp_mul(groups.reference, &reference, &term.m, &term.p, kat.stack_rng, null) == 0 and
        encode(groups.reference, &reference, &expected) and encode(groups.hardware, product, &got) and
        std.mem.eql(u8, &expected, &got);
    if (!same) verdict.results_match = false;
    return same;
}

/// The secret holds: `cost_samples` random scalars on the fixed point, each taken by every
/// configuration in a random order. Sets each configuration's `retry_max_us`.
fn holds(comptime print: anytype, verdict: *rules.Verdict, groups: kat.Groups, prng: *std.Random.DefaultPrng) bool {
    const random = prng.random();
    var figures: [configs.len]rules.Cost = @splat(.{});
    for (0..cost_samples) |_| {
        if (stopping()) return false;
        var scalar = kat_rules.scalar(random);
        defer std.crypto.secureZero(u8, &scalar);
        var term: Term = undefined;
        term.init();
        defer term.free();
        if (!term.load(groups.hardware, &scalar, &peer)) return false;
        const first = random.uintLessThan(usize, configs.len);
        for (0..configs.len) |step| {
            const at = (first + step) % configs.len;
            use(at);
            figures[at].add(secret_hold(print, groups, &term, verdict) orelse return false);
        }
    }
    for (configs, figures, &secrets) |setting, figure, *secret| {
        secret.retry_max_us = figure.max;
        print("ESPECC qualify secret_hold config={s} n={d} mean_us={d} max_us={d}\r\n", .{ @tagName(setting), figure.samples, figure.mean(), figure.max });
    }
    return true;
}

// ---- The Q windows ----

/// The image's RNG as the driver's `Rng`.
fn fill_random(_: *anyopaque, buf: []u8) error{RngFailed}!void {
    var rest = buf;
    while (rest.len != 0) {
        const n: u16 = @intCast(@min(rest.len, std.math.maxInt(u16)));
        if (otPlatCryptoRandomGet(rest.ptr, n) != 0) return error.RngFailed;
        rest = rest[n..];
    }
}

/// The engine's reset pulse, as `hal.ecc`'s `pulse_reset`.
fn q_control_reset() void {
    if (comptime hal.compatibility.chip == .esp32_h2) {
        const PCR = microzig.chip.peripherals.PCR;
        PCR.ECC_CONF.modify_one("ECC_RST_EN", 1);
        PCR.ECC_CONF.modify_one("ECC_RST_EN", 0);
    } else hal.system.peripheral_reset(.{ .crypto_ecc = true });
}

/// The control of the wipe check: one mode-3 multiplication of G by 2, released as `hal.ecc`
/// released the engine before it zeroed the C6's Q windows (K, PX and PY zeroed, then reset,
/// memory power-down and clock off), so that the words mode 3 writes there stay for the next
/// owner. It powers the engine up and down as `hal.ecc`'s `power_up` and `power_down` do on the
/// chip, reset pulse included. The run holds the node's scope, so nothing else uses the engine.
/// The product, little-endian words of x then y, goes to `product`; true when the calculation
/// finished.
fn q_control(generator: ecc.Point(.p256), product: *[16]u32) bool {
    const ECC = microzig.chip.peripherals.ECC;
    const CPU = microzig.chip.peripherals.ECC_CPU;
    const PCR = microzig.chip.peripherals.PCR;
    const h2 = comptime hal.compatibility.chip == .esp32_h2;
    const suffixes = .{ "0", "1", "2", "3", "4", "5", "6", "7" };
    if (h2) PCR.ECC_CONF.modify_one("ECC_CLK_EN", 1) else hal.system.enable_clocks_and_release_reset(.{ .crypto_ecc = true });
    PCR.ECC_PD_CTRL.modify(.{ .ECC_MEM_PD = 0, .ECC_MEM_FORCE_PD = 0 });
    q_control_reset();
    if (h2) PCR.ECDSA_CONF.modify_one("ECDSA_RST_EN", 0);
    // K = 2 and P = G, little-endian words as `hal.ecc` writes them; Q cleared, so that what the
    // count finds there is what this calculation wrote.
    inline for (suffixes, 0..) |w, i| {
        @field(CPU, "K" ++ w).write(.{ .VALUE = if (i == 0) 2 else 0 });
        @field(CPU, "PX" ++ w).write(.{ .VALUE = std.mem.readInt(u32, generator.x[28 - 4 * i ..][0..4], .big) });
        @field(CPU, "PY" ++ w).write(.{ .VALUE = std.mem.readInt(u32, generator.y[28 - 4 * i ..][0..4], .big) });
        inline for (.{ "QX", "QY", "QZ" }) |bank| @field(CPU, bank ++ w).write(.{ .VALUE = 0 });
    }
    ECC.MULT_INT_ENA.write(.{ .CALC_DONE_INT_ENA = 0 });
    ECC.MULT_INT_CLR.write(.{ .CALC_DONE_INT_CLR = 1 });
    ECC.MULT_CONF.write(.{ .KEY_LENGTH = 1, .WORK_MODE = 3, .MEM_CLOCK_GATE_FORCE_ON = 1, .SECURITY_MODE = 0, .START = 1 });
    var done = false;
    for (0..10_000_000) |_| {
        if (ECC.MULT_INT_RAW.read().CALC_DONE_INT_RAW == 1) {
            done = true;
            break;
        }
    }
    ECC.MULT_INT_CLR.write(.{ .CALC_DONE_INT_CLR = 1 });
    // A calculation that did not finish is stopped by the reset pulse.
    if (!done) q_control_reset();
    inline for (suffixes, 0..) |w, i| {
        product[i] = @field(CPU, "PX" ++ w).read().VALUE;
        product[8 + i] = @field(CPU, "PY" ++ w).read().VALUE;
    }
    inline for (.{ "K", "PX", "PY" }) |bank| inline for (suffixes) |w| @field(CPU, bank ++ w).write(.{ .VALUE = 0 });
    if (h2) PCR.ECC_CONF.modify_one("ECC_RST_EN", 1) else hal.system.peripheral_reset_set(.{ .crypto_ecc = true });
    PCR.ECC_PD_CTRL.modify(.{ .ECC_MEM_PD = 1, .ECC_MEM_FORCE_PU = 0 });
    if (h2) PCR.ECC_CONF.modify_one("ECC_CLK_EN", 0) else hal.system.clocks_enable_clear(.{ .crypto_ecc = true });
    return done;
}

fn residue(comptime print: anytype) ?u32 {
    return ecc.q_residue_words() catch |err| {
        print("ESPECC q_wipe q_residue_words: {s}\r\n", .{@errorName(err)});
        return null;
    };
}

/// The Q-window wipe check (docs/design/esp-ecc-blinding.md, Evidence, F):
/// `hal.ecc.q_residue_words` counts the nonzero words of QX, QY and QZ as the driver's own power-up
/// finds them, after the earlier parts' requests, after the control, and after one `multiply` and
/// one `multiply_blinded` of G by 2. The control must leave words there; it and `multiply_blinded`
/// must compute `multiply`'s 2G; no driver release may leave any word.
fn q_wipe(comptime print: anytype, verdict: *rules.Verdict, generator: ecc.Point(.p256)) bool {
    const words = 24;
    const before = residue(print) orelse return false;
    var product: [16]u32 = undefined;
    const control_done = q_control(generator, &product);
    const control_nonzero = residue(print) orelse return false;

    const two: [32]u8 = @as([31]u8, @splat(0)) ++ .{2};
    const expected = ecc.multiply(.p256, two, generator) catch |err| {
        print("ESPECC q_wipe multiply: {s}\r\n", .{@errorName(err)});
        return false;
    };
    const after_multiply = residue(print) orelse return false;
    var expected_words: [16]u32 = undefined;
    for (0..8) |i| {
        expected_words[i] = std.mem.readInt(u32, expected.x[28 - 4 * i ..][0..4], .big);
        expected_words[8 + i] = std.mem.readInt(u32, expected.y[28 - 4 * i ..][0..4], .big);
    }
    var dummy: u8 = 0;
    const rng: ecc.Rng = .{ .context = &dummy, .fill = fill_random };
    const point = generator.x ++ generator.y;
    var out: [64]u8 = undefined;
    ecc.multiply_blinded(&two, &point, rng, &out) catch |err| {
        print("ESPECC q_wipe multiply_blinded: {s}\r\n", .{@errorName(err)});
        return false;
    };
    const after_blinded = residue(print) orelse return false;

    // The control's product and the blinded product are both 2G, as `multiply` gives it.
    const product_ok = std.mem.eql(u32, &expected_words, &product) and std.mem.eql(u8, &out, &(expected.x ++ expected.y));
    verdict.q_control_kept = control_done and product_ok and control_nonzero != 0;
    verdict.q_wiped = before == 0 and after_multiply == 0 and after_blinded == 0;
    print("ESPECC q_wipe before={d} control_nonzero={d} after_multiply={d} after_blinded={d} of={d} control_done={} product_ok={} kept={} wiped={}\r\n", .{
        before, control_nonzero, after_multiply, after_blinded, words, control_done, product_ok, verdict.q_control_kept, verdict.q_wiped,
    });
    return true;
}

/// The Q-window check after the one-call configuration at `at`: `q_wipe`'s counts after the
/// earlier parts, after the control and after one `multiply`, then after one
/// `multiply_secure_only` of G by 2, whose product must be `multiply`'s. Sets its
/// `q_control_kept` and `q_wiped`.
fn q_wipe_one_call(comptime print: anytype, generator: ecc.Point(.p256), at: usize) bool {
    const secret = &secrets[at];
    const before = residue(print) orelse return false;
    var product: [16]u32 = undefined;
    const control_done = q_control(generator, &product);
    const control_nonzero = residue(print) orelse return false;
    const two: [32]u8 = @as([31]u8, @splat(0)) ++ .{2};
    const expected = ecc.multiply(.p256, two, generator) catch |err| {
        print("ESPECC q_wipe config={s} multiply: {s}\r\n", .{ @tagName(configs[at]), @errorName(err) });
        return false;
    };
    const after_multiply = residue(print) orelse return false;
    var expected_words: [16]u32 = undefined;
    for (0..8) |i| {
        expected_words[i] = std.mem.readInt(u32, expected.x[28 - 4 * i ..][0..4], .big);
        expected_words[8 + i] = std.mem.readInt(u32, expected.y[28 - 4 * i ..][0..4], .big);
    }
    const point = generator.x ++ generator.y;
    var out: [64]u8 = undefined;
    ecc.multiply_secure_only(&two, &point, &out) catch |err| {
        print("ESPECC q_wipe config={s} multiply_secure_only: {s}\r\n", .{ @tagName(configs[at]), @errorName(err) });
        return false;
    };
    const after_path = residue(print) orelse return false;
    const product_ok = std.mem.eql(u32, &expected_words, &product) and std.mem.eql(u8, &out, &(expected.x ++ expected.y));
    secret.q_control_kept = control_done and product_ok and control_nonzero != 0;
    secret.q_wiped = before == 0 and after_multiply == 0 and after_path == 0;
    print("ESPECC q_wipe config={s} before={d} control_nonzero={d} after_multiply={d} after_path={d} of={d} control_done={} product_ok={} kept={} wiped={}\r\n", .{
        @tagName(configs[at]), before, control_nonzero, after_multiply, after_path, 24, control_done, product_ok, secret.q_control_kept, secret.q_wiped,
    });
    return true;
}

/// The samples of F1 on a one-call configuration's path; the plain engine's go to F1's own.
var path_fixed: [pairs]u32 = undefined;
var path_random: [pairs]u32 = undefined;

/// F1 on the one-call configuration at `at`: its path, `hal.ecc.multiply_secure_only`, timed in
/// cycles over F1's classes and pair count, interleaved with the plain engine, `hal.ecc.multiply`,
/// its control: each pair's inputs are taken by both in a random order, each with its two sides
/// in a random order, and both products of a side must be equal. Each path's two sides are one
/// timed pair (`rules.TwoPaths` over `rules.run_pairs`): one untimed call of that path on a fresh
/// scalar and `peer`, then its two timed passes back to back, so that each timed pass follows a
/// call of its own path whichever path and side is first. Every class of the path must pass both
/// orders; the plain engine must detect in at least one. Sets its `f1` and `f1_control_detected`.
fn f1_one_call(comptime print: anytype, verdict: *rules.Verdict, prng: *std.Random.DefaultPrng, generator: ecc.Point(.p256), at: usize) bool {
    const Ops = struct {
        random: std.Random,
        generator: ecc.Point(.p256),
        class: rules.Class,
        at: usize,
        verdict: *rules.Verdict,
        scalars: [2][32]u8 = undefined,
        points: [2][64]u8 = undefined,
        /// By path, then side.
        products: [2][2][64]u8 = undefined,

        fn wipe(self: *@This()) void {
            std.crypto.secureZero(u8, std.mem.asBytes(&self.scalars));
            std.crypto.secureZero(u8, std.mem.asBytes(&self.products));
        }

        /// The call `path` times, for the timed passes and the warm-up alike: 1 the
        /// configuration's path, 0 the plain engine. False when it failed, printed.
        fn call(self: *const @This(), path: u1, scalar: *const [32]u8, point: *const [64]u8, out: *[64]u8) bool {
            if (path == 1) {
                ecc.multiply_secure_only(scalar, point, out) catch |err| {
                    print("ESPECC f1 {s} config={s}: {s}\r\n", .{ rules.class_name(.engine, self.class), @tagName(configs[self.at]), @errorName(err) });
                    return false;
                };
            } else {
                const product = ecc.multiply(.p256, scalar.*, .{ .x = point[0..32].*, .y = point[32..].* }) catch |err| {
                    print("ESPECC f1 {s}: {s}\r\n", .{ rules.class_name(.engine, self.class), @errorName(err) });
                    return false;
                };
                out.* = product.x ++ product.y;
            }
            return true;
        }

        pub fn draw(self: *@This(), _: usize) bool {
            if (stopping()) return false;
            self.scalars = .{ rules.fixed_scalar(.engine, self.class) orelse kat_rules.scalar(self.random), kat_rules.scalar(self.random) };
            self.points = .{ peer, peer };
            if (self.class == .point) self.points[1] = random_point(self.random, self.generator) orelse return false;
            return true;
        }

        pub fn warm_up(self: *@This(), path: u1) bool {
            var scalar = kat_rules.scalar(self.random);
            defer std.crypto.secureZero(u8, &scalar);
            var out: [64]u8 = undefined;
            defer std.crypto.secureZero(u8, &out);
            return self.call(path, &scalar, &peer, &out);
        }

        pub fn pass(self: *@This(), path: u1, side: u1) ?u32 {
            const start = cycles.read();
            if (!self.call(path, &self.scalars[side], &self.points[side], &self.products[path][side])) return null;
            return cycles.read() -% start;
        }

        pub fn record(self: *@This(), path: u1, i: usize, samples: [2]u32, last: bool) bool {
            if (path == 1) {
                path_fixed[i] = samples[0];
                path_random[i] = samples[1];
            } else {
                fixed_side[i] = samples[0];
                random_side[i] = samples[1];
            }
            if (!last) return true;
            if (!std.mem.eql(u8, std.mem.asBytes(&self.products[0]), std.mem.asBytes(&self.products[1]))) {
                if (self.verdict.results_match) print("ESPECC f1 {s} config={s} pair {d}: the path's product differs from the plain engine's\r\n", .{ rules.class_name(.engine, self.class), @tagName(configs[self.at]), i });
                self.verdict.results_match = false;
            }
            self.wipe();
            return true;
        }
    };
    const secret = &secrets[at];
    var every_class = true;
    var control_detects = false;
    for (std.enums.values(rules.Class)) |class| {
        var ops: Ops = .{ .random = prng.random(), .generator = generator, .class = class, .at = at, .verdict = verdict };
        defer ops.wipe();
        var engine: rules.TwoPaths(Ops) = .{ .ops = &ops, .random = prng.random() };
        if (!rules.run_pairs(u32, &engine, 2 * pairs)) return false;
        const plain = Ts.of(&fixed_side, &random_side);
        const secure = Ts.of(&path_fixed, &path_random);
        control_detects = control_detects or plain.detects();
        every_class = every_class and secure.passes();
        print("ESPECC f1 {s} n={d} {f} {f} fixed_max_cycles={d} random_max_cycles={d} detects={}\r\n", .{
            rules.class_name(.engine, class), pairs, plain.fields("")[0], plain.fields("")[1], max_of(&fixed_side), max_of(&random_side), plain.detects(),
        });
        print("ESPECC f1 {s} config={s} n={d} {f} {f} fixed_max_cycles={d} random_max_cycles={d} passes={}\r\n", .{
            rules.class_name(.engine, class), @tagName(configs[at]), pairs, secure.fields("")[0], secure.fields("")[1], max_of(&path_fixed), max_of(&path_random), secure.passes(),
        });
    }
    secret.f1 = every_class;
    secret.f1_control_detected = control_detects;
    return true;
}

// ---- The run ----

/// The run's checks: each prints its `SELFTEST` line and is counted.
const Checks = struct {
    passed: u32 = 0,
    failed: u32 = 0,

    fn check(self: *Checks, comptime print: anytype, name: []const u8, ok: bool) void {
        if (ok) self.passed += 1 else self.failed += 1;
        print("SELFTEST ecc_feasibility {s} {s}\r\n", .{ name, if (ok) "PASS" else "FAIL" });
    }

    /// After a part: true, with the stop counted as a failure and printed, when the run stopped
    /// in it. The part's own checks are not printed, as they did not run whole.
    fn ended(self: *Checks, comptime print: anytype) bool {
        const reason = stopped orelse return false;
        self.failed += 1;
        print("SELFTEST ecc_feasibility STOPPED reason={s} during={s}\r\n", .{ @tagName(reason), @tagName(part) });
        return true;
    }
};

/// `line` is the console's next whole line, or null: `CommandLine.read_command`. Prints, in this
/// order: the mode's lines and checks, a `STOPPED` line if the run stopped, the `abort_poll` line
/// and the `DONE` line.
pub fn run(comptime mode: Mode, comptime print: anytype, line: *const fn () ?[]const u8) void {
    comptime {
        const chip = hal.compatibility.chip;
        if (chip != .esp32_c6 and chip != .esp32_h2) @compileError("the secret qualification runs on the ESP32-C6 and ESP32-H2");
        if (mode != .qualify and chip != .esp32_c6) @compileError("the feasibility modes are the ESP32-C6's (docs/design/esp-ecc-blinding.md, F)");
        if (mode != .qualify and (configs.len != 1 or configs[0] != .blinded)) @compileError("only the qualification measures configurations other than blinding alone");
    }
    read_line = line;
    run_start_us = now_us();
    limit_us = rules.time_limit_us(mode, configs.len);
    last_poll_us = run_start_us;
    part = switch (mode) {
        .main, .qualify => .gates,
        .f2 => .f2,
    };
    last_check = .{ .us = run_start_us, .part = part };
    longest_gap = .{ .from = part, .to = part };
    stopped = null;
    var checks: Checks = .{};
    measure(mode, print, &checks);
    print("ESPECC abort_poll longest_gap_us={d} from={s} to={s} read_interval_us={d}\r\n", .{
        longest_gap.us, @tagName(longest_gap.from), @tagName(longest_gap.to), poll_interval_us,
    });
    print("SELFTEST ecc_feasibility DONE mode={s} pass={d} fail={d}\r\n", .{ @tagName(mode), checks.passed, checks.failed });
}

/// Every part of the mode and its verdict.
fn measure(comptime mode: Mode, comptime print: anytype, checks: *Checks) void {
    const revision = adapter.chip_revision();
    // The eFuse state a secret entry records beside the revision (docs/design/esp-ecc-blinding.md,
    // Record and lookup); the C6 has no such eFuse and prints false.
    print("ESPECC build_key chip={s} optimize={s} revision={d} (v{d}.{d}) ecc_force_const_time={} mode=feasibility_{s} configs={s} pairs={d} g3_pairs={d} f2_pairs={d} time_limit_s={d}\r\n", .{
        @tagName(hal.compatibility.chip), @tagName(@import("builtin").mode), revision,     revision / 100, revision % 100,
        hal.ecc.force_const_time(),       @tagName(mode),                    config_names, pairs,          rules.g3_pairs,
        rules.f2_pairs,                   limit_us / std.time.us_per_s,
    });
    cycles.start();
    secrets = @splat(.{});
    injected_faults = 0;
    defer use(0);
    defer adapter.kat_run = null;
    defer ot.set_ecp_route(.whole);

    var group: c.mbedtls_ecp_group = undefined;
    c.mbedtls_ecp_group_init(&group);
    defer c.mbedtls_ecp_group_free(&group);
    var reference: c.mbedtls_ecp_group = undefined;
    c.mbedtls_ecp_group_init(&reference);
    defer c.mbedtls_ecp_group_free(&reference);
    var g: [65]u8 = undefined;
    if (c.mbedtls_ecp_group_load(&group, c.MBEDTLS_ECP_DP_SECP256R1) != 0 or
        c.mbedtls_ecp_group_load(&reference, c.MBEDTLS_ECP_DP_SECP256R1) != 0 or
        !encode(&group, &group.G, &g))
    {
        checks.check(print, "load_group", false);
        return;
    }
    const groups: kat.Groups = .{ .hardware = &group, .reference = &reference };
    const generator: ecc.Point(.p256) = .{ .x = g[1..33].*, .y = g[33..65].* };

    // The classes' random side is drawn from a generator seeded by the image's RNG, so each run
    // draws new inputs.
    var seed: [8]u8 = undefined;
    if (otPlatCryptoRandomGet(&seed, seed.len) != 0) {
        checks.check(print, "seed", false);
        return;
    }
    var prng = std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed, .little));

    var verdict: rules.Verdict = .{};
    switch (mode) {
        .main => {
            var prepare: kat_rules.Figure = .{};
            part = .gates;
            gates(print, &verdict, &prng, generator, &prepare);
            if (checks.ended(print)) return;
            gate_checks(mode, print, checks, verdict);
            part = .f1;
            verdict.f1_ran = f1(print, &verdict, &prng, generator);
            if (checks.ended(print)) return;
            checks.check(print, "f1_ran", verdict.f1_ran);
            checks.check(print, "f1_shows_difference", verdict.f1_shows_difference);
            ot.set_ecp_route(.whole);
            part = .f3;
            verdict.f3_ran = f3(print, &verdict, groups, &prng, prepare);
            verdict.f3 = secrets[0].f3;
            if (checks.ended(print)) return;
            checks.check(print, "f3_ran", verdict.f3_ran);
            checks.check(print, "f3_blinded_cheaper", verdict.f3);
            part = .q_wipe;
            verdict.q_wipe_ran = q_wipe(print, &verdict, generator);
            checks.check(print, "q_wipe_ran", verdict.q_wipe_ran);
            checks.check(print, "q_control_kept", verdict.q_control_kept);
            checks.check(print, "q_wiped", verdict.q_wiped);
        },
        .f2 => {
            // Every secret multiplication on the whole route, where `run` enters the wrapper.
            ot.set_ecp_route(.whole);
            part = .f2;
            verdict.f2_ran = f2(print, &verdict, groups, &prng, generator);
            verdict.f2 = secrets[0].f2;
            if (checks.ended(print)) return;
            checks.check(print, "f2_ran", verdict.f2_ran);
            checks.check(print, "f2_under_threshold", verdict.f2);
            part = .f2_control;
            verdict.f2_control_ran = f2_control(print, groups, &prng, generator, 0);
            verdict.f2_control_detected = secrets[0].f2_control_detected;
            if (checks.ended(print)) return;
            checks.check(print, "f2_control_ran", verdict.f2_control_ran);
            checks.check(print, "f2_control_detected", verdict.f2_control_detected);
        },
        .qualify => {
            // A configuration the chip's revision cannot run fails the run before its parts: the
            // security mode needs an H2 at revision 1.2 or later (ESP-IDF v6.1.1
            // esp32h2/include/hal/ecc_ll.h, `ESP_CHIP_REV_ABOVE(…, 102)`; ESP32-H2 Errata v1.4
            // §3.12, ECC-11400), which `hal.ecc` also refuses.
            var available = true;
            inline for (configs) |setting| if (setting.security_mode() and revision < 102) {
                print("ESPECC qualify config={s} unavailable revision={d} (the security mode needs 102 or later)\r\n", .{ @tagName(setting), revision });
                available = false;
            };
            checks.check(print, "configs_available", available);
            if (!available) return;
            var prepare: kat_rules.Figure = .{};
            part = .gates;
            gates(print, &verdict, &prng, generator, &prepare);
            if (checks.ended(print)) return;
            gate_checks(mode, print, checks, verdict);
            if (comptime one_call) inline for (configs, 0..) |setting, at| if (comptime setting.one_call()) {
                part = .f1;
                secrets[at].f1_ran = f1_one_call(print, &verdict, &prng, generator, at);
                if (checks.ended(print)) return;
                checks.check(print, "f1_ran_" ++ @tagName(setting), secrets[at].f1_ran);
                checks.check(print, "f1_under_threshold_" ++ @tagName(setting), secrets[at].f1);
                checks.check(print, "f1_control_detected_" ++ @tagName(setting), secrets[at].f1_control_detected);
                part = .q_wipe;
                secrets[at].q_wipe_ran = q_wipe_one_call(print, generator, at);
                checks.check(print, "q_wipe_ran_" ++ @tagName(setting), secrets[at].q_wipe_ran);
                checks.check(print, "q_control_kept_" ++ @tagName(setting), secrets[at].q_control_kept);
                checks.check(print, "q_wiped_" ++ @tagName(setting), secrets[at].q_wiped);
            };
            // Every secret multiplication on the whole route, where `run` enters the wrapper.
            ot.set_ecp_route(.whole);
            part = .f2;
            const f2_ran = f2(print, &verdict, groups, &prng, generator);
            if (checks.ended(print)) return;
            for (&secrets) |*secret| secret.f2_ran = f2_ran;
            checks.check(print, "f2_ran", f2_ran);
            inline for (configs, 0..) |setting, at| {
                checks.check(print, "f2_under_threshold_" ++ @tagName(setting), secrets[at].f2);
                checks.check(print, "f2_point_class_" ++ @tagName(setting), secrets[at].point);
            }
            part = .f2_control;
            inline for (configs, 0..) |setting, at| {
                secrets[at].f2_control_ran = f2_control(print, groups, &prng, generator, at);
                if (checks.ended(print)) return;
                checks.check(print, "f2_control_ran_" ++ @tagName(setting), secrets[at].f2_control_ran);
                checks.check(print, "f2_control_detected_" ++ @tagName(setting), secrets[at].f2_control_detected);
            }
            ot.set_ecp_route(.whole);
            part = .f3;
            const f3_ran = f3(print, &verdict, groups, &prng, prepare);
            if (checks.ended(print)) return;
            for (&secrets) |*secret| secret.f3_ran = f3_ran;
            checks.check(print, "f3_ran", f3_ran);
            inline for (configs, 0..) |setting, at| checks.check(print, "f3_path_cheaper_" ++ @tagName(setting), secrets[at].f3);
            ot.set_ecp_route(.whole);
            part = .secret_hold;
            const holds_ran = holds(print, &verdict, groups, &prng);
            if (checks.ended(print)) return;
            for (&secrets) |*secret| secret.holds_ran = holds_ran;
            checks.check(print, "secret_holds_ran", holds_ran);
        },
    }
    checks.check(print, "results_match_software", verdict.results_match);
    const p256 = provider.counts(.p256);
    // The secret holds' faults, and nothing else.
    verdict.no_faults = p256.faults == injected_faults and p256.retries == injected_faults;
    checks.check(print, "p256_no_faults", verdict.no_faults);
    switch (mode) {
        .main => print("ESPECC feasibility mode=main f0_on_chip={} f1={} f3={} q_wiped={} results_match={} no_faults={} complete={} passes={} (G1 is the host gate; feasible needs both modes)\r\n", .{
            verdict.f0_on_chip(), verdict.f1_shows_difference, verdict.f3, verdict.q_wiped, verdict.results_match, verdict.no_faults, verdict.complete(mode), verdict.passes(mode),
        }),
        .f2 => print("ESPECC feasibility mode=f2 f2={} f2_control={} results_match={} no_faults={} complete={} passes={} (feasible needs both modes)\r\n", .{
            verdict.f2, verdict.f2_control_detected, verdict.results_match, verdict.no_faults, verdict.complete(mode), verdict.passes(mode),
        }),
        .qualify => {
            // The run's part every configuration needs; each adds the gates of its own path.
            const shared = verdict.passes(mode);
            print("ESPECC feasibility mode=qualify f0_on_chip={} results_match={} no_faults={} injected_faults={d} complete={} passes={} (G1 is the host gate)\r\n", .{
                verdict.f0_on_chip(), verdict.results_match, verdict.no_faults, injected_faults, verdict.complete(mode), shared,
            });
            inline for (configs, 0..) |setting, at| {
                const secret = secrets[at];
                const qualifies = secret.qualifies(verdict.qualify_shared(setting), setting);
                print("ESPECC qualify secret config={s} qualifies={} gates={} t_under_threshold={} point_class={} control_detected={} faster={} complete={} max_run_us={d} max_retry_hold_us={d} secret_max_us={d} revision={d}\r\n", .{
                    @tagName(setting),          qualifies, verdict.gates_pass(setting), secret.f2,         secret.point,
                    secret.f2_control_detected, secret.f3, secret.complete(setting),    secret.run_max_us, secret.retry_max_us,
                    secret.secret_max_us(),     revision,
                });
                if (comptime setting.one_call()) print("ESPECC qualify secret config={s} f1_under_threshold={} f1_control_detected={} q_control_kept={} q_wiped={}\r\n", .{
                    @tagName(setting), secret.f1, secret.f1_control_detected, secret.q_control_kept, secret.q_wiped,
                });
                checks.check(print, "secret_qualifies_" ++ @tagName(setting), qualifies);
            }
        },
    }
}

/// Whether the image measures a configuration whose path calls `blind_prepare`
/// (`rules.Config.prepares`), whose gates G3 and G2's Prepare series are.
const prepares = for (configs) |setting| {
    if (setting.prepares()) break true;
} else false;

/// The checks of G2 and G3, in `main` and `qualify`. The gates of `blind_prepare` count as checks
/// only where a path the image measures calls it: in `main`, and in a `qualify` image with a
/// configuration that `prepares`. Otherwise they print as `ESPECC gate_not_required` lines, a
/// measurement of the core that no configuration's verdict depends on.
fn gate_checks(comptime mode: Mode, comptime print: anytype, checks: *Checks, verdict: rules.Verdict) void {
    checks.check(print, "g2_ran", verdict.g2_ran);
    checks.check(print, "g2_curve_counts_identical", verdict.g2_curve);
    checks.check(print, "g2_control_fails", verdict.g2_control_fails);
    const prepare_checks = .{
        .{ "g2_prepare_counts_identical", verdict.g2_prepare },
        .{ "g3_ran", verdict.g3_ran },
        .{ "g3_under_threshold", verdict.g3 },
        .{ "g3_aa_passes", verdict.g3_aa_passes },
        .{ "g3_control_detected", verdict.g3_control_detected },
        .{ "g3_control_cropped_detected", verdict.g3_control_cropped_detected },
    };
    inline for (prepare_checks) |entry| {
        if (mode != .qualify or prepares)
            checks.check(print, entry[0], entry[1])
        else
            print("ESPECC gate_not_required " ++ entry[0] ++ "={} (no configuration of this image calls blind_prepare)\r\n", .{entry[1]});
    }
}
