//! Math functions absent from compiler-rt. Keep compiler-rt's exports as their sole definitions.
//! Weak, so that an image which also links a full libm keeps that one.
const std = @import("std");

comptime {
    @export(&asinf, .{ .name = "asinf", .linkage = .weak });
    @export(&atan2f, .{ .name = "atan2f", .linkage = .weak });
    @export(&powf, .{ .name = "powf", .linkage = .weak });
}

fn asinf(x: f32) callconv(.c) f32 {
    return std.math.asin(x);
}

fn atan2f(y: f32, x: f32) callconv(.c) f32 {
    return std.math.atan2(y, x);
}

fn powf(x: f32, y: f32) callconv(.c) f32 {
    return std.math.pow(f32, x, y);
}

test "C math entry points agree with std.math including exceptional inputs" {
    const values = [_]f32{ -std.math.inf(f32), -2, -1, -0.5, -0.0, 0, 0.5, 1, 2, std.math.inf(f32), std.math.nan(f32) };
    for (values) |x| {
        try same(std.math.asin(x), asinf(x));
        for (values) |y| {
            try same(std.math.atan2(y, x), atan2f(y, x));
            try same(std.math.pow(f32, x, y), powf(x, y));
        }
    }
}

fn same(expected: f32, actual: f32) !void {
    if (std.math.isNan(expected)) {
        try std.testing.expect(std.math.isNan(actual));
    } else {
        try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(actual)));
    }
}
