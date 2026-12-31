// ABI for the pinned esp-wifi-sys H2 archives. The declarations below
// also match ESP-IDF v6.1.1 esp_phy/include/esp_phy_init.h and
// esp_coex/include/esp_coexist_internal.h.
pub extern fn get_phy_version_str() [*c]u8;
pub extern fn coex_version_get() [*c]const u8;

// ESP-IDF v6.1.1 esp_phy/include/esp_phy_init.h and esp_phy/include/esp_private/phy.h.
pub const PhyInitData = extern struct { params: [128]u8 };
pub const PhyCalibrationData = extern struct {
    version: [4]u8,
    mac: [6]u8,
    payload: [1894]u8,
};
pub const PhyCalibrationMode = enum(c_uint) {
    partial = 0,
    none = 1,
    full = 2,
};
// H2 cold init passes null data pointers and prints the resulting version
// (ESP-IDF v6.1.1 esp_phy/src/phy_init_esp32hxx.c, esp_phy_enable).
pub extern fn register_chipv7_phy(?*const PhyInitData, ?*PhyCalibrationData, PhyCalibrationMode) c_int;
pub extern fn phy_version_print() void;

// ESP-IDF v6.1.1 esp_coex/include/private/esp_coexist_adapter.h
// defines the common non-ESP32/non-C2 adapter layout used on both H2 and C6.
pub const CoexAdapter = @import("coex_abi.zig").Adapter;
pub extern fn esp_coex_adapter_register(*CoexAdapter) c_int;
pub extern fn coex_pre_init() c_int;
pub extern fn coex_init() c_int;

const std = @import("std");
const log = std.log.scoped(.esp_radio);

// The PHY and coexistence archives log through phy_printf and coexist_printf. The bundled
// libprintf (esp-wireless-drivers-3rdparty helper_project/main/printf/printf.c) defines both:
// they format into an 80-byte buffer, strip trailing whitespace and call __esp_radio_printf.
comptime {
    @import("phy_i2c.zig").export_symbols();
    @export(&@import("../temperature/phy_power.zig").phy_set_tsens_power, .{ .name = "phy_set_tsens_power" });
    @export(&blob_output, .{ .name = "__esp_radio_printf" });
    @export(&blob_puts, .{ .name = "puts", .linkage = .weak });
}

fn blob_output(tag: [*:0]const u8, message: [*:0]const u8) callconv(.c) void {
    log.debug("{s}: {s}", .{ tag, message });
}

fn blob_puts(message: [*:0]const u8) callconv(.c) c_int {
    log.debug("{s}", .{std.mem.span(message)});
    return 0;
}
