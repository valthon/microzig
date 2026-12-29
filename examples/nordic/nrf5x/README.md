# Nordic nrf5x

HALs and register definitions for nrf5x devices

## Renode supports:

- nrf52840 development kit

## Adafruit Circuit Playground Bluefruit

Build with `zig build -Dexample=circuit_playground -Doptimize=ReleaseSmall`
in this directory, or select an individual example below. Double-tap Reset and
copy the UF2 to the bootloader drive, or load it with
[`uf2-upload`](../../../tools/uf2/README.md#load-a-uf2-file-onto-a-board). These images target the S140 v6 layout.
Opening and closing the serial port of an example at 1200 baud also starts the
bootloader, as on Arduino. `usb_cdc` and `selftest` do that on the line `uf2`
instead, and `red_led` has no serial port.

`selftest` and `usb_cdc` start a watchdog. The Reset button stops it, but it keeps
running when the line `uf2` starts the bootloader, and so in the next image. The
examples for this board service it. An image of your own must call
`board.feed_bootloader_fallback()` regularly, or the watchdog resets it once.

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
| `accelerometer` | Stream the accelerometer through its FIFO and report acceleration in mg, rate, losses, taps and orientation changes over CDC |
| `neopixels` | Turn a color wheel around the ten NeoPixels at a low brightness and count the frames over CDC |
| `speaker` | Play a tune through the speaker when a terminal opens the port and after each key |
| `voice_recorder` | Hold button A to record up to five seconds from the microphone, and release it to hear the recording. Button B plays it again |
| `touch` | Report the raw counts of the touch pads A1 to A6 and TX, and each press and release, over CDC |
| `hardware_probe` | Measure what the datasheets leave open about the accelerometer, the touch pads and the audio output, one step per key over CDC |
| `selftest` | Run the checks below and repeat the report over CDC |

The `controls` example samples its inputs every millisecond from a timer
interrupt, so a slow USB host delays reports without affecting the sampling. If
more changes are waiting than it can hold, it discards the oldest and counts
them in `missed_changes`.

The `accelerometer` example samples at 400 Hz and reports the mean of each
interval. Axes are those of the chip. `rate` is measured against the board's own
clock. Tap the board or turn another side up to see an event. The NeoPixels flash
at each tap, also without a terminal. The example services the sensor while the
host is slow or absent, so `gaps`, `lost` and `unknown_losses` stay at zero.

The `speaker` example toggles the speaker pin at the frequency of each note, which
is loud and clear. Nothing filters the input of the amplifier, so sampled sound,
which needs a PWM carrier, comes with a hiss, also during silence. The amplifier
is on only while the tune plays.

The `voice_recorder` example works without a terminal.
The red LED is on while it records. For the first two seconds after a reset it
does not react to the buttons, because the microphone has to settle. Release A
only after the last word: the last fraction of a second is cut off, and with it
the click of the button. If the recording is full, the LED goes out and playback
waits for the release. Before that the example takes out everything below 300 Hz,
which is mostly breath and rumble, and brings quiet and loud speech to the same
level, within a limit so that a silent room does not turn into noise. After each
playback it reports over CDC the length, the range of the gain and the underruns.
The steady hiss under the recording comes from the amplifier, not from the microphone.

The `touch` example learns each pad's baseline when it starts, so keep your
hands off the pads then. A reading is the discharge time of a pad in ticks of
62.5 ns, eight measurements added up. The thresholds in `touch_pads.zig` fit a
fingertip on this board. A pad that cannot be measured shows the error instead
of a reading, and the others go on.
`PadLow` is a pad that the internal pull-up of about 13 kΩ cannot hold high, far
less than its 1 MΩ to ground. `EdgeMissed` is a pad that fell without the chip's
edge detector noticing, so its discharge time is unknown.

If a peripheral fails to start, the examples repeat the error over CDC.

The `hardware_probe` prints a menu when a terminal opens the port, after each
step, and for Enter or space. Nothing in it passes or fails: it prints raw
readings and what they suggest. The
[accelerometer](../../../docs/design/lis3dh.md) and
[audio and touch](../../../docs/design/nrf52840-pwm-audio-touch.md) designs give
the results so far.
Steps 1 to 6 and `t` need a board at rest and nobody near it; `a` runs them all,
and they go on if the connection drops. `p` prints all results since the start
again. The menu starts with the reset causes from `RESETREAS`, which add up until
a program clears them, as the probe does when it starts. Then comes what the
connection has been through: how often a host configured the board, how often the
port was closed, and how many lines the host did not take. Result lines among them
are still in `p`. The other steps say on lines that start with `>>>` what to do and
which key press they wait for. Step 9 needs a clip lead. Connect it only when the
step asks for it: before that the pad may be driven low.

Step `t` prints what each pad does without a finger, and one word for it. On the
second line of a pad, `min_ns` and `max_ns` are the time a charged pad takes to
read low when software watches the pin, first without a pull and then with the
internal pull-up of about 13 kΩ. A fall as short as `first_look_ns` may be faster
still. With 1 MΩ to ground the fall takes microseconds, and the pull-up holds the
pad high. `loaded` is a pad that falls within a microsecond or stays low against
the pull-up. The input limits of 0.3 and 0.7 VDD make that roughly less than 30 kΩ
if it stays low and more than 6 kΩ if the pull-up holds it high. `charged=0` means
that even driving the pad does not bring it high, as with a short.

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

Keep the board still for the accelerometer checks, in any position. They run the
chip's own self-test, compare the mean acceleration with gravity, and stream at
three rates without losing a frame. One check leaves the FIFO alone until it
overflows and expects the loss to be reported and the stream to recover.
`accel_resting_face` reports whether the side that faces up gives an orientation
event at each start, and fails only if an event names another side. For
`accel_tap` and `accel_fall` the chip's self-test moves the output four times:
each time must give one tap, or at least one fall, next to the wake-ups that it
causes. `accel_ringing` moves it three times in quick succession, which must give
one tap. `accel_fall` uses a threshold above one g and needs the board flat,
component side up: `longest` is the longest fall in frames, and below 4 the check
only shows that no fall was reported.

The NeoPixels flash during the test, and the light sensor watches them.
`neopixels_light` passes when each flash raises the light count and the count
falls again after it. That shows a chain that takes data and light that reaches
the sensor. It does not show that every pixel works or that colors are right, so
watch the ring as well: all pixels flash white four times, then red, green and
blue, then each pixel lights once in turn. Very bright light saturates the sensor
and fails the check. The `INFO` lines have no pass rule.

The speaker plays short tones, and the microphone listens. Keep the room quiet
and the speaker uncovered. `speaker_first_tone` and `speaker_second_tone` pass
when each of two frequencies stands out from silence and from the other one, so
they show sound at the right pitch, not its quality. `speaker_load` counts the
buffers played while the pixels, the light sensor and the accelerometer are busy.
Its reference is the same crystal, so it finds gaps, not an inaccurate crystal.
`speaker_resync` holds the audio interrupt back for more than two buffers. The
driver must count one resynchronization, and the rest of the first tone and then
the second one must still be heard. A short stutter there is expected.

Nothing may touch the pads during `touch_untouched`, which includes a hand near
them. It passes when every pad discharges in time and its readings vary by less
than the release threshold. It does not show that a finger is noticed. A pad that
cannot be measured fails as `touch_read` with the pad's name and the error.

The external-flash check never erases or programs a sector that holds data. It
looks for a 4 KiB sector that already reads entirely FFh, starting at the end of
the flash, writes and checks a pattern there, then erases the sector and checks
that it reads FFh again. If no sector is blank, it writes nothing and reports
`flash_program` and `flash_erase` as `NOT RUN`, which the pass and fail totals
do not count. A reset or loss of power during the check can leave the pattern
in the sector that was blank.
