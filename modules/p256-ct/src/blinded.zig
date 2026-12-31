//! The two-call blinded multiplication, generic over an engine (docs/design/esp-ecc-blinding.md,
//! Scheme, Phases, RNG contract). A request k·P becomes call A, r·P, and call B, s·Q with
//! s = k·r⁻¹ mod n, so the engine never receives k. The draw of r and its rejection rules, the
//! preparation of s and the stack scrub live here, beside the constant-time core, so a provider
//! supplies only an engine adapter.
//!
//! This file branches only on combined verdicts (accept, reject) and handles k, r and s only by
//! passing pointers to the core's entry points and the engine, and by wiping them at fixed
//! addresses.

const builtin = @import("builtin");
const ct = @import("ct.zig");

/// A source of random bytes. `fill` writes the whole buffer or fails.
pub const Rng = struct {
    context: *anyopaque,
    fill: *const fn (*anyopaque, []u8) error{RngFailed}!void,
};

pub const Error = error{
    /// k is 0 or not below n; nothing was drawn and the engine was not touched.
    InvalidScalar,
    /// The RNG failed, or four draws were rejected; the engine was not touched.
    RngFailed,
    /// The engine is owned elsewhere; nothing was written to it.
    Busy,
    /// A call's point verification failed: a fault, since the input was validated.
    InvalidPoint,
    /// A call did not complete within the engine's bound: a fault.
    Timeout,
};

/// Draws before the request fails with `RngFailed`. An honest draw is rejected with probability
/// below 2⁻³¹, so four rejections in a row are below 2⁻¹²⁴.
pub const max_attempts = 4;

/// Bytes the scrub overwrites below the driver's frame. Gate G1 fails, per target, when the
/// deepest call chain below `run` other than the scrub needs more than the scrub writes without a
/// gap below its entry stack pointer.
pub const scrub_bytes = 1536;

/// The request sequence over `Engine`, whose contract is one hold for both calls:
///
///   begin(*Engine) error{Busy}!void
///       acquire and power up; nothing written when it returns Busy
///   multiply(*Engine, k: *const [32]u8, point: ?*const [64]u8) error{ InvalidPoint, Timeout }!void
///       one verified multiplication; with a null point the input is the engine's last result,
///       so Q stays inside the engine
///   read(*Engine, out: *[64]u8) void
///       the last result, affine x ‖ y, big-endian
///   end(*Engine) void
///       zero operand memory, power down, release; runs on every path after a successful begin
pub fn Blinded(comptime Engine: type) type {
    return struct {
        /// out = k·point. `point` is affine x ‖ y, big-endian, already validated by the caller.
        /// Every RNG draw happens before `begin`. `out` is written only on success. The stack
        /// below this frame is scrubbed once the core has run, on every return: after the check
        /// of k, after the last Prepare, whether the draw succeeded or failed.
        pub fn run(engine: *Engine, k: *const [32]u8, point: *const [64]u8, rng: Rng, out: *[64]u8) Error!void {
            var r: [32]u8 = undefined;
            var s: [32]u8 = undefined;
            defer wipe(&r);
            defer wipe(&s);
            // The scrub is called from this frame, as the check and the draw are, so its frame
            // lies over theirs.
            const valid = ct.scalar_check(k);
            if (builtin.is_test) test_hook.checked_at = test_hook.next();
            const drawn: Error!void = if (valid == all_ones)
                draw(k, rng, &r, &s)
            else
                error.InvalidScalar;
            scrub_stack();
            try drawn;
            try engine.begin();
            defer engine.end();
            try engine.multiply(&r, point);
            try engine.multiply(&s, null);
            engine.read(out);
        }
    };
}

