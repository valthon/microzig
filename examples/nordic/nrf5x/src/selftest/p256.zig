//! Compares the nRF BLE crypto provider with std.crypto P-256, with MPSL off.
//! The pool is filled before timing each key pair. Unit times use hal.time
//! (one RTC tick of resolution), as in the frozen design's P-256 timing.
const std = @import("std");
const microzig = @import("microzig");
const nrf = microzig.hal;
const harness = @import("harness.zig");
const P256 = std.crypto.ecc.P256;
const crypto = @import("nrf_ble_crypto");
const SMP_Crypto = microzig.drivers.base.SMP_Crypto;
const Pool = @typeInfo(@typeInfo(@FieldType(crypto.P256_Provider, "pool")).optional.child).pointer.child;
const Unit = crypto.Unit;
const cc310 = @import("cc310_options");

var pool: Pool = .{};
var provider: crypto.P256_Provider = .{ .pool = &pool };

pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .RNG = .{ .c = rng_interrupt } },
    .hal = .{
        .cc310_p256 = cc310.cc310_p256,
        .cc310_invert_units = cc310.invert_units,
        .usb_track_dtr = cc310.cc310_p256,
        .cc310_trng = @fromBackingInt(@backingInt(cc310.cc310_trng)),
    },
};

fn rng_interrupt() callconv(.c) void {
    pool.handle_ready();
}

fn refill() Error!void {
    const deadline = now_us() + 250_000;
    while (pool.fill() < Pool.capacity) {
        if (now_us() >= deadline) return error.CryptoFailed;
    }
}

pub const panic = microzig.panic;
pub const init = harness.init;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

const suite = "p256";
const rounds = 3;

// Core v6.2 Vol 3 Part H §2.3.5.6.1 debug key pair: the private key and the
// public coordinates (the f4 vector in smp_crypto.zig also uses X).
const debug_private = hex("3f49f6d4a3c55f3874c9b3e3d2103f504aff607beb40b7995899b8a6cd3c1abd");
const debug_public_x = hex("20b003d2f297be2c5e2c83a7e9f9a5b9eff49111acf4fddbcc0301480e359de6");
const debug_public_y = hex("dc809c49652aeb6d63329abf5a52155c766345c28fed3024741c8ed01589d28b");
const other_private = hex("55188b3d32f6bb9a900afcfbeed4e72a59cb9ac2f19d7cfb6b4fdd49f47fc5fd");

const Point = SMP_Crypto.Point;
const KeyPair = SMP_Crypto.KeyPair;
const Error = error{CryptoFailed};

// Keep the baseline's software timing layout and report in the opt-out image.
const JobTimes = if (cc310.cc310_p256) Cc310UnitTimes else UnitTimes;

const Cc310UnitTimes = struct {
    worst_us: std.EnumArray(Unit, u64) = .initFill(0),
    count: std.EnumArray(Unit, u32) = .initFill(0),
    started: std.EnumArray(Unit, u32) = .initFill(0),
    harvested: std.EnumArray(Unit, u32) = .initFill(0),
    not_ready: std.EnumArray(Unit, u32) = .initFill(0),
    full: std.EnumArray(Unit, u32) = .initFill(0),
    total_us: u64 = 0,

    fn report(self: *const Cc310UnitTimes, name: []const u8, ok: bool, key_pair_job: bool) void {
        for (std.enums.values(Unit)) |unit| {
            const absent = if (key_pair_job) unit == .table else unit == .draw;
            const count = self.count.get(unit);
            if (absent and count == 0) {
                harness.append("CC310 {s} unit={s} n=0: unit is not part of this job\r\n", .{ name, @tagName(unit) });
                continue;
            }
            harness.check(suite, name, ok and count != 0 and !absent and self.worst_us.get(unit) <= 968, "unit={s} RTC step entry-return worst_us={d} limit_us=968 n={d} trng_started={d} harvested={d} not_ready={d} full={d} total_us={d}", .{
                @tagName(unit), self.worst_us.get(unit), count, self.started.get(unit), self.harvested.get(unit), self.not_ready.get(unit), self.full.get(unit), self.total_us,
            });
        }
    }
};

const unit_kinds = @as(usize, @backingInt(Unit.encode)) + 1;

