const std = @import("std");
const microzig = @import("microzig");
const PCR = microzig.chip.peripherals.PCR;
const clocks = @import("../clocks.zig");
const rom = @import("../rom.zig");
const ecc_owner = @import("../ecc/owner.zig");
const rsa_owner = &@import("../rsa/owner.zig").owner;

pub const Error = clocks.Error;
pub const sleep = clocks.sleep;
pub const calibrate_lp = @import("sleep_h2.zig").calibrate;

// ESP32-H2 TRM v1.2 §7.2.4.1, Tables 7.2-1 and 7.2-2.
pub const xtal_clk_freq: u32 = 32_000_000;
pub const pll_clk_freq: u32 = 96_000_000;
const flash_pll_clk_freq: u32 = 64_000_000;

// Written by Config.apply with interrupts masked. RNG readers use this to
// detect clock transitions even if the same APB rate has been restored.
var bus_generation: u32 = 0;

pub fn bus_clock_generation() u32 {
    return @atomicLoad(u32, &bus_generation, .monotonic);
}

pub const ValidationError = clocks.Error || error{ InvalidAhbClockFrequency, InvalidApbClockFrequency };

pub const Dividers = struct {
    cpu: u8,
    ahb: u8,
    apb: u8,

    fn frequencies(div: Dividers, source: CPU_ClockSource) ValidationError!Frequencies {
        try validate_cpu_ahb(source, div.cpu, div.ahb);
        try validate_apb(div.apb);
        const root = source_frequency(source);
        const ahb = root / (@as(u32, div.ahb) + 1);
        return .{
            .cpu_clk_freq = root / (@as(u32, div.cpu) + 1),
            .ahb_clk_freq = ahb,
            .apb_clk_freq = ahb / (@as(u32, div.apb) + 1),
        };
    }

    fn validate_cpu_ahb(source: CPU_ClockSource, cpu: u8, ahb: u8) ValidationError!void {
        const cpu_div = @as(u32, cpu) + 1;
        const ahb_div = @as(u32, ahb) + 1;
        const default_ahb_div = default_ahb_divider(source, cpu_div) orelse return error.InvalidCpuClockFrequency;
        const valid_ahb = switch (source) {
            // ESP32-H2 SVD PCR_AHB_DIV_NUM lists these XTAL dividers.
            .xtal => ahb_div == 1 or ahb_div == 2 or ahb_div == 4 or ahb_div == 8,
            .pll, .flash_pll => ahb_div == default_ahb_div,
        };
        // ESP32-H2 TRM v1.2 Table 7.2-2 requires CPU_CLK to be an
        // integer multiple of AHB_CLK.
        if (!valid_ahb or ahb_div % cpu_div != 0) return error.InvalidAhbClockFrequency;
    }

    fn validate_apb(apb: u8) error{InvalidApbClockFrequency}!void {
        // ESP32-H2 SVD PCR_APB_DIV_NUM and ESP-IDF v6.1.1
        // esp_hal_clock/esp32h2/include/hal/clk_tree_ll.h.
        switch (apb) {
            0, 1, 3 => {},
            else => return error.InvalidApbClockFrequency,
        }
    }
};

pub const CPU_ClockSource = enum(u2) {
    xtal = 0,
    pll = 1,
    flash_pll = 3,
};

/// Source of CRYPTO_CLK, which clocks the AES, SHA, RSA, ECC, RSA_DS, HMAC,
/// ECDSA_DS and XTS_AES (flash decryption) engines (ESP32-H2 TRM v1.2 Table
/// 7.2-4, Register 7.72).
pub const CryptoClock = microzig.chip.types.peripherals.PCR.CryptoClock;

fn crypto_clock_for(source: CPU_ClockSource) CryptoClock {
    return switch (source) {
        .xtal => .xtal,
        // ESP-IDF v6.1.1 esp_security/src/esp32h2/esp_crypto_clk.h.
        .pll, .flash_pll => .pll_f96m,
    };
}

pub const Frequencies = struct {
    cpu_clk_freq: u32,
    ahb_clk_freq: u32,
    apb_clk_freq: u32,
};

