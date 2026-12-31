//! The ECC accelerator's whole P-256 multiplication as OpenThread's provider takes it
//! (docs/design/esp-openthread.md §9). `run` serves `public` requests on the plain engine call; a
//! `secret` request is declined before the engine is touched and runs in Mbed TLS software. So is
//! a `public` request on a chip revision other than the one the binding's cost was measured on.
//! `run_blinded` is the secret path of docs/design/esp-ecc-blinding.md, the engine's secret call
//! with the request's RNG, to which a deployed image routes every `secret` request; it compares
//! no revision, since the provider compares the secret entry's with the board's once at start
//! (`ecc_provider.zig`, docs/design/esp-ecc-blinding.md, Record and lookup). Free of the
//! HAL, so the host tests below run it against a fake engine; `ecc_provider.zig` binds it to
//! `hal.ecc`.
const std = @import("std");

/// What one request came to; the provider maps every case but `done` to its `Failure`.
pub const Outcome = enum { done, unavailable, invalid_input, hardware_fault };

/// The answer to every error of `hal.ecc.multiply` (port/espressif/esp/src/hal/ecc.zig). The
/// switch is exhaustive, so a new error of the HAL does not compile until it has an answer.
///
/// The dispatcher (`modules/openthread/src/ecp_provider.c`, `check_term`) has already checked
/// in constant time that the scalar is in [1, n) and that the point is canonical and on the
/// curve. So the HAL's own refusals can only mean:
/// - `Busy`: another caller owns the accelerator, before anything was written to it. Software
///   takes the request, as for a mode the image does not bind.
/// - `Timeout`: the accelerator did not finish.
/// - `InvalidPoint`: the accelerator's verification refused a point the dispatcher accepted. A
///   valid point refused is a fault of the accelerator, not of the input; answering
///   `invalid_input` would reject a valid peer, while a fault is recomputed in software under
///   the image's `retry_software` policy.
/// - `InvalidScalar`: a scalar outside [1, n), which only a caller other than the dispatcher can
///   pass. The provider rejects the input.
pub fn outcome_of(err: anytype) Outcome {
    return switch (err) {
        error.Busy => .unavailable,
        error.Timeout => .hardware_fault,
        error.InvalidPoint => .hardware_fault,
        error.InvalidScalar => .invalid_input,
    };
}

/// `engine` has `Point`, a struct of big-endian `x` and `y`,
/// `fn multiply([32]u8, Point) Error!Point` and `fn revision() u16`, the chip revision as
/// ESP-IDF numbers it. `bound_revision` is the binding's: the one revision `run` serves, or null
/// for every revision.
pub fn Whole(comptime engine: type, comptime bound_revision: ?u16) type {
    return struct {
        /// Writes the product to `out` only when the outcome is `done`.
        pub fn run(out: *engine.Point, scalar: *const [32]u8, point: *const engine.Point, public: bool) Outcome {
            if (!public) return .unavailable;
            if (bound_revision) |bound| if (engine.revision() != bound) return .unavailable;
            out.* = engine.multiply(scalar.*, point.*) catch |err| return outcome_of(err);
            return .done;
        }

        /// `out` = `scalar`·`point` through the engine's secret call, `engine.multiply_blinded`
        /// (`hal.ecc` by the path the provider chose at start), drawing any blinding from `rng`,
        /// the request's C RNG (`call`, `context`, as Mbed TLS's `f_rng`), on every revision.
        /// Writes `out` only on `done`; wipes its copies.
        pub fn run_blinded(out: *engine.Point, scalar: *const [32]u8, point: *const engine.Point, rng: anytype) BlindedOutcome {
            var status: RngStatus(@TypeOf(rng)) = .{ .rng = rng };
            var coordinates: [64]u8 = point.x ++ point.y;
            defer std.crypto.secureZero(u8, &coordinates);
            var result: [64]u8 = undefined;
            defer std.crypto.secureZero(u8, &result);
            engine.multiply_blinded(scalar, &coordinates, status.as_engine_rng(engine.Rng), &result) catch |err|
                return blinded_outcome_of(err, status.status);
            out.* = .{ .x = result[0..32].*, .y = result[32..64].* };
            return .done;
        }
    };
}

/// Mbed TLS 3.6.8 include/mbedtls/ecp.h: the status for a failed draw that has no status of its
/// own, as `mbedtls_ecp_mul` uses for its own rejected draws (`ecp.c`).
pub const ecp_random_failed: c_int = -0x4D00;

/// What one blinded request came to (docs/design/esp-ecc-blinding.md, RNG contract, Failure).
pub const BlindedOutcome = union(enum) {
    done,
    unavailable,
    invalid_input,
    hardware_fault,
    /// The RNG failed, or every draw was rejected: the request fails with this status, never in
    /// software.
    rng_failed: c_int,
};

