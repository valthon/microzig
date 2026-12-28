//! The ECC KAT image's run (docs/design/esp-openthread.md §9), after the node's `init` and inside
//! its scope, with no operator input:
//! 1. the adapter's answers on the accelerator;
//! 2. known answers through Mbed TLS's entry points at each setting of `ecc_kat_rules.Setting`,
//!    with the whole-multiplication requests each must make;
//! 3. the `public` qualification: verifications on the whole route, the software route of the
//!    dispatcher and the reference copy, each call counted and then timed on the same inputs;
//!    then the whole route's retry path, a verification whose last accelerator call reports a
//!    fault so that software recomputes it, timed as one hold; and the `public_max_us` a record
//!    entry would carry;
//! 4. the slowdown of the secret operations OpenThread makes: Mbed TLS software, as this image
//!    runs them, against the accelerator, as main's hook ran them.
//! 5. the SHA-256 checks of `sha_kat.zig`, on the SHA accelerator through Mbed TLS.
//! Every line goes through `print`; the image repeats the report after the `DONE` line.
const std = @import("std");
const builtin = @import("builtin");
const microzig = @import("microzig");
const ot = @import("openthread");
const rules = @import("ecc_kat_rules.zig");
const sha_kat = @import("sha_kat.zig");
const adapter = @import("ecc_provider.zig");
const cycles = @import("cycle_counter.zig");
const root = @import("root");
const c = ot.c;
const provider = ot.crypto_provider;
const hal = microzig.hal;
const ecc = hal.ecc;

extern fn otPlatCryptoRandomGet(buffer: [*c]u8, size: u16) c_int;
extern fn microzig_sw_ecp_mul([*c]c.mbedtls_ecp_group, [*c]c.mbedtls_ecp_point, [*c]const c.mbedtls_mpi, [*c]const c.mbedtls_ecp_point, ?*const c.mbedtls_f_rng_t, ?*anyopaque) c_int;
extern fn microzig_sw_ecp_muladd([*c]c.mbedtls_ecp_group, [*c]c.mbedtls_ecp_point, [*c]const c.mbedtls_mpi, [*c]const c.mbedtls_ecp_point, [*c]const c.mbedtls_mpi, [*c]const c.mbedtls_ecp_point) c_int;
extern fn microzig_ref_ecdsa_sign_det_ext([*c]c.mbedtls_ecp_group, [*c]c.mbedtls_mpi, [*c]c.mbedtls_mpi, [*c]const c.mbedtls_mpi, [*c]const u8, usize, c.mbedtls_md_type_t, ?*const c.mbedtls_f_rng_t, ?*anyopaque) c_int;
extern fn microzig_ref_ecdsa_verify([*c]c.mbedtls_ecp_group, [*c]const u8, usize, [*c]const c.mbedtls_ecp_point, [*c]const c.mbedtls_mpi, [*c]const c.mbedtls_mpi) c_int;

/// Rounds of the qualification, each with new inputs.
const qualification_rounds = 16;
/// Samples per operation and way of the slowdown measurement.
const slowdown_samples = 8;

/// The handshake's own DRBG, as every OpenThread consumer draws.
pub fn stack_rng(_: ?*anyopaque, buffer: [*c]u8, len: usize) callconv(.c) c_int {
    return otPlatCryptoRandomGet(buffer, @intCast(len));
}

fn now_us() u64 {
    return hal.time.get_time_since_boot().to_us();
}

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    return comptime bytes: {
        var result: [text.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&result, text) catch unreachable;
        break :bytes result;
    };
}

// ---- The wrapper `run` enters while the KAT holds it ----

const Way = enum { deployed, main };
var way: Way = .deployed;
/// Whether main's call computes on this chip, which decides what the `main_way` setting and the
/// slowdown's accelerator side complete. Set at the start of `run`.
var main_way: rules.MainWay = .completes;
var counts: rules.Counts = .{};
var faults: u32 = 0;
/// The largest `public` `run` interval since the qualification last cleared it, in microseconds.
var public_run_max_us: u64 = 0;
/// The retry pass's wrapper reports a fault for the public request of this index within a call,
/// after the accelerator computed it, so that the dispatcher recomputes the request in software.
var fail_public_index: u32 = 0;
var public_index: u32 = 0;
/// Faults the KAT reported on purpose, which the provider's fault and retry counts must equal.
var injected: u32 = 0;

fn counted_run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, _: provider.Rng) ?provider.Failure {
    switch (secrecy) {
        .secret => counts.secret_requests += 1,
        .public => counts.public_requests += 1,
    }
    const start = now_us();
    const failure = switch (way) {
        .deployed => adapter.deployed_run(out, scalar, point, secrecy, adapter.no_rng),
        .main => main_run(out, scalar, point, secrecy),
    };
    const elapsed = now_us() - start;
    if (failure) |f| {
        if (f == .hardware_fault) faults += 1;
        return failure;
    }
    switch (secrecy) {
        .secret => counts.secret_done += 1,
        .public => {
            counts.public_done += 1;
            public_run_max_us = @max(public_run_max_us, elapsed);
        },
    }
    return null;
}

/// Main's hook: every request, either mode, on the constant-latency multiplication; every error
/// left to software.
fn main_run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, _: provider.Secrecy) ?provider.Failure {
    var product = ecc.multiply_constant_latency(.p256, scalar.*, .{ .x = point.x, .y = point.y }) catch |err| return switch (err) {
        error.UnsupportedRevision, error.Busy => .unavailable,
        error.Timeout, error.InvalidPoint => .hardware_fault,
        error.InvalidScalar => .invalid_input,
    };
    // A `secret` request's product, such as an ECDH shared secret.
    defer std.crypto.secureZero(u8, std.mem.asBytes(&product));
    out.* = .{ .x = product.x, .y = product.y };
    return null;
}

