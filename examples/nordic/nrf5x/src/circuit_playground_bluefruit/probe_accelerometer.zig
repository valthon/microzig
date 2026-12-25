//! Measure what docs/design/lis3dh.md builds on and the datasheet leaves open. The
//! driver resets the chip, then most steps set registers themselves. DS is the
//! LIS3DH datasheet, DocID17530 Rev 2, and AN is application note AN3308.
const std = @import("std");
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const IMU = microzig.drivers.base.IMU;
const common = @import("circuit_playground");
const accel = common.accel;
const stopwatch = common.stopwatch;
const StreamStats = common.stream_stats.StreamStats;
const fifo_order = @import("fifo_order.zig");
const Probe = @import("probe.zig").Probe;
const prompt = @import("prompt.zig");
const result_name = common.result_name;

const ctrl1 = 0x20;
const ctrl3 = 0x22;
const ctrl4 = 0x23;
const ctrl5 = 0x24;
const status = 0x27;
const out_x = 0x28;
const fifo_ctrl = 0x2e;
const fifo_src = 0x2f;
const int1_cfg = 0x30;
const int1_src = 0x31;
const int1_ths = 0x32;
const int1_duration = 0x33;

const axes_on = 0x07; // CTRL_REG1, DS §8.8.
const data_ready_on_int1 = 0x10; // CTRL_REG3, DS §8.10.
const watermark_on_int1 = 0x04;
const block_data_update = 0x80; // CTRL_REG4, DS §8.11.
const high_resolution = 0x08;
const self_test_0 = 0x02;
const fifo_enable = 0x40; // CTRL_REG5, DS §8.12.
const latch_int1 = 0x08;
const stream_mode = 0x80; // FIFO_CTRL_REG, DS §8.19.
const overrun = 0x40; // FIFO_SRC_REG, DS §8.20.
const level_mask = 0x1f;
const interrupt_active = 0x40; // INT1_SRC, DS §8.22.

const fifo_frames = 32;

/// Data rates and their CTRL_REG1 codes, DS Table 31.
const Rate = struct { hz: u32, code: u8 };
const all_rates = [_]Rate{
    .{ .hz = 1, .code = 1 },   .{ .hz = 10, .code = 2 },  .{ .hz = 25, .code = 3 },  .{ .hz = 50, .code = 4 },
    .{ .hz = 100, .code = 5 }, .{ .hz = 200, .code = 6 }, .{ .hz = 400, .code = 7 }, .{ .hz = 1344, .code = 9 },
};

fn rate_named(comptime hz: u32) Rate {
    return comptime for (all_rates) |rate| {
        if (rate.hz == hz) break rate;
    } else @compileError("not a rate of the LIS3DH");
}

fn period_us(rate: Rate) u32 {
    return std.time.us_per_s / rate.hz;
}

/// Reset the chip and leave it powered down, with known registers.
fn open() !IMU {
    const imu = try accel.open();
    errdefer accel.close();
    try imu.init();
    return imu;
}

fn close(imu: IMU) void {
    // The driver does not know that a step started the chip. Without an answer
    // the chip is lost, which the next `open` reports.
    accel.write_register(ctrl1, 0) catch {};
    imu.deinit();
    accel.close();
}

fn read_register(register: u7) !u8 {
    var value: [1]u8 = undefined;
    try accel.read_registers(register, &value);
    return value[0];
}

fn read_frames(frames: [][3]i16) !void {
    try accel.read_registers(out_x, std.mem.sliceAsBytes(frames));
}

fn has_passed(deadline: microzig.drivers.time.Absolute) bool {
    return deadline.is_reached_by(hal.time.get_time_since_boot());
}

fn convert(rate: Rate) !void {
    try accel.write_register(ctrl1, rate.code << 4 | axes_on);
}

