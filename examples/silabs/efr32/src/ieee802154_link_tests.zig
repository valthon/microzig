const std = @import("std");
const drivers = @import("drivers");
const link = @import("ieee802154_link_frames.zig").Link(drivers);
const Interface = drivers.base.IEEE802154_Radio;

const Cipher = struct {
    pub fn encrypt(_: Cipher, output: *[16]u8, input: *const [16]u8) error{}!void {
        std.crypto.core.aes.Aes128.initEnc(link.key).encrypt(output, input);
    }
};

const extended: [8]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8 };

fn receive(counters: *link.Counters, bytes: []const u8) ?u16 {
    const frame: Interface.RxFrame = .{ .bytes = bytes, .fcs = @splat(0), .channel = 25, .rssi = -40, .lqi = 255, .timestamp_us = null };
    return link.receive(counters, Cipher{}, &frame);
}

/// A secured frame as the driver of the sender completes it.
fn sealed_frame() ![link.secured_len]u8 {
    var frame = link.secured_frame(1, 2, extended);
    const counter = 0x01020304;
    std.mem.writeInt(u32, frame[16..20], counter, .little);
    const body = frame[link.secured_header_len..];
    try drivers.ieee802154.ccm.seal(
        Cipher{},
        .{ .extended = extended, .counter = counter, .level = link.security_level },
        frame[0..link.secured_header_len],
        link.payload,
        body[0..link.payload.len],
        body[link.payload.len..],
    );
    return frame;
}

test "a frame of the other board is counted" {
    var counters: link.Counters = .{};
    try std.testing.expectEqual(2, receive(&counters, &link.data_frame(1, link.broadcast, 2)));
    try std.testing.expectEqual(null, receive(&counters, &try sealed_frame()));
    try std.testing.expectEqual(2, counters.received);
    try std.testing.expectEqual(1, counters.secured);
    try std.testing.expectEqual(0, counters.refused);
    try std.testing.expectEqual(-40, counters.last_rssi);
}

test "a changed frame is refused" {
    var counters: link.Counters = .{};
    for (0..link.secured_len) |i| {
        var frame = try sealed_frame();
        frame[i] ^= 0x04;
        _ = receive(&counters, &frame);
        try std.testing.expectEqual(i + 1, counters.refused);
    }
    try std.testing.expectEqual(0, counters.secured);
}

test "a frame without a counter is refused" {
    var counters: link.Counters = .{};
    var frame = try sealed_frame();
    // Key ID mode 2 with the counter left out: a key source of 4 octets is in its place.
    frame[15] = link.security_level | 2 << 3 | 1 << 5;
    const header = try drivers.ieee802154.frame.parse(&frame);
    try std.testing.expectEqual(null, header.security.?.counter);
    try std.testing.expectEqual(link.secured_header_len, header.payload_offset);
    try std.testing.expectEqual(null, receive(&counters, &frame));
    try std.testing.expectEqual(1, counters.refused);
    _ = receive(&counters, &try sealed_frame());
    try std.testing.expectEqual(1, counters.secured);
}

test "every header is taken" {
    var counters: link.Counters = .{};
    const genuine = try sealed_frame();
    var count: u32 = 0;
    for (0..1 << 16) |control| for ([_]u8{ 0, 1, 2, 3 }) |key_mode| for ([_]u8{ 0, 1 << 5 }) |suppressed| {
        var frame = genuine;
        std.mem.writeInt(u16, frame[0..2], @intCast(control), .little);
        frame[15] = link.security_level | key_mode << 3 | suppressed;
        _ = receive(&counters, &frame);
        count += 1;
    };
    try std.testing.expectEqual(count, counters.received);
    try std.testing.expectEqual(1, counters.secured);
    try std.testing.expectEqual(count - 1, counters.refused);
    // Too short for any field, and as long as a plain frame.
    for (0..link.secured_len) |len| _ = receive(&counters, genuine[0..len]);
    try std.testing.expectEqual(1, counters.secured);
}