/// The one-call request over the same `Engine` contract: the engine receives k itself, so its own
/// latency is the request's only timing protection (docs/design/esp-ecc-blinding.md, Secret
/// policy, `secure_only` and `none`). The scalar check, the scrub and the hold are `Blinded`'s;
/// nothing is drawn. An engine that returns 2·P for k = 1, as the ESP32-C6's does
/// (`hal.ecc.multiply_mode`), declares `pub const doubles_one = true`; the request then returns
/// the point itself for k = 1, selected by the core's `copy_if_one` after the read, so the
/// sequence of calls and memory accesses is the same for every k.
pub fn Direct(comptime Engine: type) type {
    const doubles_one = @hasDecl(Engine, "doubles_one") and Engine.doubles_one;
    return struct {
        /// out = k·point. `point` is affine x ‖ y, big-endian, already validated by the caller.
        /// `out` is written only on success. The stack below this frame is scrubbed once the
        /// check of k has run, on every return, before `begin`.
        pub fn run(engine: *Engine, k: *const [32]u8, point: *const [64]u8, out: *[64]u8) Error!void {
            const valid = ct.scalar_check(k);
            if (builtin.is_test) test_hook.checked_at = test_hook.next();
            scrub_stack();
            if (valid != all_ones) return error.InvalidScalar;
            try engine.begin();
            defer engine.end();
            try engine.multiply(k, point);
            engine.read(out);
            if (doubles_one) {
                ct.copy_if_one(k, point[0..32], out[0..32]);
                ct.copy_if_one(k, point[32..64], out[32..64]);
            }
        }
    };
}

const all_ones: u32 = 0xffff_ffff;

/// `ct.on_curve`, then the scrub below this frame: for a point that is secret, such as a product
/// of a secret scalar, whose limb products the core's frames would otherwise leave on the stack
/// (`mont_mul` wipes its result, not its register spills). The mask is returned on every path;
/// branch only on it whole.
pub noinline fn on_curve_scrubbed(x: *const [32]u8, y: *const [32]u8, z: *const [32]u8) u32 {
    const mask = ct.on_curve(x, y, z);
    if (builtin.is_test) test_hook.checked_at = test_hook.next();
    scrub_stack();
    if (builtin.is_test) test_hook.scrubbed_checks += 1;
    return mask;
}

/// `ct.equal32`, then the scrub below this frame: for a comparison of a secret.
pub noinline fn equal32_scrubbed(a: *const [32]u8, b: *const [32]u8) u32 {
    const mask = ct.equal32(a, b);
    if (builtin.is_test) test_hook.checked_at = test_hook.next();
    scrub_stack();
    if (builtin.is_test) test_hook.scrubbed_checks += 1;
    return mask;
}

/// The scrubbed checks run so far in this test binary, never reset: a caller's host test compares
/// it before and after the code it tests, to prove each check of a secret there is scrubbed.
pub fn scrubbed_checks() u32 {
    if (!builtin.is_test) @compileError("p256-ct: scrubbed_checks is a host-test hook");
    return test_hook.scrubbed_checks;
}

/// At most `max_attempts` draws: zero the buffer, fill it, accept on the core's combined verdict.
/// A fill that fails ends the request at once; it is never retried.
noinline fn draw(k: *const [32]u8, rng: Rng, r: *[32]u8, s: *[32]u8) error{RngFailed}!void {
    var attempt: u32 = 0;
    while (attempt < max_attempts) : (attempt += 1) {
        wipe(r);
        try rng.fill(rng.context, r);
        const verdict = ct.blind_prepare(k, r, s);
        if (builtin.is_test) {
            test_hook.prepares += 1;
            test_hook.prepared_at = test_hook.next();
        }
        if (verdict == all_ones) return;
    }
    wipe(r);
    wipe(s);
    return error.RngFailed;
}

/// Volatile byte stores, unrolled.
inline fn wipe(x: *[32]u8) void {
    const v: *volatile [32]u8 = x;
    inline for (0..32) |i| v[i] = 0;
}

/// Overwrites the stack below the caller's frame, where the draw's and the core's frames, spills
/// and saved registers were. Its frame is that region; a loop over a public count.
noinline fn scrub_stack() void {
    if (builtin.is_test) {
        test_hook.scrub_calls += 1;
        test_hook.scrubbed_at = test_hook.next();
    }
    var buf: [scrub_bytes]u8 = undefined;
    const v: *volatile [scrub_bytes]u8 = &buf;
    for (0..scrub_bytes) |i| v[i] = 0;
}

