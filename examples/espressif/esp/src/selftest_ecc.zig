//! No wiring. Affine multiples of the FIPS 186-4 Appendix D generators.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const ecc = hal.ecc;
const selftest = @import("selftest_crypto.zig");
const Report = selftest.Report("ecc");
const P256 = std.crypto.ecc.P256;
pub const panic = microzig.panic;
pub const std_options = selftest.std_options;
comptime {
    _ = microzig.export_startup();
}
fn hex(comptime text: []const u8) [text.len / 2]u8 {
    return comptime blk: {
        var result: [text.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&result, text) catch unreachable;
        break :blk result;
    };
}
fn generator(comptime curve: ecc.Curve) ecc.Point(curve) {
    return if (curve == .p192) .{
        .x = hex("188da80eb03090f67cbf20eb43a18800f4ff0afd82ff1012"),
        .y = hex("07192b95ffc8da78631011ed6b24cdd573f977a11e794811"),
    } else .{
        .x = hex("6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296"),
        .y = hex("4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"),
    };
}
fn same(comptime curve: ecc.Curve, a: ecc.Point(curve), b: ecc.Point(curve)) bool {
    return std.mem.eql(u8, &a.x, &b.x) and std.mem.eql(u8, &a.y, &b.y);
}

fn expect_unsupported_revision() bool {
    if (comptime hal.compatibility.chip != .esp32_h2) return false;
    const rev = hal.efuse.revision();
    return rev.major == 0 or (rev.major == 1 and rev.minor < 2);
}

fn check_multiply(comptime curve: ecc.Curve, scalar_value: @Int(.unsigned, curve.byte_length() * 8), expected: ecc.Point(curve)) !bool {
    var scalar: [curve.byte_length()]u8 = undefined;
    std.mem.writeInt(@TypeOf(scalar_value), &scalar, scalar_value, .big);
    const actual = try ecc.multiply(curve, scalar, generator(curve));
    if (!same(curve, actual, expected) or !try ecc.verify(curve, actual)) return false;
    if (curve != .p256) return true;
    if (ecc.multiply_constant_latency(.p256, scalar, generator(.p256))) |secure| {
        return !expect_unsupported_revision() and same(.p256, actual, secure);
    } else |err| {
        if (err != error.UnsupportedRevision) return err;
        return expect_unsupported_revision();
    }
}
fn check_verification(comptime curve: ecc.Curve) !bool {
    const zero: [curve.byte_length()]u8 = @splat(0);
    const g = generator(curve);
    var invalid = ecc.Point(curve){ .x = zero, .y = zero };
    invalid.x[invalid.x.len - 1] = 1;
    invalid.y[invalid.y.len - 1] = 1;
    if (!try ecc.verify(curve, g) or try ecc.verify(curve, invalid)) return false;
    var scalar = zero;
    scalar[scalar.len - 1] = 2;
    if (ecc.multiply(curve, scalar, invalid)) |_| return false else |err| {
        if (err != error.InvalidPoint) return err;
    }
    if (curve == .p256) {
        if (ecc.multiply_constant_latency(.p256, scalar, invalid)) |_| return false else |err| {
            const expected = if (expect_unsupported_revision()) error.UnsupportedRevision else error.InvalidPoint;
            if (err != expected) return err;
        }
    }
    if (ecc.multiply(curve, zero, g)) |_| return false else |err| {
        if (err != error.InvalidScalar) return err;
    }
    const order = if (curve == .p192) hex("ffffffffffffffffffffffff99def836146bc9b1b4d22831") else hex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551");
    if (ecc.multiply(curve, order, g)) |_| return false else |err| {
        if (err != error.InvalidScalar) return err;
    }
    invalid = g;
    invalid.x = @splat(0xff);
    return !try ecc.verify(curve, invalid);
}

/// A scalar of one gives the point itself, and is no way around the check of the point.
fn check_one(comptime curve: ecc.Curve) bool {
    var one: [curve.byte_length()]u8 = @splat(0);
    one[one.len - 1] = 1;
    const g = generator(curve);
    var invalid = g;
    invalid.y[invalid.y.len - 1] ^= 1;
    if (ecc.multiply(curve, one, invalid)) |_| return false else |err| if (err != error.InvalidPoint) return false;
    return same(curve, ecc.multiply(curve, one, g) catch return false, g);
}

/// The accelerator against software, for the scalar on the point, and what it gave when they differ.
fn check_product(report: *Report, comptime name: []const u8, scalar_value: u256, point: P256) std.Io.Writer.Error!void {
    var scalar: [32]u8 = undefined;
    std.mem.writeInt(u256, &scalar, scalar_value, .big);
    const input = affine(point);
    // Only the point at infinity and a scalar of zero are refused, and no caller passes either.
    const expected = affine(point.mul(scalar, .big) catch unreachable);
    const actual = ecc.multiply(.p256, scalar, input) catch |err| {
        try report.output.print("ecc p256_{s}: {t}\r\n", .{ name, err });
        return report.record("p256_{s}", .{name}, false);
    };
    if (!same(.p256, actual, expected))
        try report.output.print("ecc p256_{s}: x {x} y {x}\r\n", .{ name, actual.x, actual.y });
    const secure = ecc.multiply_constant_latency(.p256, scalar, input);
    const secure_ok = if (secure) |product|
        !expect_unsupported_revision() and same(.p256, product, expected)
    else |err|
        err == error.UnsupportedRevision and expect_unsupported_revision();
    try report.record("p256_{s}", .{name}, same(.p256, actual, expected) and secure_ok);
}

