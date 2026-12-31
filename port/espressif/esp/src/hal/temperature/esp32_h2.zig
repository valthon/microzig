//! ESP32-H2 die temperature, without eFuse correction. init selects the -10..80 °C range.
//! Call init from task context after HAL initialization.
const shared = @import("shared-registers");
const microzig = @import("microzig");
const p = microzig.chip.peripherals;
const adc = p.APB_SARADC;
const analog = @import("../analog/esp32_c6.zig");
const rom = @import("../rom.zig");
const time = @import("../time.zig");
const ranges = @import("range.zig");

pub fn init() analog.Error!void {
    try init_range(.default);
}

pub const Range = ranges.Range;

/// Initialize a conversion range. read_celsius() follows it.
pub fn init_range(range: Range) analog.Error!void {
    // A restored DAC also needs time to settle before the next reading.
    errdefer rom.delay_us(range_settle_us);
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try power_up_range(range);
    }
    rom.delay_us(settle_us);
}

/// ESP-IDF v6.1.1 esp_hal_ana_conv/temperature_sensor_hal.c waits at least
/// 300 us after changing the DAC range. Allow additional startup time.
pub const settle_us = 10_000;

/// Measured on a board, the output needs about 1.1 ms to follow a range change. The 300 µs that
/// ESP-IDF waits are too short.
const range_settle_us = 2_000;

/// The first configuration, without the settle wait that must follow it.
pub fn power_up() analog.Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try power_up_range(.default);
}

/// Reprogram a powered sensor after the PHY used it. The digital side keeps
/// running, so the reset of `power_up` is not repeated.
pub inline fn configure_locked(comptime first_power_up: bool) analog.Error!void {
    if (first_power_up) return power_up_range(.default);
    shared.modify(&p.PCR.SARADC_CONF, .{ .SARADC_REG_CLK_EN = 1, .SARADC_REG_RST_EN = 0 });
    p.PCR.TSENS_CLK_CONF.modify(.{ .TSENS_CLK_EN = 1, .TSENS_RST_EN = 0, .TSENS_CLK_SEL = 1 });
    adc.APB_TSENS_CTRL.modify(.{ .TSENS_CLK_DIV = 6, .TSENS_IN_INV = 0, .TSENS_PU = 1 });
    adc.APB_TSENS_SAMPLE.modify(.{ .TSENS_SAMPLE_EN = 1 });
    try write_range(.default);
}

/// ESP-IDF v6.1.1 soc/esp32h2/include/soc/regi2c_saradc.h: TSENS DAC is the
/// low nibble of SAR analog register 6.
inline fn write_range(range: Range) analog.Error!void {
    try analog.write_mask(6, 3, 0, @backingInt(range));
}

/// Caller holds the interrupt mask.
inline fn power_up_range(range: Range) analog.Error!void {
    analog.enable();
    // Verify the change before touching the running digital configuration.
    // The shared master restores the old DAC setting on a recoverable error.
    try write_range(range);

    // ESP-IDF v6.1.1 temperature_sensor_ll.h selects XTAL at 1.
    // sar_tsens_ctrl.c sequences the temperature reset independently
    // of the shared SARADC register reset.
    shared.modify(&p.PCR.SARADC_CONF, .{ .SARADC_REG_CLK_EN = 1, .SARADC_REG_RST_EN = 0 });
    p.PCR.TSENS_CLK_CONF.modify(.{ .TSENS_CLK_EN = 1, .TSENS_RST_EN = 1, .TSENS_CLK_SEL = 1 });
    p.PCR.TSENS_CLK_CONF.modify(.{ .TSENS_RST_EN = 0 });
    adc.APB_TSENS_CTRL.modify(.{ .TSENS_CLK_DIV = 6, .TSENS_IN_INV = 0, .TSENS_PU = 1 });
    // esp_driver_tsens/src/temperature_sensor.c enables hardware sampling.
    adc.APB_TSENS_SAMPLE.modify(.{ .TSENS_SAMPLE_EN = 1 });
    @import("phy_power.zig").public = true;
}

/// Continuous sensor output; call init first. Follows a range that the radio
/// library selected, and waits 2 ms if it changed since the last reading.
/// No eFuse temperature correction is applied.
pub fn read_celsius() f32 {
    return ranges.read(Sensor, &settled_range);
}

var settled_range: ranges.Range = .default;

const Sensor = struct {
    pub const settle_us = range_settle_us;

    pub fn sample() ranges.Sample {
        // libphy changes the range under this mask, so both reads belong together.
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return .{ .dac = if (analog.read(6)) |value| @truncate(value) else |_| null, .raw = adc.APB_TSENS_CTRL.read().TSENS_OUT };
    }

    pub const sleep_us = time.sleep_us;
};

/// For a caller that holds the range at its default itself.
pub fn read_default_range() f32 {
    return ranges.Range.default.celsius(adc.APB_TSENS_CTRL.read().TSENS_OUT);
}