/// The host tests' view of the request's order: each event takes the next number of one sequence.
/// `builtin.is_test` is false in every other build, where none of this is analyzed.
const test_hook = if (builtin.is_test) struct {
    var seq: u32 = 0;
    var checked_at: u32 = 0;
    var prepares: u32 = 0;
    /// The last Prepare's number.
    var prepared_at: u32 = 0;
    var scrub_calls: u32 = 0;
    var scrubbed_at: u32 = 0;
    /// The last fill's number.
    var filled_at: u32 = 0;
    var began_at: u32 = 0;
    /// Not reset: callers' tests read it by difference (`scrubbed_checks`).
    var scrubbed_checks: u32 = 0;

    fn next() u32 {
        seq += 1;
        return seq;
    }

    fn reset() void {
        seq = 0;
        checked_at = 0;
        prepares = 0;
        prepared_at = 0;
        scrub_calls = 0;
        scrubbed_at = 0;
        filled_at = 0;
        began_at = 0;
    }
} else struct {};

// Host tests over a fake two-call engine computing with std's P-256.

const std = @import("std");
const testing = std.testing;
const Std = std.crypto.ecc.P256;

const Fake = struct {
    calls: u32 = 0,
    scalars: [2][32]u8 = undefined,
    points: [2]?[64]u8 = .{ null, null },
    began: bool = false,
    ended: bool = false,
    busy: bool = false,
    fail_call: ?u32 = null,
    failure: error{ InvalidPoint, Timeout } = error.Timeout,
    last: ?Std = null,

    pub fn begin(self: *Fake) error{Busy}!void {
        test_hook.began_at = test_hook.next();
        if (self.busy) return error.Busy;
        self.began = true;
    }

    pub fn multiply(self: *Fake, k: *const [32]u8, point: ?*const [64]u8) error{ InvalidPoint, Timeout }!void {
        std.debug.assert(self.began and !self.ended);
        if (self.fail_call == self.calls) return self.failure;
        self.scalars[self.calls] = k.*;
        self.points[self.calls] = if (point) |p| p.* else null;
        const input = if (point) |p|
            Std.fromSerializedAffineCoordinates(p[0..32].*, p[32..64].*, .big) catch return error.InvalidPoint
        else
            self.last.?;
        self.last = input.mulPublic(k.*, .big) catch return error.InvalidPoint;
        self.calls += 1;
    }

    pub fn read(self: *Fake, out: *[64]u8) void {
        const a = self.last.?.affineCoordinates();
        out[0..32].* = a.x.toBytes(.big);
        out[32..64].* = a.y.toBytes(.big);
    }

    pub fn end(self: *Fake) void {
        std.debug.assert(self.began);
        self.ended = true;
    }
};

const TestRng = struct {
    prng: std.Random.DefaultPrng,
    fail_at: ?u32 = null,
    /// Draws that return success and write nothing.
    no_fills: u32 = 0,
    /// Draws that write only one half of the buffer.
    half_fills: u32 = 0,
    /// Draws that return this value.
    fixed: ?[32]u8 = null,
    fixed_draws: u32 = 0,
    draws: u32 = 0,
    last: [32]u8 = undefined,

    fn fill(ctx: *anyopaque, buf: []u8) error{RngFailed}!void {
        const self: *TestRng = @ptrCast(@alignCast(ctx));
        defer self.draws += 1;
        test_hook.filled_at = test_hook.next();
        // The driver zeroes the buffer before every draw.
        for (buf) |b| std.debug.assert(b == 0);
        if (self.fail_at == self.draws) return error.RngFailed;
        if (self.no_fills > 0) {
            self.no_fills -= 1;
            return;
        }
        if (self.half_fills > 0) {
            self.half_fills -= 1;
            // Alternately only the low half (bytes 16..31) or only the high half.
            const low = self.half_fills % 2 == 0;
            const half = if (low) buf[16..32] else buf[0..16];
            self.prng.random().bytes(half);
            half[15] |= 1;
            if (!low) half[0] &= 0x7f;
            return;
        }
        if (self.fixed_draws > 0) {
            self.fixed_draws -= 1;
            @memcpy(buf, &self.fixed.?);
            return;
        }
        self.prng.random().bytes(buf);
        buf[0] &= 0x7f; // below n
        self.last = buf[0..32].*;
    }

    fn rng(self: *TestRng) Rng {
        return .{ .context = self, .fill = fill };
    }
};

fn small(v: u8) [32]u8 {
    var k: [32]u8 = @splat(0);
    k[31] = v;
    return k;
}

fn affine_bytes(p: Std) [64]u8 {
    const a = p.affineCoordinates();
    return a.x.toBytes(.big) ++ a.y.toBytes(.big);
}

