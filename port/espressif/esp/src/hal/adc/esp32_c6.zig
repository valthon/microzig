//! C6 ADC1 oneshot conversions, TRM v1.2 §39.2. Owns the controller;
//! do not combine with continuous/radio ADC use. Configure pads separately;
//! read preserves the output driver for same-pad loopback.
//! H2 reuses this sequence and register layout per ESP-IDF v6.1.1
//! esp_hal_ana_conv/esp32h2/include/hal/adc_ll.h and adc_oneshot_hal.c.
//! Initialization and reads report analog-bus/conversion timeouts to the caller.
//! Interrupts are masked for one conversion at a time, also during self-calibration.
const shared = @import("shared-registers");
const microzig = @import("microzig");
const efuse = @import("../efuse.zig");
const is_h2 = @import("../compatibility.zig").chip == .esp32_h2;
const calibration_impl = if (is_h2) @import("calibration_h2.zig") else @import("calibration_c6.zig");
const rom = @import("../rom.zig");
const host_test = @import("builtin").is_test and @hasDecl(microzig, "adc_test");
const analog = if (host_test) microzig.adc_test.analog else @import("../analog/esp32_c6.zig");
const PCR = microzig.chip.peripherals.PCR;
const time = if (host_test) microzig.adc_test.time else @import("../time.zig");
const ADC = microzig.chip.peripherals.APB_SARADC;
/// The LP companion owns some pads, and the LP domain while it is not awake.
const lp_companion = if (host_test) microzig.adc_test.lp_companion else struct {
    const enabled = !is_h2 and @import("../lp_companion_config.zig").enabled;

    /// The caller masks interrupts until the access ends.
    fn require_access(pin: u5) void {
        const companion = @import("../lp_companion_hp.zig");
        companion.require_hp_owned_lp_access();
        companion.require_pad_access(pin);
    }
};
/// Busy: another task is in `Adc1.init`.
pub const Error = analog.Error || error{ CalibrationFailed, Busy };

/// One `Adc1.init` at a time: self-calibration connects the converter to internal ground.
var initializing = false;
/// The result of self-calibration. Later calls use it, so that an `Adc1` which already exists
/// never reads internal ground. ESP-IDF keeps it too (adc_share_hw_ctrl.c, s_adc_cali_param).
var self_calibrated: ?[4]u12 = null;

/// C6 TRM v1.2 §39.2.3.1, table 39.2-1; datasheet v1.6 table 2-9.
// ESP-IDF v6.1.1 soc/esp32h2/include/soc/adc_channel.h.
pub const Channel = if (is_h2) enum(u3) { gpio1, gpio2, gpio3, gpio4, gpio5 } else enum(u3) { gpio0, gpio1, gpio2, gpio3, gpio4, gpio5, gpio6 };
pub const Attenuation = enum(u2) { db0, db2_5, db6, db12 };
/// C6 TRM v1.2 §39.2.2: 12-bit resolution.
pub const BitWidth = enum(u5) { bits12 = 12 };
pub const Config = struct {
    attenuation: Attenuation = .db0,
    bit_width: BitWidth = .bits12,
};
pub const Sample = struct {
    raw: u12,
    /// Null means raw/uncalibrated. Values near saturation are not accurate
    /// voltage measurements; see the datasheet ADC characteristics.
    millivolts: ?i32,
};

pub const Adc1 = struct {
    /// Null for unprogrammed eFuses; internal-ground calibration still supplies offsets.
    calibration: ?calibration_impl.Calibration,
    /// Effective per-attenuation hardware codes, from eFuse or internal-ground
    /// self-calibration when the eFuse version is unavailable.
    offset_codes: [4]u12,

    pub fn init() Error!Adc1 {
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (initializing) return error.Busy;
            initializing = true;
            configure_controller();
        }
        defer {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            initializing = false;
        }
        try configure_analog();
        rom.delay_us(100);
        const calibration = read_calibration();
        const offset_codes = if (calibration) |cal| cal.init_codes else self_calibrated orelse try calibrate_offsets();
        if (calibration == null) self_calibrated = offset_codes;
        return .{ .calibration = calibration, .offset_codes = offset_codes };
    }

    pub fn read(self: *const Adc1, channel: Channel, config: Config) analog.Error!Sample {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (comptime lp_companion.enabled) lp_companion.require_access(@backingInt(channel));
        const atten = @backingInt(config.attenuation);
        _ = config.bit_width; // Sole hardware width: 12 bits.
        const raw = try sample(@backingInt(channel), atten, self.offset_codes[atten]);
        return .{
            .raw = raw,
            .millivolts = if (self.calibration) |cal| cal.millivolts(raw, @backingInt(channel), atten) else null,
        };
    }
};