/// The timed passes of main's way: the same multiplication with nothing counted around it.
fn main_timed(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, _: provider.Rng) ?provider.Failure {
    return main_run(out, scalar, point, secrecy);
}

/// The retry pass's wrapper: the deployed path on the accelerator, then a fault in place of the
/// product of the chosen public request.
fn faulting_run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, _: provider.Rng) ?provider.Failure {
    const failure = adapter.deployed_run(out, scalar, point, secrecy, adapter.no_rng);
    if (secrecy == .secret) return failure;
    defer public_index += 1;
    if (failure != null or public_index != fail_public_index) return failure;
    injected += 1;
    return .hardware_fault;
}

fn hold(setting_way: Way) void {
    way = setting_way;
    adapter.kat_run = counted_run;
}

// ---- Main's ecp_alt.c, for the operations it routed without the dispatcher ----

/// main's `multiply` (modules/openthread/src/ecp_alt.c at the base of this branch).
fn main_multiply(result: *c.mbedtls_ecp_point, scalar: *const c.mbedtls_mpi, point: *const c.mbedtls_ecp_point) c_int {
    var k: [32]u8 = undefined;
    var x: [32]u8 = undefined;
    var y: [32]u8 = undefined;
    // The scalar, and a point that may derive from a shared secret, as EC-JPAKE's last one does.
    defer for ([_]*[32]u8{ &k, &x, &y }) |bytes| std.crypto.secureZero(u8, bytes);
    if (c.mbedtls_mpi_cmp_int(scalar, 0) <= 0 or c.mbedtls_mpi_cmp_int(&point.Z, 1) != 0 or
        c.mbedtls_mpi_cmp_int(&point.X, 0) < 0 or c.mbedtls_mpi_cmp_int(&point.Y, 0) < 0 or
        c.mbedtls_mpi_write_binary(&point.X, &x, x.len) != 0 or
        c.mbedtls_mpi_write_binary(&point.Y, &y, y.len) != 0 or
        c.mbedtls_mpi_write_binary(scalar, &k, k.len) != 0)
        return c.MBEDTLS_ERR_ECP_BAD_INPUT_DATA;
    main_terms += 1;
    var product = ecc.multiply_constant_latency(.p256, k, .{ .x = x, .y = y }) catch return -1; // main's hook answered any nonzero status
    defer std.crypto.secureZero(u8, std.mem.asBytes(&product));
    var rc = c.mbedtls_mpi_read_binary(&result.X, &product.x, product.x.len);
    if (rc == 0) rc = c.mbedtls_mpi_read_binary(&result.Y, &product.y, product.y.len);
    if (rc == 0) rc = c.mbedtls_mpi_lset(&result.Z, 1);
    return rc;
}

/// Accelerator multiplications main's replica made, done or not.
var main_terms: u32 = 0;

/// main's `mbedtls_ecp_mul_restartable` with no restart context.
fn main_mul(group: *c.mbedtls_ecp_group, r: *c.mbedtls_ecp_point, m: *const c.mbedtls_mpi, p: *const c.mbedtls_ecp_point) c_int {
    var temp: c.mbedtls_ecp_point = undefined;
    c.mbedtls_ecp_point_init(&temp);
    defer c.mbedtls_ecp_point_free(&temp);
    if (main_multiply(&temp, m, p) == 0) {
        const old = r.*;
        r.* = temp;
        temp = old;
        return 0;
    }
    return microzig_sw_ecp_mul(group, r, m, p, stack_rng, null);
}

/// main's `multiply_term`: a term by 0, 1 or -1 stays as it is.
fn main_term(product: *c.mbedtls_ecp_point, one: *const c.mbedtls_mpi, scalar: *[*c]const c.mbedtls_mpi, point: *[*c]const c.mbedtls_ecp_point) c_int {
    if (c.mbedtls_mpi_cmp_int(scalar.*, -1) >= 0 and c.mbedtls_mpi_cmp_int(scalar.*, 1) <= 0) return 0;
    const rc = main_multiply(product, scalar.*, point.*);
    if (rc != 0) return rc;
    scalar.* = one;
    point.* = product;
    return 0;
}

/// main's `mbedtls_ecp_muladd_restartable` with no restart context.
fn main_muladd(group: *c.mbedtls_ecp_group, r: *c.mbedtls_ecp_point, m: *const c.mbedtls_mpi, p: *const c.mbedtls_ecp_point, n: *const c.mbedtls_mpi, q: *const c.mbedtls_ecp_point) c_int {
    var mp: c.mbedtls_ecp_point = undefined;
    var nq: c.mbedtls_ecp_point = undefined;
    var sum: c.mbedtls_ecp_point = undefined;
    var one: c.mbedtls_mpi = undefined;
    c.mbedtls_ecp_point_init(&mp);
    defer c.mbedtls_ecp_point_free(&mp);
    c.mbedtls_ecp_point_init(&nq);
    defer c.mbedtls_ecp_point_free(&nq);
    c.mbedtls_ecp_point_init(&sum);
    defer c.mbedtls_ecp_point_free(&sum);
    c.mbedtls_mpi_init(&one);
    defer c.mbedtls_mpi_free(&one);
    var mk: [*c]const c.mbedtls_mpi = m;
    var nk: [*c]const c.mbedtls_mpi = n;
    var mpoint: [*c]const c.mbedtls_ecp_point = p;
    var npoint: [*c]const c.mbedtls_ecp_point = q;
    var rc = c.mbedtls_mpi_lset(&one, 1);
    if (rc == 0) rc = main_term(&mp, &one, &mk, &mpoint);
    if (rc == 0) rc = main_term(&nq, &one, &nk, &npoint);
    if (rc == 0) rc = microzig_sw_ecp_muladd(group, &sum, mk, mpoint, nk, npoint);
    if (rc == 0) {
        const old = r.*;
        r.* = sum;
        sum = old;
        return 0;
    }
    return microzig_sw_ecp_muladd(group, r, m, p, n, q);
}

