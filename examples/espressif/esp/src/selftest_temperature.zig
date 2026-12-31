const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const p = microzig.chip.peripherals;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log, .log_level = .info });

comptime {
    _ = microzig.export_startup();
}

fn measure(celsius: *f32, normal: *u8, stimulated: *u8) !bool {
    try hal.temperature.init();
    celsius.* = hal.temperature.read_celsius();
    const ctrl = &p.APB_SARADC.APB_TSENS_CTRL;
    normal.* = ctrl.read().TSENS_OUT;
    if (celsius.* < -10 or celsius.* > 80) return false;

    // A one-step change to the analog DAC range shifts the conversion by
    // 27.88 °C or roughly 64 counts. See ESP-IDF v6.1.1
    // temperature_sensor_periph.c and temperature_sensor_ll.h.
    const warm = celsius.* >= 20;
    try hal.temperature.h2.init_range(if (warm) .warm else .cool);
    stimulated.* = ctrl.read().TSENS_OUT;
    const followed = hal.temperature.read_celsius();
    try hal.temperature.init();
    const restored: i16 = ctrl.read().TSENS_OUT;
    const original: i16 = normal.*;
    const shifted: i16 = stimulated.*;
    const delta = if (warm) original - shifted else shifted - original;
    const expected_c = 0.4386 * @as(f32, @floatFromInt(original)) - 20.52;
    return delta >= 56 and delta <= 72 and @abs(restored - original) <= 3 and @abs(celsius.* - expected_c) <= 0.45 and
        @abs(followed - celsius.*) <= 4;
}

pub fn main() void {
    var celsius: f32 = 0;
    var normal: u8 = 0;
    var stimulated: u8 = 0;
    const ok = measure(&celsius, &normal, &stimulated) catch |err| failed: {
        std.log.err("temperature init failed: {s}", .{@errorName(err)});
        break :failed false;
    };
    while (true) {
        std.log.info("SELFTEST temperature conversion: {s} celsius={d} raw={d} stimulated={d}", .{ if (ok) "PASS" else "FAIL", celsius, normal, stimulated });
        std.log.info("SELFTEST temperature DONE pass={d} fail={d}", .{ @intFromBool(ok), @intFromBool(!ok) });
        hal.time.sleep_ms(1000);
    }
}
