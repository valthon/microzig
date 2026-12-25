//! Summarize the readings of one touch pad.
const std = @import("std");

pub const TouchStats = struct {
    readings: u32 = 0,
    saturated: u32 = 0,
    lowest: u32 = std.math.maxInt(u32),
    highest: u32 = 0,
    sum: u64 = 0,

    pub fn add(stats: *TouchStats, ticks: u32, saturated: bool) void {
        stats.readings += 1;
        stats.saturated += @intFromBool(saturated);
        stats.lowest = @min(stats.lowest, ticks);
        stats.highest = @max(stats.highest, ticks);
        stats.sum += ticks;
    }

    /// Zero without readings.
    pub fn mean(stats: TouchStats) u32 {
        if (stats.readings == 0) return 0;
        return @intCast(stats.sum / stats.readings);
    }

    pub fn spread(stats: TouchStats) u32 {
        return stats.highest -| stats.lowest;
    }

    /// Whether these are the readings of a pad that nothing touches: a discharge
    /// that takes time and ends, and never varies as much as a release does.
    pub fn is_steady(stats: TouchStats, release_threshold: u32) bool {
        return stats.readings != 0 and stats.saturated == 0 and stats.lowest != 0 and
            stats.spread() < release_threshold;
    }
};

pub const Thresholds = struct { press: u32, release: u32 };

/// Thresholds at half and a quarter of the smallest rise that a finger caused, or
/// null if untouched pads vary so much that they could reach the lower one.
pub fn suggest(smallest_rise: u32, largest_spread: u32) ?Thresholds {
    const thresholds: Thresholds = .{ .press = smallest_rise / 2, .release = smallest_rise / 4 };
    if (thresholds.release == 0 or largest_spread >= thresholds.release) return null;
    return thresholds;
}

const testing = std.testing;

fn summarize(readings: []const u32) TouchStats {
    var stats: TouchStats = .{};
    for (readings) |ticks| stats.add(ticks, false);
    return stats;
}

test "a pad that varies a little is steady" {
    const stats = summarize(&.{ 7200, 7350, 7100, 7150 });
    try testing.expectEqual(7200, stats.mean());
    try testing.expectEqual(250, stats.spread());
    try testing.expect(stats.is_steady(750));
}

test "a pad that changes as much as a touch does, never discharges or does not charge is not steady" {
    try testing.expect(!summarize(&.{ 7200, 7950 }).is_steady(750));
    try testing.expect(!summarize(&.{ 0, 0 }).is_steady(750));
    var saturated = summarize(&.{16000});
    saturated.add(16000, true);
    try testing.expect(!saturated.is_steady(750));
}

test "no readings are not steady" {
    const none: TouchStats = .{};
    try testing.expectEqual(0, none.mean());
    try testing.expectEqual(0, none.spread());
    try testing.expect(!none.is_steady(750));
}

test "thresholds lie between the noise and the weakest touch" {
    try testing.expectEqual(Thresholds{ .press = 2000, .release = 1000 }, suggest(4000, 200).?);
    try testing.expectEqual(null, suggest(4000, 1000));
    try testing.expectEqual(null, suggest(3, 0));
    try testing.expectEqual(null, suggest(0, 0));
}
