//! Times software P-256 on the nRF52840 the way the BLE host's nRF crypto
//! provider runs it (docs/design/nrf-ble.md, "P-256 is sliced").
//!
//! The provider runs each scalar multiplication as a sliced job: a sequence
//! of units, one per `step` call, so the foreground returns to `service`
//! between units. Apart from the draw steps, whose number depends only on
//! public outcomes (a rejected candidate, discarded, or a short pool), the
//! unit sequence depends only on whether the point is the base point. This test runs the same sequence with a local
//! copy of the job (it calls `crypto.zig` once that exists), checks that the
//! result equals `std.crypto`'s one-shot multiplication, and reports the
//! worst time of each unit kind. The times are `hal.time` readings, which can
//! fall short of the true time by one RTC tick plus 1 µs, so the design checks
//! them against its slice budget less 32 µs; MPSL is off here, so they are a
//! lower bound on the pairing gate's. It also reports the one-shot key pair
//! and DH times. It fails
//! only when the arithmetic gives a wrong result or none.
const std = @import("std");
const microzig = @import("microzig");
const nrf = microzig.hal;
const harness = @import("harness.zig");
const P256 = std.crypto.ecc.P256;
const Fe = P256.Fe;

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

const Point = struct { x: [32]u8, y: [32]u8 };
const KeyPair = struct { public: Point, private: [32]u8 };
const Error = error{CryptoFailed};

/// Stands in for the provider's entropy pool. It is filled from the RNG
/// before each timed call, so the times cover the arithmetic, not the RNG.
const Pool = struct {
    bytes: [64]u8 = undefined,
    len: usize = 0,

    fn refill(self: *Pool) Error!void {
        nrf.rng.fill(&self.bytes, .enabled, deadline_us(250_000)) catch return error.CryptoFailed;
        self.len = self.bytes.len;
    }

    fn take(self: *Pool, out: []u8) Error!void {
        if (out.len > self.len) return error.CryptoFailed;
        @memcpy(out, self.bytes[self.len - out.len .. self.len]);
        self.len -= out.len;
    }
};

/// The units of a sliced job, in the order a job runs them. Only a key-pair
/// job draws, and only a job on a point other than the base point builds a
/// table.
const Unit = enum { draw, table, add, dbl, invert, encode };

