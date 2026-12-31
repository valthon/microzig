//! The rules of the ESP ECC KAT image that need no board (docs/design/esp-openthread.md §9): the
//! whole-multiplication requests each known-answer case and each qualification route must show,
//! the verdicts, and the scalars the image draws. `build.zig`'s `test` step runs the tests below.
const std = @import("std");
const P256 = std.crypto.ecc.P256;

/// How the dispatcher is set for a known-answer pass.
/// - `whole`: the image's own adapter, which serves `public` requests and declines `secret` ones.
/// - `steps`: the route setting at which the mode query answers that no mode is bound, so every
///   request runs in Mbed TLS software, as in an image with an empty binding.
/// - `main_way`: the dispatcher's whole route with every request, `secret` and `public`, sent to
///   `hal.ecc.multiply_constant_latency`, the call main's P-256 hook made. It is not main's
///   routing: main's own `ecp_alt.c` is replayed only by the slowdown's copy of it. On an H2
///   before revision 1.2 the call declines, and software takes every request (`MainWay`).
pub const Setting = enum { whole, steps, main_way };

/// What `hal.ecc.multiply_constant_latency` does with a request on the chip the image runs on.
/// The H2 has the constant-latency mode from wafer revision 1.2 on, and an earlier H2 declines
/// every request with `UnsupportedRevision` (`hal/ecc.zig`, `require_h2_security_mode`); the C6
/// computes on every revision.
pub const MainWay = enum { completes, declines };

/// `revision` as `ecc_provider.chip_revision` numbers it, major * 100 + minor.
pub fn main_way(h2: bool, revision: u16) MainWay {
    return if (h2 and revision < 102) .declines else .completes;
}

/// The requests main's way completes, of `made` that reached it.
pub fn main_done(made: u32, way: MainWay) u32 {
    return switch (way) {
        .completes => made,
        .declines => 0,
    };
}

/// The known-answer cases, each through Mbed TLS's own entry points.
pub const Case = enum {
    /// NIST CAVP KAS ECC CDH P-256 COUNT 0: the public key and the shared secret, two
    /// `mbedtls_ecp_mul` calls with an RNG.
    ecc_cdh_cavp,
    /// RFC 6979 A.2.5: the key d·G, a deterministic signature and its verification.
    ecdsa_rfc6979,
    /// NIST CAVP SigVer P-256/SHA-256: a valid and an altered digest, two verifications.
    sigver_cavp,
    /// A verification against a public key off the curve, rejected before any dispatch.
    invalid_key,
};

/// Whole-multiplication requests per mode: those that reached `run`, and those it completed.
pub const Counts = struct {
    secret_requests: u32 = 0,
    secret_done: u32 = 0,
    public_requests: u32 = 0,
    public_done: u32 = 0,

    pub fn since(after: Counts, before: Counts) Counts {
        return .{
            .secret_requests = after.secret_requests -% before.secret_requests,
            .secret_done = after.secret_done -% before.secret_done,
            .public_requests = after.public_requests -% before.public_requests,
            .public_done = after.public_done -% before.public_done,
        };
    }
};

/// The secret and public multiplications a case makes through the dispatcher. A verification is
/// one multi-scalar sum with two terms above one, both of which the whole route takes, the
/// generator's included.
fn requests(case: Case) struct { secret: u32, public: u32 } {
    return switch (case) {
        .ecc_cdh_cavp => .{ .secret = 2, .public = 0 },
        .ecdsa_rfc6979 => .{ .secret = 2, .public = 2 },
        .sigver_cavp => .{ .secret = 0, .public = 4 },
        .invalid_key => .{ .secret = 0, .public = 0 },
    };
}

