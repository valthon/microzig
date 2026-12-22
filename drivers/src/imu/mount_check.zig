//! Foreground pose measurement in raw chip axes. Operator waits have no deadline.
const std = @import("std");
const Mount = @import("mount.zig").Mount;
const Stillness = @import("stillness.zig").Stillness;
pub const MountCheck = struct {
    pub const Pose = enum { top_face_up, usb_up, left_edge_up, complete };
    pub const Reading = struct { pose: Pose, axis: i8, duration_us: u64, angle_error_deg: f32, result: enum { pass, fail, inconclusive, resumed }, mount: ?Mount };
    pose: Pose = .top_face_up,
    detector: Stillness = Stillness.init(.{ .duration_us = 2_000_000 }),
    mount: ?Mount = null,
    z_axis: i8 = 0,
    previous_gravity: [3]f32 = @splat(0),
    bias: [3]f32 = @splat(0),
    q: [4]f32 = .{ 1, 0, 0, 0 },
    last: ?u64 = null,
    move_start: ?u64 = null,
    broken: bool = false,
    /// A move sample reached this rate, so the integrated rotation is short.
    clipped: bool = false,
    failed: bool = false,
    /// Set by an inconclusive move: the board must return to the pose the move started from
    /// (a still window within about 25° of its gravity) before the move can be measured again.
    /// Until then still windows are ignored, wherever the board is; the return gives a reading
    /// for the source pose with result `resumed`.
    returning: bool = false,
    /// Gyro magnitude per axis at which a sample counts as clipped; set it
    /// just under the configured range.
    gyro_limit_dps: f32 = std.math.inf(f32),

    pub fn update(self: *MountCheck, timestamp: u64, accel: [3]f32, gyro: [3]f32, gap: bool) ?Reading {
        if (self.pose == .complete) return null;
        if (gap or (self.last != null and timestamp <= self.last.?)) {
            self.detector.reset();
            self.broken = true;
        }
        if (self.last) |last| if (timestamp > last and self.pose != .top_face_up and !self.returning) {
            if (self.move_start == null) {
                var moving = false;
                for (gyro, self.bias) |g, b| moving = moving or @abs(g - b) >= 1;
                var accel_norm: f32 = 0;
                for (accel) |a| accel_norm += a * a;
                accel_norm = @sqrt(accel_norm);
                var dot: f32 = 0;
                for (accel, self.previous_gravity) |a, b| dot += a * b / accel_norm;
                if (moving or !(dot >= 0.99)) {
                    self.move_start = last;
                    self.detector.reset();
                }
            }
            if (self.move_start != null) {
                for (gyro) |g| self.clipped = self.clipped or @abs(g) >= self.gyro_limit_dps;
                const dt = @as(f32, @floatFromInt(timestamp - last)) / 1e6;
                var w: [3]f32 = undefined;
                for (&w, gyro, self.bias) |*v, g, b| v.* = (g - b) * std.math.pi / 360 * dt;
                const q = self.q;
                self.q = .{ q[0] - q[1] * w[0] - q[2] * w[1] - q[3] * w[2], q[1] + q[0] * w[0] + q[2] * w[2] - q[3] * w[1], q[2] + q[0] * w[1] - q[1] * w[2] + q[3] * w[0], q[3] + q[0] * w[2] + q[1] * w[1] - q[2] * w[0] };
                var norm: f32 = 0;
                for (self.q) |v| norm += v * v;
                for (&self.q) |*v| v.* /= @sqrt(norm);
            }
        };
        self.last = timestamp;
        const mean = self.detector.update(timestamp, accel, gyro) orelse return null;
        var norm: f32 = 0;
        for (mean.accel) |v| norm += v * v;
        norm = @sqrt(norm);
        var axis: usize = 0;
        for (1..3) |i| if (@abs(mean.accel[i]) > @abs(mean.accel[axis])) {
            axis = i;
        };
        if (@abs(mean.accel[axis]) / norm < @cos(10.0 * std.math.pi / 180.0)) return null;
        const signed: i8 = @as(i8, @intCast(axis + 1)) * (if (mean.accel[axis] > 0) @as(i8, 1) else -1);
        // The next pose must differ; a held pose must not satisfy another prompt.
        if (self.pose != .top_face_up) {
            var dot: f32 = 0;
            for (mean.accel, self.previous_gravity) |a, b| dot += a * b / norm;
            if (dot > 0.9) {
                // Still again in the source pose, after a wait or a small
                // adjustment: the move starts from this window. A long wait
                // must neither integrate drift nor keep an older bias, clock
                // or gap.
                for (&self.previous_gravity, mean.accel) |*a, b| a.* = b / norm;
                self.bias = mean.gyro;
                self.q = .{ 1, 0, 0, 0 };
                self.move_start = null;
                self.broken = false;
                self.clipped = false;
                self.detector.reset();
                if (!self.returning) return null;
                // The return after an inconclusive move is reported, so the operator knows
                // the move can be made again.
                self.returning = false;
                const source: Pose = @fromBackingInt(@backingInt(self.pose) - 1);
                return .{ .pose = source, .axis = signed, .duration_us = 0, .angle_error_deg = 0, .result = .resumed, .mount = self.mount };
            }
            if (self.returning) {
                self.detector.reset();
                return null;
            }
        }
        var reading: Reading = .{ .pose = self.pose, .axis = signed, .duration_us = 0, .angle_error_deg = 0, .result = .pass, .mount = null };
        if (self.pose != .top_face_up) {
            reading.duration_us = timestamp - (self.move_start orelse timestamp);
            const q = self.q;
            const v = self.previous_gravity;
            // Inverse quaternion rotates earth-fixed gravity into the new chip frame.
            const t = [3]f32{ 2 * (q[2] * v[2] - q[3] * v[1]), 2 * (q[3] * v[0] - q[1] * v[2]), 2 * (q[1] * v[1] - q[2] * v[0]) };
            const rotated = [3]f32{ v[0] - q[0] * t[0] + q[2] * t[2] - q[3] * t[1], v[1] - q[0] * t[1] + q[3] * t[0] - q[1] * t[2], v[2] - q[0] * t[2] + q[1] * t[1] - q[2] * t[0] };
            var dot: f32 = 0;
            for (rotated, mean.accel) |a, b| dot += a * b / norm;
            reading.angle_error_deg = std.math.acos(std.math.clamp(dot, -1, 1)) * 180 / std.math.pi;
            // A gap or a clipped sample leaves the integrated rotation unknown. Residual bias
            // grows with the move's length: past 60 s a move can still confirm the rotation but
            // not disprove it, and past 10 min it can do neither.
            const long = reading.duration_us > 60_000_000;
            const too_long = reading.duration_us > 600_000_000;
            if (self.broken or self.clipped or too_long or (long and reading.angle_error_deg > 15)) {
                reading.result = .inconclusive;
                reading.mount = self.mount;
                self.returning = true;
                self.move_start = null;
                self.q = .{ 1, 0, 0, 0 };
                self.broken = false;
                self.clipped = false;
                self.detector.reset();
                return reading;
            }
            if (reading.angle_error_deg > 15) reading.result = .fail;
        }
        switch (self.pose) {
            .top_face_up => self.z_axis = signed,
            .usb_up => {
                self.mount = Mount.from_gravity(self.z_axis, signed);
                if (self.mount == null) reading.result = .fail;
            },
            .left_edge_up => if (self.mount) |mount| {
                var chip: [3]f32 = @splat(0);
                chip[axis] = if (signed > 0) 1 else -1;
                if (mount.apply(f32, chip)[1] < 0.99) reading.result = .fail;
            } else {
                reading.result = .fail;
            },
            .complete => unreachable,
        }
        self.failed = self.failed or reading.result == .fail;
        if (self.failed) reading.result = .fail;
        reading.mount = self.mount;
        self.pose = @fromBackingInt(@intCast(@backingInt(self.pose) + 1));
        for (&self.previous_gravity, mean.accel) |*a, b| a.* = b / norm;
        self.bias = mean.gyro;
        self.move_start = null;
        self.q = .{ 1, 0, 0, 0 };
        self.broken = false;
        self.clipped = false;
        self.detector.reset();
        return reading;
    }
};

