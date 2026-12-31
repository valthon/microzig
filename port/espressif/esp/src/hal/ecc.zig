//! ESP32-C6 TRM v1.2 §§20.3.2–20.7. Affine points only; verification is
//! curve membership, not signature verification. Thread context only.
//! One caller owns the accelerator at a time; a concurrent caller gets
//! error.Busy. Interrupts stay enabled while the hardware calculates.
//! H2 uses its own MULT_CONF layout (ESP-IDF v6.1.1 components/soc/esp32h2/register/soc/ecc_mult_reg.h)
//! and the same affine operation sequence (components/esp_hal_security/ecc_hal.c).
//! `multiply`, `verify` and `multiply_constant_latency` make no constant-time or fault
//! resistance claim. `multiply_blinded` is the secret-scalar entry
//! (docs/design/esp-ecc-blinding.md): the engine never receives the scalar.
//! `multiply_blinded_security_mode` is the same request with the H2's security mode set in both
//! calls, and `multiply_secure_only` the one-call request in that mode, the engine given the
//! scalar. `multiply_secret` is the entry every secret consumer calls: it runs the application's
//! `microzig_options.hal.ecc.secret_policy`, or the chip's default (docs/design/esp-ecc-blinding.md,
//! Secret policy).
const std = @import("std");
const microzig = @import("microzig");
const p256_ct = @import("p256_ct");
const system = @import("system.zig");
const owner = @import("ecc/owner.zig");
const policy = @import("ecc/policy.zig");
const log = @import("ecc/log.zig").scoped(.ecc);
const chip = @import("compatibility.zig").chip;
const efuse = if (chip == .esp32_h2) @import("efuse_h2.zig") else struct {};
comptime {
    if (chip != .esp32_c6 and chip != .esp32_h2) @compileError(policy.no_ecc_message);
}
const ECC = microzig.chip.peripherals.ECC;
const CPU = microzig.chip.peripherals.ECC_CPU;
const PCR = microzig.chip.peripherals.PCR;
const word_suffixes = .{ "0", "1", "2", "3", "4", "5", "6", "7" };
/// Every operand window the engine has. H2 mode 3 also writes the Jacobian result to QX, QY and
/// QZ (H2 TRM v1.2 §20.4.2.3, Table 20.3-1). The C6 TRM v1.2 lists no Q windows (Table 20.3-1
/// ends at PY), but the C6 has them at the H2's offsets: measured on XIAO ESP32-C6, bench #17,
/// mode 3 writes them and neither reset nor memory power-down clears them (`esp32_c6.zon`).
const operand_banks = .{ "K", "PX", "PY", "QX", "QY", "QZ" };
const q_banks = .{ "QX", "QY", "QZ" };
pub const Error = error{ Timeout, InvalidPoint, InvalidScalar, Busy };
pub const Curve = enum(u1) {
    p192 = 0,
    p256 = 1,
    pub fn byte_length(comptime curve: Curve) usize {
        return if (curve == .p192) 24 else 32;
    }
};

/// Canonical unsigned big-endian coordinates; the point at infinity is excluded.
pub fn Point(comptime curve: Curve) type {
    return struct { x: [curve.byte_length()]u8, y: [curve.byte_length()]u8 };
}

// NIST FIPS 186-4 Appendix D.1.2: prime fields and group orders for P-192 / P-256.
fn prime(comptime curve: Curve) [curve.byte_length()]u8 {
    var bytes: [curve.byte_length()]u8 = undefined;
    const T = @Int(.unsigned, curve.byte_length() * 8);
    std.mem.writeInt(T, &bytes, if (curve == .p192) 0xfffffffffffffffffffffffffffffffeffffffffffffffff else 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffff, .big);
    return bytes;
}
fn order(comptime curve: Curve) [curve.byte_length()]u8 {
    var bytes: [curve.byte_length()]u8 = undefined;
    const T = @Int(.unsigned, curve.byte_length() * 8);
    std.mem.writeInt(T, &bytes, if (curve == .p192) 0xffffffffffffffffffffffff99def836146bc9b1b4d22831 else 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551, .big);
    return bytes;
}
fn canonical(comptime curve: Curve, point: Point(curve)) bool {
    const p = prime(curve);
    return std.mem.order(u8, &point.x, &p) == .lt and std.mem.order(u8, &point.y, &p) == .lt;
}

/// False for noncanonical coordinates and off-curve points. Hardware faults are errors.
pub fn verify(comptime curve: Curve, point: Point(curve)) Error!bool {
    if (!canonical(curve, point)) return false;
    return calculate(curve, &point, null, false, null);
}

/// Scalar is unsigned big endian, 1 <= scalar < group order. Uses hardware
/// verify-then-multiply mode; off-curve inputs never produce a returned point.
pub fn multiply(comptime curve: Curve, scalar: [curve.byte_length()]u8, point: Point(curve)) Error!Point(curve) {
    return multiply_mode(curve, scalar, point, false);
}

// The C6 has no security mode (C6 TRM v1.2 §20.9 Register 20.5, SECURITY_MODE reserved). Keep
// its selection in one place until the decision about accelerating secret scalars is final.
const c6_allow_secret_scalars = true;

/// Uses H2's constant-latency accelerator mode on wafer revision 1.2 and later.
/// Earlier H2 revisions return error.UnsupportedRevision for software fallback.
/// C6 multiplication has variable latency.
pub fn multiply_constant_latency(comptime curve: Curve, scalar: [curve.byte_length()]u8, point: Point(curve)) (Error || error{UnsupportedRevision})!Point(curve) {
    if (chip == .esp32_h2) try require_h2_security_mode() else if (!c6_allow_secret_scalars) return error.Busy;
    return multiply_mode(curve, scalar, point, chip == .esp32_h2);
}

/// The constant-time core `multiply_blinded` runs, so that the KAT image's on-chip gates count
/// and time the very copy this driver links.
pub const blinding_core = p256_ct;
pub const BlindedError = p256_ct.Error;
/// The blinding draw's source. `fill` writes the whole buffer or fails; a failure fails the
/// request.
pub const Rng = p256_ct.Rng;

/// out = scalar·point on P-256 without giving the engine the scalar: call A multiplies `point` by
/// a fresh random r, call B multiplies the result, left in the engine, by scalar·r⁻¹ mod n
/// (docs/design/esp-ecc-blinding.md, Scheme). `scalar` is big-endian; `point` is affine x ‖ y,
/// big-endian, and the caller has checked it is on the curve. Every draw from `rng` happens before
/// the accelerator is owned. One owner hold covers both calls; operand memory is zeroed before
/// the engine is reset and powered down, on every path that wrote it. `out` is written only on
/// success. Once the request has ended, on every return, the stack below this frame is scrubbed
/// (`scrub_engine_stack`). Never inlined, as the other scrubbed entries: the scrub's frame is
/// this function's own, and no other work of the caller's (a policy resolve, a log line) shares it.
pub noinline fn multiply_blinded(scalar: *const [32]u8, point: *const [64]u8, rng: Rng, out: *[64]u8) BlindedError!void {
    var engine: BlindedEngine(false) = .{};
    const result = p256_ct.Blinded(BlindedEngine(false)).run(&engine, scalar, point, rng, out);
    scrub_engine_stack();
    return result;
}

