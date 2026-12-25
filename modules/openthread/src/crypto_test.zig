const FourAlignedContext = @import("sha_test_context.zig").FourAlignedContext;
const std = @import("std");
const provider = @import("provider.zig");
const fakes = @import("crypto_fakes.zig");
const kat = @import("crypto_known_answers.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
extern fn mbedtls_sha256(input: [*]const u8, length: usize, output: *[32]u8, sha224: c_int) c_int;

test "Mbed TLS SHA-256 uses the image hook and falls back without using partial state" {
    var data: [130]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @intCast(i);
    for ([_]bool{ false, true }) |fail| {
        defer fakes.sha_fault_at = null;
        for ([_]usize{ 0, 1, 55, 56, 63, 64, 65, 127, 128, 129, 130 }) |len| {
            var expected: [32]u8 = undefined;
            Sha256.hash(data[0..len], &expected, .{});
            var actual: [32]u8 = undefined;
            const calls = fakes.sha_calls;
            fakes.sha_fault_at = if (fail) calls + 1 else null;
            try std.testing.expectEqual(0, mbedtls_sha256(&data, len, &actual, 0));
            try std.testing.expectEqual(if (fail) @as(usize, 1) else (len + 8) / 64 + 1, fakes.sha_calls - calls);
            try std.testing.expectEqual(expected, actual);
        }
    }
}

extern fn microzig_test_ecp_routes() c_int;
extern fn microzig_test_ecp_fallbacks() c_int;
extern fn microzig_test_ecp_combinations() c_int;

test "RFC 6979 deterministic ECDSA through the common SHA and ECP provider" {
    try kat.ecdsa();
}

test "Mbed TLS routes EC-JPAKE, ECDSA, PK and ECP calls to the image hook" {
    try kat.use_libc_allocator();
    try std.testing.expectEqual(0, microzig_test_ecp_routes());
}

test "Mbed TLS linear combinations leave the scalars it needs no multiplication for to software" {
    try kat.use_libc_allocator();
    try std.testing.expectEqual(0, microzig_test_ecp_combinations());
}

test "Mbed TLS ECP validates inputs and retries an accepted fault with private software" {
    try kat.use_libc_allocator();
    const before = provider.counts(.p256);
    try std.testing.expectEqual(0, microzig_test_ecp_fallbacks());
    const after = provider.counts(.p256);
    // Step fault, whole fault and impossible whole result each trigger one retry.
    try std.testing.expectEqual(before.faults + 3, after.faults);
    try std.testing.expectEqual(before.retries + 3, after.retries);
}

test "SHA-256 update and finish retry the original call at each failing block" {
    const c = @import("c");
    var data: [248]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @truncate(i);
    var want: [32]u8 = undefined;
    Sha256.hash(&data, &want, .{});

    // Three full blocks in update, then two padding blocks in finish.
    for (1..6) |failing_block| {
        var ctx_storage: FourAlignedContext = undefined;
        const ctx = try ctx_storage.ptr();
        c.mbedtls_sha256_init(ctx);
        defer c.mbedtls_sha256_free(ctx);
        const before = fakes.sha_calls;
        const counts_before = provider.counts(.sha256);
        fakes.sha_fault_at = before + failing_block;
        defer fakes.sha_fault_at = null;
        try std.testing.expectEqual(0, c.mbedtls_sha256_starts(ctx, 0));
        try std.testing.expectEqual(0, c.mbedtls_sha256_update(ctx, &data, 13));
        try std.testing.expectEqual(0, c.mbedtls_sha256_update(ctx, data[13..].ptr, data.len - 13));
        var got: [32]u8 = undefined;
        try std.testing.expectEqual(0, c.mbedtls_sha256_finish(ctx, &got));
        try std.testing.expectEqual(failing_block, fakes.sha_calls - before);
        try std.testing.expectEqual(provider.Counts{
            .faults = counts_before.faults + 1,
            .retries = counts_before.retries + 1,
        }, provider.counts(.sha256));
        try std.testing.expectEqual(want, got);
    }
}

test "SHA-256 refuses an overlength update before calling compression" {
    var hash = fakes.Sha256.init();
    defer _ = hash.free();
    try std.testing.expect(hash.starts() == null);
    hash.count = std.math.maxInt(u61) - 1;
    const before = fakes.sha_calls;
    try std.testing.expectEqual(.invalid_input, std.meta.activeTag(hash.update("ab").?));
    try std.testing.expectEqual(before, fakes.sha_calls);
    try std.testing.expectEqual(std.math.maxInt(u61) - 1, hash.count);
}

test "SHA-256 clone is independent through interleaved updates and respects starts" {
    const c = @import("c");
    var source_storage: FourAlignedContext = undefined;
    const source = try source_storage.ptr();
    var clone_storage: FourAlignedContext = undefined;
    const clone = try clone_storage.ptr();
    c.mbedtls_sha256_init(source);
    defer c.mbedtls_sha256_free(source);
    c.mbedtls_sha256_init(clone);
    defer c.mbedtls_sha256_free(clone);
    var got: [32]u8 = undefined;
    try std.testing.expectEqual(c.MBEDTLS_ERR_SHA256_BAD_INPUT_DATA, c.mbedtls_sha256_finish(source, &got));
    try std.testing.expectEqual(c.MBEDTLS_ERR_SHA256_BAD_INPUT_DATA, c.mbedtls_sha256_starts(source, 1));
    try std.testing.expectEqual(0, c.mbedtls_sha256_starts(source, 0));
    try std.testing.expectEqual(0, c.mbedtls_sha256_update(source, "prefix", 6));
    try std.testing.expectEqual(0, c.mbedtls_sha256_starts(clone, 0));
    c.mbedtls_sha256_clone(clone, source);
    c.mbedtls_sha256_clone(source, source);
    try std.testing.expectEqual(0, c.mbedtls_sha256_update(source, "1", 1));
    try std.testing.expectEqual(0, c.mbedtls_sha256_update(clone, "2", 1));
    var want: [32]u8 = undefined;
    Sha256.hash("prefix1", &want, .{});
    try std.testing.expectEqual(0, c.mbedtls_sha256_finish(source, &got));
    try std.testing.expectEqual(want, got);
    c.mbedtls_sha256_free(source);
    Sha256.hash("prefix2", &want, .{});
    try std.testing.expectEqual(0, c.mbedtls_sha256_finish(clone, &got));
    try std.testing.expectEqual(want, got);
}

test "Mbed TLS SHA-256 known answer" {
    try kat.sha256();
}

test "Mbed TLS HMAC and HKDF compose over the streaming provider" {
    const before = fakes.sha_calls;
    try kat.hmac_hkdf();
    try std.testing.expect(fakes.sha_calls > before);
}
