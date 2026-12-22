const std = @import("std");
const fusion = @import("fusion");
const drivers = @import("drivers");
fn number(comptime T: type, value: []const u8) !T {
    return if (@typeInfo(T) == .float) std.fmt.parseFloat(T, value) else std.fmt.parseInt(T, value, 10);
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedCapturePath;
    const data = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], init.gpa, .limited(100 * 1024 * 1024));
    defer init.gpa.free(data);
    const count = try verify(data);
    std.debug.print("Compared {d} quaternions; component tolerance 0.00001\n", .{count});
}

pub fn verify(data: []const u8) !usize {
    var attitude: ?fusion.Attitude = null;
    var lines = std.mem.tokenizeAny(u8, data, "\r\n");
    var count: usize = 0;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "# attitude ")) {
            // A reconnect can tear the header itself. No frames depend on a
            // header immediately superseded by another boundary (or EOF).
            var remaining = lines;
            const following = remaining.next();
            if (following == null or std.mem.startsWith(u8, following.?, "# attitude ")) continue;
            var applied: drivers.base.IMU.Applied = .{ .rate_mhz = 0, .accel_range_g = null, .gyro_range_dps = null, .accel_ng_per_lsb = 0, .gyro_ndps_per_lsb = 0, .batch_frames = 8, .service_deadline_us = null };
            var mount: drivers.imu.Mount = .identity;
            var version = false;
            var fields = std.mem.tokenizeScalar(u8, line[11..], ' ');
            while (fields.next()) |field| {
                var pair = std.mem.splitScalar(u8, field, '=');
                const key = pair.next().?;
                const value = pair.next() orelse return error.BadHeader;
                if (std.mem.eql(u8, key, "format")) {
                    if (!std.mem.eql(u8, value, "1")) return error.UnsupportedFormat;
                    version = true;
                } else if (std.mem.eql(u8, key, "mount")) {
                    mount = std.meta.stringToEnum(drivers.imu.Mount, value) orelse return error.BadMount;
                } else if (std.mem.eql(u8, key, "normal_sqrt")) {
                    if (!std.mem.eql(u8, value, if (fusion.normal_sqrt) "true" else "false")) return error.SquareRootMismatch;
                } else if (std.mem.eql(u8, key, "rate_mhz")) {
                    applied.rate_mhz = try number(u32, value);
                } else if (std.mem.eql(u8, key, "accel_ng_per_lsb")) {
                    applied.accel_ng_per_lsb = try number(u32, value);
                } else if (std.mem.eql(u8, key, "gyro_ndps_per_lsb")) {
                    applied.gyro_ndps_per_lsb = try number(u32, value);
                } else if (std.mem.eql(u8, key, "accel_range_g")) {
                    applied.accel_range_g = try number(u16, value);
                } else if (std.mem.eql(u8, key, "gyro_range_dps")) {
                    applied.gyro_range_dps = try number(u16, value);
                }
            }
            if (!version) return error.UnsupportedFormat;
            attitude = try fusion.Attitude.init(.{}, applied, mount);
        } else if (std.mem.startsWith(u8, line, "frame,")) {
            if (std.mem.count(u8, line, ",") < 17) {
                var remaining = lines;
                const following = remaining.next();
                if (following == null or std.mem.startsWith(u8, following.?, "# attitude ")) continue;
                return error.BadRow;
            }
            var fields = std.mem.splitScalar(u8, line[6..], ',');
            var frame: drivers.base.IMU.Frame = undefined;
            frame.timestamp_us = try number(u64, fields.next() orelse return error.BadRow);
            for (&frame.accel) |*v| v.* = try number(i32, fields.next() orelse return error.BadRow);
            for (&frame.gyro) |*v| v.* = try number(i32, fields.next() orelse return error.BadRow);
            frame.flags = .{ .accel = true, .gyro = true, .gap_before = (try number(u8, fields.next() orelse return error.BadRow)) != 0 };
            if (attitude) |*a| {
                _ = a.update(frame);
                const q = a.quaternion();
                for ([_]f32{ q.w, q.x, q.y, q.z }) |value| {
                    const captured = try number(f32, fields.next() orelse return error.BadRow);
                    if (!std.math.isFinite(captured) or @abs(value - captured) > 0.00001) {
                        if (!@import("builtin").is_test) std.debug.print("frame at {d} us: replayed q = {d} {d} {d} {d}, captured component {d}\n", .{ frame.timestamp_us, q.w, q.x, q.y, q.z, captured });
                        return error.QuaternionMismatch;
                    }
                }
                count += 1;
            } else return error.MissingHeader;
        }
    }
    if (count == 0) return error.NoFrames;
    return count;
}