fn int(b: *const [32]u8) u256 {
    return std.mem.readInt(u256, b, .big);
}

test "two calls, neither scalar is k, r·s = k, call B keeps Q, product k·P" {
    var trng = TestRng{ .prng = .init(1) };
    var keys = std.Random.DefaultPrng.init(11);
    for (0..32) |_| {
        var k: [32]u8 = undefined;
        keys.random().bytes(&k);
        k[0] &= 0x7f;
        var pk: [32]u8 = undefined;
        keys.random().bytes(&pk);
        pk[0] &= 0x7f;
        const point = try Std.basePoint.mulPublic(pk, .big);
        const p_bytes = affine_bytes(point);
        var engine = Fake{};
        var out: [64]u8 = undefined;
        try Blinded(Fake).run(&engine, &k, &p_bytes, trng.rng(), &out);
        try testing.expectEqual(@as(u32, 2), engine.calls);
        try testing.expect(!std.mem.eql(u8, &engine.scalars[0], &k));
        try testing.expect(!std.mem.eql(u8, &engine.scalars[1], &k));
        // Call A gets the drawn r and the point; call B gets s and no point.
        try testing.expectEqual(trng.last, engine.scalars[0]);
        try testing.expectEqual(p_bytes, engine.points[0].?);
        try testing.expectEqual(@as(?[64]u8, null), engine.points[1]);
        const n = ct.n_value;
        const rs: u256 = @intCast((@as(u512, int(&engine.scalars[0])) * int(&engine.scalars[1])) % n);
        try testing.expectEqual(int(&k), rs);
        try testing.expectEqual(affine_bytes(try point.mulPublic(k, .big)), out);
        try testing.expect(engine.ended);
    }
}

test "the largest scalar and the generator" {
    var trng = TestRng{ .prng = .init(12) };
    const k: [32]u8 = std.mem.toBytes(std.mem.nativeToBig(u256, ct.n_value - 1));
    const g = affine_bytes(Std.basePoint);
    var engine = Fake{};
    var out: [64]u8 = undefined;
    try Blinded(Fake).run(&engine, &k, &g, trng.rng(), &out);
    try testing.expectEqual(affine_bytes(Std.basePoint.neg()), out);
}

test "RNG failures and four rejections fail before begin" {
    const g = affine_bytes(Std.basePoint);
    const k = small(7);
    const Case = struct { rng: TestRng, draws: u32 };
    const k_int: [32]u8 = k;
    var cases = [_]Case{
        // The first fill fails: no retry.
        .{ .rng = .{ .prng = .init(2), .fail_at = 0 }, .draws = 1 },
        // A rejected draw, then a failing fill.
        .{ .rng = .{ .prng = .init(2), .no_fills = 1, .fail_at = 1 }, .draws = 2 },
        // Four silent no-fills.
        .{ .rng = .{ .prng = .init(3), .no_fills = 4 }, .draws = 4 },
        // Four draws with a zero half, alternating halves.
        .{ .rng = .{ .prng = .init(4), .half_fills = 4 }, .draws = 4 },
        // Four draws of r = k.
        .{ .rng = .{ .prng = .init(5), .fixed = k_int, .fixed_draws = 4 }, .draws = 4 },
        // Four draws of r = 1, which would hand call B the secret scalar.
        .{ .rng = .{ .prng = .init(6), .fixed = small(1), .fixed_draws = 4 }, .draws = 4 },
        // Four draws of r = n.
        .{ .rng = .{ .prng = .init(7), .fixed = std.mem.toBytes(std.mem.nativeToBig(u256, ct.n_value)), .fixed_draws = 4 }, .draws = 4 },
    };
    for (&cases) |*c| {
        var engine = Fake{};
        var out: [64]u8 = @splat(0xa5);
        try testing.expectError(error.RngFailed, Blinded(Fake).run(&engine, &k, &g, c.rng.rng(), &out));
        try testing.expect(!engine.began);
        try testing.expectEqual(c.draws, c.rng.draws);
        try testing.expectEqual(@as([64]u8, @splat(0xa5)), out);
    }
}