/// The answer to every error of `hal.ecc.multiply_blinded`. `status` is the last C status the
/// RNG returned: a nonzero status is passed on; zero means the draws were rejected, which fails
/// as Mbed TLS fails its own.
///
/// - `InvalidScalar`: a scalar outside [1, n), which only a caller other than the dispatcher can
///   pass; nothing was drawn.
/// - `RngFailed`: before the engine was touched.
/// - `Busy`: another caller owns the accelerator, after the draw and before anything was
///   written. Software takes the request, as for a mode the image does not bind.
/// - `Timeout`, `InvalidPoint`: a fault of the accelerator, as for `outcome_of`.
/// - `UnsupportedRevision`: the H2 security-mode values on a revision before 1.2, before
///   anything was drawn; only the qualification image meets it, since a deployed provider runs
///   `blinded` on such a revision (`ecc_provider.start`). Software takes the request.
pub fn blinded_outcome_of(err: anytype, status: c_int) BlindedOutcome {
    return switch (err) {
        error.InvalidScalar => .invalid_input,
        error.RngFailed => .{ .rng_failed = if (status != 0) status else ecp_random_failed },
        error.Busy, error.UnsupportedRevision => .unavailable,
        error.Timeout => .hardware_fault,
        error.InvalidPoint => .hardware_fault,
    };
}

/// The engine's RNG over a C callback: keeps the callback's last status, and fails the fill when
/// it is nonzero. A null callback fails with status 0.
fn RngStatus(comptime Callback: type) type {
    return struct {
        rng: Callback,
        status: c_int = 0,

        const Self = @This();

        fn as_engine_rng(self: *Self, comptime EngineRng: type) EngineRng {
            return .{ .context = self, .fill = fill };
        }

        fn fill(context: *anyopaque, buffer: []u8) error{RngFailed}!void {
            const self: *Self = @ptrCast(@alignCast(context));
            const call = self.rng.call orelse {
                self.status = 0;
                return error.RngFailed;
            };
            self.status = call(self.rng.context, buffer.ptr, buffer.len);
            if (self.status != 0) return error.RngFailed;
        }
    };
}

/// Each mode's outcomes since boot, which the image's `crypto` command prints, so that a bench
/// run can tell the accelerator took its `public` requests from software having taken them.
/// Foreground only: the provider runs inside the node's calls, and the command line in the same
/// loop. The counts wrap.
pub const Tally = struct {
    public: Counts = .{},
    secret: Counts = .{},

    /// One count per `BlindedOutcome`, under its name; `rng_failed` only on the blinded path.
    pub const Counts = struct { done: u32 = 0, unavailable: u32 = 0, invalid_input: u32 = 0, hardware_fault: u32 = 0, rng_failed: u32 = 0 };

    pub fn record(self: *Tally, public: bool, outcome: Outcome) void {
        const counts = if (public) &self.public else &self.secret;
        switch (outcome) {
            inline else => |tag| @field(counts, @tagName(tag)) +%= 1,
        }
    }

    /// A `secret` request's outcome on the blinded path.
    pub fn record_blinded(self: *Tally, outcome: BlindedOutcome) void {
        switch (outcome) {
            inline else => |_, tag| @field(self.secret, @tagName(tag)) +%= 1,
        }
    }

    /// Longest text of `report`: every count at its maximum.
    pub const report_max = report_line_max("public") + report_line_max("secret");

    /// One line per mode, ending in CR LF.
    pub fn report(self: *const Tally, buffer: *[report_max]u8) []const u8 {
        const public = line(buffer, "public", self.public);
        const secret = line(buffer[public.len..], "secret", self.secret);
        return buffer[0 .. public.len + secret.len];
    }

    const line_format = "P-256 whole {s}: done={d} unavailable={d} invalid_input={d} hardware_fault={d} rng_failed={d}\r\n";

    fn report_line_max(comptime mode: []const u8) usize {
        const max = std.math.maxInt(u32);
        return std.fmt.count(line_format, .{ mode, max, max, max, max, max });
    }

    fn line(buffer: []u8, comptime mode: []const u8, counts: Counts) []const u8 {
        return std.fmt.bufPrint(buffer, line_format, .{ mode, counts.done, counts.unavailable, counts.invalid_input, counts.hardware_fault, counts.rng_failed }) catch unreachable;
    }
};

const testing = std.testing;

