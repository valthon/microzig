//! No wiring. Hardware results compared with Zig's software SHA (FIPS 180-4).
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const selftest = @import("selftest_crypto.zig");
const Report = selftest.Report("sha");
pub const panic = microzig.panic;
pub const std_options = selftest.std_options;
comptime {
    _ = microzig.export_startup();
}
pub fn main() void {
    Report.run(collect);
}

fn collect(report: *Report) std.Io.Writer.Error!void {
    // At 183 bytes even the final padded block has 16 distinct words.
    const data: [183]u8 = comptime blk: {
        var bytes: [183]u8 = undefined;
        for (&bytes, 0..) |*byte, i| byte.* = @intCast(i);
        break :blk bytes;
    };
    @setEvalBranchQuota(100_000);
    if (hal.compatibility.chip != .esp32_c3) {
        inline for (.{ 0, 55, 56, 63, 64, 65, 127, 128, 129, 183 }) |len| {
            var expected: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data[0..len], &expected, .{});
            const ok = if (stream(data[0..len])) |digest| std.mem.eql(u8, &expected, &digest) else |_| false;
            try report.record("sha256_stream_{d}", .{len}, ok);
        }
    }
    inline for (.{ hal.sha.Algorithm.sha1, hal.sha.Algorithm.sha224, hal.sha.Algorithm.sha256 }) |algorithm| {
        const Software = switch (algorithm) {
            .sha1 => std.crypto.hash.Sha1,
            .sha224 => std.crypto.hash.sha2.Sha224,
            .sha256 => std.crypto.hash.sha2.Sha256,
        };
        inline for (.{ "", "abc", data[0..55], data[0..56], data[0..63], data[0..64], data[0..129], &data }) |input| {
            const expected = comptime blk: {
                var digest: [Software.digest_length]u8 = undefined;
                Software.hash(input, &digest, .{});
                break :blk digest;
            };
            var actual = selftest.inverted(expected);
            const ok = if (hal.sha.hash(algorithm, input, &actual)) |_| std.mem.eql(u8, &expected, &actual) else |_| false;
            try report.record("{s}_{d}", .{ @tagName(algorithm), input.len }, ok);
        }
    }
}

fn stream(data: []const u8) error{Timeout}![32]u8 {
    var state = std.crypto.hash.sha2.Sha256.init(.{}).s;
    var rest = data;
    while (rest.len >= 64) : (rest = rest[64..]) {
        try hal.sha.sha256_block(&state, rest[0..64]);
        // Interleave an unrelated operation before resuming.
        var other: [20]u8 = undefined;
        hal.sha.hash(.sha1, "interleaved", &other) catch return error.Timeout;
    }
    var tail: [64]u8 = @splat(0);
    @memcpy(tail[0..rest.len], rest);
    tail[rest.len] = 0x80;
    if (rest.len >= 56) {
        try hal.sha.sha256_block(&state, &tail);
        tail = @splat(0);
    }
    std.mem.writeInt(u64, tail[56..64], @as(u64, data.len) * 8, .big);
    try hal.sha.sha256_block(&state, &tail);
    var digest: [32]u8 = undefined;
    for (state, 0..) |word, i| std.mem.writeInt(u32, digest[i * 4 ..][0..4], word, .big);
    return digest;
}
