//! The connection between the CPU and the sub-GHz radio of the STM32WLE5, for `drivers.wireless.sx126x`:
//! an SPI of its own, its chip select, reset, busy and interrupt lines, and the supply of the TCXO.
//! docs/design/sx126x-lora.md has the contract.

const std = @import("std");
const microzig = @import("microzig");
const rcc = @import("rcc.zig");
const Antenna = microzig.drivers.wireless.sx126x.Antenna;
const cpu = microzig.cpu;
const peripherals = microzig.chip.peripherals;
const EXTI = peripherals.EXTI;
const PWR = peripherals.PWR;
const RCC = peripherals.RCC;
const SPI = peripherals.SUBGHZSPI;

var claimed = false;

/// `Board` has `options`, `init_antenna()`, which leaves the antenna switch off, and `set_antenna(Antenna)`.
pub fn Connection(comptime Board: type) type {
    if (!std.mem.startsWith(u8, microzig.config.chip_name, "STM32WLE5"))
        @compileError("only the STM32WLE5 has a LoRa modem");

    return struct {
        const Self = @This();

        pub const options = Board.options;

        pub const Error = error{
            SpiTimeout,
            /// The radio does not confirm its reset, or the end of it.
            ResetTimeout,
            /// HSE runs, and then the pin of its supply cannot change.
            ClockInUse,
        };

        pub fn acquire(_: Self) bool {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (claimed) return false;
            claimed = true;
            rcc.enable_clock(.SUBGHZSPI);
            // Line 44 passes the radio's interrupt on.
            EXTI.@"IMR[1]".modify(.{ .@"LINE[12]" = 1 });
            Board.init_antenna();
            return true;
        }

        pub fn release(_: Self) void {
            EXTI.@"IMR[1]".modify(.{ .@"LINE[12]" = 0 });
            rcc.disable_clock(.SUBGHZSPI);
            claimed = false;
        }

        pub fn hold_reset(self: Self) Error!void {
            RCC.CSR.modify(.{ .RFRST = 1 });
            try wait_for_reset(1);
            self.select(false);
        }

        pub fn release_reset(_: Self) Error!void {
            start_spi();
            RCC.CSR.modify(.{ .RFRST = 0 });
            try wait_for_reset(0);
        }

        /// RM 6.1.4: RFRSTF says that the reset has begun or ended.
        fn wait_for_reset(state: u1) Error!void {
            // At least 80 ms.
            for (0..rcc.hclk_hz / 50) |_| if (RCC.CSR.read().RFRSTF == state) return;
            return error.ResetTimeout;
        }

        /// After a failed transfer SPE must not be cleared (RM 35.5.9), so the SPI is reset.
        fn start_spi() void {
            RCC.APB3RSTR.modify(.{ .SUBGHZSPIRST = 1 });
            // Reading it back completes the write.
            std.mem.doNotOptimizeAway(RCC.APB3RSTR.raw);
            RCC.APB3RSTR.modify(.{ .SUBGHZSPIRST = 0 });
            std.mem.doNotOptimizeAway(RCC.APB3RSTR.raw);
            SPI.CR2.modify(.{ .DS = .Bits8, .FRXTH = .Quarter });
            SPI.CR1.modify(.{
                .CPHA = .FirstEdge,
                .CPOL = .IdleLow,
                .MSTR = .Master,
                // At most 16 MHz (RM 6.2.13). 24 MHz leaves room for an MSI that runs fast.
                .BR = if (rcc.hclk_hz <= 24_000_000) .Div2 else .Div4,
                .LSBFIRST = .MSBFirst,
                .SSI = 1,
                .SSM = 1,
            });
            SPI.CR1.modify(.{ .SPE = 1 });
        }

        pub fn transfer(self: Self, write: []const u8, read: []u8) Error!void {
            self.select(true);
            defer {
                self.select(false);
                // RM 4.7.8: busy rises up to 600 ns later. These are 1 µs or more.
                for (0..rcc.hclk_hz / 1_000_000 + 1) |_| cpu.nop();
            }
            for (write) |byte| _ = try exchange(byte);
            for (read) |*byte| byte.* = try exchange(0);
            try wait_for("BSY", 0);
        }

        fn exchange(byte: u8) Error!u8 {
            try wait_for("TXE", 1);
            SPI.DR8 = byte;
            try wait_for("RXNE", 1);
            return SPI.DR8;
        }

        /// A byte takes at most 32 cycles.
        fn wait_for(comptime flag: []const u8, state: u1) Error!void {
            for (0..1000) |_| if (@field(SPI.SR.read(), flag) == state) return;
            return error.SpiTimeout;
        }

        /// Not RFBUSYMS: that one stays set after a command that starts no work.
        pub fn is_busy(_: Self) bool {
            return PWR.SR2.read().RFBUSYS == 1;
        }

        pub fn select(_: Self, low: bool) void {
            PWR.SUBGHZSPICR.modify(.{ .NSS = @intFromBool(!low) });
            // The pin has moved once this returns.
            std.mem.doNotOptimizeAway(PWR.SUBGHZSPICR.raw);
        }

        /// The interrupt is not enabled. Its pending bit sets itself again while the radio's line is high.
        pub fn take_interrupt(_: Self) bool {
            if (!cpu.interrupt.is_pending(.SUBGHZ_Radio)) return false;
            cpu.interrupt.clear_pending(.SUBGHZ_Radio);
            return true;
        }

        /// Hands PB0 to the radio's regulator, for good.
        pub fn power_tcxo(_: Self) Error!void {
            const cr = RCC.CR.read();
            if (cr.HSEBYPPWR == 1) return;
            // RM 6.4.1.
            if (cr.HSEON == 1 or cr.HSERDY == 1) return error.ClockInUse;
            RCC.CR.modify(.{ .HSEBYPPWR = 1 });
        }

        pub fn set_antenna(_: Self, antenna: Antenna) void {
            Board.set_antenna(antenna);
        }
    };
}