/// `multiply_blinded` with `SECURITY_MODE` set in both calls: "the execution latency is constant
/// for a given operation" in point multiplication modes 0, 3, 4 and 7 (H2 TRM v1.2 §20.4.3,
/// Register 20.5 `ECC_MULT_SECURITY_MODE`). The H2 has the mode from wafer revision 1.2 on
/// (ESP-IDF v6.1.1 esp32h2/include/hal/ecc_ll.h, `ecc_ll_enable_constant_time_point_mul`, which
/// sets it at revision 102 and later); an earlier H2 returns `UnsupportedRevision` before
/// anything is drawn or written. The C6 has no such mode (C6 TRM v1.2 §20.9 Register 20.5,
/// reserved). `multiply_secret` runs it under `blinded_secure`; the KAT image measures it against
/// `multiply_blinded` (docs/design/esp-ecc-blinding.md, decision 2).
pub noinline fn multiply_blinded_security_mode(scalar: *const [32]u8, point: *const [64]u8, rng: Rng, out: *[64]u8) (BlindedError || error{UnsupportedRevision})!void {
    if (comptime chip != .esp32_h2) @compileError("the ECC security mode is the ESP32-H2's (H2 TRM v1.2 §20.4.3)");
    try require_h2_security_mode();
    var engine: BlindedEngine(true) = .{};
    const result = p256_ct.Blinded(BlindedEngine(true)).run(&engine, scalar, point, rng, out);
    scrub_engine_stack();
    return result;
}

/// out = scalar·point on P-256 in one call with `SECURITY_MODE` set and the engine given the
/// scalar itself: the engine's constant latency (H2 TRM v1.2 §20.4.3, Register 20.5) is the
/// request's only timing protection, and nothing is drawn (docs/design/esp-ecc-blinding.md,
/// Secret policy, `secure_only`). The scalar check, the owner hold, the release and the scrub
/// are `multiply_blinded`'s. ESP32-H2 at wafer revision 1.2 and later only; an earlier H2 returns
/// `UnsupportedRevision` before anything is written. `multiply_secret` runs it under
/// `secure_only`, the ESP32-H2's default from revision 1.2; the KAT image qualifies it.
pub noinline fn multiply_secure_only(scalar: *const [32]u8, point: *const [64]u8, out: *[64]u8) (BlindedError || error{UnsupportedRevision})!void {
    if (comptime chip != .esp32_h2) @compileError("the ECC security mode is the ESP32-H2's (H2 TRM v1.2 §20.4.3)");
    try require_h2_security_mode();
    var engine: BlindedEngine(true) = .{};
    const result = p256_ct.Direct(BlindedEngine(true)).run(&engine, scalar, point, out);
    scrub_engine_stack();
    return result;
}

pub const SecretPolicy = policy.SecretPolicy;
pub const SecretOptions = policy.Options;
pub const SecretError = BlindedError || error{UnsupportedRevision};

/// The image's `microzig_options.hal.ecc`. A host-test root without options builds the default.
pub const secret_options: SecretOptions = blk: {
    if (!@hasDecl(microzig, "options")) break :blk .{};
    const hal_options = microzig.options.hal;
    break :blk if (@hasField(@TypeOf(hal_options), "ecc")) hal_options.ecc else .{};
};

comptime {
    policy.validate(chip, secret_options);
}

/// out = scalar·point on P-256 for a secret scalar, by the image's policy: `multiply_blinded`
/// under `blinded`, `multiply_blinded_security_mode` under `blinded_secure`,
/// `multiply_secure_only` under `secure_only`, and one plain engine call under `none`. The
/// default is `blinded` on the ESP32-C6, chosen at compile time, and on the ESP32-H2 the value
/// `resolved_default` chooses on first use. Arguments and buffers are `multiply_blinded`'s; under
/// the one-call values `rng` is never called. An explicit `secure_only` or `blinded_secure` on an
/// H2 before wafer revision 1.2 returns `UnsupportedRevision` before anything is written, logged
/// once per boot. On an H2 whose `EFUSE_ECC_FORCE_CONST_TIME` is burned the first call logs which
/// value the policy runs as.
pub fn multiply_secret(scalar: *const [32]u8, point: *const [64]u8, rng: Rng, out: *[64]u8) SecretError!void {
    return secret_request(secret_options.secret_policy, scalar, point, rng, out);
}

/// The default's value on this board. The ESP32-C6's is `blinded`. On the ESP32-H2 the first
/// call of any consumer, this one or `multiply_secret`'s, reads the wafer revision and
/// `EFUSE_ECC_FORCE_CONST_TIME` and chooses `secure_only` at revision 1.2 or later (with the eFuse
/// state the measured row records, `policy.h2_default`) and `blinded` on every other board; it
/// reads and stores the value under a critical section, so racing first uses store one value,
/// and the use that stored it logs it once, after leaving the critical section. Never changes
/// after. Writes no engine register. Never inlined: the request calls it before, and outside, the
/// frame its engine calls are scrubbed below.
pub noinline fn resolved_default() SecretPolicy {
    if (comptime chip != .esp32_h2) return .blinded;
    var revision: efuse.Revision = undefined;
    var forced = false;
    const stored, const value = blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (secret_state.default) |value| break :blk .{ false, value };
        revision = efuse.revision();
        forced = efuse.ecc_force_const_time();
        const value = policy.h2_default(revision.major, revision.minor, forced);
        secret_state.default = value;
        break :blk .{ true, value };
    };
    if (stored) log.info("secret P-256 policy: the default on ESP32-H2 v{d}.{d}, ECC_FORCE_CONST_TIME {s}: {t} chosen", .{
        revision.major, revision.minor, burned_text(forced), value,
    });
    return value;
}

/// The value the image's secret requests run: the explicit policy, or the default's.
pub fn image_policy() SecretPolicy {
    return secret_options.secret_policy orelse resolved_default();
}

/// The chip's wafer revision, as a consumer's start line names it (`v<major>.<minor>`): EFUSE_BLK1
/// WAFER_VERSION_MAJOR and WAFER_VERSION_MINOR, ESP-IDF v6.1.1
/// components/efuse/esp32c6/esp_efuse_table.csv (minor at bit 114, 4 bits; major at bit 118,
/// 2 bits) and components/efuse/esp32h2/esp_efuse_table.csv (`efuse_h2.revision`).
pub const Revision = struct { major: u8, minor: u8 };

pub fn chip_revision() Revision {
    if (comptime chip == .esp32_h2) {
        const fields = efuse.revision();
        return .{ .major = fields.major, .minor = fields.minor };
    }
    const c6_efuse = @import("efuse.zig");
    return .{
        .major = c6_efuse.read(.{ .block = 1, .bit_offset = 118, .bit_length = 2 }),
        .minor = c6_efuse.read(.{ .block = 1, .bit_offset = 114, .bit_length = 4 }),
    };
}

/// Whether `EFUSE_ECC_FORCE_CONST_TIME` is burned, which only the ESP32-H2 has (`efuse_h2.zig`).
pub fn force_const_time() bool {
    return if (comptime chip == .esp32_h2) efuse.ecc_force_const_time() else false;
}

/// The value a request of policy `value` runs as on this board: `value`, or its security-mode
/// counterpart where `EFUSE_ECC_FORCE_CONST_TIME` is burned (`policy.runs_as`).
pub fn runs_as(value: SecretPolicy) SecretPolicy {
    return policy.runs_as(value, force_const_time());
}

/// The warning a consumer that runs `none` logs at start, in text true of the chip
/// (docs/design/esp-ecc-blinding.md, `none`).
pub const none_warning = if (chip == .esp32_c6)
    "secret P-256 runs with no timing protection: the ESP32-C6 engine's time follows the scalar " ++
        "(F1, bench #17: scalar_two t1 = -964.12 at 256 pairs, threshold 4.5)"