test "mount check measures all rotations with a vertical turn between poses" {
    for (std.enums.values(Mount)) |mount| {
        var basis: [3][3]f32 = undefined;
        for (0..3) |i| {
            for (0..3) |j| {
                var v: [3]f32 = @splat(0);
                v[j] = 1;
                basis[i][j] = mount.apply(f32, v)[i];
            }
        }
        var check: MountCheck = .{};
        var time: u64 = 0;
        for (0..201) |_| {
            _ = check.update(time, basis[2], @splat(0), false);
            time += 10_000;
        }
        try std.testing.expectEqual(.usb_up, check.pose);
        const order = [_]usize{ 2, 0, 1 };
        for (0..2) |move| {
            const from = basis[order[move]];
            const to = basis[order[move + 1]];
            // A turn around gravity changes heading, without changing measured gravity.
            for (0..100) |_| {
                var gyro: [3]f32 = undefined;
                for (&gyro, from) |*g, v| g.* = v * 30;
                _ = check.update(time, from, gyro, false);
                time += 10_000;
            }
            // After that heading turn, the physical tilt is still specified in chip axes.
            const axis = [3]f32{ from[2] * to[1] - from[1] * to[2], from[0] * to[2] - from[2] * to[0], from[1] * to[0] - from[0] * to[1] };
            for (1..101) |step| {
                const angle = @as(f32, @floatFromInt(step)) * std.math.pi / 200;
                var accel: [3]f32 = undefined;
                var gyro: [3]f32 = undefined;
                for (0..3) |i| {
                    accel[i] = from[i] * @cos(angle) + to[i] * @sin(angle);
                    gyro[i] = axis[i] * 90;
                }
                _ = check.update(time, accel, gyro, false);
                time += 10_000;
            }
            var reading: ?MountCheck.Reading = null;
            for (0..201) |_| {
                if (check.update(time, to, @splat(0), false)) |r| reading = r;
                time += 10_000;
            }
            try std.testing.expectEqual(.pass, reading.?.result);
        }
        try std.testing.expectEqual(.complete, check.pose);
        try std.testing.expectEqual(mount, check.mount.?);
    }
}

