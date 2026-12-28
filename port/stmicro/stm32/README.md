# stm32

HALs and register definitions for stm32 (STMicro) devices

## Wio-E5 Development Kit

`boards.wio_e5_dev` is Seeed Studio's board with an STM32WLE5JC. Build its examples in
`examples/stmicro/stm32`:

```sh
zig build -Dexample=WioE5 -Doptimize=ReleaseSmall
```

Program `zig-out/firmware/WioE5_Self_Test.elf` with a debug probe on header J13. A new board is read
protected. The probe has to remove that first, which erases Seeed's AT command firmware for good. That firmware also
turns the debug pins off, so hold RST, run this, and let go when it says so. For OpenOCD and a CMSIS-DAP probe:

```sh
openocd -f interface/cmsis-dap.cfg -c "transport select swd" -f target/stm32wlx.cfg \
    -f src/wio_e5/loader/install.cfg -c wio_e5_unprotect
```

The self-test reports on the USB serial port at 115200 baud and then takes one-letter commands;
`?` lists them. Many programs assert DTR when they open the port, which resets the board like the button
RST. Fit the antenna before running anything that transmits; the self-test does not.

The [design doc](../../../docs/design/stm32wle5.md) has the pins and the clock setup.

### New images over USB

With the serial loader on the board, new images need no debug probe, whatever the old image does. An image for it
only has to be built for the target `boards.wio_e5_dev_serial`, as `WioE5_Serial_Blinky` is.

```sh
python src/wio_e5/loader/upload.py COM7 zig-out/firmware/WioE5_Serial_Blinky.elf
```

The loader itself is installed once with a debug probe and OpenOCD, after the read protection is removed:

```sh
openocd -f interface/cmsis-dap.cfg -c "transport select swd" -f target/stm32wlx.cfg \
    -f src/wio_e5/loader/install.cfg \
    -c "wio_e5_install zig-out/firmware/WioE5_Loader.elf zig-out/firmware/WioE5_Serial_Blinky.elf"
```

With a probe that drives the reset pin, OpenOCD can print `Failed to write memory at 0x00000000` at a reset. The
installation does not depend on that write: it verifies the flash and the option bytes, and ends with `The image is
installed.`

The [loader's design](../../../docs/design/stm32wle5-serial-loader.md) says what it expects from an image.

### LoRa

`board.Radio` sends and receives LoRa packets. `WioE5_LoRa`, an image for the serial loader, prints each packet
it receives at 915.0 MHz, SF7, 125 kHz, and sends one at the lowest power when button K1 is pressed. Fit the
antenna first. That channel is for the United States; the [radio's design](../../../docs/design/sx126x-lora.md)
has the rules there.

## stm32 boards that renode supports:

- blue pill (stm32f103)
- nucleo 64 (stm32f103)
- f4 discovery
- f7 discovery
