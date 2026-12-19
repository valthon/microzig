const impl = if (@import("builtin").is_test) @import("temperature/esp32_c3.zig") else switch (@import("compatibility.zig").chip) {
    .esp32_s31 => @compileError("hal.temperature is not ported to ESP32-S31"),
    .esp32_p4 => @compileError("hal.temperature is not ported to ESP32-P4"),
    .esp32_h2 => @import("temperature/esp32_h2.zig"),
    .esp32_c3 => @import("temperature/esp32_c3.zig"),
    .esp32_c6 => @import("temperature/esp32_c6.zig"),
};

pub const h2 = if (!@import("builtin").is_test and @import("compatibility.zig").chip == .esp32_h2) impl else void;

pub const init = impl.init;
pub const read_celsius = impl.read_celsius;

test {
    _ = impl;
}
