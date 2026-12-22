//! Circuit Playground Bluefruit self-test. Cover the light sensor only after
//! the test, and put the slide switch in its open position before resetting.
const std = @import("std");
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const IMU = microzig.drivers.base.IMU;
const common = @import("circuit_playground");
const accel = common.accel;
const light_steps = common.light_steps;
const pixels = common.pixels;
const StreamStats = common.stream_stats.StreamStats;
const blank_sector = @import("blank_sector.zig");
const harness = @import("harness.zig");
const pdm_slots = @import("pdm_slots.zig");

pub const panic = microzig.panic;
pub const init = harness.init;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

pub const microzig_options: microzig.Options = .{ .interrupts = .{
    .GPIOTE = .{ .c = accel.interrupt },
} };
pub const selftest_report_bytes = 16 * 1024;

const suite = "circuit_playground";
var flash: hal.qspi.QSPI = .{};

// nRF52840 PS v1.11 §6.15.4. At (32 MHz / 31) / 64, a buffer of 512 stereo
// frames spans about 32 ms.
const mic_buffer_len = 1024;
var mic_buffers: [4][mic_buffer_len]i16 align(4) = undefined;
/// The PDM fills this buffer over and over while nothing is recorded.
var mic_idle_buffer: [mic_buffer_len]i16 align(4) = undefined;
/// Runs from `start_microphone` to `stop_microphone`.
var mic: hal.pdm.Pdm = .{ .state = .closed };

pub fn main() void {
    controls();
    analog() catch |err| harness.check(suite, "analog", false, "{s}", .{@errorName(err)});
    microphone() catch |err| harness.check(suite, "pdm", false, "{s}", .{@errorName(err)});
    accelerometer() catch |err| harness.check(suite, "accel", false, "{s}", .{@errorName(err)});
    neopixels() catch |err| harness.check(suite, "neopixels", false, "{s}", .{@errorName(err)});
    run_flash() catch |err| harness.check(suite, "flash", false, "{s}", .{@errorName(err)});
    harness.finish(suite);
}

fn controls() void {
    board.led1.set_input_buffer(.connect);
    board.led1.put(board.led_active_state);
    hal.time.sleep_ms(1);
    const lit = board.led1.read();
    board.led1.put(1 - board.led_active_state);
    hal.time.sleep_ms(1);
    const dark = board.led1.read();
    board.led1.set_input_buffer(.disconnect);
    harness.check(suite, "red_led_gpio", lit == 1 and dark == 0, "on={d} off={d}", .{ lit, dark });

    for (
        [_]hal.gpio.Pin{ board.button_a, board.button_b, board.slide_switch },
        [_][]const u8{ "button_a", "button_b", "slide_switch" },
        [_]u1{ 0, 0, 1 },
    ) |pin, name, rest| {
        pin.set_direction(.in);
        pin.set_pull(if (rest == 0) .down else .up);
        pin.set_input_buffer(.connect);
        hal.time.sleep_ms(1);
        const value = pin.read();
        harness.check(suite, name, value == rest, "level={d} expected={d}", .{ value, rest });
    }
}

fn analog() !void {
    board.set_peripheral_power(true);
    defer board.set_peripheral_power(true);
    try hal.saadc.calibrate_offset(common.deadline(20_000));
    hal.time.sleep_ms(100);
    const light = light_peak();
    const ntc = common.analog_count(board.thermistor_input);
    board.set_peripheral_power(false);
    // Schematic C2, C3, C26 and C27 total 22 µF. At the cold end of
    // this test (0 °C), the NTC and R7 discharge it through about 38 kΩ
    // even if all other loads are idle. Allow more than three time constants.
    hal.time.sleep_ms(3_000);
    const light_off = common.analog_count(board.light_input);
    const ntc_off = common.analog_count(board.thermistor_input);

    const light_ok = blk: {
        const on = light catch break :blk false;
        const off = light_off catch break :blk false;
        break :blk on > off + 16 and on < common.adc_full_scale and off < 100;
    };
    harness.check(suite, "light", light_ok, "on={!d} off={!d} full_scale={d}", .{ light, light_off, common.adc_full_scale });

    const temp = if (ntc) |on| board.thermistor.milli_celsius(on, common.adc_full_scale) else |err| err;
    const ntc_ok = blk: {
        const value = temp catch break :blk false;
        const off = ntc_off catch break :blk false;
        break :blk value >= 0 and value <= 60_000 and off < 100;
    };
    harness.check(suite, "thermistor", ntc_ok, "on={!d} off={!d} temperature={!d} mC", .{ ntc, ntc_off, temp });
}

