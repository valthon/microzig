//! ESP-IDF v6.1.1 soc/esp32h2/include/soc/{gpio_sig_map,gpio_pins}.h.
const matrix = @import("esp32_c6.zig");

pub const InputSignal = enum(u7) {
    u0rxd = 6,
    u0cts = 7,
    u0dsr = 8,
    u1rxd = 9,
    u1cts = 10,
    u1dsr = 11,
    _,

    pub fn set_input_invert(self: InputSignal, invert: bool) void {
        matrix.set_input_signal_invert(@backingInt(self), invert);
    }
};

pub const OutputSignal = enum(u8) {
    u0txd = 6,
    u0rts = 7,
    u0dtr = 8,
    u1txd = 9,
    u1rts = 10,
    u1dtr = 11,
    gpio = 128,
    _,
};