fn start_fifo(rate: Rate, control4: u8) !void {
    try accel.write_register(ctrl4, control4);
    try accel.write_register(ctrl5, fifo_enable);
    try accel.write_register(fifo_ctrl, 0);
    try accel.write_register(fifo_ctrl, stream_mode);
    try convert(rate);
}

/// Report the error that ended one part of a step, with what INT1 and the chip
/// show now, so that the step can go on with its next part.
fn part_failed(probe: *Probe, comptime part: []const u8, args: anytype, err: anyerror, edges_before: u32) error{Disconnected}!void {
    if (err == error.Disconnected) return error.Disconnected;
    const edges = accel.int1_edges() -% edges_before;
    const int1 = board.accel_int1.read();
    try probe.print(part ++ " failed={s} edges={d} int1={d} ctrl1=0x{!x} fifo_src=0x{!x} int1_src=0x{!x}", args ++ .{
        @errorName(err), edges, int1, read_register(ctrl1), read_register(fifo_src), read_register(int1_src),
    });
}

pub fn rates(probe: *Probe) !void {
    try stopwatch.start();
    defer stopwatch.stop();
    const imu = try open();
    defer close(imu);
    try accel.write_register(ctrl4, block_data_update);
    try accel.write_register(ctrl3, data_ready_on_int1);
    for (all_rates) |rate| {
        const edges = accel.int1_edges();
        var samples: u32 = 0;
        measure_rate(probe, rate, &samples) catch |err|
            try part_failed(probe, "rate nominal={d} Hz samples={d}", .{ rate.hz, samples }, err, edges);
    }
}

fn measure_rate(probe: *Probe, rate: Rate, samples: *u32) !void {
    try convert(rate);
    // The first samples after the change are not evenly spaced.
    for (0..2) |_| _ = try next_sample(probe, rate, samples);
    const intervals = @max(5, rate.hz);
    const first = try next_sample(probe, rate, samples);
    var previous = first;
    var shortest: u32 = std.math.maxInt(u32);
    var longest: u32 = 0;
    for (0..intervals) |_| {
        const now = try next_sample(probe, rate, samples);
        shortest = @min(shortest, now -% previous);
        longest = @max(longest, now -% previous);
        previous = now;
    }
    const elapsed = previous -% first;
    const measured_mhz = @as(u64, intervals) * std.time.us_per_s * stopwatch.ticks_per_us * 1000 / elapsed;
    const deviation = @divTrunc((@as(i64, @intCast(measured_mhz)) - rate.hz * 1000) * 1000, rate.hz * 1000);
    try probe.print("rate nominal={d} Hz measured={d} mHz deviation={d} per mille intervals={d} shortest={d} us longest={d} us", .{
        rate.hz, measured_mhz, deviation, intervals, shortest / stopwatch.ticks_per_us, longest / stopwatch.ticks_per_us,
    });
}

/// Wait for data-ready on INT1, read and count the sample, and return when it was
/// ready.
fn next_sample(probe: *Probe, rate: Rate, samples: *u32) !u32 {
    const expires = common.deadline(3 * period_us(rate) + 20_000);
    while (board.accel_int1.read() == 0) {
        if (has_passed(expires)) return error.NoDataReady;
        if (rate.hz <= 10) probe.poll();
    }
    const ready = stopwatch.now();
    var frame: [1][3]i16 = undefined;
    try read_frames(&frame);
    samples.* += 1;
    // Not while INT1 is due, which would make the intervals look uneven.
    probe.poll_for(period_us(rate) / 2);
    return ready;
}