test "wrong gyro direction fails and a discontinuity is inconclusive" {
    for ([_]bool{ false, true }) |gap| {
        var check: MountCheck = .{};
        _ = check.update(0, .{ 0, 0, 1 }, @splat(0), false);
        _ = check.update(2_000_000, .{ 0, 0, 1 }, @splat(0), false);
        _ = check.update(3_000_000, .{ 1, 0, 0 }, @splat(0), gap);
        const reading = check.update(5_000_000, .{ 1, 0, 0 }, @splat(0), false).?;
        try std.testing.expectEqual(@as(@TypeOf(reading.result), if (gap) .inconclusive else .fail), reading.result);
        if (gap) try std.testing.expectEqual(.usb_up, check.pose);
        try std.testing.expectEqual(gap, check.returning);
    }
}

test "waiting in a pose has no move deadline" {
    var check: MountCheck = .{};
    _ = check.update(0, .{ 0, 0, 1 }, @splat(0), false);
    _ = check.update(2_000_000, .{ 0, 0, 1 }, @splat(0), false);
    _ = check.update(120_000_000, .{ 0, 0, 1 }, @splat(0), false);
    _ = check.update(121_000_000, .{ 1, 0, 0 }, @splat(0), false);
    const reading = check.update(123_000_000, .{ 1, 0, 0 }, @splat(0), false).?;
    try std.testing.expectEqual(@as(u64, 3_000_000), reading.duration_us);
    try std.testing.expectEqual(.fail, reading.result); // No gyro rotation was supplied.
}

