//! The BLE SMP's P-256 operations on the blinded path (docs/design/esp-ecc-blinding.md, BLE SMP
//! adapter). The private key reaches the engine only through `hal.ecc.multiply_blinded`; its
//! comparison with the debug key and the result's curve check are `p256-ct`'s scrubbed checks,
//! whose scrub clears the stack the core used below them, and only their verdict is branched on;
//! the product is wiped on every return. Big-endian bytes, points affine x ‖ y, as in `hal.ecc`.
const std = @import("std");
const builtin = @import("builtin");
const ecc = @import("../../ecc.zig");

const ct = ecc.blinding_core;

pub const Error = error{CryptoFailed};

/// Private-key draws `key_pair` makes before it fails.
pub const max_key_draws = 16;

const generator: [64]u8 = hex("6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296") ++
    hex("4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5");
/// The SMP debug private key (Bluetooth Core v6.2 Vol 3 Part H §2.3.5.6.1), which a fresh key must
/// not be.
const debug_private = hex("3f49f6d4a3c55f3874c9b3e3d2103f504aff607beb40b7995899b8a6cd3c1abd");
const affine_z: [32]u8 = @as([31]u8, @splat(0)) ++ .{1};

/// The operations over `random`, a `fn ([]u8) E!void` that fills the whole buffer or fails. It
/// draws the private key and, through `multiply_blinded`, each blinding scalar; any failure fails
/// the operation.
pub fn Operations(comptime random: anytype) type {
    return struct {
        /// A fresh key pair: `private` drawn by `random`, `public` = private·G. A draw equal to the
        /// debug key, or that `multiply_blinded` refuses as 0 or not below n, is drawn again, at
        /// most `max_key_draws` times. On failure `private` is wiped and `public` is untouched.
        pub fn key_pair(private: *[32]u8, public: *[64]u8) Error!void {
            errdefer std.crypto.secureZero(u8, private);
            for (0..max_key_draws) |_| {
                random(private) catch return error.CryptoFailed;
                if (ct.equal32_scrubbed(private, &debug_private) == ct.all_ones) continue;
                multiply(private, &generator, public) catch |err| switch (err) {
                    error.InvalidScalar => continue,
                    else => return error.CryptoFailed,
                };
                return;
            }
            return error.CryptoFailed;
        }

        /// out = x of private·peer. `peer` is the public key the caller has checked on the curve
        /// (`hal.ecc.verify`). `out` is written only on success.
        pub fn shared_x(private: *const [32]u8, peer: *const [64]u8, out: *[32]u8) Error!void {
            var point: [64]u8 = undefined;
            defer std.crypto.secureZero(u8, &point);
            multiply(private, peer, &point) catch return error.CryptoFailed;
            out.* = point[0..32].*;
        }

        /// out = k·point on the blinded path, checked on the curve; written only on success.
        fn multiply(k: *const [32]u8, point: *const [64]u8, out: *[64]u8) (ecc.BlindedError || Error)!void {
            var product: [64]u8 = undefined;
            defer {
                std.crypto.secureZero(u8, &product);
                if (builtin.is_test) test_hook.record(&product);
            }
            var unused: u8 = 0;
            try ecc.multiply_blinded(k, point, .{ .context = &unused, .fill = fill }, &product);
            if (ct.on_curve_scrubbed(product[0..32], product[32..64], &affine_z) != ct.all_ones) return error.CryptoFailed;
            out.* = product;
        }

        fn fill(_: *anyopaque, buf: []u8) error{RngFailed}!void {
            random(buf) catch return error.RngFailed;
        }
    };
}

fn hex(comptime literal: []const u8) [32]u8 {
    return comptime blk: {
        var bytes: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, literal) catch unreachable;
        break :blk bytes;
    };
}

/// The host tests' view of `multiply`'s wipe: how often it ran and whether the product was zero.
const test_hook = if (builtin.is_test) struct {
    var wipes: u32 = 0;
    var all_wiped: bool = true;

    fn reset() void {
        wipes = 0;
        all_wiped = true;
    }

    fn record(product: *const [64]u8) void {
        wipes += 1;
        all_wiped = all_wiped and std.mem.allEqual(u8, product, 0);
    }
} else struct {};

// Host tests on the register model of each chip (`test_ecc.zig`).

const testing = std.testing;
const fake = if (builtin.is_test) @import("microzig").ecc_test else struct {};
const owner = @import("../../ecc/owner.zig");
const Std = std.crypto.ecc.P256;

/// A scripted random source: the queued values first, then a counter stream; `fail_at` fails that
/// call (counted from 0).
const TestRandom = struct {
    var queue: [max_key_draws][32]u8 = undefined;
    var queued: usize = 0;
    var calls: u32 = 0;
    var fail_at: ?u32 = null;
    var next: u8 = 0x11;

    fn reset() void {
        queued = 0;
        calls = 0;
        fail_at = null;
        next = 0x11;
    }

    fn push(value: [32]u8) void {
        queue[queued] = value;
        queued += 1;
    }

    fn fill(buf: []u8) error{Failed}!void {
        const call = calls;
        calls += 1;
        if (fail_at == call) return error.Failed;
        if (call < queued) {
            @memcpy(buf, &queue[call]);
            return;
        }
        for (buf) |*b| {
            b.* = next;
            next +%= 0x3b;
        }
    }
};