// ---- Checks ----

fn Report(comptime print: anytype) type {
    return struct {
        var passed: u32 = 0;
        var failed: u32 = 0;

        pub fn check(name: []const u8, ok: bool) void {
            if (ok) passed += 1 else failed += 1;
            print("SELFTEST ecc_kat {s} {s}\r\n", .{ name, if (ok) "PASS" else "FAIL" });
        }

        fn rc_is(what: []const u8, actual: c_int, want: c_int) bool {
            if (actual == want) return true;
            print("ESPECC {s} returned {d}, expected {d}\r\n", .{ what, actual, want });
            return false;
        }

        fn mpi_is(what: []const u8, value: *const c.mbedtls_mpi, want: *const [32]u8) bool {
            var bytes: [32]u8 = undefined;
            defer std.crypto.secureZero(u8, &bytes);
            if (c.mbedtls_mpi_write_binary(value, &bytes, bytes.len) == 0 and std.mem.eql(u8, &bytes, want)) return true;
            print("ESPECC {s} differs from the vector\r\n", .{what});
            return false;
        }
    };
}

const cdh_secret = hex("7d7dc5f71eb29ddaf80d6214632eeae03d9058af1fb6d22ed80badb62bc1a534");
pub const cdh_qx = hex("700c48f77f56584c5cc632ca65640db91b6bacce3a4df6b42ce7cc838833d287");
pub const cdh_qy = hex("db71e509e3fd9b060ddb20ba5c51dcc5948d46fbf640dfe0441782cab85fa4ac");
const cdh_shared = hex("46fc62106420ff012e54a434fbdd2d25ccc5852060561e68040dd7778997bd7b");
const cdh_px = hex("ead218590119e8876b29146ff89ca61770c4edbbf97d38ce385ed281d8a6b230");
const cdh_py = hex("28af61281fd35e2fa7002523acc85a429cb06ee6648325389f59edfce1405141");
const cdh_peer = [1]u8{4} ++ cdh_qx ++ cdh_qy;

/// The adapter on the accelerator, without the dispatcher's checks in front of it.
fn failed_with(failure: ?provider.Failure, comptime tag: std.meta.Tag(provider.Failure)) bool {
    const f = failure orelse return false;
    return std.meta.activeTag(f) == tag;
}

fn adapter_checks(comptime R: type) void {
    var out: provider.Affine = .{ .x = @splat(0), .y = @splat(0) };
    // The CDH shared secret.
    defer std.crypto.secureZero(u8, std.mem.asBytes(&out));
    const peer: provider.Affine = .{ .x = cdh_qx, .y = cdh_qy };
    R.check("adapter_secret_declined", failed_with(adapter.deployed_run(&out, &cdh_secret, &peer, .secret, adapter.no_rng), .unavailable));
    const done = adapter.deployed_run(&out, &cdh_secret, &peer, .public, adapter.no_rng);
    R.check("adapter_public_cdh", done == null and std.mem.eql(u8, &out.x, &cdh_shared));
    const zero: provider.Scalar = @splat(0);
    R.check("adapter_scalar_zero_invalid_input", failed_with(adapter.deployed_run(&out, &zero, &peer, .public, adapter.no_rng), .invalid_input));
    var off_curve = peer;
    off_curve.y[31] ^= 1;
    R.check("adapter_off_curve_hardware_fault", failed_with(adapter.deployed_run(&out, &cdh_secret, &off_curve, .public, adapter.no_rng), .hardware_fault));
}

fn ecc_cdh(comptime R: type, group: *c.mbedtls_ecp_group) bool {
    var d: c.mbedtls_mpi = undefined;
    var p: c.mbedtls_ecp_point = undefined;
    var q: c.mbedtls_ecp_point = undefined;
    c.mbedtls_mpi_init(&d);
    defer c.mbedtls_mpi_free(&d);
    c.mbedtls_ecp_point_init(&p);
    defer c.mbedtls_ecp_point_free(&p);
    c.mbedtls_ecp_point_init(&q);
    defer c.mbedtls_ecp_point_free(&q);
    return R.rc_is("CDH scalar import", c.mbedtls_mpi_read_binary(&d, &cdh_secret, cdh_secret.len), 0) and
        R.rc_is("CDH peer import", c.mbedtls_ecp_point_read_binary(group, &q, &cdh_peer, cdh_peer.len), 0) and
        R.rc_is("CDH base multiplication", c.mbedtls_ecp_mul(group, &p, &d, &group.G, stack_rng, null), 0) and
        R.mpi_is("CDH public X", &p.X, &cdh_px) and R.mpi_is("CDH public Y", &p.Y, &cdh_py) and
        R.rc_is("CDH shared multiplication", c.mbedtls_ecp_mul(group, &p, &d, &q, stack_rng, null), 0) and
        R.mpi_is("CDH shared X", &p.X, &cdh_shared);
}