fn waited_move(check: *MountCheck, time: *u64, from: [3]f32, to: [3]f32, drift: bool) !void {
    // Bias changes after the accepted pose; gyro and gravity can also drift
    // slowly throughout an unrestricted wait. Neither belongs to the move.
    var source = from;
    for (0..12000) |i| {
        const angle: f32 = if (drift) @as(f32, @floatFromInt(i)) * 0.000005 else 0;
        for (0..3) |axis| source[axis] = from[axis] * @cos(angle) + to[axis] * @sin(angle);
        try std.testing.expectEqual(null, check.update(time.*, source, .{ 0.2, 0, 0 }, false));
        time.* += 10000;
    }
    try std.testing.expectEqual(null, check.move_start);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), check.bias[0], 0.001);
    try std.testing.expectEqual([4]f32{ 1, 0, 0, 0 }, check.q);
    const start = source;
    var dot: f32 = 0;
    for (start, to) |a, b| dot += a * b;
    const angle = std.math.acos(std.math.clamp(dot, -1, 1));
    var tangent: [3]f32 = undefined;
    for (0..3) |axis| tangent[axis] = (to[axis] - start[axis] * dot) / @sin(angle);
    const omega = [3]f32{ start[2] * tangent[1] - start[1] * tangent[2], start[0] * tangent[2] - start[2] * tangent[0], start[1] * tangent[0] - start[0] * tangent[1] };
    for (1..301) |step| {
        const theta = angle * @as(f32, @floatFromInt(step)) / 300;
        var accel: [3]f32 = undefined;
        var gyro: [3]f32 = undefined;
        for (0..3) |axis| {
            accel[axis] = start[axis] * @cos(theta) + tangent[axis] * @sin(theta);
            gyro[axis] = omega[axis] * angle * 180 / std.math.pi / 3;
        }
        gyro[0] += 0.2;
        _ = check.update(time.*, accel, gyro, false);
        time.* += 10000;
    }
    var result: ?MountCheck.Reading = null;
    for (0..201) |_| {
        if (check.update(time.*, to, .{ 0.2, 0, 0 }, false)) |reading| result = reading;
        time.* += 10000;
    }
    try std.testing.expectEqual(.pass, result.?.result);
    try std.testing.expect(result.?.angle_error_deg < 1);
    try std.testing.expect(result.?.duration_us < 6000000);
}

test "latest still anchor excludes long residual bias and slow drift waits for both moves and retry" {
    for ([_]bool{ false, true }) |drift| {
        var check: MountCheck = .{};
        var time: u64 = 0;
        // A previous inconclusive move waits for the board to return to its source pose.
        check.pose = .usb_up;
        check.previous_gravity = .{ 0, 0, 1 };
        check.z_axis = 3;
        _ = check.update(0, .{ 1, 0, 0 }, @splat(0), true);
        _ = check.update(1000000, .{ 1, 0, 0 }, @splat(0), false);
        const retry = check.update(3000000, .{ 1, 0, 0 }, @splat(0), false).?;
        try std.testing.expectEqual(.inconclusive, retry.result);
        try std.testing.expectEqual(.usb_up, check.pose);
        for (0..201) |_| {
            _ = check.update(time, .{ 0, 0, 1 }, @splat(0), false);
            time += 10000;
        }
        try std.testing.expectEqual(.usb_up, check.pose);
        try waited_move(&check, &time, .{ 0, 0, 1 }, .{ 1, 0, 0 }, drift);
        try std.testing.expectEqual(.left_edge_up, check.pose);
        try waited_move(&check, &time, .{ 1, 0, 0 }, .{ 0, 1, 0 }, drift);
        try std.testing.expectEqual(.complete, check.pose);
    }
}

test "an adjustment in the source pose followed by a long wait re-anchors the move" {
    var check: MountCheck = .{};
    var time: u64 = 0;
    for (0..201) |_| {
        _ = check.update(time, .{ 0, 0, 1 }, @splat(0), false);
        time += 10000;
    }
    try std.testing.expectEqual(.usb_up, check.pose);
    // A one-second turn about gravity starts motion without leaving the pose.
    for (0..100) |_| {
        _ = check.update(time, .{ 0, 0, 1 }, .{ 0, 0, 30 }, false);
        time += 10000;
    }
    try std.testing.expect(check.move_start != null);
    // The residual bias during the wait must not reach the move.
    try waited_move(&check, &time, .{ 0, 0, 1 }, .{ 1, 0, 0 }, false);
    try std.testing.expectEqual(.left_edge_up, check.pose);
}

