//! Clocks of the STM32WLE. The multi-speed oscillator (MSI) feeds the CPU and every bus
//! undivided, so there is one rate and it is known at compile time. 48 MHz is the chip's limit,
//! which leaves the PLL nothing to add for the CPU.

const std = @import("std");
const microzig = @import("microzig");
const enums = @import("../common/enums.zig");

const RCC = microzig.chip.peripherals.RCC;
const FLASH = microzig.chip.peripherals.FLASH;
const PWR = microzig.chip.peripherals.PWR;
const rcc_types = microzig.chip.types.peripherals.rcc_wle;

pub const MSIRANGE = rcc_types.MSIRANGE;
pub const LSEDRV = rcc_types.LSEDRV;
pub const Peripherals = enums.Peripherals;

pub const Config = struct {
    msi: MSIRANGE = .Range48M,
    /// Drive strength of a 32.768 kHz crystal, null without one.
    lse: ?LSEDRV = null,
};

pub const config: Config = microzig.options.hal.clocks orelse
    if (microzig.config.has_board and @hasDecl(microzig.board, "clocks")) microzig.board.clocks else .{};

/// HCLK1, HCLK3, PCLK1, PCLK2 and PCLK3.
pub const hclk_hz: u32 = msi_hz(config.msi);

fn msi_hz(comptime range: MSIRANGE) u32 {
    return switch (range) {
        .Range1M => 1_000_000,
        .Range2M => 2_000_000,
        .Range4M => 4_000_000,
        .Range8M => 8_000_000,
        .Range16M => 16_000_000,
        .Range24M => 24_000_000,
        .Range32M => 32_000_000,
        .Range48M => 48_000_000,
        else => @compileError("the time base needs a clock of at least 1 MHz"),
    };
}

/// RM Table 5, VCORE range 1. MSI may run fast by its tolerance (DS Table 63), which
/// the table's limits are meant to absorb: ST's own 48 MHz MSI setup uses two wait states.
fn flash_wait_states(hz: u32) u3 {
    return if (hz <= 18_000_000) 0 else if (hz <= 36_000_000) 1 else 2;
}

/// Runs the CPU, the buses and the peripherals from MSI, whatever clocks and core voltage a
/// bootloader has left.
///
/// After a wake from Standby the clock may be 1 MHz (RM 6.4.31). ES 2.2.6 asks for a step
/// between there and 48 MHz and names 12 MHz, which MSI does not have. With 16 MHz neither jump is
/// larger than those it allows.
pub fn init() void {
    // RM 5.1.4 and 5.4.1: above 16 MHz the core needs voltage range 1 from the main regulator. Both
    // are the state after a reset.
    PWR.CR1.modify(.{ .LPR = .MainMode });
    while (PWR.SR2.read().REGLPF == 1) {}
    PWR.CR1.modify(.{ .VOS = .Range1 });
    while (PWR.SR2.read().VOSF == 1) {}

    // RM 3.3.4: wait states before the clock, here enough for any.
    set_flash_wait_states(flash_wait_states(48_000_000));

    // RM 6.4.1: the range may only change while MSI is ready.
    RCC.CR.modify(.{ .MSION = 1 });
    while (RCC.CR.read().MSIRDY == 0) {}
    RCC.CFGR.modify(.{ .SW = .MSI, .HPRE = .Div1, .PPRE1 = .Div1, .PPRE2 = .Div1 });
    while (RCC.CFGR.read().SWS != .MSI) {}
    // A PLL that still runs from MSI must not see its new frequency.
    RCC.CR.modify(.{ .PLLON = 0 });
    while (RCC.CR.read().PLLRDY == 1) {}
    // RM 6.2.3: neither the lock to the crystal nor a trim value may shift the frequency.
    RCC.CR.modify(.{ .MSIPLLEN = 0 });
    RCC.ICSCR.modify(.{ .MSITRIM = 0 });
    RCC.EXTCFGR.modify(.{ .SHDHPRE = .Div1 });
    RCC.CR.modify(.{ .MSIRANGE = .Range16M, .MSIRGSEL = .CR });
    while (RCC.CR.read().MSIRDY == 0) {}
    RCC.CR.modify(.{ .MSIRANGE = config.msi });
    while (RCC.CR.read().MSIRDY == 0) {}

    set_flash_wait_states(flash_wait_states(hclk_hz));

    // The reset value, which `get_clock` relies on.
    RCC.CCIPR.raw = 0;

    undivide_lsi();
    if (config.lse) |drive| start_lse(drive);
}

/// The divider of LSI only changes when LSI starts again (RM 6.4.31). A watchdog or an RTC that already
/// runs keeps LSI on, and then the divider stays.
fn undivide_lsi() void {
    if (RCC.CSR.read().LSIPRE == 0) return;
    RCC.CSR.modify(.{ .LSION = 0 });
    // It stops after three divided cycles, 13 ms. A turn of this loop takes at least four CPU cycles.
    // A longer wait could outlast a watchdog that runs.
    for (0..hclk_hz / 200) |_| {
        if (RCC.CSR.read().LSIRDY == 1) continue;
        RCC.CSR.modify(.{ .LSIPRE = 0 });
        return;
    }
}