fn ecdsa_rfc6979(comptime R: type, group: *c.mbedtls_ecp_group) bool {
    // RFC 6979 A.2.5, SHA-256, message "sample".
    const secret = hex("c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721");
    const want_r = hex("efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716");
    const want_s = hex("f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8");
    var d: c.mbedtls_mpi = undefined;
    var r: c.mbedtls_mpi = undefined;
    var s: c.mbedtls_mpi = undefined;
    var q: c.mbedtls_ecp_point = undefined;
    var digest: [32]u8 = undefined;
    c.mbedtls_mpi_init(&d);
    defer c.mbedtls_mpi_free(&d);
    c.mbedtls_mpi_init(&r);
    defer c.mbedtls_mpi_free(&r);
    c.mbedtls_mpi_init(&s);
    defer c.mbedtls_mpi_free(&s);
    c.mbedtls_ecp_point_init(&q);
    defer c.mbedtls_ecp_point_free(&q);
    return R.rc_is("RFC 6979 message hash", c.mbedtls_sha256("sample", 6, &digest, 0), 0) and
        R.rc_is("RFC 6979 scalar import", c.mbedtls_mpi_read_binary(&d, &secret, secret.len), 0) and
        R.rc_is("RFC 6979 sign", c.mbedtls_ecdsa_sign_det_ext(group, &r, &s, &d, &digest, digest.len, c.MBEDTLS_MD_SHA256, stack_rng, null), 0) and
        R.mpi_is("RFC 6979 r", &r, &want_r) and R.mpi_is("RFC 6979 s", &s, &want_s) and
        R.rc_is("RFC 6979 public multiplication", c.mbedtls_ecp_mul(group, &q, &d, &group.G, stack_rng, null), 0) and
        R.rc_is("RFC 6979 verify", c.mbedtls_ecdsa_verify(group, &digest, digest.len, &q, &r, &s), 0);
}

// NIST CAVP 186-3 SigVer.rsp [P-256,SHA-256], first passing case.
const sigver_msg = hex("e1130af6a38ccb412a9c8d13e15dbfc9e69a16385af3c3f1e5da954fd5e7c45fd75e2b8c36699228e92840c0562fbf3772f07e17f1add56588dd45f7450e1217ad239922dd9c32695dc71ff2424ca0dec1321aa47064a044b7fe3c2b97d03ce470a592304c5ef21eed9f93da56bb232d1eeb0035f9bf0dfafdcc4606272b20a3");
const sigver_q = hex("04e424dc61d4bb3cb7ef4344a7f8957a0c5134e16f7a67c074f82e6e12f49abf3c970eed7aa2bc48651545949de1dddaf0127e5965ac85d1243d6f60e7dfaee927");
const sigver_r = hex("bf96b99aa49c705c910be33142017c642ff540c76349b9dab72f981fd9347f4f");
const sigver_s = hex("17c55095819089c2e03b9cd415abdf12444e323075d98f31920b9e0f57ec871c");

const Signature = struct {
    key: c.mbedtls_ecp_point,
    r: c.mbedtls_mpi,
    s: c.mbedtls_mpi,
    digest: [32]u8,

    fn init(self: *Signature) void {
        c.mbedtls_ecp_point_init(&self.key);
        c.mbedtls_mpi_init(&self.r);
        c.mbedtls_mpi_init(&self.s);
    }

    fn free(self: *Signature) void {
        c.mbedtls_ecp_point_free(&self.key);
        c.mbedtls_mpi_free(&self.r);
        c.mbedtls_mpi_free(&self.s);
    }

    fn load_sigver(self: *Signature, group: *c.mbedtls_ecp_group) c_int {
        var rc = c.mbedtls_sha256(&sigver_msg, sigver_msg.len, &self.digest, 0);
        if (rc == 0) rc = c.mbedtls_ecp_point_read_binary(group, &self.key, &sigver_q, sigver_q.len);
        if (rc == 0) rc = c.mbedtls_mpi_read_binary(&self.r, &sigver_r, sigver_r.len);
        if (rc == 0) rc = c.mbedtls_mpi_read_binary(&self.s, &sigver_s, sigver_s.len);
        return rc;
    }
};

fn sigver_cavp(comptime R: type, group: *c.mbedtls_ecp_group) bool {
    var sig: Signature = undefined;
    sig.init();
    defer sig.free();
    if (!R.rc_is("SigVer inputs", sig.load_sigver(group), 0) or
        !R.rc_is("SigVer valid digest", c.mbedtls_ecdsa_verify(group, &sig.digest, sig.digest.len, &sig.key, &sig.r, &sig.s), 0)) return false;
    sig.digest[0] ^= 1;
    return R.rc_is("SigVer altered digest", c.mbedtls_ecdsa_verify(group, &sig.digest, sig.digest.len, &sig.key, &sig.r, &sig.s), c.MBEDTLS_ERR_ECP_VERIFY_FAILED);
}

/// A public key whose Y is changed is off the curve: the verification refuses it before any
/// multiplication is dispatched.
fn invalid_key(comptime R: type, group: *c.mbedtls_ecp_group) bool {
    var sig: Signature = undefined;
    sig.init();
    defer sig.free();
    if (!R.rc_is("invalid key inputs", sig.load_sigver(group), 0) or
        !R.rc_is("invalid key Y change", c.mbedtls_mpi_add_int(&sig.key.Y, &sig.key.Y, 1), 0)) return false;
    // Mbed TLS's own key check and the dispatcher's both answer a key error.
    return R.rc_is("invalid key verification", c.mbedtls_ecdsa_verify(group, &sig.digest, sig.digest.len, &sig.key, &sig.r, &sig.s), c.MBEDTLS_ERR_ECP_INVALID_KEY);
}