else
    "secret P-256 runs with no timing protection: the ESP32-H2 plain engine's latency is not " ++
        "documented (H2 TRM v1.2 §20.4.3), and F1's control found it following the scalar on v1.2";

/// The once-per-boot state of the secret path.
const secret_state = struct {
    var default: ?SecretPolicy = null;
    var force_const_time_noted = false;
    var revision_logged = false;
    var revision_logged_openthread = false;
};

fn burned_text(forced: bool) []const u8 {
    return if (forced) "burned" else "not burned";
}

/// True the first time it is called for `flag` since boot.
fn first_time(flag: *bool) bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const first = !flag.*;
    flag.* = true;
    return first;
}

/// Whether a request of policy `value` can run on this board: false only for `blinded_secure`
/// and `secure_only` on an ESP32-H2 before wafer revision 1.2, which return
/// `UnsupportedRevision` (`require_h2_security_mode`). Reads the eFuse; writes no engine register.
pub fn can_run(value: SecretPolicy) bool {
    if (comptime chip != .esp32_h2) return true;
    if (value != .blinded_secure and value != .secure_only) return true;
    require_h2_security_mode() catch return false;
    return true;
}

fn secret_request(comptime explicit: ?SecretPolicy, scalar: *const [32]u8, point: *const [64]u8, rng: Rng, out: *[64]u8) SecretError!void {
    if (comptime explicit) |value| {
        note_force_const_time(value);
        return run_secret(value, scalar, point, rng, out);
    }
    if (comptime chip != .esp32_h2) return multiply_blinded(scalar, point, rng, out);
    const value = resolved_default();
    note_force_const_time(value);
    return switch (value) {
        .secure_only => run_secret(.secure_only, scalar, point, rng, out),
        else => run_secret(.blinded, scalar, point, rng, out),
    };
}

fn run_secret(comptime value: SecretPolicy, scalar: *const [32]u8, point: *const [64]u8, rng: Rng, out: *[64]u8) SecretError!void {
    return switch (value) {
        .blinded => multiply_blinded(scalar, point, rng, out),
        .blinded_secure => logged_revision(value, multiply_blinded_security_mode(scalar, point, rng, out)),
        .secure_only => logged_revision(value, multiply_secure_only(scalar, point, out)),
        .none => multiply_none(scalar, point, out),
    };
}

/// On the ESP32-H2, once per boot: a burned `EFUSE_ECC_FORCE_CONST_TIME` and what `value` runs as.
/// Nothing where `value` cannot run on this board: the revision line names what happens there.
/// Never inlined, as `resolved_default`.
noinline fn note_force_const_time(value: SecretPolicy) void {
    if (comptime chip != .esp32_h2) return;
    if (!can_run(value)) return;
    if (!first_time(&secret_state.force_const_time_noted)) return;
    if (!efuse.ecc_force_const_time()) return;
    log.info("ECC_FORCE_CONST_TIME is burned: every engine call runs in the security mode, so secret P-256 policy {t} runs as {t}", .{
        value, policy.runs_as(value, true),
    });
}

/// `result`, after the revision line where it is `UnsupportedRevision`. It runs in the request's
/// own frame, after the scrubbed entry has returned.
fn logged_revision(comptime value: SecretPolicy, result: SecretError!void) SecretError!void {
    result catch |err| {
        if (err == error.UnsupportedRevision) log_unsupported_revision(value, .multiply_secret);
        return err;
    };
}

/// The consumer that found `value` cannot run on this board, which the revision line names.
pub const RevisionConsumer = enum {
    /// `multiply_secret`, whose callers are the BLE SMP and the controller hooks: each request
    /// returns `UnsupportedRevision`, which they fail with `CryptoFailed`.
    multiply_secret,
    /// The OpenThread provider, which reads the revision at start and never calls the value.
    openthread,
};

/// Logs once per boot and consumer, at error, that `value` needs ESP32-H2 v1.2 or later and what
/// that consumer does instead: `multiply_secret` on its first `UnsupportedRevision`, or the
/// OpenThread provider at its start. Never inlined, as `resolved_default`.
pub noinline fn log_unsupported_revision(value: SecretPolicy, consumer: RevisionConsumer) void {
    if (comptime chip != .esp32_h2) return;
    const flag = switch (consumer) {
        .multiply_secret => &secret_state.revision_logged,
        .openthread => &secret_state.revision_logged_openthread,
    };
    if (!first_time(flag)) return;
    const revision = efuse.revision();
    const outcome = switch (consumer) {
        .multiply_secret => "secret requests fail (UnsupportedRevision): the BLE SMP and the controller hooks fail (CryptoFailed)",
        .openthread => "OpenThread runs blinded",
    };
    log.err("secret P-256 policy {t} needs ESP32-H2 v1.2 or later; this chip is v{d}.{d}: {s}", .{
        value, revision.major, revision.minor, outcome,
    });
}

/// The `none` path: out = scalar·point in one plain engine call (`SECURITY_MODE = 0`), the engine
/// given the scalar, with the scalar check, hold, release and scrubs of `multiply_secure_only`. No
/// timing protection (docs/design/esp-ecc-blinding.md, `none`). On the ESP32-C6, whose engine
/// returns 2·P for a scalar of one, `p256_ct.Direct` selects the point itself in constant time.
noinline fn multiply_none(scalar: *const [32]u8, point: *const [64]u8, out: *[64]u8) BlindedError!void {
    var engine: BlindedEngine(false) = .{};
    const result = p256_ct.Direct(BlindedEngine(false)).run(&engine, scalar, point, out);
    scrub_engine_stack();
    return result;
}

/// Bytes `scrub_engine_stack` overwrites below its caller's frame. It must cover the deepest
/// engine call chain below the frame of `multiply_blinded`, `multiply_blinded_security_mode`,
/// `multiply_secure_only` or the `none` path, each its own since none is inlined, so no other
/// `hal.ecc` work (the default's resolve, a log line, a public request) shares it:
/// `BlindedEngine.multiply` and `run`, or `read_operand`, under `Blinded.run` or `Direct.run`
/// when that is not inlined, its frame included. `p256_ct`'s own scrub does not cover them: `run`
/// calls it before `begin`. No host gate measures it.
/// `examples/espressif/esp/scripts/check_engine_scrub.py` checks it in the listing of every image
/// a bench package carries that links this function: the scrub a leaf whose frame is exactly this
/// size, at least one engine call reached from its caller, and the deepest engine chain no
/// deeper, whether the caller makes the engine calls itself or through `p256_ct`'s `blinded.*`
/// functions, whose frames on the way count. Any other image, a change to those functions or a
/// new optimize mode bound runs that script on its own listing.
const engine_scrub_bytes = 512;

/// Overwrites the stack below the caller's frame, where the engine calls' frames were: `run`
/// builds each operand word in a stack temporary (`std.mem.readInt` on RV32 under ReleaseSmall),
/// and `read_operand` may do the same with the result's words, so `r`, `s` and the result would
/// outlive the request there. Its frame is that region; a loop over a public count, as
/// `p256_ct`'s own scrub.
noinline fn scrub_engine_stack() void {
    if (@import("builtin").is_test) scrub_hook.record();
    var buf: [engine_scrub_bytes]u8 = undefined;
    const v: *volatile [engine_scrub_bytes]u8 = &buf;
    for (0..engine_scrub_bytes) |i| v[i] = 0;
}

