const std = @import("std");
const microzig = @import("microzig");
const rsa_owner = &@import("../rsa/owner.zig").owner;
const peripherals = microzig.chip.peripherals;
const SYSTEM = peripherals.SYSTEM;
const RTC_CNTL = peripherals.RTC_CNTL;
const rom = microzig.hal.rom;
const clocks = microzig.hal.clocks;

// helpful links:
// - https://github.com/espressif/esp-idf/blob/master/components/esp_hw_support/port/esp32c3/rtc_clk.c
// - https://github.com/esp-rs/esp-hal/blob/main/esp-hal/src/clock/mod.rs

pub const xtal_clk_freq: u32 = 40_000_000;

pub const CPU_ClockSource = union(enum) {
    pub const PllClock = struct {
        pub const PllFreq = enum {
            @"320mhz",
            @"480mhz",
        };

        pub const CPU_Freq = enum {
            @"80mhz",
            @"160mhz",
        };

        pll_freq: PllFreq,
        cpu_freq: CPU_Freq,
    };

    pll_clk: PllClock,
    xtal_clk: u10,
    // TODO: add support for rc_fast_clk source
};

pub const Config = struct {
    /// Default clock config.
    pub const default: Config = .init_comptime(80_000_000);

    cpu_clk_source: CPU_ClockSource,

    cpu_clk_freq: u32,
    apb_clk_freq: u32,

    /// Initializes a clock config for an exact whole-MHz CPU frequency.
    pub fn init(cpu_clk_freq: u32) clocks.Error!Config {
        const cpu_clk_source: CPU_ClockSource = if (cpu_clk_freq <= xtal_clk_freq) blk: {
            if (cpu_clk_freq == 0 or cpu_clk_freq % 1_000_000 != 0 or xtal_clk_freq % cpu_clk_freq != 0)
                return error.InvalidCpuClockFrequency;
            break :blk .{ .xtal_clk = @intCast(xtal_clk_freq / cpu_clk_freq) };
        } else if (cpu_clk_freq == 80_000_000) .{
            .pll_clk = .{
                .pll_freq = .@"480mhz",
                .cpu_freq = .@"80mhz",
            },
        } else if (cpu_clk_freq == 160_000_000) .{
            .pll_clk = .{
                .pll_freq = .@"480mhz",
                .cpu_freq = .@"160mhz",
            },
        } else {
            return error.InvalidCpuClockFrequency;
        };

        return init_from_cpu_clock_source(cpu_clk_source);
    }

    /// Initializes a clock config for this cpu frequency at comptime. Triggers a compilation error
    /// if the frequency is invalid.
    pub fn init_comptime(comptime cpu_clk_freq: u32) Config {
        return init(cpu_clk_freq) catch {
            @compileError(std.fmt.comptimePrint("Invalid cpu clock frequency: {}", .{cpu_clk_freq}));
        };
    }

    /// Initializes a clock config from a source and validates its divider.
    pub fn init_from_cpu_clock_source(cpu_clk_source: CPU_ClockSource) clocks.Error!Config {
        // ESP32-C3 TRM v1.4, Table 6.2-2: both PLL frequencies support 80/160 MHz.
        const cpu_clk_freq: u32 = switch (cpu_clk_source) {
            .pll_clk => |pll_clk| switch (pll_clk.cpu_freq) {
                .@"80mhz" => 80_000_000,
                .@"160mhz" => 160_000_000,
            },
            .xtal_clk => |div| blk: {
                // The ROM delay calibration stores an integer count of CPU ticks per microsecond.
                // ESP-IDF v6.1.1 rtc_clk_cpu_freq_mhz_to_config also takes whole MHz.
                if (div == 0 or xtal_clk_freq % (@as(u32, div) * 1_000_000) != 0)
                    return error.InvalidCpuClockFrequency;
                break :blk xtal_clk_freq / div;
            },
        };

        const apb_clk_freq: u32 = switch (cpu_clk_source) {
            .pll_clk => 80_000_000,
            .xtal_clk => cpu_clk_freq,
        };

        return .{
            .cpu_clk_source = cpu_clk_source,
            .cpu_clk_freq = cpu_clk_freq,
            .apb_clk_freq = apb_clk_freq,
        };
    }

    /// Applies this clock config. Panics while another task is in `hal.rsa`.
    pub fn apply(config: Config) void {
        const valid = init_from_cpu_clock_source(config.cpu_clk_source) catch |err| @panic(@errorName(err));
        if (config.cpu_clk_freq != valid.cpu_clk_freq or config.apb_clk_freq != valid.apb_clk_freq)
            @panic("Clock frequencies do not match the CPU clock source");

        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        // The clock of the RSA engine follows the source of the CPU clock.
        if (rsa_owner.is_owned()) @panic("ESP32-C3 clock change during an RSA operation");

        switch (config.cpu_clk_source) {
            .pll_clk => |pll_clk| {
                bbpll_enable();
                bbpll_configure(pll_clk.pll_freq);
                switch_to_pll(pll_clk.cpu_freq);
            },
            .xtal_clk => |div| {
                switch_to_xtal(div);
            },
        }

        apb_freq_update(config.apb_clk_freq);
        rom_cpu_frequency_update(config.cpu_clk_freq);
    }
};

