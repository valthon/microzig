//! Circuit Playground Bluefruit self-test. Before resetting, put the slide switch
//! in its open position and lay the board down in a quiet room, with the light
//! sensor uncovered and nothing on the touch pads. Leave it alone until the report.
const std = @import("std");
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const IMU = microzig.drivers.base.IMU;
const common = @import("circuit_playground");
const accel = common.accel;
const light_steps = common.light_steps;
const pixels = common.pixels;
const stopwatch = common.stopwatch;
const speaker_output = common.speaker_output;
const tone_detector = common.tone_detector;
const tones = common.tones;
const touch_pads = common.touch_pads;
const TouchStats = common.touch_stats.TouchStats;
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
    .PWM0 = .{ .c = speaker.interrupt },
} };
pub const selftest_report_bytes = 16 * 1024;

const suite = "circuit_playground";
/// Long enough to queue whole tones, so that the foreground can listen meanwhile.
const speaker = speaker_output.Speaker(16384);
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
    play_and_listen() catch |err| harness.check(suite, "speaker", false, "{s}", .{@errorName(err)});
    touch() catch |err| harness.check(suite, "touch", false, "{s}", .{@errorName(err)});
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

// A harmonic of one is not near the other, also after folding at half of the
// microphone's rate.
const first_hz = 1800;
const second_hz = 2600;
/// A quarter of full scale.
const tone_amplitude = 8000;
/// The microphone's frames for each second, from the clock divider above.
const mic_rate_hz = 32e6 / 31.0 / 64.0;

/// How much of each tone the microphone heard, and how many samples still waited
/// for the speaker when the recording ended.
const Heard = struct { first: f32, second: f32, queued: usize };

/// Play tones and find them in what the microphone records. This shows that the
/// speaker sounds and at which pitch. It says nothing about loudness or quality.
fn play_and_listen() !void {
    hal.clocks.hfxo.start();
    board.set_peripheral_power(true);
    try speaker.open();
    const output = &speaker.output;
    defer output.deinit() catch |err| harness.check(suite, "speaker_release", false, "{s}", .{@errorName(err)});
    try speaker.start();
    defer {
        const result = output.stop();
        harness.check(suite, "speaker_stop", if (result) |_| true else |_| false, "{s}", .{result_name(result)});
    }

    // One start for all of the checks, since each start has to settle.
    const settling = start_and_settle(null);
    defer stop_microphone() catch |err| harness.check(suite, "speaker_microphone", false, "release={s}", .{@errorName(err)});
    if (settling) |settled|
        harness.append("SELFTEST {s} speaker_microphone: INFO settled={} after={d} ms\r\n", .{ suite, settled.reached, settled.after_ms })
    else |err|
        harness.check(suite, "speaker_microphone", false, "{s}", .{@errorName(err)});

    // The amplifier is on and plays silence, so its own noise is in this. No tone
    // passes against `nan`.
    const silence: Heard = listen() catch |err| blk: {
        speaker_failed("speaker_silence", err);
        break :blk .{ .first = std.math.nan(f32), .second = std.math.nan(f32), .queued = 0 };
    };
    if (play_and_hear(first_hz)) |heard| {
        const flushed = output.flush(.from_ms(600));
        harness.check(suite, "speaker_first_tone", !std.meta.isError(flushed) and tone_detector.is_heard(heard.first, heard.second, silence.first), "{d} Hz={d:.1} {d} Hz={d:.1} silence={d:.1} flush={s}", .{
            first_hz, heard.first, second_hz, heard.second, silence.first, result_name(flushed),
        });
    } else |err| tone_failed("speaker_first_tone", err);
    if (play_and_hear(second_hz)) |heard| {
        const flushed = output.flush(.from_ms(600));
        harness.check(suite, "speaker_second_tone", !std.meta.isError(flushed) and tone_detector.is_heard(heard.second, heard.first, silence.second), "{d} Hz={d:.1} {d} Hz={d:.1} silence={d:.1} flush={s}", .{
            second_hz, heard.second, first_hz, heard.first, silence.second, result_name(flushed),
        });
    } else |err| tone_failed("speaker_second_tone", err);
    speaker_under_load() catch |err| tone_failed("speaker_load", err);
    speaker_late_interrupt(silence) catch |err| tone_failed("speaker_resync", err);
}

fn play_and_hear(hz: u16) !Heard {
    try play_tones(&.{.{ .hz = hz, .ms = 400 }});
    return listen();
}

/// Report an error that ended a check of the speaker, with the output's counts
/// since it was opened.
fn speaker_failed(name: []const u8, err: anyerror) void {
    const status = speaker.output.status();
    harness.check(suite, name, false, "{s} phase={s} queued={d} underruns={d} resyncs={d} dropped={d} starts={d}", .{
        @errorName(err),                                      @tagName(status.phase), status.queued, status.underruns, status.resyncs, status.dropped,
        @atomicLoad(u32, &speaker.output.starts, .monotonic),
    });
}

