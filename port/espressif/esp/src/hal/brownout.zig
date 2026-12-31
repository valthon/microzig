//! Brown-out detector: resets the chip when the supply voltage gets too low.
//!
//! The bootloader leaves the detector resetting the chip on a single low
//! sample (except on an ESP32-C3 before v0.2), at the voltage that the
//! detector starts with (about 2.7 V on the ESP32-C6, TRM v1.2). A short dip,
//! such as one caused by a radio transmission, is then enough. The HAL sets up
//! the detector as an ESP-IDF application does: ESP-IDF's default voltage, and
//! a reset only when the supply is still low after 1023 cycles of LP_FAST_CLK.
//! The radio and the flash are held off meanwhile.
//!
//! ESP-IDF v6.1.1 esp_hal_pmu/brownout_hal.c, esp_hal_pmu/<chip>/include/hal/
//! brownout_ll.h and esp_hw_support/power_supply/brownout.c.
const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{AnalogBusTimeout};

/// Approximate voltage that triggers the detector, with its register code.
/// ESP-IDF v6.1.1 esp_hw_support/power_supply/port/<chip>/Kconfig.power.
pub const Level = switch (chip) {
    .esp32_c3, .esp32_c6 => enum(u3) {
        @"2.51V" = 7,
        @"2.64V" = 6,
        @"2.76V" = 5,
        @"2.92V" = 4,
        @"3.10V" = 3,
        @"3.27V" = 2,

        pub const default: @This() = .@"2.51V";
    },
    .esp32_h2 => enum(u3) {
        @"2.57V" = 0,
        @"2.62V" = 1,
        @"2.67V" = 2,
        @"2.73V" = 3,
        @"2.78V" = 4,
        @"2.83V" = 5,
        @"2.88V" = 6,
        @"2.94V" = 7,

        pub const default: @This() = .@"2.57V";
    },
    .esp32_s31 => enum(u3) {
        @"2.40V" = 7,
        @"2.51V" = 6,
        @"2.65V" = 5,
        @"2.79V" = 4,
        @"2.95V" = 3,
        @"3.14V" = 2,

        pub const default: @This() = .@"2.40V";
    },
    // Chip revisions before v1.0 always use about 2.52 V.
    .esp32_p4 => enum(u3) {
        @"2.60V" = 7,
        @"2.52V" = 6,
        @"2.42V" = 5,

        pub const default: @This() = .@"2.60V";
    },
};

pub const Mode = union(enum) {
    /// Reset the chip when the supply stays below this voltage.
    reset_below: Level,
    /// No brown-out reset. The chip can misbehave or damage the flash
    /// contents when the supply gets too low.
    off,
    /// Leave the detector alone. That is the bootloader's setting after power-on,
    /// but an earlier image's can remain after other resets.
    unchanged,

    pub const default: Mode = .{ .reset_below = .default };
};

/// Set up the detector. On an error the detector keeps its previous setting.
/// The HAL calls this at startup with `HAL_Options.brownout`. Do not call it
/// while a radio is starting or stopping.
pub fn init(mode: Mode) Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return configure(Hardware, mode);
}

/// A bus that does not respond leaves the bootloader's setting, which protects
/// the chip as well. Startup continues; `active_level` tells the application.
pub fn init_at_startup() void {
    init(microzig.options.hal.brownout) catch {};
}

/// The voltage that resets the chip, or null if the HAL's setting is not in
/// force.
pub fn active_level() Error!?Level {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (Hardware.get(.direct_reset) != 0 or Hardware.get(.enable) == 0 or Hardware.get(.reset_enable) == 0) return null;
    const code = try Hardware.read_threshold();
    if (chip == .esp32_p4 and code == 0) return .@"2.52V";
    return std.enums.fromInt(Level, code);
}

const Field = enum {
    /// Reset on a single low sample, bypassing everything below.
    direct_reset,
    enable,
    /// Low time in LP_FAST_CLK cycles before the flash and the radio stop.
    trigger_wait,
    suspend_flash,
    stop_rf,
    clear_count,
    reset_enable,
    /// Low time in LP_FAST_CLK cycles before the reset.
    reset_wait,
    /// 1: system reset, 0: chip reset.
    reset_select,
};

