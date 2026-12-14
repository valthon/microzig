const std = @import("std");
const options = @import("openthread_options");

/// Declare `pub const openthread_crypto: openthread.Crypto` in the image
/// root and enable the corresponding build options on the dependency.
pub const Crypto = struct {
    pub const Point = struct { x: [32]u8, y: [32]u8 };
    pub const MultiplyError = error{ Busy, Timeout, InvalidScalar, InvalidPoint, UnsupportedRevision };

    sha256_block: ?*const fn (*[8]u32, *const [64]u8) error{Timeout}!void = null,
    p256_multiply: ?*const fn ([32]u8, Point) MultiplyError!Point = null,
};

const hooks: Crypto = if (@import("builtin").is_test)
    @import("crypto_test.zig").hooks
else
    @import("root").openthread_crypto;

comptime {
    if (options.sha256_block)
        @export(&sha256_block, .{ .name = "microzig_ot_sha256_block" });
    if (options.p256_multiply)
        @export(&p256_multiply, .{ .name = "microzig_ot_p256_multiply" });
}

fn sha256_block(state: *[8]u32, block: *const [64]u8) callconv(.c) void {
    const run = hooks.sha256_block orelse @compileError("enable sha256_block with an image SHA-256 hook");
    var candidate = state.*;
    if (run(&candidate, block)) {
        state.* = candidate;
    } else |_| {
        var sha = std.crypto.hash.sha2.Sha256.init(.{});
        sha.s = state.*;
        sha.update(block);
        state.* = sha.s;
    }
}

fn p256_multiply(k: *const [32]u8, x: *const [32]u8, y: *const [32]u8, out_x: *[32]u8, out_y: *[32]u8) callconv(.c) c_int {
    const run = hooks.p256_multiply orelse @compileError("enable p256_multiply with an image P-256 hook");
    const result = run(k.*, .{ .x = x.*, .y = y.* }) catch return -1;
    out_x.* = result.x;
    out_y.* = result.y;
    return 0;
}