const UnitTimes = struct {
    worst_us: [unit_kinds]u64 = @splat(0),
    count: [unit_kinds]u32 = @splat(0),
    /// Wall time from each job's first unit to its last, summed over jobs;
    /// it includes the two `hal.time` reads per unit.
    total_us: u64 = 0,

    fn report(self: *const UnitTimes, name: []const u8, ok: bool) void {
        harness.check(suite, name, ok, "draw_worst_us={d} n={d} table_worst_us={d} n={d} table_finish_worst_us={d} n={d} add_worst_us={d} n={d} add_finish_worst_us={d} n={d} dbl_worst_us={d} n={d} invert_worst_us={d} n={d} encode_worst_us={d} n={d} total_us={d}", .{
            self.worst_us[@backingInt(Unit.draw)],         self.count[@backingInt(Unit.draw)],
            self.worst_us[@backingInt(Unit.table)],        self.count[@backingInt(Unit.table)],
            self.worst_us[@backingInt(Unit.table_finish)], self.count[@backingInt(Unit.table_finish)],
            self.worst_us[@backingInt(Unit.add)],          self.count[@backingInt(Unit.add)],
            self.worst_us[@backingInt(Unit.add_finish)],   self.count[@backingInt(Unit.add_finish)],
            self.worst_us[@backingInt(Unit.dbl)],          self.count[@backingInt(Unit.dbl)],
            self.worst_us[@backingInt(Unit.invert)],       self.count[@backingInt(Unit.invert)],
            self.worst_us[@backingInt(Unit.encode)],       self.count[@backingInt(Unit.encode)],
            self.total_us,
        });
    }
};

const fixed_inputs = cc310.cc310_p256 or cc310.cc310_trng != .off;
var benchmark_candidate: if (fixed_inputs) ?*const [32]u8 else void = if (fixed_inputs) null else {};

fn run_job(job: SMP_Crypto.Job, times: *JobTimes) Error!SMP_Crypto.Result {
    const iface = provider.interface();
    try iface.start(job);
    errdefer iface.cancel();
    const start = now_us();
    while (now_us() - start < 2_000_000) {
        const before = if (comptime cc310.cc310_p256 and cc310.cc310_trng != .off) nrf.cc310.trng.health() else {};
        const unit_start = now_us();
        const result = if (comptime fixed_inputs)
            if (benchmark_candidate) |input| try provider.bench_step_with_candidate(input) else try iface.step()
        else
            try iface.step();
        if (comptime cc310.cc310_p256) {
            const unit = provider.last_unit().?;
            const worst = times.worst_us.getPtr(unit);
            worst.* = @max(worst.*, now_us() - unit_start);
            times.count.getPtr(unit).* += 1;
            if (comptime cc310.cc310_trng != .off) {
                const after = nrf.cc310.trng.health();
                times.started.getPtr(unit).* += after.started - before.started;
                times.harvested.getPtr(unit).* += after.harvested - before.harvested;
                times.not_ready.getPtr(unit).* += after.not_ready - before.not_ready;
                times.full.getPtr(unit).* += after.skipped_full - before.skipped_full;
            }
        } else {
            const index = @backingInt(provider.last_unit().?);
            times.worst_us[index] = @max(times.worst_us[index], now_us() - unit_start);
            times.count[index] += 1;
        }
        if (result) |out| {
            times.total_us += now_us() - start;
            return out;
        }
    }
    return error.CryptoFailed;
}

