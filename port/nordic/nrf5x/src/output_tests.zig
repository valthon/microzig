//! Host tests of the PWM audio, WS2812 and touch drivers. The root is here so that the drivers can
//! import hal.zig.
test {
    _ = @import("hal/pwm_audio_test.zig");
    _ = @import("hal/touch_test.zig");
    _ = @import("hal/ws2812_test.zig");
}