/// Like `speaker_failed`, and let the queue run empty for the next check.
fn tone_failed(name: []const u8, err: anyerror) void {
    speaker_failed(name, err);
    speaker.output.flush(.from_ms(1100)) catch |flush_err| speaker_failed(name, flush_err);
}

fn play_tones(notes: []const tones.Note) !void {
    var player: tones.Player(speaker_output.rate_hz) = .{ .notes = notes, .amplitude = tone_amplitude };
    var chunk: [64]i16 = undefined;
    while (true) {
        const count = player.fill(&chunk);
        if (count == 0) break;
        if (speaker.output.write(chunk[0..count]) != count) return error.QueueFull;
    }
    // The two buffers before the first of these samples, and the speaker's start.
    hal.time.sleep_ms(30);
}

/// Record the microphone and measure both tones. This ends within 200 ms: up to
/// one buffer until the recording starts, its buffers, and one more to end it.
fn listen() !Heard {
    try record();
    const queued = speaker.output.status().queued;
    const frames = mic_buffers.len * mic_buffer_len / 2;
    var first: tone_detector.Tone = .init(first_hz, mic_rate_hz, frames);
    var second: tone_detector.Tone = .init(second_hz, mic_rate_hz, frames);
    for (&mic_buffers) |*buffer| {
        var i: usize = 0; // The microphone is in the left slot, see `pdm_slots`.
        while (i < buffer.len) : (i += 2) {
            first.add(buffer[i]);
            second.add(buffer[i]);
        }
    }
    return .{ .first = first.amplitude(), .second = second.amplitude(), .queued = queued };
}

/// Count the buffers played while the processor and the buses work on the other
/// devices. The stopwatch runs from the same crystal as the PWM, so this finds
/// gaps and repeats, not an error of the crystal.
fn speaker_under_load() !void {
    const output = &speaker.output;
    try stopwatch.start();
    defer stopwatch.stop();
    _ = try accel.open();
    defer accel.close();
    try pixels.open();
    defer pixels.close() catch |err| harness.check(suite, "speaker_load_pixels", false, "{s}", .{@errorName(err)});

    const before = output.status();
    try play_tones(&.{.{ .hz = first_hz, .ms = 900 }});
    const first_start = try next_start();
    const begin = stopwatch.now();
    var rounds: u32 = 0;
    const load = load_buses(&rounds);
    // Playback that has stopped shows as a rate that is too low.
    const last_start = next_start() catch @atomicLoad(u32, &output.starts, .acquire);
    const elapsed_us = (stopwatch.now() -% begin) / stopwatch.ticks_per_us;
    const after = output.status();
    // A load that failed early leaves most of the tone in the queue.
    const flushed = output.flush(.from_ms(1100));

    const samples = @as(u64, last_start -% first_start) * speaker_output.buffer_frames;
    const measured: u32 = @intCast(samples * std.time.us_per_s * 1000 / elapsed_us);
    const underruns = after.underruns -% before.underruns;
    const resyncs = after.resyncs -% before.resyncs;
    // One buffer more or less is above 1% of this time.
    const rate_ok = common.stream_stats.is_within_percent(measured, speaker.Output.achieved_rate_hz * 1000, 1);
    const completed = !std.meta.isError(load) and !std.meta.isError(flushed);
    harness.check(suite, "speaker_load", completed and rate_ok and resyncs == 0 and after.queued != 0, "rate={d} nominal={d} mHz samples={d} resyncs={d} underruns={d} queued={d} load_rounds={d} load={s} flush={s}", .{
        measured, speaker.Output.achieved_rate_hz * 1000, samples, resyncs, underruns, after.queued, rounds, result_name(load), result_name(flushed),
    });
}

/// Keep the other devices busy for 700 ms.
fn load_buses(rounds: *u32) !void {
    const end = common.deadline(700_000);
    while (!end.is_reached_by(hal.time.get_time_since_boot())) : (rounds.* += 1) {
        try pixels.show(&pixels.off);
        _ = try common.analog_count(board.light_input);
        var identity: [1]u8 = undefined;
        try accel.read_registers(0x0f, &identity);
    }
}

/// Wait for the next buffer to start and return its number.
fn next_start() !u32 {
    const starts = &speaker.output.starts;
    const previous = @atomicLoad(u32, starts, .acquire);
    const expires = common.deadline(50_000);
    while (true) {
        const now = @atomicLoad(u32, starts, .acquire);
        if (now != previous) return now;
        if (expires.is_reached_by(hal.time.get_time_since_boot())) return error.PlaybackStopped;
    }
}

