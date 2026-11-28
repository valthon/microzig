//! Times software P-256 on the nRF52840 the way the BLE host's nRF crypto
//! provider runs it (docs/design/nrf-ble.md, "Latency target and P-256"):
//! a key pair is a random scalar, checked and multiplied by the base point,
//! then encoded; a DH decodes and validates the peer's point, multiplies it
//! and returns the shared X coordinate. Each call blocks the foreground for
//! its whole duration. The design budgets those blocks and gates them on a
//! pairing test, so this test reports the worst times and fails only when the
//! arithmetic gives a wrong result or none.
const std = @import("std");
const microzig = @import("microzig");
const nrf = microzig.hal;
const harness = @import("harness.zig");
const P256 = std.crypto.ecc.P256;

pub const panic = microzig.panic;
pub const init = harness.init;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

const suite = "p256";
const rounds = 3;

// Core v6.2 Vol 3 Part H §2.3.5.6.1 debug key pair: the private key and the
// public X coordinate (which the f4 vector in smp_crypto.zig also uses).
const debug_private = hex("3f49f6d4a3c55f3874c9b3e3d2103f504aff607beb40b7995899b8a6cd3c1abd");
const debug_public_x = hex("20b003d2f297be2c5e2c83a7e9f9a5b9eff49111acf4fddbcc0301480e359de6");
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

pub fn main() void {
    var pool: Pool = .{};

    harness.check(suite, "debug_vector", debug_vector() catch false, "", .{});

    var worst_key_us: u64 = 0;
    var worst_dh_us: u64 = 0;
    const failed: ?[]const u8 = for (0..rounds) |_| {
        pool.refill() catch break "rng";
        const start = now_us();
        const local = key_pair(&pool) catch break "key_pair";
        worst_key_us = @max(worst_key_us, now_us() - start);

        pool.refill() catch break "rng";
        const peer = key_pair(&pool) catch break "key_pair";
        const dh_start = now_us();
        const shared = dh(local.private, peer.public) catch break "dh";
        worst_dh_us = @max(worst_dh_us, now_us() - dh_start);
        const mirror = dh(peer.private, local.public) catch break "dh";
        if (!std.mem.eql(u8, &shared, &mirror)) break "dh_mismatch";
    } else null;
    const ok = failed == null;
    const step = failed orelse "none";
    harness.check(suite, "key_pair_time", ok, "worst_us={d} rounds={d} failed={s}", .{ worst_key_us, rounds, step });
    harness.check(suite, "dh_time", ok, "worst_us={d} rounds={d} failed={s}", .{ worst_dh_us, rounds, step });
    harness.finish(suite);
}

/// The debug public key matches the spec, and a DH agrees in both directions.
fn debug_vector() Error!bool {
    const debug_pair = try key_pair_from(debug_private);
    const other_pair = try key_pair_from(other_private);
    const forward = try dh(debug_private, other_pair.public);
    const reverse = try dh(other_private, debug_pair.public);
    return std.mem.eql(u8, &debug_pair.public.x, &debug_public_x) and std.mem.eql(u8, &forward, &reverse);
}

/// The provider's key pair: a scalar from the pool, drawn again when it is the
/// debug private key (with it an observer can derive the LTK, Core v6.2 Vol 3
/// Part H §2.3.5.6.1) or not below the group order.
fn key_pair(pool: *Pool) Error!KeyPair {
    for (0..2) |_| {
        var private: [32]u8 = undefined;
        try pool.take(&private);
        if (std.mem.eql(u8, &private, &debug_private)) continue;
        return key_pair_from(private) catch continue;
    }
    return error.CryptoFailed;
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
