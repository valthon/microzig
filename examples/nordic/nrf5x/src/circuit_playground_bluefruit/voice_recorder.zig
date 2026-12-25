//! Hold button A to record, release it to hear the recording, and press B to hear
//! it again. Needs no terminal.
const std = @import("std");
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const common = @import("circuit_playground");
const capture = @import("capture.zig");
const loudness = @import("loudness.zig");
const Console = @import("console.zig").Console;
const rate_hz = common.speaker_output.rate_hz;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{ .interrupts = .{
    .PWM0 = .{ .c = speaker.interrupt },
} };

comptime {
    _ = microzig.export_startup();
}

/// 64 ms of samples ahead of the interrupt.
const speaker = common.speaker_output.Speaker(1024);

/// About 5 s in 160 KiB, of 256 KiB of RAM. Not undefined, so that a debug build
/// does not store it in flash.
var recording: [80 * capture.buffer_len]i16 = @splat(0);
var gains: [loudness.blocks(recording.len)]f32 = undefined;

pub fn main() void {
    board.init();
    for ([_]hal.gpio.Pin{ board.button_a, board.button_b }) |button| {
        button.set_direction(.in);
        button.set_pull(.down);
        button.set_input_buffer(.connect);
    }
    var console = Console.init();
    run(&console) catch |err| console.fail("Voice recorder: {s}", .{@errorName(err)});
}

fn run(console: *Console) !noreturn {
    try speaker.open();
    // The PDM and the speaker have the same rate from the same crystal, so the
    // recording plays at its original pitch and length.
    var microphone: capture.Capture = try .init(.@"16k");
    try microphone.start();
    // The microphone runs all the time, since it has to settle after each start.
    const settled = common.deadline(capture.settling_samples * std.time.us_per_s / rate_hz);
    while (!settled.is_reached_by(hal.time.get_time_since_boot())) console.poll();

    var recorded: []const i16 = &.{};
    var gain: loudness.Gain = undefined;
    var b_was_pressed = false;
    var hint_due = false;
    while (true) {
        console.poll();
        if (console.terminal_opened()) hint_due = true;
        if (hint_due and console.offer("Hold A to record, release it to listen. B plays the recording again.", .{})) hint_due = false;
        if (is_pressed(board.button_a)) {
            const samples = try record(console, &microphone);
            // A full recording ends before the button is released.
            while (is_pressed(board.button_a)) console.poll();
            if (samples.len == 0) continue; // Keep the recording before.
            gain = loudness.level(samples, &gains);
            recorded = samples;
            try play(console, recorded, gain);
        } else if (is_pressed(board.button_b) and !b_was_pressed and recorded.len != 0) {
            try play(console, recorded, gain);
        }
        b_was_pressed = is_pressed(board.button_b);
    }
}

fn is_pressed(button: hal.gpio.Pin) bool {
    return button.read() == 1;
}

/// Record while A is pressed and there is room. The red LED is on meanwhile. The
/// buffer in progress at the release is left out, and with it the click of the
/// button.
fn record(console: *Console, microphone: *capture.Capture) ![]i16 {
    try microphone.follow();
    board.led1.put(board.led_active_state);
    defer board.led1.put(1 - board.led_active_state);
    var length: usize = 0;
    while (length < recording.len and is_pressed(board.button_a)) {
        console.poll();
        const buffer = try microphone.poll() orelse continue;
        recording[length..][0..buffer.len].* = buffer.*;
        length += buffer.len;
    }
    return recording[0..length];
}

fn play(console: *Console, samples: []const i16, gain: loudness.Gain) !void {
    const output = &speaker.output;
    const before = output.status();
    // Queue the beginning first, so that the output has samples once it is unmuted.
    const queued = output.write(samples);
    try speaker.start();
    const played = feed(console, samples[queued..]);
    const stopped = output.stop();
    const written = try played; // The first error is the cause.
    try stopped;
    // Without a terminal nobody takes the line, and the buttons must not wait for that.
    _ = console.offer("length={d} ms gain={d:.1}..{d:.1} underruns={d}", .{
        samples.len * 1000 / rate_hz, gain.low, gain.high, written.underruns -% before.underruns,
    });
}

/// Write `samples` and wait until they are heard. Return the status when the last
/// one was written: the queue is meant to run dry after that, which counts as
/// underruns too.
fn feed(console: *Console, samples: []const i16) !hal.pwm_audio.Status {
    const output = &speaker.output;
    const expires = common.deadline(@as(u64, samples.len) * std.time.us_per_s / rate_hz + 1_000_000);
    var rest = samples;
    while (rest.len != 0) {
        if (expires.is_reached_by(hal.time.get_time_since_boot())) return error.PlaybackStalled;
        console.poll();
        rest = rest[output.write(rest)..];
    }
    const written = output.status();
    output.flush(.from_ms(500)) catch |err| switch (err) {
        error.SamplesDropped => {}, // A late interrupt left a gap in the sound.
        else => return err,
    };
    return written;
}
