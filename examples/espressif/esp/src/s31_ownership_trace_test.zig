//! Review stamp for the secondary caller trace in esp32-s31-multicore.md.
//! Any source change requires re-tracing the secondary entry, callbacks,
//! exception handlers and startup hooks before updating these fingerprints.
//! This intentionally fails closed, including on changes to primary code in
//! mixed-core files; it does not claim to infer ownership from Zig source.
const std = @import("std");

test "secondary caller sources match the reviewed ownership trace" {
    {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(@embedFile("selftest_s31.zig"), &digest, .{});
        var buffer: [32]u8 = undefined;
        const expected = std.fmt.hexToBytes(&buffer, "f00f2072eb07d1340c8c12ba672e3c62413ecfb60b33da3d35030a8f2a9074e0") catch unreachable;
        try std.testing.expectEqualSlices(u8, expected, &digest);
    }
    {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(@embedFile("s31_clic_checks.zig"), &digest, .{});
        var buffer: [32]u8 = undefined;
        const expected = std.fmt.hexToBytes(&buffer, "6fc2f5246d5983495126fd5e33a2dd67c0cd120e2d97f3f3e5e65826083b3ab2") catch unreachable;
        try std.testing.expectEqualSlices(u8, expected, &digest);
    }
    {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(@embedFile("s31_multicore_checks.zig"), &digest, .{});
        var buffer: [32]u8 = undefined;
        const expected = std.fmt.hexToBytes(&buffer, "7feecd54a85c2e1102a84b6c81960a08f1a45a39d45907c6f5ef16ca2bfdbe4a") catch unreachable;
        try std.testing.expectEqualSlices(u8, expected, &digest);
    }
    {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(@embedFile("s31_doorbell_queue.zig"), &digest, .{});
        var buffer: [32]u8 = undefined;
        const expected = std.fmt.hexToBytes(&buffer, "d51071a46fefd5b454243abae32cf556f6e51b3fad721ddcb07260dc392b0108") catch unreachable;
        try std.testing.expectEqualSlices(u8, expected, &digest);
    }
    {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(@embedFile("s31_doorbell_races.zig"), &digest, .{});
        var buffer: [32]u8 = undefined;
        const expected = std.fmt.hexToBytes(&buffer, "cf6ef827ce44e42f0b099020972a236e6a8c36162d60313c059ed19b742bca98") catch unreachable;
        try std.testing.expectEqualSlices(u8, expected, &digest);
    }
}

test "S31 timer and RMT completion helpers reject late observations" {
    inline for (.{ @embedFile("s31_timer_checks.zig"), @embedFile("s31_rmt_checks.zig") }) |source| {
        const start = std.mem.indexOf(u8, source, "fn wait_completion(").?;
        const body = source[start..];
        const expiry = std.mem.indexOf(u8, body, "if (now -% start >= timeout_us) return null;").?;
        const accept = std.mem.indexOf(u8, body, "if (completion) |value| return value;") orelse return error.TestUnexpectedResult;
        try std.testing.expect(expiry < accept);
    }
}

test "S31 SPI DMA completion helper rejects late observations" {
    const source = @embedFile("s31_spi_checks.zig");
    const start = std.mem.indexOf(u8, source, "fn wait_dma(").?;
    const body = source[start..];
    const expiry = std.mem.indexOf(u8, body, "if (now -% start >= limit) break;").?;
    const accept = std.mem.indexOf(u8, body, "if (observed) |completion|") orelse return error.TestUnexpectedResult;
    try std.testing.expect(expiry < accept);
}

test "S31 SPI terminal wait helper rejects late observations" {
    const source = @embedFile("s31_spi_checks.zig");
    const start = std.mem.indexOf(u8, source, "fn wait_terminal_or_fault(").?;
    const body = source[start..];
    const expiry = std.mem.indexOf(u8, body, "if (now -% start >= limit) break;").?;
    const accept = std.mem.indexOf(u8, body, "if (phase == .ready) return .ready;") orelse return error.TestUnexpectedResult;
    try std.testing.expect(expiry < accept);
}
