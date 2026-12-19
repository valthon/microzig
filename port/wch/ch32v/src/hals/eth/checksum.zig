const std = @import("std");
const ring = @import("ring.zig");

const frame_checksum = @import("microzig").drivers.net.frame_checksum;

pub const Tx = struct {
    mode: ring.ChecksumMode = .none,
    software_tcp: bool = false,
};

pub fn prepare_tx(frame: []u8) error{Malformed}!Tx {
    const packet = (try frame_checksum.parse(frame)) orelse return .{};
    if (packet.ipv4) {
        if (packet.protocol != frame_checksum.tcp or packet.fragmented) return .{ .mode = .ip_header };
        if (!packet.tcp_supported()) return error.Malformed;
        return .{ .mode = .full };
    }
    if (packet.protocol == frame_checksum.tcp) {
        if (!packet.tcp_supported()) return error.Malformed;
        // parse derived this slice from frame. Keep the write on the owned copy.
        const start: usize = @intFromPtr(packet.upper.ptr) - @intFromPtr(frame.ptr);
        const field = frame[start + 16 ..][0..2];
        @memset(field, 0);
        std.mem.writeInt(u16, field, packet.tcp_checksum(), .big);
        return .{ .software_tcp = true };
    }
    return .{};
}

test "checksum mode by frame" {
    var ipv4: [14 + 24 + 20]u8 = @splat(0);
    ipv4[12] = 8;
    ipv4[14] = 0x46;
    ipv4[17] = 44;
    ipv4[23] = frame_checksum.tcp;
    ipv4[14 + 24 + 12] = 0x50;
    try std.testing.expectEqual(.full, (try prepare_tx(&ipv4)).mode);
    ipv4[20] = 0x40; // DF does not mark a fragment.
    try std.testing.expectEqual(.full, (try prepare_tx(&ipv4)).mode);
    ipv4[20] = 0x20; // MF
    try std.testing.expectEqual(.ip_header, (try prepare_tx(&ipv4)).mode);
    ipv4[20] = 0;
    ipv4[21] = 1; // Offset
    try std.testing.expectEqual(.ip_header, (try prepare_tx(&ipv4)).mode);
    ipv4[21] = 0;
    ipv4[23] = 17;
    try std.testing.expectEqual(.ip_header, (try prepare_tx(&ipv4)).mode);
    ipv4[12] = 0x08;
    ipv4[13] = 0x06;
    try std.testing.expectEqual(.none, (try prepare_tx(&ipv4)).mode);
}

test "IPv6 TCP writes the checksum including odd payload, excluding padding" {
    var frame: [14 + 40 + 21 + 3]u8 = @splat(0);
    frame[12..14].* = .{ 0x86, 0xdd };
    frame[14] = 0x60;
    frame[19] = 21;
    frame[20] = frame_checksum.tcp;
    frame[22..24].* = .{ 0x20, 1 };
    frame[37] = 1;
    frame[38..40].* = .{ 0x20, 1 };
    frame[53] = 2;
    frame[54..58].* = .{ 0, 7, 0, 8 };
    frame[66] = 0x50;
    frame[74] = 0x61;
    @memset(frame[75..], 0xff);

    try std.testing.expectEqual(Tx{ .software_tcp = true }, try prepare_tx(&frame));
    try std.testing.expectEqual(@as(u16, 0x0ed0), std.mem.readInt(u16, frame[70..72], .big));
}

test "prepare_tx rejects unsupported TCP and malformed IP lengths" {
    var frame: [14 + 40 + 8 + 20]u8 = @splat(0);
    frame[12..14].* = .{ 0x86, 0xdd };
    frame[14] = 0x60;
    frame[19] = 28;
    frame[54] = frame_checksum.tcp;
    frame[74] = 0x50;
    for ([_]u8{ 0, 43, 44, 60 }) |protocol| {
        frame[20] = protocol;
        try std.testing.expectError(error.Malformed, prepare_tx(&frame));
    }
    frame[19] = 29;
    try std.testing.expectError(error.Malformed, prepare_tx(&frame));

    frame[12..14].* = .{ 8, 0 };
    frame[14] = 0x45;
    frame[17] = frame.len - 13;
    try std.testing.expectError(error.Malformed, prepare_tx(&frame));
}