pub const Config = struct {
    // ESP-IDF v6.1.1 esp_system/port/soc/esp32h2/Kconfig.cpu.
    pub const default: Config = .init_comptime(pll_clk_freq);

    cpu_clk_source: CPU_ClockSource,
    cpu_clk_freq: u32,
    ahb_clk_freq: u32,
    apb_clk_freq: u32,

    pub fn init(cpu_clk_freq: u32) clocks.Error!Config {
        // ESP-IDF v6.1.1 esp_hw_support/port/esp32h2/rtc_clk.c.
        return switch (cpu_clk_freq) {
            8_000_000, 16_000_000, xtal_clk_freq => init_from_cpu_clock_source(.xtal, cpu_clk_freq),
            48_000_000, pll_clk_freq => init_from_cpu_clock_source(.pll, cpu_clk_freq),
            flash_pll_clk_freq => init_from_cpu_clock_source(.flash_pll, cpu_clk_freq),
            else => error.InvalidCpuClockFrequency,
        };
    }

    pub fn init_comptime(comptime cpu_clk_freq: u32) Config {
        return init(cpu_clk_freq) catch @compileError(std.fmt.comptimePrint("Invalid ESP32-H2 CPU clock frequency: {}", .{cpu_clk_freq}));
    }

    pub fn init_from_cpu_clock_source(source: CPU_ClockSource, cpu_clk_freq: u32) clocks.Error!Config {
        const root = source_frequency(source);
        const cpu = encode_divider(root, cpu_clk_freq) orelse return error.InvalidCpuClockFrequency;
        const ahb_div = default_ahb_divider(source, @as(u32, cpu) + 1) orelse return error.InvalidCpuClockFrequency;
        const ahb_clk_freq = root / ahb_div;
        return .{
            .cpu_clk_source = source,
            .cpu_clk_freq = cpu_clk_freq,
            .ahb_clk_freq = ahb_clk_freq,
            .apb_clk_freq = ahb_clk_freq,
        };
    }

    pub fn validate(config: Config) ValidationError!void {
        _ = try config.dividers();
    }

    fn dividers(config: Config) ValidationError!Dividers {
        const root = source_frequency(config.cpu_clk_source);
        const cpu = encode_divider(root, config.cpu_clk_freq) orelse return error.InvalidCpuClockFrequency;
        const ahb = encode_divider(root, config.ahb_clk_freq) orelse return error.InvalidAhbClockFrequency;
        try Dividers.validate_cpu_ahb(config.cpu_clk_source, cpu, ahb);
        const apb = encode_divider(config.ahb_clk_freq, config.apb_clk_freq) orelse return error.InvalidApbClockFrequency;
        try Dividers.validate_apb(apb);
        return .{ .cpu = cpu, .ahb = ahb, .apb = apb };
    }

    /// Switches the CPU, bus and crypto clocks. Panics on an invalid
    /// configuration, and while the BLE controller pins the clocks. ECC and RSA
    /// calculate with interrupts enabled, so a change between a crystal and a
    /// PLL CPU clock, which also changes the crypto clock, panics while another
    /// task is in `hal.ecc` or `hal.rsa`: serialize them. A change that keeps the crypto
    /// clock is safe during a calculation. Crypto engines that the application
    /// drives itself must be idle.
    pub fn apply(config: Config) void {
        const div = config.dividers() catch |err| @panic(@errorName(err));
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        if (comptime microzig.options.hal.radio.radios.ble) {
            if (@import("esp32_h2_ble.zig").is_pinned()) @panic("ESP32-H2 BLE requires fixed CPU and APB clocks");
        }

        const crypto = crypto_clock_for(config.cpu_clk_source);
        const crypto_changes = PCR.SEC_CONF.read().SEC_CLK_SEL != crypto;
        if (crypto_changes and ecc_owner.is_owned()) @panic("ESP32-H2 crypto clock change during an ECC calculation");
        if (crypto_changes and rsa_owner.is_owned()) @panic("ESP32-H2 crypto clock change during an RSA operation");

        // The image bootloader brings up BBPLL for PLL_F64M_CLK. All
        // PLL sources share BBPLL, which we leave on for flash, so both the
        // old and the new crypto clock run throughout.
        // ESP-IDF v6.1.1 bootloader/Kconfig.projbuild and
        // esp_hw_support/port/esp32h2/rtc_clk.c.
        switch_clocks(config.cpu_clk_source, div, config.cpu_clk_freq / 1_000_000) catch
            @panic("ESP32-H2 bus clock update did not complete");
        if (crypto_changes) PCR.SEC_CONF.modify(.{ .SEC_CLK_SEL = crypto });
        @atomicStore(u32, &bus_generation, bus_clock_generation() +% 1, .monotonic);
    }
};