/// `way` decides only the `main_way` setting: the adapter of `whole` calls `hal.ecc.multiply`,
/// which every revision has.
pub fn expected(case: Case, setting: Setting, way: MainWay) Counts {
    const made = requests(case);
    return switch (setting) {
        .steps => .{},
        .whole => .{ .secret_requests = made.secret, .public_requests = made.public, .public_done = made.public },
        .main_way => .{
            .secret_requests = made.secret,
            .secret_done = main_done(made.secret, way),
            .public_requests = made.public,
            .public_done = main_done(made.public, way),
        },
    };
}

/// The secret operations OpenThread makes, which the slowdown times in software against main's way.
pub const Operation = enum {
    keygen,
    /// ECDH and EC-JPAKE's secret multiplications, through the dispatcher.
    peer_mul,
    sign,
    /// EC-JPAKE's proof check, r·G + h·X, through the default entry: on main's way, main's
    /// `ecp_alt.c` multiply-add in the KAT's copy of it, which never enters the dispatcher.
    zkp_muladd,
    /// The peer multiplication through the copy of main's `ecp_alt.c`, without the dispatcher.
    peer_mul_alt,
};

/// What a counted pass of the slowdown makes: secret requests that reached `run` and those it
/// completed, and the accelerator multiplications the copy of main's `ecp_alt.c` attempted.
pub const SlowdownCounts = struct { secret_requests: u32 = 0, secret_done: u32 = 0, terms: u32 = 0 };

/// The software way (`main` false) makes no whole request and attempts no term. On main's way a
/// dispatcher call makes one secret request, which completes as `main_done` says. The copy's
/// multiply-add attempts its two terms in turn and stops at the first that fails, so where main's
/// call declines it attempts one and software takes the whole sum.
pub fn slowdown_expected(operation: Operation, main: bool, way: MainWay) SlowdownCounts {
    if (!main) return .{};
    return switch (operation) {
        .keygen, .peer_mul, .sign => .{ .secret_requests = 1, .secret_done = main_done(1, way) },
        .zkp_muladd => .{ .terms = switch (way) {
            .completes => 2,
            .declines => 1,
        } },
        .peer_mul_alt => .{ .terms = 1 },
    };
}

/// The qualification's routes for a verification. `software` is the reference copy of Mbed TLS's
/// ECDSA verification, which never enters the dispatcher.
pub const Route = enum { whole, steps, software };

pub fn route_counts(route: Route) Counts {
    return switch (route) {
        .whole => .{ .public_requests = 2, .public_done = 2 },
        .steps, .software => .{},
    };
}

/// The timed calls of one route, in cycles or microseconds.
pub const Figure = struct {
    samples: u32 = 0,
    min: u64 = std.math.maxInt(u64),
    max: u64 = 0,
    sum: u64 = 0,

    pub fn add(self: *Figure, value: u64) void {
        self.samples += 1;
        self.min = @min(self.min, value);
        self.max = @max(self.max, value);
        self.sum += value;
    }

    pub fn mean(self: Figure) u64 {
        return if (self.samples == 0) 0 else self.sum / self.samples;
    }
};

/// The whole route is faster when its largest timed call is below the smallest of the route it is
/// compared with. A figure with no samples decides nothing.
pub fn faster(whole: Figure, other: Figure) bool {
    return whole.samples != 0 and other.samples != 0 and whole.max < other.min;
}

/// The recorded cost from the largest hold measured, in whole microseconds of the system timer,
/// plus one for the reads on either side falling on different microseconds. The KAT passes the
/// larger of the largest `run` interval and the largest verification whose accelerator call
/// faulted and was recomputed in software, which encloses that request's hold with its retry.
pub fn cost_us(max_interval_us: u64) u32 {
    return std.math.cast(u32, max_interval_us + 1) orelse std.math.maxInt(u32);
}

/// Thousandths of `numerator / denominator`, for the slowdown lines: a mean of software over a
/// mean of the accelerator.
pub fn ratio_milli(numerator: u64, denominator: u64) u64 {
    return if (denominator == 0) 0 else (numerator * 1000 + denominator / 2) / denominator;
}

pub const Judgement = enum { fault, call_error, sample, retake, reseed_again };