/// The engine contract of `p256_ct.Blinded`, one hold for both calls; `secure` sets the H2's
/// security mode in each.
fn BlindedEngine(comptime secure: bool) type {
    return struct {
        /// A call timed out: the engine may still be calculating, so release stops it first.
        timed_out: bool = false,

        const Self = @This();

        /// The C6 calculates twice the point for a scalar of one (`multiply_mode`).
        pub const doubles_one = chip == .esp32_c6;

        pub fn begin(_: *Self) error{Busy}!void {
            try owner.acquire();
            power_up();
        }

        pub fn multiply(self: *Self, k: *const [32]u8, point: ?*const [64]u8) error{ InvalidPoint, Timeout }!void {
            const valid = run_mode3(point, k, secure) catch |err| {
                self.timed_out = true;
                return err;
            };
            if (!valid) return error.InvalidPoint;
        }

        pub fn read(_: *Self, out: *[64]u8) void {
            read_operand(.p256, "PX", out[0..32]);
            read_operand(.p256, "PY", out[32..64]);
        }

        pub fn end(self: *Self) void {
            // Neither TRM documents operand writes while a calculation runs; the reset pulse stops it.
            if (self.timed_out) pulse_reset();
            zero_operands();
            power_down();
            owner.release();
        }
    };
}

inline fn multiply_mode(comptime curve: Curve, scalar: [curve.byte_length()]u8, point: Point(curve), comptime secure: bool) Error!Point(curve) {
    const n = order(curve);
    var nonzero: u8 = 0;
    for (scalar) |b| nonzero |= b;
    if (nonzero == 0 or std.mem.order(u8, &scalar, &n) != .lt) return error.InvalidScalar;
    if (!canonical(curve, point)) return error.InvalidPoint;
    // The C6 calculates twice the point for a scalar of one and reports no error.
    if (chip == .esp32_c6 and std.mem.allEqual(u8, scalar[0 .. scalar.len - 1], 0) and scalar[scalar.len - 1] == 1)
        return if (try calculate(curve, &point, null, false, null)) point else error.InvalidPoint;
    var product: Point(curve) = undefined;
    if (!try calculate(curve, &point, &scalar, secure, &product)) return error.InvalidPoint;
    return product;
}
// Only this driver touches ECC, ECC_MEM and their PCR clock/reset/power
// registers (ECC_CONF, ECC_PD_CTRL), so ownership of the accelerator needs no
// critical section across the calculation. The H2's engine clock comes from
// PCR.SEC_CONF, which belongs to the clock code: it neither changes that source
// nor sleeps while the accelerator is owned. The completion poll reads the raw
// CALC_DONE status with its interrupt disabled; that status does not depend on
// the CPU's interrupt mask. A P-256 multiply therefore does not delay the
// radio controller's interrupts; a preempting task that also calls this
// driver receives error.Busy instead of waiting.
//
// True when the hardware's point verification passed; then, given a scalar, `product` holds the
// product. Every operand goes by pointer and no point is copied: ReleaseSmall turns a by-value
// struct or array copy into a byte-wise `memcpy` call, on the C6 the ROM's, an unnamed call that
// `check_engine_scrub.py` cannot bound in any frame it reads.
fn calculate(comptime curve: Curve, point: *const Point(curve), scalar: ?*const [curve.byte_length()]u8, comptime secure: bool, product: ?*Point(curve)) Error!bool {
    try owner.acquire();
    defer owner.release();
    power_up();
    var timed_out = false;
    defer {
        if (timed_out) pulse_reset();
        zero_operands();
        power_down();
    }
    const zero: [curve.byte_length()]u8 = @splat(0);
    const valid = run(curve, if (scalar != null) 3 else 2, &point.x, &point.y, scalar orelse &zero, secure) catch |err| {
        timed_out = true;
        return err;
    };
    if (valid and scalar != null) if (product) |out| {
        read_operand(curve, "PX", &out.x);
        read_operand(curve, "PY", &out.y);
    };
    return valid;
}

/// Clock on, operand memory powered, reset pulsed. The caller owns the engine.
fn power_up() void {
    if (chip == .esp32_h2) {
        // ESP-IDF v6.1.1 components/esp_security/src/esp_crypto_periph_clk.c:
        // Enable the bus clock and power operand SRAM before pulsing reset.
        PCR.ECC_CONF.modify_one("ECC_CLK_EN", 1);
        PCR.ECC_PD_CTRL.modify(.{ .ECC_MEM_PD = 0, .ECC_MEM_FORCE_PD = 0 });
        // ESP-IDF v6.1.1 components/esp_hal_security/esp32h2/include/hal/ecc_ll.h:
        // Release the ECDSA parent reset before accessing ECC.
        pulse_reset();
        PCR.ECDSA_CONF.modify_one("ECDSA_RST_EN", 0);
    } else {
        system.enable_clocks_and_release_reset(.{ .crypto_ecc = true });
        PCR.ECC_PD_CTRL.modify(.{ .ECC_MEM_PD = 0, .ECC_MEM_FORCE_PD = 0 });
        pulse_reset();
    }
}

/// Reset asserted, operand memory powered down, clock off. Operand memory is zeroed first.
fn power_down() void {
    if (chip == .esp32_h2)
        PCR.ECC_CONF.modify_one("ECC_RST_EN", 1)
    else
        system.peripheral_reset_set(.{ .crypto_ecc = true });
    PCR.ECC_PD_CTRL.modify(.{ .ECC_MEM_PD = 1, .ECC_MEM_FORCE_PU = 0 });
    if (chip == .esp32_h2)
        PCR.ECC_CONF.modify_one("ECC_CLK_EN", 0)
    else
        system.clocks_enable_clear(.{ .crypto_ecc = true });
}

/// Stops a calculation in progress; the clock and the memory power stay on.
fn pulse_reset() void {
    if (chip == .esp32_h2) {
        PCR.ECC_CONF.modify_one("ECC_RST_EN", 1);
        PCR.ECC_CONF.modify_one("ECC_RST_EN", 0);
    } else system.peripheral_reset(.{ .crypto_ecc = true });
}

/// Every word of every operand window, while the memory is powered and clocked.
fn zero_operands() void {
    inline for (operand_banks) |bank| {
        inline for (word_suffixes) |suffix| @field(CPU, bank ++ suffix).write(.{ .VALUE = 0 });
    }
}

/// How many of the 24 words of `QX`, `QY` and `QZ` are not zero when an owner powers the engine
/// up as every request does (`power_up`, reset pulse included), before it writes anything: what
/// the previous request's release left there for the next owner. The engine is then released as
/// every request releases it. The count is the evidence for the release rule (the feasibility
/// image's Q-window wipe check, docs/design/esp-ecc-blinding.md, Evidence, F); the words
/// themselves never leave the driver.
pub fn q_residue_words() error{Busy}!u32 {
    try owner.acquire();
    defer owner.release();
    power_up();
    defer {
        zero_operands();
        power_down();
    }
    var nonzero: u32 = 0;
    inline for (q_banks) |bank| {
        inline for (word_suffixes) |suffix| nonzero += @intFromBool(@field(CPU, bank ++ suffix).read().VALUE != 0);
    }
    return nonzero;
}

/// One P-256 verify-then-multiply (mode 3, C6 and H2 TRM v1.2 §20.4.2.3) on an owned, powered
/// engine. A null point keeps PX and PY, where the previous call left its result.
fn run_mode3(point: ?*const [64]u8, k: *const [32]u8, comptime secure: bool) error{Timeout}!bool {
    return run(.p256, 3, if (point) |p| p[0..32] else null, if (point) |p| p[32..64] else null, k, secure);
}

