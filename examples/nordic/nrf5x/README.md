# Nordic nrf5x

HALs and register definitions for nrf5x devices

## Renode supports:

- nrf52840 development kit

## Adafruit Circuit Playground Bluefruit

Build with `zig build -Dexample=circuit_playground -Doptimize=ReleaseSmall`
in this directory, or select an individual example below. Double-tap Reset and
copy the UF2 to the bootloader drive. These images target the S140 v6 layout.

`selftest` and `usb_cdc` start a watchdog that nothing can stop, and it keeps
running when the bootloader loads another image. The examples for this board
service it. An image of your own must call `board.feed_bootloader_fallback()`
regularly, or the watchdog resets it once.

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
| `neopixels` | Turn a color wheel around the ten NeoPixels at a low brightness and count the frames over CDC |
| `selftest` | Run the checks below and repeat the report over CDC |

The `controls` example samples its inputs every millisecond from a timer
interrupt, so a slow USB host delays reports without affecting the sampling. If
more changes are waiting than it can hold, it discards the oldest and counts
them in `missed_changes`.

If a peripheral fails to start, the examples repeat the error over CDC.

The microphone sample counter identifies each DMA buffer. USB backpressure can
drop reports while DMA capture continues. Each report includes the running count
of skipped reports. A DMA overrun stops capture and repeats an error over CDC.
Reset to start another capture. The first reports are missing on purpose: after a
start the samples hold an offset that takes over a second to fade, which would
read as sound.

For the self-test, release both buttons, set the slide switch to its open
position, and leave the light sensor exposed to indoor light. Do this before
resetting the board, and leave it alone until the report arrives. The microphone
test needs no sound: it expects the microphone's own noise in the rising-edge
stereo slot and none in the other, and reports the swing of both. It first waits
for the offset after the start to fade, which `pdm_startup` shows. The LED test
checks GPIO levels. Receiving the report exercises USB CDC.

The NeoPixels flash during the test, and the light sensor watches them.
`neopixels_light` passes when each flash raises the light count and the count
falls again after it. That shows a chain that takes data and light that reaches
the sensor. It does not show that every pixel works or that colors are right, so
watch the ring as well: all pixels flash white four times, then red, green and
blue, then each pixel lights once in turn. Very bright light saturates the sensor
and fails the check. The `INFO` lines have no pass rule.

The external-flash check never erases or programs a sector that holds data. It
looks for a 4 KiB sector that already reads entirely FFh, starting at the end of
the flash, writes and checks a pattern there, then erases the sector and checks
that it reads FFh again. If no sector is blank, it writes nothing and reports
`flash_program` and `flash_erase` as `NOT RUN`, which the pass and fail totals
do not count. A reset or loss of power during the check can leave the pattern
in the sector that was blank.
