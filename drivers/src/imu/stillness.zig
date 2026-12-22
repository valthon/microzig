//! Foreground, allocation-free windows in physical units.
const std = @import("std");

pub const Stillness = struct {
    pub const Settings = struct {
        duration_us: u64,
        gyro_variation_dps: f32 = 1,
        gravity_variation_deg: ?f32 = null,
    };
    pub const Mean = struct { accel: [3]f32, gyro: [3]f32 };
    settings: Settings,
    start: ?u64 = null,
    last: u64 = 0,
    count: u64 = 0,
    mean: Mean = .{ .accel = @splat(0), .gyro = @splat(0) },
    minimum: [3]f32 = @splat(0),
    maximum: [3]f32 = @splat(0),
    direction: [3]f32 = @splat(0),

    pub fn init(settings: Settings) Stillness {
        return .{ .settings = settings };
    }

    pub fn reset(self: *Stillness) void {
        self.* = init(self.settings);
    }

    /// Call reset on a sensor discontinuity. Non-monotonic samples restart the window.
    pub fn update(self: *Stillness, timestamp_us: u64, accel: [3]f32, gyro: [3]f32) ?Mean {
        var norm_squared: f32 = 0;
        for (accel, gyro) |a, g| {
            if (!std.math.isFinite(a) or !std.math.isFinite(g)) {
                self.reset();
                return null;
            }
            norm_squared += a * a;
        }
        const norm = @sqrt(norm_squared);
        if (norm < 0.95 or norm > 1.05) {
            self.reset();
            return null;
        }
        var direction: [3]f32 = undefined;
        for (&direction, accel) |*d, a| d.* = a / norm;
        var restart = self.start == null or timestamp_us <= self.last;
        if (!restart) {
            for (gyro, self.minimum, self.maximum) |g, lo, hi| {
                if (@max(g, hi) - @min(g, lo) >= self.settings.gyro_variation_dps) restart = true;
            }
            if (self.settings.gravity_variation_deg) |limit| {
                var dot: f32 = 0;
                for (direction, self.direction) |a, b| dot += a * b;
                if (dot < @cos(limit * std.math.pi / 180)) restart = true;
            }
        }
        if (restart) {
            self.reset();
            self.start = timestamp_us;
            self.minimum = gyro;
            self.maximum = gyro;
            self.direction = direction;
        }
        self.last = timestamp_us;
        self.count += 1;
        const n: f32 = @floatFromInt(self.count);
        for (0..3) |axis| {
            self.minimum[axis] = @min(self.minimum[axis], gyro[axis]);
            self.maximum[axis] = @max(self.maximum[axis], gyro[axis]);
            self.mean.accel[axis] += (accel[axis] - self.mean.accel[axis]) / n;
            self.mean.gyro[axis] += (gyro[axis] - self.mean.gyro[axis]) / n;
        }
        return if (timestamp_us - self.start.? >= self.settings.duration_us) self.mean else null;
    }
};

test "stillness requires a full quiet window with gravity near one g" {
    var detector = Stillness.init(.{ .duration_us = 2_000_000, .gravity_variation_deg = 2 });
    try std.testing.expectEqual(null, detector.update(0, .{ 0, 0, 1 }, .{ 4, 0, 0 }));
    const mean = detector.update(2_000_000, .{ 0, 0, 1 }, .{ 4.5, 0, 0 }).?;
    try std.testing.expectEqual(@as(f32, 4.25), mean.gyro[0]);
    try std.testing.expectEqual(null, detector.update(2_100_000, .{ 0, 0, 1 }, .{ 5, 0, 0 }));
    try std.testing.expectEqual(null, detector.update(4_100_000, .{ 1, 0, 0 }, .{ 5, 0, 0 }));
    try std.testing.expectEqual(null, detector.update(6_100_000, .{ 0, 0, 0 }, .{ 5, 0, 0 }));
    try std.testing.expectEqual(null, detector.update(8_100_000, .{ 0, 0, 1 }, .{ 5, 0, 0 }));
    try std.testing.expectEqual(null, detector.update(8_000_000, .{ 0, 0, 1 }, .{ 5, 0, 0 }));
}
