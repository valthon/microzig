//! The secret P-256 policy of `hal.ecc` (docs/design/esp-ecc-blinding.md, Secret policy): its
//! values, the application's options and their compile-time rules, and the per-chip default. Plain
//! Zig with no register access, so the host tests and `hal.zig`'s option check import it on any
//! chip.
const std = @import("std");

/// Which of the two protections a secret request uses: blinding, the engine's constant-latency
/// mode (`ECC_MULT_SECURITY_MODE`), both, or neither.
pub const SecretPolicy = enum {
    /// Two engine calls, `SECURITY_MODE = 0`; the engine never receives the scalar.
    blinded,
    /// Two engine calls in the security mode (ESP32-H2 from wafer revision 1.2).
    blinded_secure,
    /// One call in the security mode, the engine given the scalar (ESP32-H2 from revision 1.2).
    secure_only,
    /// One plain call, the engine given the scalar: no timing protection.
    none,
};

/// `microzig_options.hal.ecc`.
pub const Options = struct {
    /// Null is the default, which is per chip and, on the ESP32-H2, per board (`h2_default`).
    secret_policy: ?SecretPolicy = null,
    /// Must be true with an explicit `secret_policy`, and only then: the application
    /// acknowledges that it leaves the default.
    secret_policy_not_default: bool = false,
};

/// `ecc.zig`'s refusal of a chip without the accelerator.
pub const no_ecc_message = "ECC requires ESP32-C6 or ESP32-H2";

/// Refuses at compile time an option set the chip cannot build. `chip` is a
/// `compatibility.Chip` tag.
pub fn validate(comptime chip: anytype, comptime options: Options) void {
    if (options.secret_policy) |value| {
        if (!options.secret_policy_not_default) @compileError(std.fmt.comptimePrint(
            "hal.ecc.secret_policy = .{t} leaves the default secret P-256 policy: set " ++
                "hal.ecc.secret_policy_not_default = true to acknowledge it " ++
                "(docs/design/esp-ecc-blinding.md, Secret policy)",
            .{value},
        ));
        if (chip != .esp32_c6 and chip != .esp32_h2) @compileError(no_ecc_message);
        if (chip == .esp32_c6 and (value == .secure_only or value == .blinded_secure)) @compileError(std.fmt.comptimePrint(
            "hal.ecc.secret_policy = .{t} needs the ECC security mode, which the ESP32-C6 does " ++
                "not have (C6 TRM v1.2 §20.9 Register 20.5, SECURITY_MODE reserved)",
            .{value},
        ));
    } else if (options.secret_policy_not_default) {
        @compileError("hal.ecc.secret_policy_not_default = true with no hal.ecc.secret_policy: " ++
            "name the value it acknowledges, or remove it");
    }
}

/// The ESP32-H2 has the security mode from wafer revision 1.2 (ESP32-H2 Errata v1.4 §3.12,
/// ECC-11400; ESP-IDF v6.1.1 esp32h2/include/hal/ecc_ll.h, `>= 102`).
pub fn h2_has_security_mode(major: u32, minor: u32) bool {
    return major > 1 or (major == 1 and minor >= 2);
}

/// The `EFUSE_ECC_FORCE_CONST_TIME` state the measured ESP32-H2 v1.2 row of Default per chip
/// records. Null: the run that measured the row did not read the eFuse, so until a run records
/// it the eFuse takes no part in the default's choice.
pub const h2_measured_force_const_time: ?bool = null;

/// The ESP32-H2 default on a board: `secure_only` at revision 1.2 or later where the eFuse state
/// does not differ from the one the measured row records, `blinded` on every other board.
pub fn h2_default(major: u32, minor: u32, force_const_time: bool) SecretPolicy {
    return h2_default_for_row(major, minor, force_const_time, h2_measured_force_const_time);
}

fn h2_default_for_row(major: u32, minor: u32, force_const_time: bool, measured: ?bool) SecretPolicy {
    if (!h2_has_security_mode(major, minor)) return .blinded;
    if (measured) |row| if (row != force_const_time) return .blinded;
    return .secure_only;
}

/// The value a policy runs as on a board whose `EFUSE_ECC_FORCE_CONST_TIME` is burned, where
/// every engine call is in the security mode (H2 TRM v1.2 §5.3.1 Table 5.3-1, Register 5.13).
pub fn runs_as(value: SecretPolicy, force_const_time: bool) SecretPolicy {
    if (!force_const_time) return value;
    return switch (value) {
        .blinded => .blinded_secure,
        .none => .secure_only,
        else => value,
    };
}

test "the ESP32-H2 default: secure_only from revision 1.2, blinded below" {
    const cases = [_]struct { u32, u32, SecretPolicy }{
        .{ 0, 0, .blinded },     .{ 0, 1, .blinded },     .{ 0, 7, .blinded },
        .{ 1, 0, .blinded },     .{ 1, 1, .blinded },     .{ 1, 2, .secure_only },
        .{ 1, 3, .secure_only }, .{ 2, 0, .secure_only }, .{ 3, 7, .secure_only },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c[2], h2_default(c[0], c[1], false));
        // The row records no eFuse state yet, so the eFuse takes no part.
        try std.testing.expectEqual(c[2], h2_default(c[0], c[1], true));
    }
}

test "the ESP32-H2 default falls back to blinded where the eFuse differs from the row's" {
    try std.testing.expectEqual(.secure_only, h2_default_for_row(1, 2, false, false));
    try std.testing.expectEqual(.blinded, h2_default_for_row(1, 2, true, false));
    try std.testing.expectEqual(.secure_only, h2_default_for_row(1, 2, true, true));
    try std.testing.expectEqual(.blinded, h2_default_for_row(1, 2, false, true));
    try std.testing.expectEqual(.blinded, h2_default_for_row(1, 1, true, true));
}

test "a burned ECC_FORCE_CONST_TIME runs blinded as blinded_secure and none as secure_only" {
    for (std.enums.values(SecretPolicy)) |value| try std.testing.expectEqual(value, runs_as(value, false));
    try std.testing.expectEqual(.blinded_secure, runs_as(.blinded, true));
    try std.testing.expectEqual(.blinded_secure, runs_as(.blinded_secure, true));
    try std.testing.expectEqual(.secure_only, runs_as(.secure_only, true));
    try std.testing.expectEqual(.secure_only, runs_as(.none, true));
}

test "option sets every chip builds" {
    comptime {
        for (.{ .esp32_c6, .esp32_h2, .esp32_c3, .esp32_p4 }) |chip| validate(chip, .{});
        for (.{ .esp32_c6, .esp32_h2 }) |chip| {
            validate(chip, .{ .secret_policy = .blinded, .secret_policy_not_default = true });
            validate(chip, .{ .secret_policy = .none, .secret_policy_not_default = true });
        }
        validate(.esp32_h2, .{ .secret_policy = .secure_only, .secret_policy_not_default = true });
        validate(.esp32_h2, .{ .secret_policy = .blinded_secure, .secret_policy_not_default = true });
    }
}
