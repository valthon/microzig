const std = @import("std");
const microzig = @import("microzig");
const common = @import("imu_common.zig");
const fusion = @import("fusion");
const IMU = microzig.drivers.base.IMU;
pub const init = common.init;
pub const main = common.main;
pub const microzig_options = common.microzig_options;
pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
comptime {
    _ = microzig.export_startup();
}
pub const capture_mode = true;
/// Fusion's advanced example uses the full gyro range; a hand-held board easily passes 250 dps.
/// 4 g keeps a shake from clipping the accelerometer, which would give Fusion a wrong gravity.
pub const imu_config: IMU.Config = .{ .rate_mhz = 104_000, .accel_range_g = 4, .gyro_range_dps = 2000, .batch_frames = common.batch };
var attitude: fusion.Attitude = undefined;
pub fn configure(applied: IMU.Applied) !void {
    attitude = try fusion.Attitude.init(.{}, applied, microzig.board.imu_mount);
    try microzig.cpu.dwt_cycle_counter.enable();
}
pub fn header(buffer: []u8, applied: IMU.Applied) ![]const u8 {
    // A header is a reproducible boundary, including bias and startup history.
    attitude = try fusion.Attitude.init(.{}, applied, microzig.board.imu_mount);
    return std.fmt.bufPrint(buffer, "\r\n# attitude format=1 rate_mhz={d} accel_ng_per_lsb={d} gyro_ndps_per_lsb={d} accel_range_g={d} gyro_range_dps={d} mount={s} normal_sqrt={}\r\n# settings gain=0.5 acceleration_rejection=10 rejection_timeout=5 stationary_threshold=3 stationary_period=3 convention=nwu calibration=identity max_gap_us={d}\r\n# frame,us,ax,ay,az,gx,gy,gz,gap,qw,qx,qy,qz,roll,pitch,yaw,result,cycles\r\n", .{ applied.rate_mhz, applied.accel_ng_per_lsb, applied.gyro_ndps_per_lsb, applied.accel_range_g.?, applied.gyro_range_dps.?, @tagName(microzig.board.imu_mount), fusion.normal_sqrt, attitude.max_gap_us });
}
pub fn write_frame(buffer: []u8, input: IMU.Frame, gap: bool) ![]const u8 {
    var frame = input;
    frame.flags.gap_before = gap;
    const before = microzig.cpu.dwt_cycle_counter.read();
    const result = attitude.update(frame);
    const cycles = microzig.cpu.dwt_cycle_counter.read() -% before;
    const q = attitude.quaternion();
    const e = attitude.euler();
    return std.fmt.bufPrint(buffer, "frame,{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{s},{d}\r\n", .{ frame.timestamp_us, frame.accel[0], frame.accel[1], frame.accel[2], frame.gyro[0], frame.gyro[1], frame.gyro[2], @intFromBool(gap), q.w, q.x, q.y, q.z, e.roll, e.pitch, e.yaw, @tagName(result.status), cycles });
}
