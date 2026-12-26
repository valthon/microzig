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

/// Raises the CPU clock from the 4 MHz of a reset. Core voltage is in range 1 after a reset
/// (RM 5.1.4), the range every rate here is allowed in.
///
/// After a wake from Standby the clock may be 1 MHz instead (RM 6.4.31). ES 2.2.6 asks for an
/// intermediate step from there to 48 MHz.
pub fn init() void {
    // RM 3.3.4: wait states first, and wait until they are in effect.
    const wait_states = flash_wait_states(hclk_hz);
    FLASH.ACR.modify(.{ .LATENCY = wait_states, .PRFTEN = @intFromBool(wait_states > 0) });
    while (FLASH.ACR.read().LATENCY != wait_states) {}

    // RM 6.4.1: the range may only change while MSI is ready.
    while (RCC.CR.read().MSIRDY == 0) {}
    RCC.CR.modify(.{ .MSIRANGE = .Range4M, .MSIRGSEL = .CR });
    while (RCC.CR.read().MSIRDY == 0) {}
    RCC.CR.modify(.{ .MSIRANGE = config.msi });
    while (RCC.CR.read().MSIRDY == 0) {}

    if (config.lse) |drive| start_lse(drive);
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

    /// Only the NRST pin: the reset button, or a host through the USB serial chip.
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

/// The kernel clock of a peripheral. RCC_CCIPR stays at its reset value, which gives all but the
/// ADC and the RNG their bus clock (RM 6.4.29).
pub fn get_clock(comptime peripheral: Peripherals) u32 {
    switch (peripheral) {
        .RTC, .TAMP, .IWDG => @compileError(@tagName(peripheral) ++ " does not run from a bus clock"),
        .ADC1, .RNG => @compileError(@tagName(peripheral) ++ " has no kernel clock until RCC_CCIPR selects one"),
        else => return hclk_hz,
    }
}
