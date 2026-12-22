//! Circuit Playground Bluefruit self-test. Cover the light sensor only after
//! the test, and put the slide switch in its open position before resetting.
const std = @import("std");
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const common = @import("circuit_playground");
const light_steps = common.light_steps;
const pixels = common.pixels;
const blank_sector = @import("blank_sector.zig");
const harness = @import("harness.zig");
const pdm_slots = @import("pdm_slots.zig");

pub const panic = microzig.panic;
pub const init = harness.init;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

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