/// The samples are left-justified. Twelve bits leave the lowest four clear, ten
/// bits the lowest six, so bits 4 and 5 tell which it is.
pub fn resolution(probe: *Probe) !void {
    const imu = try open();
    defer close(imu);
    const edges = accel.int1_edges();
    var complete = true;
    var fifo: Seen = .{};
    read_fifo_bits(probe, &fifo) catch |err| {
        complete = false;
        try part_failed(probe, "resolution source=fifo", .{}, err, edges);
    };
    var direct: Seen = .{};
    read_output_bits(probe, &direct) catch |err| {
        complete = false;
        try part_failed(probe, "resolution source=output registers", .{}, err, edges);
    };

    for ([_][]const u8{ "fifo", "output registers" }, [_]Seen{ fifo, direct }) |name, seen| {
        try probe.print("resolution source={s} frames={d} bits seen x=0x{x:0>4} y=0x{x:0>4} z=0x{x:0>4}", .{
            name, seen.frames, seen.bits[0], seen.bits[1], seen.bits[2],
        });
    }
    try probe.print("resolution result={s}", .{
        if (fifo.below_ten_bits())
            "the FIFO has bits below the tenth"
        else if (!complete)
            "unclear, a part failed"
        else if (direct.below_ten_bits())
            "the FIFO keeps ten bits, the output registers more"
        else
            "unclear, the output registers show no such bits either",
    });
}

fn read_fifo_bits(probe: *Probe, seen: *Seen) !void {
    var frames: [fifo_frames][3]i16 = undefined;
    try start_fifo(rate_named(100), block_data_update | high_resolution);
    // The turn-on time is 7 samples (DS Table 11). Leave those out.
    probe.sleep_us(120_000);
    try read_frames(frames[0 .. try read_register(fifo_src) & level_mask]);
    const expires = common.deadline(3_000_000);
    while (!has_passed(expires)) {
        probe.sleep_us(80_000);
        const source = try read_register(fifo_src);
        if (source & overrun != 0) return error.FifoOverrun;
        const got = frames[0 .. source & level_mask];
        if (got.len == 0) return error.NoSamples;
        try read_frames(got);
        seen.add(got);
    }
}

fn read_output_bits(probe: *Probe, seen: *Seen) !void {
    var frame: [1][3]i16 = undefined;
    try accel.write_register(fifo_ctrl, 0);
    try accel.write_register(ctrl5, 0);
    try accel.write_register(ctrl4, block_data_update | high_resolution);
    try convert(rate_named(100));
    const expires = common.deadline(3_000_000);
    while (!has_passed(expires)) {
        probe.poll();
        if (try read_register(status) & 0x08 == 0) continue; // ZYXDA, DS §8.15.
        try read_frames(&frame);
        seen.add(&frame);
    }
}

const Seen = struct {
    frames: u32 = 0,
    bits: [3]u16 = @splat(0),

    fn add(seen: *Seen, frames: []const [3]i16) void {
        seen.frames += @intCast(frames.len);
        for (frames) |frame| {
            for (&seen.bits, frame) |*bits, value| bits.* |= @bitCast(value);
        }
    }

    fn below_ten_bits(seen: Seen) bool {
        return (seen.bits[0] | seen.bits[1] | seen.bits[2]) & 0x30 != 0;
    }
};

/// Switch the chip's self-test on near the end of the FIFO, so that the frames
/// before and after differ, let the FIFO lose a few frames, and read it whole.
pub fn overwrite(probe: *Probe) !void {
    const imu = try open();
    defer close(imu);
    for ([_]u32{ 4, 12 }) |lost| {
        const edges = accel.int1_edges();
        overwrite_once(probe, lost) catch |err|
            try part_failed(probe, "overwrite lost={d}", .{lost}, err, edges);
    }
}

