//! ESP32-C6 TRM v1.2 §§20.3.2–20.7. Affine points only; verification is
//! curve membership, not signature verification. Thread context only.
//! One caller owns the accelerator at a time; a concurrent caller gets
//! error.Busy. Interrupts stay enabled while the hardware calculates.
//! On H2 and S31, do not run the ECDSA peripheral during a call; it uses this engine.
//! H2 uses its own MULT_CONF layout (ESP-IDF v6.1.1 components/soc/esp32h2/register/soc/ecc_mult_reg.h)
//! and the same affine operation sequence (components/esp_hal_security/ecc_hal.c).
//! No constant-time or fault resistance claim.
const std = @import("std");
const microzig = @import("microzig");
const system = @import("system.zig");
const chip = @import("compatibility.zig").chip;
const is_s31 = chip == .esp32_s31;
const shared = @import("shared-registers");
const crypto_clock = &microzig.chip.peripherals.HP_SYS_CLKRST.CRYPTO_CTRL0;
const root = @import("root");
const selftest = is_s31 and @hasDecl(root, "s31_ecc_selftest");
const poll_limit = 10_000_000;
comptime {
    if (chip != .esp32_c6 and chip != .esp32_h2 and !is_s31) @compileError("ECC requires ESP32-C6, ESP32-H2 or ESP32-S31");
}
const ECC = microzig.chip.peripherals.ECC;
const CPU = microzig.chip.peripherals.ECC_CPU;
const PCR = microzig.chip.peripherals.PCR;
const word_suffixes = .{ "0", "1", "2", "3", "4", "5", "6", "7" };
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

// The C6 has no security mode (C6 TRM v1.2 §20.7). Keep its selection in
// one place until the decision about accelerating secret scalars is final.
const c6_allow_secret_scalars = true;

/// Uses the constant-latency accelerator mode on S31 and on H2 wafer revision 1.2 and later.
/// Earlier H2 revisions return error.UnsupportedRevision for software fallback.
/// C6 multiplication has variable latency.
pub fn multiply_constant_latency(comptime curve: Curve, scalar: [curve.byte_length()]u8, point: Point(curve)) (Error || error{UnsupportedRevision})!Point(curve) {
    if (chip == .esp32_h2) try require_h2_security_mode() else if (chip == .esp32_c6 and !c6_allow_secret_scalars) return error.Busy;
    return multiply_mode(curve, scalar, point, chip == .esp32_h2 or is_s31);
}

inline fn multiply_mode(comptime curve: Curve, scalar: [curve.byte_length()]u8, point: Point(curve), comptime secure: bool) Error!Point(curve) {
    const n = order(curve);
    var nonzero: u8 = 0;
    for (scalar) |b| nonzero |= b;
    if (nonzero == 0 or std.mem.order(u8, &scalar, &n) != .lt) return error.InvalidScalar;
    if (!canonical(curve, point)) return error.InvalidPoint;
    const result = try calculate(curve, point, scalar, secure);
    if (!result.valid) return error.InvalidPoint;
    return result.point;
}
fn Result(comptime curve: Curve) type {
    return struct { valid: bool, point: Point(curve) };
}
// The raw CALC_DONE status is available with its interrupt disabled (C6 TRM §20.5, S31
// TRM §14.5), so the poll can run with CPU interrupts enabled.
var owned: bool = false;
fn acquire() Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (owned) return error.Busy;
    owned = true;
}
fn release() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    owned = false;
}
fn calculate(comptime curve: Curve, point: Point(curve), scalar: ?[curve.byte_length()]u8, comptime secure: bool) Error!Result(curve) {
    if (is_s31) @import("primary_guard.zig").require_primary();
    try acquire();
    defer release();
    if (is_s31) {
        enable_s31();
    } else if (chip == .esp32_h2) {
        // ESP-IDF v6.1.1 components/esp_security/src/esp_crypto_periph_clk.c:
        // Enable the bus clock and power operand SRAM before pulsing reset.
        PCR.ECC_CONF.modify_one("ECC_CLK_EN", 1);
        PCR.ECC_PD_CTRL.modify(.{ .ECC_MEM_PD = 0, .ECC_MEM_FORCE_PD = 0 });
        // ESP-IDF v6.1.1 components/esp_hal_security/esp32h2/include/hal/ecc_ll.h:
        // Release the ECDSA parent reset before accessing ECC.
        PCR.ECC_CONF.modify_one("ECC_RST_EN", 1);
        PCR.ECC_CONF.modify_one("ECC_RST_EN", 0);
        PCR.ECDSA_CONF.modify_one("ECDSA_RST_EN", 0);
    } else {
        system.enable_clocks_and_release_reset(.{ .crypto_ecc = true });
        PCR.ECC_PD_CTRL.modify(.{ .ECC_MEM_PD = 0, .ECC_MEM_FORCE_PD = 0 });
        system.peripheral_reset(.{ .crypto_ecc = true });
    }
    defer if (!is_s31) {
        if (chip == .esp32_h2)
            PCR.ECC_CONF.modify_one("ECC_RST_EN", 1)
        else
            system.peripheral_reset_set(.{ .crypto_ecc = true });
        PCR.ECC_PD_CTRL.modify(.{ .ECC_MEM_PD = 1, .ECC_MEM_FORCE_PU = 0 });
        if (chip == .esp32_h2)
            PCR.ECC_CONF.modify_one("ECC_CLK_EN", 0)
        else
            system.clocks_enable_clear(.{ .crypto_ecc = true });
    };
    const control = if (is_s31) CPU else ECC;
    control.MULT_INT_ENA.write(.{ .CALC_DONE_INT_ENA = 0 });
    control.MULT_INT_CLR.write(.{ .CALC_DONE_INT_CLR = 1 });
    write_operand(curve, "PX", point.x);
    write_operand(curve, "PY", point.y);
    if (!is_s31 or scalar != null) write_operand(curve, "K", scalar orelse @splat(0));
    control.MULT_CONF.write(.{
        .VERIFICATION_RESULT = 0,
        .KEY_LENGTH = @backingInt(curve),
        .WORK_MODE = if (scalar != null) 3 else 2,
        .MEM_CLOCK_GATE_FORCE_ON = 1,
        // H2 TRM §20.4.3 and S31 TRM §14.4.3. The C6 field is reserved.
        .SECURITY_MODE = @intFromBool(secure),
        .START = 1,
    });
    const force_timeout = if (selftest) root.s31_ecc_selftest.force_timeout else false;
    for (0..poll_limit) |i| {
        if (control.MULT_INT_RAW.read().CALC_DONE_INT_RAW == 1 and !force_timeout) {
            if (selftest) root.s31_ecc_selftest.poll_done(curve, scalar != null, secure, i + 1, poll_limit);
            const valid = control.MULT_CONF.read().VERIFICATION_RESULT == 1;
            var result = point;
            if (valid and scalar != null) {
                result.x = read_operand(curve, "PX");
                result.y = read_operand(curve, "PY");
            }
            control.MULT_INT_CLR.write(.{ .CALC_DONE_INT_CLR = 1 });
            if (is_s31) scrub_s31(curve, scalar != null);
            return .{ .valid = valid, .point = result };
        }
    }
    if (selftest) root.s31_ecc_selftest.poll_done(curve, scalar != null, secure, poll_limit, poll_limit);
    if (is_s31) {
        reset_s31(false);
        control.MULT_INT_CLR.write(.{ .CALC_DONE_INT_CLR = 1 });
        scrub_s31(curve, scalar != null);
    }
    return error.Timeout;
}
fn write_operand(comptime curve: Curve, comptime bank: []const u8, bytes: [curve.byte_length()]u8) void {
    inline for (0..(comptime if (is_s31) curve.byte_length() / 4 else 8)) |i| {
        const value = if (i < curve.byte_length() / 4) std.mem.readInt(u32, bytes[curve.byte_length() - (i + 1) * 4 ..][0..4], .big) else 0;
        @field(CPU, bank ++ word_suffixes[i]).write(.{ .VALUE = value });
    }
}
fn read_operand(comptime curve: Curve, comptime bank: []const u8) [curve.byte_length()]u8 {
    var bytes: [curve.byte_length()]u8 = undefined;
    inline for (0..(comptime curve.byte_length() / 4)) |i| {
        const value = @field(CPU, bank ++ word_suffixes[i]).read().VALUE;
        std.mem.writeInt(u32, bytes[curve.byte_length() - (i + 1) * 4 ..][0..4], value, .big);
    }
    return bytes;
}

