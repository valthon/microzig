const std = @import("std");
const fusion = @import("root.zig");
const drivers = @import("drivers");
const IMU = drivers.base.IMU;
const Attitude = @This();
pub const Calibration = struct {
    misalignment: [3][3]f32 = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    sensitivity: [3]f32 = @splat(1),
    offset: [3]f32 = @splat(0),
    fn apply(self: Calibration, v: [3]f32) [3]f32 {
        var result: [3]f32 = @splat(0);
        for (0..3) |i| for (0..3) |j| {
            result[i] += self.misalignment[i][j] * (v[j] - self.offset[j]) * self.sensitivity[j];
        };
        return result;
    }
};
pub const Settings = struct {
    convention: fusion.Convention = .nwu,
    gain: f32 = 0.5,
    acceleration_rejection: f32 = 10,
    rejection_timeout: f32 = 5,
    stationary_threshold: f32 = 3,
    stationary_period: f32 = 3,
    max_gap_us: ?u64 = null,
    accel: Calibration = .{},
    gyro: Calibration = .{},
};
pub const Result = struct { status: enum { skipped, applied, restarted }, gap: bool };
settings: Settings,
applied: IMU.Applied,
mount: drivers.imu.Mount,
ahrs: fusion.Ahrs,
bias: fusion.Bias,
stillness: drivers.imu.Stillness,
last: ?u64 = null,
initial_startup: bool = true,
max_gap_us: u64,

pub fn init(settings: Settings, applied: IMU.Applied, mount: drivers.imu.Mount) error{Unsupported}!Attitude {
    if (applied.accel_range_g == null or applied.gyro_range_dps == null or applied.rate_mhz < 10_000) return error.Unsupported;
    const nominal = (1_000_000_000 + @as(u64, applied.rate_mhz) - 1) / applied.rate_mhz;
    const gap = settings.max_gap_us orelse @max(100_000, 3 * nominal);
    if (gap < 2 * nominal or gap > 1_000_000) return error.Unsupported;
    const rate = @as(f32, @floatFromInt(applied.rate_mhz)) / 1000;
    return .{
        .settings = settings,
        .applied = applied,
        .mount = mount,
        .max_gap_us = gap,
        .ahrs = fusion.Ahrs.init(.{ .sample_rate = rate, .convention = settings.convention, .gain = settings.gain, .gyroscope_range = @floatFromInt(applied.gyro_range_dps.?), .acceleration_rejection = settings.acceleration_rejection, .rejection_timeout = settings.rejection_timeout }),
        .bias = fusion.Bias.init(.{ .sample_rate = rate, .stationary_threshold = settings.stationary_threshold, .stationary_period = settings.stationary_period }),
        .stillness = drivers.imu.Stillness.init(.{ .duration_us = @intFromFloat(settings.stationary_period * 1e6), .gravity_variation_deg = 2 }),
    };
}
pub fn reconfigure(self: *Attitude, applied: IMU.Applied) error{Unsupported}!void {
    var next = try init(self.settings, applied, self.mount);
    next.bias.set_offset(self.bias.offset());
    self.* = next;
}
pub fn update(self: *Attitude, frame: IMU.Frame) Result {
    var result: Result = .{ .status = .skipped, .gap = frame.flags.gap_before };
    if (!frame.flags.accel or !frame.flags.gyro) return result;
    var period = 1000 / @as(f32, @floatFromInt(self.applied.rate_mhz));
    result.status = .applied;
    if (self.last) |last| {
        if (frame.timestamp_us <= last) {
            result.status = .skipped;
            return result;
        }
        const dt = frame.timestamp_us - last;
        if (dt > self.max_gap_us) {
            self.ahrs.restart();
            self.stillness.reset();
            result.status = .restarted;
        } else period = @as(f32, @floatFromInt(dt)) / 1e6;
    }
    if (frame.flags.gap_before) self.stillness.reset();
    const accel = self.settings.accel.apply(self.mount.apply(f32, IMU.accel_g(frame, self.applied)));
    const gyro = self.settings.gyro.apply(self.mount.apply(f32, IMU.gyro_dps(frame, self.applied)));
    if (self.stillness.update(frame.timestamp_us, accel, gyro)) |mean| {
        var under_cap = true;
        var outside_threshold = false;
        for (mean.gyro, self.bias.offset()) |raw, offset| {
            under_cap = under_cap and @abs(raw) <= 10;
            outside_threshold = outside_threshold or @abs(raw - offset) > self.settings.stationary_threshold;
        }
        if (under_cap and outside_threshold) self.bias.set_offset(mean.gyro);
    }
    if (self.ahrs.flags().startup) period = @min(period, 0.1);
    self.ahrs.update(self.bias.update(gyro), accel, period, self.initial_startup);
    if (!self.ahrs.flags().startup) self.initial_startup = false;
    self.last = frame.timestamp_us;
    return result;
}
pub fn quaternion(self: *const Attitude) fusion.Quaternion {
    return self.ahrs.quaternion();
}
pub fn euler(self: *const Attitude) fusion.Euler {
    return self.ahrs.euler();
}
pub fn gravity(self: *const Attitude) [3]f32 {
    return self.ahrs.gravity();
}
pub fn linear_acceleration(self: *const Attitude) [3]f32 {
    return self.ahrs.linear_acceleration();
}
pub fn earth_acceleration(self: *const Attitude) [3]f32 {
    return self.ahrs.earth_acceleration();
}
pub fn flags(self: *const Attitude) fusion.Flags {
    return self.ahrs.flags();
}

