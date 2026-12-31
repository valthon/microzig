//! ESP32-C6 die temperature, C6 TRM v1.2 §39.3.3. init selects the
//! -10..80 °C range; measures die temperature, without eFuse correction.
//! Call init after HAL initialization, from task context. init can time out
//! on the analog-I2C bus; read_celsius requires successful initialization.
const shared = @import("shared-registers");
const microzig = @import("microzig");
const analog = @import("../analog/esp32_c6.zig");
const PCR = microzig.chip.peripherals.PCR;
const time = @import("../time.zig");
const ranges = @import("range.zig");
const ADC = microzig.chip.peripherals.APB_SARADC;

pub fn init() analog.Error!void {
    try power_up();
    settle();
}

/// The first configuration, without the settle wait that must follow it.
pub fn power_up() analog.Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (comptime @import("../lp_companion_config.zig").enabled)
        @import("../lp_companion_hp.zig").require_hp_owned_lp_access();
    // C6 TRM v1.2 §8.5 register 8.33 and §39.3.3: XTAL selection
    // moved to PCR; do not reset the ADC/temperature shared registers.
    shared.modify(&PCR.SARADC_CONF, .{ .SARADC_REG_CLK_EN = 1, .SARADC_REG_RST_EN = 0 });
    try configure_locked(true);
    @import("phy_power.zig").public = true;
}

pub inline fn configure_locked(comptime first_power_up: bool) analog.Error!void {
    shared.modify(&PCR.TSENS_CLK_CONF, .{ .TSENS_CLK_EN = 1, .TSENS_RST_EN = 0, .TSENS_CLK_SEL = 1 });
    if (first_power_up) {
        analog.enable();
        ADC.APB_TSENS_CTRL.modify(.{ .TSENS_PU = 0 });
        try set_range();
    }
    ADC.TSENS_CTRL2.modify(.{ .TSENS_XPD_WAIT = 2 });
    ADC.APB_TSENS_CTRL.modify(.{ .TSENS_CLK_DIV = 6, .TSENS_IN_INV = 0, .TSENS_PU = 1 });
    if (!first_power_up) try set_range();
}

inline fn set_range() analog.Error!void {
    // ESP-IDF v5.4 temperature_sensor_ll_set_range and
    // temperature_sensor_periph.c temperature_sensor_attributes.
    try analog.write_mask(6, 3, 0, @backingInt(ranges.Range.default));
}

/// C6 TRM v1.2 §39.3.3 asks for settling after XPD_WAIT. Allow 10 ms before
/// reading; there is no ready bit. XTAL avoids RC_FAST frequency drift.
pub const settle_us: u64 = 10_000;

pub inline fn settle() void {
    time.sleep_us(settle_us);
}

/// Continuous sensor output; call init first. Follows a range that the radio
/// library selected, and waits 300 µs if it changed since the last reading.
/// No eFuse temperature correction is applied.
pub fn read_celsius() f32 {
    return ranges.read(Sensor, &settled_range);
}

var settled_range: ranges.Range = .default;

const Sensor = struct {
    /// ESP-IDF v6.1.1 esp_hal_ana_conv/temperature_sensor_hal.c waits this long after a range change.
    pub const settle_us = 300;

    pub fn sample() ranges.Sample {
        // libphy changes the range under this mask, so both reads belong together.
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return .{ .dac = if (analog.read(6)) |value| @truncate(value) else |_| null, .raw = ADC.APB_TSENS_CTRL.read().TSENS_OUT };
    }

    pub const sleep_us = time.sleep_us;
};

/// For a caller that holds the range at its default itself.
pub fn read_default_range() f32 {
    return ranges.Range.default.celsius(ADC.APB_TSENS_CTRL.read().TSENS_OUT);
}