fn require_h2_security_mode() error{UnsupportedRevision}!void {
    // ESP-IDF v6.1.1 esp32h2/include/hal/ecc_ll.h enables the bit at rev >= 102.
    const rev = @import("efuse_h2.zig").revision();
    if (rev.major == 0 or (rev.major == 1 and rev.minor < 2)) return error.UnsupportedRevision;
}

test "ECC security mode requires H2 wafer revision 1.2 or later" {
    const revision_register = microzig.chip.peripherals.EFUSE.RD_MAC_SYS_3;
    revision_register.set(0, 7);
    try std.testing.expectError(error.UnsupportedRevision, require_h2_security_mode());
    revision_register.set(1, 1);
    try std.testing.expectError(error.UnsupportedRevision, require_h2_security_mode());
    revision_register.set(1, 2);
    try require_h2_security_mode();
    revision_register.set(1, 3);
    try require_h2_security_mode();
    revision_register.set(2, 0);
    try require_h2_security_mode();
}

fn enable_s31() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // ESP32-S31 TRM §14.4.4–14.4.5, ESP-IDF v6.1.1 ecc_ll.h.
    shared.modify(crypto_clock, .{
        .REG_CRYPTO_SYS_CLK_EN = 1,
        .REG_CRYPTO_SEC_CLK_EN = 1,
        .REG_CRYPTO_ECC_CLK_EN = 1,
        .REG_CRYPTO_CLK_SRC_SEL = 0,
    });
    shared.modify(crypto_clock, .{
        .REG_CRYPTO_RST_EN = 0,
        .REG_CRYPTO_ECDSA_RST_EN = 0,
    });
    // ESP-IDF v6.1.1 ecc_ll_power_up: clear LP_EN before forcing software control.
    const memory = &microzig.chip.peripherals.HP_SYS.ECC_MEM_LP_CTRL;
    shared.modify(memory, .{ .ECC_MEM_LP_EN = 0 });
    shared.modify(memory, .{ .ECC_MEM_LP_FORCE_CTRL = 1 });
    shared.modify(crypto_clock, .{ .REG_CRYPTO_ECC_RST_EN = 1 });
    shared.modify(crypto_clock, .{ .REG_CRYPTO_ECC_RST_EN = 0 });
    ECC.MULT_FREE.write(.{ .MULT_FREE = 0 });
}

fn reset_s31(hold: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    shared.modify(crypto_clock, .{ .REG_CRYPTO_ECC_RST_EN = 1 });
    if (!hold) shared.modify(crypto_clock, .{ .REG_CRYPTO_ECC_RST_EN = 0 });
}

fn scrub_s31(comptime curve: Curve, multiplied: bool) void {
    write_operand(curve, "PX", @splat(0));
    write_operand(curve, "PY", @splat(0));
    if (multiplied) inline for (.{ "K", "QX", "QY", "QZ" }) |bank| {
        write_operand(curve, bank, @splat(0));
    };
    reset_s31(true);
}
