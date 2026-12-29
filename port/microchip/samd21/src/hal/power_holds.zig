//! Reasons not to enter Standby, counted for each kind. See docs/design/samd21-low-power.md.
const std = @import("std");
const microzig = @import("microzig");

pub const Hold = enum { usb, uart, i2c, audio_output, infrared, application };

var counters: Counters = .{};

/// Until the `release` of the same kind. Runs in any context.
pub fn hold(kind: Hold) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    counters.add(kind) catch @panic("too many holds against a standby");
}

/// Takes back one `hold`.
pub fn release(kind: Hold) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    counters.take(kind) catch @panic("released a hold against a standby that nobody has");
}

pub fn is_held(kind: Hold) bool {
    return counters.is_held(kind);
}

/// Several, since a driver can have more than one instance, and an application more than one reason.
pub const Counters = struct {
    counts: std.enums.EnumArray(Hold, u8) = .initFill(0),

    pub fn add(self: *Counters, kind: Hold) error{Overflow}!void {
        const count = self.counts.getPtr(kind);
        count.* = try std.math.add(u8, count.*, 1);
    }

    pub fn take(self: *Counters, kind: Hold) error{Overflow}!void {
        const count = self.counts.getPtr(kind);
        count.* = try std.math.sub(u8, count.*, 1);
    }

    pub fn is_held(self: *const Counters, kind: Hold) bool {
        // A handler can change it at any time.
        return @atomicLoad(u8, self.counts.getPtrConst(kind), .monotonic) != 0;
    }
};

test "each kind has its own count" {
    const expect = std.testing.expect;
    var counts: Counters = .{};
    for (std.enums.values(Hold)) |kind| {
        try std.testing.expectError(error.Overflow, counts.take(kind));
        try counts.add(kind);
        try counts.add(kind);
        try counts.take(kind);
        for (std.enums.values(Hold)) |other| try expect(counts.is_held(other) == (other == kind));
        try counts.take(kind);
        try expect(!counts.is_held(kind));
        for (0..255) |_| try counts.add(kind);
        try std.testing.expectError(error.Overflow, counts.add(kind));
        for (0..255) |_| try counts.take(kind);
        try expect(!counts.is_held(kind));
    }
}
