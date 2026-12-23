//! No wiring. Affine multiples of the FIPS 186-4 Appendix D generators.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const ecc = hal.ecc;
const selftest = @import("selftest_crypto.zig");
const Report = selftest.Report("ecc");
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
pub fn main() void {
    if (hal.compatibility.chip == .esp32_s31)
        Report.run(collect_s31)
    else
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
}

pub const s31_ecc_selftest = struct {
    pub var force_timeout = false;
    var maxima: [2][3]usize = @splat(@splat(0));
    var limit: usize = 0;

    pub fn poll_done(curve: ecc.Curve, multiply: bool, secure: bool, polls: usize, poll_limit: usize) void {
        if (force_timeout) return;
        const operation: usize = if (secure) 2 else if (multiply) 1 else 0;
        const max = &maxima[@backingInt(curve)][operation];
        max.* = @max(max.*, polls);
        limit = poll_limit;
    }
};

fn collect_s31(report: *Report) std.Io.Writer.Error!void {
    try selftest.at_s31_clock_extremes(report, measure_s31);
    // At the restored clock: the whole poll limit takes minutes at the slowest one.
    s31_ecc_selftest.force_timeout = true;
    const timed_out = if (ecc.multiply_constant_latency(.p256, @as([31]u8, @splat(0)) ++ [1]u8{2}, generator(.p256))) |_|
        false
    else |err|
        err == error.Timeout;
    s31_ecc_selftest.force_timeout = false;
    try report.record("p256_multiply_constant_latency_timeout", .{}, timed_out);
    try secure_known_answers(report);
}

fn secure_known_answers(report: *Report) std.Io.Writer.Error!void {
    const scalar192 = @as([23]u8, @splat(0)) ++ [1]u8{2};
    const expected192: ecc.Point(.p192) = .{
        .x = hex("dafebf5828783f2ad35534631588a3f629a70fb16982a888"),
        .y = hex("dd6bda0d993da0fa46b27bbc141b868f59331afa5c7e93ab"),
    };
    const ok192 = if (ecc.multiply_constant_latency(.p192, scalar192, generator(.p192))) |point|
        same(.p192, point, expected192)
    else |_|
        false;
    try report.record("p192_multiply_constant_latency_known_answer", .{}, ok192);

    const scalar256 = @as([31]u8, @splat(0)) ++ [1]u8{2};
    const expected256 = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        break :blk std.crypto.ecc.P256.basePoint.dbl().toUncompressedSec1();
    };
    const ok256 = if (ecc.multiply_constant_latency(.p256, scalar256, generator(.p256))) |point|
        std.mem.eql(u8, &point.x, expected256[1..33]) and std.mem.eql(u8, &point.y, expected256[33..65])
    else |_|
        false;
    try report.record("p256_multiply_constant_latency_software_reference", .{}, ok256);
}

fn measure_s31(report: *Report) std.Io.Writer.Error!void {
    const stats = s31_ecc_selftest;
    stats.maxima = @splat(@splat(0));
    try collect(report);
    try secure_known_answers(report);
    for ([_][]const u8{ "p192", "p256" }, stats.maxima) |curve, maxima| {
        for ([_][]const u8{ "verify", "multiply", "multiply_constant_latency" }, maxima) |operation, max| {
            try report.record_polls("{s}_{s}", .{ curve, operation }, max, stats.limit);
        }
    }
}