/// The caller masks interrupts.
fn configure_controller() void {
    // Restore MODEM_APB before the FE register writes below. PCR SARADC
    // clocks alone cannot make the modem/analog register bank accessible.
    analog.enable();
    if (!is_h2) enable_c6_front_end();
    // C6 TRM v1.2 §8.5.1, registers 8.31–8.32: separate register
    // clock/reset and functional clock. Match IDF's oneshot dividers:
    // XTAL / (15 + 1) = 2.5 MHz, then SAR divider 1.
    // §39.2.3's >=15 guidance differs from adc_ll.h's SAR default;
    // use the chip-specific IDF oneshot setup rather than combining them.
    // system.init also asserts the separate function reset (captured
    // SARADC_CONF=0x6). Release it as well as the APB register reset.
    // Do not pulse either reset: temperature shares the register block.
    shared.modify(&PCR.SARADC_CONF, .{ .SARADC_RST_EN = 0, .SARADC_REG_CLK_EN = 1, .SARADC_REG_RST_EN = 0 });
    // H2 defaults: PLL96 / (19 + 1/5), SAR divisor 1. ESP-IDF v6.1.1
    // esp_hal_ana_conv/esp32h2/include/hal/adc_ll.h and
    // soc/esp32h2/include/soc/clk_tree_defs.h (ADC_DIGI_CLK_SRC_DEFAULT).
    PCR.SARADC_CLKM_CONF.modify(.{
        .SARADC_CLKM_EN = 1,
        .SARADC_CLKM_SEL = if (is_h2) 1 else 0,
        .SARADC_CLKM_DIV_NUM = if (is_h2) 18 else 15,
        .SARADC_CLKM_DIV_A = if (is_h2) 1 else 0,
        .SARADC_CLKM_DIV_B = if (is_h2) 5 else 1,
    });
    // ESP-IDF v6.1.1 esp_hal_ana_conv/esp32h2/include/hal/adc_ll.h,
    // adc_ll_digi_set_clk_div: H2 divides SAR1 in PCR.
    if (is_h2) PCR.SAR_CLK_DIV.modify(.{ .SAR1_CLK_DIV_NUM = 1 });
    // Use digital-controller power ownership, not PWDET/radio ownership.
    // adc_ll_set_power_manage: force=3 is SW on; 0 is FSM, 2 SW off.
    // sar_ctrl_ll_force_power_ctrl_from_pwdet(false) selects this path.
    var ctrl = ADC.CTRL.read();
    ctrl.SARADC_SAR_CLK_GATED = 1;
    if (!is_h2) ctrl.SARADC_SAR_CLK_DIV = 1;
    ctrl.SARADC_XPD_SAR_FORCE = 3;
    ctrl.SARADC2_PWDET_DRV = 0;
    ctrl.SARADC_START_FORCE = 0;
    ctrl.SARADC_START = 0;
    ADC.CTRL.write(ctrl);
    ADC.CTRL2.modify(.{ .SARADC_TIMER_EN = 0, .SARADC_MEAS_NUM_LIMIT = 0, .SARADC_SAR1_INV = 0 });
    // IDF adc_ll_digi_set_fsm_time defaults: reset=8, start=5, standby=100.
    ADC.FSM_WAIT.modify(.{ .SARADC_RSTB_WAIT = 8, .SARADC_XPD_WAIT = 5, .SARADC_STANDBY_WAIT = 100 });
    ADC.FILTER_CTRL0.modify(.{ .APB_SARADC_FILTER_CHANNEL0 = 15, .APB_SARADC_FILTER_CHANNEL1 = 15 });
    ADC.ONETIME_SAMPLE.modify(.{ .SARADC1_ONETIME_SAMPLE = 0, .SARADC2_ONETIME_SAMPLE = 0, .SARADC_ONETIME_START = 0 });
}