/// One scalar multiplication as a resumable job, built only on public
/// `std.crypto.ecc.P256` and `P256.Fe` operations. A key-pair job first
/// draws its scalar, one candidate per `draw` unit. The multiplication's unit
/// sequence is `std`'s `P256.mul` (a 16-entry table, then 64 four-bit
/// windows, each a constant-time table select and a complete addition, with
/// four doublings between windows), followed by a Fermat inversion and the
/// encoding. The sequence depends only on whether the point is the base point
/// and on how many candidates the draw rejected, never on the scalar used: no
/// branch and no memory index depends on a secret.
const Job = struct {
    table: [16]P256,
    scalar: [32]u8, // little-endian, as `P256.mul` uses it internally
    /// Set only for a key-pair job that still has to draw its scalar.
    pool: ?*Pool = null,
    candidates: u2 = 0,
    q: P256 = P256.identityElement,
    built: u8 = 2,
    pos: u16 = 252,
    doublings: u3 = 0,
    // Inversion state: z^(p-2), left to right over the public exponent.
    z: Fe = Fe.one,
    r: Fe = Fe.one,
    bit: i16 = 0,
    mul_next: bool = false,
    phase: enum { draw, ladder, invert, encode } = .ladder,

    /// Field operations per inversion unit: no more than a doubling's
    /// 10 multiplications and 3 squarings.
    const field_ops_per_unit = 12;
    const p_minus_2: u256 = 0xffffffff00000001000000000000000000000000fffffffffffffffffffffffd;
    const base_table = t: {
        @setEvalBranchQuota(50_000);
        var pc: [16]P256 = undefined;
        pc[0] = P256.identityElement;
        pc[1] = P256.basePoint;
        for (2..16) |i| pc[i] = if (i % 2 == 0) pc[i / 2].dbl() else pc[i - 1].add(P256.basePoint);
        break :t pc;
    };

    fn init_base(scalar_be: [32]u8) Job {
        return .{ .table = base_table, .built = 16, .scalar = Fe.orderSwap(scalar_be) };
    }

    /// A key-pair job: draws its scalar from `pool` in its first unit.
    fn init_draw(pool: *Pool) Job {
        return .{ .table = base_table, .built = 16, .scalar = undefined, .pool = pool, .phase = .draw };
    }

    /// The scalar the job multiplies by, big-endian.
    fn private(self: *const Job) [32]u8 {
        return Fe.orderSwap(self.scalar);
    }

    fn init_point(point: P256, scalar_be: [32]u8) Job {
        var job: Job = .{ .table = undefined, .scalar = Fe.orderSwap(scalar_be) };
        job.table[0] = P256.identityElement;
        job.table[1] = point;
        return job;
    }

    fn select(self: *const Job, index: u4) P256 {
        var t = P256.identityElement;
        inline for (1..16) |i| {
            // All-ones when index == i, computed without a branch.
            const take_it: u1 = @truncate((@as(usize, index ^ @as(u8, i)) -% 1) >> 8);
            t.x.cMov(self.table[i].x, take_it);
            t.y.cMov(self.table[i].y, take_it);
            t.z.cMov(self.table[i].z, take_it);
        }
        return t;
    }

    /// Runs one unit. Returns which unit ran and, after the last one, the
    /// uncompressed SEC1 encoding of the result.
    fn step(self: *Job, out: *?[65]u8) Error!Unit {
        if (self.built < 16) {
            const i = self.built;
            self.table[i] = if (i % 2 == 0) self.table[i / 2].dbl() else self.table[i - 1].add(self.table[1]);
            self.built += 1;
            return .table;
        }
        switch (self.phase) {
            .draw => {
                const candidate = try draw(self.pool.?);
                if (candidate) |scalar_be| {
                    self.scalar = Fe.orderSwap(scalar_be);
                    self.phase = .ladder;
                } else {
                    // A rejected candidate is discarded; the next unit draws
                    // again, at most two candidates in all.
                    self.candidates += 1;
                    if (self.candidates == 2) return error.CryptoFailed;
                }
                return .draw;
            },
            .ladder => {
                if (self.doublings == 0) {
                    const window: u4 = @truncate(self.scalar[self.pos >> 3] >> @as(u3, @truncate(self.pos)));
                    self.q = self.q.add(self.select(window));
                    if (self.pos == 0) {
                        // The result's identity is public (`P256.mul` reports it too).
                        self.q.rejectIdentity() catch return error.CryptoFailed;
                        self.z = self.q.z;
                        self.r = self.q.z; // exponent bit 255 is 1
                        self.bit = 254;
                        self.phase = .invert;
                    } else self.doublings = 4;
                    return .add;
                }
                self.q = self.q.dbl();
                self.doublings -= 1;
                if (self.doublings == 0) self.pos -= 4;
                return .dbl;
            },
            .invert => {
                for (0..field_ops_per_unit) |_| {
                    if (self.bit < 0) break;
                    if (self.mul_next) {
                        self.r = self.r.mul(self.z);
                        self.mul_next = false;
                        self.bit -= 1;
                    } else {
                        self.r = self.r.sq();
                        if ((p_minus_2 >> @intCast(self.bit)) & 1 == 1) self.mul_next = true else self.bit -= 1;
                    }
                }
                if (self.bit < 0) self.phase = .encode;
                return .invert;
            },
            .encode => {
                const x = self.q.x.mul(self.r);
                const y = self.q.y.mul(self.r);
                out.* = [1]u8{4} ++ x.toBytes(.big) ++ y.toBytes(.big);
                return .encode;
            },
        }
    }

    fn wipe(self: *Job) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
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
        harness.check(suite, name, ok, "draw_worst_us={d} n={d} table_worst_us={d} n={d} add_worst_us={d} n={d} dbl_worst_us={d} n={d} invert_worst_us={d} n={d} encode_worst_us={d} n={d} total_us={d}", .{
            self.worst_us[0], self.count[0], self.worst_us[1], self.count[1], self.worst_us[2], self.count[2],
            self.worst_us[3], self.count[3], self.worst_us[4], self.count[4], self.worst_us[5], self.count[5],
            self.total_us,
        });
    }
};

/// Runs a job to the end, timing each unit, and returns the encoding. When
/// `private` is given, it receives the job's scalar before the job is wiped.
fn run_job(job: *Job, times: *UnitTimes, private: ?*[32]u8) Error![65]u8 {
    defer job.wipe();
    var out: ?[65]u8 = null;
    const start = now_us();
    while (out == null) {
        const unit_start = now_us();
        const unit = try job.step(&out);
        const index = @backingInt(unit);
        times.worst_us[index] = @max(times.worst_us[index], now_us() - unit_start);
        times.count[index] += 1;
    }
    times.total_us += now_us() - start;
    if (private) |p| p.* = job.private();
    return out.?;
}

