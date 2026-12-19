//! FTM calibration globals. The ESP-IDF v6.1 Wi-Fi libraries reference these `uint32_t` variables,
//! which ESP-IDF defines in esp_wifi/src/ftm_load_calibration.c from the values in
//! esp_private/ftm_calibration_data.h. The libraries reference them even though this port does
//! not advertise FTM in `wifi_init_config_t.feature_caps`.
const compatibility = @import("../compatibility.zig");

const Entry = struct { name: []const u8, esp32_c3: u32, esp32_c6: u32 };

/// esp_private/ftm_calibration_data.h (ESP-IDF v6.1), ESP32-C3 and ESP32-C6 sections.
const entries = [_]Entry{
    .{ .name = "est_PHY_INIT_FTM_COMP_20_20U_MHZ", .esp32_c3 = 451, .esp32_c6 = 704 },
    .{ .name = "est_PHY_INIT_FTM_COMP_20_20U_MHZ_DIS", .esp32_c3 = 448, .esp32_c6 = 711 },
    .{ .name = "est_PHY_INIT_FTM_COMP_20_20D_MHZ", .esp32_c3 = 454, .esp32_c6 = 707 },
    .{ .name = "est_PHY_INIT_FTM_COMP_20_20D_MHZ_DIS", .esp32_c3 = 455, .esp32_c6 = 717 },
    .{ .name = "est_PHY_RESP_FTM_COMP_20_20U_MHZ", .esp32_c3 = 439, .esp32_c6 = 714 },
    .{ .name = "est_PHY_RESP_FTM_COMP_20_20U_MHZ_DIS", .esp32_c3 = 441, .esp32_c6 = 706 },
    .{ .name = "est_PHY_RESP_FTM_COMP_20_20D_MHZ", .esp32_c3 = 431, .esp32_c6 = 712 },
    .{ .name = "est_PHY_RESP_FTM_COMP_20_20D_MHZ_DIS", .esp32_c3 = 433, .esp32_c6 = 702 },
    .{ .name = "est_PHY_INIT_FTM_COMP_20_40U_MHZ", .esp32_c3 = 260, .esp32_c6 = 601 },
    .{ .name = "est_PHY_INIT_FTM_COMP_20_40U_MHZ_DIS", .esp32_c3 = 267, .esp32_c6 = 610 },
    .{ .name = "est_PHY_INIT_FTM_COMP_20_40D_MHZ", .esp32_c3 = 268, .esp32_c6 = 605 },
    .{ .name = "est_PHY_INIT_FTM_COMP_20_40D_MHZ_DIS", .esp32_c3 = 270, .esp32_c6 = 616 },
    .{ .name = "est_PHY_RESP_FTM_COMP_20_40U_MHZ", .esp32_c3 = 252, .esp32_c6 = 609 },
    .{ .name = "est_PHY_RESP_FTM_COMP_20_40U_MHZ_DIS", .esp32_c3 = 259, .esp32_c6 = 614 },
    .{ .name = "est_PHY_RESP_FTM_COMP_20_40D_MHZ", .esp32_c3 = 247, .esp32_c6 = 608 },
    .{ .name = "est_PHY_RESP_FTM_COMP_20_40D_MHZ_DIS", .esp32_c3 = 250, .esp32_c6 = 611 },
    .{ .name = "est_PHY_INIT_FTM_COMP_40_40U_MHZ", .esp32_c3 = 443, .esp32_c6 = 786 },
    .{ .name = "est_PHY_INIT_FTM_COMP_40_40U_MHZ_DIS", .esp32_c3 = 439, .esp32_c6 = 786 },
    .{ .name = "est_PHY_INIT_FTM_COMP_40_40D_MHZ", .esp32_c3 = 440, .esp32_c6 = 791 },
    .{ .name = "est_PHY_INIT_FTM_COMP_40_40D_MHZ_DIS", .esp32_c3 = 440, .esp32_c6 = 794 },
    .{ .name = "est_PHY_RESP_FTM_COMP_40_40U_MHZ", .esp32_c3 = 82, .esp32_c6 = 436 },
    .{ .name = "est_PHY_RESP_FTM_COMP_40_40U_MHZ_DIS", .esp32_c3 = 86, .esp32_c6 = 436 },
    .{ .name = "est_PHY_RESP_FTM_COMP_40_40D_MHZ", .esp32_c3 = 80, .esp32_c6 = 436 },
    .{ .name = "est_PHY_RESP_FTM_COMP_40_40D_MHZ_DIS", .esp32_c3 = 81, .esp32_c6 = 433 },
};

pub fn export_symbols() void {
    inline for (entries) |entry| {
        const Global = struct {
            var value: u32 = switch (compatibility.chip) {
                .esp32_s31 => @compileError("hal.radio is not ported to ESP32-S31"),
                .esp32_p4 => @compileError("hal.radio is not ported to ESP32-P4"),
                .esp32_c3 => entry.esp32_c3,
                .esp32_c6 => entry.esp32_c6,
                .esp32_h2 => @compileError("the ESP32-H2 has no Wi-Fi"),
            };
        };
        @export(&Global.value, .{ .name = entry.name });
    }
}
