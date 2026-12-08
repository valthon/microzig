//! IEEE 802.15.4 CCM* forward transform for one MAC frame.
const std = @import("std");
const Radio = @import("../base/IEEE802154_Radio.zig");

pub const Error = error{ InvalidFrame, CounterExhausted };

pub fn mic_len(level: u3) usize {
    return switch (level) {
        1, 5 => 4,
        2, 6 => 8,
        3, 7 => 16,
        else => 0,
    };
}

pub fn check_counter(counter: u32) Error!void {
    if (counter == std.math.maxInt(u32)) return error.CounterExhausted;
}

pub const Nonce = struct {
    /// Sender's extended address, in wire order.
    extended: [8]u8,
    counter: u32,
    level: u3,

    /// IEEE §9.3.2: address and counter most significant octet first.
    pub fn encode(self: Nonce) Error![13]u8 {
        try check_counter(self.counter);
        var result: [13]u8 = undefined;
        for (self.extended, 0..) |byte, i| result[7 - i] = byte;
        std.mem.writeInt(u32, result[8..12], self.counter, .big);
        result[12] = self.level;
        return result;
    }
};

const Mac = struct {
    state: [16]u8,
    used: usize = 0,

    fn block(self: *Mac, cipher: anytype) !void {
        var encrypted: [16]u8 = undefined;
        try cipher.encrypt(&encrypted, &self.state);
        self.state = encrypted;
        self.used = 0;
    }

    fn add(self: *Mac, cipher: anytype, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len != 0) {
            const len = @min(16 - self.used, rest.len);
            for (self.state[self.used..][0..len], rest[0..len]) |*state, byte| state.* ^= byte;
            self.used += len;
            rest = rest[len..];
            if (self.used == 16) try self.block(cipher);
        }
    }
};

fn ctr_block(cipher: anytype, nonce: [13]u8, count: u16, stream: *[16]u8) !void {
    var input: [16]u8 = undefined;
    input[0] = 1; // L = 2
    @memcpy(input[1..14], &nonce);
    std.mem.writeInt(u16, input[14..16], count, .big);
    try cipher.encrypt(stream, &input);
}

/// Seal a MAC frame without PHR/FCS. The cipher supplies
/// encrypt(output: *[16]u8, input: *const [16]u8) !void over disjoint blocks.
/// Header and plaintext exclude the MIC. Output may exactly alias plaintext
/// for in-place operation. Otherwise the slices must be disjoint, with a
/// pre-zeroed output for DMA use. Tag is disjoint and initially zero for DMA.
/// Only ciphertext is written for encrypted levels. A cipher failure can leave
/// partial ciphertext, but the tag is published only after all blocks succeed.
/// Levels 1–3 authenticate the clear header and payload and copy the payload
/// through unchanged. Level 4 encrypts without a tag.
pub fn seal(cipher: anytype, params: Nonce, header: []const u8, plaintext: []const u8, output: []u8, tag: []u8) !void {
    if (params.level == 0 or tag.len != mic_len(params.level) or output.len != plaintext.len or
        header.len > Radio.max_frame_len - tag.len or
        plaintext.len > Radio.max_frame_len - tag.len - header.len) return error.InvalidFrame;
    const nonce = try params.encode();
    const encrypt_payload = params.level >= 4;
    var mic: [16]u8 = undefined;

    if (tag.len != 0) {
        const associated_len = header.len + if (encrypt_payload) @as(usize, 0) else plaintext.len;
        var mac: Mac = .{ .state = @splat(0) };
        mac.state[0] = 1 | (@as(u8, @intFromBool(associated_len != 0)) << 6) |
            (@as(u8, @intCast((tag.len - 2) / 2)) << 3);
        @memcpy(mac.state[1..14], &nonce);
        std.mem.writeInt(u16, mac.state[14..16], if (encrypt_payload) @intCast(plaintext.len) else 0, .big);
        try mac.block(cipher);
        if (associated_len != 0) {
            var prefix: [2]u8 = undefined;
            std.mem.writeInt(u16, &prefix, @intCast(associated_len), .big);
            try mac.add(cipher, &prefix);
            try mac.add(cipher, header);
            if (!encrypt_payload) try mac.add(cipher, plaintext);
            if (mac.used != 0) try mac.block(cipher);
        }
        if (encrypt_payload) {
            try mac.add(cipher, plaintext);
            if (mac.used != 0) try mac.block(cipher);
        }
        try ctr_block(cipher, nonce, 0, &mic);
        for (mic[0..tag.len], mac.state[0..tag.len]) |*byte, value| byte.* ^= value;
    }

    if (encrypt_payload) {
        var offset: usize = 0;
        var count: u16 = 1;
        while (offset < plaintext.len) : (count += 1) {
            var stream: [16]u8 = undefined;
            try ctr_block(cipher, nonce, count, &stream);
            const len = @min(16, plaintext.len - offset);
            for (output[offset..][0..len], plaintext[offset..][0..len], stream[0..len]) |*out, byte, mask| {
                out.* = byte ^ mask;
            }
            offset += len;
        }
    } else if (output.ptr != plaintext.ptr) {
        @memcpy(output, plaintext);
    }

    @memcpy(tag, mic[0..tag.len]);
}

const Aes = std.crypto.core.aes.Aes128;
const test_key = hex("c0c1c2c3c4c5c6c7c8c9cacbcccdcecf");
const test_address = hex("010000000048deac");

