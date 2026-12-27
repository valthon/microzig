//! Series 2 callbacks from sli_crypto.h. Bluetooth uses AES-128 encryption
//! for both directions of CTR. The key stays in the library's buffer.
const std = @import("std");
const Block = [16]u8;

// sli_crypto_s2.h, plaintext variant of sli_crypto_descriptor_t.
pub const Descriptor = extern struct {
    location: u32,
    engine: u32,
    pointer: *const Block,
    capacity: u32,
    size: u32,
};

// sl_status.h
const ok = 0;
const failed = 1;
const unsupported = 0xf;
const bad_mic = 0x2c;

pub fn Bindings(comptime aes: type, comptime failures: *u32) type {
    return struct {
        fn engine_failure() void {
            _ = @atomicRmw(u32, failures, .Add, 1, .monotonic);
        }

        pub fn sli_crypto_ccm_encrypt_and_tag_ble(desc: *const Descriptor, data: [*]u8, len: usize, iv: *const [13]u8, header: u8, tag: *[4]u8) callconv(.c) u32 {
            // ccm_ble wipes both payload and tag on every error.
            aes.ccm_ble(desc.pointer, iv, header, data[0..len], .{ .write = tag }) catch {
                engine_failure();
                return failed;
            };
            return ok;
        }

        pub fn sli_crypto_ccm_auth_decrypt_ble(desc: *const Descriptor, data: [*]u8, len: usize, iv: *const [13]u8, header: u8, tag: *const [4]u8) callconv(.c) u32 {
            aes.ccm_ble(desc.pointer, iv, header, data[0..len], .{ .check = tag }) catch |err| {
                if (err != error.AuthenticationFailed) engine_failure();
                return bad_mic;
            };
            return ok;
        }

        pub fn sli_crypto_aes_ecb_radio(encrypt: bool, desc: *const Descriptor, bits: c_uint, input: *const Block, output: *volatile Block) callconv(.c) u32 {
            if (!encrypt or bits != 128) {
                output.* = @splat(0);
                return unsupported;
            }
            var block: Block = undefined;
            defer std.crypto.secureZero(u8, &block);
            aes.encrypt_block(desc.pointer, input, &block) catch {
                engine_failure();
                output.* = @splat(0);
                return failed;
            };
            output.* = block;
            return ok;
        }

        pub fn sli_crypto_aes_ctr_radio(desc: *const Descriptor, bits: c_uint, input: *const Block, iv_in: *const Block, iv_out: ?*volatile Block, output: *volatile Block) callconv(.c) u32 {
            var stream: Block = undefined;
            defer std.crypto.secureZero(u8, &stream);
            const status = sli_crypto_aes_ecb_radio(true, desc, bits, iv_in, &stream);
            if (status != ok) {
                output.* = @splat(0);
                return status;
            }
            const next = std.mem.readInt(u128, iv_in, .big) +% 1;
            for (0..16) |i| output[i] = input[i] ^ stream[i];
            if (iv_out) |iv| iv.* = @bitCast(std.mem.nativeToBig(u128, next));
            return ok;
        }
    };
}

const Fake = struct {
    var failures: u32 = 0;
    var fault: bool = false;

    fn encrypt_block(key: *const Block, input: *const Block, output: *Block) !void {
        if (fault) return error.Timeout;
        std.crypto.core.aes.Aes128.initEnc(key.*).encrypt(output, input);
    }

    fn ccm_ble(_: *const Block, _: *const [13]u8, _: u8, data: []u8, mic: union(enum) { write: *[4]u8, check: *const [4]u8 }) error{ Timeout, AuthenticationFailed }!void {
        @memset(data, 0);
        if (mic == .write) mic.write.* = @splat(0);
        return if (fault) error.Timeout else error.AuthenticationFailed;
    }
};

test "CTR supports in-place data and counter, engine failure differs from bad MIC" {
    const hooks = Bindings(Fake, &Fake.failures);
    const key: Block = @splat(0);
    const desc: Descriptor = .{ .location = 0, .engine = 1, .pointer = &key, .capacity = 16, .size = 16 };
    var iv: Block = @splat(0xff);
    var data: Block = @splat(0x55);
    var expected: Block = undefined;
    std.crypto.core.aes.Aes128.initEnc(key).encrypt(&expected, &iv);
    for (&expected) |*b| b.* ^= 0x55;
    try std.testing.expectEqual(ok, hooks.sli_crypto_aes_ctr_radio(&desc, 128, &data, &iv, &iv, &data));
    try std.testing.expectEqual(expected, data);
    try std.testing.expectEqual(key, iv);
    // Counter bytes advance in network order, also when the low byte carries.
    iv[15] = 255;
    try std.testing.expectEqual(ok, hooks.sli_crypto_aes_ctr_radio(&desc, 128, &data, &iv, &iv, &data));
    try std.testing.expectEqual(256, std.mem.readInt(u128, &iv, .big));
    var tag: [4]u8 = @splat(1);
    try std.testing.expectEqual(bad_mic, hooks.sli_crypto_ccm_auth_decrypt_ble(&desc, &data, 16, iv[0..13], 0, &tag));
    try std.testing.expectEqual(0, Fake.failures);
    Fake.fault = true;
    data = @splat(1);
    try std.testing.expectEqual(failed, hooks.sli_crypto_ccm_encrypt_and_tag_ble(&desc, &data, 16, iv[0..13], 0, &tag));
    try std.testing.expectEqual(key, data);
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, tag);
    try std.testing.expectEqual(bad_mic, hooks.sli_crypto_ccm_auth_decrypt_ble(&desc, &data, 16, iv[0..13], 0, &tag));
    data = @splat(1);
    try std.testing.expectEqual(failed, hooks.sli_crypto_aes_ctr_radio(&desc, 128, &data, &iv, null, &data));
    try std.testing.expectEqual(key, data);
    try std.testing.expectEqual(3, Fake.failures);
}
