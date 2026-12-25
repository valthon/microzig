# XIAO MG24 sleep self-test

Build the standard image from this directory.

```sh
zig build -Dexample=sleep_selftest -Doptimize=ReleaseSmall
```

Flash the image using the [EFR32 port instructions](../../../port/silabs/efr32/README.md).
Detach the debugger for the standard run and open the board's USB serial port
at 115200 baud, 8N1. The timed EM4 checks reset the MCU. Keep the serial
capture open until the final `sleep_selftest` line. Press Reset to recover
the board while an erase request is retrying.

Set `microzig_options.hal.low_power` to enable EM2 and EM4. The XIAO uses
LFXO by default. Declare each wake pin and its input level and pull. Set
`em4 = true` for pins that also wake from reset. Call `hal.power.sleep`
with the deepest permitted mode, an absolute deadline in microseconds, and
a guard with a `ready` method. The method runs with interrupts masked,
so keep it brief. Check the returned reason before sleeping again.
Use EM1 if UART reception must continue. If the watchdog is running,
reserve `hal.power.max_overrun_us` plus feed synchronization and application
time before the earliest feed deadline.

Call `board.quiet_pins()` once to turn off unused board loads. Flush
serial output before sleeping. Use `hal.power.enter_em4` for a timed or a
pin wake that restarts the application, and inspect `hal.power.em4_wake()`
after boot. Choose one `Retained` payload type and version for the image.

Build individual variants by appending `-Dsleep-variant=<name>`. The
recovery variants stop deep sleeping after their retained ten-minute
budget. A power cycle starts a new trial.

| Variant | Board check |
| --- | --- |
| `em4_reset`, `em2_reset` | Get back into a chip that sleeps from its first instruction. The image resets the chip after ten seconds of sleep, in place of a hand on the Reset button. |
| `em2_debug` | Attach a probe while the image is in EM2. |
| `watchdog_em1` | Check that an unfed watchdog resets the MCU in EM1. |
| `watchdog_em2` | Check that an unfed watchdog resets the MCU in EM2. |
| `em4_probe` | With a probe attached, check refusal of timed EM4. |
| `wake_pin` | Wake from EM2 and from EM4 by bridging D0 to GND. |

The [low-power design](../../../docs/design/efr32mg24-low-power.md) describes
the timing contract, wake pin assignments, and current measurements.

The standard image starts with a power-on, a press on Reset or a software
reset, each of which gets the debug window. Keep the serial capture running
through the EM4 restarts. Leave D0 open. Timestamp the
`Time rate start` and `Time rate end` lines on the host and compare their
separation with the elapsed microseconds reported by the second line.

For `em4_reset` and `em2_reset`, flash the image, reset the chip, and check
twelve seconds later that the probe is refused. Then follow the
[recovery steps](../../../port/silabs/efr32/README.md). They have to succeed
the first time that the image resets the chip. Record ten outcomes for each.

`wake_pin` needs D0 to be pulled to GND again and again, by a wire or by an
open-drain output of another board: low for 20 ms or more, then open for 100 ms
or more, at least once a second. The image drives D0 low itself for one check, so
nothing on the wire may drive it high. It has no time limit. Go on while the LED
is on, until it blinks. The image counts only wake-ups from a sleep that a touch
had preceded, so a wire that is loose while the chip is awake is reported as
`No contact` and not as a failure. The last sleep has no time limit: if the
console stays silent, one more touch ends it.

For `em2_debug`, flash and run detached, then attach during the sleep
interval before the escape. Record whether the probe can halt and read the
core registers.

For the UART check, verify that each numbered Drivers UART pair has
a complete before line and a complete after line.