/// The highest count over two periods of 100 Hz lamp flicker, so that a dark
/// phase of the lighting does not decide the result.
fn light_peak() !u32 {
    const end = common.deadline(20_000);
    var peak: u32 = 0;
    while (true) {
        peak = @max(peak, try common.analog_count(board.light_input));
        if (end.is_reached_by(hal.time.get_time_since_boot())) return peak;
    }
}

fn microphone() !void {
    const settling = start_and_settle(report_startup);
    const released = stop_microphone();
    harness.check(suite, "pdm_dma", !std.meta.isError(settling), "{s}", .{if (settling) |_| "ok" else |err| @errorName(err)});
    harness.check(suite, "pdm_release", !std.meta.isError(released), "{s}", .{result_name(released)});
    const settled = settling catch return;
    released catch return; // The PDM may still own the buffers.

    const left = pdm_slots.measure(mic_buffer_len, &mic_buffers, .left);
    const right = pdm_slots.measure(mic_buffer_len, &mic_buffers, .right);
    const slot = pdm_slots.microphone(left, right);
    harness.check(suite, "pdm_slots", slot == .left, "mic={s} left={d}..{d} swing={d} reversals={d} steady_buffers={d} right={d}..{d} swing={d} reversals={d} steady_buffers={d} settled={} after={d} ms", .{
        if (slot) |found| @tagName(found) else "undetermined",
        left.lowest,
        left.highest,
        left.swing(),
        left.reversals,
        left.steady_buffers,
        right.lowest,
        right.highest,
        right.swing(),
        right.reversals,
        right.steady_buffers,
        settled.reached,
        settled.after_ms,
    });
}

/// The range of both slots in the first buffers after the start, in their order.
/// It has no pass rule: how a microphone wakes up is not specified.
fn report_startup() void {
    harness.append("SELFTEST {s} pdm_startup: INFO", .{suite});
    for ([_]pdm_slots.Slot{ .left, .right }) |slot| {
        for (0..mic_buffers.len) |i| {
            const range = pdm_slots.measure(mic_buffer_len, mic_buffers[i..][0..1], slot);
            harness.append("{s}{d}..{d}", .{ if (i != 0) "," else if (slot == .left) " left=" else " right=", range.lowest, range.highest });
        }
    }
    harness.append("\r\n", .{});
}

const Settled = struct { reached: bool, after_ms: u64 };

/// Start the microphone and record until its offset is gone, see `pdm_slots`.
/// `after_start` sees the first buffers. A room that never lets the mean come to
/// rest ends the wait after more than ten time constants; the checks that follow
/// then judge what they hear. Every caller must stop the microphone, also after
/// an error. This takes less than 5 s of the harness watchdog.
fn start_and_settle(comptime after_start: ?fn () void) !Settled {
    try start_microphone();
    const begin = hal.time.get_time_since_boot();
    if (after_start) |report| report();
    const expires = common.deadline(4_000_000);
    while (true) {
        try record();
        const reached = pdm_slots.is_settled(mic_buffer_len, &mic_buffers);
        const now = hal.time.get_time_since_boot();
        if (reached or expires.is_reached_by(now))
            return .{ .reached = reached, .after_ms = now.diff(begin).to_us() / 1000 };
    }
}

/// Start the microphone and record its first buffers.
fn start_microphone() !void {
    board.set_peripheral_power(true);
    // The datasheet gives no time from power-on to sleep mode. Allow five times
    // the 10 ms wake-up time from sleep mode (SPK0415HM4H-B rev E §2).
    hal.time.sleep_ms(50);
    hal.clocks.hfxo.start();
    board.mic_data.set_pull(.down);
    mic = try .init(.{
        .clk = board.mic_clk,
        .din = board.mic_data,
        .operation = .Stereo,
        .edge = board.mic_edge,
    });
    try mic.start(&mic_buffers[0]);
    if (!wait_event(.started)) return error.StartTimeout;
    try record_after(1);
}