fn overwrite_once(probe: *Probe, lost: u32) !void {
    const rate = rate_named(50);
    const step_level = 26;
    try accel.write_register(ctrl1, 0);
    try start_fifo(rate, block_data_update);
    // Time the chip's own rate, to count the frames that no level shows.
    const early = try wait_level(probe, 10);
    const late = try wait_level(probe, step_level);
    try accel.write_register(ctrl4, block_data_update | self_test_0);
    const period = (late - early) / (step_level - 10);
    // Read in the middle between two frames. The burst takes less than half a period.
    const wait = @as(u64, fifo_frames + lost - step_level) * period + period / 2;
    probe.sleep_us(late + wait -| hal.time.get_time_since_boot().to_us());
    const before = try read_register(fifo_src);
    var frames: [fifo_frames][3]i16 = undefined;
    try read_frames(&frames);
    const after = try read_register(fifo_src);

    try probe.print("overwrite lost={d} period={d} us fifo_src before=0x{x:0>2} after=0x{x:0>2}", .{ lost, period, before, after });
    for (frames, 0..) |frame, i|
        try probe.print("overwrite lost={d} position={d} x={d} y={d} z={d}", .{ lost, i, frame[0], frame[1], frame[2] });
    for ([_][]const u8{ "x", "y", "z" }, 0..) |axis, i| {
        var values: [fifo_frames]i16 = undefined;
        for (&values, frames) |*value, frame| value.* = frame[i];
        // The self-test moves an axis by at least 17 ten-bit digits (DS Table 4).
        try probe.print("overwrite lost={d} axis={s} order={s}", .{ lost, axis, @tagName(fifo_order.find(&values, 17 << 6)) });
    }
}

/// Return when the FIFO reaches `level`.
fn wait_level(probe: *Probe, level: u8) !u64 {
    const expires = common.deadline(2_000_000);
    while (!has_passed(expires)) {
        probe.poll();
        if (try read_register(fifo_src) & level_mask >= level) return hal.time.get_time_since_boot().to_us();
    }
    return error.FifoTimeout;
}

/// Whether one interrupt comes for each frame, first through the driver, which
/// uses data-ready, then with either source set by hand.
pub fn single(probe: *Probe) !void {
    const imu = try open();
    defer close(imu);
    const edges = accel.int1_edges();
    single_driver(probe, imu) catch |err|
        try part_failed(probe, "single source=driver", .{}, err, edges);
    try single_raw(probe, "data-ready", data_ready_on_int1);
    // The watermark flag is set above FIFO_CTRL_REG's threshold, here zero (AN §9.4).
    try single_raw(probe, "watermark", watermark_on_int1);
}

fn single_driver(probe: *Probe, imu: IMU) !void {
    _ = try imu.configure(.{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 1 });
    const edges = accel.int1_edges();
    try imu.start(.{ .stream = true });
    var seen: DriverServices = .{};
    const streamed = service_driver(probe, imu, &seen);
    const interrupts = accel.int1_edges() -% edges;
    const int1 = board.accel_int1.read();
    // This can also return an error that the last service held back.
    const stopped = imu.stop();
    const stats = &seen.stats;
    try probe.print("single source=driver edges={d} frames={d} gaps={d} lost={d} unknown_losses={d} services={d} more={d} int1={d} stream={s} stop={s}", .{
        interrupts, stats.frames, stats.gaps, stats.lost_frames, stats.unknown_losses, seen.services, seen.more, int1, result_name(streamed), result_name(stopped),
    });
}

/// `more` counts the services that asked for another one.
const DriverServices = struct { stats: StreamStats = .{}, services: u32 = 0, more: u32 = 0 };

fn service_driver(probe: *Probe, imu: IMU, seen: *DriverServices) !void {
    const expires = common.deadline(1_000_000);
    var more = false;
    while (!has_passed(expires)) {
        probe.poll();
        // INT1 gives no new edge while it stays high, which `more` reports.
        if (!more and !imu.pending()) continue;
        var frames: [1]IMU.Frame = undefined;
        const serviced = try imu.service(&frames);
        more = serviced.more;
        seen.services += 1;
        seen.more += @intFromBool(more);
        seen.stats.add_service(hal.time.get_time_since_boot().to_us(), serviced.frames, serviced.lost_frames);
        for (frames[0..serviced.frames]) |frame| seen.stats.add_frame(frame.timestamp_us, frame.accel, frame.flags.gap_before);
    }
}

