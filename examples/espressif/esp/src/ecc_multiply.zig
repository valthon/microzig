//! The ECC accelerator's whole P-256 multiplication as OpenThread's provider takes it
//! (docs/design/esp-openthread.md §9). The accelerator has no blinding and the C6 has no
//! constant-latency mode, so only `public` requests reach it; a `secret` request is declined
//! before the engine is touched and runs in Mbed TLS software. So is any request on a chip
//! revision other than the one the binding's cost was measured on. Free of the HAL, so the host
//! tests below run it against a fake engine; `ecc_provider.zig` binds it to `hal.ecc`.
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
/// ESP-IDF numbers it. `bound_revision` is the binding's: the one revision served, or null for
/// every revision.
pub fn Whole(comptime engine: type, comptime bound_revision: ?u16) type {
    return struct {
        /// Writes the product to `out` only when the outcome is `done`.
        pub fn run(out: *engine.Point, scalar: *const [32]u8, point: *const engine.Point, public: bool) Outcome {
            if (!public) return .unavailable;
            if (bound_revision) |bound| if (engine.revision() != bound) return .unavailable;
            out.* = engine.multiply(scalar.*, point.*) catch |err| return outcome_of(err);
            return .done;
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

    /// One count per `Outcome`, under its name.
    pub const Counts = struct { done: u32 = 0, unavailable: u32 = 0, invalid_input: u32 = 0, hardware_fault: u32 = 0 };

    pub fn record(self: *Tally, public: bool, outcome: Outcome) void {
        const counts = if (public) &self.public else &self.secret;
        switch (outcome) {
            inline else => |tag| @field(counts, @tagName(tag)) +%= 1,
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

    const line_format = "P-256 whole {s}: done={d} unavailable={d} invalid_input={d} hardware_fault={d}\r\n";

    fn report_line_max(comptime mode: []const u8) usize {
        const max = std.math.maxInt(u32);
        return std.fmt.count(line_format, .{ mode, max, max, max, max });
    }

    fn line(buffer: []u8, comptime mode: []const u8, counts: Counts) []const u8 {
        return std.fmt.bufPrint(buffer, line_format, .{ mode, counts.done, counts.unavailable, counts.invalid_input, counts.hardware_fault }) catch unreachable;
    }
};

const testing = std.testing;

const Fake = struct {
    pub const Point = struct { x: [32]u8, y: [32]u8 };
    pub const Error = error{ Timeout, InvalidPoint, InvalidScalar, Busy };
    var calls: u32 = 0;
    var answer: Error!Point = undefined;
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
}

test "the tally's report gives one line per mode and fits its buffer at every count's maximum" {
    var buffer: [Tally.report_max]u8 = undefined;
    var tally: Tally = .{ .public = .{ .done = 3, .hardware_fault = 1 }, .secret = .{ .unavailable = 7 } };
    try testing.expectEqualStrings(
        "P-256 whole public: done=3 unavailable=0 invalid_input=0 hardware_fault=1\r\n" ++
            "P-256 whole secret: done=0 unavailable=7 invalid_input=0 hardware_fault=0\r\n",
        tally.report(&buffer),
    );
    const max = std.math.maxInt(u32);
    const full: Tally.Counts = .{ .done = max, .unavailable = max, .invalid_input = max, .hardware_fault = max };
    tally = .{ .public = full, .secret = full };
    try testing.expectEqual(Tally.report_max, tally.report(&buffer).len);
}
