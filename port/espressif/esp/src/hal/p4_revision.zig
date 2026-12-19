const std = @import("std");

pub const Family = enum {
    v1,
    v3,

    pub fn limits(self: Family) struct { min: u16, max: u16 } {
        return switch (self) {
            .v1 => .{ .min = 0, .max = 199 },
            .v3 => .{ .min = 300, .max = 399 },
        };
    }

    pub fn supports(self: Family, revision: Revision) bool {
        const range = self.limits();
        const full = @as(u16, revision.major) * 100 + revision.minor;
        return full >= range.min and full <= range.max;
    }
};

pub const Revision = struct {
    major: u3,
    minor: u4,

    // ESP32-P4 SoC Errata v1.6, Chip Identification.
    pub fn decode(word: u32) Revision {
        return .{ .major = @as(u3, @truncate(word >> 23)) << 2 | @as(u2, @truncate(word >> 4)), .minor = @truncate(word) };
    }
};

pub const family: Family = if (std.Target.riscv.featureSetHas(@import("builtin").cpu.features, .b)) .v3 else .v1;

test "P4 wafer revision decoding and image family limits" {
    try std.testing.expectEqual(Revision{ .major = 5, .minor = 9 }, Revision.decode(0x800019));
    try std.testing.expectEqual(Revision{ .major = 3, .minor = 0 }, Revision.decode(0x30));
    try std.testing.expect(Family.v1.supports(Revision.decode(0x00)));
    try std.testing.expect(Family.v1.supports(Revision.decode(0x1f)));
    try std.testing.expect(!Family.v1.supports(Revision.decode(0x20)));
    try std.testing.expect(!Family.v3.supports(Revision.decode(0x2f)));
    try std.testing.expect(Family.v3.supports(Revision.decode(0x3f)));
    try std.testing.expect(!Family.v3.supports(Revision.decode(0x800000)));
}
