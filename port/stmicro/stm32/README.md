# stm32

HALs and register definitions for stm32 (STMicro) devices

## Wio-E5 Development Kit

`boards.wio_e5_dev` is Seeed Studio's board with an STM32WLE5JC. Build its examples in
`examples/stmicro/stm32`:

```sh
zig build -Dexample=WioE5 -Doptimize=ReleaseSmall
```

Program `zig-out/firmware/WioE5_Self_Test.elf` with a debug probe on header J13. A new board is read
protected. The probe has to remove that first, which erases Seeed's AT command firmware for good.

The self-test reports on the USB serial port at 115200 baud and then takes one-letter commands;
`?` lists them. Many programs assert DTR when they open the port, which resets the board like the button
RST. Fit the antenna before running anything that transmits; these examples do not.

The [design doc](../../../docs/design/stm32wle5.md) has the pins and the clock setup.

## stm32 boards that renode supports:

- blue pill (stm32f103)
- nucleo 64 (stm32f103)
- f4 discovery
- f7 discovery