test "three rejected draws, then an accepted one" {
    const g = affine_bytes(Std.basePoint);
    const k = small(7);
    var rngs = [_]TestRng{
        .{ .prng = .init(8), .no_fills = 3 },
        .{ .prng = .init(9), .half_fills = 3 },
        .{ .prng = .init(10), .fixed = small(7), .fixed_draws = 3 },
    };
    for (&rngs) |*trng| {
        var engine = Fake{};
        var out: [64]u8 = undefined;
        try Blinded(Fake).run(&engine, &k, &g, trng.rng(), &out);
        try testing.expectEqual(@as(u32, 4), trng.draws);
        try testing.expectEqual(trng.last, engine.scalars[0]);
        try testing.expectEqual(affine_bytes(try Std.basePoint.mulPublic(k, .big)), out);
    }
}

test "k = 0 and k ≥ n are refused before the draw" {
    const g = affine_bytes(Std.basePoint);
    var out: [64]u8 = undefined;
    for ([_]u256{ 0, ct.n_value, ct.n_value + 1, ~@as(u256, 0) }) |v| {
        const k: [32]u8 = std.mem.toBytes(std.mem.nativeToBig(u256, v));
        var trng = TestRng{ .prng = .init(5) };
        var engine = Fake{};
        try testing.expectError(error.InvalidScalar, Blinded(Fake).run(&engine, &k, &g, trng.rng(), &out));
        try testing.expectEqual(@as(u32, 0), trng.draws);
        try testing.expect(!engine.began);
    }
}

test "Busy at begin writes nothing and does not end" {
    const g = affine_bytes(Std.basePoint);
    const k = small(9);
    var trng = TestRng{ .prng = .init(13) };
    var engine = Fake{ .busy = true };
    var out: [64]u8 = undefined;
    try testing.expectError(error.Busy, Blinded(Fake).run(&engine, &k, &g, trng.rng(), &out));
    try testing.expectEqual(@as(u32, 0), engine.calls);
    try testing.expect(!engine.ended);
    // The draw happened before the acquisition.
    try testing.expectEqual(@as(u32, 1), trng.draws);
}

test "every engine error after begin is returned and still ends" {
    const g = affine_bytes(Std.basePoint);
    const k = small(9);
    for ([_]u32{ 0, 1 }) |call| {
        for ([_]error{ InvalidPoint, Timeout }{ error.InvalidPoint, error.Timeout }) |failure| {
            var trng = TestRng{ .prng = .init(14) };
            var engine = Fake{ .fail_call = call, .failure = failure };
            var out: [64]u8 = @splat(0xa5);
            try testing.expectError(failure, Blinded(Fake).run(&engine, &k, &g, trng.rng(), &out));
            try testing.expect(engine.ended);
            try testing.expectEqual(call, engine.calls);
            try testing.expectEqual(@as([64]u8, @splat(0xa5)), out);
        }
    }
}

/// Runs one request and checks the scrub's place in it: exactly once, after the check of k, the
/// last fill and the last of `prepares` Prepares, and before `begin`.
fn run_scrubbed(engine: *Fake, k: *const [32]u8, point: *const [64]u8, trng: *TestRng, out: *[64]u8, prepares: u32) !void {
    test_hook.reset();
    const result = Blinded(Fake).run(engine, k, point, trng.rng(), out);
    const h = test_hook;
    try testing.expectEqual(@as(u32, 1), h.scrub_calls);
    try testing.expectEqual(prepares, h.prepares);
    try testing.expect(h.checked_at != 0 and h.scrubbed_at > h.checked_at);
    try testing.expect(h.scrubbed_at > h.prepared_at);
    try testing.expect(h.scrubbed_at > h.filled_at);
    if (h.began_at != 0) try testing.expect(h.began_at > h.scrubbed_at);
    return result;
}

