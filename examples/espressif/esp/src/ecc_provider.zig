//! The OpenThread image's whole P-256 multiplication on `hal.ecc` (docs/design/esp-openthread.md
//! §9), at the costs the image's binding gives (`ecc_binding.zig`), on the chip revision those
//! costs were measured on: `public` requests on the plain engine call, and `secret` requests on
//! the blinded path (`blinded_run`, docs/design/esp-ecc-blinding.md) once the key's record entry
//! holds a secret cost. The KAT image's own path declines `secret` requests; its feasibility and
//! qualification modes enter `blinded_run` through their wrappers.
const microzig = @import("microzig");
const provider = @import("openthread").crypto_provider;
const options = @import("thread_crypto_options");
const rules = @import("ecc_feasibility_rules.zig");
pub const whole = @import("ecc_multiply.zig");
const ecc = microzig.hal.ecc;

/// The descriptor's whole multiplication: null when the image's binding holds no mode. The
/// accelerator takes the generator like any other point.
pub const multiply: ?provider.Multiply = if (options.secret_max_us != null or options.public_max_us != null) .{
    .run = run,
    .secret_max_us = if (options.secret_max_us != null) &secret_max_us else null,
    .public_max_us = options.public_max_us,
    .generator = true,
} else null;

/// The binding's secret cost (`ecc_binding.zig` refuses a zero cost in the record).
const secret_max_us: u32 = options.secret_max_us orelse 0;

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

/// The configurations of the image's `ecc_configs` build option (docs/design/esp-ecc-blinding.md,
/// Secret policy); blinding alone in every image but the qualification images that name others.
pub const configs = rules.parse_configs(options.ecc_configs);
/// Whether the image may run a secret request in a configuration other than blinding alone.
const selectable = configs.len != 1 or configs[0] != .blinded;

comptime {
    if (selectable and (!options.kat or microzig.hal.compatibility.chip != .esp32_h2))
        @compileError("configurations other than blinding alone are build options of the ESP32-H2 qualification images only");
}

/// The qualification image's configuration, set between requests: `blinded_secure` goes through
/// `hal.ecc.multiply_blinded_security_mode`, `secure_only` through `hal.ecc.multiply_secure_only`.
/// Every other image has no such setting, and its secret path is `hal.ecc.multiply_blinded`.
pub var config: if (selectable) rules.Config else void = if (selectable) configs[0] else {};

const Engine = struct {
    pub const Point = ecc.Point(.p256);

    pub fn multiply(scalar: [32]u8, point: Point) ecc.Error!Point {
        return ecc.multiply(.p256, scalar, point);
    }

    pub const Rng = ecc.Rng;

    pub fn multiply_blinded(scalar: *const [32]u8, point: *const [64]u8, rng: Rng, out: *[64]u8) (ecc.BlindedError || error{UnsupportedRevision})!void {
        if (comptime selectable) switch (config) {
            .blinded => {},
            .blinded_secure => return ecc.multiply_blinded_security_mode(scalar, point, rng, out),
            // Nothing is drawn: the engine is given the scalar.
            .secure_only => return ecc.multiply_secure_only(scalar, point, out),
        };
        return ecc.multiply_blinded(scalar, point, rng, out);
    }

    pub const revision = chip_revision;
};

fn run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, rng: provider.Rng) ?provider.Failure {
    if (comptime options.kat) if (kat_run) |wrapper| return wrapper(out, scalar, point, secrecy, rng);
    return deployed_run(out, scalar, point, secrecy, rng);
}

/// Whether the deployed path serves `secret` requests: the binding holds a secret cost, which
/// only a record entry gives, and this is not the KAT image, whose binding holds a test cost for
/// its wrappers and whose own path stays the public one it qualifies.
pub const serves_secret = !options.kat and options.secret_max_us != null;

/// An RNG for a caller that makes `public` requests only; a `secret` request given it fails
/// closed with `MBEDTLS_ERR_ECP_RANDOM_FAILED`.
pub const no_rng: provider.Rng = .{ .call = null, .context = null };

/// A request through `hal.ecc.multiply_blinded`, blinded with `rng`, the request's RNG; any
/// request on a revision the binding was not measured on is declined before anything is drawn.
/// An RNG failure keeps the RNG's status (`ecc_multiply.zig`, `blinded_outcome_of`).
pub fn blinded_run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, rng: provider.Rng) ?provider.Failure {
    return failure_of(blinded(out, scalar, point, rng));
}

/// `blinded_run`'s outcome, which the deployed path also tallies.
fn blinded(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, rng: provider.Rng) whole.BlindedOutcome {
    const secure_zero = @import("std").crypto.secureZero;
    // The point of a secret request may be secret too (EC-JPAKE): every copy is wiped.
    var input: Engine.Point = .{ .x = point.x, .y = point.y };
    defer secure_zero(u8, &input.x);
    defer secure_zero(u8, &input.y);
    var product: Engine.Point = undefined;
    defer secure_zero(u8, &product.x);
    defer secure_zero(u8, &product.y);
    const outcome = whole.Whole(Engine, options.revision).run_blinded(&product, scalar, &input, rng);
    if (outcome == .done) out.* = .{ .x = product.x, .y = product.y };
    return outcome;
}

fn failure_of(outcome: whole.BlindedOutcome) ?provider.Failure {
    return switch (outcome) {
        .done => null,
        .unavailable => .unavailable,
        .invalid_input => .invalid_input,
        .hardware_fault => .hardware_fault,
        .rng_failed => |status| .{ .rng_failed = status },
    };
}

/// `run` past the KAT's test. A `secret` request goes to `blinded_run` with its RNG where the
/// image `serves_secret`, and is declined without touching the accelerator otherwise; any request
/// on a revision the binding was not measured on is declined before anything is drawn.
pub fn deployed_run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, rng: provider.Rng) ?provider.Failure {
    if (comptime serves_secret) if (secrecy == .secret) {
        const outcome = blinded(out, scalar, point, rng);
        tally.record_blinded(outcome);
        return failure_of(outcome);
    };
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
