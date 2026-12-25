//! What a stream of accelerometer frames delivered: its rate, its losses, and
//! the acceleration it measured.
const std = @import("std");

/// The magnitude to expect from a board at rest. LIS3DH DocID17530 Rev 2 §2.1
/// gives a typical zero-g offset of ±40 mg for each axis, which adds up to
/// 69 mg along a diagonal. Typical values are not guaranteed, so allow twice
/// that.
pub const gravity_mg = 1000;
pub const gravity_tolerance_mg = 140;

pub const StreamStats = struct {
    frames: u32 = 0,
    /// Frames marked as following a loss.
    gaps: u32 = 0,
    /// Losses with a known size, in frames, and losses without one.
    lost_frames: u32 = 0,
    unknown_losses: u32 = 0,
    /// Frames that are not later than the one before.
    disordered: u32 = 0,
    services: u32 = 0,
    first_service_us: u64 = 0,
    last_service_us: u64 = 0,
    /// The frames of the first service were sampled before it.
    frames_after_first_service: u32 = 0,
    last_frame_us: ?u64 = null,
    sum: [3]i64 = @splat(0),
    lowest: [3]i32 = @splat(std.math.maxInt(i32)),
    highest: [3]i32 = @splat(std.math.minInt(i32)),

    pub fn add_frame(self: *StreamStats, timestamp_us: u64, accel: [3]i32, gap_before: bool) void {
        self.frames += 1;
        if (gap_before) self.gaps += 1;
        if (self.last_frame_us) |last| {
            if (timestamp_us <= last) self.disordered += 1;
        }
        self.last_frame_us = timestamp_us;
        for (accel, &self.sum, &self.lowest, &self.highest) |value, *sum, *lowest, *highest| {
            sum.* += value;
            lowest.* = @min(lowest.*, value);
            highest.* = @max(highest.*, value);
        }
    }

    /// Account for one service that ended at `now_us`. `lost_frames` is null for a
    /// loss of unknown size.
    pub fn add_service(self: *StreamStats, now_us: u64, frames: usize, lost_frames: ?u32) void {
        if (lost_frames) |lost| self.lost_frames +|= lost else self.unknown_losses += 1;
        if (frames == 0) return;
        if (self.services == 0) {
            self.first_service_us = now_us;
        } else {
            self.frames_after_first_service += @intCast(frames);
        }
        self.services += 1;
        self.last_service_us = now_us;
    }

    pub fn is_lossless(self: *const StreamStats) bool {
        return self.gaps == 0 and self.lost_frames == 0 and self.unknown_losses == 0;
    }

    /// The rate at which frames arrived in millihertz, by the host's clock. It is
    /// exact to one frame if each service empties the FIFO right after its watermark.
    pub fn rate_mhz(self: *const StreamStats) ?u32 {
        const elapsed = self.last_service_us - self.first_service_us;
        if (elapsed == 0) return null;
        return std.math.cast(u32, @as(u64, self.frames_after_first_service) * 1_000_000_000 / elapsed);
    }

    /// Mean acceleration in mg, or null without frames.
    pub fn mean_mg(self: *const StreamStats, ng_per_lsb: u32) ?[3]f32 {
        if (self.frames == 0) return null;
        var mean: [3]f32 = undefined;
        for (&mean, self.sum) |*value, sum|
            value.* = @as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(self.frames)) * to_mg(ng_per_lsb);
        return mean;
    }

    /// Highest minus lowest value of the axis that moved most, in mg.
    pub fn spread_mg(self: *const StreamStats, ng_per_lsb: u32) f32 {
        var spread: i32 = 0;
        for (self.lowest, self.highest) |lowest, highest| spread = @max(spread, highest -| lowest);
        return @as(f32, @floatFromInt(spread)) * to_mg(ng_per_lsb);
    }
};

fn to_mg(ng_per_lsb: u32) f32 {
    return @as(f32, @floatFromInt(ng_per_lsb)) * 1e-6;
}

pub fn magnitude(vector: [3]f32) f32 {
    return @sqrt(vector[0] * vector[0] + vector[1] * vector[1] + vector[2] * vector[2]);
}

pub fn is_gravity(magnitude_mg: f32) bool {
    return @abs(magnitude_mg - gravity_mg) <= gravity_tolerance_mg;
}

