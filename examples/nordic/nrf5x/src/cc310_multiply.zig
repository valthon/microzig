//! Steps 1 to 4 of the adapter's whole P-256 multiplication past its flag test: the factor draw,
//! the blinded or plain projective start, the job stepped to its end, and the wipe
//! (docs/design/nrf-cc310.md, Whole multiplication for OpenThread, The call and Secret mode).
//! Generic over the engine and the job so the host tests below run it without a CC310.
const std = @import("std");

pub const Outcome = union(enum) {
    done,
    unavailable,
    rng_failed: c_int,
    hardware_fault,
};

/// MBEDTLS_ERR_ECP_RANDOM_FAILED, what Mbed TLS returns when its own blinding draws are all
/// rejected (`ecp.c:1715-1717`).
pub const random_failed: c_int = -0x4D00;
pub const max_draws = 4;

/// The P-256 field prime, big-endian.
const prime = [32]u8{
    0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
};

/// 2 ≤ factor < p, Mbed TLS's range (`ecp.c:1193`). Every byte is read and no branch depends on
/// the factor; only the returned verdict is public.
pub fn in_range(factor: *const [32]u8) bool {
    var below_prime: u16 = 0;
    var below_two: u16 = 0;
    var i: usize = factor.len;
    while (i > 0) {
        i -= 1;
        const byte: u16 = factor[i];
        below_prime = ((byte -% prime[i] -% below_prime) >> 8) & 1;
        const low: u16 = if (i == factor.len - 1) 2 else 0;
        below_two = ((byte -% low -% below_two) >> 8) & 1;
    }
    return below_prime & ~below_two & 1 == 1;
}

/// Draws the factor from the caller's RNG, every draw before the first bracket.
fn draw_factor(rng: anytype, factor: *[32]u8) ?Outcome {
    const call = rng.call orelse return .{ .rng_failed = random_failed };
    for (0..max_draws) |_| {
        const status = call(rng.context, factor, factor.len);
        if (status != 0) return .{ .rng_failed = status };
        if (in_range(factor)) return null;
    }
    return .{ .rng_failed = random_failed };
}

pub fn Whole(comptime Engine: type, comptime Job: type) type {
    return struct {
        /// Every secret the call holds. The caller provides it and finds it zeroed on every exit.
        pub const Scratch = struct {
            factor: [32]u8,
            scalar: [32]u8,
            start: Engine.Projective,
            job: Job,
        };

        /// `secret` draws a factor and starts from (λx, λy, λ); public mode ignores `rng`.
        /// `point` and `scalar` are validated by the dispatcher.
        pub fn multiply(scratch: *Scratch, out: *[2][32]u8, scalar: *const [32]u8, point: *const [2][32]u8, secret: bool, rng: anytype) Outcome {
            defer std.crypto.secureZero(u8, std.mem.asBytes(scratch));
            if (secret) {
                if (draw_factor(rng, &scratch.factor)) |failure| return failure;
                // Acceptance is the first ENABLE write; Busy comes before it (`core.zig:119`).
                Engine.blind(&scratch.start, point, &scratch.factor) catch |err| return switch (err) {
                    error.Busy => .unavailable,
                    error.HardwareFault => .hardware_fault,
                };
            } else {
                scratch.start = Engine.projective(point);
            }
            scratch.scalar = scalar.*;
            scratch.job = Job.start_projective(scratch.scalar, scratch.start);
            var accepted = secret;
            while (true) {
                const result = scratch.job.step(null) catch |err| return switch (err) {
                    error.Busy => if (accepted) .hardware_fault else .unavailable,
                    // A zero Z before the inversion: a validated scalar and point cannot give it.
                    else => .hardware_fault,
                };
                accepted = true;
                if (result) |coordinates| {
                    out.* = .{ coordinates.x, coordinates.y };
                    return .done;
                }
            }
        }
    };
}

const testing = std.testing;
const P256 = std.crypto.ecc.P256;
const Fe = P256.Fe;

const Fake = struct {
    pub const Projective = P256;
    const Error = error{ Busy, HardwareFault };

    var brackets: usize = 0;
    var fail_at: ?usize = null;
    var failure: Error = error.HardwareFault;
    var zero_z = false;
    var started: P256 = undefined;

    fn reset() void {
        brackets = 0;
        fail_at = null;
        zero_z = false;
    }

    fn bracket() Error!void {
        defer brackets += 1;
        if (fail_at == brackets) return failure;
    }

    pub fn projective(point: *const [2][32]u8) P256 {
        return P256.fromSerializedAffineCoordinates(point[0], point[1], .big) catch unreachable;
    }

    pub fn blind(out: *P256, point: *const [2][32]u8, factor: *const [32]u8) Error!void {
        try bracket();
        const p = projective(point);
        const lambda = Fe.fromBytes(factor.*, .big) catch unreachable;
        out.* = .{ .x = p.x.mul(lambda), .y = p.y.mul(lambda), .z = lambda };
    }
};