const ops = Operations(TestRandom.fill);

fn reset_all() void {
    fake.reset();
    TestRandom.reset();
    test_hook.reset();
}

fn encode(point: Std) [64]u8 {
    const a = point.affineCoordinates();
    return a.x.toBytes(.big) ++ a.y.toBytes(.big);
}

/// The request reached the engine in two calls, neither given `private`, and released it.
fn expect_blinded_release(private: *const [32]u8) !void {
    try testing.expectEqual(2, fake.model.starts);
    for (fake.model.start_scalars[0..2]) |k| try testing.expect(!std.mem.eql(u8, &k, private));
    try testing.expect(fake.model.zero_at_reset);
    try testing.expect(fake.model.zero_at_power_down);
    try testing.expect(fake.model.powered_down);
    try testing.expect(!owner.is_owned());
    try testing.expectEqual(1, test_hook.wipes);
    try testing.expect(test_hook.all_wiped);
}

const peer_scalar: [32]u8 = @as([31]u8, @splat(0x37)) ++ .{0x05};

test "SMP key_pair returns private·G from two engine calls, neither given the private key" {
    reset_all();
    var private: [32]u8 = undefined;
    var public: [64]u8 = undefined;
    try ops.key_pair(&private, &public);
    const expected = encode(try Std.basePoint.mul(private, .big));
    try testing.expectEqualSlices(u8, &expected, &public);
    try expect_blinded_release(&private);
    // One private draw, one blinding draw.
    try testing.expectEqual(2, TestRandom.calls);
}

test "SMP shared_x returns the x of private·peer from two engine calls, neither given the private key" {
    reset_all();
    const peer_point = try Std.basePoint.mul(peer_scalar, .big);
    const peer = encode(peer_point);
    const private: [32]u8 = @as([31]u8, @splat(0x5a)) ++ .{0x01};
    var out: [32]u8 = undefined;
    try ops.shared_x(&private, &peer, &out);
    const expected = encode(try peer_point.mul(private, .big));
    try testing.expectEqualSlices(u8, expected[0..32], &out);
    try expect_blinded_release(&private);
}

