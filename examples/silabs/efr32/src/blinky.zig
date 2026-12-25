const mz = @import("microzig");

pub const panic = mz.panic;

pub const std_options = mz.std_options(.{});

comptime {
    mz.export_startup();
}

pub fn main() void {
    const led = mz.board.user_led;
    led.output(true);
    while (true) {
        mz.hal.time.sleep_ms(500);
        led.toggle();
    }
}