fn affine(point: P256) ecc.Point(.p256) {
    const sec1 = point.toUncompressedSec1();
    return .{ .x = sec1[1..33].*, .y = sec1[33..65].* };
}

/// The point of the curve with the least x coordinate from `from` up.
fn low_x(from: u8) P256 {
    var x = from;
    while (true) : (x += 1) {
        var sec1: [33]u8 = @splat(0);
        sec1[0] = 2;
        sec1[32] = x;
        return P256.fromSec1(&sec1) catch continue;
    }
}

/// Products of products, as a key exchange makes them.
fn check_chain() bool {
    var random = std.Random.DefaultPrng.init(1);
    var expected = P256.basePoint;
    var actual = affine(expected);
    for (0..16) |_| {
        var scalar: [32]u8 = undefined;
        random.random().bytes(&scalar);
        scalar[0] &= 0x7f; // below the order
        expected = expected.mul(scalar, .big) catch return false;
        actual = ecc.multiply(.p256, scalar, actual) catch return false;
        if (!same(.p256, actual, affine(expected))) return false;
    }
    return true;
}

pub fn main() void {
    Report.run(collect);
}

fn collect(report: *Report) std.Io.Writer.Error!void {
    inline for (.{ ecc.Curve.p192, ecc.Curve.p256 }) |curve| {
        try report.record("{s}_verify", .{@tagName(curve)}, check_verification(curve) catch false);
    }
    // Affine coordinates computed over the corresponding prime field.
    try report.record("p192_double", .{}, check_multiply(.p192, 2, .{
        .x = hex("dafebf5828783f2ad35534631588a3f629a70fb16982a888"),
        .y = hex("dd6bda0d993da0fa46b27bbc141b868f59331afa5c7e93ab"),
    }) catch false);
    try report.record("p256_double", .{}, check_multiply(.p256, 2, .{
        .x = hex("7cf27b188d034f7e8a52380304b51ac3c08969e277f21b35a60b48fc47669978"),
        .y = hex("07775510db8ed040293d9ac69f7430dbba7dade63ce982299e04b79d227873d1"),
    }) catch false);
    try report.record("p256_scalar_12345678", .{}, check_multiply(.p256, 0x12345678, .{
        .x = hex("e40245b7de085c2604aa63f2e80b72cc80fa7c46891628a4271b5ff88e2131ca"),
        .y = hex("af653a90244e3ae05851dd2b1295d4369205a3819f1b5e6913d42e315d16f8e2"),
    }) catch false);
    // Every scalar word used by each curve is distinct and nonzero.
    try report.record("p192_full_scalar", .{}, check_multiply(.p192, 0x01234567_89abcdef_fedcba98_76543210_0f1e2d3c_4b5a6978, .{
        .x = hex("5c4b451864e1f08ac3c42338319e1e259fb65fc179b75f59"),
        .y = hex("d1e01ceff2e6883ca9cd32a9e86528dd85438422e6b3a381"),
    }) catch false);
    try report.record("p256_full_scalar", .{}, check_multiply(.p256, 0x01234567_89abcdef_fedcba98_76543210_0f1e2d3c_4b5a6978_8796a5b4_c3d2e1f0, .{
        .x = hex("bab47346ed163f061ac6d2191c3deea7bd5070ca32f929656837d6ba05d64b27"),
        .y = hex("c14cf0f1f6041d29ee085d4a6a2b9df4665a45cdb50ec7dbf89f6130b49c8aed"),
    }) catch false);
    const order = P256.scalar.field_order;
    const other = P256.basePoint.mul(@as([31]u8, @splat(0)) ++ [_]u8{7}, .big) catch unreachable;
    try report.record("p192_one", .{}, check_one(.p192));
    try report.record("p256_one", .{}, check_one(.p256));
    try check_product(report, "generator_by_1", 1, .basePoint);
    try check_product(report, "point_by_1", 1, other);
    try check_product(report, "point_by_2", 2, other);
    try check_product(report, "point_by_3", 3, other);
    try check_product(report, "point_by_one_word", 0xffff_ffff, other);
    try check_product(report, "point_by_high_bit", 1 << 255, other);
    try check_product(report, "point_by_order_less_2", order - 2, other);
    try check_product(report, "point_by_order_less_1", order - 1, other);
    try check_product(report, "zero_x_by_full_scalar", order / 3, low_x(0));
    try check_product(report, "small_x_by_full_scalar", order / 3, low_x(1));
    try report.record("p256_chain", .{}, check_chain());
}
