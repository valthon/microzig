const std = @import("std");
const Crypto = @import("root.zig").Crypto;
const Sha256 = std.crypto.hash.sha2.Sha256;
const P256 = std.crypto.ecc.P256;

pub const hooks: Crypto = .{ .sha256_block = sha256_block, .p256_multiply = p256_multiply };

var sha_calls: usize = 0;
var sha_fail = false;
var ecc_calls: usize = 0;
var ecc_unit_calls: usize = 0;
var ecc_fail: ?Crypto.MultiplyError = null;

fn sha256_block(state: *[8]u32, block: *const [64]u8) error{Timeout}!void {
    sha_calls += 1;
    if (sha_fail) {
        state.* = @splat(0);
        return error.Timeout;
    }
    var sha = Sha256.init(.{});
    sha.s = state.*;
    sha.update(block);
    state.* = sha.s;
}

fn p256_multiply(k: [32]u8, point: Crypto.Point) Crypto.MultiplyError!Crypto.Point {
    ecc_calls += 1;
    if (std.mem.readInt(u256, &k, .big) == 1) ecc_unit_calls += 1;
    if (ecc_fail) |err| return err;
    // `P256.mul` takes a scalar at or above the group order, which `hal.ecc` refuses.
    P256.scalar.rejectNonCanonical(k, .big) catch return error.InvalidScalar;
    const input = P256.fromSerializedAffineCoordinates(point.x, point.y, .big) catch return error.InvalidPoint;
    const output = (input.mul(k, .big) catch return error.InvalidScalar).toUncompressedSec1();
    return .{ .x = output[1..33].*, .y = output[33..65].* };
}

extern fn mbedtls_sha256(input: [*]const u8, length: usize, output: *[32]u8, sha224: c_int) c_int;

test "Mbed TLS SHA-256 uses the image hook and falls back without using partial state" {
    var data: [130]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @intCast(i);
    for ([_]bool{ false, true }) |fail| {
        sha_fail = fail;
        defer sha_fail = false;
        for ([_]usize{ 0, 1, 55, 56, 63, 64, 65, 127, 128, 129, 130 }) |len| {
            var expected: [32]u8 = undefined;
            Sha256.hash(data[0..len], &expected, .{});
            var actual: [32]u8 = undefined;
            const calls = sha_calls;
            try std.testing.expectEqual(0, mbedtls_sha256(&data, len, &actual, 0));
            try std.testing.expectEqual((len + 8) / 64 + 1, sha_calls - calls);
            try std.testing.expectEqual(expected, actual);
        }
    }
}

export fn microzig_test_ecc_calls() usize {
    return ecc_calls;
}

/// Multiplications by one, which a linear combination in `ecp.c` never makes.
export fn microzig_test_ecc_unit_calls() usize {
    return ecc_unit_calls;
}

export fn microzig_test_ecc_failure(which: c_uint) void {
    ecc_fail = switch (which) {
        0 => null,
        1 => error.Busy,
        2 => error.Timeout,
        3 => error.InvalidScalar,
        4 => error.InvalidPoint,
        5 => error.UnsupportedRevision,
        else => unreachable,
    };
}

extern fn microzig_test_ecp_allocator() c_int;
extern fn microzig_test_ecp_routes() c_int;
extern fn microzig_test_ecp_fallbacks() c_int;
extern fn microzig_test_ecp_combinations() c_int;
extern fn microzig_test_ecp_scalar_range() c_int;

test "Mbed TLS routes EC-JPAKE, ECDSA, PK and ECP calls to the image hook" {
    try std.testing.expectEqual(0, microzig_test_ecp_allocator());
    try std.testing.expectEqual(0, microzig_test_ecp_routes());
}

test "Mbed TLS linear combinations leave the scalars it needs no multiplication for to software" {
    try std.testing.expectEqual(0, microzig_test_ecp_allocator());
    try std.testing.expectEqual(0, microzig_test_ecp_combinations());
}

test "Mbed TLS ECP falls back for a scalar at or above the group order" {
    try std.testing.expectEqual(0, microzig_test_ecp_allocator());
    try std.testing.expectEqual(0, microzig_test_ecp_scalar_range());
}

test "Mbed TLS ECP falls back for every hardware error and other curves" {
    try std.testing.expectEqual(0, microzig_test_ecp_allocator());
    try std.testing.expectEqual(0, microzig_test_ecp_fallbacks());
}
