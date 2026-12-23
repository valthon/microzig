//! `aes.zig` and `sha.zig` on engines that lose their state whenever interrupts
//! are unmasked (`crypto_engine_host.zig`). That the masked code is in RAM shows
//! only in a linked image.
const std = @import("std");
const microzig = @import("microzig");
const aes = @import("aes.zig");
const sha = @import("sha.zig");
const is_h2 = std.mem.eql(u8, microzig.config.chip_name, "ESP32-H2");

test "every AES mode has the engine for one block at a time" {
    const Aes = std.crypto.core.aes;
    var data: [64]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @truncate(i * 7);
    const key: [32]u8 = data[5..37].*;
    microzig.most_blocks = 0;
    inline for (.{ Aes.Aes128, Aes.Aes256 }) |Cipher| {
        const used = key[0 .. Cipher.key_bits / 8];
        var expected: [data.len]u8 = undefined;
        for (0..data.len / 16) |i| Cipher.initEnc(used.*).encrypt(expected[i * 16 ..][0..16], data[i * 16 ..][0..16]);
        for (std.enums.values(aes.Mode)) |mode| {
            var iv: [16]u8 = data[1..17].*;
            var sealed: [data.len]u8 = undefined;
            microzig.hold_parents(&.{.DS});
            try aes.crypt(used, mode, .encrypt, &iv, &data, &sealed);
            if (mode == .ecb) try std.testing.expectEqualSlices(u8, &expected, &sealed);
            iv = data[1..17].*;
            var opened: [data.len]u8 = undefined;
            try aes.crypt(used, mode, .decrypt, &iv, &sealed, &opened);
            try std.testing.expectEqualSlices(u8, &data, &opened);
            try std.testing.expect(!std.mem.eql(u8, &data, &sealed));
            try std.testing.expect(!microzig.has_key());
        }
    }
    try std.testing.expectEqual(1, microzig.most_blocks);
}

test "CFB128 vectors survive another user between the blocks" {
    const vectors = aes.cfb128_vectors;
    inline for (.{ "2b7e151628aed2a6abf7158809cf4f3c", "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4" }, vectors.ciphertext_hex) |key_hex, expected_hex| {
        var key: [key_hex.len / 2]u8 = undefined;
        _ = try std.fmt.hexToBytes(&key, key_hex);
        var expected: [vectors.plain.len]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expected, expected_hex);
        var iv: [16]u8 = undefined;
        for (&iv, 0..) |*byte, i| byte.* = @intCast(i);
        var out: [vectors.plain.len]u8 = undefined;
        try aes.crypt(&key, .cfb128, .encrypt, &iv, &vectors.plain, &out);
        try std.testing.expectEqualSlices(u8, &expected, &out);
        try std.testing.expectEqualSlices(u8, expected[expected.len - 16 ..], &iv);
    }
}

test "every SHA algorithm has the engine for one block at a time" {
    const Hash = std.crypto.hash;
    var data: [200]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @intCast(i);
    microzig.most_blocks = 0;
    inline for (.{ sha.Algorithm.sha1, .sha224, .sha256 }, .{ Hash.Sha1, Hash.sha2.Sha224, Hash.sha2.Sha256 }) |algorithm, Software| {
        for ([_]usize{ 0, 3, 55, 56, 63, 64, 65, 128, 183, 200 }) |len| {
            var expected: [Software.digest_length]u8 = undefined;
            Software.hash(data[0..len], &expected, .{});
            var actual: [Software.digest_length]u8 = undefined;
            microzig.hold_parents(if (is_h2) &.{ .DS, .HMAC, .ECDSA } else &.{ .DS, .HMAC });
            try sha.hash(algorithm, data[0..len], &actual);
            try std.testing.expectEqualSlices(u8, &expected, &actual);
        }
    }
    var software: Hash.sha2.Sha256 = .init(.{});
    var state = software.s;
    for (0..3) |i| {
        software.update(data[i * 64 ..][0..64]);
        try sha.sha256_block(&state, data[i * 64 ..][0..64]);
        try std.testing.expectEqualSlices(u32, &software.s, &state);
    }
    try std.testing.expectEqual(1, microzig.most_blocks);
}

test "an engine that never finishes leaves the IV and the state alone" {
    microzig.stuck = true;
    defer microzig.stuck = false;
    const zeros: [64]u8 = @splat(0);
    var iv: [16]u8 = @splat(3);
    var out: [64]u8 = undefined;
    try std.testing.expectError(error.Timeout, aes.crypt(zeros[0..16], .cbc, .encrypt, &iv, &zeros, &out));
    try std.testing.expect(std.mem.allEqual(u8, &iv, 3));
    try std.testing.expect(!microzig.has_key());
    var state: [8]u32 = @splat(5);
    try std.testing.expectError(error.Timeout, sha.sha256_block(&state, &zeros));
    try std.testing.expect(std.mem.allEqual(u32, &state, 5));
    try std.testing.expectError(error.Timeout, sha.hash(.sha1, &zeros, out[0..20]));
}