fn switch_to_pll(pll_freq: CPU_ClockSource.PllClock.CPU_Freq) void {
    SYSTEM.SYSCLK_CONF.modify(.{
        .PRE_DIV_CNT = 0,
        .SOC_CLK_SEL = 1,
    });

    SYSTEM.CPU_PER_CONF.modify(.{
        .CPUPERIOD_SEL = @as(u1, switch (pll_freq) {
            .@"80mhz" => 0,
            .@"160mhz" => 1,
        }),
    });
}

fn switch_to_xtal(div: u10) void {
    // Set divider from XTAL to APB clock. Need to set divider to 1 (reg. value 0) first.
    SYSTEM.SYSCLK_CONF.modify(.{
        .PRE_DIV_CNT = 0,
    });
    SYSTEM.SYSCLK_CONF.modify(.{
        .PRE_DIV_CNT = div - 1,
    });

    // Switch clock source
    SYSTEM.SYSCLK_CONF.modify(.{
        .SOC_CLK_SEL = 0,
    });
}

fn apb_freq_update(freq: u32) void {
    const value = ((freq >> 12) & @as(u32, std.math.maxInt(u16))) |
        (((freq >> 12) & @as(u32, std.math.maxInt(u16))) << 16);
    RTC_CNTL.STORE5.write_raw(value);
}

fn rom_cpu_frequency_update(freq: u32) void {
    rom.functions.ets_update_cpu_frequency(freq / 1_000_000);
}

fn bbpll_enable() void {
    RTC_CNTL.OPTIONS0.modify(.{
        .BB_I2C_FORCE_PD = 0,
        .BBPLL_FORCE_PD = 0,
        .BBPLL_I2C_FORCE_PD = 0,
    });
}

fn bbpll_configure(pll_freq: CPU_ClockSource.PllClock.PllFreq) void {
    SYSTEM.CPU_PER_CONF.modify(.{
        .PLL_FREQ_SEL = @as(u1, switch (pll_freq) {
            .@"320mhz" => 0,
            .@"480mhz" => 1,
        }),
    });

    I2C_ANA_MST.ANA_CONF0.modify(.{
        .BBPLL_STOP_FORCE_HIGH = 0,
        .BBPLL_STOP_FORCE_LOW = 1,
    });

    const i2c_bbpll_oc_dchgp_lsb: u32 = 4;
    const i2c_bbpll_oc_dlref_sel_lsb: u32 = 6;
    const i2c_bbpll_oc_dhref_sel_lsb: u32 = 4;

    var div_ref: u8 = undefined;
    var div7_0: u8 = undefined;
    var dr1: u8 = undefined;
    var dr3: u8 = undefined;
    var dchgp: u8 = undefined;
    var dcur: u8 = undefined;
    var dbias: u8 = undefined;

    // specific to 40mhz xtal freq
    switch (pll_freq) {
        .@"320mhz" => {
            div_ref = 0;
            div7_0 = 4;
            dr1 = 0;
            dr3 = 0;
            dchgp = 5;
            dcur = 3;
            dbias = 2;

            rom.regi2c_write(0x66, 0, 4, 0x69); // I2C_BBPLL_REG4
        },
        .@"480mhz" => {
            div_ref = 0;
            div7_0 = 8;
            dr1 = 0;
            dr3 = 0;
            dchgp = 5;
            dcur = 3;
            dbias = 2;

            rom.regi2c_write(0x66, 0, 4, 0x6b); // I2C_BBPLL_REG4
        },
    }

    const i2c_bbpll_lref: u8 = (dchgp << i2c_bbpll_oc_dchgp_lsb) | div_ref;
    const i2c_bbpll_dcur: u8 =
        (2 << i2c_bbpll_oc_dlref_sel_lsb) | (1 << i2c_bbpll_oc_dhref_sel_lsb) | dcur;

    rom.regi2c_write(0x66, 0, 2, i2c_bbpll_lref); // I2C_BBPLL_OC_REF
    rom.regi2c_write(0x66, 0, 3, div7_0); // I2C_BBPLL_OC_DIV_REG

    rom.regi2c_write_mask(0x66, 0, 5, 2, 0, dr1); // I2C_BBPLL_OC_DR1
    rom.regi2c_write_mask(0x66, 0, 5, 6, 4, dr3); // I2C_BBPLL_OC_DR3

    rom.regi2c_write(0x66, 0, 6, i2c_bbpll_dcur); // I2C_BBPLL_REG6

    rom.regi2c_write_mask(0x66, 0, 9, 1, 0, dbias); // I2C_BBPLL_OC_VCO_DBIAS

    rom.regi2c_write_mask(0x66, 0, 6, 5, 4, 2); // I2C_BBPLL_OC_DHREF_SEL
    rom.regi2c_write_mask(0x66, 0, 6, 7, 6, 1); // I2C_BBPLL_OC_DLREF_SEL
}

const I2C_ANA_MST_TYPE = extern struct {
    ANA_CONF0: microzig.mmio.Mmio(packed struct {
        reserved0: u2,
        BBPLL_STOP_FORCE_HIGH: u1,
        BBPLL_STOP_FORCE_LOW: u1,
        padding: u28,
    }),
};

const I2C_ANA_MST: *volatile I2C_ANA_MST_TYPE = @ptrFromInt(0x6000E040);