fn known_answers(comptime R: type, comptime print: anytype, group: *c.mbedtls_ecp_group) void {
    inline for (comptime std.enums.values(rules.Setting)) |setting| {
        ot.set_ecp_route(if (setting == .steps) .steps else .whole);
        defer ot.set_ecp_route(.whole);
        hold(if (setting == .main_way) .main else .deployed);
        print("ESPECC setting {s}\r\n", .{@tagName(setting)});
        inline for (comptime std.enums.values(rules.Case)) |case| {
            const before = counts;
            const faults_before = faults;
            const provider_before = provider.counts(.p256).faults;
            const ok = switch (case) {
                .ecc_cdh_cavp => ecc_cdh(R, group),
                .ecdsa_rfc6979 => ecdsa_rfc6979(R, group),
                .sigver_cavp => sigver_cavp(R, group),
                .invalid_key => invalid_key(R, group),
            };
            const made = counts.since(before);
            const want = rules.expected(case, setting, main_way);
            const counts_ok = std.meta.eql(made, want);
            const fault_free = faults == faults_before and provider.counts(.p256).faults == provider_before;
            if (!counts_ok) print("ESPECC {s} {s} requests secret={d}/{d} public={d}/{d}, expected {d}/{d} {d}/{d}\r\n", .{
                @tagName(case),   @tagName(setting),
                made.secret_done, made.secret_requests,
                made.public_done, made.public_requests,
                want.secret_done, want.secret_requests,
                want.public_done, want.public_requests,
            });
            if (!fault_free) print("ESPECC {s} {s} faulted\r\n", .{ @tagName(case), @tagName(setting) });
            R.check(@tagName(case) ++ " " ++ @tagName(setting), ok and counts_ok and fault_free);
        }
        R.check("mbedtls_ecp_self_test " ++ @tagName(setting), R.rc_is("Mbed TLS ECP self-test", c.mbedtls_ecp_self_test(0), 0));
        R.check("mbedtls_ecjpake_self_test " ++ @tagName(setting), R.rc_is("Mbed TLS EC-JPAKE self-test", c.mbedtls_ecjpake_self_test(0), 0));
    }
}

// ---- Timed calls ----

const Sample = struct { cycles: u64, us: u64 };

/// Calls `call` with nothing else between the two pairs of counter reads, and takes it again
/// once when an entropy reseed fell in it. Null on a fault or an error.
fn timed(comptime print: anytype, name: []const u8, comptime function: anytype, args: anytype) ?Sample {
    var retaken = false;
    while (true) {
        const entropy_before = root.entropy_calls;
        const faults_before = provider.counts(.p256).faults;
        const start_us = now_us();
        const start = cycles.read();
        const rc = @call(.auto, function, args);
        const elapsed = cycles.read() -% start;
        const elapsed_us = now_us() - start_us;
        const faulted = provider.counts(.p256).faults != faults_before;
        switch (rules.judge_call(rc, faulted, root.entropy_calls != entropy_before, retaken)) {
            .sample => return .{ .cycles = elapsed, .us = elapsed_us },
            .retake => {
                retaken = true;
                reseeds += 1;
            },
            .fault, .call_error, .reseed_again => {
                print("ESPECC {s}: rc={d} faulted={} reseeded={} retaken={}\r\n", .{ name, rc, faulted, root.entropy_calls != entropy_before, retaken });
                return null;
            },
        }
    }
}

var reseeds: u32 = 0;

fn print_figure(comptime print: anytype, label: []const u8, cyc: rules.Figure, us: rules.Figure) void {
    print("ESPECC {s} n={d} min_cycles={d} max_cycles={d} mean_cycles={d} min_us={d} max_us={d} mean_us={d}\r\n", .{
        label, cyc.samples, cyc.min, cyc.max, cyc.mean(), us.min, us.max, us.mean(),
    });
}

// ---- The public qualification ----

fn verify_on(comptime route: rules.Route, groups: Groups, sig: *const Signature) c_int {
    return switch (route) {
        .software => microzig_ref_ecdsa_verify(groups.reference, &sig.digest, sig.digest.len, &sig.key, &sig.r, &sig.s),
        .whole, .steps => c.mbedtls_ecdsa_verify(groups.hardware, &sig.digest, sig.digest.len, &sig.key, &sig.r, &sig.s),
    };
}

pub const Groups = struct { hardware: *c.mbedtls_ecp_group, reference: *c.mbedtls_ecp_group };

/// A new key d·G and deterministic signature of a random digest, on the software reference.
fn draw_signature(groups: Groups, random: std.Random, sig: *Signature) bool {
    var d: c.mbedtls_mpi = undefined;
    c.mbedtls_mpi_init(&d);
    defer c.mbedtls_mpi_free(&d);
    var scalar = rules.scalar(random);
    defer std.crypto.secureZero(u8, &scalar);
    random.bytes(&sig.digest);
    return c.mbedtls_mpi_read_binary(&d, &scalar, scalar.len) == 0 and
        microzig_sw_ecp_mul(groups.reference, &sig.key, &d, &groups.reference.G, stack_rng, null) == 0 and
        microzig_ref_ecdsa_sign_det_ext(groups.reference, &sig.r, &sig.s, &d, &sig.digest, sig.digest.len, c.MBEDTLS_MD_SHA256, stack_rng, null) == 0;
}

const routes = [_]rules.Route{ .software, .whole, .steps };