/// Fill `mic_buffers` with consecutive samples from now on. The caller owns them
/// afterwards, however long it takes until the next recording.
///
/// `queue_buffer` leaves an old buffer to the PDM until its END and the STARTED
/// of a replacement. `record_after` sees both for each of `mic_buffers` and leaves
/// `mic_idle_buffer` queued. EasyDMA uses that one again at every boundary that
/// nobody serves, so nothing else is written between two recordings. The STARTED
/// awaited here comes after such a boundary, and so what is running is known
/// again, with a whole buffer left to queue the next one.
fn record() !void {
    if (mic.state != .running) return error.MicrophoneNotRunning;
    _ = mic.take_event(.started);
    if (!wait_event(.started)) return error.StartTimeout;
    // END of the buffer before comes with STARTED. Take it well before the next.
    hal.time.sleep_ms(1);
    _ = mic.take_event(.end);
    try record_after(0);
}

/// Record into `mic_buffers` from the index `first` on, behind the buffer that has
/// just started.
fn record_after(first: usize) !void {
    for (first..mic_buffers.len + 1) |next| {
        try mic.queue_buffer(if (next < mic_buffers.len) &mic_buffers[next] else &mic_idle_buffer);
        if (!wait_event(.end)) return error.EndTimeout;
        if (!wait_event(.started)) return error.StartTimeout;
    }
}

fn stop_microphone() !void {
    if (mic.state == .running) {
        mic.request_stop();
        // Without STOPPED the PDM still owns the buffers and cannot be released.
        if (!wait_event(.stopped)) return error.PdmStopTimeout;
    }
    try mic.deinit();
}

/// Wait up to three times as long as a buffer takes.
fn wait_event(comptime event: hal.pdm.Event) bool {
    const expires = common.deadline(100_000);
    while (!mic.take_event(event)) {
        if (expires.is_reached_by(hal.time.get_time_since_boot())) return false;
    }
    return true;
}

/// Takes anyerror because it only names the errors of unrelated operations.
fn result_name(result: anyerror!void) []const u8 {
    return if (result) |_| "ok" else |err| @errorName(err);
}

/// Switch the pixels and look at them with the light sensor. This shows that the
/// chain takes data and that its light reaches the sensor. It can't show which
/// pixel is lit, or that its color is right.
fn neopixels() !void {
    hal.clocks.hfxo.start();
    try pixels.open();
    // The microphone and the analog sensors run next to dark pixels afterwards.
    defer pixels.close() catch |err| harness.check(suite, "neopixels_off", false, "{s}", .{@errorName(err)});

    // What an error leaves out is printed as `nan`.
    var dark: [5]f32 = @splat(std.math.nan(f32));
    var lit: [4]f32 = @splat(std.math.nan(f32));
    flash_pixels(&dark, &lit) catch |err|
        return harness.check(suite, "neopixels_light", false, "{s} dark={d:.1},{d:.1},{d:.1},{d:.1},{d:.1} lit={d:.1},{d:.1},{d:.1},{d:.1}", .{
            @errorName(err), dark[0], dark[1], dark[2], dark[3], dark[4], lit[0], lit[1], lit[2], lit[3],
        });
    const contrast = light_steps.smallest_contrast(lit.len, &dark, &lit);
    harness.check(suite, "neopixels_light", light_steps.follows(contrast), "contrast={d:.1} minimum={d} dark={d:.1},{d:.1},{d:.1},{d:.1},{d:.1} lit={d:.1},{d:.1},{d:.1},{d:.1} full_scale={d}", .{
        contrast, light_steps.smallest_step, dark[0], dark[1], dark[2],               dark[3], dark[4],
        lit[0],   lit[1],                    lit[2],  lit[3],  common.adc_full_scale,
    });

    // The rest has no pass rule: how much of a pixel the sensor sees depends on
    // its distance and on the case.
    for ([_][]const u8{ "red", "green", "blue" }, [_]pixels.Color{
        .{ .r = 40, .g = 0, .b = 0 },
        .{ .r = 0, .g = 40, .b = 0 },
        .{ .r = 0, .g = 0, .b = 40 },
    }) |name, color| {
        const step = light_step(&@splat(color)) catch |err|
            return harness.check(suite, "neopixels_color", false, "{s} {s}", .{ name, @errorName(err) });
        harness.append("SELFTEST {s} neopixels_color: INFO {s} dark={d:.1} lit={d:.1}\r\n", .{ suite, name, step.dark, step.lit });
    }
    for (0..pixels.count) |i| {
        var one = pixels.off;
        one[i] = .{ .r = 120, .g = 120, .b = 120 };
        const step = light_step(&one) catch |err|
            return harness.check(suite, "neopixels_single", false, "pixel={d} {s}", .{ i + 1, @errorName(err) });
        harness.append("SELFTEST {s} neopixels_single: INFO pixel={d} dark={d:.1} lit={d:.1}\r\n", .{ suite, i + 1, step.dark, step.lit });
    }
}