pub fn is_within_percent(measured: ?u32, nominal: u32, percent: u32) bool {
    const value = measured orelse return false;
    const difference: u64 = @max(value, nominal) - @min(value, nominal);
    return difference * 100 <= @as(u64, nominal) * percent;
}

/// The side that faces up by the strongest axis, in the order of `IMU.Face`:
/// x_up, x_down, y_up, y_down, z_up, z_down.
pub fn strongest_face(mean: [3]f32) usize {
    var axis: usize = 0;
    for (mean, 0..) |value, i| {
        if (@abs(value) > @abs(mean[axis])) axis = i;
    }
    return 2 * axis + @intFromBool(mean[axis] < 0);
}

const testing = std.testing;

test "the rate leaves out the frames of the first service" {
    var stats: StreamStats = .{};
    try testing.expectEqual(null, stats.rate_mhz());
    stats.add_service(1_000_000, 8, 0);
    try testing.expectEqual(null, stats.rate_mhz());
    for (1..11) |i| stats.add_service(1_000_000 + i * 80_000, 8, 0);
    try testing.expectEqual(100_000, stats.rate_mhz().?);
}

test "an empty service does not move the interval" {
    var stats: StreamStats = .{};
    stats.add_service(1_000_000, 4, 0);
    stats.add_service(1_040_000, 4, 0);
    stats.add_service(3_000_000, 0, 0);
    try testing.expectEqual(100_000, stats.rate_mhz().?);
    try testing.expect(stats.is_lossless());
}

test "each kind of loss ends a lossless stream" {
    var known: StreamStats = .{};
    known.add_service(1, 1, 3);
    try testing.expectEqual(3, known.lost_frames);
    try testing.expect(!known.is_lossless());

    var unknown: StreamStats = .{};
    unknown.add_service(1, 0, null);
    try testing.expectEqual(1, unknown.unknown_losses);
    try testing.expect(!unknown.is_lossless());

    var gap: StreamStats = .{};
    gap.add_frame(1, @splat(0), true);
    try testing.expect(!gap.is_lossless());
}

test "frames that go back or stand still in time are counted" {
    var stats: StreamStats = .{};
    for ([_]u64{ 10, 20, 20, 15, 30 }) |timestamp| stats.add_frame(timestamp, @splat(0), false);
    try testing.expectEqual(2, stats.disordered);
}

test "mean and spread are in mg" {
    var stats: StreamStats = .{};
    try testing.expectEqual(null, stats.mean_mg(62_500));
    try testing.expectEqual(0, stats.spread_mg(62_500));
    // ±2 g left-justified: 16 counts are 1 mg.
    stats.add_frame(1, .{ 160, -160, 16_000 }, false);
    stats.add_frame(2, .{ 320, -320, 16_320 }, false);
    const mean = stats.mean_mg(62_500).?;
    for ([_]f32{ 15, -15, 1010 }, mean) |expected, value|
        try testing.expectApproxEqAbs(expected, value, 0.01);
    try testing.expectApproxEqAbs(20, stats.spread_mg(62_500), 0.01);
}

test "gravity is accepted within twice the typical offset" {
    try testing.expect(is_gravity(1000));
    try testing.expect(is_gravity(861));
    try testing.expect(is_gravity(1139));
    try testing.expect(!is_gravity(859));
    try testing.expect(!is_gravity(1141));
    try testing.expect(!is_gravity(0));
    try testing.expectApproxEqAbs(1000, magnitude(.{ 600, 0, -800 }), 0.01);
}

test "a rate is compared with its nominal value in percent" {
    try testing.expect(is_within_percent(110_000, 100_000, 10));
    try testing.expect(is_within_percent(90_000, 100_000, 10));
    try testing.expect(!is_within_percent(110_001, 100_000, 10));
    try testing.expect(!is_within_percent(89_999, 100_000, 10));
    try testing.expect(!is_within_percent(null, 100_000, 10));
}

test "the strongest axis and its sign give the face" {
    try testing.expectEqual(4, strongest_face(.{ 10, -20, 990 }));
    try testing.expectEqual(5, strongest_face(.{ 10, -20, -990 }));
    try testing.expectEqual(0, strongest_face(.{ 900, 100, 100 }));
    try testing.expectEqual(3, strongest_face(.{ 10, -900, 100 }));
}