/// Switch the CPU and bus clocks. BBPLL must be stable if the source uses it.
/// Sleep calls this from IRAM with the cache suspended.
pub inline fn switch_clocks(source: CPU_ClockSource, div: Dividers, cpu_ticks_per_us: u32) error{Timeout}!void {
    PCR.CPU_FREQ_CONF.modify(.{ .CPU_DIV_NUM = div.cpu });
    PCR.AHB_FREQ_CONF.modify(.{ .AHB_DIV_NUM = div.ahb });
    PCR.SYSCLK_CONF.modify(.{ .SOC_CLK_SEL = @backingInt(source) });
    PCR.APB_FREQ_CONF.modify(.{ .APB_DIV_NUM = div.apb, .APB_DECREASE_DIV_NUM = 0 });

    // ESP32-H2 TRM v1.2 §7.3.1 latches source and dividers together.
    PCR.BUS_CLK_UPDATE.write(.{ .BUS_CLOCK_UPDATE = 1 });
    for (0..1024) |_| {
        if (PCR.BUS_CLK_UPDATE.read().BUS_CLOCK_UPDATE == 0) {
            rom.functions.ets_update_cpu_frequency(cpu_ticks_per_us);
            return;
        }
    }
    return error.Timeout;
}

fn encode_divider(input: u32, output: u32) ?u8 {
    if (output == 0 or output > input or input % output != 0) return null;
    return std.math.cast(u8, input / output - 1);
}

fn default_ahb_divider(source: CPU_ClockSource, cpu_div: u32) ?u32 {
    return switch (source) {
        // ESP32-H2 SVD PCR_CPU_DIV_NUM lists the XTAL CPU dividers.
        .xtal => switch (cpu_div) {
            1, 2, 4 => cpu_div,
            else => null,
        },
        // ESP-IDF v6.1.1 esp_hw_support/port/esp32h2/rtc_clk.c
        // programs these PLL CPU/AHB divider pairs.
        .pll => switch (cpu_div) {
            1 => 3,
            2 => 4,
            else => null,
        },
        .flash_pll => if (cpu_div == 1) 2 else null,
    };
}

fn source_frequency(source: CPU_ClockSource) u32 {
    return switch (source) {
        .xtal => xtal_clk_freq,
        .pll => pll_clk_freq,
        .flash_pll => flash_pll_clk_freq,
    };
}

/// Read back the configured clock tree. RC_FAST is outside this port's configurations.
pub fn read_frequencies() ?Frequencies {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    if (PCR.BUS_CLK_UPDATE.read().BUS_CLOCK_UPDATE != 0) return null;
    return decode_frequencies(PCR.SYSCLK_CONF.read().SOC_CLK_SEL, read_dividers(), PCR.APB_FREQ_CONF.read().APB_DECREASE_DIV_NUM);
}

pub fn read_dividers() Dividers {
    return .{
        .cpu = PCR.CPU_FREQ_CONF.read().CPU_DIV_NUM,
        .ahb = PCR.AHB_FREQ_CONF.read().AHB_DIV_NUM,
        .apb = PCR.APB_FREQ_CONF.read().APB_DIV_NUM,
    };
}

fn decode_frequencies(source_select: u2, div: Dividers, apb_decrease_div: u8) ?Frequencies {
    if (apb_decrease_div != 0) return null;
    const source = std.enums.fromInt(CPU_ClockSource, source_select) orelse return null;
    return div.frequencies(source) catch null;
}