/// Writes the operands (the point's coordinates `x` and `y`, both or neither), starts `work_mode`
/// and polls for completion; true when the hardware's point verification passed. CALC_DONE is
/// cleared before the start and after the completion, and its interrupt stays disabled. Never inlined, as `read_operand`: the operand words' stack
/// temporaries stay in its own frame, below the blinded request's, where the scrub reaches them.
noinline fn run(comptime curve: Curve, work_mode: u2, x: ?*const [curve.byte_length()]u8, y: ?*const [curve.byte_length()]u8, k: *const [curve.byte_length()]u8, comptime secure: bool) error{Timeout}!bool {
    ECC.MULT_INT_ENA.write(.{ .CALC_DONE_INT_ENA = 0 });
    ECC.MULT_INT_CLR.write(.{ .CALC_DONE_INT_CLR = 1 });
    if (x) |px| write_operand(curve, "PX", px);
    if (y) |py| write_operand(curve, "PY", py);
    write_operand(curve, "K", k);
    ECC.MULT_CONF.write(.{
        .KEY_LENGTH = @backingInt(curve),
        .WORK_MODE = work_mode,
        .MEM_CLOCK_GATE_FORCE_ON = 1,
        // H2 TRM v1.2 §20.4.3. The C6 field is reserved and stays zero.
        .SECURITY_MODE = @intFromBool(secure),
        .START = 1,
    });
    for (0..10_000_000) |_| {
        if (ECC.MULT_INT_RAW.read().CALC_DONE_INT_RAW == 1) {
            const valid = ECC.MULT_CONF.read().VERIFICATION_RESULT == 1;
            ECC.MULT_INT_CLR.write(.{ .CALC_DONE_INT_CLR = 1 });
            return valid;
        }
    }
    return error.Timeout;
}
fn write_operand(comptime curve: Curve, comptime bank: []const u8, bytes: *const [curve.byte_length()]u8) void {
    inline for (0..8) |i| {
        const value = if (i < curve.byte_length() / 4) std.mem.readInt(u32, bytes[curve.byte_length() - (i + 1) * 4 ..][0..4], .big) else 0;
        @field(CPU, bank ++ word_suffixes[i]).write(.{ .VALUE = value });
    }
}
noinline fn read_operand(comptime curve: Curve, comptime bank: []const u8, bytes: *[curve.byte_length()]u8) void {
    inline for (0..(comptime curve.byte_length() / 4)) |i| {
        const value = @field(CPU, bank ++ word_suffixes[i]).read().VALUE;
        std.mem.writeInt(u32, bytes[curve.byte_length() - (i + 1) * 4 ..][0..4], value, .big);
    }
}

fn require_h2_security_mode() error{UnsupportedRevision}!void {
    // ESP-IDF v6.1.1 esp32h2/include/hal/ecc_ll.h enables the bit at rev >= 102.
    const rev = @import("efuse_h2.zig").revision();
    if (rev.major == 0 or (rev.major == 1 and rev.minor < 2)) return error.UnsupportedRevision;
}

const testing = std.testing;
const fake = if (@import("builtin").is_test) microzig.ecc_test else struct {};

/// The host tests' view of the engine scrub: how often it ran and the engine's state then.
const scrub_hook = if (@import("builtin").is_test) struct {
    var calls: u32 = 0;
    var owned: bool = false;
    var powered_down: bool = false;

    fn reset() void {
        calls = 0;
        owned = false;
        powered_down = false;
    }

    fn record() void {
        calls += 1;
        owned = owner.is_owned();
        powered_down = fake.model.powered_down;
    }
} else struct {};

test "ECC security mode requires H2 wafer revision 1.2 or later" {
    if (comptime chip != .esp32_h2) return error.SkipZigTest;
    const revision_register = microzig.chip.peripherals.EFUSE.RD_MAC_SYS_3;
    revision_register.set(0, 7);
    try testing.expectError(error.UnsupportedRevision, require_h2_security_mode());
    revision_register.set(1, 1);
    try testing.expectError(error.UnsupportedRevision, require_h2_security_mode());
    revision_register.set(1, 2);
    try require_h2_security_mode();
    revision_register.set(1, 3);
    try require_h2_security_mode();
    revision_register.set(2, 0);
    try require_h2_security_mode();
}

const Std = std.crypto.ecc.P256;

fn encode(point: Std) [64]u8 {
    const a = point.affineCoordinates();
    return a.x.toBytes(.big) ++ a.y.toBytes(.big);
}

const CounterRng = struct {
    next: u8 = 0x11,
    fail: bool = false,

    fn fill(context: *anyopaque, buf: []u8) error{RngFailed}!void {
        const self: *CounterRng = @ptrCast(@alignCast(context));
        if (self.fail) return error.RngFailed;
        for (buf) |*b| {
            b.* = self.next;
            self.next +%= 0x3b;
        }
    }

    fn rng(self: *CounterRng) Rng {
        return .{ .context = self, .fill = fill };
    }
};

const test_scalar: [32]u8 = @as([31]u8, @splat(0x5a)) ++ .{0x01};

/// The engine scrub ran once, after the release: the owner free and the engine powered down.
fn expect_scrubbed_after_release() !void {
    try testing.expectEqual(1, scrub_hook.calls);
    try testing.expect(!scrub_hook.owned);
    try testing.expect(scrub_hook.powered_down);
}

test "multiply_blinded returns k·P from two engine calls, neither given k" {
    fake.reset();
    var random: CounterRng = .{};
    const point = encode(Std.basePoint);
    var out: [64]u8 = undefined;
    scrub_hook.reset();
    try multiply_blinded(&test_scalar, &point, random.rng(), &out);
    try expect_scrubbed_after_release();
    const expected = encode(try Std.basePoint.mul(test_scalar, .big));
    try testing.expectEqualSlices(u8, &expected, &out);
    try testing.expectEqual(2, fake.model.starts);
    for (fake.model.start_scalars[0..2]) |k| try testing.expect(!std.mem.eql(u8, &k, &test_scalar));
    // Call B multiplies the result call A left in PX and PY.
    try testing.expectEqual(0, fake.model.point_writes_before_start[1]);
    try testing.expectEqual(1, fake.model.clock_enables);
    try testing.expect(!fake.model.wrote_unpowered);
    try testing.expect(!fake.model.wrote_while_running);
    try testing.expect(fake.model.zero_at_reset);
    try testing.expect(fake.model.zero_at_power_down);
    try testing.expect(fake.model.powered_down);
    try testing.expect(!owner.is_owned());
}

test "release zeroes every operand window before reset and power-down" {
    fake.reset();
    const point = encode(Std.basePoint);
    _ = try multiply(.p256, test_scalar, .{ .x = point[0..32].*, .y = point[32..64].* });
    try testing.expect(fake.model.zero_at_reset);
    try testing.expect(fake.model.zero_at_power_down);
    try testing.expect(!fake.model.wrote_unpowered);
    try testing.expect(fake.model.powered_down);
}

test "every release leaves the Q windows zero for the next owner" {
    fake.reset();
    // The fake's memory holds 0xa5a5_a5a5 at power-on, as an earlier request might have left it.
    try testing.expectEqual(24, try q_residue_words());
    try testing.expectEqual(0, try q_residue_words());

    fake.reset();
    const point = encode(Std.basePoint);
    _ = try multiply(.p256, test_scalar, .{ .x = point[0..32].*, .y = point[32..64].* });
    try testing.expectEqual(0, try q_residue_words());

    fake.reset();
    var random: CounterRng = .{};
    var out: [64]u8 = undefined;
    try multiply_blinded(&test_scalar, &point, random.rng(), &out);
    try testing.expectEqual(0, try q_residue_words());
    try testing.expect(fake.model.powered_down);
    try testing.expect(!owner.is_owned());

    fake.reset();
    try owner.acquire();
    defer owner.release();
    try testing.expectError(error.Busy, q_residue_words());
    try testing.expectEqual(0, fake.model.register_writes);
}