test "SMP key_pair draws again after the debug key and after a draw not below n" {
    reset_all();
    TestRandom.push(debug_private);
    // n itself, which multiply_blinded refuses before it draws.
    TestRandom.push(hex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551"));
    var private: [32]u8 = undefined;
    var public: [64]u8 = undefined;
    try ops.key_pair(&private, &public);
    try testing.expect(!std.mem.eql(u8, &private, &debug_private));
    const expected = encode(try Std.basePoint.mul(private, .big));
    try testing.expectEqualSlices(u8, &expected, &public);
    // Three private draws and one blinding draw; only the last key reached the engine.
    try testing.expectEqual(4, TestRandom.calls);
    try testing.expectEqual(2, fake.model.starts);
    // The refused draw ran multiply, which wiped its product though nothing was computed.
    try testing.expectEqual(2, test_hook.wipes);
    try testing.expect(test_hook.all_wiped);
}

test "every check of a secret, the debug-key comparison and the product's curve check, is scrubbed" {
    reset_all();
    TestRandom.push(debug_private);
    TestRandom.push(hex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551"));
    var private: [32]u8 = undefined;
    var public: [64]u8 = undefined;
    var before = ct.scrubbed_checks();
    try ops.key_pair(&private, &public);
    // A comparison for each of the three draws, and the curve check of the one product: the draw
    // of n is refused before a product exists.
    try testing.expectEqual(before + 4, ct.scrubbed_checks());

    const peer = encode(try Std.basePoint.mul(peer_scalar, .big));
    var out: [32]u8 = undefined;
    before = ct.scrubbed_checks();
    try ops.shared_x(&private, &peer, &out);
    try testing.expectEqual(before + 1, ct.scrubbed_checks());
}

test "SMP key_pair fails after the last refused draw, writing no register" {
    reset_all();
    for (0..max_key_draws) |_| TestRandom.push(debug_private);
    var private: [32]u8 = @splat(0xaa);
    var public: [64]u8 = @splat(0xbb);
    try testing.expectError(error.CryptoFailed, ops.key_pair(&private, &public));
    try testing.expectEqual(max_key_draws, TestRandom.calls);
    try testing.expectEqual(0, fake.model.register_writes);
    try testing.expect(std.mem.allEqual(u8, &private, 0));
    try testing.expect(std.mem.allEqual(u8, &public, 0xbb));
}

test "an RNG failure at the private draw or the blinding draw declines without touching the engine" {
    inline for (.{ 0, 1 }) |failing_call| {
        reset_all();
        TestRandom.fail_at = failing_call;
        var private: [32]u8 = @splat(0xaa);
        var public: [64]u8 = @splat(0xbb);
        try testing.expectError(error.CryptoFailed, ops.key_pair(&private, &public));
        try testing.expectEqual(failing_call + 1, TestRandom.calls);
        try testing.expectEqual(0, fake.model.register_writes);
        try testing.expect(!owner.is_owned());
        try testing.expect(std.mem.allEqual(u8, &private, 0));
        try testing.expect(std.mem.allEqual(u8, &public, 0xbb));
        try testing.expect(test_hook.all_wiped);
    }

    reset_all();
    TestRandom.fail_at = 0;
    const peer = encode(try Std.basePoint.mul(peer_scalar, .big));
    const private: [32]u8 = @as([31]u8, @splat(0x5a)) ++ .{0x01};
    var out: [32]u8 = @splat(0xcc);
    try testing.expectError(error.CryptoFailed, ops.shared_x(&private, &peer, &out));
    try testing.expectEqual(1, TestRandom.calls);
    try testing.expectEqual(0, fake.model.register_writes);
    try testing.expect(std.mem.allEqual(u8, &out, 0xcc));
    try testing.expectEqual(1, test_hook.wipes);
    try testing.expect(test_hook.all_wiped);
}

test "an engine fault in either call declines and still releases the engine" {
    inline for (.{ 0, 1 }) |reject_call| {
        reset_all();
        fake.model.reject_on_start = reject_call;
        const peer = encode(try Std.basePoint.mul(peer_scalar, .big));
        const private: [32]u8 = @as([31]u8, @splat(0x5a)) ++ .{0x01};
        var out: [32]u8 = @splat(0xcc);
        try testing.expectError(error.CryptoFailed, ops.shared_x(&private, &peer, &out));
        try testing.expect(std.mem.allEqual(u8, &out, 0xcc));
        try testing.expect(fake.model.zero_at_reset);
        try testing.expect(fake.model.powered_down);
        try testing.expect(!owner.is_owned());
        try testing.expect(test_hook.all_wiped);

        reset_all();
        fake.model.reject_on_start = reject_call;
        var key: [32]u8 = @splat(0xaa);
        var public: [64]u8 = @splat(0xbb);
        try testing.expectError(error.CryptoFailed, ops.key_pair(&key, &public));
        try testing.expect(std.mem.allEqual(u8, &key, 0));
        try testing.expect(std.mem.allEqual(u8, &public, 0xbb));
        try testing.expect(fake.model.powered_down);
        try testing.expect(!owner.is_owned());
    }
}

test "a product off the curve fails the result check and is wiped" {
    reset_all();
    // Call B's product, which multiply_blinded returns unchecked.
    fake.model.corrupt_on_start = 1;
    const peer = encode(try Std.basePoint.mul(peer_scalar, .big));
    const private: [32]u8 = @as([31]u8, @splat(0x5a)) ++ .{0x01};
    var out: [32]u8 = @splat(0xcc);
    try testing.expectError(error.CryptoFailed, ops.shared_x(&private, &peer, &out));
    try testing.expectEqual(2, fake.model.starts);
    try testing.expect(std.mem.allEqual(u8, &out, 0xcc));
    try testing.expectEqual(1, test_hook.wipes);
    try testing.expect(test_hook.all_wiped);
    try testing.expect(fake.model.powered_down);
    try testing.expect(!owner.is_owned());

    reset_all();
    fake.model.corrupt_on_start = 1;
    var key: [32]u8 = @splat(0xaa);
    var public: [64]u8 = @splat(0xbb);
    try testing.expectError(error.CryptoFailed, ops.key_pair(&key, &public));
    try testing.expect(std.mem.allEqual(u8, &key, 0));
    try testing.expect(std.mem.allEqual(u8, &public, 0xbb));
}

test "SMP shared_x refuses a zero or out-of-range private key before any draw or register write" {
    const peer = encode(try Std.basePoint.mul(peer_scalar, .big));
    for ([_][32]u8{ @splat(0), @splat(0xff) }) |private| {
        reset_all();
        var out: [32]u8 = @splat(0xcc);
        try testing.expectError(error.CryptoFailed, ops.shared_x(&private, &peer, &out));
        try testing.expectEqual(0, TestRandom.calls);
        try testing.expectEqual(0, fake.model.register_writes);
        try testing.expect(std.mem.allEqual(u8, &out, 0xcc));
    }
}

test "the SMP's busy engine declines without a register write" {
    reset_all();
    try owner.acquire();
    defer owner.release();
    var private: [32]u8 = @splat(0xaa);
    var public: [64]u8 = @splat(0xbb);
    try testing.expectError(error.CryptoFailed, ops.key_pair(&private, &public));
    try testing.expectEqual(0, fake.model.register_writes);
    try testing.expect(std.mem.allEqual(u8, &private, 0));
}
