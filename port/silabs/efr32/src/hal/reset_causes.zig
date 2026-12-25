const std = @import("std");

// EFR32xG24 RM §12.5.16: POR through IOVDD0BOD (0–11) and SETAMPER
// (13) are causes. VREGIN is a comparator snapshot.
pub fn decode(raw: u32) u32 {
    return raw & 0x2fff;
}

test "reset cause drops VREGIN and reserved bits and retains every cause" {
    try std.testing.expectEqual(@as(u32, 0), decode(0xffff_d000));
    try std.testing.expectEqual(@as(u32, 1), decode(0x8000_0001));
    try std.testing.expectEqual(@as(u32, 0x2fff), decode(0xffff_ffff));
}
