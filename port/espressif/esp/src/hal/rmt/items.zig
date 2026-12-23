//! RMT pulse codes shared by every ESP RMT binding. Pure: host tests import
//! this file without microzig. C3 TRM v1.4 §33.3.2; S31 TRM v0.2 §32.3.2.1.
const std = @import("std");

/// Words in one channel RAM block (C3 TRM v1.4 §33.3.2; S31 TRM v0.2 §32.3.2.2).
pub const block_words = 48;

/// Two pulse codes, low half first. A zero duration terminates transmission.
pub const Item = packed struct(u32) {
    duration0: u15,
    level0: u1,
    duration1: u15,
    level1: u1,

    pub const end: Item = @bitCast(@as(u32, 0));
};

/// Encode bytes MSB first. Pass bytes in GRB order for WS2812 LEDs. Timing is
/// explicit in channel ticks so it stays valid across clock configurations.
/// Append the LED's required reset-low interval separately after transmission.
pub fn encode_ws2812(bytes: []const u8, output: []Item, zero: Item, one: Item) error{BufferFull}![]Item {
    if (bytes.len > output.len / 8) return error.BufferFull;
    var i: usize = 0;
    for (bytes) |byte| {
        var bit: u8 = 0x80;
        while (bit != 0) : (bit >>= 1) {
            output[i] = if (byte & bit == 0) zero else one;
            i += 1;
        }
    }
    return output[0..i];
}

test "WS2812 byte order, pulse packing and output capacity" {
    const zero: Item = .{ .duration0 = 3, .level0 = 1, .duration1 = 7, .level1 = 0 };
    const one: Item = .{ .duration0 = 6, .level0 = 1, .duration1 = 4, .level1 = 0 };
    var out: [16]Item = undefined;
    const encoded = try encode_ws2812(&.{ 0x81, 0x42 }, &out, zero, one);
    for (encoded, 0..) |item, i| {
        const high = i == 0 or i == 7 or i == 9 or i == 14;
        try std.testing.expectEqual(if (high) one else zero, item);
    }
    try std.testing.expectEqual(@as(u32, 0x0007_8003), @as(u32, @bitCast(zero)));
    try std.testing.expectError(error.BufferFull, encode_ws2812(&.{0}, out[0..7], zero, one));
    try std.testing.expectEqual(@as(usize, 0), (try encode_ws2812(&.{}, &out, zero, one)).len);
}