test "the stack is scrubbed once on every exit, after the last Prepare and before begin" {
    const g = affine_bytes(Std.basePoint);
    const k = small(7);
    // Success, after zero and after three rejected draws.
    for ([_]u32{ 0, 3 }) |rejected| {
        var trng = TestRng{ .prng = .init(15), .no_fills = rejected };
        var engine = Fake{};
        var out: [64]u8 = undefined;
        try run_scrubbed(&engine, &k, &g, &trng, &out, rejected + 1);
        try testing.expectEqual(rejected + 1, trng.draws);
    }
    // RngFailed: the first fill fails, a fill fails after one to three Prepares, four rejections.
    const Failing = struct { rng: TestRng, prepares: u32 };
    var failing = [_]Failing{
        .{ .rng = .{ .prng = .init(16), .fail_at = 0 }, .prepares = 0 },
        .{ .rng = .{ .prng = .init(16), .no_fills = 1, .fail_at = 1 }, .prepares = 1 },
        .{ .rng = .{ .prng = .init(16), .no_fills = 3, .fail_at = 3 }, .prepares = 3 },
        .{ .rng = .{ .prng = .init(16), .no_fills = 4 }, .prepares = 4 },
        .{ .rng = .{ .prng = .init(16), .half_fills = 4 }, .prepares = 4 },
    };
    for (&failing) |*c| {
        var engine = Fake{};
        var out: [64]u8 = undefined;
        try testing.expectError(error.RngFailed, run_scrubbed(&engine, &k, &g, &c.rng, &out, c.prepares));
        try testing.expect(!engine.began);
    }
    // InvalidScalar: the core read k, nothing was drawn.
    {
        const zero = small(0);
        var trng = TestRng{ .prng = .init(17) };
        var engine = Fake{};
        var out: [64]u8 = undefined;
        try testing.expectError(error.InvalidScalar, run_scrubbed(&engine, &zero, &g, &trng, &out, 0));
        try testing.expectEqual(@as(u32, 0), trng.draws);
    }
    // Busy, and each engine error after begin.
    {
        var trng = TestRng{ .prng = .init(18) };
        var engine = Fake{ .busy = true };
        var out: [64]u8 = undefined;
        try testing.expectError(error.Busy, run_scrubbed(&engine, &k, &g, &trng, &out, 1));
        try testing.expect(test_hook.began_at != 0);
    }
    for ([_]u32{ 0, 1 }) |call| {
        var trng = TestRng{ .prng = .init(19) };
        var engine = Fake{ .fail_call = call };
        var out: [64]u8 = undefined;
        try testing.expectError(error.Timeout, run_scrubbed(&engine, &k, &g, &trng, &out, 1));
        try testing.expect(test_hook.began_at != 0);
    }
}

test "the scrubbed checks scrub once after the check and return its mask" {
    const g = affine_bytes(Std.basePoint);
    const one = small(1);
    var bad_y = g[32..64].*;
    bad_y[31] ^= 1;
    for (0..4) |case| {
        test_hook.reset();
        const before = scrubbed_checks();
        const got = switch (case) {
            0 => on_curve_scrubbed(g[0..32], g[32..64], &one),
            1 => on_curve_scrubbed(g[0..32], &bad_y, &one),
            2 => equal32_scrubbed(&one, &one),
            else => equal32_scrubbed(&one, g[0..32]),
        };
        try testing.expectEqual(if (case % 2 == 0) all_ones else 0, got);
        try testing.expectEqual(@as(u32, 1), test_hook.scrub_calls);
        try testing.expect(test_hook.checked_at != 0 and test_hook.scrubbed_at > test_hook.checked_at);
        try testing.expectEqual(before + 1, scrubbed_checks());
    }
}

test "Direct: one call, given k and the point, product k·P, no draw" {
    var keys = std.Random.DefaultPrng.init(21);
    for (0..16) |_| {
        var k: [32]u8 = undefined;
        keys.random().bytes(&k);
        k[0] &= 0x7f;
        var pk: [32]u8 = undefined;
        keys.random().bytes(&pk);
        pk[0] &= 0x7f;
        const point = try Std.basePoint.mulPublic(pk, .big);
        const p_bytes = affine_bytes(point);
        var engine = Fake{};
        var out: [64]u8 = undefined;
        test_hook.reset();
        try Direct(Fake).run(&engine, &k, &p_bytes, &out);
        try testing.expectEqual(@as(u32, 1), engine.calls);
        try testing.expectEqual(k, engine.scalars[0]);
        try testing.expectEqual(p_bytes, engine.points[0].?);
        try testing.expectEqual(affine_bytes(try point.mulPublic(k, .big)), out);
        try testing.expect(engine.ended);
        try testing.expectEqual(@as(u32, 0), test_hook.prepares);
    }
}

