# Silicon Labs EFR32

The port supports the EFR32MG24B220F1536IM48 and Seeed Studio XIAO MG24.
It uses the Cortex-M33 hard-float ABI. Firmware runs in Secure state and
uses Non-secure peripheral windows except for SMU and SEMAILBOX.

From `examples/silabs/efr32`, build the board examples with:

```sh
zig build -Doptimize=ReleaseSmall
zig build -Dexample=boot_selftest -Doptimize=ReleaseSmall
```

With the board connected over USB, use its CMSIS-DAP probe to program the
ELF. Use the complete part name when selecting the probe-rs target.

```sh
probe-rs download --chip EFR32MG24B220F1536IM48 zig-out/firmware/blinky.elf
probe-rs reset --chip EFR32MG24B220F1536IM48
```

Substitute `boot_selftest.elf` for the self-test. Always reset after
`probe-rs download`. The core is still in the flash loader, where resuming
can hit the loader's breakpoint and report an unhandled exception.

Start a RAM image (`ram_image` in the target) straight after a reset. If the
reset cause has already been cleared, startup resets the chip and the image in
flash runs instead.

Only `hal.power` sleeps below EM1, and only in an image that sets
`HAL_Options.low_power`. The debug port does not answer in EM2 and EM4. After
a power-on, a press on Reset or a software reset, the power driver keeps out
of them for eight seconds. To get into a chip that sleeps, repeat
`probe-rs reset --chip EFR32MG24B220F1536IM48` in a loop, press Reset once,
and download a new image as soon as one try succeeds. The board's debugger
cannot pulse the reset line with its factory firmware, so
`--connect-under-reset` times out. The MCU has no UF2
bootloader.

The SAMD11 USB serial port runs at **115200 baud, 8N1**. On a fresh start,
the self-test announces and requests one software reset to exercise
retention. A BURAM marker bounds the attempt. If the SRAM record is missing
after that reset, the test reports `reset_retention` as a failure and marks
each retention observation untested.

The report prints the reset cause, individual register restoration checks,
retention observations, three clock comparisons in ppm, the TIMER1
half-period and wrap checks with interrupt samples, the SMU flag test, and
oscillator startup and DPLL lock times. HFXO and DPLL times use nominal
FSRCO cycles. If the debugger stopped the cycle counter during startup, both
startup times are marked untested. Retention observations are informational.
The phase 1 HAL supports external DVDD. Each report ends with
`boot_selftest: PASS` or `boot_selftest: FAIL (<names>)`.
The LED toggles at half-second intervals and the report starts again every
five seconds. In a panic, the LED flashes twice for about 100 ms each and
then stays off until the next five-second report. A panic before UART setup
or after switching to FSRCO attempts 115200 baud from the untrimmed FSRCO,
so the LED can report a failure even if the serial receiver cannot decode it.

Each peripheral driver has a self-test image that needs no wiring:
`uart_selftest`, `spi_selftest`, `i2c_selftest`, `timer_selftest`,
`adc_selftest`, `watchdog_selftest`, `flash_selftest`, `kv_selftest` and
`crypto_selftest`. They report like `boot_selftest`. `i2c_selftest` and
`spi_selftest` expect nothing attached to the pins they use. The storage
tests erase the last four pages of main flash. `kv_selftest` resets the chip
with the watchdog between flash operations and inside page erases and word
programs of those pages, and fails if no reset fell inside an erase. It also
asks for a power cycle with the debugger disconnected and reports that result on its own `kv_power_cycle` line. If a
debugger resets the chip in the middle of its run, it can report
`ExpectedWatchdogReset`; reset the board once more to start the run again. See
[the peripheral design](../../../docs/design/efr32mg24-peripherals.md) for the
drivers' contracts.

`board_selftest` checks the on-board SPI NOR flash and reads battery voltage.
It **erases the last 4 KiB of external flash**. Leave D15–D17 free.
No battery is required. Use `board.flash_claim` with `board.open_flash` for
the shared SPI NOR driver, or `board.battery_claim` with `board.Battery_ADC`
and `board.battery_mv` for the switched divider. Both use the TIMER1 time base.
The voltage has not been compared with a meter.
For the 19.5 MHz flash setting, set normal slew to 6 on ports A and B
as in `board_selftest`. This affects other outputs on those ports.

`crypto_selftest` checks the Secure Engine and RADIOAES drivers. It resets the
chip several times before its first report, also through a lockup and the
watchdog, so run it with the debugger detached. It also writes the storage
pages. See [the crypto design](../../../docs/design/efr32mg24-crypto.md).
The image `rail_engines_selftest` checks that the closed radio library leaves
both engines alone. It links that library and needs `-Drail-msla=true`.

See [the startup design](../../../docs/design/efr32mg24.md) for the clock
presets, startup order, reset behavior, and register ownership. For
peripherals with atomic alias windows, `hal.write_alias` writes a bit mask
through SET, CLR or TGL (EFR32xG24 RM §4.2.4.3).

The SVD is generated from the Zlib-licensed Simplicity SDK 2026.12.0 device
headers. From `port/silabs/efr32`:

```sh
zig build svd -Dheaders="$SDK_INCLUDE" -Dsdk-version=2026.12.0 \
    -Dsvd-out=src/chips/EFR32MG24B220F1536IM48.svd
zig build test
```

Set `SDK_INCLUDE` to the SDK's
`platform_core/platform/Device/SiliconLabs/EFR32MG24/Include` directory.
The build preprocesses the part header with Zig’s Cortex-M33 C
preprocessor. Generated peripheral addresses use the Non-secure windows except
for SMU and SEMAILBOX, which use the Secure windows. DEVINFO is in the
information page. TIMER0–1 and TIMER2–4 share one definition per counter
width, following the part header's `TIMERn_CNTWIDTH` constants. GPIO port
clusters use the part header's pin counts. EUSART1 omits EUSART0's EM2
register and fields. HFRCO0 omits the HFRCOEM23 on-demand control. See the
instance restrictions in `patches/geometry.zig`. IADC0 offers the normal ADC
mode supported by this ordering code (datasheet Rev. 1.2, Table 2.1).

The tests cover each peripheral driver's register sequence, the header converter and preprocessing probes, clock plans and compile-time
diagnostics, the VSCALE1 clock and flash limits, USART divider, source tolerance and receive status,
crystal tuning order and offset, and the TIMER1 epoch across pending compare and overflow events.
