//! SP 800-38A Appendix F four-block known answers, both key widths, no wiring.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const cfb128_vectors = hal.aes.cfb128_vectors;
const selftest = @import("selftest_crypto.zig");
const Report = selftest.Report("aes");
pub const panic = microzig.panic;
pub const std_options = selftest.std_options;
comptime {
    _ = microzig.export_startup();
}
fn hex(comptime text: []const u8) [text.len / 2]u8 {
    return comptime blk: {
        var bytes: [text.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, text) catch unreachable;
        break :blk bytes;
    };
}
pub fn main() void {
    Report.run(collect);
}

fn collect(report: *Report) std.Io.Writer.Error!void {
    @setEvalBranchQuota(100_000);
    const plain = cfb128_vectors.plain;
    inline for (.{
        .{ hex("2b7e151628aed2a6abf7158809cf4f3c"), .{ "3ad77bb40d7a3660a89ecaf32466ef97f5d3d58503b9699de785895a96fdbaaf43b1cd7f598ece23881b00e3ed0306887b0c785e27e8ad3f8223207104725dd4", "7649abac8119b246cee98e9b12e9197d5086cb9b507219ee95db113a917678b273bed6b8e3c1743b7116e69e222295163ff1caa1681fac09120eca307586e1a7", "3b3fd92eb72dad20333449f8e83cfb4a7789508d16918f03f53c52dac54ed8259740051e9c5fecf64344f7a82260edcc304c6528f659c77866a510d9c1d6ae5e", "874d6191b620e3261bef6864990db6ce9806f66b7970fdff8617187bb9fffdff5ae4df3edbd5d35e5b4f09020db03eab1e031dda2fbe03d1792170a0f3009cee", "3b79424c9c0dd436bace9e0ed4586a4f32b9ded50ae3ba69d472e88267fb505270cbad1e257691f7c47c5038297edda32ff26d0ed19174096161ecc14086dd62", cfb128_vectors.ciphertext_hex[0] } },
        .{ hex("603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4"), .{ "f3eed1bdb5d2a03c064b5a7e3db181f8591ccb10d410ed26dc5ba74a31362870b6ed21b99ca6f4f9f153e7b1beafed1d23304b7a39f9f3ff067d8d8f9e24ecc7", "f58c4c04d6e5f1ba779eabfb5f7bfbd69cfc4e967edb808d679f777bc6702c7d39f23369a9d9bacfa530e26304231461b2eb05e2c39be9fcda6c19078c6a9d1b", "dc7e84bfda79164b7ecd8486985d38604febdc6740d20b3ac88f6ad82a4fb08d71ab47a086e86eedf39d1c5bba97c4080126141d67f37be8538f5a8be740e484", "601ec313775789a5b7a7f504bbf3d228f443e3ca4d62b59aca84e990cacaf5c52b0930daa23de94ce87017ba2d84988ddfc9c58db67aada613c2dd08457941a6", "dc1f1a8520a64db55fcc8ac554844e889700adc6e10c63cf2d8cd2d8ce668f3eb9191719c47444fb43bff9b9883c2cd051120402009f974998c89d195722a75b", cfb128_vectors.ciphertext_hex[1] } },
    }) |vector| {
        inline for (.{ .ecb, .cbc, .ofb, .ctr, .cfb8, .cfb128 }, vector[1]) |tag, expected_hex| {
            const mode: hal.aes.Mode = tag;
            const expected = comptime hex(expected_hex);
            const initial = if (mode == .ctr) hex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff") else hex("000102030405060708090a0b0c0d0e0f");
            // AES-128 CFB128 has an unchanged byte in block three. Its first two
            // blocks still test ciphertext feedback and expose every omitted write.
            const alias_len = if (mode == .cfb128 and vector[0].len == 16) 32 else plain.len;
            comptime {
                for (plain[0..alias_len], expected[0..alias_len]) |p, c| {
                    if (p == c) @compileError("in-place AES test must change every byte");
                }
            }
            inline for (.{ .encrypt, .decrypt }) |direction| {
                const input = if (direction == .decrypt) &expected else &plain;
                const wanted = if (direction == .decrypt) &plain else &expected;
                var iv = initial;
                var actual = selftest.inverted(wanted.*);
                const ok = if (hal.aes.crypt(&vector[0], mode, direction, &iv, input, &actual)) |_| std.mem.eql(u8, wanted, &actual) else |_| false;
                try report.record("{s}_{d}_{s}", .{ @tagName(mode), vector[0].len * 8, @tagName(direction) }, ok);

                iv = initial;
                var aliased = input[0..alias_len].*;
                const alias_ok = if (hal.aes.crypt(&vector[0], mode, direction, &iv, &aliased, &aliased)) |_| std.mem.eql(u8, wanted[0..alias_len], &aliased) else |_| false;
                try report.record("{s}_{d}_{s}_in_place", .{ @tagName(mode), vector[0].len * 8, @tagName(direction) }, alias_ok);
            }
        }
    }
    if (hal.compatibility.chip == .esp32_s31) try selftest.at_s31_clock_extremes(report, measure_s31);
}

pub const s31_aes_selftest = selftest.BlockMeasurement;

fn measure_s31(report: *Report) std.Io.Writer.Error!void {
    const stats = s31_aes_selftest;
    stats.max_polls = 0;
    const plain = cfb128_vectors.plain;
    const key = hex("2b7e151628aed2a6abf7158809cf4f3c");
    const initial = hex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff");
    const aes = std.crypto.core.aes.Aes128.initEnc(key);
    var iv = initial;

    var expected_block: [16]u8 = undefined;
    aes.encrypt(&expected_block, plain[0..16]);
    var block = selftest.inverted(expected_block);
    const block_ok = if (hal.aes.crypt(&key, .ecb, .encrypt, &iv, plain[0..16], &block)) |_|
        std.mem.eql(u8, &block, &expected_block)
    else |_|
        false;
    try stats.record(report, "ecb", 1, block_ok);

    var expected: [plain.len]u8 = undefined;
    std.crypto.core.modes.ctr(@TypeOf(aes), aes, &expected, &plain, initial, .big);
    var actual = selftest.inverted(expected);
    stats.force_timeout = true;
    const timed_out = if (hal.aes.crypt(&key, .ctr, .encrypt, &iv, &plain, &actual)) |_| false else |err| err == error.Timeout;
    stats.force_timeout = false;
    try stats.record(report, "ctr_timeout", 1, timed_out and std.mem.eql(u8, &iv, &initial));

    iv = initial;
    actual = selftest.inverted(expected);
    const recovered = if (hal.aes.crypt(&key, .ctr, .encrypt, &iv, &plain, &actual)) |_|
        std.mem.eql(u8, &actual, &expected)
    else |_|
        false;
    try stats.record(report, "ctr_after_timeout", plain.len / 16, recovered);
    try report.record_polls("aes_transform", .{}, stats.max_polls, stats.limit);
}