test "capture boundaries replay after an applied row is dropped and reconnect mid capture" {
    const applied: drivers.base.IMU.Applied = .{ .rate_mhz = 100000, .accel_range_g = 16, .gyro_range_dps = 2000, .accel_ng_per_lsb = 488000, .gyro_ndps_per_lsb = 70000000, .batch_frames = 8, .service_deadline_us = null };
    var buffer: [160000]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var suffix: usize = 0;
    for (0..3) |segment| {
        if (segment == 2) suffix = writer.end;
        try writer.print("# attitude format=1 rate_mhz=100000 accel_ng_per_lsb=488000 gyro_ndps_per_lsb=70000000 accel_range_g=16 gyro_range_dps=2000 mount=xyz normal_sqrt={}\n", .{fusion.normal_sqrt});
        var a = try fusion.Attitude.init(.{}, applied, .identity);
        for (0..100) |i| {
            const f: drivers.base.IMU.Frame = .{ .timestamp_us = (segment * 200 + i) * 10000, .accel = .{ 0, 0, 2049 }, .gyro = .{ 800, 0, 0 }, .flags = .{ .accel = true, .gyro = true, .gap_before = i == 0 } };
            _ = a.update(f);
            // The last applied row of the first segment was never delivered.
            if (segment == 0 and i == 99) continue;
            const q = a.quaternion();
            try writer.print("frame,{d},0,0,2049,800,0,0,{d},{d},{d},{d},{d},0,0,0,applied,0\n", .{ f.timestamp_us, @intFromBool(i == 0), q.w, q.x, q.y, q.z });
        }
        // Reconnect can leave a prefix of an unconfirmed row on the host.
        if (segment == 1) try writer.writeAll("frame,999999,0,0,2049,800\n# attitude format=1 rate_mhz=10\n");
    }
    try std.testing.expectEqual(@as(usize, 299), try verify(writer.buffered()));
    // A capture opened only after reconnect needs no earlier filter history.
    try std.testing.expectEqual(@as(usize, 100), try verify(writer.buffered()[suffix..]));
    const changed = std.mem.indexOf(u8, writer.buffered(), ",800,0,0,").? + 1;
    buffer[changed] = '9';
    try std.testing.expectError(error.QuaternionMismatch, verify(writer.buffered()));
}

test "sensor loss inside a segment replays through the gap rows" {
    const applied: drivers.base.IMU.Applied = .{ .rate_mhz = 100000, .accel_range_g = 16, .gyro_range_dps = 2000, .accel_ng_per_lsb = 488000, .gyro_ndps_per_lsb = 70000000, .batch_frames = 8, .service_deadline_us = null };
    var buffer: [64000]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writer.print("# attitude format=1 rate_mhz=100000 accel_ng_per_lsb=488000 gyro_ndps_per_lsb=70000000 accel_range_g=16 gyro_range_dps=2000 mount=xyz normal_sqrt={}\n", .{fusion.normal_sqrt});
    var a = try fusion.Attitude.init(.{}, applied, .identity);
    var time: u64 = 0;
    var statuses: [2]@TypeOf(a.update(undefined).status) = undefined;
    for (0..300) |i| {
        // A short loss (row 5, applied over 70 ms) and a long one (row 4, restart).
        const gap = i == 100 or i == 200;
        if (i == 100) try writer.writeAll("loss,1,6,1,0,cadence=1\n");
        if (i == 200) try writer.writeAll("reject,cadence,before=0:72,after=8:0,index=3\nloss,2,unknown,1,0,cadence=1\n");
        time += if (i == 100) 70_000 else if (i == 200) 500_000 else 10_000;
        const f: drivers.base.IMU.Frame = .{ .timestamp_us = time, .accel = .{ 0, 1024, 1774 }, .gyro = .{ 300, 0, 0 }, .flags = .{ .accel = true, .gyro = true, .gap_before = gap } };
        const status = a.update(f).status;
        if (i == 100) statuses[0] = status;
        if (i == 200) statuses[1] = status;
        const q = a.quaternion();
        try writer.print("frame,{d},0,1024,1774,300,0,0,{d},{d},{d},{d},{d},0,0,0,{s},0\n", .{ f.timestamp_us, @intFromBool(gap), q.w, q.x, q.y, q.z, @tagName(status) });
    }
    try std.testing.expectEqual(.applied, statuses[0]);
    try std.testing.expectEqual(.restarted, statuses[1]);
    try std.testing.expectEqual(@as(usize, 300), try verify(writer.buffered()));
}
