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
//! calls, for the KAT image's measurement of that configuration only. `multiply_secure_only`
//! is the one-call request in that mode, the engine given the scalar, for the same image.
const std = @import("std");
const microzig = @import("microzig");
const p256_ct = @import("p256_ct");
const system = @import("system.zig");
const owner = @import("ecc/owner.zig");
const chip = @import("compatibility.zig").chip;
comptime {
    if (chip != .esp32_c6 and chip != .esp32_h2) @compileError("ECC requires ESP32-C6 or ESP32-H2");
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
    return (try calculate(curve, point, null, false)).valid;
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
/// (`scrub_engine_stack`).
pub fn multiply_blinded(scalar: *const [32]u8, point: *const [64]u8, rng: Rng, out: *[64]u8) BlindedError!void {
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
/// reserved). No image binds it: the KAT image measures it against `multiply_blinded`
/// (docs/design/esp-ecc-blinding.md, decision 2).
pub fn multiply_blinded_security_mode(scalar: *const [32]u8, point: *const [64]u8, rng: Rng, out: *[64]u8) (BlindedError || error{UnsupportedRevision})!void {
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
/// `UnsupportedRevision` before anything is written. No image binds it: the KAT image qualifies
/// it.
pub fn multiply_secure_only(scalar: *const [32]u8, point: *const [64]u8, out: *[64]u8) (BlindedError || error{UnsupportedRevision})!void {
    if (comptime chip != .esp32_h2) @compileError("the ECC security mode is the ESP32-H2's (H2 TRM v1.2 §20.4.3)");
    try require_h2_security_mode();
    var engine: BlindedEngine(true) = .{};
    const result = p256_ct.Direct(BlindedEngine(true)).run(&engine, scalar, point, out);
    scrub_engine_stack();
    return result;
}

/// Bytes `scrub_engine_stack` overwrites below its caller's frame. It must cover the deepest
/// engine call chain below the frame `multiply_blinded` or `multiply_secure_only` runs in (its
/// own, or its caller's when it is inlined): `BlindedEngine.multiply` and `run`, or
/// `read_operand`, under `Blinded.run` or `Direct.run` when that is not inlined, its frame
/// included. `p256_ct`'s own scrub does not cover them: `run` calls it before `begin`. No host
/// gate measures it. `examples/espressif/esp/scripts/check_engine_scrub.py` checks it in the
/// listing of every image a bench package carries that links this function: the scrub a leaf
/// whose frame is exactly this size, at least one engine call reached from its caller, and the
/// deepest engine chain no deeper, whether the caller makes the engine calls itself or through
/// `p256_ct`'s `blinded.*` functions, whose frames on the way count. Any other image, a change to
/// those functions or a new optimize mode bound runs that script on its own listing.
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
        return if ((try calculate(curve, point, null, false)).valid) point else error.InvalidPoint;
    const result = try calculate(curve, point, scalar, secure);
    if (!result.valid) return error.InvalidPoint;
    return result.point;
}
fn Result(comptime curve: Curve) type {
    return struct { valid: bool, point: Point(curve) };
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
fn calculate(comptime curve: Curve, point: Point(curve), scalar: ?[curve.byte_length()]u8, comptime secure: bool) Error!Result(curve) {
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
    const coordinates: [2 * curve.byte_length()]u8 = point.x ++ point.y;
    const valid = run(curve, if (scalar != null) 3 else 2, &coordinates, if (scalar) |*k| k else &zero, secure) catch |err| {
        timed_out = true;
        return err;
    };
    var result: Result(curve) = .{ .valid = valid, .point = point };
    if (valid and scalar != null) {
        read_operand(curve, "PX", &result.point.x);
        read_operand(curve, "PY", &result.point.y);
    }
    return result;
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
    return run(.p256, 3, point, k, secure);
}

/// Writes the operands, starts `work_mode` and polls for completion; true when the hardware's
/// point verification passed. CALC_DONE is cleared before the start and after the completion,
/// and its interrupt stays disabled. Never inlined, as `read_operand`: the operand words' stack
/// temporaries stay in its own frame, below the blinded request's, where the scrub reaches them.
noinline fn run(comptime curve: Curve, work_mode: u2, point: ?*const [2 * curve.byte_length()]u8, k: *const [curve.byte_length()]u8, comptime secure: bool) error{Timeout}!bool {
    const len = comptime curve.byte_length();
    ECC.MULT_INT_ENA.write(.{ .CALC_DONE_INT_ENA = 0 });
    ECC.MULT_INT_CLR.write(.{ .CALC_DONE_INT_CLR = 1 });
    if (point) |p| {
        write_operand(curve, "PX", p[0..len]);
        write_operand(curve, "PY", p[len..]);
    }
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
