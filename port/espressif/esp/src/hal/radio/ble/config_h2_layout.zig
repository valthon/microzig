//! Verify the controller config against the pinned C header on RV32.
const std = @import("std");
const Config = @import("config_h2.zig").Config;
const HeaderConfig = @import("esp-bt-h2").esp_bt_controller_config_t;

comptime {
    if (@sizeOf(Config) != @sizeOf(HeaderConfig) or @alignOf(Config) != @alignOf(HeaderConfig))
        @compileError("ESP32-H2 controller config size or alignment differs from esp_bt.h");
    const fields = @typeInfo(Config).@"struct";
    const header_fields = @typeInfo(HeaderConfig).@"struct";
    if (fields.field_names.len != header_fields.field_names.len) @compileError("ESP32-H2 controller config field count differs from esp_bt.h");
    for (fields.field_names, header_fields.field_names, fields.field_types, header_fields.field_types) |field, header, Field, Header| {
        if (!std.mem.eql(u8, field, header) or
            Field != Header or
            @offsetOf(Config, field) != @offsetOf(HeaderConfig, field))
            @compileError("ESP32-H2 controller config field differs from esp_bt.h: " ++ field);
    }
}