test "after a Timeout the reset pulse comes before the zeroing" {
    inline for (.{ 0, 1 }) |hang_call| {
        fake.reset();
        fake.model.hang_on_start = hang_call;
        var random: CounterRng = .{};
        const point = encode(Std.basePoint);
        var out: [64]u8 = @splat(0xaa);
        scrub_hook.reset();
        try testing.expectError(error.Timeout, multiply_blinded(&test_scalar, &point, random.rng(), &out));
        try expect_scrubbed_after_release();
        try testing.expectEqual(hang_call + 1, fake.model.starts);
        try testing.expect(fake.model.reset_pulsed_while_running);
        try testing.expect(!fake.model.wrote_while_running);
        try testing.expect(fake.model.zero_at_reset);
        try testing.expect(fake.model.zero_at_power_down);
        try testing.expect(fake.model.powered_down);
        try testing.expect(!owner.is_owned());
        try testing.expect(std.mem.allEqual(u8, &out, 0xaa));
    }
    fake.reset();
    fake.model.hang_on_start = 0;
    const point = encode(Std.basePoint);
    try testing.expectError(error.Timeout, verify(.p256, .{ .x = point[0..32].*, .y = point[32..64].* }));
    try testing.expect(fake.model.reset_pulsed_while_running);
    try testing.expect(!fake.model.wrote_while_running);
    try testing.expect(fake.model.zero_at_reset);
}

test "a failed verification in either call is InvalidPoint and still releases" {
    inline for (.{ 0, 1 }) |reject_call| {
        fake.reset();
        fake.model.reject_on_start = reject_call;
        var random: CounterRng = .{};
        const point = encode(Std.basePoint);
        var out: [64]u8 = undefined;
        scrub_hook.reset();
        try testing.expectError(error.InvalidPoint, multiply_blinded(&test_scalar, &point, random.rng(), &out));
        try expect_scrubbed_after_release();
        try testing.expect(fake.model.zero_at_reset);
        try testing.expect(fake.model.powered_down);
        try testing.expect(!owner.is_owned());
    }
}

test "multiply_blinded sets no security mode; the security-mode variant sets it in both calls" {
    const point = encode(Std.basePoint);
    const expected = encode(try Std.basePoint.mul(test_scalar, .big));
    fake.reset();
    var random: CounterRng = .{};
    var out: [64]u8 = undefined;
    try multiply_blinded(&test_scalar, &point, random.rng(), &out);
    try testing.expectEqualSlices(u8, &expected, &out);
    try testing.expectEqual(2, fake.model.starts);
    try testing.expectEqualSlices(u1, &.{ 0, 0 }, fake.model.start_security_modes[0..2]);
    if (comptime chip != .esp32_h2) return;

    const revision_register = microzig.chip.peripherals.EFUSE.RD_MAC_SYS_3;
    revision_register.set(1, 2);
    fake.reset();
    scrub_hook.reset();
    try multiply_blinded_security_mode(&test_scalar, &point, random.rng(), &out);
    try expect_scrubbed_after_release();
    try testing.expectEqualSlices(u8, &expected, &out);
    try testing.expectEqual(2, fake.model.starts);
    try testing.expectEqualSlices(u1, &.{ 1, 1 }, fake.model.start_security_modes[0..2]);
    for (fake.model.start_scalars[0..2]) |k| try testing.expect(!std.mem.eql(u8, &k, &test_scalar));
    try testing.expectEqual(0, fake.model.point_writes_before_start[1]);
    try testing.expect(fake.model.zero_at_reset);
    try testing.expect(fake.model.zero_at_power_down);
    try testing.expect(!owner.is_owned());

    // Before revision 1.2 nothing is drawn and the engine is untouched.
    revision_register.set(1, 1);
    fake.reset();
    var watched: CounterRng = .{};
    try testing.expectError(error.UnsupportedRevision, multiply_blinded_security_mode(&test_scalar, &point, watched.rng(), &out));
    try testing.expectEqual(0x11, watched.next);
    try testing.expectEqual(0, fake.model.register_writes);
    revision_register.set(0, 0);
}

test "multiply_secure_only: one call in the security mode, given k, then the blinded release" {
    if (comptime chip != .esp32_h2) return;
    const point = encode(Std.basePoint);
    const expected = encode(try Std.basePoint.mul(test_scalar, .big));
    const revision_register = microzig.chip.peripherals.EFUSE.RD_MAC_SYS_3;
    defer revision_register.set(0, 0);
    revision_register.set(1, 2);
    fake.reset();
    scrub_hook.reset();
    var out: [64]u8 = undefined;
    try multiply_secure_only(&test_scalar, &point, &out);
    try expect_scrubbed_after_release();
    try testing.expectEqualSlices(u8, &expected, &out);
    try testing.expectEqual(1, fake.model.starts);
    try testing.expectEqual(1, fake.model.start_security_modes[0]);
    try testing.expectEqualSlices(u8, &test_scalar, &fake.model.start_scalars[0]);
    try testing.expectEqual(1, fake.model.clock_enables);
    try testing.expect(!fake.model.wrote_unpowered);
    try testing.expect(!fake.model.wrote_while_running);
    try testing.expect(fake.model.zero_at_reset);
    try testing.expect(fake.model.zero_at_power_down);
    try testing.expect(fake.model.powered_down);
    try testing.expect(!owner.is_owned());
    try testing.expectEqual(0, try q_residue_words());

    // A timeout pulses reset before the zeroing; a failed verification still releases.
    fake.reset();
    fake.model.hang_on_start = 0;
    scrub_hook.reset();
    out = @splat(0xaa);
    try testing.expectError(error.Timeout, multiply_secure_only(&test_scalar, &point, &out));
    try expect_scrubbed_after_release();
    try testing.expect(fake.model.reset_pulsed_while_running);
    try testing.expect(fake.model.zero_at_reset);
    try testing.expect(!owner.is_owned());
    try testing.expect(std.mem.allEqual(u8, &out, 0xaa));
    fake.reset();
    fake.model.reject_on_start = 0;
    try testing.expectError(error.InvalidPoint, multiply_secure_only(&test_scalar, &point, &out));
    try testing.expect(fake.model.zero_at_reset);
    try testing.expect(!owner.is_owned());

    // A scalar out of range and an owned engine write no register.
    const zero: [32]u8 = @splat(0);
    fake.reset();
    scrub_hook.reset();
    try testing.expectError(error.InvalidScalar, multiply_secure_only(&zero, &point, &out));
    try testing.expectEqual(0, fake.model.register_writes);
    try testing.expectEqual(1, scrub_hook.calls);
    fake.reset();
    {
        try owner.acquire();
        defer owner.release();
        try testing.expectError(error.Busy, multiply_secure_only(&test_scalar, &point, &out));
        try testing.expectEqual(0, fake.model.register_writes);
    }

    // Before revision 1.2 the engine is untouched.
    revision_register.set(1, 1);
    fake.reset();
    try testing.expectError(error.UnsupportedRevision, multiply_secure_only(&test_scalar, &point, &out));
    try testing.expectEqual(0, fake.model.register_writes);
}