const Coordinates = struct { x: [32]u8, y: [32]u8 };

/// Three brackets per job; the result is read from the start point as the PKA job reads it,
/// so a factor that did not cancel would change it.
const FakeJob = struct {
    scalar: [32]u8,
    point: P256,
    units_left: usize = 3,

    pub fn start_projective(scalar: [32]u8, point: P256) FakeJob {
        Fake.started = point;
        return .{ .scalar = scalar, .point = point };
    }

    pub fn step(self: *FakeJob, entropy: ?u8) (std.crypto.errors.IdentityElementError || Fake.Error)!?Coordinates {
        std.debug.assert(entropy == null);
        try Fake.bracket();
        self.units_left -= 1;
        if (self.units_left != 0) return null;
        if (Fake.zero_z) return error.IdentityElement;
        const affine = (try self.point.mul(self.scalar, .big)).affineCoordinates();
        return .{ .x = affine.x.toBytes(.big), .y = affine.y.toBytes(.big) };
    }
};

const W = Whole(Fake, FakeJob);

const Rng = struct {
    call: ?*const fn (?*anyopaque, [*]u8, usize) callconv(.c) c_int,
    context: ?*anyopaque,
};

/// Serves queued draws in order and counts the calls.
const Draws = struct {
    queue: []const [32]u8,
    status: c_int = 0,
    calls: usize = 0,

    fn rng(self: *Draws) Rng {
        return .{ .call = fill, .context = self };
    }

    fn fill(context: ?*anyopaque, out: [*]u8, len: usize) callconv(.c) c_int {
        const self: *Draws = @ptrCast(@alignCast(context.?));
        std.debug.assert(len == 32);
        defer self.calls += 1;
        if (self.status != 0) return self.status;
        out[0..32].* = self.queue[@min(self.calls, self.queue.len - 1)];
        return 0;
    }
};

fn fixed(comptime text: []const u8) [32]u8 {
    var bytes: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch unreachable;
    return bytes;
}

const p_minus_one = fixed("ffffffff00000001000000000000000000000000fffffffffffffffffffffffe");
const two = fixed("0000000000000000000000000000000000000000000000000000000000000002");
const one = fixed("0000000000000000000000000000000000000000000000000000000000000001");
const zero: [32]u8 = @splat(0);
const test_scalar = fixed("c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721");

fn peer() [2][32]u8 {
    const point = P256.basePoint.mul(fixed("0000000000000000000000000000000000000000000000000000000000c0ffee"), .big) catch unreachable;
    const affine = point.affineCoordinates();
    return .{ affine.x.toBytes(.big), affine.y.toBytes(.big) };
}

fn expected() [2][32]u8 {
    const p = peer();
    const product = (Fake.projective(&p).mul(test_scalar, .big) catch unreachable).affineCoordinates();
    return .{ product.x.toBytes(.big), product.y.toBytes(.big) };
}

fn expect_wiped(scratch: *const W.Scratch) !void {
    try testing.expect(std.mem.allEqual(u8, std.mem.asBytes(scratch), 0));
}

fn run(draws: *Draws, secret: bool, out: *[2][32]u8) !Outcome {
    var scratch: W.Scratch = undefined;
    const p = peer();
    const outcome = W.multiply(&scratch, out, &test_scalar, &p, secret, draws.rng());
    try expect_wiped(&scratch);
    return outcome;
}

test "the factor range is 2 to p - 1" {
    try testing.expect(!in_range(&zero));
    try testing.expect(!in_range(&one));
    try testing.expect(in_range(&two));
    try testing.expect(in_range(&p_minus_one));
    try testing.expect(!in_range(&prime));
    try testing.expect(!in_range(&@as([32]u8, @splat(0xff))));
    var above = prime;
    above[19] = 1;
    try testing.expect(!in_range(&above));
    var below = prime;
    below[7] = 0;
    try testing.expect(in_range(&below));
}