const test_applied: IMU.Applied = .{ .rate_mhz = 100_000, .accel_range_g = 16, .gyro_range_dps = 2000, .batch_frames = 1, .accel_ng_per_lsb = 488_000, .gyro_ndps_per_lsb = 70_000_000, .service_deadline_us = null };
fn sample(time: u64) IMU.Frame {
    return .{ .timestamp_us = time, .accel = .{ 0, 0, 2049 }, .gyro = @splat(0), .flags = .{ .accel = true, .gyro = true, .gap_before = false } };
}
test "frame precedence, startup at 10 Hz and slower sampling, reconfigure" {
    var a = try init(.{}, test_applied, .identity);
    var frame = sample(0);
    frame.flags.gyro = false;
    try std.testing.expectEqual(.skipped, a.update(frame).status);
    frame.flags.gyro = true;
    try std.testing.expectEqual(.applied, a.update(frame).status);
    try std.testing.expectEqual(.skipped, a.update(frame).status);
    frame.timestamp_us = 200_000;
    frame.flags.gap_before = true;
    try std.testing.expectEqual(.restarted, a.update(frame).status);
    try std.testing.expect(a.update(frame).gap);
    for (1..800) |i| _ = a.update(sample(200_000 + i * 100_000));
    try std.testing.expect(!a.ahrs.flags().startup);
    var slow = test_applied;
    slow.rate_mhz = 10_000;
    try a.reconfigure(slow);
    for (0..800) |i| _ = a.update(sample(i * 100_000));
    try std.testing.expect(!a.ahrs.flags().startup);
    slow.rate_mhz = 9_999;
    try std.testing.expectError(error.Unsupported, a.reconfigure(slow));
}

test "upstream sensor_data CSV equivalence with quantised advanced example" {
    var a = try init(.{}, test_applied, .identity);
    var direct = fusion.Ahrs.init(.{ .sample_rate = 100, .gyroscope_range = 2000 });
    var bias = fusion.Bias.init(.{ .sample_rate = 100 });
    var lines = std.mem.splitScalar(u8, @embedFile("sensor_data"), '\n');
    _ = lines.next();
    var previous: ?u64 = null;
    var startup = true;
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, "\r ").len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ',');
        const time = try std.fmt.parseFloat(f64, fields.next().?);
        var frame = sample(@intFromFloat(time * 1e6));
        for (&frame.gyro) |*v| v.* = @intFromFloat(@round((try std.fmt.parseFloat(f32, fields.next().?)) / 0.07));
        for (&frame.accel) |*v| v.* = @intFromFloat(@round((try std.fmt.parseFloat(f32, fields.next().?)) / 0.000488));
        const dt: f32 = if (previous) |last| @as(f32, @floatFromInt(frame.timestamp_us - last)) / 1e6 else 0.01;
        direct.update(bias.update(IMU.gyro_dps(frame, test_applied)), IMU.accel_g(frame, test_applied), dt, startup);
        if (!direct.flags().startup) startup = false;
        previous = frame.timestamp_us;
        _ = a.update(frame);
        try std.testing.expectEqualDeep(direct.quaternion(), a.quaternion());
    }
}
test "bias cap and gravity direction guard; vertical ambiguity" {
    for ([_]f32{ 4, 11 }) |rate| {
        var a = try init(.{}, test_applied, .identity);
        for (0..350) |i| {
            var f = sample(i * 10_000);
            f.gyro[2] = @intFromFloat(rate / 0.07);
            _ = a.update(f);
        }
        try std.testing.expectEqual(rate < 10, a.bias.offset()[2] > 3);
    }
    var a = try init(.{}, test_applied, .identity);
    for (0..350) |i| {
        var f = sample(i * 10_000);
        const angle = @as(f32, @floatFromInt(i)) * 0.001;
        f.accel = .{ @intFromFloat(2049 * @sin(angle)), 0, @intFromFloat(2049 * @cos(angle)) };
        f.gyro[1] = 57;
        _ = a.update(f);
    }
    try std.testing.expectEqual(@as(f32, 0), a.bias.offset()[1]);
}

test "physical rotation, tilt convergence and heading across restart and overrange" {
    var a = try init(.{}, test_applied, .identity);
    for (0..400) |i| _ = a.update(sample(i * 10_000));
    for (400..500) |i| {
        var f = sample(i * 10_000);
        f.gyro[2] = 1286;
        _ = a.update(f);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 90), a.euler().yaw, 2);
    const heading = a.euler().yaw;
    try std.testing.expectEqual(.restarted, a.update(sample(6_000_000)).status);
    try std.testing.expectApproxEqAbs(heading, a.euler().yaw, 0.1);
    var over = sample(6_010_000);
    over.gyro[2] = 30_000;
    _ = a.update(over);
    try std.testing.expect(a.ahrs.flags().overrange_recovery);
    try std.testing.expect(@abs(a.euler().yaw) > 60);
    var tilt = try init(.{}, test_applied, .identity);
    for (0..1000) |i| {
        var f = sample(i * 10_000);
        f.accel = .{ 0, 1024, 1774 };
        _ = tilt.update(f);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 30), tilt.euler().roll, 1);
}