fn flash_pixels(dark: *[5]f32, lit: *[4]f32) !void {
    dark[0] = try light_with(&pixels.off);
    for (lit, dark[1..]) |*on, *off| {
        on.* = try light_with(&@splat(.{ .r = 40, .g = 40, .b = 40 }));
        off.* = try light_with(&pixels.off);
    }
}

fn light_step(colors: *const [pixels.count]pixels.Color) !struct { dark: f32, lit: f32 } {
    return .{ .dark = try light_with(&pixels.off), .lit = try light_with(colors) };
}

/// Mean light count while the pixels show `colors`. The window holds whole
/// periods of the flicker of lamps on 50 Hz and on 60 Hz mains.
fn light_with(colors: *const [pixels.count]pixels.Color) !f32 {
    try pixels.show(colors);
    // Sending takes less than 1 ms, and the sensor follows within 0.22 ms
    // (ALS-PT19-315C/L177/TR8, electro-optical characteristics).
    hal.time.sleep_ms(3);
    const end = common.deadline(50_000);
    var sum: u32 = 0;
    var samples: u32 = 0;
    while (true) {
        sum += try common.analog_count(board.light_input);
        samples += 1;
        if (end.is_reached_by(hal.time.get_time_since_boot())) break;
    }
    return @as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(samples));
}

fn accelerometer() !void {
    const imu = try accel.open();
    defer accel.close();
    var identity: [1]u8 = undefined;
    accel.read_registers(0x0f, &identity) catch |err|
        return harness.check(suite, "accel_identity", false, "{s}", .{@errorName(err)});
    // LIS3DH DocID17530 Rev 2 §8.5.
    harness.check(suite, "accel_identity", identity[0] == 0x33, "who_am_i=0x{x:0>2}", .{identity[0]});
    if (identity[0] != 0x33) return;
    imu.init() catch |err| return harness.check(suite, "accel_init", false, "{s}", .{@errorName(err)});
    defer imu.deinit();

    try finish_accelerometer_check(imu, "accel_self_test", accelerometer_self_test());
    // One frame for each interrupt uses data-ready, a batch uses the watermark,
    // and the last case is the chip's fastest rate at 400 kHz.
    try finish_accelerometer_check(imu, "accel_single", accelerometer_stream(imu, "accel_single", 100_000, 1));
    try finish_accelerometer_check(imu, "accel_batch", accelerometer_stream(imu, "accel_batch", 400_000, 16));
    try finish_accelerometer_check(imu, "accel_fast", accelerometer_stream(imu, "accel_fast", 1_344_000, 13));
    try finish_accelerometer_check(imu, "accel_overrun", accelerometer_overrun(imu));
    try finish_accelerometer_check(imu, "accel_resting_face", accelerometer_resting_face(imu));
    try finish_accelerometer_check(imu, "accel_tap", accelerometer_tap(imu));
    try finish_accelerometer_check(imu, "accel_ringing", accelerometer_ringing(imu));
    try finish_accelerometer_check(imu, "accel_fall", accelerometer_fall(imu));
}

/// Report an error that the check itself has not. After a fault, reset the driver
/// so that the next check still runs.
fn finish_accelerometer_check(imu: IMU, name: []const u8, result: anyerror!void) !void {
    result catch |err| harness.check(suite, name, false, "{s}", .{@errorName(err)});
    if (accel.stream.phase == .idle) return;
    imu.deinit();
    try imu.init();
}

fn accelerometer_self_test() !void {
    const moved = (try accel.stream.self_test()).accel;
    harness.check(suite, "accel_self_test", moved[0].passed and moved[1].passed and moved[2].passed, "x={d} y={d} z={d} limits=17..360", .{
        moved[0].change, moved[1].change, moved[2].change,
    });
}

fn accelerometer_config(rate_mhz: u32, batch: u16) IMU.Config {
    return .{ .rate_mhz = rate_mhz, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = batch };
}

