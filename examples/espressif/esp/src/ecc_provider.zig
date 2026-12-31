//! The OpenThread image's whole P-256 multiplication on `hal.ecc` (docs/design/esp-openthread.md
//! §9): `public` requests on the plain engine call, at the public entry's cost and on the chip
//! revision it was measured on, and `secret` requests on `hal.ecc`'s secret path by the policy
//! OpenThread runs (`blinded_run`; docs/design/esp-ecc-blinding.md, Secret policy) on every key
//! but Debug, at the cost `start` selects on the board (`ecc_binding.select`). The KAT image's own
//! path declines `secret` requests; its feasibility and qualification modes enter `blinded_run`
//! through their wrappers.
const std = @import("std");
const builtin = @import("builtin");
const microzig = @import("microzig");
const provider = @import("openthread").crypto_provider;
const options = @import("thread_crypto_options");
const rules = @import("ecc_feasibility_rules.zig");
const binding = @import("ecc_binding.zig");
pub const whole = @import("ecc_multiply.zig");
const ecc = microzig.hal.ecc;
const chip = microzig.hal.compatibility.chip;
const log = std.log.scoped(.esp_openthread_ecc);

/// The descriptor's whole multiplication: null when the image's binding holds no mode. The
/// accelerator takes the generator like any other point. The secret cost is read at run time.
pub const multiply: ?provider.Multiply = if (options.secret or options.public_max_us != null) .{
    .run = run,
    .secret_max_us = if (options.secret) &secret_max_us else null,
    .public_max_us = options.public_max_us,
    .generator = true,
} else null;

/// The secret cost, record status and path, set once by `start` before OpenThread's first request
/// and never after. Before it they are the safe values: the no-entry cost, no record, and the path
/// `blinded`, through `hal.ecc.multiply_blinded`. The KAT image keeps them, its binding's test
/// cost being the no-entry cost (`ecc_binding.kat_binding`).
pub var secret_max_us: u32 = binding.no_entry_cost;
pub var secret_qualified: bool = false;
/// Whether OpenThread runs the image's own value, through `hal.ecc.multiply_secret`, rather than
/// `blinded` in its place, through `hal.ecc.multiply_blinded`.
var runs_image_value: bool = false;
var started: bool = false;

/// Whether the deployed path chooses between `multiply_secret` and `multiply_blinded`: not in the
/// KAT image, whose wrappers measure the blinded path or the qualification's configuration, and
/// not under `none`, which OpenThread always runs as `blinded`.
const routes_policy = !options.kat and options.secret and
    (if (ecc.secret_options.secret_policy) |value| value != .none else true);

const binding_chip: binding.Chip = switch (chip) {
    .esp32_c6 => .esp32_c6,
    .esp32_h2 => .esp32_h2,
    else => @compileError("the ECC whole multiplication is bound on the ESP32-C6 and ESP32-H2"),
};

const chip_name = switch (chip) {
    .esp32_c6 => "ESP32-C6",
    .esp32_h2 => "ESP32-H2",
    else => unreachable,
};

comptime {
    for (std.enums.values(ecc.SecretPolicy), std.enums.values(binding.Policy)) |hal_value, own|
        if (!std.mem.eql(u8, @tagName(hal_value), @tagName(own)))
            @compileError("ecc_binding.Policy must name hal.ecc.SecretPolicy's values in order");
}

fn to_binding(value: ecc.SecretPolicy) binding.Policy {
    return switch (value) {
        inline else => |tag| @field(binding.Policy, @tagName(tag)),
    };
}

fn to_hal(value: binding.Policy) ecc.SecretPolicy {
    return switch (value) {
        inline else => |tag| @field(ecc.SecretPolicy, @tagName(tag)),
    };
}

/// The key's candidate secret entries, one per policy at most, which `build.zig` passes
/// (`ecc_binding.candidate`); `start` selects among them on the board.
pub const candidates: []const binding.SecretEntry = blk: {
    var list: []const binding.SecretEntry = &.{};
    for ([_]binding.Policy{ .blinded, .blinded_secure, .secure_only }) |policy| {
        const name = "secret_" ++ @tagName(policy);
        if (@field(options, name ++ "_max_us")) |cost| list = list ++ &[_]binding.SecretEntry{.{
            .chip = binding_chip,
            .optimize = builtin.mode,
            .policy = policy,
            .revision = @field(options, name ++ "_revision"),
            .force_const_time = @field(options, name ++ "_force_const_time"),
            .secret_max_us = cost,
        }};
    }
    break :blk list;
};

