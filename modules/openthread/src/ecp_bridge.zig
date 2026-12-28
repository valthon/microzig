const provider = @import("provider.zig");
const options = @import("openthread_options");
const selected = provider.selected;
const checks = @import("ecp_checks.zig");

comptime {
    if ((selected.p256.steps != null) != options.crypto_steps or
        (selected.p256.multiply != null) != options.crypto_multiply)
        @compileError("OpenThread ECP metadata does not match the image provider");
    if (selected.p256.multiply) |multiply| {
        if (multiply.secret_max_us == null and multiply.public_max_us == null)
            @compileError("OpenThread whole multiplication requires a supported secrecy mode");
        if (multiply.public_max_us == 0)
            @compileError("OpenThread whole multiplication requires a nonzero measured public cost");
    }
    if ((options.crypto_steps or options.crypto_multiply) and (selected.fatal == null or selected.diagnostics == null))
        @compileError("OpenThread hardware providers require a fatal callback and diagnostics storage");
}

// Status values are shared with ecp_provider.h.
fn status(failure: ?provider.Failure, rng_error: ?*c_int) c_int {
    return switch (failure orelse return 0) {
        .unavailable => 1,
        .hardware_fault => 2,
        .rng_failed => |code| if (rng_error) |out| blk: {
            out.* = code;
            break :blk 3;
        } else 2,
        .invalid_input => -0x4f80, // MBEDTLS_ERR_ECP_BAD_INPUT_DATA
        .cleanup_failed => {
            provider.record_fault(.p256);
            if (selected.fatal) |fatal| fatal() else unreachable;
        },
    };
}

/// The P-256 route setting, to time the step route against the whole route
/// (`crypto_reference` only). At `steps` the mode query answers that no mode is bound.
pub const Route = enum { whole, steps };
var route: Route = .whole;

/// Written between calls, never inside one.
pub fn set_route(setting: Route) void {
    if (!options.crypto_reference) @compileError("the ECP route setting needs crypto_reference");
    route = setting;
}

// Bits shared with ecp_provider.h.
const bound: c_int = 1;
const takes_generator: c_int = 2;

export fn microzig_ecp_has_multiply(is_public: c_int) c_int {
    const multiply = selected.p256.multiply orelse return 0;
    if (options.crypto_reference and route == .steps) return 0;
    // Whether a mode is bound, which no provider's start changes; never the secret cost's value.
    const mode_bound = if (is_public != 0) multiply.public_max_us != null else multiply.secret_max_us != null;
    if (!mode_bound) return 0;
    return bound | if (multiply.generator) takes_generator else 0;
}

export fn microzig_ecp_handle_fault() c_int {
    provider.record_fault(.p256);
    if (selected.fault_policy.p256 == .fail) return 0;
    provider.record_retry(.p256);
    return 1;
}

export fn microzig_ecp_multiply(
    out: *provider.Affine,
    scalar: *const provider.Scalar,
    point: *const provider.Affine,
    is_public: c_int,
    rng: @FieldType(provider.Rng, "call"),
    rng_ctx: ?*anyopaque,
    rng_error: *c_int,
) c_int {
    const multiply = selected.p256.multiply orelse return 1;
    const rc = status(multiply.run(out, scalar, point, if (is_public != 0) .public else .secret, .{
        .call = rng,
        .context = rng_ctx,
    }), rng_error);
    if (rc != 0) return rc;
    // The result is a product of the scalar, so its curve check is p256-ct's
    // constant-time arithmetic, not Mbed TLS's public-key check. Only the
    // verdict, a fault when false, is branched on.
    return if (checks.valid_affine(&out.x, &out.y)) 0 else 2;
}

/// The curve equation of a point term, in the same constant-time arithmetic.
/// The dispatcher has replaced a coordinate at or above p by zero, and combines
/// the answer with its own range and Z checks (`read_point` in ecp_provider.c).
export fn microzig_ecp_on_curve(point: *const provider.Affine) c_int {
    return @intFromBool(checks.valid_affine(&point.x, &point.y));
}

fn valid_jacobian(point: *const provider.Jacobian) bool {
    return checks.valid_jacobian(&point.x, &point.y, &point.z);
}

export fn microzig_steps_double(out: *provider.Jacobian, input: *const provider.Jacobian) c_int {
    const steps = selected.p256.steps orelse return 1;
    const rc = status(steps.double_jac(out, input), null);
    if (rc != 0) return rc;
    return if (valid_jacobian(out)) 0 else 2;
}

export fn microzig_steps_add(out: *provider.Jacobian, input: *const provider.Jacobian, point: *const provider.Affine) c_int {
    const steps = selected.p256.steps orelse return 1;
    const rc = status(steps.add_mixed(out, input, point), null);
    if (rc != 0) return rc;
    return if (valid_jacobian(out)) 0 else 2;
}

export fn microzig_steps_normalize(point: *provider.Jacobian) c_int {
    const steps = selected.p256.steps orelse return 1;
    const rc = status(steps.normalize_jac(point), null);
    if (rc != 0) return rc;
    return if (checks.valid_normalized(&point.x, &point.y, &point.z)) 0 else 2;
}