test "a clipped move is inconclusive, not a failure, and keeps the limit" {
    var check: MountCheck = .{ .gyro_limit_dps = 245 };
    var time: u64 = 0;
    for (0..201) |_| {
        _ = check.update(time, .{ 0, 0, 1 }, @splat(0), false);
        time += 10_000;
    }
    // A quarter turn about -y in 0.3 s, read through a gyro that clips at 250 dps.
    for (1..31) |step| {
        const angle = @as(f32, @floatFromInt(step)) * std.math.pi / 60;
        _ = check.update(time, .{ @sin(angle), 0, @cos(angle) }, .{ 0, -250, 0 }, false);
        time += 10_000;
    }
    var reading: ?MountCheck.Reading = null;
    for (0..201) |_| {
        if (check.update(time, .{ 1, 0, 0 }, @splat(0), false)) |r| reading = r;
        time += 10_000;
    }
    try std.testing.expectEqual(.inconclusive, reading.?.result);
    try std.testing.expectEqual(.usb_up, check.pose);
    try std.testing.expectEqual(@as(f32, 245), check.gyro_limit_dps);
}

test "waiting with a low accelerometer norm does not start the move clock" {
    var check: MountCheck = .{};
    var time: u64 = 0;
    for (0..201) |_| {
        _ = check.update(time, .{ 0, 0, 0.98 }, @splat(0), false);
        time += 10_000;
    }
    try std.testing.expectEqual(.usb_up, check.pose);
    for (0..1000) |_| {
        _ = check.update(time, .{ 0, 0, 0.98 }, @splat(0), false);
        time += 10_000;
        try std.testing.expectEqual(null, check.move_start);
    }
}

test "a slow move passes on its angle; a long move over the tolerance is inconclusive" {
    for ([_]f32{ 0, 1 }) |wrong| {
        var check: MountCheck = .{};
        var time: u64 = 0;
        for (0..201) |_| {
            _ = check.update(time, .{ 0, 0, 1 }, @splat(0), false);
            time += 10_000;
        }
        // Half the quarter turn, a 70 s hold in mid-air, then the rest. The wrong case reports
        // the gyro turning the other way.
        const sign: f32 = -(1 - 2 * wrong);
        var theta: f32 = 0;
        for (0..7200) |step| {
            const turning = step < 100 or step >= 7100;
            const rate: f32 = if (turning) 45 else 0;
            theta += rate * 0.01 * std.math.pi / 180;
            _ = check.update(time, .{ @sin(theta), 0, @cos(theta) }, .{ 0, sign * rate, 0 }, false);
            time += 10_000;
        }
        var result: ?MountCheck.Reading = null;
        for (0..201) |_| {
            if (check.update(time, .{ 1, 0, 0 }, @splat(0), false)) |reading| result = reading;
            time += 10_000;
        }
        try std.testing.expect(result.?.duration_us > 60_000_000);
        try std.testing.expectEqual(@as(@TypeOf(result.?.result), if (wrong == 0) .pass else .inconclusive), result.?.result);
    }
}

fn hold(check: *MountCheck, time: *u64, accel: [3]f32, gyro: [3]f32, samples: usize) ?MountCheck.Reading {
    var result: ?MountCheck.Reading = null;
    for (0..samples) |_| {
        time.* += 10_000;
        if (check.update(time.*, accel, gyro, false)) |reading| result = reading;
    }
    return result;
}

