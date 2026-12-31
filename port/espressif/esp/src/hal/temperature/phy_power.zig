//! Sensor power in an image whose radio library also uses the sensor. The library powers it down when
//! it closes the radio, which must not end the readings of an application. ESP-IDF v6.1.1 counts the
//! users instead (esp_phy/src/phy_override.c `phy_set_tsens_power`). An image with 802.15.4 beside
//! another radio has `esp32_c6_coex.zig` for this.
const microzig = @import("microzig");
const ADC = microzig.chip.peripherals.APB_SARADC;

/// Set for good by `hal.temperature.init`, which has no counterpart.
pub var public: bool = false;

/// Replaces the library's weak definition, which writes `enabled` alone.
pub fn phy_set_tsens_power(enabled: bool) callconv(.c) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    ADC.APB_TSENS_CTRL.modify(.{ .TSENS_PU = @intFromBool(public or enabled) });
}