fn configure(hw: anytype, mode: Mode) Error!void {
    switch (mode) {
        .unchanged => {},
        .off => {
            hw.take_direct_reset();
            hw.set(.direct_reset, 0);
            hw.set(.suspend_flash, 0);
            hw.set(.stop_rf, 0);
            hw.set(.reset_enable, 0);
            hw.set(.enable, 0);
        },
        .reset_below => |level| {
            // First, because it is the only step that can fail. The setting in
            // force stays complete until it succeeded.
            try hw.write_threshold(@backingInt(level));
            hw.take_direct_reset();
            hw.set(.direct_reset, 0);
            hw.set(.trigger_wait, 2);
            hw.set(.suspend_flash, 1);
            hw.set(.stop_rf, 1);
            hw.set(.clear_count, 1);
            hw.set(.clear_count, 0);
            hw.set(.reset_wait, 0x3ff);
            hw.set(.reset_select, 1);
            hw.set(.reset_enable, 1);
            hw.set(.enable, 1);
        },
    }
}

const chip: Chip = if (builtin.is_test) .esp32_c6 else @field(Chip, @tagName(@import("compatibility.zig").chip));
const Chip = enum { esp32_c3, esp32_c6, esp32_h2, esp32_s31, esp32_p4 };
const microzig = @import("microzig");
const p = microzig.chip.peripherals;

const Hardware = struct {
    /// The analog fault protection owns `direct_reset` until bit 1 is cleared.
    fn take_direct_reset() void {
        switch (chip) {
            .esp32_c3 => p.RTC_CNTL.FIB_SEL.modify(.{ .RTC_FIB_SEL = p.RTC_CNTL.FIB_SEL.read().RTC_FIB_SEL & ~@as(u3, 2) }),
            .esp32_c6, .esp32_h2 => p.LP_ANA.FIB_ENABLE.modify(.{ .ANA_FIB_ENA = p.LP_ANA.FIB_ENABLE.read().ANA_FIB_ENA & ~@as(u32, 2) }),
            .esp32_p4, .esp32_s31 => p.LP_ANA_PERI.LP_ANA_FIB_ENABLE.modify(.{ .LP_ANA_ANA_FIB_ENA = p.LP_ANA_PERI.LP_ANA_FIB_ENABLE.read().LP_ANA_ANA_FIB_ENA & ~@as(u32, 2) }),
        }
    }

    inline fn register(comptime field: Field) switch (chip) {
        .esp32_c3 => @TypeOf(&p.RTC_CNTL.BROWN_OUT),
        .esp32_c6, .esp32_h2 => if (field == .direct_reset) @TypeOf(&p.LP_ANA.BOD_MODE1_CNTL) else @TypeOf(&p.LP_ANA.BOD_MODE0_CNTL),
        .esp32_p4, .esp32_s31 => if (field == .direct_reset) @TypeOf(&p.LP_ANA_PERI.LP_ANA_BOD_MODE1_CNTL) else @TypeOf(&p.LP_ANA_PERI.LP_ANA_BOD_MODE0_CNTL),
    } {
        return switch (chip) {
            .esp32_c3 => &p.RTC_CNTL.BROWN_OUT,
            .esp32_c6, .esp32_h2 => if (field == .direct_reset) &p.LP_ANA.BOD_MODE1_CNTL else &p.LP_ANA.BOD_MODE0_CNTL,
            .esp32_p4, .esp32_s31 => if (field == .direct_reset) &p.LP_ANA_PERI.LP_ANA_BOD_MODE1_CNTL else &p.LP_ANA_PERI.LP_ANA_BOD_MODE0_CNTL,
        };
    }

    fn name(comptime field: Field) []const u8 {
        if (chip == .esp32_c3) return switch (field) {
            .direct_reset => "ANA_RST_EN",
            .enable => "ENA",
            .trigger_wait => "INT_WAIT",
            .suspend_flash => "CLOSE_FLASH_ENA",
            .stop_rf => "PD_RF_ENA",
            .clear_count => "CNT_CLR",
            .reset_enable => "RST_ENA",
            .reset_wait => "RST_WAIT",
            .reset_select => "RST_SEL",
        };
        const prefix = if (chip == .esp32_p4 or chip == .esp32_s31) "LP_ANA_" else "";
        return prefix ++ switch (field) {
            .direct_reset => "BOD_MODE1_RESET_ENA",
            .enable => "BOD_MODE0_INTR_ENA",
            .trigger_wait => "BOD_MODE0_INTR_WAIT",
            .suspend_flash => "BOD_MODE0_CLOSE_FLASH_ENA",
            .stop_rf => "BOD_MODE0_PD_RF_ENA",
            .clear_count => "BOD_MODE0_CNT_CLR",
            .reset_enable => "BOD_MODE0_RESET_ENA",
            .reset_wait => "BOD_MODE0_RESET_WAIT",
            .reset_select => "BOD_MODE0_RESET_SEL",
        };
    }

    inline fn set(comptime field: Field, value: u10) void {
        register(field).modify_one(comptime name(field), @intCast(value));
    }

    inline fn get(comptime field: Field) u10 {
        return @field(register(field).read(), name(field));
    }

    fn write_threshold(code: u3) Error!void {
        switch (chip) {
            .esp32_c3 => @import("rom.zig").regi2c_write_mask(0x61, 0, 5, 2, 0, code),
            .esp32_c6 => {
                const analog = @import("pmu_analog_c6.zig");
                const bus = analog.Bus.begin();
                defer bus.end();
                analog.write_mask(0x61, 5, 0x07, code) catch return error.AnalogBusTimeout;
            },
            .esp32_h2 => @import("pmu_analog_h2.zig").write_brownout_threshold(code) catch return error.AnalogBusTimeout,
            .esp32_p4 => {
                const analog = @import("pmu_analog_p4.zig");
                const effective = if (@import("efuse_p4.zig").revision().major == 0) 0 else code;
                const bus = analog.Bus.begin();
                defer bus.end();
                analog.write_mask(.bias, 9, 0xfc, @as(u8, effective) << 5 | @as(u8, effective) << 2) catch return error.AnalogBusTimeout;
            },
            .esp32_s31 => @import("regi2c_s31.zig").update(.ulp, 5, 0x07, code) catch return error.AnalogBusTimeout,
        }
    }

    fn read_threshold() Error!u3 {
        return @truncate(switch (chip) {
            .esp32_c3 => @import("rom.zig").regi2c_read_mask(0x61, 0, 5, 2, 0),
            .esp32_c6 => code: {
                const analog = @import("pmu_analog_c6.zig");
                const bus = analog.Bus.begin();
                defer bus.end();
                break :code analog.read_byte(0x61, 5) catch return error.AnalogBusTimeout;
            },
            .esp32_h2 => @import("pmu_analog_h2.zig").read_brownout_threshold() catch return error.AnalogBusTimeout,
            .esp32_p4 => code: {
                const analog = @import("pmu_analog_p4.zig");
                const bus = analog.Bus.begin();
                defer bus.end();
                break :code (analog.read(.bias, 9) catch return error.AnalogBusTimeout) >> 2;
            },
            .esp32_s31 => @import("regi2c_s31.zig").read(.ulp, 5) catch return error.AnalogBusTimeout,
        });
    }
};