/// INT1 since its count was `edges`. No interrupt with the pin low is a silent
/// chip, with the pin high a missed edge.
const Int1 = struct {
    interrupts: u32,
    level: u1,

    fn since(edges: u32) Int1 {
        return .{ .interrupts = accel.int1_edges() -% edges, .level = board.accel_int1.read() };
    }
};

/// Stream undisturbed for a second.
fn accelerometer_stream(imu: IMU, comptime name: []const u8, rate_mhz: u32, batch: u16) !void {
    const applied = try imu.configure(accelerometer_config(rate_mhz, batch));
    const edges = accel.int1_edges();
    try imu.start(.{ .stream = true });
    var stats: StreamStats = .{};
    const collected = collect_frames(imu, &stats, 1_000_000);
    const int1: Int1 = .since(edges);
    // This can also return an error that the last service held back.
    const stopped = imu.stop();

    const completed = !std.meta.isError(collected) and !std.meta.isError(stopped);
    const measured = stats.rate_mhz();
    // The driver plans for a chip within 10% of its nominal rate, which the
    // datasheet does not specify (docs/design/lis3dh.md).
    const rate_ok = common.stream_stats.is_within_percent(measured, applied.rate_mhz, 10);
    harness.check(suite, name, completed and stats.is_lossless() and stats.disordered == 0 and rate_ok, "rate={?d} nominal={d} mHz batch={d} frames={d} gaps={d} lost={d} unknown_losses={d} disordered={d} interrupts={d} int1={d} stream={s} stop={s}", .{
        measured,        applied.rate_mhz, batch,                  stats.frames,         stats.gaps, stats.lost_frames, stats.unknown_losses, stats.disordered,
        int1.interrupts, int1.level,       result_name(collected), result_name(stopped),
    });
    const mg = stats.mean_mg(applied.accel_ng_per_lsb) orelse
        return harness.check(suite, name ++ "_gravity", false, "no frames", .{});
    const magnitude = common.stream_stats.magnitude(mg);
    harness.check(suite, name ++ "_gravity", common.stream_stats.is_gravity(magnitude), "x={d:.0} y={d:.0} z={d:.0} magnitude={d:.0} limits={d}+-{d} spread={d:.0} mg", .{
        mg[0],                          mg[1],                                    mg[2],                                     magnitude,
        common.stream_stats.gravity_mg, common.stream_stats.gravity_tolerance_mg, stats.spread_mg(applied.accel_ng_per_lsb),
    });
}

/// Service the stream when its interrupt asks for it, as an application does.
fn collect_frames(imu: IMU, stats: *StreamStats, duration_us: u64) !void {
    var frames: [accel.max_batch]IMU.Frame = undefined;
    const end = common.deadline(duration_us);
    var quiet = common.deadline(500_000);
    var more = false;
    while (true) {
        const now = hal.time.get_time_since_boot();
        if (end.is_reached_by(now)) return;
        if (!more and !imu.pending()) {
            if (quiet.is_reached_by(now)) return error.NoInterrupt;
            continue;
        }
        quiet = common.deadline(500_000);
        more = (try service_frames(imu, stats, &frames)).more;
    }
}

fn service_frames(imu: IMU, stats: *StreamStats, frames: *[accel.max_batch]IMU.Frame) !IMU.Serviced {
    const serviced = try imu.service(frames);
    stats.add_service(hal.time.get_time_since_boot().to_us(), serviced.frames, serviced.lost_frames);
    for (frames[0..serviced.frames]) |frame|
        stats.add_frame(frame.timestamp_us, frame.accel, frame.flags.gap_before);
    return serviced;
}

