# Nordic nrf5x

HALs and register definitions for nrf5x devices

## Renode supports:

- nrf52840 development kit

## Adafruit Circuit Playground Bluefruit

Build with `zig build -Dexample=circuit_playground -Doptimize=ReleaseSmall`
in this directory, or select an individual example below. Double-tap Reset and
copy the UF2 to the bootloader drive. These images target the S140 v6 layout.

What an example prints only once, it prints shortly after a terminal has opened
the port. If your terminal does not set DTR, press a key.

| Example suffix after `circuit_playground_bluefruit_` | Operation |
| --- | --- |
| `red_led` | Blink the red D13 LED |
| `usb_cdc` | Run the shared USB CDC example using the board's UART pads |
| `controls` | Report each debounced change of A, B and the grounded slide switch over CDC |
| `analog_sensors` | Report light and thermistor counts and temperature in millidegrees Celsius over CDC |
| `microphone` | Report PDM RMS and peak dBFS for consecutive DMA buffers over CDC |
| `flash_reader` | Send `read` over CDC to identify the flash, enable quad mode and read the first 16 bytes through `QspiFlash`. This example is read-only |

The `controls` example samples its inputs every millisecond from a timer
interrupt, so a slow USB host delays reports without affecting the sampling. If
more changes are waiting than it can hold, it discards the oldest and counts
them in `missed_changes`.

If a peripheral fails to start, `controls`, `analog_sensors` and `microphone`
repeat the error over CDC.

The microphone sample counter identifies each DMA buffer. USB backpressure can
drop reports while DMA capture continues. Each report includes the running count
of skipped reports. A DMA overrun stops capture and repeats an error over CDC.
Reset to start another capture. The first reports are missing on purpose: after a
start the samples hold an offset that takes over a second to fade, which would
read as sound.
