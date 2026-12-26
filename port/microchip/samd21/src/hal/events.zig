//! Who has which channel of the event system. See docs/design/samd21.md. The owners write its registers, and
//! nobody resets it. "DS" is DS40001882L.
const std = @import("std");
const rules = @import("dmac_rules.zig");

/// From the pin of the infrared receiver to its timer.
pub const infrared: u4 = 0;

/// Starts a DMAC channel of a ring. These are the channels after the one above.
pub fn starts(dmac_channel: u2) u4 {
    return infrared + 1 + @as(u4, dmac_channel);
}

/// The event input of a DMAC channel, DS Table 24-2.
pub fn user_of(dmac_channel: u2) u5 {
    return dmac_channel;
}

/// The event output of a DMAC channel, DS Table 24-3.
pub fn generator_of(dmac_channel: u2) u7 {
    return 0x1e + @as(u7, dmac_channel);
}

test "each channel has one owner" {
    var used: std.StaticBitSet(12) = .empty;
    used.set(infrared);
    for (0..rules.ring_channel_count) |dmac_channel| {
        const channel = starts(@intCast(dmac_channel));
        try std.testing.expect(!used.isSet(channel));
        used.set(channel);
    }
}
