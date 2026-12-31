//! The BLE SMP's P-256 operations on `hal.ecc`'s secret path (docs/design/esp-ecc-blinding.md,
//! BLE SMP adapter and Secret policy). The private key reaches the engine only through
//! `hal.ecc.multiply_secret`, which runs the image's secret policy; its comparison with the debug
//! key and the result's curve check are `p256-ct`'s scrubbed checks, whose scrub clears the stack
//! the core used below them, and only their verdict is branched on; the product is wiped on every
//! return. The first multiplication since boot logs the start line
//! (Per consumer). Big-endian bytes, points affine x ‖ y, as in `hal.ecc`.
const std = @import("std");
const builtin = @import("builtin");
const microzig = @import("microzig");
const ecc = @import("../../ecc.zig");
const chip = @import("../../compatibility.zig").chip;
const log = @import("../../ecc/log.zig").scoped(.esp_ble);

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
/// draws the private key and, through `multiply_secret` under the blinded values, each blinding
/// scalar; any failure fails the operation.
pub fn Operations(comptime random: anytype) type {
    return struct {
        /// A fresh key pair: `private` drawn by `random`, `public` = private·G. A draw equal to the
        /// debug key, or that `multiply_secret` refuses as 0 or not below n, is drawn again, at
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

        /// out = k·point by the image's secret policy, checked on the curve; written only on
        /// success. Every error of `multiply_secret`, `UnsupportedRevision` included, fails the
        /// caller with `CryptoFailed`; `hal.ecc` logs that one once per boot.
        fn multiply(k: *const [32]u8, point: *const [64]u8, out: *[64]u8) (ecc.SecretError || Error)!void {
            var product: [64]u8 = undefined;
            defer {
                std.crypto.secureZero(u8, &product);
                if (builtin.is_test) test_hook.record(&product);
            }
            log_start();
            var unused: u8 = 0;
            try ecc.multiply_secret(k, point, .{ .context = &unused, .fill = fill }, &product);
            if (ct.on_curve_scrubbed(product[0..32], product[32..64], &affine_z) != ct.all_ones) return error.CryptoFailed;
            out.* = product;
        }

        fn fill(_: *anyopaque, buf: []u8) error{RngFailed}!void {
            random(buf) catch return error.RngFailed;
        }
    };
}

var start_logged = false;

/// Once per boot, before the first multiplication of the SMP or the controller hooks: the start
/// line of the policy the image runs. Logged outside the critical section that claims it.
fn log_start() void {
    const first = blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const first = !start_logged;
        start_logged = true;
        break :blk first;
    };
    if (!first) return;
    const value = ecc.image_policy();
    const path: ?ecc.SecretPolicy = if (ecc.can_run(value)) ecc.runs_as(value) else null;
    start_line(ecc.secret_options.secret_policy, value, path, ecc.chip_revision());
}

const chip_name = switch (chip) {
    .esp32_c6 => "ESP32-C6",
    .esp32_h2 => "ESP32-H2",
    else => unreachable,
};

/// The BLE start line (docs/design/esp-ecc-blinding.md, Per consumer): the policy selected, the
/// path run, or null where the value cannot run on this board (`hal.ecc.can_run`: an explicit
/// `secure_only` or `blinded_secure` on an ESP32-H2 before 1.2, every multiplication of which
/// fails), the chip and its revision, and `no record`, since the BLE consumers have no record.
/// Info for the default and an explicit `blinded`, a warning for every other explicit value; the
/// one-call paths add their residual risk.
fn start_line(comptime explicit: ?ecc.SecretPolicy, value: ecc.SecretPolicy, path: ?ecc.SecretPolicy, revision: ecc.Revision) void {
    const quiet = comptime explicit == null or explicit.? == .blinded;
    const ran = path orelse {
        const format = "BLE SMP secret P-256: policy {t}{s}, fails on " ++ chip_name ++ " v{d}.{d}: it needs v1.2 or later, so every multiplication fails (CryptoFailed), no record";
        const args = .{ value, if (explicit == null) " (the default)" else "", revision.major, revision.minor };
        if (quiet) log.info(format, args) else log.warn(format, args);
        return;
    };
    const format = "BLE SMP secret P-256: policy {t}{s}, runs {t} on " ++ chip_name ++ " v{d}.{d}, no record{s}";
    const args = .{
        value,          if (explicit == null) " (the default)" else "",
        ran,            revision.major,
        revision.minor, risk_text(ran),
    };
    if (quiet) log.info(format, args) else log.warn(format, args);
}

