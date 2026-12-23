//! Frames of maximum length whose preparation the timed bench measures.
const std = @import("std");

pub const len = 125;

/// Encryption without authentication (4) is not sent: `transmit` refuses it.
pub const levels = [_]u3{ 0, 1, 2, 3, 5, 6, 7 };

/// A version 2 data frame from 0x0001 to 0x0003. The driver fills in the CSL
/// IE, the counter and the MIC, which the length includes.
pub fn build(pan: u16, level: u3, csl: bool, sequence: u8) [len]u8 {
    var bytes: [len]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i);
    const control: u16 = 0xa841 | @as(u16, if (level != 0) 1 << 3 else 0) | @as(u16, if (csl) 1 << 9 else 0);
    std.mem.writeInt(u16, bytes[0..2], control, .little);
    bytes[2] = sequence;
    std.mem.writeInt(u16, bytes[3..5], pan, .little);
    std.mem.writeInt(u16, bytes[5..7], 3, .little);
    std.mem.writeInt(u16, bytes[7..9], 1, .little);
    var at: usize = 9;
    if (level != 0) {
        // Key ID mode 1, the counter, key index 1.
        bytes[at..][0..6].* = .{ @as(u8, level) | 1 << 3, 0, 0, 0, 0, 1 };
        at += 6;
    }
    // The CSL IE and Header Termination 2.
    if (csl) bytes[at..][0..8].* = .{ 0x04, 0x0d, 0, 0, 0, 0, 0x80, 0x3f };
    return bytes;
}

/// Whether the software CCM* of the drivers gives the MIC that a frame of
/// `build` was sent with. `ccm` is `drivers.ieee802154.ccm`. False too for a
/// level that does not authenticate a clear payload.
pub fn has_right_mic(comptime ccm: type, bytes: *const [len]u8, key: [16]u8, extended: [8]u8) bool {
    const Aes = std.crypto.core.aes.Aes128;
    const Cipher = struct {
        aes: @TypeOf(Aes.initEnc(@as([16]u8, @splat(0)))),

        pub fn encrypt(self: @This(), output: *[16]u8, input: *const [16]u8) error{}!void {
            self.aes.encrypt(output, input);
        }
    };
    const level: u3 = @truncate(bytes[9]);
    if (level < 1 or level > 3) return false;
    const mic = len - ccm.mic_len(level);
    var expected: [16]u8 = undefined;
    ccm.seal(Cipher{ .aes = Aes.initEnc(key) }, .{
        .extended = extended,
        .counter = std.mem.readInt(u32, bytes[10..14], .little),
        .level = level,
    }, bytes[0..mic], &.{}, &.{}, expected[0 .. len - mic]) catch return false;
    return std.mem.eql(u8, bytes[mic..], expected[0 .. len - mic]);
}

test "one changed octet makes the MIC of a longest frame wrong" {
    const drivers = @import("drivers");
    const ccm = drivers.ieee802154.ccm;
    const key: [16]u8 = @splat(0x22);
    const extended: [8]u8 = .{ 1, 0, 0, 0, 0, 0, 0, 2 };
    // CCM* with OpenSSL's AES, for MIC-32, MIC-64 and MIC-128.
    const mics = [_][]const u8{
        "4e26eaec",
        "b940329f373933c5",
        "632c4a69807bec0f9b8304343f5e8377",
    };
    for (mics, 1..) |hex, level| {
        var bytes = build(0x1234, @intCast(level), true, 7);
        bytes[10..14].* = .{ 4, 3, 2, 1 };
        _ = try std.fmt.hexToBytes(bytes[len - hex.len / 2 ..], hex);
        try std.testing.expect(has_right_mic(ccm, &bytes, key, extended));
        for ([_]usize{ 0, 10, 60, len - hex.len / 2 - 1, len - hex.len / 2, len - 1 }) |at| {
            bytes[at] ^= 1;
            try std.testing.expect(!has_right_mic(ccm, &bytes, key, extended));
            bytes[at] ^= 1;
        }
    }
}

test "the longest frames carry their security level and CSL IE" {
    const drivers = @import("drivers");
    const codec = drivers.ieee802154.frame;
    try std.testing.expectEqual(drivers.base.IEEE802154_Radio.max_frame_len, len);
    for (levels) |level| for ([_]bool{ false, true }) |csl| {
        const bytes = build(0x1234, level, csl, 7);
        const header = try codec.parse(&bytes);
        try std.testing.expectEqual(level, if (header.security) |security| security.level else 0);
        var ies = header.header_ies;
        const first = try codec.next_header_ie(&ies);
        if (!csl) {
            try std.testing.expectEqual(null, first);
            continue;
        }
        try std.testing.expectEqual(codec.csl_ie_id, first.?.id);
        try std.testing.expectEqual(4, first.?.bytes.len);
    };
}
