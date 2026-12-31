//! The SHA-256 vectors and counts the ESP KAT image checks on the SHA accelerator (`sha_kat.zig`),
//! with nothing from the target, so that the host tests below can check them against `std`.
const std = @import("std");

/// The longest message of the padding check: every message length from 0 to this one, which
/// covers each place the length field can fall in the last one or two blocks.
pub const padding_max = 129;

/// Blocks the compression runs for a message of `len` bytes: the full blocks, then the padding's
/// one or two (FIPS 180-4 §5.1.1: a 1 bit, zeros, and a 64-bit length).
pub fn blocks_for(len: usize) usize {
    return (len + 9 + 63) / 64;
}

/// A message's bytes for the padding and retry checks.
pub fn fill(buffer: []u8) void {
    for (buffer, 0..) |*byte, index| byte.* = @truncate(index *% 7 +% 1);
}

pub const Hmac = struct {
    name: []const u8,
    key: []const u8,
    data: []const u8,
    /// The case's output, truncated where the RFC truncates it.
    mac: []const u8,
};

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    return comptime bytes: {
        var result: [text.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&result, text) catch unreachable;
        break :bytes result;
    };
}

fn repeat(comptime byte: u8, comptime len: usize) [len]u8 {
    return @splat(byte);
}

fn counting(comptime first: u8, comptime len: usize) [len]u8 {
    var result: [len]u8 = undefined;
    for (&result, 0..) |*byte, index| byte.* = first + index;
    return result;
}

/// RFC 4231 §4.2 to §4.8, HMAC-SHA-256.
pub const hmac_cases = [_]Hmac{
    .{ .name = "rfc4231_1", .key = &repeat(0x0b, 20), .data = "Hi There", .mac = &hex("b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7") },
    .{ .name = "rfc4231_2", .key = "Jefe", .data = "what do ya want for nothing?", .mac = &hex("5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843") },
    .{ .name = "rfc4231_3", .key = &repeat(0xaa, 20), .data = &repeat(0xdd, 50), .mac = &hex("773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe") },
    .{ .name = "rfc4231_4", .key = &counting(0x01, 25), .data = &repeat(0xcd, 50), .mac = &hex("82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b") },
    .{ .name = "rfc4231_5", .key = &repeat(0x0c, 20), .data = "Test With Truncation", .mac = &hex("a3b6167473100ee06e0c796c2955552b") },
    .{ .name = "rfc4231_6", .key = &repeat(0xaa, 131), .data = "Test Using Larger Than Block-Size Key - Hash Key First", .mac = &hex("60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54") },
    .{
        .name = "rfc4231_7",
        .key = &repeat(0xaa, 131),
        .data = "This is a test using a larger than block-size key and a larger than block-size data. The key needs to be hashed before being used by the HMAC algorithm.",
        .mac = &hex("9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2"),
    },
};

pub const Hkdf = struct {
    name: []const u8,
    ikm: []const u8,
    salt: []const u8,
    info: []const u8,
    okm: []const u8,
};

/// RFC 5869 A.1 to A.3, the SHA-256 cases.
pub const hkdf_cases = [_]Hkdf{
    .{
        .name = "rfc5869_a1",
        .ikm = &repeat(0x0b, 22),
        .salt = &counting(0x00, 13),
        .info = &counting(0xf0, 10),
        .okm = &hex("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"),
    },
    .{
        .name = "rfc5869_a2",
        .ikm = &counting(0x00, 80),
        .salt = &counting(0x60, 80),
        .info = &counting(0xb0, 80),
        .okm = &hex("b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c59045a99cac7827271cb41c65e590e09da3275600c2f09b8367793a9aca3db71cc30c58179ec3e87c14c01d5c1f3434f1d87"),
    },
    .{
        .name = "rfc5869_a3",
        .ikm = &repeat(0x0b, 22),
        .salt = "",
        .info = "",
        .okm = &hex("8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8"),
    },
};

/// A message for the retry check and how it is fed: `parts` updates of equal length, the last
/// one taking the rest. The cases put blocks in one update, in several, and in a finish that
/// runs one or two blocks.
pub const Retry = struct { len: usize, parts: usize };

pub const retry_cases = [_]Retry{
    .{ .len = 64, .parts = 1 },
    .{ .len = 120, .parts = 1 },
    .{ .len = 200, .parts = 2 },
    .{ .len = 300, .parts = 3 },
};

pub const retry_max = 300;

/// The bounds of update `part` of a retry case.
pub fn part_bounds(case: Retry, part: usize) struct { start: usize, end: usize } {
    const size = case.len / case.parts;
    return .{ .start = part * size, .end = if (part + 1 == case.parts) case.len else (part + 1) * size };
}

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;

test "the HMAC vectors are std's HMAC-SHA-256" {
    for (hmac_cases) |case| {
        var mac: [HmacSha256.mac_length]u8 = undefined;
        HmacSha256.create(&mac, case.data, case.key);
        try std.testing.expectEqualSlices(u8, case.mac, mac[0..case.mac.len]);
    }
}

test "the HKDF vectors are std's HKDF-SHA-256" {
    for (hkdf_cases) |case| {
        var okm: [82]u8 = undefined;
        const prk = HkdfSha256.extract(case.salt, case.ikm);
        HkdfSha256.expand(okm[0..case.okm.len], case.info, prk);
        try std.testing.expectEqualSlices(u8, case.okm, okm[0..case.okm.len]);
    }
}

test "blocks_for counts the padding's second block where the length field does not fit" {
    try std.testing.expectEqual(1, blocks_for(0));
    try std.testing.expectEqual(1, blocks_for(55));
    try std.testing.expectEqual(2, blocks_for(56));
    try std.testing.expectEqual(2, blocks_for(64));
    try std.testing.expectEqual(2, blocks_for(119));
    try std.testing.expectEqual(3, blocks_for(120));
    try std.testing.expectEqual(3, blocks_for(129));
}

test "the retry cases cover a two-block finish and blocks in more than one update" {
    var two_block_finish = false;
    var blocks_in_later_update = false;
    for (retry_cases) |case| {
        try std.testing.expect(case.len <= retry_max);
        if (case.len % 64 >= 56) two_block_finish = true;
        var buffered: usize = 0;
        for (0..case.parts) |part| {
            const bounds = part_bounds(case, part);
            buffered += bounds.end - bounds.start;
            if (part > 0 and buffered >= 64) blocks_in_later_update = true;
            buffered %= 64;
        }
        try std.testing.expectEqual(case.len, part_bounds(case, case.parts - 1).end);
    }
    try std.testing.expect(two_block_finish and blocks_in_later_update);
}