test "after an inconclusive move, only a return to the source pose resumes the check" {
    for ([_]MountCheck.Pose{ .usb_up, .left_edge_up }) |pose| {
        // usb_up moves from top face up (+z) to +x; left_edge_up moves from +x to +y.
        const source: [3]f32 = if (pose == .usb_up) .{ 0, 0, 1 } else .{ 1, 0, 0 };
        const target: [3]f32 = if (pose == .usb_up) .{ 1, 0, 0 } else .{ 0, 1, 0 };
        // Where the inconclusive move ended: the target, or top face up after left_edge_up.
        for ([_][3]f32{ target, .{ 0, 0, 1 } }) |end| {
            if (pose == .usb_up and end[2] == 1) continue;
            var check: MountCheck = .{ .pose = pose, .previous_gravity = source, .z_axis = 3, .mount = if (pose == .left_edge_up) Mount.from_gravity(3, 1) else null };
            var time: u64 = 0;
            _ = check.update(time, end, @splat(0), true);
            const inconclusive = hold(&check, &time, end, @splat(0), 300).?;
            try std.testing.expectEqual(.inconclusive, inconclusive.result);
            // The INCONCLUSIVE line still shows the mount measured so far.
            try std.testing.expectEqual(check.mount, inconclusive.mount);
            try std.testing.expectEqual(pose, check.pose);
            // Left in place for 10 min, with a zero-rate offset, a hand twitch and a knock.
            try std.testing.expectEqual(null, hold(&check, &time, end, .{ 4, -4, 4 }, 60_000));
            try std.testing.expectEqual(null, hold(&check, &time, end, .{ 0, 40, 0 }, 1));
            try std.testing.expectEqual(null, hold(&check, &time, .{ end[0] - 0.5, end[1] + 0.5, end[2] }, @splat(0), 1));
            try std.testing.expectEqual(null, hold(&check, &time, end, @splat(0), 300));
            // Lifted and put back in the same pose: still not the source.
            try std.testing.expectEqual(null, hold(&check, &time, .{ 0.7, 0.7, 0 }, .{ 0, 0, 40 }, 50));
            try std.testing.expectEqual(null, hold(&check, &time, end, @splat(0), 300));
            try std.testing.expect(check.returning);
            // Back in the source pose: re-anchored and reported, then the move counts.
            try std.testing.expectEqual(null, hold(&check, &time, .{ 0.7, 0.7, 0 }, .{ 0, 0, -40 }, 50));
            try std.testing.expectEqual(.resumed, hold(&check, &time, source, @splat(0), 300).?.result);
            try std.testing.expect(!check.returning);
            try waited_move(&check, &time, source, target, false);
            try std.testing.expectEqual(@as(MountCheck.Pose, @fromBackingInt(@backingInt(pose) + 1)), check.pose);
        }
    }
}

test "the return to the source pose after an inconclusive move is reported once" {
    var check: MountCheck = .{ .pose = .usb_up, .previous_gravity = .{ 0, 0, 1 }, .z_axis = 3 };
    var time: u64 = 0;
    _ = check.update(time, .{ 1, 0, 0 }, @splat(0), true);
    const inconclusive = hold(&check, &time, .{ 1, 0, 0 }, @splat(0), 300).?;
    try std.testing.expectEqual(.inconclusive, inconclusive.result);
    try std.testing.expectEqual(null, hold(&check, &time, .{ 0.7, 0, 0.7 }, .{ 0, -40, 0 }, 50));
    // Moved on after 1.5 s at the source: not yet counted, and nothing reported.
    try std.testing.expectEqual(null, hold(&check, &time, .{ 0, 0, 1 }, @splat(0), 150));
    try std.testing.expectEqual(null, hold(&check, &time, .{ 0.7, 0, 0.7 }, .{ 0, 40, 0 }, 50));
    try std.testing.expectEqual(null, hold(&check, &time, .{ 1, 0, 0 }, @splat(0), 300));
    try std.testing.expect(check.returning);
    // Held still at the source: one reading says so, and the board is not yet at usb_up.
    try std.testing.expectEqual(null, hold(&check, &time, .{ 0.7, 0, 0.7 }, .{ 0, -40, 0 }, 50));
    const back = hold(&check, &time, .{ 0, 0, 1 }, @splat(0), 300).?;
    try std.testing.expectEqual(.resumed, back.result);
    try std.testing.expectEqual(.top_face_up, back.pose);
    try std.testing.expectEqual(@as(i8, 3), back.axis);
    try std.testing.expectEqual(.usb_up, check.pose);
    try std.testing.expectEqual(null, hold(&check, &time, .{ 0, 0, 1 }, @splat(0), 600));
}