/// Leave the FIFO alone until it has overflowed. The next service must report a
/// loss, and the stream after it must be whole again.
fn accelerometer_overrun(imu: IMU) !void {
    const applied = try imu.configure(accelerometer_config(100_000, 8));
    const edges = accel.int1_edges();
    try imu.start(.{ .stream = true });
    defer imu.stop() catch |err| harness.check(suite, "accel_overrun_stop", false, "{s}", .{@errorName(err)});
    var before: StreamStats = .{};
    collect_frames(imu, &before, 300_000) catch |err|
        return stream_failed("accel_overrun", "before", err, before, edges);
    // The FIFO holds 32 frames, 320 ms at the nominal rate.
    hal.time.sleep_ms(500);
    var late: StreamStats = .{};
    var frames: [accel.max_batch]IMU.Frame = undefined;
    const serviced = service_frames(imu, &late, &frames) catch |err|
        return stream_failed("accel_overrun", "late", err, late, edges);
    harness.check(suite, "accel_overrun", before.is_lossless() and serviced.lost_since_last and serviced.lost_frames == null, "before_frames={d} before_lossless={} loss_reported={} lost={?d} frames={d}", .{
        before.frames, before.is_lossless(), serviced.lost_since_last, serviced.lost_frames, serviced.frames,
    });
    var after: StreamStats = .{};
    collect_frames(imu, &after, 500_000) catch |err|
        return stream_failed("accel_overrun_recovery", "after", err, after, edges);
    const measured = after.rate_mhz();
    // The first frame carries the mark of the loss.
    const recovered = after.gaps == 1 and after.lost_frames == 0 and after.unknown_losses == 0 and
        common.stream_stats.is_within_percent(measured, applied.rate_mhz, 10);
    harness.check(suite, "accel_overrun_recovery", recovered, "frames={d} gaps={d} lost={d} unknown_losses={d} rate={?d} mHz", .{
        after.frames, after.gaps, after.lost_frames, after.unknown_losses, measured,
    });
}

/// Report the error that ended the stream. `part` says which part of it `stats`
/// covers.
fn stream_failed(name: []const u8, part: []const u8, err: anyerror, stats: StreamStats, edges: u32) void {
    const int1: Int1 = .since(edges);
    harness.check(suite, name, false, "{s} part={s} frames={d} gaps={d} lost={d} unknown_losses={d} interrupts={d} int1={d}", .{
        @errorName(err), part, stats.frames, stats.gaps, stats.lost_frames, stats.unknown_losses, int1.interrupts, int1.level,
    });
}

/// Start twice with orientation events on a board that does not move. Any
/// event must name the side that faces up. Whether the side held through a start
/// gives an event at all is reported and not judged: the documents do not say.
fn accelerometer_resting_face(imu: IMU) !void {
    try imu.configure_events(.{ .enabled = .{ .orientation = true }, .orientation_threshold_deg = 60 });
    const applied = try imu.configure(accelerometer_config(100_000, 0));
    for (1..3) |run| {
        const edges = accel.int1_edges();
        var seen: ?IMU.Face = null;
        const reading = rest_on_face(imu, &seen);
        const int1: Int1 = .since(edges);
        const stopped = imu.stop();
        // The last read of `stop` can queue an event of the same session.
        const last = next_face(imu);
        if (seen == null) seen = last;
        const event = if (seen) |face| @tagName(face) else "none";
        const frame = reading catch |err|
            return harness.check(suite, "accel_resting_face", false, "start={d} {s} event={s} interrupts={d} int1={d} stop={s}", .{
                run, @errorName(err), event, int1.interrupts, int1.level, result_name(stopped),
            });
        const g = IMU.accel_g(frame, applied);
        const up: IMU.Face = @fromBackingInt(@intCast(common.stream_stats.strongest_face(g)));
        const ok = if (seen) |face| face == up else true;
        harness.check(suite, "accel_resting_face", ok and !std.meta.isError(stopped), "start={d} up={s} event={s} x={d:.2} y={d:.2} z={d:.2} g stop={s}", .{
            run, @tagName(up), event, g[0], g[1], g[2], result_name(stopped),
        });
        stopped catch return; // The next start needs a stopped driver.
    }
}

/// The chip's self-test moves the output of a board at rest (DocID17530 Rev 2 §8.11,
/// Table 39), which stands in for a movement.
fn shift_output(shifted: bool) !void {
    // CTRL_REG4 as `motion_config` makes the driver write it: BDU, ±2 g, normal mode.
    // 0x02 is self-test 0.
    try accel.write_register(0x23, if (shifted) 0x82 else 0x80);
}

const motion_config: IMU.Config = .{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 4, .bandwidth_mhz = 50_000 };
const pushes = 4;

const Motion = struct {
    taps: u32 = 0,
    falls: u32 = 0,
    wake_ups: u32 = 0,
    dropped: u32 = 0,
    /// The most frames in a row that read below `fall_mg` on every axis.
    longest_fall: u32 = 0,
    fall: u32 = 0,
};
/// The self-test moves an axis by about twice as much. The high-pass filter turns the end of a
/// push into a step the other way, which must stay below this: a movement that stays above the
/// threshold for longer than the shock time is no tap.
const push_threshold_mg = 250;
/// Between one g and what the self-test adds to it on this board.
const fall_mg = 1200;

