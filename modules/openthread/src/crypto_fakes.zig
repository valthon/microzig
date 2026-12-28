const std = @import("std");
const provider = @import("provider.zig");
const P256 = std.crypto.ecc.P256;
const Fe = P256.Fe;

pub const Sha256 = provider.BlockSha256(block);
pub var sha_calls: usize = 0;
pub var sha_fault_at: ?usize = null;

fn block(state: *[8]u32, bytes: *const [64]u8) ?provider.Failure {
    sha_calls += 1;
    if (sha_fault_at == sha_calls) {
        state.* = @splat(0);
        return .hardware_fault;
    }
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.s = state.*;
    hash.update(bytes);
    state.* = hash.s;
    return null;
}

pub fn fatal() noreturn {
    @panic("unexpected fake cleanup failure");
}

pub const steps: provider.Steps = .{
    .double_jac = double,
    .add_mixed = add,
    .normalize_jac = normalize,
};
pub const multiply: provider.Multiply = .{ .run = multiply_point, .public_max_us = 1 };
/// Both modes and no generator terms, as the CC310 descriptor binds them.
const fake_cost: u32 = 1;
pub const multiply_without_generator: provider.Multiply = .{
    .run = multiply_point,
    .secret_max_us = &fake_cost,
    .public_max_us = 1,
    .generator = false,
};

pub var step_calls: usize = 0;
pub var step_failure: ?provider.Failure = null;
pub var step_fault_at: ?usize = null;
var whole_calls: usize = 0;
var unit_calls: usize = 0;
var mode_calls: std.EnumArray(provider.Secrecy, usize) = .initFill(0);
pub var whole_failure: ?provider.Failure = null;
/// With a value, `whole_failure` applies only to the whole call of that count.
pub var whole_fault_at: ?usize = null;
var bad_output = false;

pub fn from_jac(p: *const provider.Jacobian) P256 {
    const z = Fe.fromBytes(p.z, .big) catch unreachable;
    if (z.isZero()) return P256.identityElement;
    const inverse = z.invert();
    return .{
        .x = (Fe.fromBytes(p.x, .big) catch unreachable).mul(inverse),
        .y = (Fe.fromBytes(p.y, .big) catch unreachable).mul(inverse.sq()),
        .z = z,
    };
}

pub fn to_jac(p: P256) provider.Jacobian {
    if (p.z.isZero()) return .{ .x = Fe.one.toBytes(.big), .y = Fe.one.toBytes(.big), .z = @splat(0) };
    return .{ .x = p.x.mul(p.z).toBytes(.big), .y = p.y.mul(p.z.sq()).toBytes(.big), .z = p.z.toBytes(.big) };
}

fn step_status() ?provider.Failure {
    step_calls += 1;
    if (step_fault_at) |index| {
        if (step_calls != index) return null;
    }
    return step_failure;
}

fn double(out: *provider.Jacobian, p: *const provider.Jacobian) ?provider.Failure {
    if (step_status()) |failure| return failure;
    out.* = to_jac(from_jac(p).dbl());
    return null;
}

fn add(out: *provider.Jacobian, p: *const provider.Jacobian, q: *const provider.Affine) ?provider.Failure {
    if (step_status()) |failure| return failure;
    const right = P256.fromSerializedAffineCoordinates(q.x, q.y, .big) catch unreachable;
    out.* = to_jac(from_jac(p).add(right));
    return null;
}

fn normalize(p: *provider.Jacobian) ?provider.Failure {
    if (step_status()) |failure| return failure;
    const coord = from_jac(p).affineCoordinates();
    p.* = .{ .x = coord.x.toBytes(.big), .y = coord.y.toBytes(.big), .z = Fe.one.toBytes(.big) };
    return null;
}

fn multiply_point(out: *provider.Affine, k: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, rng: provider.Rng) ?provider.Failure {
    whole_calls += 1;
    if (std.mem.readInt(u256, k, .big) == 1) unit_calls += 1;
    mode_calls.getPtr(secrecy).* += 1;
    switch (secrecy) {
        .public => std.debug.assert(rng.call == null and rng.context == null),
        .secret => {
            // A blinding factor, drawn before any hardware as a provider must.
            var factor: [32]u8 = undefined;
            const rc = rng.call.?(rng.context, &factor, factor.len);
            if (rc != 0) return .{ .rng_failed = rc };
        },
    }
    if (whole_fault_at == null or whole_fault_at == whole_calls) {
        if (whole_failure) |failure| return failure;
    }
    if (bad_output) {
        out.* = .{ .x = @splat(0), .y = @splat(0) };
        return null;
    }
    const input = P256.fromSerializedAffineCoordinates(point.x, point.y, .big) catch return .invalid_input;
    const output = (input.mul(k.*, .big) catch return .invalid_input).affineCoordinates();
    out.* = .{ .x = output.x.toBytes(.big), .y = output.y.toBytes(.big) };
    return null;
}

export fn microzig_test_ecc_calls() usize {
    return whole_calls + step_calls;
}

/// Whole multiplications by one, which a linear combination in `ecp.c` never needs.
export fn microzig_test_ecc_unit_calls() usize {
    return unit_calls;
}

export fn microzig_test_whole_calls() usize {
    return whole_calls;
}

export fn microzig_test_step_calls() usize {
    return step_calls;
}

export fn microzig_test_whole_mode_calls(is_public: c_int) usize {
    return mode_calls.get(if (is_public != 0) .public else .secret);
}

/// Applies the failure `microzig_test_ecc_failure` sets to the next whole
/// call only.
export fn microzig_test_whole_failure_next() void {
    whole_fault_at = whole_calls + 1;
}

/// `invalid_input` from the step call and the whole call `calls` from now.
export fn microzig_test_invalid_after(calls: usize) void {
    step_failure = .invalid_input;
    step_fault_at = step_calls + calls;
    whole_failure = .invalid_input;
    whole_fault_at = whole_calls + calls;
}

export fn microzig_test_ecc_failure(which: c_uint) void {
    whole_failure = null;
    whole_fault_at = null;
    step_failure = null;
    step_fault_at = null;
    bad_output = false;
    switch (which) {
        0 => {},
        1 => step_failure = .unavailable,
        2 => step_failure = .hardware_fault,
        3 => whole_failure = .hardware_fault,
        4 => bad_output = true,
        5 => whole_failure = .{ .rng_failed = -123 },
        6 => whole_failure = .invalid_input,
        7 => whole_failure = .unavailable,
        else => unreachable,
    }
}
