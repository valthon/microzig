//! The OpenThread image's whole P-256 multiplication on `hal.ecc` (docs/design/esp-openthread.md
//! §9): `public` requests only, at the cost the image's binding gives (`ecc_binding.zig`), on the
//! chip revision that cost was measured on. `blinded_run` is the blinded secret path
//! (docs/design/esp-ecc-blinding.md), which only the KAT image's feasibility mode enters until a
//! key qualifies.
const microzig = @import("microzig");
const provider = @import("openthread").crypto_provider;
const options = @import("thread_crypto_options");
pub const whole = @import("ecc_multiply.zig");
const ecc = microzig.hal.ecc;

/// The descriptor's whole multiplication: null when the image's binding holds no mode. The
/// accelerator takes the generator like any other point.
pub const multiply: ?provider.Multiply = if (options.secret_max_us != null or options.public_max_us != null) .{
    .run = run,
    .secret_max_us = options.secret_max_us,
    .public_max_us = options.public_max_us,
    .generator = true,
} else null;

/// Every outcome of `deployed_run` since boot, by mode (`ecc_multiply.zig`).
pub var tally: whole.Tally = .{};

/// The KAT image's wrapper (`ecc_kat.zig`): while set, `run` enters it instead of the deployed
/// path, so the KAT counts and times calls or routes them the way main's hook did.
pub var kat_run: if (options.kat) ?*const fn (*provider.Affine, *const provider.Scalar, *const provider.Affine, provider.Secrecy, provider.Rng) ?provider.Failure else void =
    if (options.kat) null else {};

/// The chip's wafer revision as ESP-IDF numbers it, major * 100 + minor
/// (`efuse_hal_chip_revision`). The fields are EFUSE_BLK1 WAFER_VERSION_MAJOR and
/// WAFER_VERSION_MINOR: ESP-IDF v6.1.1 components/efuse/esp32c6/esp_efuse_table.csv (minor at bit
/// 114, 4 bits; major at bit 118, 2 bits) and components/efuse/esp32h2/esp_efuse_table.csv,
/// which `hal.efuse.revision` reads on the H2.
pub fn chip_revision() u16 {
    return switch (microzig.hal.compatibility.chip) {
        .esp32_h2 => revision: {
            const fields = microzig.hal.efuse.revision();
            break :revision @as(u16, fields.major) * 100 + fields.minor;
        },
        .esp32_c6 => @as(u16, microzig.hal.efuse.read(.{ .block = 1, .bit_offset = 118, .bit_length = 2 })) * 100 +
            microzig.hal.efuse.read(.{ .block = 1, .bit_offset = 114, .bit_length = 4 }),
        else => @compileError("the ECC whole multiplication is bound on the ESP32-C6 and ESP32-H2"),
    };
}

const Engine = struct {
    pub const Point = ecc.Point(.p256);

    pub fn multiply(scalar: [32]u8, point: Point) ecc.Error!Point {
        return ecc.multiply(.p256, scalar, point);
    }

    pub const Rng = ecc.Rng;
    pub const multiply_blinded = ecc.multiply_blinded;

    pub const revision = chip_revision;
};

/// The deployed path draws no randomness, so it does not take the request's RNG; the KAT's
/// wrapper does, for the blinded path.
fn run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, rng: provider.Rng) ?provider.Failure {
    if (comptime options.kat) if (kat_run) |wrapper| return wrapper(out, scalar, point, secrecy, rng);
    return deployed_run(out, scalar, point, secrecy);
}

/// A request through `hal.ecc.multiply_blinded`, blinded with `rng`, the request's RNG; any
/// request on a revision the binding was not measured on is declined before anything is drawn.
/// An RNG failure keeps the RNG's status (`ecc_multiply.zig`, `blinded_outcome_of`).
pub fn blinded_run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, rng: provider.Rng) ?provider.Failure {
    const secure_zero = @import("std").crypto.secureZero;
    // The point of a secret request may be secret too (EC-JPAKE): every copy is wiped.
    var input: Engine.Point = .{ .x = point.x, .y = point.y };
    defer secure_zero(u8, &input.x);
    defer secure_zero(u8, &input.y);
    var product: Engine.Point = undefined;
    defer secure_zero(u8, &product.x);
    defer secure_zero(u8, &product.y);
    const outcome = whole.Whole(Engine, options.revision).run_blinded(&product, scalar, &input, rng);
    return switch (outcome) {
        .done => {
            out.* = .{ .x = product.x, .y = product.y };
            return null;
        },
        .unavailable => .unavailable,
        .invalid_input => .invalid_input,
        .hardware_fault => .hardware_fault,
        .rng_failed => |status| .{ .rng_failed = status },
    };
}

/// `run` past the KAT's test: a `secret` request, or any request on a revision the binding was
/// not measured on, is declined without touching the accelerator.
pub fn deployed_run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy) ?provider.Failure {
    var product: Engine.Point = undefined;
    const outcome = whole.Whole(Engine, options.revision).run(&product, scalar, &.{ .x = point.x, .y = point.y }, secrecy == .public);
    tally.record(secrecy == .public, outcome);
    return switch (outcome) {
        .done => {
            out.* = .{ .x = product.x, .y = product.y };
            return null;
        },
        .unavailable => .unavailable,
        .invalid_input => .invalid_input,
        .hardware_fault => .hardware_fault,
    };
}
