const microzig = @import("microzig");
const hal = microzig.hal;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
comptime {
    _ = microzig.export_startup();
}

// PA17 is the red LED of the Circuit Playground Express. On a bare chip, connect an
// active-high LED to it through a resistor.
pub fn main() void {
    const led = hal.gpio.Pin{ .port = .a, .number = 17 };
    led.set_function(null);
    led.put(0);
    led.set_direction(.out);
    while (true) {
        led.toggle();
        hal.time.sleep_ms(250);
    }
}
