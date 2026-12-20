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
        const expected = std.fmt.hexToBytes(&buffer, "cb78ea1785fd98a7aa5555ec8af891feb6ffc2a39a26e63ec433efa225e3eba9") catch unreachable;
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