pub fn main() void {
    if (comptime fixed_inputs) return main_bench();
    if (comptime cc310.cc310_p256) {
        harness.start_terminal();
        if (comptime cc310.invert_selection) {
            const selection = @import("cc310_invert_selection.zig");
            selection.run(crypto, cc310.invert_units, now_us, 968, "RTC us", suite) catch |err|
                harness.check(suite, "invert_selection", false, "error={s}", .{@errorName(err)});
            harness.finish_terminal(suite);
        }
    }
    pool.start();

    harness.check(suite, "debug_vector", debug_vector() catch false, "", .{});

    var worst_key_us: u64 = 0;
    var worst_dh_us: u64 = 0;
    var key_units: JobTimes = .{};
    var dh_units: JobTimes = .{};
    var sliced_equal = true;
    const failed: ?[]const u8 = for (0..rounds) |_| {
        refill() catch break "rng";
        const start = now_us();
        var local = key_pair() catch break "key_pair";
        worst_key_us = @max(worst_key_us, now_us() - start);
        defer std.crypto.secureZero(u8, &local.private);
        // The sliced key-pair job draws its own scalar from a refilled pool;
        // `std` then multiplies the same scalar, untimed.
        refill() catch break "rng";
        var sliced = (run_job(.key_pair, &key_units) catch break "sliced_key_pair").key_pair;
        defer std.crypto.secureZero(u8, &sliced.private);
        const expected = key_pair_from(sliced.private) catch break "sliced_key_pair";
        sliced_equal = sliced_equal and std.meta.eql(sliced.public, expected.public);

        refill() catch break "rng";
        var peer = key_pair() catch break "key_pair";
        defer std.crypto.secureZero(u8, &peer.private);
        const dh_start = now_us();
        const shared = dh(local.private, peer.public) catch break "dh";
        worst_dh_us = @max(worst_dh_us, now_us() - dh_start);
        const mirror = dh(peer.private, local.public) catch break "dh";
        if (!std.mem.eql(u8, &shared, &mirror)) break "dh_mismatch";
        const sliced_shared = (run_job(.{ .dh = .{
            .private = local.private,
            .peer = peer.public,
        } }, &dh_units) catch break "sliced_dh").dh;
        sliced_equal = sliced_equal and std.mem.eql(u8, &sliced_shared, &shared);
    } else null;
    const ok = failed == null;
    const step = failed orelse "none";
    harness.check(suite, "key_pair_time", ok, "worst_us={d} rounds={d} failed={s}", .{ worst_key_us, rounds, step });
    harness.check(suite, "dh_time", ok, "worst_us={d} rounds={d} failed={s}", .{ worst_dh_us, rounds, step });
    harness.check(suite, "sliced_equals_std", ok and sliced_equal, "rounds={d} failed={s}", .{ rounds, step });
    if (comptime cc310.cc310_p256) {
        key_units.report("sliced_key_pair_units", ok and sliced_equal, true);
        dh_units.report("sliced_dh_units", ok and sliced_equal, false);
        harness.finish_terminal(suite);
    } else {
        key_units.report("sliced_key_pair_units", ok);
        dh_units.report("sliced_dh_units", ok);
        harness.finish(suite);
    }
}

fn main_bench() void {
    if (comptime cc310.cc310_p256) {
        harness.start_terminal();
        if (comptime cc310.invert_selection) {
            const selection = @import("cc310_invert_selection.zig");
            selection.run(crypto, cc310.invert_units, now_us, 968, "RTC us", suite) catch |err|
                harness.check(suite, "invert_selection", false, "error={s}", .{@errorName(err)});
            harness.finish_terminal(suite);
        }
    }
    harness.check(suite, "debug_vector", debug_vector() catch false, "", .{});

    var worst_key_us: u64 = 0;
    var worst_dh_us: u64 = 0;
    var key_units: JobTimes = .{};
    var dh_units: JobTimes = .{};
    var sliced_equal = true;
    const failed: ?[]const u8 = for (0..rounds) |round| {
        var candidate = other_private;
        candidate[31] += @intCast(round);
        const start = now_us();
        var local = key_pair_from(candidate) catch break "key_pair";
        worst_key_us = @max(worst_key_us, now_us() - start);
        defer std.crypto.secureZero(u8, &local.private);
        var sliced = pair: {
            benchmark_candidate = &candidate;
            defer benchmark_candidate = null;
            break :pair (run_job(.key_pair, &key_units) catch break "sliced_key_pair").key_pair;
        };
        defer std.crypto.secureZero(u8, &sliced.private);
        sliced_equal = sliced_equal and std.meta.eql(sliced.public, local.public);

        var peer = key_pair_from(debug_private) catch break "key_pair";
        defer std.crypto.secureZero(u8, &peer.private);
        const dh_start = now_us();
        const shared = dh(local.private, peer.public) catch break "dh";
        worst_dh_us = @max(worst_dh_us, now_us() - dh_start);
        const mirror = dh(peer.private, local.public) catch break "dh";
        if (!std.mem.eql(u8, &shared, &mirror)) break "dh_mismatch";
        const sliced_shared = (run_job(.{ .dh = .{
            .private = local.private,
            .peer = peer.public,
        } }, &dh_units) catch break "sliced_dh").dh;
        sliced_equal = sliced_equal and std.mem.eql(u8, &sliced_shared, &shared);
    } else null;
    const ok = failed == null;
    const step = failed orelse "none";
    harness.check(suite, "key_pair_time", ok, "worst_us={d} rounds={d} failed={s}", .{ worst_key_us, rounds, step });
    harness.check(suite, "dh_time", ok, "worst_us={d} rounds={d} failed={s}", .{ worst_dh_us, rounds, step });
    harness.check(suite, "sliced_equals_std", ok and sliced_equal, "rounds={d} failed={s}", .{ rounds, step });
    if (comptime cc310.cc310_p256) {
        key_units.report("sliced_key_pair_units", ok and sliced_equal, true);
        dh_units.report("sliced_dh_units", ok and sliced_equal, false);
        harness.finish_terminal(suite);
    } else {
        key_units.report("sliced_key_pair_units", ok);
        dh_units.report("sliced_dh_units", ok);
        harness.finish(suite);
    }
}