test "an RNG failure and an owned engine leave the engine untouched" {
    fake.reset();
    var failing: CounterRng = .{ .fail = true };
    const point = encode(Std.basePoint);
    var out: [64]u8 = undefined;
    scrub_hook.reset();
    try testing.expectError(error.RngFailed, multiply_blinded(&test_scalar, &point, failing.rng(), &out));
    try testing.expectEqual(0, fake.model.register_writes);
    try testing.expectEqual(1, scrub_hook.calls);

    fake.reset();
    try owner.acquire();
    defer owner.release();
    var random: CounterRng = .{};
    scrub_hook.reset();
    try testing.expectError(error.Busy, multiply_blinded(&test_scalar, &point, random.rng(), &out));
    try testing.expectEqual(0, fake.model.register_writes);
    try testing.expectEqual(1, scrub_hook.calls);
}

const captured = if (@import("builtin").is_test) @import("ecc/log.zig").captured else struct {};

/// For the host tests of `hal.ecc`'s secret consumers.
pub const test_support = if (@import("builtin").is_test) struct {
    pub const reset = reset_secret_state;
    pub const board = set_board;
} else struct {};

/// Forgets the default's choice and the once-per-boot lines, as a reboot would.
fn reset_secret_state() void {
    secret_state.default = null;
    secret_state.force_const_time_noted = false;
    secret_state.revision_logged = false;
    secret_state.revision_logged_openthread = false;
    captured.reset();
}

/// Sets the H2 board the fake eFuse reports.
fn set_h2_board(major: u2, minor: u3, burned: bool) void {
    microzig.chip.peripherals.EFUSE.RD_MAC_SYS_3.set(major, minor);
    microzig.chip.peripherals.EFUSE_REPEAT_DATA0.RD_REPEAT_DATA0.set(burned);
}

/// Sets the board the fake eFuse reports on either chip; the C6 has no `ECC_FORCE_CONST_TIME`.
fn set_board(major: u2, minor: u3, burned: bool) void {
    if (comptime chip == .esp32_h2) return set_h2_board(major, minor, burned);
    std.debug.assert(!burned);
    microzig.chip.peripherals.EFUSE.RD_MAC_SPI_SYS_3.set(major, minor);
}

/// One request through the policy `explicit` (null: the default) on the fake engine, with an RNG
/// whose draws the caller can count.
fn secret_run(comptime explicit: ?SecretPolicy, scalar: *const [32]u8, random: *CounterRng, out: *[64]u8) SecretError!void {
    const point = encode(Std.basePoint);
    fake.reset();
    scrub_hook.reset();
    return secret_request(explicit, scalar, &point, random.rng(), out);
}

/// What the fake engine saw: two calls without `k` (the blinded values) or one given `k`, each in
/// `mode`; the product k·G; the release and the scrub.
fn expect_path(two_calls: bool, mode: u1, random: *const CounterRng, out: *const [64]u8) !void {
    const expected = encode(try Std.basePoint.mul(test_scalar, .big));
    try testing.expectEqualSlices(u8, &expected, out);
    try expect_scrubbed_after_release();
    try testing.expect(fake.model.zero_at_reset);
    try testing.expect(!owner.is_owned());
    if (two_calls) {
        try testing.expectEqual(2, fake.model.starts);
        try testing.expectEqualSlices(u1, &.{ mode, mode }, fake.model.start_security_modes[0..2]);
        for (fake.model.start_scalars[0..2]) |k| try testing.expect(!std.mem.eql(u8, &k, &test_scalar));
        try testing.expect(random.next != 0x11);
    } else {
        try testing.expectEqual(1, fake.model.starts);
        try testing.expectEqual(mode, fake.model.start_security_modes[0]);
        try testing.expectEqualSlices(u8, &test_scalar, &fake.model.start_scalars[0]);
        // The one-call values never call the RNG.
        try testing.expectEqual(0x11, random.next);
    }
}

test "multiply_secret: each explicit policy runs its own path" {
    reset_secret_state();
    if (comptime chip == .esp32_h2) set_h2_board(1, 2, false);
    defer if (comptime chip == .esp32_h2) set_h2_board(0, 0, false);
    var out: [64]u8 = undefined;
    var random: CounterRng = .{};
    try secret_run(.blinded, &test_scalar, &random, &out);
    try expect_path(true, 0, &random, &out);
    random = .{};
    try secret_run(.none, &test_scalar, &random, &out);
    try expect_path(false, 0, &random, &out);
    try testing.expectEqual(0, try q_residue_words());
    if (comptime chip == .esp32_h2) {
        random = .{};
        try secret_run(.blinded_secure, &test_scalar, &random, &out);
        try expect_path(true, 1, &random, &out);
        random = .{};
        try secret_run(.secure_only, &test_scalar, &random, &out);
        try expect_path(false, 1, &random, &out);
    }
    try testing.expectEqual(0, captured.count);
}

test "multiply_secret under none: the scalar check and Busy write nothing, and 1·P is P" {
    reset_secret_state();
    var out: [64]u8 = @splat(0xaa);
    var random: CounterRng = .{};
    const zero: [32]u8 = @splat(0);
    try testing.expectError(error.InvalidScalar, secret_run(.none, &zero, &random, &out));
    try testing.expectEqual(0, fake.model.register_writes);
    try testing.expect(std.mem.allEqual(u8, &out, 0xaa));

    const point = encode(Std.basePoint);
    fake.reset();
    {
        try owner.acquire();
        defer owner.release();
        try testing.expectError(error.Busy, secret_request(.none, &test_scalar, &point, random.rng(), &out));
        try testing.expectEqual(0, fake.model.register_writes);
    }

    // The C6 engine doubles for a scalar of one; the path returns the point.
    const one: [32]u8 = @as([31]u8, @splat(0)) ++ .{1};
    const two: [32]u8 = @as([31]u8, @splat(0)) ++ .{2};
    fake.reset();
    fake.model.doubles_one = chip == .esp32_c6;
    try secret_request(.none, &one, &point, random.rng(), &out);
    try testing.expectEqualSlices(u8, &point, &out);
    try testing.expectEqualSlices(u8, &one, &fake.model.start_scalars[0]);
    fake.reset();
    fake.model.doubles_one = chip == .esp32_c6;
    try secret_request(.none, &two, &point, random.rng(), &out);
    try testing.expectEqualSlices(u8, &encode(Std.basePoint.dbl()), &out);
}

test "the ESP32-C6 default is blinded, chosen at compile time with no log line" {
    if (comptime chip != .esp32_c6) return error.SkipZigTest;
    reset_secret_state();
    try testing.expectEqual(.blinded, resolved_default());
    var out: [64]u8 = undefined;
    var random: CounterRng = .{};
    try secret_run(null, &test_scalar, &random, &out);
    try expect_path(true, 0, &random, &out);
    try testing.expectEqual(0, captured.count);
}

