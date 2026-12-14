//! ESP-IDF v6.1.1 bootloader_random_esp32c6.c and bootloader_random_esp32h2.c.
//! The caller holds the interrupt guard and excludes ADC and RF users.
const std = @import("std");
const microzig = @import("microzig");
const analog = @import("esp32_c6.zig");
const writer = if (@import("builtin").is_test and @hasDecl(microzig, "sar_test")) microzig.sar_test else analog;
const is_h2 = @import("../compatibility.zig").chip == .esp32_h2;
const PCR = microzig.chip.peripherals.PCR;
const ADC = microzig.chip.peripherals.APB_SARADC;

const Field = enum {
    ent_sar,
    en_tout_sar1_bus,
    ent_rtc,
    sar1_encal_ref,
    sar2_encal_ref,
    dtest,
    sar1_initial_code_high,
    sar1_initial_code_low,
    sar2_initial_code_high,
    sar2_initial_code_low,

    fn write(comptime field: Field, value: u8) analog.FallibleWriteError!void {
        // ESP-IDF v6.1.1 components/soc/{esp32c6,esp32h2}/include/soc/regi2c_saradc.h.
        const reg, const msb, const lsb = switch (field) {
            .ent_sar => .{ 7, 3, 1 },
            .en_tout_sar1_bus => .{ 7, 5, 5 },
            .ent_rtc => .{ 7, 3, 3 },
            .sar1_encal_ref => .{ 7, 4, 4 },
            .sar2_encal_ref => .{ 7, 6, 6 },
            .dtest => .{ 7, 1, 0 }, // DTEST_RTC on C6
            .sar1_initial_code_high => .{ 1, 3, 0 },
            .sar1_initial_code_low => .{ 0, 7, 0 },
            .sar2_initial_code_high => .{ 4, 3, 0 },
            .sar2_initial_code_low => .{ 3, 7, 0 },
        };
        try writer.write_mask_fallible(reg, msb, lsb, value);
    }
};

const noise_fields: []const Field = if (is_h2)
    &.{ .ent_sar, .en_tout_sar1_bus, .dtest }
else
    &.{ .ent_rtc, .sar1_encal_ref, .sar2_encal_ref, .dtest };

// SAR2 is reserved on both chips but retains the RNG compatibility registers.
const calibration_fields = [_]Field{
    .sar1_initial_code_high, .sar1_initial_code_low,
    .sar2_initial_code_high, .sar2_initial_code_low,
};

/// The caller must run disable even when setup fails partway through.
pub fn enable() analog.FallibleWriteError!void {
    writer.enable();
    PCR.SARADC_CONF.modify(.{ .SARADC_RST_EN = 0, .SARADC_REG_CLK_EN = 1, .SARADC_REG_RST_EN = 0 });
    PCR.SARADC_CLKM_CONF.modify(.{
        .SARADC_CLKM_EN = 1,
        .SARADC_CLKM_SEL = 0, // XTAL
        .SARADC_CLKM_DIV_NUM = 0,
        .SARADC_CLKM_DIV_A = 0,
        .SARADC_CLKM_DIV_B = 0,
    });
    ADC.CTRL2.modify(.{ .SARADC_TIMER_EN = 0, .SARADC_MEAS_NUM_LIMIT = 0 });

    try Field.dtest.write(if (is_h2) 0 else 2);
    inline for (noise_fields[0 .. noise_fields.len - 1]) |field| try field.write(1);
    const calibration_code: u12 = 2150;
    const high: u8 = @truncate(calibration_code >> 8);
    const low: u8 = @truncate(calibration_code);
    inline for (calibration_fields, .{ high, low, high, low }) |field, value| try field.write(value);

    const reserved = (1 << 5) | (1 << 2) | 1; // ADC2, channel 1, 2.5 dB
    const pattern = ADC.SAR_PATT_TAB1.read().SARADC_SAR_PATT_TAB1 & 0xfff;
    if (is_h2) {
        // IDF programs both entries but runs only entry 0 (length is count minus one).
        const adc1_channel0_2_5db = 1;
        ADC.SAR_PATT_TAB1.modify_one("SARADC_SAR_PATT_TAB1", pattern | (adc1_channel0_2_5db << 18) | (reserved << 12));
        PCR.SAR_CLK_DIV.modify(.{ .SAR1_CLK_DIV_NUM = 15 });
        ADC.CTRL.modify(.{ .SARADC_SAR_CLK_GATED = 1, .SARADC_SAR_PATT_LEN = 0, .SARADC_START_FORCE = 0 });
    } else {
        ADC.SAR_PATT_TAB1.modify_one("SARADC_SAR_PATT_TAB1", pattern | (reserved << 18) | (reserved << 12));
        ADC.CTRL.modify(.{
            .SARADC_SAR_CLK_GATED = 1,
            .SARADC_SAR_CLK_DIV = 15,
            .SARADC_SAR_PATT_LEN = 1,
            .SARADC_START_FORCE = 0,
        });
    }
    ADC.CTRL2.modify(.{ .SARADC_TIMER_TARGET = 200, .SARADC_TIMER_EN = 1 });
}

pub const Cleanup = struct {
    failed: std.EnumSet(Field) = .{},
    drain_timed_out: bool = false,

    fn clear(cleanup: *Cleanup, comptime field: Field) void {
        // Every outcome except DrainTimeout confirms an idle bus.
        cleanup.drain_timed_out = false;
        field.write(0) catch |err| {
            cleanup.failed.insert(field);
            cleanup.drain_timed_out = err == error.DrainTimeout;
        };
    }

    pub fn needs_retry(cleanup: Cleanup) bool {
        if (cleanup.drain_timed_out) return true;
        inline for (noise_fields) |field| {
            if (cleanup.failed.contains(field)) return true;
        }
        return false;
    }

    pub fn panic_on_failure(cleanup: Cleanup) void {
        // Field order reports failed source clears ahead of failed calibration clears.
        inline for (std.enums.values(Field)) |field| {
            if (cleanup.failed.contains(field)) @panic("SAR entropy: failed to clear " ++ @tagName(field));
        }
    }
};

pub fn disable() Cleanup {
    ADC.CTRL2.modify_one("SARADC_TIMER_EN", 0);
    var cleanup: Cleanup = .{};
    inline for (noise_fields) |field| cleanup.clear(field);
    // IDF bootloader_random_disable resets both pattern tables and calibration codes.
    ADC.SAR_PATT_TAB1.modify_one("SARADC_SAR_PATT_TAB1", 0xffffff);
    ADC.SAR_PATT_TAB2.modify_one("SARADC_SAR_PATT_TAB2", 0xffffff);
    inline for (calibration_fields) |field| cleanup.clear(field);
    PCR.SARADC_CLKM_CONF.modify(.{ .SARADC_CLKM_DIV_NUM = 4, .SARADC_CLKM_DIV_B = 0, .SARADC_CLKM_DIV_A = 0, .SARADC_CLKM_SEL = 0 });
    return cleanup;
}