fn single_raw(probe: *Probe, name: []const u8, source: u8) !void {
    const edges = accel.int1_edges();
    var seen: RawServices = .{};
    const serviced = service_raw(probe, source, &seen);
    const interrupts = accel.int1_edges() -% edges;
    const int1 = board.accel_int1.read();
    try probe.print("single source={s} edges={d} services={d} frames={d} highest_level={d} empty_fifo={d} int1_high_after_read={d} last_fifo_src=0x{!x:0>2} int1={d} result={s}", .{
        name, interrupts, seen.reads, seen.frames, seen.highest, seen.empty, seen.still_high, read_register(fifo_src), int1, result_name(serviced),
    });
}

const RawServices = struct { reads: u32 = 0, frames: u32 = 0, highest: u8 = 0, empty: u32 = 0, still_high: u32 = 0 };

fn service_raw(probe: *Probe, source: u8, seen: *RawServices) !void {
    try accel.write_register(ctrl1, 0);
    try accel.write_register(ctrl3, source);
    try start_fifo(rate_named(100), block_data_update);
    const expires = common.deadline(1_000_000);
    while (!has_passed(expires)) {
        probe.poll();
        if (board.accel_int1.read() == 0) continue;
        const level = try read_register(fifo_src) & level_mask;
        seen.reads += 1;
        seen.highest = @max(seen.highest, level);
        seen.empty += @intFromBool(level == 0);
        var frames: [fifo_frames][3]i16 = undefined;
        if (level != 0) try read_frames(frames[0..level]);
        seen.frames += level;
        seen.still_high += board.accel_int1.read();
    }
}

/// Latch an interrupt source on every sample, power down at different moments of
/// a sample period, and see for how long the source is still set.
pub fn power_down(probe: *Probe) !void {
    const imu = try open();
    defer close(imu);
    try accel.write_register(ctrl4, block_data_update);
    try accel.write_register(ctrl5, latch_int1);
    // Any axis above zero, which one always is at rest (DS §8.21, §8.23).
    try accel.write_register(int1_ths, 0);
    try accel.write_register(int1_duration, 0);
    try accel.write_register(int1_cfg, 0x2a);
    for ([_]Rate{ rate_named(10), rate_named(100), rate_named(400), rate_named(1344) }) |rate| {
        for (0..8) |eighth| {
            const edges = accel.int1_edges();
            power_down_once(probe, rate, @intCast(eighth)) catch |err|
                try part_failed(probe, "power_down rate={d} Hz phase={d}/8", .{ rate.hz, eighth }, err, edges);
        }
    }
}

fn power_down_once(probe: *Probe, rate: Rate, eighth: u32) !void {
    const period = period_us(rate);
    try convert(rate);
    // At the higher rates a poll could take a good part of an eighth, and the loops
    // below end soon.
    const slow = rate.hz <= 100;
    probe.sleep_us(4 * period + 5_000);
    // Read until a sample has set the source again, which gives its phase.
    const running = common.deadline(3 * period + 5_000);
    _ = try read_register(int1_src);
    while (try read_register(int1_src) & interrupt_active == 0) {
        if (has_passed(running)) return error.SourceNeverSet;
        if (slow) probe.poll();
    }
    probe.sleep_us(eighth * period / 8);

    try accel.write_register(ctrl1, 0);
    const start = hal.time.get_time_since_boot().to_us();
    const length: u64 = @max(3 * period, 20_000);
    var reads: u32 = 0;
    var set: u32 = 0;
    var last_set: ?u64 = null;
    while (true) {
        if (slow) probe.poll();
        const value = try read_register(int1_src);
        const elapsed = hal.time.get_time_since_boot().to_us() - start;
        reads += 1;
        if (value & interrupt_active != 0) {
            set += 1;
            last_set = elapsed;
        }
        if (elapsed >= length) break;
    }
    // The first read can report what a sample latched before the write.
    try probe.print("power_down rate={d} Hz phase={d}/8 reads={d} set={d} last_set={?d} us observed={d} us", .{
        rate.hz, eighth, reads, set, last_set, length,
    });
}