/// The fake engine with the ESP32-C6's answer to k = 1: twice the point.
const DoublingFake = struct {
    inner: Fake = .{},

    pub const doubles_one = true;

    pub fn begin(self: *DoublingFake) error{Busy}!void {
        return self.inner.begin();
    }

    pub fn multiply(self: *DoublingFake, k: *const [32]u8, point: ?*const [64]u8) error{ InvalidPoint, Timeout }!void {
        try self.inner.multiply(if (std.mem.eql(u8, k, &small(1))) &small(2) else k, point);
        self.inner.scalars[self.inner.calls - 1] = k.*;
    }

    pub fn read(self: *DoublingFake, out: *[64]u8) void {
        self.inner.read(out);
    }

    pub fn end(self: *DoublingFake) void {
        self.inner.end();
    }
};

test "Direct over an engine that doubles for k = 1 returns the point for k = 1 and k·P otherwise" {
    const g = affine_bytes(Std.basePoint);
    var keys = std.Random.DefaultPrng.init(31);
    var ks: [8][32]u8 = undefined;
    ks[0] = small(1);
    ks[1] = small(2);
    ks[2] = small(3);
    ks[3] = std.mem.toBytes(std.mem.nativeToBig(u256, ct.n_value - 1));
    for (ks[4..]) |*k| {
        keys.random().bytes(k);
        k[0] &= 0x7f;
    }
    for (ks) |k| {
        var engine = DoublingFake{};
        var out: [64]u8 = undefined;
        try Direct(DoublingFake).run(&engine, &k, &g, &out);
        try testing.expectEqual(@as(u32, 1), engine.inner.calls);
        try testing.expectEqual(k, engine.inner.scalars[0]);
        try testing.expectEqual(affine_bytes(try Std.basePoint.mulPublic(k, .big)), out);
        try testing.expect(engine.inner.ended);
    }
    // Without the declaration the engine's own answer is returned: what the select corrects.
    var plain = DoublingFake{};
    var out: [64]u8 = undefined;
    const Undeclared = struct {
        d: *DoublingFake,
        pub fn begin(self: *@This()) error{Busy}!void {
            return self.d.begin();
        }
        pub fn multiply(self: *@This(), k: *const [32]u8, point: ?*const [64]u8) error{ InvalidPoint, Timeout }!void {
            return self.d.multiply(k, point);
        }
        pub fn read(self: *@This(), o: *[64]u8) void {
            self.d.read(o);
        }
        pub fn end(self: *@This()) void {
            self.d.end();
        }
    };
    var undeclared = Undeclared{ .d = &plain };
    try Direct(Undeclared).run(&undeclared, &small(1), &g, &out);
    try testing.expectEqual(affine_bytes(Std.basePoint.dbl()), out);
}

test "Direct: scrubbed once after the check and before begin, on every return" {
    const g = affine_bytes(Std.basePoint);
    const k = small(7);
    const Case = struct { k: [32]u8, engine: Fake, result: Error!void, began: bool };
    var cases = [_]Case{
        .{ .k = k, .engine = .{}, .result = {}, .began = true },
        .{ .k = small(0), .engine = .{}, .result = error.InvalidScalar, .began = false },
        .{ .k = std.mem.toBytes(std.mem.nativeToBig(u256, ct.n_value)), .engine = .{}, .result = error.InvalidScalar, .began = false },
        .{ .k = k, .engine = .{ .busy = true }, .result = error.Busy, .began = true },
        .{ .k = k, .engine = .{ .fail_call = 0 }, .result = error.Timeout, .began = true },
        .{ .k = k, .engine = .{ .fail_call = 0, .failure = error.InvalidPoint }, .result = error.InvalidPoint, .began = true },
    };
    for (&cases) |*c| {
        var out: [64]u8 = @splat(0xa5);
        test_hook.reset();
        const result = Direct(Fake).run(&c.engine, &c.k, &g, &out);
        try testing.expectEqual(c.result, result);
        const h = test_hook;
        try testing.expectEqual(@as(u32, 1), h.scrub_calls);
        try testing.expect(h.checked_at != 0 and h.scrubbed_at > h.checked_at);
        try testing.expectEqual(c.began, h.began_at != 0);
        if (h.began_at != 0) try testing.expect(h.began_at > h.scrubbed_at);
        // `end` runs after every successful `begin`, and only then.
        try testing.expectEqual(c.engine.began, c.engine.ended);
        if (result) |_| {} else |_| try testing.expectEqual(@as([64]u8, @splat(0xa5)), out);
    }
}