/// One whole-route verification whose second accelerator call, the last one a verification
/// makes, reports a fault: validation, both accelerator calls and the software recomputation of
/// the request, timed as the one hold they make. Taken once more when an entropy reseed fell in
/// it. Null when the call fails, the software result differs, or the provider did not count
/// exactly one fault and one retry.
fn retry_hold(comptime print: anytype, groups: Groups, sig: *const Signature) ?Sample {
    ot.set_ecp_route(.whole);
    defer adapter.kat_run = null;
    fail_public_index = 1;
    var retaken = false;
    while (true) {
        adapter.kat_run = faulting_run;
        public_index = 0;
        const entropy_before = root.entropy_calls;
        const before = provider.counts(.p256);
        const injected_before = injected;
        const start_us = now_us();
        const start = cycles.read();
        const rc = verify_on(.whole, groups, sig);
        const elapsed = cycles.read() -% start;
        const elapsed_us = now_us() - start_us;
        const after = provider.counts(.p256);
        const reseeded = root.entropy_calls != entropy_before;
        const one_retry = injected - injected_before == 1 and after.faults -% before.faults == 1 and
            after.retries -% before.retries == 1 and public_index == 2;
        if (rc != 0 or !one_retry) {
            print("ESPECC qualify whole_retry: rc={d} requests={d} injected={d} faults={d} retries={d}\r\n", .{
                rc, public_index, injected - injected_before, after.faults -% before.faults, after.retries -% before.retries,
            });
            return null;
        }
        if (!reseeded) return .{ .cycles = elapsed, .us = elapsed_us };
        if (retaken) {
            print("ESPECC qualify whole_retry: reseeded twice\r\n", .{});
            return null;
        }
        retaken = true;
        reseeds += 1;
    }
}

fn qualification(comptime print: anytype, groups: Groups) bool {
    var cycle_figures: [routes.len]rules.Figure = @splat(.{});
    var us_figures: [routes.len]rules.Figure = @splat(.{});
    var retry_cycles: rules.Figure = .{};
    var retry_us: rules.Figure = .{};
    var prng = std.Random.DefaultPrng.init(0xecc0);
    var sig: Signature = undefined;
    sig.init();
    defer sig.free();
    public_run_max_us = 0;
    for (0..qualification_rounds) |round| {
        ot.set_ecp_route(.whole);
        hold(.deployed);
        if (!draw_signature(groups, prng.random(), &sig)) {
            print("ESPECC qualify round {d}: inputs failed\r\n", .{round});
            return false;
        }
        inline for (routes, 0..) |route, index| {
            ot.set_ecp_route(if (route == .steps) .steps else .whole);
            defer ot.set_ecp_route(.whole);
            // Counted: the valid signature and the same with one digest bit changed.
            hold(.deployed);
            const before = counts;
            const faults_before = provider.counts(.p256).faults;
            const valid_rc = verify_on(route, groups, &sig);
            const valid_counts = counts.since(before);
            sig.digest[0] ^= 1;
            const altered_before = counts;
            const altered_rc = verify_on(route, groups, &sig);
            const altered_counts = counts.since(altered_before);
            sig.digest[0] ^= 1;
            const want = rules.route_counts(route);
            if (valid_rc != 0 or altered_rc != c.MBEDTLS_ERR_ECP_VERIFY_FAILED or
                !std.meta.eql(valid_counts, want) or !std.meta.eql(altered_counts, want) or
                provider.counts(.p256).faults != faults_before)
            {
                print("ESPECC qualify {s} round {d}: valid rc={d} altered rc={d} public={d}/{d} and {d}/{d}, expected {d}/{d}\r\n", .{
                    @tagName(route),          round,                        valid_rc,                   altered_rc,
                    valid_counts.public_done, valid_counts.public_requests, altered_counts.public_done, altered_counts.public_requests,
                    want.public_done,         want.public_requests,
                });
                return false;
            }
            // Timed: the deployed adapter, nothing counted around it.
            adapter.kat_run = null;
            const sample = timed(print, "qualify " ++ @tagName(route) ++ " timed", verify_on, .{ route, groups, &sig }) orelse return false;
            cycle_figures[index].add(sample.cycles);
            us_figures[index].add(sample.us);
        }
        const retried = retry_hold(print, groups, &sig) orelse return false;
        retry_cycles.add(retried.cycles);
        retry_us.add(retried.us);
    }
    inline for (routes, 0..) |route, index| print_figure(print, "qualify verify " ++ @tagName(route), cycle_figures[index], us_figures[index]);
    print_figure(print, "qualify verify whole_retry", retry_cycles, retry_us);
    var qualifies = true;
    inline for (routes, 0..) |route, index| {
        if (route != .whole) {
            const faster = rules.faster(cycle_figures[1], cycle_figures[index]);
            qualifies = qualifies and faster;
            print("ESPECC qualify public verify against {s} whole_max_cycles={d} other_min_cycles={d} faster={}\r\n", .{
                @tagName(route), cycle_figures[1].max, cycle_figures[index].min, faster,
            });
        }
    }
    print("ESPECC qualify public qualifies={} max_run_us={d} max_retry_hold_us={d} public_max_us={d} revision={d}\r\n", .{
        qualifies, public_run_max_us, retry_us.max, rules.cost_us(@max(public_run_max_us, retry_us.max)), adapter.chip_revision(),
    });
    // The secret qualification is the `openthread_ecc_qualify` images' (`ecc_feasibility.zig`).
    print("ESPECC qualify secret qualifies=false reason=qualify_image\r\n", .{});
    return true;
}