/// Move the output `pushes` times and count the events. Between pushes the output has
/// time to settle, shifted by the self-test or not.
fn watch_pushes(imu: IMU, ng_per_lsb: u32, rest_shifted: bool, push_us: u64, seen: *Motion) !void {
    try shift_output(rest_shifted);
    try watch_motion(imu, ng_per_lsb, 300_000, seen);
    seen.* = .{};
    for (0..pushes) |_| {
        try shift_output(!rest_shifted);
        try watch_motion(imu, ng_per_lsb, push_us, seen);
        try shift_output(rest_shifted);
        try watch_motion(imu, ng_per_lsb, 400_000, seen);
    }
}

fn watch_motion(imu: IMU, ng_per_lsb: u32, duration_us: u64, seen: *Motion) !void {
    var frames: [motion_config.batch_frames]IMU.Frame = undefined;
    const end = common.deadline(duration_us);
    var more = false;
    while (!end.is_reached_by(hal.time.get_time_since_boot())) {
        if (!more and !imu.pending()) continue;
        const serviced = try imu.service(&frames);
        more = serviced.more;
        seen.dropped += serviced.dropped_events;
        for (frames[0..serviced.frames]) |frame| {
            const falling = for (frame.accel) |raw| {
                if (@as(u64, @abs(raw)) * ng_per_lsb >= fall_mg * std.time.ns_per_ms) break false;
            } else true;
            seen.fall = if (falling) seen.fall + 1 else 0;
            seen.longest_fall = @max(seen.longest_fall, seen.fall);
        }
        while (imu.next_event()) |event| switch (event) {
            .tap => seen.taps += 1,
            .free_fall => seen.falls += 1,
            .wake_up => seen.wake_ups += 1,
            else => {},
        };
    }
}

/// A short push is one tap, and also a wake-up. Neither may hide or repeat the tap.
fn accelerometer_tap(imu: IMU) !void {
    const applied = try imu.configure(motion_config);
    try imu.configure_events(.{
        .enabled = .{ .single_tap = true, .wake_up = true },
        .tap_threshold_mg = push_threshold_mg,
        .tap_shock_ms = 70,
        .tap_quiet_ms = 10,
        .wake_up_threshold_mg = 90,
        .wake_up_ms = 0,
    });
    try imu.start(.{ .stream = true });
    var seen: Motion = .{};
    const watched = watch_pushes(imu, applied.accel_ng_per_lsb, false, 30_000, &seen);
    const stopped = imu.stop();
    const ok = !std.meta.isError(watched) and !std.meta.isError(stopped) and seen.taps == pushes and seen.wake_ups >= pushes;
    harness.check(suite, "accel_tap", ok, "pushes={d} taps={d} wake_ups={d} dropped={d} watch={s} stop={s}", .{
        pushes, seen.taps, seen.wake_ups, seen.dropped, result_name(watched), result_name(stopped),
    });
}

/// Three pushes within the quiet time are one tap that rings.
fn accelerometer_ringing(imu: IMU) !void {
    const applied = try imu.configure(motion_config);
    try imu.configure_events(.{
        .enabled = .{ .single_tap = true },
        .tap_threshold_mg = push_threshold_mg,
        .tap_shock_ms = 70,
        .tap_quiet_ms = 250,
    });
    try imu.start(.{ .stream = true });
    var seen: Motion = .{};
    const watched = watch_ringing(imu, applied.accel_ng_per_lsb, &seen);
    const stopped = imu.stop();
    const ok = !std.meta.isError(watched) and !std.meta.isError(stopped) and seen.taps == pushes;
    harness.check(suite, "accel_ringing", ok, "groups={d} taps={d} dropped={d} watch={s} stop={s}", .{
        pushes, seen.taps, seen.dropped, result_name(watched), result_name(stopped),
    });
}

fn watch_ringing(imu: IMU, ng_per_lsb: u32, seen: *Motion) !void {
    try shift_output(false);
    try watch_motion(imu, ng_per_lsb, 300_000, seen);
    seen.* = .{};
    for (0..pushes) |_| {
        for (0..3) |_| {
            try shift_output(true);
            try watch_motion(imu, ng_per_lsb, 20_000, seen);
            try shift_output(false);
            try watch_motion(imu, ng_per_lsb, 60_000, seen);
        }
        try watch_motion(imu, ng_per_lsb, 500_000, seen);
    }
}

