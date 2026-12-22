//! Stream the accelerometer through its FIFO and report acceleration, rate,
//! losses, taps and orientation changes over CDC. The NeoPixels flash at each tap.
const microzig = @import("microzig");
const hal = microzig.hal;
const IMU = microzig.drivers.base.IMU;
const common = @import("circuit_playground");
const accel = common.accel;
const pixels = common.pixels;
const StreamStats = common.stream_stats.StreamStats;
const Console = @import("console.zig").Console;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{ .interrupts = .{
    .GPIOTE = .{ .c = accel.interrupt },
} };

comptime {
    _ = microzig.export_startup();
}

const config: IMU.Config = .{ .rate_mhz = 400_000, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 8 };
// AN3308 §8 describes the click engine. A short, sharp rise is a tap; the quiet
// time after it keeps the ringing of the board from counting as another.
const events: IMU.EventConfig = .{
    .enabled = .{ .single_tap = true, .orientation = true },
    .tap_threshold_mg = 400,
    .tap_shock_ms = 20,
    .tap_quiet_ms = 150,
    .orientation_threshold_deg = 60,
};
const report_period_us = 200_000;
const flash_us = 150_000;
const flash: [pixels.count]pixels.Color = @splat(.{ .r = 8, .g = 8, .b = 8 });

pub fn main() void {
    var console = Console.init();
    run(&console) catch |err| console.fail("Accelerometer: {s}", .{@errorName(err)});
}

fn run(console: *Console) !noreturn {
    try pixels.open();
    const imu = try accel.open();
    try imu.init();
    const applied = try imu.configure(config);
    try imu.configure_events(events);
    try imu.start(.{ .stream = true });

    var frames: [config.batch_frames]IMU.Frame = undefined;
    var recent: StreamStats = .{};
    var total: StreamStats = .{};
    var dropped_events: u32 = 0;
    var more = false;
    var next_report: u64 = 0;
    var flash_ends: ?u64 = null;
    var tap: ?IMU.MotionEvent = null;
    var turn: ?IMU.MotionEvent = null;
    while (true) {
        console.poll();
        if (more or imu.pending()) {
            const serviced = try imu.service(&frames);
            const now = hal.time.get_time_since_boot().to_us();
            for ([_]*StreamStats{ &recent, &total }) |stats| {
                stats.add_service(now, serviced.frames, serviced.lost_frames);
                for (frames[0..serviced.frames]) |frame|
                    stats.add_frame(frame.timestamp_us, frame.accel, frame.flags.gap_before);
            }
            dropped_events += serviced.dropped_events;
            more = serviced.more;
        }
        while (imu.next_event()) |event| switch (event) {
            .tap => {
                tap = event;
                try pixels.show(&flash);
                flash_ends = hal.time.get_time_since_boot().to_us() + flash_us;
            },
            else => turn = event,
        };
        if (flash_ends) |end| if (hal.time.get_time_since_boot().to_us() >= end) {
            try pixels.show(&pixels.off);
            flash_ends = null;
        };

        // Never wait for the host here: the FIFO must be emptied in time. A host that
        // does not read gets the latest tap and the latest turn later.
        const now = hal.time.get_time_since_boot().to_us();
        if (tap orelse turn) |event| {
            if (!console.offer("event: {f}", .{accel.EventText{ .event = event }})) continue;
            if (tap != null) tap = null else turn = null;
        } else if (now >= next_report) {
            const mg = recent.mean_mg(applied.accel_ng_per_lsb) orelse continue;
            if (!console.offer("x={d:.0} y={d:.0} z={d:.0} mg magnitude={d:.0} mg rate={d:.1} Hz frames={d} gaps={d} lost={d} unknown_losses={d} dropped_events={d}", .{
                mg[0],                             mg[1],             mg[2],
                common.stream_stats.magnitude(mg), hertz(recent),     total.frames,
                total.gaps,                        total.lost_frames, total.unknown_losses,
                dropped_events,
            })) continue;
            next_report = now + report_period_us;
            recent = .{};
        }
    }
}

fn hertz(stats: StreamStats) f32 {
    return @as(f32, @floatFromInt(stats.rate_mhz() orelse 0)) / 1000;
}
