const std = @import("std");
const ring = @import("ring.zig");

const ethernet_header = 14;
const tcp = 6;

const Packet = struct {
    ipv4: bool,
    addresses: []const u8,
    header: []const u8,
    upper: []const u8,
    protocol: u8,
    fragmented: bool = false,
    extensions: bool = false,

    fn tcp_supported(self: Packet) bool {
        if (self.fragmented or self.extensions or self.upper.len < 20) return false;
        const header_length = @as(usize, self.upper[12] >> 4) * 4;
        return header_length >= 20 and header_length <= self.upper.len;
    }
};

fn read_word(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .big);
}

fn parse(frame: []const u8) error{Malformed}!?Packet {
    if (frame.len < ethernet_header) return error.Malformed;
    const ip = frame[ethernet_header..];
    switch (read_word(frame, 12)) {
        0x0800 => {
            // RFC 791 §3.1. The wire may contain Ethernet padding.
            if (ip.len < 20 or ip[0] >> 4 != 4) return error.Malformed;
            const ihl = @as(usize, ip[0] & 15) * 4;
            const length = read_word(ip, 2);
            if (ihl < 20 or ihl > length or length > ip.len) return error.Malformed;
            return .{
                .ipv4 = true,
                .addresses = ip[12..20],
                .header = ip[0..ihl],
                .upper = ip[ihl..length],
                .protocol = ip[9],
                .fragmented = read_word(ip, 6) & 0x3fff != 0,
            };
        },
        0x86dd => {
            // RFC 8200 §4. lwIP uses no IPv6 extension headers for outgoing TCP.
            if (ip.len < 40 or ip[0] >> 4 != 6) return error.Malformed;
            const length = read_word(ip, 4);
            if (length > ip.len - 40) return error.Malformed;
            var upper = ip[40..][0..length];
            var protocol = ip[6];
            var fragmented = false;
            while (extension(protocol)) {
                if (upper.len < 8) return error.Malformed;
                const next = upper[0];
                const skip = switch (protocol) {
                    44 => 8, // Fragment
                    51 => (@as(usize, upper[1]) + 2) * 4, // AH
                    else => (@as(usize, upper[1]) + 1) * 8,
                };
                if (skip > upper.len) return error.Malformed;
                if (protocol == 44) {
                    fragmented = true;
                    // A later fragment cannot establish which transport follows
                    // an extension header. Keep such fragments out of reassembly.
                    if (read_word(upper, 2) & 0xfff8 != 0) {
                        if (extension(next)) return error.Malformed;
                        protocol = next;
                        break;
                    }
                }
                protocol = next;
                upper = upper[skip..];
            }
            return .{
                .ipv4 = false,
                .addresses = ip[8..40],
                .header = ip[0..40],
                .upper = upper,
                .protocol = protocol,
                .fragmented = fragmented,
                .extensions = protocol != ip[6],
            };
        },
        else => return null,
    }
}

fn extension(protocol: u8) bool {
    return switch (protocol) {
        0, 43, 44, 51, 60 => true,
        else => false,
    };
}

fn words(bytes: []const u8) u32 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 2) {
        sum += read_word(bytes, i);
    }
    if (i < bytes.len) sum += @as(u32, bytes[i]) << 8;
    return sum;
}

fn fold(sum: u32) u16 {
    var result = sum;
    while (result >> 16 != 0) result = (result & 0xffff) + (result >> 16);
    return ~@as(u16, @intCast(result));
}

// RFC 9293 §3.1 and RFC 8200 §8.1. Both pseudo-headers have an even
// length and the Ethernet MTU bounds the TCP length to one 16-bit word.
fn tcp_checksum(packet: Packet) u16 {
    return fold(words(packet.addresses) + tcp + @as(u32, @intCast(packet.upper.len)) + words(packet.upper));
}

pub const Tx = struct {
    mode: ring.ChecksumMode = .none,
    software_tcp: bool = false,
};

pub fn prepare_tx(frame: []u8) error{Malformed}!Tx {
    const packet = (try parse(frame)) orelse return .{};
    if (packet.ipv4) {
        if (packet.protocol != tcp or packet.fragmented) return .{ .mode = .ip_header };
        if (!packet.tcp_supported()) return error.Malformed;
        return .{ .mode = .full };
    }
    if (packet.protocol == tcp) {
        if (!packet.tcp_supported()) return error.Malformed;
        // parse derived this slice from frame. Keep the write on the owned copy.
        const start: usize = @intFromPtr(packet.upper.ptr) - @intFromPtr(frame.ptr);
        const field = frame[start + 16 ..][0..2];
        @memset(field, 0);
        std.mem.writeInt(u16, field, tcp_checksum(packet), .big);
        return .{ .software_tcp = true };
    }
    return .{};
}

pub const RxResult = struct {
    accept: bool,
    software_tcp: bool = false,
};

pub fn check_rx(frame: []const u8, status: ring.ChecksumStatus) RxResult {
    const drop: RxResult = .{ .accept = false };
    if (status == .bad) return drop;
    const packet = (parse(frame) catch return drop) orelse return .{ .accept = true };

    if (status == .unchecked and packet.ipv4 and fold(words(packet.header)) != 0) return drop;
    if (packet.protocol != tcp) return .{ .accept = true };
    if (!packet.tcp_supported()) return drop;
    if (status == .good) return .{ .accept = true };
    return .{ .accept = tcp_checksum(packet) == 0, .software_tcp = true };
}