// ---- The slowdown of secret operations ----

const Operation = rules.Operation;

pub const Inputs = struct {
    d: c.mbedtls_mpi,
    m: c.mbedtls_mpi,
    peer: c.mbedtls_ecp_point,
    digest: [32]u8,

    pub fn init(self: *Inputs) void {
        c.mbedtls_mpi_init(&self.d);
        c.mbedtls_mpi_init(&self.m);
        c.mbedtls_ecp_point_init(&self.peer);
    }

    pub fn free(self: *Inputs) void {
        c.mbedtls_mpi_free(&self.d);
        c.mbedtls_mpi_free(&self.m);
        c.mbedtls_ecp_point_free(&self.peer);
    }

    pub fn draw(self: *Inputs, groups: Groups, random: std.Random) bool {
        var k: c.mbedtls_mpi = undefined;
        c.mbedtls_mpi_init(&k);
        defer c.mbedtls_mpi_free(&k);
        var bytes = rules.scalar(random);
        defer std.crypto.secureZero(u8, &bytes);
        if (c.mbedtls_mpi_read_binary(&k, &bytes, bytes.len) != 0 or
            microzig_sw_ecp_mul(groups.reference, &self.peer, &k, &groups.reference.G, stack_rng, null) != 0) return false;
        bytes = rules.scalar(random);
        if (c.mbedtls_mpi_read_binary(&self.d, &bytes, bytes.len) != 0) return false;
        bytes = rules.scalar(random);
        if (c.mbedtls_mpi_read_binary(&self.m, &bytes, bytes.len) != 0) return false;
        random.bytes(&self.digest);
        return true;
    }
};

pub const Output = struct {
    point: c.mbedtls_ecp_point,
    d: c.mbedtls_mpi,
    r: c.mbedtls_mpi,
    s: c.mbedtls_mpi,

    pub fn init(self: *Output) void {
        c.mbedtls_ecp_point_init(&self.point);
        c.mbedtls_mpi_init(&self.d);
        c.mbedtls_mpi_init(&self.r);
        c.mbedtls_mpi_init(&self.s);
    }

    pub fn free(self: *Output) void {
        c.mbedtls_ecp_point_free(&self.point);
        c.mbedtls_mpi_free(&self.d);
        c.mbedtls_mpi_free(&self.r);
        c.mbedtls_mpi_free(&self.s);
    }

    /// The bytes two ways must agree on; a key pair's are random, so only its validity counts.
    pub fn encode(self: *const Output, comptime operation: Operation, group: *const c.mbedtls_ecp_group, bytes: *[65]u8) bool {
        var len: usize = 0;
        return switch (operation) {
            .keygen => c.mbedtls_ecp_check_privkey(group, &self.d) == 0 and c.mbedtls_ecp_check_pubkey(group, &self.point) == 0,
            .peer_mul, .zkp_muladd, .peer_mul_alt => c.mbedtls_ecp_point_write_binary(group, &self.point, c.MBEDTLS_ECP_PF_UNCOMPRESSED, &len, bytes, bytes.len) == 0,
            .sign => c.mbedtls_mpi_write_binary(&self.r, bytes, 32) == 0 and c.mbedtls_mpi_write_binary(&self.s, bytes[32..].ptr, 32) == 0,
        };
    }
};

/// One call as OpenThread makes it. The software way runs at the step setting, where the mode
/// query binds nothing, exactly as in an image with an empty binding. Main's way runs at the
/// whole setting with every multiplication on the accelerator, and, for the two calls main's
/// `ecp_alt.c` routed itself, through the replica above.
pub fn entry(comptime operation: Operation, comptime main: bool, group: *c.mbedtls_ecp_group, in: *const Inputs, out: *Output) c_int {
    return switch (operation) {
        .keygen => c.mbedtls_ecp_gen_keypair(group, &out.d, &out.point, stack_rng, null),
        .peer_mul => c.mbedtls_ecp_mul(group, &out.point, &in.d, &in.peer, stack_rng, null),
        .sign => c.mbedtls_ecdsa_sign_det_ext(group, &out.r, &out.s, &in.d, &in.digest, in.digest.len, c.MBEDTLS_MD_SHA256, stack_rng, null),
        .zkp_muladd => if (main)
            main_muladd(group, &out.point, &in.d, &group.G, &in.m, &in.peer)
        else
            c.mbedtls_ecp_muladd(group, &out.point, &in.d, &group.G, &in.m, &in.peer),
        .peer_mul_alt => if (main)
            main_mul(group, &out.point, &in.d, &in.peer)
        else
            c.mbedtls_ecp_mul(group, &out.point, &in.d, &in.peer, stack_rng, null),
    };
}

fn set_way(comptime main: bool, comptime counted: bool) void {
    ot.set_ecp_route(if (main) .whole else .steps);
    if (counted) hold(if (main) .main else .deployed) else adapter.kat_run = if (main) main_timed else null;
}