/// A fault fails the call before any retake is considered; a call that an entropy reseed fell in
/// is taken once more.
pub fn judge_call(rc: c_int, faulted: bool, reseeded: bool, retaken: bool) Judgement {
    if (faulted) return .fault;
    if (rc != 0) return .call_error;
    if (!reseeded) return .sample;
    return if (retaken) .reseed_again else .retake;
}

/// A big-endian scalar in [1, n), by rejection, from `random`.
pub fn scalar(random: std.Random) [32]u8 {
    while (true) {
        var bytes: [32]u8 = undefined;
        random.bytes(&bytes);
        const value = std.mem.readInt(u256, &bytes, .big);
        if (value != 0 and value < P256.scalar.field_order) return bytes;
    }
}

const testing = std.testing;

test "the step setting makes no whole request" {
    for (std.enums.values(Case)) |case| for (std.enums.values(MainWay)) |way|
        try testing.expectEqual(Counts{}, expected(case, .steps, way));
}

test "the whole setting completes public requests and declines every secret one, on every revision" {
    for (std.enums.values(Case)) |case| {
        const want = expected(case, .whole, .completes);
        try testing.expectEqual(0, want.secret_done);
        try testing.expectEqual(want.public_requests, want.public_done);
        try testing.expectEqual(want, expected(case, .whole, .declines));
    }
    try testing.expectEqual(Counts{ .secret_requests = 2 }, expected(.ecc_cdh_cavp, .whole, .completes));
    try testing.expectEqual(Counts{ .secret_requests = 2, .public_requests = 2, .public_done = 2 }, expected(.ecdsa_rfc6979, .whole, .completes));
}

test "main's way completes every request where the call computes" {
    for (std.enums.values(Case)) |case| {
        const want = expected(case, .main_way, .completes);
        try testing.expectEqual(want.secret_requests, want.secret_done);
        try testing.expectEqual(want.public_requests, want.public_done);
    }
    try testing.expectEqual(Counts{}, expected(.invalid_key, .main_way, .completes));
    try testing.expectEqual(
        Counts{ .secret_requests = 2, .secret_done = 2, .public_requests = 2, .public_done = 2 },
        expected(.ecdsa_rfc6979, .main_way, .completes),
    );
}

test "main's way completes nothing where the call declines" {
    for (std.enums.values(Case)) |case| {
        const completes = expected(case, .main_way, .completes);
        const declines = expected(case, .main_way, .declines);
        try testing.expectEqual(0, declines.secret_done);
        try testing.expectEqual(0, declines.public_done);
        try testing.expectEqual(completes.secret_requests, declines.secret_requests);
        try testing.expectEqual(completes.public_requests, declines.public_requests);
    }
    try testing.expectEqual(Counts{ .secret_requests = 2, .public_requests = 2 }, expected(.ecdsa_rfc6979, .main_way, .declines));
    try testing.expectEqual(0, main_done(1, .declines));
    try testing.expectEqual(1, main_done(1, .completes));
}

test "only an H2 before revision 1.2 declines main's call" {
    try testing.expectEqual(.declines, main_way(true, 0));
    try testing.expectEqual(.declines, main_way(true, 1));
    try testing.expectEqual(.declines, main_way(true, 100));
    try testing.expectEqual(.declines, main_way(true, 101));
    try testing.expectEqual(.completes, main_way(true, 102));
    try testing.expectEqual(.completes, main_way(true, 103));
    try testing.expectEqual(.completes, main_way(true, 200));
    try testing.expectEqual(.completes, main_way(false, 0));
    try testing.expectEqual(.completes, main_way(false, 2));
}

test "the software way of the slowdown makes nothing, on every revision" {
    for (std.enums.values(Operation)) |operation| for (std.enums.values(MainWay)) |way|
        try testing.expectEqual(SlowdownCounts{}, slowdown_expected(operation, false, way));
}