const Fake = struct {
    pub const Point = struct { x: [32]u8, y: [32]u8 };
    pub const Error = error{ Timeout, InvalidPoint, InvalidScalar, Busy };
    pub const BlindedError = error{ InvalidScalar, RngFailed, Busy, InvalidPoint, Timeout, UnsupportedRevision };
    pub const Rng = struct { context: *anyopaque, fill: *const fn (*anyopaque, []u8) error{RngFailed}!void };
    var calls: u32 = 0;
    var answer: Error!Point = undefined;
    /// The blinded call draws once, then answers this, or the draw's error.
    var blinded_answer: BlindedError![64]u8 = undefined;
    var chip_revision: u16 = 102;

    pub fn revision() u16 {
        return chip_revision;
    }

    pub fn multiply(scalar: [32]u8, point: Point) Error!Point {
        _ = scalar;
        _ = point;
        calls += 1;
        return answer;
    }

    pub fn multiply_blinded(scalar: *const [32]u8, point: *const [64]u8, rng: Rng, out: *[64]u8) BlindedError!void {
        _ = scalar;
        _ = point;
        calls += 1;
        var draw: [32]u8 = undefined;
        try rng.fill(rng.context, &draw);
        out.* = try blinded_answer;
    }
};

const C_Rng = struct {
    call: ?*const fn (?*anyopaque, [*]u8, usize) callconv(.c) c_int,
    context: ?*anyopaque,
};

const TestRng = struct {
    status: c_int = 0,
    draws: u32 = 0,

    fn call(context: ?*anyopaque, buffer: [*]u8, len: usize) callconv(.c) c_int {
        const self: *TestRng = @ptrCast(@alignCast(context.?));
        self.draws += 1;
        @memset(buffer[0..len], 0x5c);
        return self.status;
    }

    fn c(self: *TestRng) C_Rng {
        return .{ .call = call, .context = self };
    }
};

const product: Fake.Point = .{ .x = @splat(0x11), .y = @splat(0x22) };
const untouched: Fake.Point = .{ .x = @splat(0xaa), .y = @splat(0xbb) };
const test_scalar: [32]u8 = @splat(0x01);
const input: Fake.Point = .{ .x = @splat(0x33), .y = @splat(0x44) };

test "a secret request is declined before the engine is touched" {
    Fake.calls = 0;
    Fake.answer = product;
    var out = untouched;
    try testing.expectEqual(.unavailable, Whole(Fake, null).run(&out, &test_scalar, &input, false));
    try testing.expectEqual(0, Fake.calls);
    try testing.expectEqual(untouched, out);
}

test "a public request returns the engine's product" {
    Fake.calls = 0;
    Fake.answer = product;
    var out = untouched;
    try testing.expectEqual(.done, Whole(Fake, null).run(&out, &test_scalar, &input, true));
    try testing.expectEqual(1, Fake.calls);
    try testing.expectEqual(product, out);
}

test "every engine error has its answer and leaves the output alone" {
    const cases = [_]struct { Fake.Error, Outcome }{
        .{ error.Busy, .unavailable },
        .{ error.Timeout, .hardware_fault },
        .{ error.InvalidPoint, .hardware_fault },
        .{ error.InvalidScalar, .invalid_input },
    };
    for (cases) |case| {
        Fake.calls = 0;
        Fake.answer = case[0];
        var out = untouched;
        try testing.expectEqual(case[1], Whole(Fake, null).run(&out, &test_scalar, &input, true));
        try testing.expectEqual(1, Fake.calls);
        try testing.expectEqual(untouched, out);
    }
}

test "a request on a revision other than the bound one is declined before the engine is touched" {
    Fake.calls = 0;
    Fake.answer = product;
    defer Fake.chip_revision = 102;
    for ([_]u16{ 0, 1, 101, 103, 200 }) |other| {
        Fake.chip_revision = other;
        var out = untouched;
        try testing.expectEqual(.unavailable, Whole(Fake, 102).run(&out, &test_scalar, &input, true));
        try testing.expectEqual(untouched, out);
    }
    try testing.expectEqual(0, Fake.calls);
    Fake.chip_revision = 102;
    var out = untouched;
    try testing.expectEqual(.done, Whole(Fake, 102).run(&out, &test_scalar, &input, true));
    try testing.expectEqual(1, Fake.calls);
    try testing.expectEqual(product, out);
}

test "no bound revision serves every revision" {
    defer Fake.chip_revision = 102;
    for ([_]u16{ 0, 1, 102 }) |any| {
        Fake.calls = 0;
        Fake.answer = product;
        Fake.chip_revision = any;
        var out = untouched;
        try testing.expectEqual(.done, Whole(Fake, null).run(&out, &test_scalar, &input, true));
        try testing.expectEqual(1, Fake.calls);
    }
}