test "every factor in range gives the software result from a different start" {
    Fake.reset();
    var random = std.Random.DefaultPrng.init(0x310);
    const factors = [_][32]u8{ two, p_minus_one, undefined };
    var starts: [factors.len]P256 = undefined;
    for (factors, 0..) |queued, i| {
        var factor = queued;
        if (i == 2) {
            random.random().bytes(&factor);
            factor[0] &= 0x7f;
        }
        var draws: Draws = .{ .queue = &.{factor} };
        var out: [2][32]u8 = undefined;
        Fake.brackets = 0;
        try testing.expectEqual(Outcome.done, try run(&draws, true, &out));
        try testing.expectEqual(1, draws.calls);
        try testing.expectEqual(1 + 3, Fake.brackets);
        try testing.expectEqual(expected(), out);
        starts[i] = Fake.started;
    }
    try testing.expect(!starts[0].x.equivalent(starts[1].x));
    try testing.expect(!starts[1].z.equivalent(starts[2].z));
}

test "public mode draws nothing and starts from Z = 1" {
    Fake.reset();
    var draws: Draws = .{ .queue = &.{two} };
    var out: [2][32]u8 = undefined;
    try testing.expectEqual(Outcome.done, try run(&draws, false, &out));
    try testing.expectEqual(0, draws.calls);
    try testing.expectEqual(3, Fake.brackets);
    try testing.expect(Fake.started.z.equivalent(Fe.one));
    try testing.expectEqual(expected(), out);
    var none: [2][32]u8 = undefined;
    var scratch: W.Scratch = undefined;
    const p = peer();
    try testing.expectEqual(Outcome.done, W.multiply(&scratch, &none, &test_scalar, &p, false, Rng{ .call = null, .context = null }));
    try testing.expectEqual(expected(), none);
}

test "rejected draws are drawn again, four at most, before any bracket" {
    Fake.reset();
    var draws: Draws = .{ .queue = &.{ zero, one, prime, two } };
    var out: [2][32]u8 = undefined;
    try testing.expectEqual(Outcome.done, try run(&draws, true, &out));
    try testing.expectEqual(4, draws.calls);
    try testing.expectEqual(expected(), out);

    Fake.reset();
    var rejected: Draws = .{ .queue = &.{ zero, one, prime, prime, two } };
    try testing.expectEqual(Outcome{ .rng_failed = random_failed }, try run(&rejected, true, &out));
    try testing.expectEqual(max_draws, rejected.calls);
    try testing.expectEqual(0, Fake.brackets);
}

test "an RNG error returns its own status before any bracket" {
    for ([_]c_int{ -123, -0x000E }) |status| {
        Fake.reset();
        var draws: Draws = .{ .queue = &.{two}, .status = status };
        var out: [2][32]u8 = undefined;
        try testing.expectEqual(Outcome{ .rng_failed = status }, try run(&draws, true, &out));
        try testing.expectEqual(1, draws.calls);
        try testing.expectEqual(0, Fake.brackets);
    }
    var scratch: W.Scratch = undefined;
    var out: [2][32]u8 = undefined;
    const p = peer();
    try testing.expectEqual(Outcome{ .rng_failed = random_failed }, W.multiply(&scratch, &out, &test_scalar, &p, true, Rng{ .call = null, .context = null }));
    try expect_wiped(&scratch);
}

test "Busy from the first bracket is Unavailable, later Busy and faults are faults" {
    for ([_]bool{ true, false }) |secret| {
        const brackets: usize = if (secret) 4 else 3;
        for (0..brackets) |at| {
            for ([_]Fake.Error{ error.Busy, error.HardwareFault }) |failure| {
                Fake.reset();
                Fake.fail_at = at;
                Fake.failure = failure;
                var draws: Draws = .{ .queue = &.{two} };
                var out: [2][32]u8 = @splat(@splat(0xa5));
                const want: Outcome = if (at == 0 and failure == error.Busy) .unavailable else .hardware_fault;
                try testing.expectEqual(want, try run(&draws, secret, &out));
                try testing.expectEqual(at + 1, Fake.brackets);
                try testing.expectEqual(@as([2][32]u8, @splat(@splat(0xa5))), out);
            }
        }
    }
}

test "a zero Z before the inversion is a fault" {
    for ([_]bool{ true, false }) |secret| {
        Fake.reset();
        Fake.zero_z = true;
        var draws: Draws = .{ .queue = &.{two} };
        var out: [2][32]u8 = @splat(@splat(0x5a));
        try testing.expectEqual(Outcome.hardware_fault, try run(&draws, secret, &out));
        try testing.expectEqual(@as([2][32]u8, @splat(@splat(0x5a))), out);
    }
}
