//! Exercise the Series 2 callbacks that the controller calls.
const std = @import("std");
const hal = @import("microzig").hal;
const hooks = hal.ble.crypto;
const vectors = @import("crypto_selftest_plan.zig");

pub const Times = struct {
    encrypt: u32 = 0,
    decrypt: u32 = 0,
    limit: u32 = 0,

    fn packet(self: *Times, key: *const [16]u8, nonce: *const [13]u8, header: u8, plain: []const u8, cipher: []const u8, mic: *const [4]u8) !void {
        const desc: hal.ble.KeyDescriptor = .{ .location = 0, .engine = 1, .pointer = key, .capacity = 16, .size = 16 };
        var buf: [vectors.ble_max_len]u8 = undefined;
        const data = buf[0..plain.len];
        @memcpy(data, plain);
        var tag: [4]u8 = undefined;
        const limit = hal.radioaes.packet_budget(data.len).cycles;
        self.limit = @max(self.limit, limit);
        const start = hal.clocks.cycles();
        const enc = hooks.sli_crypto_ccm_encrypt_and_tag_ble(&desc, data.ptr, data.len, nonce, header, &tag);
        const elapsed = hal.clocks.cycles() -% start;
        self.encrypt = @max(self.encrypt, elapsed);
        if (enc != 0 or !std.mem.eql(u8, data, cipher) or !std.mem.eql(u8, &tag, mic)) return error.Encrypt;
        const mid = hal.clocks.cycles();
        const dec = hooks.sli_crypto_ccm_auth_decrypt_ble(&desc, data.ptr, data.len, nonce, header, mic);
        const opened = hal.clocks.cycles() -% mid;
        self.decrypt = @max(self.decrypt, opened);
        if (dec != 0 or !std.mem.eql(u8, data, plain)) return error.Decrypt;
        if (elapsed == 0 or elapsed >= limit or opened == 0 or opened >= limit) return error.PacketTime;
        @memcpy(data, cipher);
        tag[0] ^= 1;
        if (hooks.sli_crypto_ccm_auth_decrypt_ble(&desc, data.ptr, data.len, nonce, header, &tag) != 0x2c or !std.mem.allEqual(u8, data, 0)) return error.BadMic;
    }
};

pub fn run(until: u64, count: *u32, times: *Times) !void {
    for (&vectors.ble_vectors) |*v| {
        try times.packet(&vectors.ble_key, &v.nonce, v.header, v.plain, v.cipher, &v.mic);
        count.* += 1;
    }
    var seed: u64 = undefined;
    try hal.se.random(std.mem.asBytes(&seed));
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    for (0..vectors.ble_max_len + 1) |len| {
        if (hal.ble.transport().now_ms() >= until) return error.PartTimeout;
        var key: [16]u8 = undefined;
        var nonce: [13]u8 = undefined;
        var plain: [vectors.ble_max_len]u8 = undefined;
        var sealed: [vectors.ble_max_len + 4]u8 = undefined;
        random.bytes(&key);
        random.bytes(&nonce);
        random.bytes(plain[0..len]);
        const header = random.int(u8) & 0xe3;
        try vectors.ccm(vectors.SoftwareCipher{ .key = key }, nonce, &.{header}, plain[0..len], sealed[0 .. len + 4], 4);
        try times.packet(&key, &nonce, header, plain[0..len], sealed[0..len], sealed[len..][0..4]);
        count.* += 1;
    }
}