pub fn motion(probe: *Probe) !void {
    const imu = try open();
    defer close(imu);
    _ = try imu.configure(.{ .rate_mhz = 400_000, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 0 });
    try prompt.ask(probe, "Lay the board flat and let go of it.", .{});
    try watch(probe, imu, .{ .enabled = .{ .orientation = true }, .orientation_threshold_deg = 60 }, "Do not move the board, and note whether an event appears at once. After that turn each of the six sides up for a second.");
    try watch(probe, imu, .{
        .enabled = .{ .single_tap = true },
        .tap_threshold_mg = 400,
        .tap_shock_ms = 20,
        .tap_quiet_ms = 100,
    }, "Lay the board down and tap its edge with a fingertip five times, a second apart.");
    try watch(probe, imu, .{
        .enabled = .{ .double_tap = true },
        .tap_threshold_mg = 400,
        .tap_shock_ms = 20,
        .tap_quiet_ms = 100,
        .double_tap_gap_ms = 300,
    }, "Double-tap the board's edge five times, two seconds apart.");
    // A board that turns as it falls is close to weightless only for a part of the way.
    try watch(probe, imu, .{ .enabled = .{ .free_fall = true }, .free_fall_threshold_mg = 450, .free_fall_ms = 20 }, "Let the board fall 10 cm onto something soft three times.");
    try watch(probe, imu, .{ .enabled = .{ .wake_up = true }, .wake_up_threshold_mg = 200 }, "Wait two seconds with the board at rest, then pick it up.");
}

/// Print events until a key is pressed.
fn watch(probe: *Probe, imu: IMU, events: IMU.EventConfig, comptime instruction: []const u8) !void {
    try imu.configure_events(events);
    try probe.print(">>> " ++ instruction ++ " Press a key when you are done.", .{});
    const edges = accel.int1_edges();
    try imu.start(.{ .stream = false });
    var seen: MotionSeen = .{ .start_us = hal.time.get_time_since_boot().to_us() };
    const watched = watch_until_key(probe, imu, &seen);
    const interrupts = accel.int1_edges() -% edges;
    const int1 = board.accel_int1.read();
    const stopped = imu.stop();
    if (std.meta.eql(watched, error.Disconnected)) return error.Disconnected;
    // The last read of `stop` can queue events of the same session.
    try print_events(probe, imu, &seen);
    try probe.print("motion events={d} dropped={d} edges={d} int1={d} watch={s} stop={s}", .{
        seen.events, seen.dropped, interrupts, int1, result_name(watched), result_name(stopped),
    });
    try watched;
    try stopped;
}

/// `dropped` counts the events that found an earlier one of their kind unread.
const MotionSeen = struct { start_us: u64, events: u32 = 0, dropped: u32 = 0 };

fn watch_until_key(probe: *Probe, imu: IMU, seen: *MotionSeen) !void {
    // A terminal can send more than one character for the key before.
    const settled = common.deadline(100_000);
    var more = false;
    while (true) {
        const pressed = try prompt.key(probe) != null;
        if (pressed and has_passed(settled)) return;
        // INT1 gives no new edge while it stays high, which `more` reports.
        if (!more and !imu.pending()) continue;
        const serviced = try imu.service(&.{});
        more = serviced.more;
        seen.dropped += serviced.dropped_events;
        try print_events(probe, imu, seen);
    }
}

fn print_events(probe: *Probe, imu: IMU, seen: *MotionSeen) error{Disconnected}!void {
    const after_ms = (hal.time.get_time_since_boot().to_us() - seen.start_us) / 1000;
    while (imu.next_event()) |event| {
        seen.events += 1;
        try probe.print("motion after={d} ms event={f}", .{ after_ms, accel.EventText{ .event = event } });
    }
}