/// Each of these writes masks interrupts itself.
fn configure_analog() analog.Error!void {
    // ESP-IDF v6.1.1 H2 adc_ll.h and regi2c_saradc.h use the same
    // SAMPLE_CYCLE and SAR1_DREF as C6.
    // ESP-IDF v5.4 adc_ll_set_sample_cycle/calibration_init/finish,
    // soc/esp32c6/include/soc/regi2c_saradc.h (Apache-2.0).
    try analog.write_mask(2, 2, 0, 2); // SAMPLE_CYCLE
    try analog.write_mask(2, 6, 4, 1); // SAR1_DREF
    try set_internal_ground(false);
    if (is_h2) {
        // ESP-IDF v6.1.1 esp_hal_ana_conv/esp32h2/include/hal/adc_ll.h
        // adc_ll_regi2c_adc_deinit and soc/esp32h2/include/soc/regi2c_saradc.h.
        try analog.write_mask(7, 1, 0, 0); // DTEST
        try analog.write_mask(7, 3, 1, 0); // ENT_SAR
        try analog.write_mask(7, 5, 5, 0); // EN_TOUT_SAR1_BUS
    } else {
        // adc_ll_regi2c_adc_deinit: leave the bootloader RNG's internal
        // test/reference path and sample the pad. Preserve TSENS bit 2.
        try analog.write_mask(7, 1, 0, 0); // DTEST_RTC
        try analog.write_mask(7, 3, 3, 0); // ENT_RTC
        try analog.write_mask(7, 4, 4, 0); // SAR1_ENCAL_REF
        try analog.write_mask(7, 6, 6, 0); // SAR2_ENCAL_REF (RNG compatibility)
    }
}

fn enable_c6_front_end() void {
    // ESP-IDF sar_periph_ctrl.c and esp32c6/modem_clock_hal.c. Open the FE
    // domain for the current PMU state and preserve the maps for other states.
    const modem = microzig.chip.peripherals.MODEM_SYSCON;
    const pmu_code = microzig.chip.peripherals.PMU.CLK_STATE0.read().ICG_MODEM_CODE_STATE;
    shared.modify(&modem.CLK_CONF_POWER_ST, .{
        .CLK_FE_ST_MAP = modem.CLK_CONF_POWER_ST.read().CLK_FE_ST_MAP | (@as(u4, 1) << pmu_code),
    });
    shared.modify(&modem.CLK_CONF1, .{ .CLK_FE_APB_EN = 1, .CLK_FE_80M_EN = 1 });
}

fn set_internal_ground(enabled: bool) analog.Error!void {
    // ESP-IDF v6.1.1 soc/esp32h2/include/soc/regi2c_saradc.h, SAR1_ENCAL_GND.
    if (is_h2) {
        try analog.write_mask(8, 1, 1, @intFromBool(enabled));
    } else {
        try analog.write_mask(7, 5, 5, @intFromBool(enabled));
    }
}

fn set_offset(code: u12) analog.Error!void {
    try analog.write_mask(1, 3, 0, @intCast(code >> 8));
    try analog.write_mask(0, 7, 0, @truncate(code));
}

// C6 TRM v1.2 §§39.2.3.2–39.2.3.3 describes attenuation and oneshot
// conversion, but does not specify the internal offset calibration protocol.
// Follow ESP-IDF v5.4 components/hal/adc_hal_common.c,
// adc_hal_self_calibration, and hal/esp32c6/include/hal/adc_ll.h:
// disconnect pads (channel 15), connect internal ground, find the first
// zero-output initial code ten times, discard extremes, round the mean.
fn calibrate_offsets() Error![4]u12 {
    try set_internal_ground(true);
    const codes = calibrate_ground() catch |err| {
        // Cleanup failures are propagated too: never leave an apparently
        // usable ADC sampling internal ground instead of the selected pad.
        try set_internal_ground(false);
        return err;
    };
    try set_internal_ground(false);
    return codes;
}

fn calibrate_ground() Error![4]u12 {
    var codes: [4]u12 = undefined;
    for (&codes, 0..) |*code, atten| {
        var sum: u32 = 0;
        var minimum: u12 = 4095;
        var maximum: u12 = 0;
        for (0..10) |_| {
            var low: u13 = 0;
            var high: u13 = 4096;
            while (high - low > 1) {
                const middle: u12 = @intCast((high + low) / 2);
                if (try sample(15, @intCast(atten), middle) == 0) {
                    high = middle;
                } else {
                    low = middle;
                }
            }
            if (high == 4096) return error.CalibrationFailed;
            const result: u12 = @intCast(high);
            sum += result;
            minimum = @min(minimum, result);
            maximum = @max(maximum, result);
        }
        code.* = @intCast((sum - minimum - maximum + 4) / 8);
    }
    return codes;
}

