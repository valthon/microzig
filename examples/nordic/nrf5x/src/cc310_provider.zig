//! Synchronous OpenThread adapter for the image's CC310 point and HASH engines.
const std = @import("std");
const microzig = @import("microzig");
const provider = @import("openthread").crypto_provider;
const options = @import("thread_crypto_options");
const kat = @import("selftest/cc310_kat.zig");
const whole = @import("cc310_multiply.zig");
const cc310 = microzig.hal.cc310;
const PointCalls = @import("selftest/coex_pass.zig").PointCalls;

/// Completed hardware calls since the bench loop last closed a pass.
pub var pass_calls: PointCalls = .{};

/// Clear before `init`, and in the KAT image while the KAT holds the counted state
/// (docs/design/nrf-cc310.md, Whole multiplication for OpenThread, Adapter states).
var initialized = false;

pub fn init() void {
    initialized = true;
}

/// The KAT's counted state: the flag clear, so every adapter function enters the KAT's wrapper.
pub fn set_counted(counted: bool) void {
    comptime std.debug.assert(options.kat);
    initialized = !counted;
}

pub fn is_deployed() bool {
    return initialized;
}

pub const Sha256 = provider.BlockSha256(block);
pub const steps: provider.Steps = .{
    .double_jac = double_jac,
    .add_mixed = add_mixed,
    .normalize_jac = normalize_jac,
};

/// The descriptor's whole multiplication: null when the image's binding holds no mode. The
/// secret cost does not depend on the board, so it is fixed at build (`whole_multiply_binding.zig`
/// refuses a zero cost in the record).
pub const multiply: ?provider.Multiply = if (options.secret_max_us != null or options.public_max_us != null) .{
    .run = run,
    .secret_max_us = if (options.secret_max_us != null) &secret_max_us else null,
    .public_max_us = options.public_max_us,
    .generator = false,
} else null;

const secret_max_us: u32 = options.secret_max_us orelse 0;

pub fn bind_error(err: cc310.Error) provider.Failure {
    return switch (err) {
        error.Busy => .unavailable,
        error.HardwareFault => .hardware_fault,
    };
}

fn double_jac(out: *provider.Jacobian, p: *const provider.Jacobian) ?provider.Failure {
    if (!initialized) return if (options.kat) kat.double_jac(out, p) else .unavailable;
    cc310.p256.double_jac(@ptrCast(out), @ptrCast(p)) catch |err| return bind_error(err);
    if (comptime options.coex_qualification) pass_calls.hooks += 1;
    return null;
}

fn add_mixed(out: *provider.Jacobian, p: *const provider.Jacobian, q: *const provider.Affine) ?provider.Failure {
    if (!initialized) return if (options.kat) kat.add_mixed(out, p, q) else .unavailable;
    cc310.p256.add_mixed(@ptrCast(out), @ptrCast(p), @ptrCast(q)) catch |err| return bind_error(err);
    if (comptime options.coex_qualification) pass_calls.hooks += 1;
    return null;
}

fn normalize_jac(p: *provider.Jacobian) ?provider.Failure {
    if (!initialized) return if (options.kat) kat.normalize_jac(p) else .unavailable;
    cc310.p256.normalize_jac(@ptrCast(p)) catch |err| return bind_error(err);
    if (comptime options.coex_qualification) pass_calls.hooks += 1;
    return null;
}

/// The SHA-256 adapter; public so the KAT times the compression through it.
pub fn block(state: *[8]u32, input: *const [64]u8) ?provider.Failure {
    if (!initialized) return if (options.kat) kat.sha256_block(state, input) else .unavailable;
    cc310.hash.block(state, input) catch |err| return bind_error(err);
    return null;
}

fn run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, rng: provider.Rng) ?provider.Failure {
    if (!initialized) return if (options.kat) kat.whole_run(out, scalar, point, secrecy, rng) else .unavailable;
    const failure = deployed_run(out, scalar, point, secrecy, rng);
    if (comptime options.coex_qualification) {
        if (failure == null) switch (secrecy) {
            .secret => pass_calls.secret += 1,
            .public => pass_calls.public += 1,
        };
    }
    return failure;
}

const Whole = whole.Whole(cc310.p256, @import("cc310_job").Backend(cc310.p256).Job);

/// Steps 1 to 4 of `run` past the flag test: the draw, the start, the job and the wipe.
pub fn deployed_run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, rng: provider.Rng) ?provider.Failure {
    var scratch: Whole.Scratch = undefined;
    var result: [2][32]u8 = undefined;
    const outcome = Whole.multiply(&scratch, &result, scalar, @ptrCast(point), secrecy == .secret, rng);
    return switch (outcome) {
        .done => {
            out.* = .{ .x = result[0], .y = result[1] };
            return null;
        },
        .unavailable => .unavailable,
        .rng_failed => |status| .{ .rng_failed = status },
        .hardware_fault => .hardware_fault,
    };
}