fn slowdown(comptime print: anytype, groups: Groups) bool {
    defer ot.set_ecp_route(.whole);
    var prng = std.Random.DefaultPrng.init(0x510e);
    var in: Inputs = undefined;
    in.init();
    defer in.free();
    inline for (comptime std.enums.values(Operation)) |operation| {
        var figures: [2][2]rules.Figure = @splat(@splat(.{}));
        for (0..slowdown_samples) |sample| {
            ot.set_ecp_route(.whole);
            hold(.deployed);
            if (!in.draw(groups, prng.random())) {
                print("ESPECC slowdown inputs failed\r\n", .{});
                return false;
            }
            // ECDH products and signatures of the two ways.
            var encoded: [2][65]u8 = @splat(@splat(0));
            defer std.crypto.secureZero(u8, std.mem.asBytes(&encoded));
            const first: u1 = prng.random().int(u1);
            for ([_]u1{ first, first ^ 1 }) |side| {
                const ok = switch (side) {
                    0 => one_way(operation, false, print, groups, &in, &encoded[0], &figures[0]),
                    1 => one_way(operation, true, print, groups, &in, &encoded[1], &figures[1]),
                };
                if (!ok) return false;
            }
            if (operation != .keygen and !std.mem.eql(u8, &encoded[0], &encoded[1])) {
                print("ESPECC slowdown {s} sample {d}: the two ways differ\r\n", .{ @tagName(operation), sample });
                return false;
            }
        }
        print_figure(print, "slowdown " ++ @tagName(operation) ++ " software", figures[0][0], figures[0][1]);
        print_figure(print, "slowdown " ++ @tagName(operation) ++ " accelerator_main", figures[1][0], figures[1][1]);
        print("ESPECC slowdown {s} software_over_accelerator_milli={d} added_mean_us={d}\r\n", .{
            @tagName(operation),
            rules.ratio_milli(figures[0][1].mean(), figures[1][1].mean()),
            figures[0][1].mean() -| figures[1][1].mean(),
        });
    }
    return true;
}

/// A counted pass, whose requests must match, then a timed pass on the same inputs.
fn one_way(comptime operation: Operation, comptime main: bool, comptime print: anytype, groups: Groups, in: *const Inputs, encoded: *[65]u8, figures: *[2]rules.Figure) bool {
    const label = "slowdown " ++ @tagName(operation) ++ (if (main) " accelerator_main" else " software");
    var out: Output = undefined;
    out.init();
    defer out.free();
    set_way(main, true);
    const before = counts;
    const terms_before = main_terms;
    const faults_before = faults;
    const rc = entry(operation, main, groups.hardware, in, &out);
    const made = counts.since(before);
    const terms = main_terms - terms_before;
    const want = rules.slowdown_expected(operation, main, main_way);
    if (rc != 0 or made.secret_done != want.secret_done or made.secret_requests != want.secret_requests or made.public_requests != 0 or
        terms != want.terms or faults != faults_before or !out.encode(operation, groups.hardware, encoded))
    {
        print("ESPECC {s} counted: rc={d} secret={d}/{d} public={d} terms={d}, expected secret={d}/{d} terms={d}\r\n", .{
            label, rc, made.secret_done, made.secret_requests, made.public_requests, terms, want.secret_done, want.secret_requests, want.terms,
        });
        return false;
    }
    var timed_out: Output = undefined;
    timed_out.init();
    defer timed_out.free();
    set_way(main, false);
    defer set_way(main, true);
    const sample = timed(print, label ++ " timed", entry, .{ operation, main, groups.hardware, in, &timed_out }) orelse return false;
    var again: [65]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &again);
    if (!timed_out.encode(operation, groups.hardware, &again) or (operation != .keygen and !std.mem.eql(u8, &again, encoded))) {
        print("ESPECC {s}: the timed pass differs from the counted pass\r\n", .{label});
        return false;
    }
    figures[0].add(sample.cycles);
    figures[1].add(sample.us);
    return true;
}

// ---- The run ----

pub fn run(comptime print: anytype) void {
    const R = Report(print);
    R.passed = 0;
    R.failed = 0;
    reseeds = 0;
    injected = 0;
    defer print("SELFTEST ecc_kat DONE pass={d} fail={d}\r\n", .{ R.passed, R.failed });
    const revision = adapter.chip_revision();
    print("ESPECC build_key chip={s} optimize={s} revision={d} (v{d}.{d})\r\n", .{
        @tagName(hal.compatibility.chip), @tagName(builtin.mode), revision, revision / 100, revision % 100,
    });
    main_way = rules.main_way(hal.compatibility.chip == .esp32_h2, revision);
    print("ESPECC rounds={d} slowdown_samples={d} main_way={s}\r\n", .{ qualification_rounds, slowdown_samples, @tagName(main_way) });
    cycles.start();
    defer adapter.kat_run = null;
    defer ot.set_ecp_route(.whole);
    defer {
        const p256 = provider.counts(.p256);
        print("ESPECC provider P-256 faults={d} retries={d} injected={d} wrapper_faults={d} reseeded_calls_taken_again={d}\r\n", .{ p256.faults, p256.retries, injected, faults, reseeds });
        R.check("p256_faults_only_injected", p256.faults == injected and p256.retries == injected);
    }

    var group: c.mbedtls_ecp_group = undefined;
    c.mbedtls_ecp_group_init(&group);
    defer c.mbedtls_ecp_group_free(&group);
    var reference: c.mbedtls_ecp_group = undefined;
    c.mbedtls_ecp_group_init(&reference);
    defer c.mbedtls_ecp_group_free(&reference);
    if (c.mbedtls_ecp_group_load(&group, c.MBEDTLS_ECP_DP_SECP256R1) != 0 or
        c.mbedtls_ecp_group_load(&reference, c.MBEDTLS_ECP_DP_SECP256R1) != 0)
    {
        R.check("load_group", false);
        return;
    }
    const groups: Groups = .{ .hardware = &group, .reference = &reference };

    adapter_checks(R);
    known_answers(R, print, &group);
    R.check("public_qualification", qualification(print, groups));
    R.check("secret_slowdown", slowdown(print, groups));
    sha_kat.run(R, print);
}