/// One conversion, with interrupts masked. The offset code and the channel are shared by all
/// users of the converter.
fn sample(channel: u4, atten: u2, offset_code: u12) analog.Error!u12 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    defer {
        ADC.ONETIME_SAMPLE.modify(.{ .SARADC_ONETIME_START = 0, .SARADC1_ONETIME_SAMPLE = 0 });
        ADC.INT_CLR.write(.{ .APB_SARADC1_DONE_INT_CLR = 1 });
    }
    try set_offset(offset_code);
    return convert(channel, atten);
}

fn convert(channel: u4, atten: u2) analog.Error!u12 {
    ADC.ONETIME_SAMPLE.modify(.{
        .SARADC_ONETIME_START = 0,
        .SARADC1_ONETIME_SAMPLE = 1,
        .SARADC2_ONETIME_SAMPLE = 0,
        .SARADC_ONETIME_CHANNEL = channel,
        .SARADC_ONETIME_ATTEN = atten,
    });
    // W1C: clear only ADC1's completion, never read/modify/write INT_CLR.
    ADC.INT_CLR.write(.{ .APB_SARADC1_DONE_INT_CLR = 1 });
    // C6 TRM v1.2 §39.2.3.3 gives the enable/channel/atten/start
    // sequence. The additional channel-selection settling requirement
    // comes from local ESP-IDF components/esp_hal_ana_conv/esp32c6/
    // include/hal/adc_ll.h, adc_oneshot_ll_enable: wait 50 us after
    // enabling oneshot. Cleanup disables it, so every read must settle.
    if (!is_h2) rom.delay_us(50);
    ADC.ONETIME_SAMPLE.modify(.{ .SARADC_ONETIME_START = 1 });
    // adc_oneshot_hal.c adc_hal_onetime_start drives BOTH edges before
    // waiting for done. At 2.5 MHz, IDF rounds the >=3-cycle delay to 3 us.
    rom.delay_us(3);
    ADC.ONETIME_SAMPLE.modify(.{ .SARADC_ONETIME_START = 0 });
    rom.delay_us(3);
    if (is_h2) {
        // H2's bounded ADC poll does not depend on a SYSTIMER snapshot.
        for (0..100_000) |_| {
            if (ADC.INT_RAW.read().APB_SARADC1_DONE_INT_RAW == 0) continue;
            // H2 requires five SAR clocks after DONE before reading the result.
            // ESP-IDF v6.1.1 esp_hal_ana_conv/adc_oneshot_hal.c and H2 adc_ll.h.
            rom.delay_us(5);
            return @truncate(ADC.SAR1DATA_STATUS.read().APB_SARADC1_DATA);
        }
        return error.Timeout;
    }
    const deadline = microzig.drivers.time.make_timeout_us(time.get_time_since_boot(), 1000);
    while (ADC.INT_RAW.read().APB_SARADC1_DONE_INT_RAW == 0) {
        if (deadline.is_reached_by(time.get_time_since_boot())) return error.Timeout;
    }
    return @truncate(ADC.SAR1DATA_STATUS.read().APB_SARADC1_DATA);
}

// Read the same block words that espefuse read_regs reports. The shared
// decoder owns field extraction and the full (major * 100 + minor) version.
// C6 TRM v1.2 §§6.4–6.5, registers 6.18–6.31; SVD offsets agree.
fn read_calibration() ?calibration_impl.Calibration {
    if (is_h2) return calibration_impl.read();
    var block1: [6]u32 = undefined;
    var block2: [8]u32 = undefined;
    inline for (0..6) |i| {
        block1[i] = efuse.read(.{ .block = 1, .bit_offset = 32 * i, .bit_length = 32 });
    }
    inline for (0..8) |i| {
        block2[i] = efuse.read(.{ .block = 2, .bit_offset = 32 * i, .bit_length = 32 });
    }
    return calibration_impl.decode_blocks(block1, block2);
}
