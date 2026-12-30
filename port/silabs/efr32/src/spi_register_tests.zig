pub const port = @import("hal.zig");

test {
    _ = @import("hal/spi_trace.zig");
    // The same model of the registers does for one register of a timer.
    _ = @import("hal/timer_servo_test.zig");
}