test "main's way of the slowdown where the call computes" {
    try testing.expectEqual(SlowdownCounts{ .secret_requests = 1, .secret_done = 1 }, slowdown_expected(.keygen, true, .completes));
    try testing.expectEqual(SlowdownCounts{ .secret_requests = 1, .secret_done = 1 }, slowdown_expected(.peer_mul, true, .completes));
    try testing.expectEqual(SlowdownCounts{ .secret_requests = 1, .secret_done = 1 }, slowdown_expected(.sign, true, .completes));
    try testing.expectEqual(SlowdownCounts{ .terms = 2 }, slowdown_expected(.zkp_muladd, true, .completes));
    try testing.expectEqual(SlowdownCounts{ .terms = 1 }, slowdown_expected(.peer_mul_alt, true, .completes));
}

test "main's way of the slowdown where the call declines" {
    try testing.expectEqual(SlowdownCounts{ .secret_requests = 1 }, slowdown_expected(.keygen, true, .declines));
    try testing.expectEqual(SlowdownCounts{ .secret_requests = 1 }, slowdown_expected(.peer_mul, true, .declines));
    try testing.expectEqual(SlowdownCounts{ .secret_requests = 1 }, slowdown_expected(.sign, true, .declines));
    // The first term declines and the second is never attempted.
    try testing.expectEqual(SlowdownCounts{ .terms = 1 }, slowdown_expected(.zkp_muladd, true, .declines));
    try testing.expectEqual(SlowdownCounts{ .terms = 1 }, slowdown_expected(.peer_mul_alt, true, .declines));
}

test "only the whole route enters run in the qualification" {
    try testing.expectEqual(Counts{ .public_requests = 2, .public_done = 2 }, route_counts(.whole));
    try testing.expectEqual(Counts{}, route_counts(.steps));
    try testing.expectEqual(Counts{}, route_counts(.software));
}

test "counts subtract across a wrap" {
    const before: Counts = .{ .secret_requests = std.math.maxInt(u32), .public_done = 3 };
    const after: Counts = .{ .secret_requests = 1, .public_done = 5 };
    try testing.expectEqual(Counts{ .secret_requests = 2, .public_done = 2 }, after.since(before));
}

test "faster needs samples on both sides and a strict gap" {
    var whole: Figure = .{};
    var other: Figure = .{};
    try testing.expect(!faster(whole, other));
    whole.add(100);
    whole.add(120);
    try testing.expect(!faster(whole, other));
    other.add(120);
    try testing.expect(!faster(whole, other));
    other.add(121);
    try testing.expect(!faster(whole, other));
    var gap: Figure = .{};
    gap.add(121);
    gap.add(400);
    try testing.expect(faster(whole, gap));
    try testing.expectEqual(110, whole.mean());
}

test "the cost rounds the interval up and saturates" {
    try testing.expectEqual(1, cost_us(0));
    try testing.expectEqual(20_001, cost_us(20_000));
    try testing.expectEqual(std.math.maxInt(u32), cost_us(std.math.maxInt(u64) - 1));
}

test "ratio in thousandths rounds to nearest" {
    try testing.expectEqual(2000, ratio_milli(200, 100));
    try testing.expectEqual(1333, ratio_milli(4, 3));
    try testing.expectEqual(0, ratio_milli(5, 0));
}

test "a fault fails before the reseed rule" {
    try testing.expectEqual(.fault, judge_call(0, true, true, false));
    try testing.expectEqual(.call_error, judge_call(-1, false, true, false));
    try testing.expectEqual(.sample, judge_call(0, false, false, false));
    try testing.expectEqual(.retake, judge_call(0, false, true, false));
    try testing.expectEqual(.reseed_again, judge_call(0, false, true, true));
}

test "drawn scalars are in range" {
    var prng = std.Random.DefaultPrng.init(1);
    for (0..256) |_| {
        const value = std.mem.readInt(u256, &scalar(prng.random()), .big);
        try testing.expect(value != 0 and value < P256.scalar.field_order);
    }
}
