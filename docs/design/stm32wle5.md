# STM32WLE5 port and the Wio-E5 Development Kit

Covers: port/stmicro/stm32/src/hals/STM32WLE.zig, port/stmicro/stm32/src/hals/STM32WLE/, port/stmicro/stm32/src/hals/common/uart_v4.zig, port/stmicro/stm32/src/boards/WIO_E5_DEV.zig, examples/stmicro/stm32/src/wio_e5/

Sources: "RM" is RM0461 Rev 11, "DS" the STM32WLE5 data sheet DS13105 Rev 12, "ES" errata sheet
ES0506 Rev 5, and "SCH" Seeed's schematic "LoRa-E5 Dev Board v1.0".

## Purpose

A HAL for ST's STM32WLE4 and STM32WLE5: a Cortex-M4 without an FPU at 48 MHz, with a sub-GHz radio
of the SX126x family on the same die. The first board is Seeed Studio's Wio-E5 Development Kit, which
carries a Wio-E5-HF module (STM32WLE5JC, 256 KB flash, 64 KB RAM).

The HAL covers clocks, time, pins, serial ports, I²C and the watchdog. Only the parts with 256 KB of
flash have it: for the smaller ones the register data describes the wrong RAM. The dual-core STM32WL5x is
a different chip with its own clock tree and is not covered. The radio has [its own document](sx126x-lora.md).

## Code map

- `port/stmicro/stm32/src/hals/STM32WLE.zig:init`: the startup sequence, run before `main`.
  `HAL_Options`: its options. `reset_cause`: why the chip last reset.
- `port/stmicro/stm32/src/hals/STM32WLE/rcc.zig`: oscillators, wait states, peripheral clocks, reset cause.
- `port/stmicro/stm32/src/hals/STM32WLE/watchdog.zig`: the independent watchdog.
- `port/stmicro/stm32/src/hals/common/uart_v4.zig`: polled USART and LPUART driver, and a logger.
- `port/stmicro/stm32/src/boards/WIO_E5_DEV.zig`: pins, supply switches, console, I²C bus.
- `examples/stmicro/stm32/src/wio_e5/self_test.zig`: board check over the USB serial port.

`hals/common/pins_v2.zig`, `i2c_v2.zig` and `systick.zig` are shared with the other STM32 HALs.

## Decisions