fn risk_text(path: ecc.SecretPolicy) []const u8 {
    return switch (path) {
        .secure_only => "; the engine receives the key; constant latency is its only timing protection",
        .none => "; " ++ ecc.none_warning,
        .blinded, .blinded_secure => "",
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
    ecc.test_support.reset();
    ecc.test_support.board(0, 0, false);
    start_logged = false;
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
    // n itself, which multiply_secret refuses before it draws.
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

const captured = @import("../../ecc/log.zig").captured;

test "the SMP logs its start line once per boot: the default, the chip's revision, no record" {
    reset_all();
    ecc.test_support.board(1, 3, false);
    var private: [32]u8 = undefined;
    var public: [64]u8 = undefined;
    try ops.key_pair(&private, &public);
    try ops.key_pair(&private, &public);
    const value = if (chip == .esp32_h2) "secure_only" else "blinded";
    const risk = if (chip == .esp32_h2) "; the engine receives the key; constant latency is its only timing protection" else "";
    const line = "BLE SMP secret P-256: policy " ++ value ++ " (the default), runs " ++ value ++ " on " ++ chip_name ++ " v1.3, no record" ++ risk;
    try testing.expectEqual(1, captured.matching(.info, "BLE SMP secret P-256"));
    // Every line, the H2 default's included, is written with interrupts unmasked.
    for (captured.all()) |entry| {
        if (std.mem.startsWith(u8, entry.text, "BLE SMP")) try testing.expectEqualStrings(line, entry.text);
        try testing.expectEqual(0, entry.depth);
    }
    try testing.expectEqual(0, captured.matching(.warn, "BLE SMP"));
}

test "the SMP start line names the path a burned ECC_FORCE_CONST_TIME runs the policy as" {
    if (comptime chip != .esp32_h2) return error.SkipZigTest;
    reset_all();
    ecc.test_support.board(1, 1, true);
    defer ecc.test_support.board(0, 0, false);
    var private: [32]u8 = undefined;
    var public: [64]u8 = undefined;
    try ops.key_pair(&private, &public);
    try testing.expectEqual(1, captured.matching(.info, "BLE SMP secret P-256: policy blinded (the default), runs blinded_secure on ESP32-H2 v1.1, no record"));
}

test "the SMP runs the image's policy through multiply_secret: the H2 default from 1.2 gives the engine the key" {
    reset_all();
    ecc.test_support.board(1, 2, false);
    var private: [32]u8 = undefined;
    var public: [64]u8 = undefined;
    try ops.key_pair(&private, &public);
    const expected = encode(try Std.basePoint.mul(private, .big));
    try testing.expectEqualSlices(u8, &expected, &public);
    if (chip == .esp32_h2) {
        // secure_only: one call, given the key, and no blinding draw.
        try testing.expectEqual(1, fake.model.starts);
        try testing.expectEqualSlices(u8, &private, &fake.model.start_scalars[0]);
        try testing.expectEqual(1, TestRandom.calls);
    } else {
        try expect_blinded_release(&private);
        try testing.expectEqual(2, TestRandom.calls);
    }
}

test "the SMP start line: info for the default and blinded, a warning for every other explicit value" {
    const revision: ecc.Revision = .{ .major = 1, .minor = 2 };
    const prefix = "BLE SMP secret P-256: policy ";
    const where = " on " ++ chip_name ++ " v1.2, no record";
    const Case = struct { ?ecc.SecretPolicy, ecc.SecretPolicy, std.log.Level, []const u8 };
    inline for ([_]Case{
        .{ null, .blinded, .info, prefix ++ "blinded (the default), runs blinded" ++ where },
        .{ null, .secure_only, .info, prefix ++ "secure_only (the default), runs secure_only" ++ where ++ "; the engine receives the key; constant latency is its only timing protection" },
        .{ .blinded, .blinded, .info, prefix ++ "blinded, runs blinded" ++ where },
        .{ .blinded_secure, .blinded_secure, .warn, prefix ++ "blinded_secure, runs blinded_secure" ++ where },
        .{ .secure_only, .secure_only, .warn, prefix ++ "secure_only, runs secure_only" ++ where ++ "; the engine receives the key; constant latency is its only timing protection" },
        .{ .none, .none, .warn, prefix ++ "none, runs none" ++ where ++ "; " ++ ecc.none_warning },
    }) |case| {
        captured.reset();
        start_line(case[0], case[1], case[1], revision);
        try testing.expectEqual(1, captured.count);
        try testing.expectEqual(case[2], captured.all()[0].level);
        try testing.expectEqualStrings(case[3], captured.all()[0].text);
    }
    // A burned ECC_FORCE_CONST_TIME: the path the policy runs as, with that path's risk.
    captured.reset();
    start_line(.none, .none, .secure_only, revision);
    try testing.expectEqualStrings(prefix ++ "none, runs secure_only" ++ where ++ "; the engine receives the key; constant latency is its only timing protection", captured.all()[0].text);
    // A value the board cannot run: the line says it fails, at warning.
    inline for (.{ ecc.SecretPolicy.secure_only, ecc.SecretPolicy.blinded_secure }) |value| {
        captured.reset();
        start_line(value, value, null, .{ .major = 1, .minor = 1 });
        try testing.expectEqual(1, captured.count);
        try testing.expectEqual(.warn, captured.all()[0].level);
        try testing.expectEqualStrings(prefix ++ @tagName(value) ++ ", fails on " ++ chip_name ++ " v1.1: it needs v1.2 or later, so every multiplication fails (CryptoFailed), no record", captured.all()[0].text);
    }
}