/// The debug public key matches the spec in both the one-shot and the
/// sliced multiplication, and a DH agrees in both directions.
fn debug_vector() Error!bool {
    const debug_pair = try key_pair_from(debug_private);
    const other_pair = try key_pair_from(other_private);
    const forward = try dh(debug_private, other_pair.public);
    const reverse = try dh(other_private, debug_pair.public);
    const base = P256.basePoint.toUncompressedSec1();
    var times: JobTimes = .{};
    // The provider returns only the X coordinate for DH. Using the base
    // point as the peer checks its result against the spec's public X.
    const sliced = (try run_job(.{ .dh = .{
        .private = debug_private,
        .peer = .{ .x = base[1..33].*, .y = base[33..65].* },
    } }, &times)).dh;
    return std.mem.eql(u8, &debug_pair.public.x, &debug_public_x) and
        std.mem.eql(u8, &debug_pair.public.y, &debug_public_y) and
        std.mem.eql(u8, &sliced, &debug_public_x) and
        std.mem.eql(u8, &forward, &reverse);
}

/// The provider's key pair as one call: a scalar from the pool, drawn again
/// when the draw rejects it, at most two candidates.
fn key_pair() Error!KeyPair {
    for (0..2) |_| {
        var private = try draw() orelse continue;
        defer std.crypto.secureZero(u8, &private);
        return key_pair_from(private) catch continue;
    }
    return error.CryptoFailed;
}

/// One candidate scalar from the pool, or null when it is zero, the debug
/// private key (with it an observer can derive the LTK, Core v6.2 Vol 3
/// Part H §2.3.5.6.1) or not below the group order. The tests are
/// constant-time up to their outcome, and a rejected candidate is discarded.
fn draw() Error!?[32]u8 {
    const zero: [32]u8 = @splat(0);
    var candidate: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &candidate);
    try provider.interface().random(&candidate);
    if (std.crypto.timing_safe.eql([32]u8, candidate, zero) or
        std.crypto.timing_safe.eql([32]u8, candidate, debug_private)) return null;
    P256.scalar.rejectNonCanonical(candidate, .big) catch return null;
    return candidate;
}

fn key_pair_from(private: [32]u8) Error!KeyPair {
    P256.scalar.rejectNonCanonical(private, .big) catch return error.CryptoFailed;
    const public = P256.basePoint.mul(private, .big) catch return error.CryptoFailed;
    const encoded = public.toUncompressedSec1();
    return .{ .public = .{ .x = encoded[1..33].*, .y = encoded[33..65].* }, .private = private };
}

/// The provider's DH: the peer's point must decode to a point on the curve.
fn dh(private: [32]u8, peer: Point) Error![32]u8 {
    const point = P256.fromSerializedAffineCoordinates(peer.x, peer.y, .big) catch return error.CryptoFailed;
    const shared = point.mul(private, .big) catch return error.CryptoFailed;
    return shared.toUncompressedSec1()[1..33].*;
}

fn now_us() u64 {
    return nrf.time.get_time_since_boot().to_us();
}

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}