test "the tally counts each outcome under its request's mode" {
    var tally: Tally = .{};
    tally.record(true, .done);
    tally.record(true, .done);
    tally.record(true, .hardware_fault);
    tally.record(false, .unavailable);
    tally.record(true, .invalid_input);
    try testing.expectEqual(Tally.Counts{ .done = 2, .invalid_input = 1, .hardware_fault = 1 }, tally.public);
    try testing.expectEqual(Tally.Counts{ .unavailable = 1 }, tally.secret);
    tally.secret.unavailable = std.math.maxInt(u32);
    tally.record(false, .unavailable);
    try testing.expectEqual(0, tally.secret.unavailable);
    tally.record_blinded(.done);
    tally.record_blinded(.{ .rng_failed = -1 });
    tally.record_blinded(.{ .rng_failed = ecp_random_failed });
    tally.record_blinded(.hardware_fault);
    try testing.expectEqual(Tally.Counts{ .done = 1, .hardware_fault = 1, .rng_failed = 2 }, tally.secret);
    try testing.expectEqual(Tally.Counts{ .done = 2, .invalid_input = 1, .hardware_fault = 1 }, tally.public);
}

test "the tally's report gives one line per mode and fits its buffer at every count's maximum" {
    var buffer: [Tally.report_max]u8 = undefined;
    var tally: Tally = .{ .public = .{ .done = 3, .hardware_fault = 1 }, .secret = .{ .unavailable = 7 } };
    try testing.expectEqualStrings(
        "P-256 whole public: done=3 unavailable=0 invalid_input=0 hardware_fault=1 rng_failed=0\r\n" ++
            "P-256 whole secret: done=0 unavailable=7 invalid_input=0 hardware_fault=0 rng_failed=0\r\n",
        tally.report(&buffer),
    );
    const max = std.math.maxInt(u32);
    const full: Tally.Counts = .{ .done = max, .unavailable = max, .invalid_input = max, .hardware_fault = max, .rng_failed = max };
    tally = .{ .public = full, .secret = full };
    try testing.expectEqual(Tally.report_max, tally.report(&buffer).len);
}

test "a blinded request returns the engine's product" {
    Fake.calls = 0;
    Fake.blinded_answer = product.x ++ product.y;
    var random: TestRng = .{};
    var out = untouched;
    try testing.expectEqual(BlindedOutcome.done, Whole(Fake, 102).run_blinded(&out, &test_scalar, &input, random.c()));
    try testing.expectEqual(1, Fake.calls);
    try testing.expectEqual(1, random.draws);
    try testing.expectEqual(product, out);
}

test "an RNG failure fails the blinded request with the RNG's own status" {
    Fake.calls = 0;
    Fake.blinded_answer = product.x ++ product.y;
    var random: TestRng = .{ .status = -0x34 };
    var out = untouched;
    try testing.expectEqual(BlindedOutcome{ .rng_failed = -0x34 }, Whole(Fake, null).run_blinded(&out, &test_scalar, &input, random.c()));
    try testing.expectEqual(untouched, out);
}

test "rejected draws fail the blinded request as Mbed TLS fails its own" {
    Fake.calls = 0;
    Fake.blinded_answer = error.RngFailed;
    var random: TestRng = .{};
    var out = untouched;
    try testing.expectEqual(BlindedOutcome{ .rng_failed = ecp_random_failed }, Whole(Fake, null).run_blinded(&out, &test_scalar, &input, random.c()));
    try testing.expectEqual(untouched, out);
    const no_callback: C_Rng = .{ .call = null, .context = null };
    try testing.expectEqual(BlindedOutcome{ .rng_failed = ecp_random_failed }, Whole(Fake, null).run_blinded(&out, &test_scalar, &input, no_callback));
}

test "every blinded engine error has its answer and leaves the output alone" {
    const cases = [_]struct { Fake.BlindedError, BlindedOutcome }{
        .{ error.InvalidScalar, .invalid_input },
        .{ error.Busy, .unavailable },
        .{ error.UnsupportedRevision, .unavailable },
        .{ error.Timeout, .hardware_fault },
        .{ error.InvalidPoint, .hardware_fault },
    };
    for (cases) |case| {
        Fake.blinded_answer = case[0];
        var random: TestRng = .{};
        var out = untouched;
        try testing.expectEqual(case[1], Whole(Fake, null).run_blinded(&out, &test_scalar, &input, random.c()));
        try testing.expectEqual(untouched, out);
    }
}

test "a blinded request runs on every revision: the provider compares the revision at start" {
    Fake.calls = 0;
    Fake.blinded_answer = product.x ++ product.y;
    defer Fake.chip_revision = 102;
    Fake.chip_revision = 101;
    var random: TestRng = .{};
    var out = untouched;
    try testing.expectEqual(BlindedOutcome.done, Whole(Fake, 102).run_blinded(&out, &test_scalar, &input, random.c()));
    try testing.expectEqual(1, Fake.calls);
    try testing.expectEqual(product, out);
}
