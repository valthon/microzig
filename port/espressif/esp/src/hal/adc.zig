const impl = if (@import("builtin").is_test) @import("adc/esp32_c3.zig") else switch (@import("compatibility.zig").chip) {
    .esp32_c3 => @import("adc/esp32_c3.zig"),
    .esp32_c6, .esp32_h2 => @import("adc/esp32_c6.zig"),
    .esp32_s31 => @compileError("hal.adc is not ported to ESP32-S31"),
    .esp32_p4 => @compileError("hal.adc is not ported to ESP32-P4"),
};

pub const Channel = impl.Channel;
pub const Attenuation = impl.Attenuation;
pub const BitWidth = impl.BitWidth;
pub const Config = impl.Config;
pub const Sample = impl.Sample;
pub const Adc1 = if (@hasDecl(@import("root"), "microzig_options") and @hasDecl(@import("root"), "rng_sar_entropy") and @import("root").rng_sar_entropy) @import("adc/entropy_guard.zig").Adc1 else impl.Adc1;
pub const Error = if (@hasDecl(@import("root"), "microzig_options") and @hasDecl(@import("root"), "rng_sar_entropy") and @import("root").rng_sar_entropy) @import("adc/entropy_guard.zig").Error else if (@hasDecl(impl, "Error")) impl.Error else error{Timeout};

test {
    _ = impl;
    _ = @import("adc/calibration_c6.zig");
    _ = @import("adc/calibration_h2.zig");
}