/// Hold the interrupt back for more than two buffers in the middle of the first
/// tone. The driver must notice, and go on with the rest of the queue in order.
fn speaker_late_interrupt(silence: Heard) !void {
    const output = &speaker.output;
    const second_ms = 400;
    const second_samples = second_ms * speaker_output.rate_hz / 1000;
    const before = output.status();
    try play_tones(&.{ .{ .hz = first_hz, .ms = 600 }, .{ .hz = second_hz, .ms = second_ms } });
    microzig.cpu.interrupt.disable(.PWM0);
    hal.time.sleep_ms(20);
    microzig.cpu.interrupt.enable(.PWM0);
    hal.time.sleep_ms(30);
    const resynced = output.status();
    const resyncs = resynced.resyncs -% before.resyncs;
    harness.check(suite, "speaker_resync", resyncs == 1, "late=20 ms resyncs={d} dropped={d}", .{ resyncs, resynced.dropped -% before.dropped });

    if (listen()) |heard| {
        // What the speaker played during `listen` is the first tone only if all of
        // the second one is still queued.
        const in_first = heard.queued >= second_samples;
        harness.check(suite, "speaker_after_resync", in_first and tone_detector.is_heard(heard.first, heard.second, silence.first), "{d} Hz={d:.1} {d} Hz={d:.1} silence={d:.1} queued={d}", .{
            first_hz, heard.first, second_hz, heard.second, silence.first, heard.queued,
        });
    } else |err| speaker_failed("speaker_after_resync", err);
    if (hear_second_tone(second_samples)) |heard| {
        harness.check(suite, "speaker_order_after_resync", tone_detector.is_heard(heard.second, heard.first, silence.second), "{d} Hz={d:.1} {d} Hz={d:.1} silence={d:.1}", .{
            second_hz, heard.second, first_hz, heard.first, silence.second,
        });
    } else |err| speaker_failed("speaker_order_after_resync", err);

    // `flush` reports what was lost since the last one.
    const reported = output.reported_drops;
    const flushed = output.flush(.from_ms(600));
    const dropped = output.status().dropped -% reported;
    const flush_ok = if (flushed) |_| dropped == 0 else |err| err == error.SamplesDropped and dropped != 0;
    harness.check(suite, "speaker_flush", flush_ok, "{s} dropped={d}", .{ result_name(flushed), dropped });
}

fn hear_second_tone(second_samples: usize) !Heard {
    const expires = common.deadline(700_000);
    while (speaker.output.status().queued > second_samples) {
        if (expires.is_reached_by(hal.time.get_time_since_boot())) return error.PlaybackStopped;
    }
    hal.time.sleep_ms(30);
    return listen();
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

/// Read the pads while nothing touches them. This shows that each one charges and
/// discharges, and steadily. It can't show that a finger is noticed. A pad that
/// fails is not read again; the others go on.
fn touch() !void {
    const sensor: touch_pads.Sensor = try .init();
    var stats: [touch_pads.pads.len]TouchStats = @splat(.{});
    var detectors: [touch_pads.pads.len]microzig.drivers.input.TouchPad = undefined;
    var presses: [touch_pads.pads.len]u32 = @splat(0);
    var failures: [touch_pads.pads.len]?anyerror = @splat(null);
    for (&detectors) |*detector| detector.* = try .init(touch_pads.thresholds);
    for (0..3 * touch_pads.thresholds.learn) |_| {
        for (touch_pads.pads, &stats, &detectors, &presses, &failures) |pad, *pad_stats, *detector, *count, *failure| {
            if (failure.* != null) continue;
            const reading = touch_pads.read(sensor, pad.pin) catch |err| {
                failure.* = err;
                continue;
            };
            pad_stats.add(reading.ticks, reading.saturated);
            count.* += @intFromBool(detector.update(reading.ticks) == .pressed);
        }
        hal.time.sleep_ms(5);
    }
    const limit = touch_pads.thresholds.release_threshold;
    for (touch_pads.pads, stats, presses, failures) |pad, pad_stats, count, failure| {
        if (failure) |err| {
            harness.check(suite, "touch_read", false, "{s} {s} readings={d}", .{ pad.name, @errorName(err), pad_stats.readings });
            continue;
        }
        harness.check(suite, "touch_untouched", pad_stats.is_steady(limit) and count == 0, "pad={s} mean={d} lowest={d} highest={d} spread={d} spread_limit={d} saturated={d} presses={d} readings={d}", .{
            pad.name,           pad_stats.mean(), pad_stats.lowest,    pad_stats.highest,
            pad_stats.spread(), limit,            pad_stats.saturated, count,
            pad_stats.readings,
        });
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
