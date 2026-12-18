//! nRF enhanced MAC packet storage, timing and AES backend.
const std = @import("std");
const microzig = @import("microzig");
const codec = microzig.drivers.ieee802154;
const keys = codec.keys;

pub const Key = keys.Key;
pub const TxPlan = keys.TxPlan;

pub const State = struct {
    shared: keys.State = .{},
    ack_packet: [1 + codec.frame.max_ack_frame_len]u8 align(4) = undefined,
    ack_crypto_ok: bool = true,
    timing: Timing = .{},
};

pub const Timing = struct {
    launch_setup_us: ?u32 = null,
    min_ack_margin_us: ?i32 = null,
    /// Time to the last safe launch-arm tick, including refused attempts.
    min_ack_arm_margin_us: ?i32 = null,
    /// Time to the expected TXREADY tick at START arming, including misses.
    min_ack_start_margin_us: ?i32 = null,
    late_ack_arms: u32 = 0,
    min_max_tx_margin_us: ?i32 = null,
};

/// Time left at `done` before DMA can read the frame's octet at `offset`.
pub fn margin(start: u32, offset: usize, done: u32) i32 {
    // The octet follows SHR, PHR and the octets before it. Reserve one
    // octet's airtime for prefetch.
    const tick = start +% (162 + 32 + @as(u32, @intCast(offset)) * 32 - 32);
    return @bitCast(tick -% done);
}

const Cipher = struct {
    key: *const [16]u8,
    fail: if (@import("builtin").is_test) bool else void,

    pub fn encrypt(self: Cipher, out: *[16]u8, input: *const [16]u8) !void {
        if (@import("builtin").is_test) {
            if (self.fail) return error.CipherFailed;
            var aes = std.crypto.core.aes.Aes128.initEnc(self.key.*);
            defer std.crypto.secureZero(u8, std.mem.asBytes(&aes));
            aes.encrypt(out, input);
        } else out.* = try microzig.hal.ecb.encrypt_block(self.key, input);
    }
};

pub fn seal(key: *const Key, nonce: codec.ccm.Nonce, header: []const u8, plain: []const u8, output: []u8, tag: []u8, fail: if (@import("builtin").is_test) bool else void) !void {
    try codec.ccm.seal(Cipher{ .key = &key.bytes, .fail = fail }, nonce, header, plain, output, tag);
}
