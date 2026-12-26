//! Plays a tune on the speaker of the Circuit Playground Express, and again whenever button A is pressed.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .DMAC = .{ .c = hal.dmac.interrupt } },
};
comptime {
    _ = microzig.export_startup();
}

const rate_hz = 16_000;
var speaker_enable: hal.drivers.Digital_IO = .{ .pin = board.speaker_enable };
const Output = hal.dac_audio.Output(.{
    .rate_hz = rate_hz,
    .amplifier = .{ .enable = speaker_enable.digital_io() },
});

const eighth = rate_hz / 5;
const quarter = 2 * eighth;

const Note = struct {
    /// What `phase` advances by in a sample. A period is 2^32.
    step: u32,
    samples: u32,

    /// `key` counts the semitones, and 69 is 440 Hz.
    fn init(key: comptime_int, samples: u32) Note {
        const hz = 440.0 * @exp2((key - 69.0) / 12.0);
        return .{ .step = @trunc(hz * (1 << 32) / @as(comptime_float, rate_hz)), .samples = samples };
    }
};

const e = 76;
const f = 77;
const g = 79;
const d = 74;
const c = 72;

/// The theme of the last movement of Beethoven's ninth symphony.
const tune = [_]Note{
    .init(e, quarter),          .init(e, quarter), .init(f, quarter),     .init(g, quarter),
    .init(g, quarter),          .init(f, quarter), .init(e, quarter),     .init(d, quarter),
    .init(c, quarter),          .init(c, quarter), .init(d, quarter),     .init(e, quarter),
    .init(d, quarter + eighth), .init(c, eighth),  .init(c, 2 * quarter),
};

/// Half of full scale is loud enough for a small speaker.
const loudest = std.math.maxInt(i16) / 2;

/// A triangle wave that gets softer to the end, as a plucked string does.
fn sample_of(note: Note, i: u32) i16 {
    // A quarter of a period back, so that a note starts at zero and goes up, without a click.
    const phase: i32 = @bitCast(note.step *% i -% (1 << 30));
    // 2^14 at phase 0, and -2^14 half a period from it.
    const triangle = (1 << 14) - @as(i32, @intCast(@abs(phase) >> 16));
    const volume: i32 = @intCast(loudest * (note.samples - i) / note.samples);
    return @intCast(triangle * volume >> 14);
}

fn play(note: Note) error{BusError}!void {
    var block: [64]i16 = undefined;
    var i: u32 = 0;
    while (i < note.samples) {
        const count = @min(block.len, note.samples - i);
        for (block[0..count], i..) |*sample, place| sample.* = sample_of(note, place);
        i += count;
        var rest: []const i16 = block[0..count];
        // The output takes more as it plays.
        while (rest.len != 0) {
            rest = rest[Output.write(rest)..];
            // Then it takes nothing more.
            if (Output.status().phase == .faulted) return error.BusError;
        }
    }
}

pub fn main() !void {
    board.button_a.set_direction(.in);
    board.button_a.set_input_enable(true);
    try board.button_a.set_pull(.down);
    try Output.init();
    while (true) {
        try Output.start();
        for (tune) |note| try play(note);
        try Output.flush(1_000_000);
        try Output.stop();
        while (board.button_a.read() == 0) {}
    }
}