test "checksum mode by frame" {
    var ipv4: [14 + 24 + 20]u8 = @splat(0);
    ipv4[12] = 8;
    ipv4[14] = 0x46;
    ipv4[17] = 44;
    ipv4[23] = tcp;
    ipv4[14 + 24 + 12] = 0x50;
    try std.testing.expectEqual(.full, (try prepare_tx(&ipv4)).mode);
    ipv4[20] = 0x40; // DF does not mark a fragment.
    try std.testing.expectEqual(.full, (try prepare_tx(&ipv4)).mode);
    ipv4[20] = 0x20; // MF
    try std.testing.expectEqual(.ip_header, (try prepare_tx(&ipv4)).mode);
    try std.testing.expect(!check_rx(&ipv4, .good).accept);
    ipv4[20] = 0;
    ipv4[21] = 1; // Offset
    try std.testing.expectEqual(.ip_header, (try prepare_tx(&ipv4)).mode);
    try std.testing.expect(!check_rx(&ipv4, .good).accept);
    ipv4[21] = 0;
    ipv4[23] = 17;
    try std.testing.expectEqual(.ip_header, (try prepare_tx(&ipv4)).mode);
    ipv4[12] = 0x08;
    ipv4[13] = 0x06;
    try std.testing.expectEqual(.none, (try prepare_tx(&ipv4)).mode);
    try std.testing.expect(check_rx(&ipv4, .unchecked).accept);
}

test "IPv6 TCP writes and verifies the checksum including odd payload, excluding padding" {
    var frame: [14 + 40 + 21 + 3]u8 = @splat(0);
    frame[12..14].* = .{ 0x86, 0xdd };
    frame[14] = 0x60;
    frame[19] = 21;
    frame[20] = tcp;
    frame[22..24].* = .{ 0x20, 1 };
    frame[37] = 1;
    frame[38..40].* = .{ 0x20, 1 };
    frame[53] = 2;
    frame[54..58].* = .{ 0, 7, 0, 8 };
    frame[66] = 0x50;
    frame[74] = 0x61;
    @memset(frame[75..], 0xff);

    try std.testing.expectEqual(Tx{ .software_tcp = true }, try prepare_tx(&frame));
    try std.testing.expectEqual(@as(u16, 0x0ed0), read_word(&frame, 70));
    try std.testing.expectEqual(RxResult{ .accept = true, .software_tcp = true }, check_rx(&frame, .unchecked));
    frame[74] ^= 1;
    try std.testing.expectEqual(RxResult{ .accept = false, .software_tcp = true }, check_rx(&frame, .unchecked));
    try std.testing.expectEqual(RxResult{ .accept = true }, check_rx(&frame, .good));
    try std.testing.expectEqual(RxResult{ .accept = false }, check_rx(&frame, .bad));
}

test "IPv6 TCP behind extensions and fragments never passes RX" {
    var frame: [14 + 40 + 8 + 20]u8 = @splat(0);
    frame[12..14].* = .{ 0x86, 0xdd };
    frame[14] = 0x60;
    frame[19] = 28;
    frame[54] = tcp;
    frame[74] = 0x50;
    for ([_]u8{ 0, 43, 44, 60 }) |protocol| {
        frame[20] = protocol;
        try std.testing.expect(!check_rx(&frame, .good).accept);
        try std.testing.expectError(error.Malformed, prepare_tx(&frame));
    }
}

test "noninitial IPv6 fragment pointing to an extension is dropped" {
    var frame: [14 + 40 + 8 + 8]u8 = @splat(0);
    frame[12..14].* = .{ 0x86, 0xdd };
    frame[14] = 0x60;
    frame[19] = 16;
    frame[20] = 44; // Fragment header.
    frame[54] = 60; // Destination options in the fragmented part.
    frame[57] = 8; // Fragment offset is one eight-byte unit.
    try std.testing.expect(!check_rx(&frame, .good).accept);
    try std.testing.expectError(error.Malformed, prepare_tx(&frame));

    frame[54] = 17; // UDP is unambiguous and may be reassembled by lwIP.
    try std.testing.expect(check_rx(&frame, .good).accept);
}

test "unchecked IPv4 checks both header and TCP and rejects invalid lengths" {
    // Independently summed IPv4 and TCP headers for 192.0.2.1 -> 192.0.2.2.
    var frame = @as([14]u8, @splat(0)) ++ [_]u8{
        0x45, 0, 0, 40, 0, 0, 0, 0, 64, 6, 0xf6, 0xcc, 192,  0, 2, 1, 192,  0,    2, 2,
        0,    7, 0, 8,  0, 0, 0, 0, 0,  0, 0,    0,    0x50, 0, 0, 0, 0x2b, 0xd2, 0, 0,
    };
    frame[12] = 8;
    try std.testing.expectEqual(RxResult{ .accept = true, .software_tcp = true }, check_rx(&frame, .unchecked));
    frame[40] ^= 1;
    try std.testing.expectEqual(RxResult{ .accept = false, .software_tcp = true }, check_rx(&frame, .unchecked));
    frame[22] ^= 1;
    try std.testing.expectEqual(RxResult{ .accept = false }, check_rx(&frame, .unchecked));
    frame[17] = 41;
    try std.testing.expect(!check_rx(&frame, .good).accept);
    try std.testing.expectError(error.Malformed, prepare_tx(&frame));
}