test "H2 clock configuration validates every rate and encodes requested APB divisors" {
    const expect = std.testing.expect;
    const expect_error = std.testing.expectError;
    try expect((try Config.default.dividers()).apb == 0);
    var slower = try Config.init(48_000_000);
    slower.apb_clk_freq = 12_000_000;
    try std.testing.expectEqual(Dividers{ .cpu = 1, .ahb = 3, .apb = 1 }, try slower.dividers());
    var config = Config.default;
    config.apb_clk_freq = 16_000_000;
    try expect((try config.dividers()).apb == 1);
    config.apb_clk_freq = 8_000_000;
    try expect((try config.dividers()).apb == 3);
    for ([_]u32{ 0, 12_000_000, 4_000_000, 64_000_000 }) |invalid_apb| {
        config.apb_clk_freq = invalid_apb;
        try expect_error(error.InvalidApbClockFrequency, config.validate());
    }
    config = Config.default;
    for ([_]u32{ 0, 20_000_000, 32_000, 48_000_000 }) |invalid_ahb| {
        config.ahb_clk_freq = invalid_ahb;
        try expect_error(error.InvalidAhbClockFrequency, config.validate());
    }
    config = Config.default;
    for ([_]u32{ 0, 95_000_000, 32_000_000 }) |invalid_cpu| {
        config.cpu_clk_freq = invalid_cpu;
        try expect_error(error.InvalidCpuClockFrequency, config.validate());
    }
}

test "H2 rejects in-field but unsupported dividers in configuration and readback" {
    const cases = [_]struct {
        source: CPU_ClockSource,
        cpu_hz: u32,
        ahb_div: u8,
        invalid_cpu_div: u8,
        invalid_ahb_div: u8,
    }{
        .{ .source = .xtal, .cpu_hz = 8_000_000, .ahb_div = 8, .invalid_cpu_div = 8, .invalid_ahb_div = 64 },
        .{ .source = .pll, .cpu_hz = 96_000_000, .ahb_div = 3, .invalid_cpu_div = 3, .invalid_ahb_div = 6 },
        .{ .source = .pll, .cpu_hz = 48_000_000, .ahb_div = 4, .invalid_cpu_div = 4, .invalid_ahb_div = 8 },
        .{ .source = .flash_pll, .cpu_hz = 64_000_000, .ahb_div = 2, .invalid_cpu_div = 2, .invalid_ahb_div = 4 },
    };

    for (cases) |case| {
        const root = source_frequency(case.source);
        var config = try Config.init_from_cpu_clock_source(case.source, case.cpu_hz);
        config.ahb_clk_freq = root / case.ahb_div;
        config.apb_clk_freq = config.ahb_clk_freq;
        const source_select = @backingInt(case.source);
        const valid = try config.dividers();
        try std.testing.expectEqual(Frequencies{
            .cpu_clk_freq = config.cpu_clk_freq,
            .ahb_clk_freq = config.ahb_clk_freq,
            .apb_clk_freq = config.apb_clk_freq,
        }, decode_frequencies(source_select, valid, 0).?);

        var invalid_config = config;
        invalid_config.cpu_clk_freq = root / case.invalid_cpu_div;
        try std.testing.expectError(error.InvalidCpuClockFrequency, invalid_config.validate());
        var invalid = valid;
        invalid.cpu = case.invalid_cpu_div - 1;
        try std.testing.expect(decode_frequencies(source_select, invalid, 0) == null);

        invalid_config = config;
        invalid_config.ahb_clk_freq = root / case.invalid_ahb_div;
        invalid_config.apb_clk_freq = invalid_config.ahb_clk_freq;
        try std.testing.expectError(error.InvalidAhbClockFrequency, invalid_config.validate());
        invalid = valid;
        invalid.ahb = case.invalid_ahb_div - 1;
        try std.testing.expect(decode_frequencies(source_select, invalid, 0) == null);

        invalid_config = config;
        invalid_config.apb_clk_freq /= 8;
        try std.testing.expectError(error.InvalidApbClockFrequency, invalid_config.validate());
        invalid = valid;
        invalid.apb = 7;
        try std.testing.expect(decode_frequencies(source_select, invalid, 0) == null);
        try std.testing.expect(decode_frequencies(source_select, valid, 1) == null);
    }

    // ESP32-H2 TRM v1.2 Table 7.2-1 maps selector 2 to RC_FAST.
    try std.testing.expect(decode_frequencies(2, .{ .cpu = 0, .ahb = 0, .apb = 0 }, 0) == null);
}