pub fn main() void {
    var pool: Pool = .{};

    harness.check(suite, "debug_vector", debug_vector() catch false, "", .{});

    var worst_key_us: u64 = 0;
    var worst_dh_us: u64 = 0;
    var key_units: UnitTimes = .{};
    var dh_units: UnitTimes = .{};
    var sliced_equal = true;
    const failed: ?[]const u8 = for (0..rounds) |_| {
        pool.refill() catch break "rng";
        const start = now_us();
        const local = key_pair(&pool) catch break "key_pair";
        worst_key_us = @max(worst_key_us, now_us() - start);
        // The sliced key-pair job draws its own scalar from a refilled pool;
        // `std` then multiplies the same scalar, untimed.
        pool.refill() catch break "rng";
        var key_job = Job.init_draw(&pool);
        var sliced_private: [32]u8 = undefined;
        const sliced_public = run_job(&key_job, &key_units, &sliced_private) catch break "sliced_key_pair";
        const expected = key_pair_from(sliced_private) catch break "sliced_key_pair";
        std.crypto.secureZero(u8, &sliced_private);
        sliced_equal = sliced_equal and std.mem.eql(u8, sliced_public[1..33], &expected.public.x) and
            std.mem.eql(u8, sliced_public[33..65], &expected.public.y);

        pool.refill() catch break "rng";
        const peer = key_pair(&pool) catch break "key_pair";
        const dh_start = now_us();
        const shared = dh(local.private, peer.public) catch break "dh";
        worst_dh_us = @max(worst_dh_us, now_us() - dh_start);
        const mirror = dh(peer.private, local.public) catch break "dh";
        if (!std.mem.eql(u8, &shared, &mirror)) break "dh_mismatch";
        const peer_point = P256.fromSerializedAffineCoordinates(peer.public.x, peer.public.y, .big) catch break "dh";
        var dh_job = Job.init_point(peer_point, local.private);
        const sliced_shared = run_job(&dh_job, &dh_units, null) catch break "sliced_dh";
        sliced_equal = sliced_equal and std.mem.eql(u8, sliced_shared[1..33], &shared);
    } else null;
    const ok = failed == null;
    const step = failed orelse "none";
    harness.check(suite, "key_pair_time", ok, "worst_us={d} rounds={d} failed={s}", .{ worst_key_us, rounds, step });
    harness.check(suite, "dh_time", ok, "worst_us={d} rounds={d} failed={s}", .{ worst_dh_us, rounds, step });
    harness.check(suite, "sliced_equals_std", ok and sliced_equal, "rounds={d} failed={s}", .{ rounds, step });
    key_units.report("sliced_key_pair_units", ok);
    dh_units.report("sliced_dh_units", ok);
    harness.finish(suite);
}

/// The debug public key matches the spec in both the one-shot and the
/// sliced multiplication, and a DH agrees in both directions.
fn debug_vector() Error!bool {
    const debug_pair = try key_pair_from(debug_private);
    const other_pair = try key_pair_from(other_private);
    const forward = try dh(debug_private, other_pair.public);
    const reverse = try dh(other_private, debug_pair.public);
    var job = Job.init_base(debug_private);
    var times: UnitTimes = .{};
    const sliced = try run_job(&job, &times, null);
    return std.mem.eql(u8, &debug_pair.public.x, &debug_public_x) and
        std.mem.eql(u8, &debug_pair.public.y, &debug_public_y) and
        std.mem.eql(u8, sliced[1..33], &debug_public_x) and
        std.mem.eql(u8, sliced[33..65], &debug_public_y) and
        std.mem.eql(u8, &forward, &reverse);
}

/// The provider's key pair as one call: a scalar from the pool, drawn again
/// when the draw rejects it, at most two candidates.
fn key_pair(pool: *Pool) Error!KeyPair {
    for (0..2) |_| {
        const private = try draw(pool) orelse continue;
        return key_pair_from(private) catch continue;
    }
    return error.CryptoFailed;
}

/// One candidate scalar from the pool, or null when it is zero, the debug
/// private key (with it an observer can derive the LTK, Core v6.2 Vol 3
/// Part H §2.3.5.6.1) or not below the group order. The tests are
/// constant-time up to their outcome, and a rejected candidate is discarded.
fn draw(pool: *Pool) Error!?[32]u8 {
    const zero: [32]u8 = @splat(0);
    var candidate: [32]u8 = undefined;
    try pool.take(&candidate);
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

fn deadline_us(us: u64) microzig.drivers.time.Absolute {
    return microzig.drivers.time.make_timeout_us(nrf.time.get_time_since_boot(), us);
}

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}