const TestCipher = struct {
    aes: @TypeOf(Aes.initEnc(test_key)),
    calls: usize = 0,
    fail_at: ?usize = null,
    watched_output: []const u8 = &.{},
    watched_tag: []const u8 = &.{},

    fn encrypt(self: *TestCipher, out: *[16]u8, input: *const [16]u8) !void {
        self.calls += 1;
        try std.testing.expect(out != input);
        try std.testing.expect(std.mem.allEqual(u8, self.watched_output, 0));
        try std.testing.expect(std.mem.allEqual(u8, self.watched_tag, 0));
        if (self.calls == self.fail_at) return error.CipherFailed;
        self.aes.encrypt(out, input);
    }
};

fn hex(comptime value: []const u8) [value.len / 2]u8 {
    var bytes: [value.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, value) catch unreachable;
    return bytes;
}

test "IEEE 802.15.4-2006 Annex C.2.1 beacon, C.2.2 data and C.2.3 command" {
    // C.2.1 and C.2.3 are also in OpenThread tests/unit/test_aes.cpp.
    var cipher: TestCipher = .{ .aes = Aes.initEnc(test_key) };
    const beacon = hex("08d0842143010000000048deac020500000055cf000051525354");
    var params: Nonce = .{ .extended = test_address, .counter = 5, .level = 2 };
    var tag: [8]u8 = @splat(0);
    try std.testing.expectEqual(hex("acde4800000000010000000502"), try params.encode());
    try seal(&cipher, params, &beacon, &.{}, &.{}, &tag);
    try std.testing.expectEqual(hex("223bc1ec841ab553"), tag);

    params.level = 4;
    var payload: [4]u8 = @splat(0);
    try seal(&cipher, params, &hex("69dc842143020000000048deac010000000048deac0405000000"), "abcd", &payload, &.{});
    try std.testing.expectEqual(hex("d43e022b"), payload);

    params.level = 6;
    const header = hex("2bdc842143020000000048deacffff010000000048deac060500000001");
    var command = hex("ce");
    try seal(&cipher, params, &header, &command, &command, &tag);
    try std.testing.expectEqual(hex("d8"), command);
    try std.testing.expectEqual(hex("4fde529061f9c6f1"), tag);
}

test "CCM star all levels with partial associated-data blocks" {
    // Independent AES-CCM vectors also exercised by the ESP security tests.
    const vectors = [_][]const u8{
        &hex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f207ad45160"),
        &hex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20f1ca2811f8936483"),
        &hex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f2027b9e587adf23e8be30ac674f9bad024"),
        &hex("000102030405060708090a0b0c0d0e0f101112131415161718191aae407c51b9ab"),
        &hex("000102030405060708090a0b0c0d0e0f101112131415161718191a4f18c308cb4b2bbb12cc"),
        &hex("000102030405060708090a0b0c0d0e0f101112131415161718191a0db57aaa10d924595a63b49bfb86"),
        &hex("000102030405060708090a0b0c0d0e0f101112131415161718191a34f51ea04ade10b3d0b9262509fe36111ce924a4a0a3"),
    };
    for (vectors, 1..) |expected, l| {
        const level: u3 = @intCast(l);
        var cipher: TestCipher = .{ .aes = Aes.initEnc(test_key) };
        var bytes: [49]u8 = @splat(0);
        for (bytes[0..33], 0..) |*byte, i| byte.* = @intCast(i);
        try seal(&cipher, .{ .extended = test_address, .counter = 5, .level = level }, bytes[0..27], bytes[27..33], bytes[27..33], bytes[33..expected.len]);
        try std.testing.expectEqualSlices(u8, expected, bytes[0..expected.len]);
    }
}

test "exhausted counter and oversized PHY frame are refused before AES" {
    var cipher: TestCipher = .{ .aes = Aes.initEnc(test_key) };
    var params: Nonce = .{ .extended = test_address, .counter = 0xfffffffe, .level = 5 };
    try std.testing.expectEqual(hex("acde480000000001fffffffe05"), try params.encode());
    params.counter += 1;
    var tag: [4]u8 = @splat(0);
    try std.testing.expectError(error.CounterExhausted, seal(&cipher, params, &.{}, &.{}, &.{}, &tag));
    params.counter = 0;
    const long: [122]u8 = @splat(0);
    try std.testing.expectError(error.InvalidFrame, seal(&cipher, params, &long, &.{}, &.{}, &tag));
    try std.testing.expectEqual(@as(usize, 0), cipher.calls);
}

test "DMA destination stays zero until ciphertext and tag are ready" {
    const params: Nonce = .{ .extended = test_address, .counter = 5, .level = 6 };
    const header = hex("2bdc842143020000000048deacffff010000000048deac060500000001");
    // B0, two associated-data blocks, one payload MAC block, S0 and S1.
    for (1..7) |fail_at| {
        var dst: [1]u8 = @splat(0);
        var tag: [8]u8 = @splat(0);
        var cipher: TestCipher = .{ .aes = Aes.initEnc(test_key), .fail_at = fail_at, .watched_output = &dst, .watched_tag = &tag };
        try std.testing.expectError(error.CipherFailed, seal(&cipher, params, &header, &.{0xce}, &dst, &tag));
        try std.testing.expectEqual([1]u8{0}, dst);
        try std.testing.expectEqual(@as([8]u8, @splat(0)), tag);
    }
    var dst: [1]u8 = @splat(0);
    var tag: [8]u8 = @splat(0);
    var cipher: TestCipher = .{ .aes = Aes.initEnc(test_key), .watched_output = &dst, .watched_tag = &tag };
    try seal(&cipher, params, &header, &.{0xce}, &dst, &tag);
    try std.testing.expectEqual(hex("d8"), dst);
    try std.testing.expectEqual(hex("4fde529061f9c6f1"), tag);
}
