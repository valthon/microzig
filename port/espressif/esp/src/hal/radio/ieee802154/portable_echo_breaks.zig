//! Bench evidence keyed by the admitted request's sequence. The MAC executor
//! and the foreground access it under the same interrupt mask.
const std = @import("std");

pub const Offer = struct {
    sequence: u8,
    deadline_us: u64,
    response_us: u32,
};

const Window = struct {
    sequence: u8,
    start_us: u64,
    deadline_us: u64,
};

pub const Windows = struct {
    pending: ?Offer = null,
    // The offer schedules bound overlap to the latest two requests.
    active: [2]?Window = @splat(null),
    seen: std.StaticBitSet(256) = .empty,

    pub inline fn admit(self: *Windows, offer: Offer) void {
        self.seen.unset(offer.sequence);
        self.pending = offer;
    }

    pub inline fn start(self: *Windows, at: u64) void {
        const offer = self.pending orelse return;
        self.pending = null;
        if (at > offer.deadline_us) return;
        for (&self.active) |*slot| {
            if (slot.*) |prior| {
                if (at <= prior.deadline_us) continue;
            }
            slot.* = .{
                .sequence = offer.sequence,
                .start_us = at,
                .deadline_us = @min(offer.deadline_us, at +| offer.response_us),
            };
            return;
        }
    }

    pub inline fn has_break(self: *const Windows, sequence: u8) bool {
        return self.seen.isSet(sequence);
    }

    pub inline fn record_break(self: *Windows, at: u64) void {
        for (&self.active) |*slot| {
            const window = slot.* orelse continue;
            if (at < window.start_us) continue;
            if (at <= window.deadline_us) self.seen.set(window.sequence);
            slot.* = null;
        }
    }
};

test "steady and startup RX break evidence survives the first drain after cutoff" {
    for ([_]u32{ 77_000, 1_000_000 }) |offer_us| {
        const offer_started = 100;
        const terminal = offer_started + offer_us - 1_000;
        const cutoff = offer_started + offer_us;
        for ([_]bool{ false, true }) |in_window| {
            var windows: Windows = .{};
            windows.admit(.{ .sequence = 12, .deadline_us = cutoff, .response_us = 49_488 });
            windows.record_break(terminal - 1);
            windows.start(terminal);
            if (in_window) windows.record_break(cutoff - 1);
            // The first drain happens after cutoff. A late break cannot
            // supply evidence or erase evidence from an earlier IRQ.
            windows.record_break(cutoff + 1);
            try std.testing.expectEqual(in_window, windows.has_break(12));
        }
    }
}

test "echo window uses the earlier deadline and credits overlapping sequences separately" {
    var windows: Windows = .{};
    windows.admit(.{ .sequence = 1, .deadline_us = 500, .response_us = 20 });
    windows.start(100);
    windows.admit(.{ .sequence = 2, .deadline_us = 115, .response_us = 20 });
    windows.start(105);
    windows.record_break(120);
    try std.testing.expect(windows.has_break(1));
    try std.testing.expect(!windows.has_break(2));

    windows.admit(.{ .sequence = 3, .deadline_us = 210, .response_us = 20 });
    windows.start(200);
    windows.admit(.{ .sequence = 4, .deadline_us = 220, .response_us = 20 });
    windows.start(205);
    windows.record_break(210);
    try std.testing.expect(windows.has_break(3));
    try std.testing.expect(windows.has_break(4));
}
