//! ESP32-C3 die temperature, ESP32-C3 TRM v1.4 §34.3.3.
//! init selects the -10..80 °C range. This measures die, not ambient,
//! temperature. Call init after HAL initialization; do not use from an ISR.

comptime {
    @import("../compatibility.zig").require_esp32_c3("hal.temperature");
}

const microzig = @import("microzig");
const rom = @import("../rom.zig");
const system = @import("../system.zig");
const time = @import("../time.zig");
const ranges = @import("range.zig");
const ADC = microzig.chip.peripherals.APB_SARADC;

pub fn init() void {
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        // ADC and temperature share the register block. Release resets without
        // resetting it, so an initialized ADC1 remains usable.
        system.enable_clocks_and_release_reset(.{ .apb_saradc = true, .tsens = true });
        // ESP-IDF v5.3.1 regi2c_ctrl_ll_i2c_saradc_enable.
        microzig.chip.peripherals.I2C_ANA_MST.ANA_CONFIG.modify(.{ .SAR_FORCE_PD = 0 });
        microzig.chip.peripherals.I2C_ANA_MST.ANA_CONFIG2.modify(.{ .SAR_FORCE_PU = 1 });
        microzig.chip.peripherals.RTC_CNTL.ANA_CONF.modify(.{ .SAR_I2C_PU = 1 });
        ADC.APB_TSENS_CTRL.modify(.{ .TSENS_PU = 0 });
        // ESP-IDF v5.3.1 temperature_sensor_ll_set_range and
        // temperature_sensor_periph.c temperature_sensor_attributes:
        // DAC code 15 selects offset 0 (-10..80 °C). Analog field from
        // soc/esp32c3/include/soc/regi2c_saradc.h (Apache-2.0).
        rom.regi2c_write_mask(0x69, 0, 6, 3, 0, @backingInt(ranges.Range.default));
        ADC.TSENS_CTRL2.modify(.{ .TSENS_CLK_SEL = 1, .TSENS_XPD_WAIT = 2 });
        ADC.APB_TSENS_CTRL.modify(.{ .TSENS_CLK_DIV = 6, .TSENS_IN_INV = 0, .TSENS_PU = 1 });
        @import("phy_power.zig").public = true;
    }
    // TRM §34.3.3 asks for settling after XPD_WAIT. Allow 10 ms before
    // reading; there is no ready bit. XTAL avoids RC_FAST frequency drift.
    time.sleep_ms(10);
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
        return .{ .dac = @truncate(rom.regi2c_read_mask(0x69, 0, 6, 3, 0)), .raw = ADC.APB_TSENS_CTRL.read().TSENS_OUT };
    }

    pub const sleep_us = time.sleep_us;
};
