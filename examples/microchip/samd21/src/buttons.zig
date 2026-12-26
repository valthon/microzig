//! Shows the Circuit Playground Express buttons and slide switch on the red LED.
//!
//! | Held | LED |
//! | --- | --- |
//! | nothing | off |
//! | A | on |
//! | B | blinks fast |
//! | A and B | blinks slowly |
//!
//! With the slide switch at "+", on and off are swapped.
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;
const DebouncedButton = microzig.drivers.input.DebouncedButton;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
comptime {
    _ = microzig.export_startup();
}

pub fn main() !void {
    var led_io: hal.drivers.Digital_IO = .{ .pin = board.red_led };
    var a_io: hal.drivers.Digital_IO = .{ .pin = board.button_a };
    var b_io: hal.drivers.Digital_IO = .{ .pin = board.button_b };
    var slide_io: hal.drivers.Digital_IO = .{ .pin = board.slide_switch };

    const led = led_io.digital_io();
    try led.write(.low);
    try led.set_direction(.output);

    // The driver biases each pin away from its active state: down for the buttons, up for the switch.
    var button_a: DebouncedButton(.{ .active_state = .high }) = try .init(a_io.digital_io());
    var button_b: DebouncedButton(.{ .active_state = .high }) = try .init(b_io.digital_io());
    var slide_minus: DebouncedButton(.{ .active_state = .low }) = try .init(slide_io.digital_io());

    var polls: u32 = 0;
    while (true) : (polls +%= 1) {
        _ = try button_a.poll();
        _ = try button_b.poll();
        _ = try slide_minus.poll();

        const half_period: u32 = if (button_a.is_pressed()) 512 else 64;
        const lit = if (button_b.is_pressed()) polls & half_period != 0 else button_a.is_pressed();
        try led.write(if (lit == slide_minus.is_pressed()) .high else .low);
        hal.time.sleep_ms(1);
    }
}
