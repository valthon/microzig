//! HAL for the STM32WLE4 and STM32WLE5, a Cortex-M4 with a sub-GHz radio on the same die.
//!
//! "RM" in comments is RM0461 Rev 11, "DS" is DS13105 Rev 12, "ES" is errata sheet ES0506 Rev 5.
//! Design: docs/design/stm32wle5.md.

const microzig = @import("microzig");

pub const enums = @import("common/enums.zig");
pub const flash = @import("STM32WLE/flash.zig");
pub const i2c = @import("common/i2c_v2.zig");
pub const pins = @import("common/pins_v2.zig");
pub const rcc = @import("STM32WLE/rcc.zig");
pub const subghz = @import("STM32WLE/subghz.zig");
pub const systick = @import("common/systick.zig");
pub const systick_timer = @import("common/systick_timer.zig");
pub const time = @import("STM32WLE/time.zig");
pub const uart = @import("common/uart_v4.zig");
pub const watchdog = @import("STM32WLE/watchdog.zig");

pub const HAL_Options = struct {
    /// Null takes the board's `clocks`, or the defaults of `rcc.Config` without a board.
    clocks: ?rcc.Config = null,
};

pub const default_interrupts: microzig.cpu.InterruptOptions = .{
    .SysTick = .{ .c = systick.SysTick_handler },
};

/// Why the chip last reset. Valid after `init`.
pub var reset_cause: rcc.ResetCause = .{};

/// Runs before `main`. A root `init` that replaces it calls it first.
pub fn init() void {
    reset_cause = rcc.take_reset_cause();
    rcc.init();
    systick.init() catch unreachable;
}

/// Restarts the chip with `reset_cause.software` set.
pub fn reset() noreturn {
    const aircr = &microzig.cpu.peripherals.scb.AIRCR;
    asm volatile ("dsb" ::: .{ .memory = true });
    aircr.write(.{
        .VECTRESET = 0,
        .VECTCLRACTIVE = 0,
        .SYSRESETREQ = 1,
        .PRIGROUP = aircr.read().PRIGROUP,
        .ENDIANNESS = 0,
        .VECTKEY = 0x5FA,
    });
    while (true) {}
}

pub fn get_sys_clk() u32 {
    return rcc.hclk_hz;
}

/// The clock of the time base. SysTick has the choice of HCLK1 and HCLK1 divided by eight (RM 6.2).
/// The slower one needs fewer interrupts, but has to tick at least once per microsecond.
pub fn get_systick_clk() u32 {
    return if (rcc.hclk_hz >= 8_000_000) rcc.hclk_hz / 8 else rcc.hclk_hz;
}
