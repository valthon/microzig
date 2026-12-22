//! Play a tune through the speaker, once a terminal has opened the port and again
//! for each key. The pin toggles at the frequency of the note. A square wave needs
//! no PWM carrier, which the amplifier would turn into a hiss.
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const common = @import("circuit_playground");
const Note = common.tones.Note;
const Console = @import("console.zig").Console;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

// Beethoven, Symphony No. 9, the theme of the "Ode to Joy", two octaves up.
const e = 1319;
const f = 1397;
const g = 1568;
const d = 1175;
const c = 1047;
const tune = [_]Note{
    .{ .hz = e, .ms = 300 }, .{ .hz = e, .ms = 300 }, .{ .hz = f, .ms = 300 }, .{ .hz = g, .ms = 300 },
    .{ .hz = g, .ms = 300 }, .{ .hz = f, .ms = 300 }, .{ .hz = e, .ms = 300 }, .{ .hz = d, .ms = 300 },
    .{ .hz = c, .ms = 300 }, .{ .hz = c, .ms = 300 }, .{ .hz = d, .ms = 300 }, .{ .hz = e, .ms = 300 },
    .{ .hz = d, .ms = 450 }, .{ .hz = c, .ms = 150 }, .{ .hz = c, .ms = 600 },
};
/// Silence at the end of each note, which separates equal ones.
const gap_ms = 10;

const pwm: hal.pwm.Pwm = .pwm0;
/// EasyDMA reads this.
var duty: [1]u16 align(4) = undefined;

pub fn main() void {
    // The pull-up on the enable pin has kept the amplifier on since reset. Set
    // the levels before the directions.
    board.speaker_enable.put(0);
    board.speaker_enable.set_direction(.out);
    board.speaker_audio.put(0);
    board.speaker_audio.set_direction(.out);
    var console = Console.init();
    run(&console) catch |err| console.fail("Speaker: {s}", .{@errorName(err)});
}

fn run(console: *Console) !noreturn {
    while (true) {
        console.poll();
        const opened = console.terminal_opened();
        const serial = console.serial() orelse continue;
        var input: [16]u8 = undefined;
        const key = serial.read(&input) != 0;
        if (!opened and !key) continue;
        try play(console);
        console.print("Press a key to play again.", .{}) catch |err| switch (err) {
            error.Disconnected => {}, // The next terminal gets a tune of its own.
        };
    }
}

fn play(console: *Console) !void {
    board.speaker_enable.put(1);
    defer board.speaker_enable.put(0);
    for (tune) |note| {
        try sound(console, note.hz, note.ms - gap_ms);
        wait(console, gap_ms);
    }
}

/// The pin is low before and after.
fn sound(console: *Console, hz: u32, ms: u32) !void {
    try pwm.init(.{
        .outputs = .{ .{ .pin = board.speaker_audio }, null, null, null },
        .prescaler = .DIV_16, // 1 MHz
        .countertop = @intCast(1_000_000 / hz),
    });
    try pwm.play_duty(&duty, 50, false);
    wait(console, ms);
    pwm.request_stop();
    // The PWM stops at the end of a period, about 1 ms at most.
    try pwm.wait_stopped(hal.drivers.clock_device(), .from_ms(10));
    pwm.deinit();
}

fn wait(console: *Console, ms: u32) void {
    const expires = common.deadline(@as(u64, ms) * 1000);
    while (!expires.is_reached_by(hal.time.get_time_since_boot())) console.poll();
}