| Topic | Pick and reason |
| --- | --- |
| CPU clock | MSI at 48 MHz, straight into every bus. 48 MHz is the chip's limit (RM 6.2.8), so the PLL would add only power. The radio's 32 MHz crystal is not used for the CPU: it costs receive sensitivity in the 868 and 915 MHz bands (ES 2.2.7). |
| Clock configuration | One MSI range and an optional crystal, chosen at compile time. The option in `microzig_options` comes first, then the board, then the default. With no bus dividers there is one rate, and `get_clock` is a constant. ClockHelper, which the F1, F3 and L4 HALs use for their trees of PLLs and dividers, is not needed. |
| Clock accuracy | MSI alone is within about 5 % from 0 to 85 °C (DS Table 63). `lock_msi_to_lse` ties it to the 32.768 kHz crystal. Startup only starts the crystal and does not wait, because a crystal can take seconds. |
| Time base | SysTick from HCLK/8 (RM 6.2), or from HCLK below 8 MHz, extended in software by its interrupt. The HAL installs the handler through `default_interrupts`. |
| Serial driver | New, for the USART with FIFO (version 4 in ST's register data). The FIFO holds eight bytes, so a polled reader at 115200 baud has about 0.7 ms before it loses data. |
| Register data | The version the port already pins. A newer release has the same memory map and interrupts for this chip, but renames types that the other STM32 HALs use. |

## Invariants

- Flash wait states are raised, and read back, before the clock is (RM 3.3.4).
- `MSIRANGE` changes only while `MSIRDY` is set (RM 6.4.1). The change goes through 16 MHz, because
  after a wake from Standby the clock may start at 1 MHz, and ES 2.2.6 forbids the jump from there to 48 MHz.
- `init` does not rely on the state after a reset, since a bootloader may have run. It selects the main
  regulator and core voltage range 1 before it raises the clock, because range 2 stops at 16 MHz (RM 5.1.4). It
  turns the PLL off before MSI, which may feed it, changes. It undoes a trim of MSI and its lock to the crystal. It
  also turns off LSI's divider, which takes a restart of LSI (RM 6.4.31). That is not possible while a watchdog or an
  RTC runs from LSI; `watchdog.enable` then counts with the divider.
- MSI is locked to the crystal only once `LSERDY` and `LSESYSRDY` are set.
- `init` reads and clears the reset flags, so each reset reports only its own causes. An internal reset also
  drives NRST and sets the pin flag (RM 6.1.2). `ResetCause.is_external` is true only if no other flag is set.
- After a peripheral clock is enabled, its enable register is read back before the peripheral is used
  (RM 6.2.21).
- `init` writes the reset value of RCC_CCIPR: every peripheral runs from its bus clock. For I²C this also
  avoids the clock ratio of ES 2.7.4.
- The watchdog's period counts with the fastest speed of its oscillator (DS Table 64). It never fires before the
  requested time, and about 15 % and a tick or two after it at the latest.
- An LPUART runs with at least four clocks per bit. Below that its transmitter jitters (ES 2.9.1).
- A write to a UART that is off, has its transmitter off, or has no bus clock is an error. It neither hangs nor looks like a success.
- A received byte with a parity, framing or noise error is dropped and reported. An overrun is reported before
  any further byte, since later bytes may already have followed the gap.

## Board

| Function | Pins (SCH) |
| --- | --- |
| USB serial port | PB6 TX, PB7 RX: USART1, through a CP2102N. Shared with the Grove UART |
| LED | PB5, lit when low |
| Buttons | PA0 user, PB13 boot, both low when pressed. PB13 is also SPI2 SCK |
| 3V3 rail | PA9 high turns it on. It feeds the temperature sensor, the I²C pull-ups, RS-485 and Grove |
| 5V rail | PB10 high turns it on |
| I²C | PB15 SCL, PA15 SDA: I2C2, with an LM75A temperature sensor at 0x48 |
| RS-485 | PA2 TX, PA3 RX: USART2, enable PB4 |
| Header UART | PC1 TX, PC0 RX: LPUART1 |
| SPI | PB9 NSS, PB13 SCK, PB14 MISO, PA10 MOSI: SPI2 |
| Antenna switch | PA4 receives, PA5 transmits |
| Debug | PA13 SWDIO, PA14 SWCLK, on header J13 |

## Flashing and recovery

The DTR line of the USB serial chip reaches the reset pin through a capacitor (SCH). So the MCU is reset when a host
asserts DTR, which many programs do when they open the port, and not when it releases DTR. RTS has no effect. The
button RST and a debug probe reset the MCU too.

The chip's ROM bootloader talks on USART1 at PA9 and PA10 and on USART2 at PA2 and PA3 (AN2606
Rev 71 §93), none of which reaches the USB port, and the module does not bring out BOOT0. A debug probe on
J13 is the way to program the board.

Seeed ships the module with read protection level 1. Its removal erases the flash, and with it Seeed's AT
command firmware, which Seeed does not publish.

## Prior art

- `port/stmicro/stm32/src/hals/STM32L47X.zig`: the closest STM32 HAL. The pin, I²C and SysTick drivers are
  the same; the clock tree is much smaller here.
- `port/stmicro/stm32/src/hals/common/uart_v3.zig`: the USART without FIFO. The new driver also covers
  LPUART and never blocks on receive.
- [EFR32MG24](efr32mg24.md): the order of option, board and default for clocks.
- Zephyr's `lora_e5_dev_board`: pin assignment, checked against SCH.

## Shared patterns

- [Interrupt handling](interrupts.md): `default_interrupts` for SysTick.
- [Base driver interfaces](base-interfaces.md): the clock and I²C contracts.

## Evidence

- Baud rate and prescaler choice, receive errors: tests in `hals/common/uart_v4.zig`.
- Watchdog period: `the watchdog never fires before the requested time` in `hals/STM32WLE/watchdog.zig`.
- Clocks, I²C, sensor, LPUART and reset causes: `self_test` on the Wio-E5 Development Kit.