/// With the self-test on, a board that lies flat shows more than `fall_mg`. Without it
/// every axis is below that, which with this threshold is a fall. The step should wake
/// the chip up as well. In another position the frames can show no fall, and then none
/// may be reported.
fn accelerometer_fall(imu: IMU) !void {
    const applied = try imu.configure(motion_config);
    try imu.configure_events(.{
        .enabled = .{ .free_fall = true, .wake_up = true },
        .free_fall_threshold_mg = fall_mg,
        .free_fall_ms = 50,
        .wake_up_threshold_mg = 90,
        .wake_up_ms = 0,
    });
    try imu.start(.{ .stream = true });
    var seen: Motion = .{};
    const watched = watch_pushes(imu, applied.accel_ng_per_lsb, true, 200_000, &seen);
    const stopped = imu.stop();
    // The condition must hold for 6 samples. Leave out what is close to that.
    const expected = seen.longest_fall >= 12;
    const events_ok = if (expected) seen.falls >= pushes else if (seen.longest_fall < 4) seen.falls == 0 else true;
    harness.check(suite, "accel_fall", !std.meta.isError(watched) and !std.meta.isError(stopped) and events_ok, "pushes={d} falls={d} longest={d} frames below={d} mg wake_ups={d} dropped={d} watch={s} stop={s}", .{
        pushes, seen.falls, seen.longest_fall, fall_mg, seen.wake_ups, seen.dropped, result_name(watched), result_name(stopped),
    });
}

fn rest_on_face(imu: IMU, seen: *?IMU.Face) !IMU.Frame {
    try imu.start(.{ .stream = false });
    hal.time.sleep_ms(300);
    _ = try imu.service(&.{});
    seen.* = next_face(imu);
    return read_accelerometer(imu);
}

/// The side that the last of the queued orientation events names.
fn next_face(imu: IMU) ?IMU.Face {
    var last: ?IMU.Face = null;
    while (imu.next_event()) |event| {
        if (event == .orientation) last = event.orientation.face;
    }
    return last;
}

fn read_accelerometer(imu: IMU) !IMU.Frame {
    const expires = common.deadline(100_000);
    while (true) {
        return imu.read_frame() catch |err| switch (err) {
            error.NotReady => if (expires.is_reached_by(hal.time.get_time_since_boot())) return err else continue,
            else => return err,
        };
    }
}

fn run_flash() !void {
    var config = board.flash_qspi_config;
    // Only 4 KiB erases here. Keep a fault timeout below the harness watchdog.
    config.flash_timeout_us = 500_000;
    try flash.init(config);
    defer {
        const result = flash.deinit();
        harness.check(suite, "flash_deinit", if (result) |_| true else |_| false, "{s}", .{result_name(result)});
    }

    const id = try flash.read_jedec_id();
    const part = board.flash_part(id);
    harness.check(suite, "flash_id", part != null, "id={x:0>2}{x:0>2}{x:0>2} part={s}", .{ id[0], id[1], id[2], if (part) |known| @tagName(known) else "unknown" });
    if (part == null) return;
    try board.enable_flash_quad(&flash);
    var status2: [1]u8 = .{0};
    try flash.custom_instruction(0x35, &status2);
    const quad = status2[0] & 2 != 0;
    harness.check(suite, "flash_quad", quad, "status2=0x{x:0>2}", .{status2[0]});
    if (!quad) return;

    const storage = try hal.drivers.QspiFlash.init(&flash, 0, config.capacity);
    const offset = try blank_sector.find(storage, config.capacity) orelse {
        harness.append("SELFTEST {s} flash_program: NOT RUN no blank sector, nothing written\r\n", .{suite});
        harness.append("SELFTEST {s} flash_erase: NOT RUN no blank sector, nothing erased\r\n", .{suite});
        return;
    };
    const result = blank_sector.exercise(storage, offset);
    const pattern = &blank_sector.pattern;
    if (result.program) |readback|
        harness.check(suite, "flash_program", std.mem.eql(u8, pattern, &readback), "offset=0x{x} expected={x} read={x}", .{ offset, pattern, &readback })
    else |err|
        harness.check(suite, "flash_program", false, "offset=0x{x} {s}", .{ offset, @errorName(err) });
    harness.check(suite, "flash_erase", if (result.erase) |_| true else |_| false, "offset=0x{x} {s}", .{ offset, result_name(result.erase) });
}
