const std = @import("std");
const microzig = @import("microzig");
const rsa_owner = &@import("../rsa/owner.zig").owner;
const peripherals = microzig.chip.peripherals;
const PCR = peripherals.PCR;
const PMU = peripherals.PMU;
const rom = microzig.hal.rom;
const clocks = microzig.hal.clocks;
const sleep_clock = @import("sleep_c6.zig");
const analog = @import("../pmu_analog_c6.zig");

// helpful links:
// - https://github.com/espressif/esp-idf/blob/master/components/esp_hw_support/port/esp32c6/rtc_clk.c
// - https://github.com/espressif/esp-idf/blob/master/components/hal/esp32c6/include/hal/clk_tree_ll.h

pub const xtal_clk_freq: u32 = 40_000_000;

/// Frequency of the SPLL. Unlike the esp32c3 it is not configurable, the pll always runs at
/// 480 MHz and the cpu frequency is derived from it with a divider.
pub const pll_clk_freq: u32 = 480_000_000;

/// The AHB clock, and with it the APB clock, is fixed to 40 MHz while the cpu runs off the pll.
pub const pll_apb_clk_freq: u32 = 40_000_000;

pub const CPU_ClockSource = union(enum) {
    pub const PllClock = struct {
        pub const CPU_Freq = enum {
            @"80mhz",
            @"120mhz",
            @"160mhz",

            /// Divider from the 480 MHz pll to this cpu frequency.
            fn divider(cpu_freq: CPU_Freq) u32 {
                return switch (cpu_freq) {
                    .@"80mhz" => 6,
                    .@"120mhz" => 4,
                    .@"160mhz" => 3,
                };
            }

            fn freq(cpu_freq: CPU_Freq) u32 {
                return pll_clk_freq / cpu_freq.divider();
            }
        };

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
            .pll_clk = .{ .cpu_freq = .@"80mhz" },
        } else if (cpu_clk_freq == 120_000_000) .{
            .pll_clk = .{ .cpu_freq = .@"120mhz" },
        } else if (cpu_clk_freq == 160_000_000) .{
            .pll_clk = .{ .cpu_freq = .@"160mhz" },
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
        const cpu_clk_freq: u32 = switch (cpu_clk_source) {
            .pll_clk => |pll_clk| pll_clk.cpu_freq.freq(),
            .xtal_clk => |div| blk: {
                // The ROM delay calibration stores an integer count of CPU ticks per microsecond.
                // ESP-IDF v6.1.1 rtc_clk_cpu_freq_mhz_to_config also takes whole MHz.
                if (div == 0 or xtal_clk_freq % (@as(u32, div) * 1_000_000) != 0)
                    return error.InvalidCpuClockFrequency;
                // C6 TRM v1.2 Table 8.2-2 lists power-of-two LS dividers.
                if (!std.math.isPowerOfTwo(div)) return error.InvalidCpuClockFrequency;
                break :blk xtal_clk_freq / div;
            },
        };

        const apb_clk_freq: u32 = switch (cpu_clk_source) {
            .pll_clk => pll_apb_clk_freq,
            .xtal_clk => cpu_clk_freq,
        };

        return .{
            .cpu_clk_source = cpu_clk_source,
            .cpu_clk_freq = cpu_clk_freq,
            .apb_clk_freq = apb_clk_freq,
        };
    }

    /// Applies this clock config. Panics while another task is in `hal.rsa`,
    /// and on a PLL calibration timeout, leaving CPU and AHB on undivided XTAL.
    pub fn apply(config: Config) void {
        const valid = init_from_cpu_clock_source(config.cpu_clk_source) catch |err| @panic(@errorName(err));
        if (config.cpu_clk_freq != valid.cpu_clk_freq or config.apb_clk_freq != valid.apb_clk_freq)
            @panic("Clock frequencies do not match the CPU clock source");

        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        // The clock of the RSA engine follows the source of the CPU clock.
        if (rsa_owner.is_owned()) @panic("ESP32-C6 clock change during an RSA operation");

        switch (config.cpu_clk_source) {
            .pll_clk => |pll_clk| {
                const needs_calibration = pll_uncalibrated;
                if (needs_calibration) sleep_clock.Saved.switch_to_undivided_xtal();
                bbpll_enable();
                if (needs_calibration) {
                    calibrate_bbpll_on_xtal() catch @panic("ESP32-C6 PLL calibration timeout");
                }
                switch_to_pll(pll_clk.cpu_freq);
            },
            .xtal_clk => |div| {
                switch_to_xtal(div);
            },
        }

        // C6 TRM v1.2 §8.2.4.1: APB follows AHB without automatic reduction.
        PCR.APB_FREQ_CONF.modify(.{ .APB_DIV_NUM = 0, .APB_DECREASE_DIV_NUM = 0 });
        rom_cpu_frequency_update(config.cpu_clk_freq);
    }
};

