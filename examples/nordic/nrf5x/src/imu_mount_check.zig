const std = @import("std");
const microzig = @import("microzig");
const common = @import("imu_common.zig");
const IMU = microzig.drivers.base.IMU;
pub const init = common.init;
pub const main = common.main;
pub const microzig_options = common.microzig_options;
pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
comptime {
    _ = microzig.export_startup();
}
/// The full gyro range, so a brisk quarter turn does not clip (DocID030071 Rev 3 §4.1, Table 3).
pub const imu_config: IMU.Config = .{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 2000, .batch_frames = common.batch };
var check: microzig.drivers.imu.MountCheck = .{};
var applied: IMU.Applied = undefined;
var final: ?microzig.drivers.imu.MountCheck.Reading = null;
pub fn configure(value: IMU.Applied) !void {
    applied = value;
    check.gyro_limit_dps = 0.98 * @as(f32, @floatFromInt(value.gyro_range_dps.?));
}
pub fn header(buffer: []u8, _: IMU.Applied) ![]const u8 {
    if (final) |reading| return std.fmt.bufPrint(buffer, "\r\nMount check complete: Mount={any} {s}\r\n", .{ reading.mount, if (reading.result == .pass) "PASS" else "FAIL" });
    var writer: std.Io.Writer = .fixed(buffer);
    try writer.writeAll("\r\nMount check: +z out of USB face; +x toward USB; +y left edge. ");
    try prompt(&writer);
    return writer.buffered();
}
pub fn write_frame(buffer: []u8, frame: IMU.Frame, gap: bool) ![]const u8 {
    if (check.update(frame.timestamp_us, IMU.accel_g(frame, applied), IMU.gyro_dps(frame, applied), gap)) |reading| {
        if (reading.result == .resumed)
            return std.fmt.bufPrint(buffer, "Back in pose {s}; now move it to pose {s} and hold it still.\r\n", .{ @tagName(reading.pose), @tagName(check.pose) });
        if (check.pose == .complete) final = reading;
        if (check.pose == .complete) return std.fmt.bufPrint(buffer, "pose={s},axis={d},move_us={d},angle_error_deg={d}\r\nMount={any} {s}\r\n", .{ @tagName(reading.pose), reading.axis, reading.duration_us, reading.angle_error_deg, reading.mount, if (reading.result == .pass) "PASS" else "FAIL" });
        var writer: std.Io.Writer = .fixed(buffer);
        try writer.print("pose={s},axis={d},move_us={d},angle_error_deg={d},result={s},Mount={any}\r\n", .{ @tagName(reading.pose), reading.axis, reading.duration_us, reading.angle_error_deg, if (reading.result == .pass) "PASS" else if (reading.result == .fail) "FAIL" else "INCONCLUSIVE", reading.mount });
        try prompt(&writer);
        return writer.buffered();
    }
    return buffer[0..0];
}

/// After an inconclusive move the check waits for the board to return to the pose the move
/// started from.
fn prompt(writer: *std.Io.Writer) !void {
    if (check.returning) {
        const source: microzig.drivers.imu.MountCheck.Pose = @fromBackingInt(@backingInt(check.pose) - 1);
        try writer.print("Put the board back in pose {s} and hold it still for 2 s, then move it to pose {s}; no deadline. Unplug the board to start over.\r\n", .{ @tagName(source), @tagName(check.pose) });
    } else {
        try writer.print("Hold pose {s}; no deadline.\r\n", .{@tagName(check.pose)});
    }
}
