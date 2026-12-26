//! Button A sends an infrared command, the next one with each press. Eight NeoPixels show the bits of the last
//! command that was received: from a remote control for the NEC protocol, or the board's own, since the receiver
//! sees the LED beside it. The other two show how near an object is. At the start nothing may be near.
//!
//! The light for the distance would spoil a frame from elsewhere, so it waits until none arrives. A frame that
//! starts during that light is lost.
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;
const nec = microzig.drivers.ir.nec;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{
        .DMAC = .{ .c = hal.dmac.interrupt },
        .TC3 = .{ .c = Receiver.interrupt },
    },
};
comptime {
    _ = microzig.export_startup();
}

const Transmitter = hal.infrared.Transmitter(.{ .pin = board.ir_tx });
const Receiver = hal.infrared.Receiver(.{ .pin = board.ir_rx });
const Pixels = hal.ws2812.Ws2812(.{ .sercom = 5, .data = board.neopixels, .led_count = 10 });

const address = 0x04;
/// Full brightness is 255.
const brightness = 24;

pub fn main() !void {
    try board.button_a.set_pull(.down);
    board.button_a.set_input_enable(true);
    try Pixels.init();
    try hal.adc.init();
    try Transmitter.init();
    try Receiver.init();

    const direct = try read_reflection();
    var next_command: u8 = 1;
    var shown: u8 = 0;
    var level: u8 = 0;
    var was_pressed = false;
    while (true) {
        const pressed = board.button_a.read() == 1;
        if (pressed and !was_pressed) {
            try send(next_command);
            next_command +%= 1;
        }
        was_pressed = pressed;
        if (Receiver.poll()) |frame| shown = frame.command;

        var colors: [10]hal.ws2812.Color = @splat(.{ .r = 0, .g = 0, .b = 0 });
        for (colors[0..8], 0..) |*color, bit| {
            if (shown >> @intCast(bit) & 1 != 0) color.b = brightness;
        }
        if (is_quiet()) {
            // An object close to the board gives about 600 more.
            level = @intCast(@min((try read_reflection() -| direct) * brightness / 600, brightness));
        }
        for (colors[8..]) |*color| color.r = level;
        try Pixels.write(&colors);
        hal.time.sleep_ms(20);
    }
}

fn send(command: u8) !void {
    var units: [nec.max_units]bool = undefined;
    try Transmitter.send(units[0..nec.encode(.{ .address = address, .command = command }, &units)]);
    try Transmitter.wait(150_000);
}

/// Whether the receiver sees nothing for longer than any gap in a frame, of which the longest is 4.5 ms.
fn is_quiet() bool {
    for (0..60) |_| {
        // Low while the carrier arrives.
        if (board.ir_rx.read() == 0) return false;
        hal.time.sleep_us(100);
    }
    return true;
}

/// How much of the LED's light arrives, directly and from an object. The sensor answers to pulsed light, not to
/// steady light.
fn read_reflection() !u32 {
    const input: hal.adc.Input = .from_pin(board.ir_proximity);
    const dark = (try hal.adc.read(input)).count;
    // 2.25 ms of carrier, too short for a header.
    try Transmitter.send(&@as([4]bool, @splat(true)));
    // The carrier starts within 0.6 ms, and the sensor takes some of the rest to follow.
    hal.time.sleep_us(1_300);
    var sum: u32 = 0;
    // Over some periods of the carrier.
    const readings = 4;
    for (0..readings) |_| sum += (try hal.adc.read(input)).count -| dark;
    try Transmitter.wait(5_000);
    return sum / readings;
}