test "the ESP32-H2 default is chosen once on first use from the board and logged once" {
    if (comptime chip != .esp32_h2) return error.SkipZigTest;
    defer set_h2_board(0, 0, false);
    const efuse_register = microzig.chip.peripherals.EFUSE_REPEAT_DATA0.RD_REPEAT_DATA0;
    var out: [64]u8 = undefined;
    var random: CounterRng = .{};

    // Before 1.2: blinded, and a later board change does not change it.
    reset_secret_state();
    set_h2_board(1, 1, false);
    try secret_run(null, &test_scalar, &random, &out);
    try expect_path(true, 0, &random, &out);
    try testing.expectEqual(1, captured.matching(.info, "secret P-256 policy: the default on ESP32-H2 v1.1, ECC_FORCE_CONST_TIME not burned: blinded chosen"));
    set_h2_board(1, 2, false);
    random = .{};
    try secret_run(null, &test_scalar, &random, &out);
    try expect_path(true, 0, &random, &out);
    try testing.expectEqual(.blinded, resolved_default());
    try testing.expectEqual(1, captured.count);

    // From 1.2: secure_only, chosen by `resolved_default` before any request, inside a
    // critical section, and the request runs it.
    reset_secret_state();
    set_h2_board(1, 2, false);
    try testing.expectEqual(.secure_only, resolved_default());
    try testing.expect(!efuse_register.read_unguarded());
    try testing.expectEqual(0, microzig.interrupt.depth);
    try testing.expectEqual(1, captured.matching(.info, "the default on ESP32-H2 v1.2, ECC_FORCE_CONST_TIME not burned: secure_only chosen"));
    random = .{};
    try secret_run(null, &test_scalar, &random, &out);
    try expect_path(false, 1, &random, &out);
    try testing.expectEqual(.secure_only, image_policy());
    try testing.expectEqual(1, captured.count);

    reset_secret_state();
    set_h2_board(0, 1, false);
    try testing.expectEqual(.blinded, resolved_default());
    reset_secret_state();
    set_h2_board(2, 0, false);
    try testing.expectEqual(.secure_only, resolved_default());
}

/// That `lines` lines were captured, each written with no critical section open.
fn expect_unmasked(lines: usize) !void {
    try testing.expectEqual(lines, captured.count);
    for (captured.all()) |line| try testing.expectEqual(0, line.depth);
}

test "every once-per-boot line of the secret path is written with interrupts unmasked" {
    if (comptime chip != .esp32_h2) return error.SkipZigTest;
    defer set_h2_board(0, 0, false);
    var out: [64]u8 = undefined;
    var random: CounterRng = .{};

    // The default's line, on first use through `resolved_default` and through a request.
    reset_secret_state();
    set_h2_board(1, 2, false);
    try testing.expectEqual(.secure_only, resolved_default());
    try expect_unmasked(1);
    reset_secret_state();
    set_h2_board(1, 1, false);
    try secret_run(null, &test_scalar, &random, &out);
    try expect_unmasked(1);

    // The burned eFuse's line, after the default's.
    reset_secret_state();
    set_h2_board(1, 1, true);
    random = .{};
    try secret_run(null, &test_scalar, &random, &out);
    try expect_unmasked(2);

    // The revision lines of both consumers.
    reset_secret_state();
    set_h2_board(1, 1, false);
    random = .{};
    try testing.expectError(error.UnsupportedRevision, secret_run(.secure_only, &test_scalar, &random, &out));
    log_unsupported_revision(.secure_only, .openthread);
    try expect_unmasked(2);
}

test "an explicit security-mode policy on an H2 before 1.2 fails before any write, logged once" {
    if (comptime chip != .esp32_h2) return error.SkipZigTest;
    defer set_h2_board(0, 0, false);
    const one_call = [_]bool{ false, true };
    inline for (.{ SecretPolicy.blinded_secure, SecretPolicy.secure_only }, one_call) |value, _| {
        reset_secret_state();
        set_h2_board(1, 1, false);
        for (0..2) |_| {
            var out: [64]u8 = @splat(0xaa);
            var random: CounterRng = .{};
            try testing.expectError(error.UnsupportedRevision, secret_run(value, &test_scalar, &random, &out));
            try testing.expectEqual(0, fake.model.register_writes);
            try testing.expectEqual(0x11, random.next);
            try testing.expect(std.mem.allEqual(u8, &out, 0xaa));
        }
        try testing.expectEqual(1, captured.count);
        try testing.expectEqual(1, captured.matching(.err, "secret P-256 policy " ++ @tagName(value) ++
            " needs ESP32-H2 v1.2 or later; this chip is v1.1: secret requests fail (UnsupportedRevision): the BLE SMP and the controller hooks fail (CryptoFailed)"));
        try testing.expect(!can_run(value));
    }
}

test "the revision line names the consumer that logs it, once per boot each" {
    if (comptime chip != .esp32_h2) return error.SkipZigTest;
    defer set_h2_board(0, 0, false);
    reset_secret_state();
    set_h2_board(1, 1, false);
    log_unsupported_revision(.secure_only, .openthread);
    log_unsupported_revision(.secure_only, .openthread);
    try testing.expectEqual(1, captured.count);
    try testing.expectEqual(1, captured.matching(.err, "secret P-256 policy secure_only needs ESP32-H2 v1.2 or later; this chip is v1.1: OpenThread runs blinded"));
    // An image with both consumers logs what each does.
    var out: [64]u8 = undefined;
    var random: CounterRng = .{};
    try testing.expectError(error.UnsupportedRevision, secret_run(.secure_only, &test_scalar, &random, &out));
    try testing.expectEqual(2, captured.count);
    try testing.expectEqual(1, captured.matching(.err, "this chip is v1.1: secret requests fail (UnsupportedRevision)"));
    try testing.expectEqual(0, captured.matching(.err, "fail (CryptoFailed), OpenThread"));
}

test "a burned ECC_FORCE_CONST_TIME is logged once, with the value the policy runs as" {
    if (comptime chip != .esp32_h2) return error.SkipZigTest;
    defer set_h2_board(0, 0, false);
    var out: [64]u8 = undefined;
    var random: CounterRng = .{};
    reset_secret_state();
    set_h2_board(1, 2, true);
    try secret_run(.blinded, &test_scalar, &random, &out);
    try secret_run(.blinded, &test_scalar, &random, &out);
    try testing.expectEqual(1, captured.count);
    try testing.expectEqual(1, captured.matching(.info, "ECC_FORCE_CONST_TIME is burned: every engine call runs in the security mode, so secret P-256 policy blinded runs as blinded_secure"));
    reset_secret_state();
    try secret_run(.none, &test_scalar, &random, &out);
    try testing.expectEqual(1, captured.matching(.info, "policy none runs as secure_only"));
    reset_secret_state();
    set_h2_board(1, 2, false);
    try secret_run(.blinded, &test_scalar, &random, &out);
    try testing.expectEqual(0, captured.count);
}

test "a burned ECC_FORCE_CONST_TIME is not noted for a value the board cannot run" {
    if (comptime chip != .esp32_h2) return error.SkipZigTest;
    defer set_h2_board(0, 0, false);
    inline for (.{ SecretPolicy.blinded_secure, SecretPolicy.secure_only }) |value| {
        reset_secret_state();
        set_h2_board(1, 1, true);
        var out: [64]u8 = undefined;
        var random: CounterRng = .{};
        try testing.expectError(error.UnsupportedRevision, secret_run(value, &test_scalar, &random, &out));
        try testing.expectEqual(1, captured.count);
        try testing.expectEqual(0, captured.matching(.info, "ECC_FORCE_CONST_TIME is burned"));
        try testing.expectEqual(1, captured.matching(.err, "needs ESP32-H2 v1.2 or later"));
    }
    // The values that run below 1.2 are still noted.
    reset_secret_state();
    set_h2_board(1, 1, true);
    var out: [64]u8 = undefined;
    var random: CounterRng = .{};
    try secret_run(.blinded, &test_scalar, &random, &out);
    try testing.expectEqual(1, captured.matching(.info, "policy blinded runs as blinded_secure"));
    try testing.expect(can_run(.blinded) and can_run(.none));
    set_h2_board(1, 2, false);
    try testing.expect(can_run(.secure_only) and can_run(.blinded_secure));
}