fn set_flash_wait_states(count: u3) void {
    FLASH.ACR.modify(.{ .LATENCY = count, .PRFTEN = @intFromBool(count > 0) });
    while (FLASH.ACR.read().LATENCY != count) {}
}

/// The crystal belongs to the backup domain, so it may still run from before a reset. Its drive
/// strength is only set while it is off.
fn start_lse(drive: LSEDRV) void {
    PWR.CR1.modify(.{ .DBP = 1 });
    while (PWR.CR1.read().DBP == 0) {}
    if (RCC.BDCR.read().LSEON == 0) {
        RCC.BDCR.modify(.{ .LSEDRV = drive });
        RCC.BDCR.modify(.{ .LSEON = 1 });
    }
    // RM 6.4.30: takes effect once the crystal is ready.
    RCC.BDCR.modify(.{ .LSESYSEN = 1 });
}

/// `init` starts the crystal without waiting for it, since that can take seconds.
pub fn lse_ready() bool {
    const bdcr = RCC.BDCR.read();
    return bdcr.LSERDY == 1 and bdcr.LSESYSRDY == 1;
}

/// Locks MSI to the 32.768 kHz crystal, which takes its error from percents (DS Table 63) down to
/// about that of the crystal. Call it once `lse_ready` is true.
pub fn lock_msi_to_lse() error{CrystalNotReady}!void {
    if (config.lse == null) @compileError("this board declares no 32.768 kHz crystal");
    if (!lse_ready()) return error.CrystalNotReady;
    RCC.CR.modify(.{ .MSIPLLEN = 1 });
}

pub const ResetCause = packed struct(u8) {
    radio_illegal_command: bool = false,
    option_byte_load: bool = false,
    /// The NRST pin. Every other reset drives the pin and so sets this too (RM 6.1.2).
    pin: bool = false,
    brown_out: bool = false,
    software: bool = false,
    independent_watchdog: bool = false,
    window_watchdog: bool = false,
    illegal_low_power_entry: bool = false,

    /// Only the NRST pin: the reset button, or a debug probe that drives it.
    pub fn is_external(cause: ResetCause) bool {
        return cause == ResetCause{ .pin = true };
    }
};

/// Reads the reset flags and clears them, so that the next reset shows only its own.
pub fn take_reset_cause() ResetCause {
    const cause: ResetCause = @bitCast(@as(u8, @truncate(RCC.CSR.raw >> 24)));
    RCC.CSR.modify(.{ .RMVF = 1 });
    RCC.CSR.modify(.{ .RMVF = 0 });
    return cause;
}

const enable_registers = .{ "AHB1ENR", "AHB2ENR", "AHB3ENR", "APB1ENR1", "APB1ENR2", "APB2ENR", "APB3ENR" };

fn enable_field(comptime peripheral: Peripherals) []const u8 {
    return switch (peripheral) {
        .ADC1 => "ADCEN",
        .RTC, .TAMP => "RTCAPBEN",
        else => @tagName(peripheral) ++ "EN",
    };
}

fn enable_register(comptime field: []const u8) []const u8 {
    for (enable_registers) |name| {
        if (@hasField(@TypeOf(@field(RCC, name)).underlying_type, field)) return name;
    }
    @compileError("RCC has no " ++ field);
}

pub fn set_clock(comptime peripheral: Peripherals, state: u1) void {
    const field = comptime enable_field(peripheral);
    const register = &@field(RCC, enable_register(field));
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    register.modify_one(field, state);
    // RM 6.2.21: a peripheral's registers answer two cycles after its clock is enabled.
    std.mem.doNotOptimizeAway(register.raw);
}

pub fn enable_clock(comptime peripheral: Peripherals) void {
    set_clock(peripheral, 1);
}

pub fn disable_clock(comptime peripheral: Peripherals) void {
    set_clock(peripheral, 0);
}

pub fn is_clock_enabled(comptime peripheral: Peripherals) bool {
    const field = comptime enable_field(peripheral);
    return @field(@field(RCC, enable_register(field)).read(), field) == 1;
}

/// The kernel clock of a peripheral. `init` gives RCC_CCIPR its reset value, with which all but the
/// ADC and the RNG run from their bus clock (RM 6.4.29).
pub fn get_clock(comptime peripheral: Peripherals) u32 {
    switch (peripheral) {
        .RTC, .TAMP, .IWDG => @compileError(@tagName(peripheral) ++ " does not run from a bus clock"),
        .ADC1, .RNG => @compileError(@tagName(peripheral) ++ " has no kernel clock until RCC_CCIPR selects one"),
        else => return hclk_hz,
    }
}