/// A chip as the bootloader leaves it.
const TestChip = struct {
    bus_works: bool = true,
    threshold: u3 = 0,
    protection_owns_direct_reset: bool = true,
    fields: std.EnumArray(Field, u10) = .initDefault(0, .{ .direct_reset = 1, .trigger_wait = 1, .reset_wait = 0x3ff }),
    count_cleared: bool = false,

    fn take_direct_reset(self: *TestChip) void {
        self.protection_owns_direct_reset = false;
    }

    fn set(self: *TestChip, comptime field: Field, value: u10) void {
        if (field == .direct_reset and self.protection_owns_direct_reset) return;
        if (field == .clear_count and value == 1) self.count_cleared = true;
        self.fields.set(field, value);
    }

    fn write_threshold(self: *TestChip, code: u3) Error!void {
        if (!self.bus_works) return error.AnalogBusTimeout;
        self.threshold = code;
    }
};

test "the default waits for a lasting dip below the lowest voltage" {
    var hw: TestChip = .{};
    try configure(&hw, .default);
    try std.testing.expectEqual(7, hw.threshold);
    try std.testing.expect(hw.count_cleared);
    try std.testing.expectEqual(@TypeOf(hw.fields).init(.{
        .direct_reset = 0,
        .enable = 1,
        .trigger_wait = 2,
        .suspend_flash = 1,
        .stop_rf = 1,
        .clear_count = 0,
        .reset_enable = 1,
        .reset_wait = 0x3ff,
        .reset_select = 1,
    }), hw.fields);
}

test "a failed bus transfer leaves the bootloader's setting in force" {
    var hw: TestChip = .{ .bus_works = false };
    try std.testing.expectError(error.AnalogBusTimeout, configure(&hw, .default));
    try std.testing.expectEqual(TestChip{ .bus_works = false }, hw);
}

test "off removes every action, and unchanged touches nothing" {
    var hw: TestChip = .{};
    try configure(&hw, .unchanged);
    try std.testing.expectEqual(TestChip{}, hw);

    try configure(&hw, .default);
    try configure(&hw, .off);
    for ([_]Field{ .direct_reset, .suspend_flash, .stop_rf, .reset_enable, .enable }) |field|
        try std.testing.expectEqual(0, hw.fields.get(field));
}
