//! Known answers shared by the hardware-fixture and software-only images.
const std = @import("std");
const c = @import("c");

extern fn microzig_test_ecp_allocator() c_int;
extern fn microzig_test_ecdsa_deterministic() c_int;

pub fn use_libc_allocator() !void {
    try std.testing.expectEqual(0, microzig_test_ecp_allocator());
}

pub fn sha256() !void {
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    var digest: [32]u8 = undefined;
    try std.testing.expectEqual(0, c.mbedtls_sha256("abc", 3, &digest, 0));
    try std.testing.expectEqual(expected, digest);
}

pub fn ecdsa() !void {
    try use_libc_allocator();
    try std.testing.expectEqual(0, microzig_test_ecdsa_deterministic());
}

pub fn ecjpake() !void {
    try use_libc_allocator();
    try std.testing.expectEqual(0, c.mbedtls_ecjpake_self_test(0));
}

pub fn hmac_hkdf() !void {
    try use_libc_allocator();
    const md = c.mbedtls_md_info_from_type(c.MBEDTLS_MD_SHA256);
    const key: [20]u8 = @splat(0x0b);
    const ikm: [22]u8 = @splat(0x0b);
    const salt = [_]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c };
    const info = [_]u8{ 0xf0, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9 };
    var digest: [32]u8 = undefined;
    var okm: [42]u8 = undefined;
    var expected_digest: [32]u8 = undefined;
    var expected_okm: [42]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected_digest, "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7");
    _ = try std.fmt.hexToBytes(&expected_okm, "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865");
    try std.testing.expectEqual(0, c.mbedtls_md_hmac(md, &key, key.len, "Hi There", 8, &digest));
    try std.testing.expectEqual(expected_digest, digest);
    try std.testing.expectEqual(0, c.mbedtls_hkdf(md, &salt, salt.len, &ikm, ikm.len, &info, info.len, &okm, okm.len));
    try std.testing.expectEqual(expected_okm, okm);
}