/// Sets the secret cost, the record status and the path on this board, once, and logs the start
/// line (docs/design/esp-ecc-blinding.md, Per consumer and Record and lookup). Each OpenThread
/// image's `main` calls it after `radio.init` and before `node.init`, so before OpenThread's first
/// request. It reads the chip revision and, on the ESP32-H2, `EFUSE_ECC_FORCE_CONST_TIME`, and on
/// the H2 resolves the default's value (`hal.ecc.image_policy`). Does nothing in the KAT image or
/// an image without secret service.
pub fn start() void {
    if (comptime options.kat or !options.secret) return;
    if (started) return;
    started = true;
    const value = ecc.image_policy();
    const selected: ?binding.Policy = if (ecc.secret_options.secret_policy) |explicit| to_binding(explicit) else null;
    const revision = ecc.chip_revision();
    const board: binding.Board = .{
        .chip = binding_chip,
        .revision = @as(u16, revision.major) * 100 + revision.minor,
        .force_const_time = ecc.force_const_time(),
    };
    const selection = binding.select(candidates, selected, to_binding(value), board);
    secret_max_us = selection.secret_max_us;
    secret_qualified = selection.qualified;
    runs_image_value = routes_policy and selection.runs == to_binding(value);

    var buf: [binding.line_max]u8 = undefined;
    const line = binding.start_line(&buf, selected, to_binding(value), to_binding(ecc.runs_as(to_hal(selection.runs))), chip_name, revision.major, revision.minor, selection);
    switch (line.level) {
        .info => log.info("{s}", .{line.text}),
        .warn => log.warn("{s}", .{line.text}),
    }
    if (binding.mismatch_line(&buf, selection, board)) |text| log.warn("{s}", .{text});
    if (selected != null and selection.runs != to_binding(value) and value != .none) ecc.log_unsupported_revision(value, .openthread);
}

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

    /// The secret call: the qualification image's configuration, or the path `start` chose,
    /// `hal.ecc.multiply_secret` for the image's own value and `hal.ecc.multiply_blinded` where
    /// OpenThread runs `blinded` in its place (and before `start`).
    pub fn multiply_blinded(scalar: *const [32]u8, point: *const [64]u8, rng: Rng, out: *[64]u8) ecc.SecretError!void {
        if (comptime selectable) switch (config) {
            .blinded => {},
            .blinded_secure => return ecc.multiply_blinded_security_mode(scalar, point, rng, out),
            // Nothing is drawn: the engine is given the scalar.
            .secure_only => return ecc.multiply_secure_only(scalar, point, out),
        };
        if (comptime routes_policy) if (runs_image_value) return ecc.multiply_secret(scalar, point, rng, out);
        return ecc.multiply_blinded(scalar, point, rng, out);
    }

    pub const revision = chip_revision;
};

fn run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, rng: provider.Rng) ?provider.Failure {
    if (comptime options.kat) if (kat_run) |wrapper| return wrapper(out, scalar, point, secrecy, rng);
    return deployed_run(out, scalar, point, secrecy, rng);
}

/// Whether the deployed path serves `secret` requests: the binding binds secret service, on every
/// key but Debug, and this is not the KAT image, whose binding holds a test cost for its wrappers
/// and whose own path stays the public one it qualifies.
pub const serves_secret = !options.kat and options.secret;

/// An RNG for a caller that makes `public` requests only; a `secret` request given it fails
/// closed with `MBEDTLS_ERR_ECP_RANDOM_FAILED`.
pub const no_rng: provider.Rng = .{ .call = null, .context = null };

/// A request on the secret path (`Engine.multiply_blinded`), with `rng`, the request's RNG, for
/// any blinding, on every revision. An RNG failure keeps the RNG's status (`ecc_multiply.zig`,
/// `blinded_outcome_of`).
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
/// image `serves_secret`, and is declined without touching the accelerator otherwise; a `public`
/// request on a revision its entry was not measured on is declined before the engine is touched.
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