/// Application startup only, before starting LP firmware or configuring LP baud rates.
/// TRM v1.2 §8.2.4.2, Register 8.75; §12.4.2.3: HP-state PMU waits
/// need a live LP_FAST source when XTAL is powered down. Match IDF v6.0.2
/// esp_system/port/soc/esp32c6/clk.c:55–56 and v5.5.1 rtc_clk.c:90–95,127–130.
pub fn init_lp_fast() void {
    if (comptime @import("../lp_companion_config.zig").enabled)
        @import("../lp_companion_hp.zig").require_cold_setup();
    PMU.HP_SLEEP_LP_CK_POWER.modify(.{ .HP_SLEEP_XPD_FOSC_CLK = 1 });
    rom.functions.ets_delay_us(50);
    peripherals.LP_CLKRST.LP_CLK_CONF.modify(.{ .FAST_CLK_SEL = 0 });
    rom.functions.ets_delay_us(3);
}

fn switch_to_pll(cpu_freq: CPU_ClockSource.PllClock.CPU_Freq) void {
    const div = cpu_freq.divider();

    // C6 TRM v1.2 §8.2.4.1, Table 8.2-2: CPU must be an integer multiple of
    // AHB, and AHB must not exceed 40 MHz. Set AHB before changing the CPU:
    // all supported PLL CPU frequencies are multiples of 40 MHz. On XTAL
    // these HS dividers are inactive until the source switch.
    PCR.AHB_FREQ_CONF.modify(.{
        .AHB_HS_DIV_NUM = (12 / 3) - 1,
    });

    // High speed divider option: 1, 2, 4 (register value 0, 1, 3), applied on top of the fixed
    // divide by three from the pll to the high speed root clock. 120 MHz cannot be reached with a
    // divider and needs the dedicated force bit instead.
    PCR.CPU_FREQ_CONF.modify(.{
        .CPU_HS_DIV_NUM = @as(u8, @intCast((div / 3) - 1)),
        .CPU_HS_120M_FORCE = @intFromBool(div == 4),
    });

    PCR.SYSCLK_CONF.modify(.{
        .SOC_CLK_SEL = 1,
    });
}

fn switch_to_xtal(div: u10) void {
    const old_div = @as(u10, PCR.CPU_FREQ_CONF.read().CPU_LS_DIV_NUM) + 1;
    // C6 TRM v1.2 §8.2.4.1, Table 8.2-2: keep CPU/AHB integral at every
    // write. Increase CPU first when speeding up; decrease AHB first when
    // slowing down. The LS dividers are inactive on PLL, so both can be
    // prepared before switching the source, including PLL -> divided XTAL.
    // ESP-IDF components/esp_hw_support/port/esp32c6/rtc_clk.c,
    // rtc_clk_cpu_freq_to_xtal (7101770dc6db): AHB, CPU, then source. That
    // order also needs the CPU-first case for an active XTAL speed increase.
    if (div < old_div) {
        PCR.CPU_FREQ_CONF.modify(.{
            .CPU_LS_DIV_NUM = @as(u8, @intCast(div - 1)),
        });
    }

    // Low speed divider option: 1, 2, 4, 8, 16, 32 (register value is the divider minus one).
    PCR.AHB_FREQ_CONF.modify(.{
        .AHB_LS_DIV_NUM = @as(u8, @intCast(div - 1)),
    });

    if (div >= old_div) {
        PCR.CPU_FREQ_CONF.modify(.{
            .CPU_LS_DIV_NUM = @as(u8, @intCast(div - 1)),
        });
    }

    // Switch clock source
    PCR.SYSCLK_CONF.modify(.{
        .SOC_CLK_SEL = 0,
    });
}

fn rom_cpu_frequency_update(freq: u32) void {
    rom.functions.ets_update_cpu_frequency(freq / 1_000_000);
}

/// The bootloader hands off a calibrated BBPLL. The HAL sets this after a
/// power-down and keeps it set until calibration succeeds. Access this state
/// with HP interrupts masked.
pub var pll_uncalibrated: bool = false;

/// Call with interrupts masked, BBPLL powered and CPU/AHB on undivided XTAL.
pub fn calibrate_bbpll_on_xtal() analog.Error!void {
    std.debug.assert(pll_uncalibrated);
    std.debug.assert(PCR.SYSCLK_CONF.read().SOC_CLK_SEL == 0);
    std.debug.assert(PCR.CPU_FREQ_CONF.read().CPU_LS_DIV_NUM == 0);
    std.debug.assert(PCR.AHB_FREQ_CONF.read().AHB_LS_DIV_NUM == 0);
    try analog.calibrate_pll();
    pll_uncalibrated = false;
}

/// Powers up and ungates BBPLL.
fn bbpll_enable() void {
    PMU.IMM_HP_CK_POWER.write(.{
        .TIE_HIGH_XPD_BB_I2C = 1,
        .TIE_HIGH_XPD_BBPLL = 1,
        .TIE_HIGH_XPD_BBPLL_I2C = 1,
    });

    PMU.IMM_HP_CK_POWER.write(.{
        .TIE_HIGH_GLOBAL_BBPLL_ICG = 1,
    });
}
