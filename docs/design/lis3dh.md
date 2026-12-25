# LIS3DH accelerometer

Covers: drivers/src/sensor/LIS3DH.zig, drivers/src/base/IMU.zig, drivers/src/root.zig

## Purpose

`drivers.sensor.LIS3DH` implements [`drivers.base.IMU`](imu.md) for ST's three-axis
accelerometer: FIFO streaming with loss accounting and host timestamps, polled frames, tap,
free-fall, wake-up and orientation events, temperature change and the datasheet self-test. It is
the first chip behind that interface with no gyroscope, so this design also states what the
interface means for one. It is an I²C driver and uses no port code; the chip's SPI port, its
three auxiliary ADC inputs, activity/inactivity power switching and INT2 are left out.

Citations are to the LIS3DH datasheet, DocID17530 Rev 2 (DS), and application note AN3308 Rev 3
(AN). What is not cited here follows `imu.md`.

## Code map

- `drivers/src/sensor/LIS3DH.zig:Stream(decode_frames)`: the driver, with `create`, `imu`, and
  the chip API `self_test`.
- `drivers/src/base/IMU.zig`: the interface changes below.
- `drivers/src/imu/time_sync.zig:ChipClock`: host time from the frame count, reused unchanged.

## Interface changes

| Change | Producers | Readers | Effect |
| --- | --- | --- | --- |
| `start(.{ .stream = true })` rejects "a sensor the chip has is off" instead of "either sensor off". A chip with no gyroscope (`gyro_ranges_dps` empty) streams with `gyro_range_dps` null | `LSM6DS3TR_C`, `MPU_6050`, `ICM_20948`: both sensors exist, so their check and behavior do not change. `LIS3DH`: accelerometer on. `TestDevice`: follows its capabilities | `imu_stream.zig`, `selftest/sense.zig`: configure both sensors on a chip that has both | a consumer can stream from an accelerometer alone |
| `configure` with `gyro_range_dps` set and `gyro_ranges_dps` empty is `InvalidConfig`; frames from such a chip have `flags.gyro` false and `gyro` zero, and `Applied.gyro_range_dps` is null | `LIS3DH`, `TestDevice` | a consumer that needs rotation rates (attitude fusion) checks `Applied.gyro_range_dps` once after `configure` and refuses null | already implied by "a range not in `Capabilities`"; now stated and tested |
| `Capabilities.temperature: Temperature = .absolute`, `Temperature = enum { none, relative, absolute }`. `read_temperature` on a `relative` chip returns milli-°C whose differences are meaningful and whose offset is not; on `none` it returns `InvalidConfig` | the three existing drivers and `TestDevice` keep the default | no reader in the tree | a consumer can tell a thermometer from a drift indicator |
| `EventConfig.double_tap_gap_ms`: comment only. It is the length of the window for recognizing the second tap, which opens when `tap_quiet_ms` ends (LIS3DH: AN §8.3.6; LSM6DS3TR-C: AN5130 Rev 1 §5.5.3) | `LSM6DS3TR_C` (`DUR` of `INT_DUR2`), `LIS3DH` (`TIME_WINDOW`) | none in the tree | one meaning on both chips; what a chip makes of a crossing that begins in the quiet time is its own, and stays in its tables |
| `TestDevice.gyro_ranges: []const u16 = &.{250}` | `TestDevice` | its tests | consumers are testable against a chip with no gyroscope |

`Frame` keeps its size and its gyroscope field: a narrower frame type would split every consumer
of the interface to save bytes on one kind of chip.

## Invariants

- Everything `imu.md` says of a chip with no timestamp and no position marker applies, except
  where the tables below replace it. In particular: no bus access from `interrupt`, one loss
  decision, retained accounting before the next transfer, an unknown loss is null.
- A multi-byte transfer sets bit 7 of the register address (DS §6.1.1). A FIFO burst starts at
  `OUT_X_L` and is a whole number of six-byte frames; the address rolls from 2Dh back to 28h
  (AN §9.5).
- Reserved registers are never written, and `CTRL_REG0` bits 0 to 6 are never changed (DS §8.6).
- Low-power and high-resolution mode bits (`LPen`, `HR`) are never both set (AN §3).
- No streamed frame comes from a pass during which the FIFO could have filled (overwrite guard). A
  polled frame is never older than the newest sample at the time of the call. Both hold whichever
  of the two overwrite behaviors under "FIFO pass" the chip has.
- Every register the driver relies on is written by `init`: the chip has no software reset that
  restores defaults (`BOOT` reloads trim values, DS §8.12). That includes `ACT_THS` and `ACT_DUR`
  = 0: a threshold left by earlier firmware would drop the chip to 10 Hz low-power mode with the
  configuration registers unchanged (AN §10).
- Every published sample comes from the FIFO, in `sampling` too. The output registers are never
  read directly except by `self_test`: BDU protects one axis at a time (DS §8.11), so a direct read
  can mix two conversions, while a FIFO entry is one sample set.
- `FIFO_EN` (`CTRL_REG5`) is set whenever the sensor runs for a caller and clear in `idle`. In bypass
  with it set the output registers are frozen (AN §9.2.1, §9.3.1), so `self_test` needs it clear,
  and stream mode without it collects nothing.
- Sample and temperature data are published only after a register read that follows it has proved the
  chip still holds its configuration. A chip that restarted answers with reset values, which are
  otherwise plausible.
- `free_fall`, `wake_up` and `orientation` share two interrupt generators, so `configure_events`
  accepts at most two of the three. As on the LSM6DS3TR-C it rejects single and double tap
  together.

## Design tables

Rows only where this chip differs from the MPU-6050 tables in `imu.md`
or `imu.md`'s common tables.

### Phases

| Phase | Hardware state | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `off` | unknown or powered down | initial, `deinit` | `init` | foreground |
| `idle` | `ODR` = 0 (power-down), FIFO in bypass and `FIFO_EN` clear, interrupts routed nowhere | `init`, `stop` | `start`, `deinit`, bus fault | foreground |
| `sampling` | converting, `FIFO_EN` set and the FIFO in stream mode with nothing routed from it, enabled events routed to INT1 and latched | `start(.{ .stream = false })` | `stop`, `deinit`, bus fault, power loss | foreground |
| `streaming` | as `sampling`, plus the watermark (data ready for a batch of one) and overrun routed to INT1 | `start(.{ .stream = true })` | `stop`, `deinit`, bus fault, power loss | foreground |
| `faulted` | unknown | any bus error, power loss, `self_test` timeout, no frame within the `read_frame` wait | `init`, `deinit` | foreground |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| IRQ generation and serviced generation | ISR increments IRQ generation, foreground acknowledges a snapshot in `service` | foreground and ISR | single writer per counter, aligned word accesses, which are atomic on 32-bit cores, the only ones the driver compiles for (Armv6-M: DDI 0419 §A3.5.1) |
| `phase`, `applied`, encoded registers, event configuration | foreground | foreground | none |
| event slots, one per event kind, and `dropped_events` | foreground (`service`, `stop`) | foreground (`next_event`) | none |
| `consumed`, startup discard count, `ChipClock`, retained loss and error | foreground | foreground | none |
| FIFO | hardware writes and, when full, overwrites the oldest; foreground reads | foreground | overwrite guard |

### Events × phases

| Event | `idle` | `sampling` | `streaming` | Cleared by |
| --- | --- | --- | --- | --- |
| INT1 rises | sets `irq`; the next `service` clears it | sets `irq`; `service` reads the event sources that can explain it | sets `irq`; `service` reads the FIFO, then, once that is drained, the event sources that can explain an INT1 that is still high | the source going low |
| INT1 still high at the end of `service` (a source set during the pass, or one that holds an event whose sample is not over) | n/a | `more` = true, since the line gives no new edge. After an event that is up to one sample period | same | the next `service` |
| Watermark reached | impossible | impossible | returned by this call, up to one batch | draining below the watermark (AN §9.4) |
| FIFO full before the read (`OVRN_FIFO`) or possibly full before the burst ended (overwrite guard) | impossible | not a loss, but the last frame of a full FIFO can be an old one: `read_frame` resets the FIFO, and one that found it full waits for a new frame (see its row below) | the pass is discarded, unknown loss, FIFO reset, clock rebased; the next frame carries `gap_before` | FIFO reset |
| Event latched | possible after `stop`'s last read: on the board an enabled generator can go on latching in power-down (Evidence). `start` clears the sources before it arms them, so the event is dropped with the session it belongs to | queued from its source register, once: the chip sets the source again until the sample that caused the event is over, so the driver reads it a second time and takes a source that is still set, and stays set until some later `service`, for the same event | same | reading the source register after that sample (DS §8.22, §8.26; AN §8.3.2; Evidence) |
| Event latched between the first source read of `stop` and power-down | n/a | queued by the read right after the power-down write, before any FIFO write can fail | same | that read |
| Power loss | found by the next `init` | `CTRL_REG1` no longer holds the written value: `faulted` | `FIFO_CTRL_REG` no longer holds the written value: `faulted` | `init` |
| Bus error at any step | `faulted` | `faulted`; events already read stay queued | same, and a FIFO span already consumed is an unknown loss | `init` |
| Frame index wrap | n/a | n/a | unwrapped against the host clock as in `imu.md` | n/a |

### Entry points × phases

`off`, `faulted` and `Busy` results are those of `imu.md`'s table.

| Call | Behavior in the phase where it runs |
| --- | --- |
| `init` | `WHO_AM_I` = 33h (else `NotFound`); write `BOOT`; wait 5 ms, bounded (AN §4; DS §7 for the time); write `CTRL_REG1` to `CTRL_REG6`, `FIFO_CTRL_REG`, `INT1_CFG`, `INT2_CFG`, `CLICK_CFG`, `TEMP_CFG_REG`, `ACT_THS` and `ACT_DUR` and associated thresholds and timing registers to their idle values; read `CTRL_REG1` and `CTRL_REG4` back (else `Faulted`); read every source register; to `idle` |
| `configure` | validates rate, range, bandwidth and bus budget and encodes; re-encodes the stored events; writes nothing to the chip until `start` |
| `configure_events` | validates and encodes, as `imu.md`'s argument rules |
| `start` | writes thresholds and durations while powered down, with every generator and the click engine still disabled; `CTRL_REG2` (high-pass filter) and the latch bits of `CTRL_REG5`; `CTRL_REG4`; `CTRL_REG1` with the rate, which starts conversion; waits the settle time; reads `REFERENCE` to zero the high-pass filter (AN §4.3.1.1); reads and discards the three sources, which can hold an event from the end of the previous session; only now writes `INT1_CFG`, `INT2_CFG` and `CLICK_CFG`, so nothing from before the filter settled can latch, and a board already resting on a face reports it as the first orientation event of every session, which latches after the discarding reads (Evidence); routes INT1; sets `FIFO_EN` and writes `FIFO_CTRL_REG` to bypass and then to stream; for streaming, with the watermark, and routes the FIFO sources. Last, it reads `TEMP_CFG_REG` to `CTRL_REG5` back in one burst: a chip that restarted anywhere since `init` holds reset values there, and the driver goes to `faulted`. The wait is the settle time in the timing budget |
| `stop` | reads and queues the enabled sources; sets `ODR` = 0; reads and queues them again. AN §3.1 says the outputs stop updating in power-down, but on the board an enabled generator can latch again and again while its condition holds, so an event can still latch after this read; the next `start` drops it. Only then `stop` routes INT1 nowhere, writes the FIFO to bypass and clears `FIFO_EN`. Last, it disables both generators and the click engine before returning to `idle`. A failure at any step leaves every event read so far queued, and one that latched on entry has been read before the chip is powered down. FIFO contents are discarded under the stop contract |
| `service` in `sampling` | clears `irq`; reads `CTRL_REG1` (power loss); the event reads below; reads the INT1 pin if wired |
| `service` in `streaming` | clears `irq`; the FIFO pass below; if that drained the FIFO, the event reads below; reads the INT1 pin if wired. A FIFO that is not drained can itself hold INT1 high, so its events wait for the next call, which `more` asks for. Right after `start` with a batch of one, data ready can hold INT1 high before the first frame, and `more` stays true for up to one sample period |
| `read_frame` | `sampling` only. Steps 1 and 5 of the FIFO pass around a read of every whole frame the level shows, in bursts, keeping only the last: the newest at the level read, or a newer one that replaced it meanwhile. Level 0: `NotReady`. A full FIFO, which a caller finds that polls about every 32 sample periods or less often: nothing is read, the FIFO is reset as for an overflow, and the call waits for the first frame it may return, so the frame was sampled during the call. The wait is in the timing budget; it sleeps between level reads, each of which also reads `FIFO_CTRL_REG` (power loss). No frame within the bound: `Timeout`, and the driver is `faulted`. A FIFO that fills again during the wait, because the host was held for that long, is reset once more and the call returns `NotReady`. If the overwrite guard says the FIFO could have filled during the read, the frame is still returned, being no older than the level read, and the FIFO is reset so that the next call cannot be handed an old one. The first frame after `start` or a reset is never returned, so a frame is ready about two sample periods later; until then a call that did not itself find the FIFO full returns `NotReady`. No clock pair, no loss accounting. Stamped after the read. Waits only after a full FIFO; the most it reads is 31 frames |
| `read_temperature` | `sampling` and `streaming`: `OUT_ADC3` in one burst, then `CTRL_REG1` (power loss). `NotReady` for the first two slow-side sample periods after `start` |
| `self_test` | `idle` only; sequence below |

### FIFO pass

1. Read the host clock `t_a`, then `FIFO_CTRL_REG` and `FIFO_SRC_REG` in one two-byte burst, then
   `t_b`. The first byte proves the chip kept its configuration. The second gives the level
   `FSS`. With `FSS` = 0 the pass ends here, `drained`, and takes no clock pair: there is no newest
   frame to time. `OVRN_FIFO` set means 32 unread frames, since `FSS` reads 31 for both 31 and 32
   (AN Table 40).
2. `OVRN_FIFO` set: overflow. A full FIFO in stream mode replaces its oldest frame with each new
   one, and nothing says whether that has happened yet. AN describes the effect in two ways: the
   read position moves on to the next oldest frame (§9.1, Table 36), or the new frame lands in the
   slot to be read next and the read position stays (§9.3.3, Figure 28), so that reading returns the
   newest frames first and old ones after them. The board behaves as §9.1 says. The driver depends
   on neither: once the FIFO has filled it resets it.
3. Take the clock pair `(consumed + FSS − 1, t_a, t_b)` by `ChipClock.frame_pair`, retrying the
   status read up to four times when the bracket is too wide.
4. Read `min(FSS, batch_frames)` frames in bursts, each within the adapter's largest read, then
   read the host clock `t_c`.
5. Read `FIFO_CTRL_REG` once more. A chip that lost power after step 1 answers with its reset value,
   and its data registers with reset values too: `faulted`, nothing published.
6. **Overwrite guard.** The FIFO could have filled during the pass when
   `FSS + floor((t_c − t_a) × fast rate) + 1 ≥ 32`. That is an overflow too: a frame that
   replaces the oldest while the host is between steps 1 and 4 breaks the order of the frames read,
   under either description in step 2, and leaves `OVRN_FIFO` clear, because the first read clears
   it (AN §9.2.3).
7. Publish as `imu.md` does for a frame-count stream: startup discard, slew, `gap_before`.

An overflow discards the pass, writes `FIFO_CTRL_REG` to bypass and back to stream with
`FIFO_EN` still set (AN §9.3.1: bypass empties the FIFO), restarts the index and rebases the clock.
It ends with the same read-back as `start`, because it has just rewritten the register that step 1
relies on to notice a restart.

FIFO mode (stop when full) would keep the oldest frames intact and need no guard. It is not used
because the chip then collects nothing until it has passed through bypass (AN §9.3.2), so every
slow consumer would lose a stretch of data where stream mode loses none.

### Event reads

A read of an event source makes the chip start again with the event that the source would report
next: a generator counts its duration from zero, and the click engine forgets a tap in progress
(Evidence). A driver that read the sources in every `service` would suppress the falls and taps it
looks for. So the driver reads a source only when INT1 is high for an event, and one source after the
other only until INT1 is explained:

1. The generator for `wake_up`, then the one for `orientation`, then the one for `free_fall`, then
   the click engine. A turn, a fall and a tap take several samples, and what causes them can also
   set a wake-up, again and again. With the wake-up read first, INT1 is explained and the others
   keep their counts. A read of the orientation source for a tap or a fall restarts the count of a
   face, so the face is reported that much later. A wake-up that needs a duration of its own is
   delayed by a face in the same way.
2. Before each read, the INT1 pin. Low: every event has been read. While streaming, high can also mean
   the watermark, an overrun or data ready, which a sample can set again during a pass, and which the
   watermark keeps until the level falls below it. So `FIFO_SRC_REG` is read after the pin. A FIFO
   source stays set until frames are read, so one that is clear then did not hold INT1 high, and an
   event did. If one is set, the event reads wait for the next `service`, after its FIFO pass. For a
   batch of one, any frame in the FIFO counts, and so does the time up to the first frame after
   `start` or a FIFO reset, when data ready can be set with the FIFO still empty.
3. After each read that finds an event, a second read. If the source is set again, INT1 stays high
   for that reason, and the sources that follow wait for a later `service`. INT1 low ends that: the
   next time the source is set is a new event.

Nothing here waits for time to pass. The chip's duration registers do all the holding, and when a
source sets, INT1 rises. So a caller may call `service` only after an interrupt and while the last
call returned `more`, and no event stays behind. A tap that the driver drops (below) is read like
any other, so INT1 does not stay high without `more`. `stop` reads every enabled source, since no
event can follow.

Without INT1 nothing tells the driver when to read, so it offers no events:
`Capabilities.events` is empty and `configure_events` rejects any.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| I²C clock | 400 kHz max | DS §2.4.2 | `InvalidConfig` above it |
| Rates | 1, 10, 25, 50, 100, 200, 400 Hz, 1.344 kHz | DS Table 31 | `rates_mhz`. The 1.6 and 5.376 kHz rates exist only in the eight-bit mode, and 5.376 kHz does not fit half of a 400 kHz bus |
| Bandwidth | rate / 9 in high-resolution mode, rate / 2 in normal mode | DS Table 10 | `bandwidth_mhz` null: rate / 2, the half-rate rule of `imu.md` (see "Bandwidth" below). A value selects the widest of the two at or below it; `Applied` reports it |
| Scale | 1, 2, 4, 12 mg per 12-bit digit at ±2, ±4, ±8, ±16 g; samples are left-justified, so a count is a sixteenth of that in either mode | DS Table 4, AN §4.2 | `accel_ng_per_lsb`: 62,500, 125,000, 250,000, 750,000 |
| Settle time | the longer of the turn-on time (7 sample periods in high-resolution mode, 1.6 ms in normal mode) and the mode-change time (7 periods and 1 period), at the slow-side rate | DS Tables 10 and 11 | `start` waits it, then arms events and starts the FIFO; the first frame is dropped |
| Rate tolerance | not stated in DS or AN | none | ±10% policy margin on both sides, as the MPU-6050. The chip on the board stays within 2% at every rate |
| FIFO | 32 frames, `max_batch_frames` 16 | DS §3.6, §5.1 | admission, deadline |
| Watermark | for a batch of two or more, `FTH = batch_frames − 1`: the flag sets when `FSS > FTH` and clears when `FSS < FTH`. DS §5.1's wording would set it one frame earlier, which costs a wake and loses nothing | AN §9.4 | `start` |
| Batch of one | the watermark has no documented clearing level at `FTH` = 0, so data ready (`I1_ZYXDA`) is routed instead; reading the frame clears it. ST describes that for direct reads; on the board it holds through the FIFO, while a watermark of 0 leaves INT1 high after the FIFO is empty | AN §4.1.2, §9.4 | `start` |
| Wire time of a pass | status and clock pair at most 4 × 5 bytes, bursts 6 per frame plus 3 each, the last configuration check 4, 4 for each of the three event sources whether enabled or not, since `configure_events` can follow `configure`, reset 15 (two three-byte writes and a nine-byte read); nine clocks a byte, rounded per transfer. A pass with events adds a read of `FIFO_SRC_REG` and a second read of each source, and the 3-byte write after an orientation | arithmetic | admission: without the event part at most half a batch period at the fast-side rate, and with it and the 1,730 µs scheduling allowance one batch period |
| `read_frame` transaction | no limit on a bus that drains 32 frames faster than the chip fills them: a slower transfer makes the frame older, not wrong | FIFO invariant | none |
| `read_frame` wait after a full FIFO | normally about two sample periods, since the first frame after the reset is dropped. Bound: three slow-side periods from the reset, then one last level read, which one sleep of a quarter period and the bus time can delay. At 1 Hz that is up to about 3.6 s, at 1.344 kHz about 2.7 ms, plus bus time. The caller has been away for about 32 periods or more. Events stay latched during the wait, so the next `service` reports them later by as much | arithmetic from the ±10% margin | `read_frame`: `Timeout` past the bound |
| `service_deadline_us` | `(29 − batch_frames)` fast-side periods less twice the sum of a full pass's wire time, events included, and the 1,730 µs scheduling allowance, since both the pass before the wait and the pass after it can be preempted once between the level read and the end of the burst; `configure` rejects a result that is not positive. On a 400 kHz bus, with or without a pin, 1.344 kHz admits batches of 7 to 13 only, 400 Hz batches of 2 to 16, and the lower rates every batch | overwrite guard: over a pass, the no-pin wait and the next pass, `T` long in all, at most `floor(T × fast rate) + 2` frames arrive since the first level read, and the guard passes up to 31 | `Applied` |
| No-pin service period | `batch_frames` fast-side periods plus the deadline | `imu.md` | consumers with `interrupt` false |

With a pin, one wake drains one batch, so the per-sample admission bound of the MPU-6050 does not
apply. Admission is otherwise the same with and without a pin: a small batch at a high rate fails
because a pass and its scheduling allowance outlast the batch period, a large one because no
positive deadline is left.

### Bandwidth

A tap is a few spikes of a few milliseconds each. At 400 Hz, the lowest rate that AN §8 recommends
for taps, rate / 9 is 44 Hz, which flattens the spikes of a tap on a table too far to be found;
rate / 2 keeps them (Evidence). So the wide filter is the default, and it costs this:

- Resolution: nothing. Normal mode has ten bits and high-resolution mode twelve (DS Table 10), but
  every sample comes from the FIFO, which keeps ten: DS §3.6 calls it a 10-bit FIFO, and the board
  agrees, although AN §9.1 says the resolution of its data depends on the power mode. The driver
  promises ten; the scale is the same either way.
- Noise: about twice as much. DS Table 4 gives 220 µg/√Hz, for high-resolution mode only. If it
  holds in normal mode too, and with the 3 dB bandwidth taken as the noise bandwidth, that is 3.1 mg
  instead of 1.5 mg RMS at 400 Hz and 5.7 mg instead of 2.7 mg at 1.344 kHz. One ten-bit digit is
  4 mg at ±2 g.
- Aliasing: more of what lies above half the rate remains.
- Current: nothing (DS Table 12). The settle time is shorter.

A consumer that wants the quieter signal and no taps asks for `bandwidth_mhz` = rate / 9.

### Motion events

| Event | Hardware | Encoding |
| --- | --- | --- |
| `single_tap`, `double_tap` | the click engine on all three axes, high-pass filtered (`HPCLICK`), latched (`LIR_CLICK`) | threshold in full-scale / 128 steps (AN §8.3.3); `tap_shock_ms` to `TIME_LIMIT`, `tap_quiet_ms` to `TIME_LATENCY`, `double_tap_gap_ms` to `TIME_WINDOW`, one step per sample period (AN §8.3.4 to §8.3.6). Axis and sign from `CLICK_SRC`. A crossing that begins in the quiet time and outlasts it can count as the second tap (AN §8.2). The driver keeps the quiet time as well (below) |
| `free_fall` | one generator, AND of the three "low" conditions (`95h`, AN §6.4), unfiltered | threshold and duration, see "Choosing a fall" below |
| `wake_up` | one generator, OR of the three "high" conditions (`2Ah`), high-pass filtered (AN §6.3.3) | threshold and duration; axes from the source register |
| `orientation` | one generator in 6D position mode on six directions (`FFh`, DS §8.21), unfiltered. When a face has been reported, its direction bit is cleared until another one has been, so a board at rest sets nothing | duration: 50 ms, rounded up to samples at the fast-side rate, which is 1 sample at 1 Hz and 74 at 1.344 kHz. A tap or a shake can pass the threshold of another face for a few milliseconds (Evidence), and with a duration of zero one sample is enough. The chip counts: a read of the source and the write that clears the direction bit start the count again, which delays the next face and loses none that lasts. A face that is up at `start` is held for as long. Threshold = sin(`orientation_threshold_deg`) × 1 g, for 50 to 70 degrees, rounded down to a step. Outside that range it is `InvalidConfig`: from 80 degrees the margin to 1 g is smaller than the chip's typical 40 mg offset (DS Table 4), so a face at rest might never pass, and below 45 two faces could hold at rest; the face from the source register. In motion the source can show no direction or two. Neither is an event, and the next known face sets the source again |

- Thresholds are seven bits of 16, 32, 62 or 186 mg at ±2, ±4, ±8 or ±16 g (DS §8.23, §8.27),
  durations seven bits of one sample period. Rounding (orientation excepted), limits and staging
  follow `imu.md`.
- The first enabled of `free_fall`, `orientation`, `wake_up` takes generator 1, the second
  generator 2; both are latched (`LIR_INT1`, `LIR_INT2`) and routed to INT1 beside the click
  engine, so one wire carries everything.
- Tilt, step and significant motion are not offered: the chip has none.
- 6D movement mode (`7Fh`, AN §7.1) would need no masking, but its event is over with the sample that
  changed the face, and a source set again after a read cannot be told from a second turn.
- A fall or a movement that lasts is reported again each time the chip recognizes it, not more often
  than every few samples. A tap is reported once in the quiet time, a turn once.
- `INT1_SRC` and `INT2_SRC` clear on read and the read is one byte, so an event is either in the
  byte or still latched.

### Choosing a fall

The part of a short drop in which all axes read near zero can be far shorter than the fall (Evidence):
a board released at an edge can turn, and a cable can pull on it. A duration that fits the height of
the drop then misses it. For drops of about 10 cm, 450 mg for 20 ms suits better than the
350 mg for 30 ms of AN §6.4.

The threshold has to stay below 1 g / √3 = 577 mg, less the chip's offset: a board at rest on a corner
shows no more than that on any axis, and would be falling for ever.

### Quiet time after a tap

A tap rings, and every crossing of the threshold is a tap to the click engine. `TIME_LATENCY` is
there to hide them, but the read of `CLICK_SRC` that reports the tap starts the engine again and so
ends the latency (Evidence). So the driver keeps the time too. When it reports a tap, single or
double, it notes the host time from just before that read, and it drops every tap whose read starts
less than `tap_quiet_ms` later. They are the same tap, so `dropped_events` does not count them. A
dropped tap does not extend the time. `start` clears it, so it ends with the session. With
`tap_quiet_ms` 0 nothing is dropped.

The register still does its part: it spaces the two taps of a double tap, and it hides the ringing
until the read. It is rounded up at the fast-side rate, so the second tap of a pair comes at least
`tap_quiet_ms` after the first. A pair that starts after a read therefore never ends within the
quiet time that the read began, and no new double tap is dropped.

Limits:

- The time runs from the read, not from the tap. When `service` is late, a new tap can be dropped
  for that much longer than `tap_quiet_ms` after the first one. Ringing that is first read after the
  quiet time counts as a new tap.
- Ringing that lasts longer than `tap_quiet_ms` gives another event. A board in the hand rings for
  longer than one on a table (Evidence).
- Reading a dropped tap restarts the engine as well, so a new tap in progress at that moment is
  lost.
- After a double tap, the ringing can count as the first tap of a new pair. A single tap within its
  window is then reported as a second double tap.

### Self-test

DS §3.2.2 and AN §12, from `idle`, every wait bounded: normal mode, ±2 g, 50 Hz, BDU
(`CTRL_REG4` = 80h); wait 90 ms; discard one sample, average five on `ZYXDA`, each within three slow-side
periods or `Timeout`; set self-test 0 (`CTRL_REG4` = 82h); wait 90 ms; the same average. Each axis
passes when the absolute change is 17 to 360 ten-bit digits (DS Table 4). The driver returns
each axis's change and verdict, then powers down.

### Temperature

`TEMP_CFG_REG` = C0h with BDU set routes the sensor to ADC channel 3 (AN §11). Its nominal
sensitivity is one degree per high-byte count, with an unspecified offset (DS Table 5).
`Capabilities.temperature` is `relative`. The driver converts `raw / 256 + 25` °C to milli-°C using
the signed word, preserving any fractional bits supplied by the chip.
This uses the [ST reference conversion](https://github.com/STMicroelectronics/lis3dh-pid).

## Prior art

- `drivers/src/sensor/MPU_6050.zig:Stream` and `imu.md` (chips without a timestamp): the frame
  clock, the single loss decision, retained reports, admission arithmetic and startup discard are
  reused. Different here: a real watermark, so a wake is a batch; a FIFO that overwrites whole
  frames, so the guard is on time and level instead of byte count; and no alignment to lose.
- `drivers/src/sensor/LSM6DS3TR_C.zig:Stream`: level pin check after a pass, latched event slots,
  re-encoding of events per range and rate, one tap kind at a time.
- Linux `st_accel` and Zephyr `lis2dh`: one interrupt generator for motion, data ready for
  samples, no use of the FIFO. Zephyr drops the rate and flushes before enabling data ready
  because the line can already be high; the pin check after service covers that.
- ST's `lis3dh_reg` driver: register access only. Its temperature conversion is reused.

## Shared patterns

- [Inertial measurement units](imu.md): interface contracts, frame clock, loss accounting.
- [Base driver interfaces](base-interfaces.md): `I2C_Device`, `Digital_IO`, `ClockDevice`.

## Evidence

### Host tests

The [register model](../../drivers/src/sensor/LIS3DH_test.zig) advances the sample clock during bus
transfers and models both FIFO overwrite behaviors, FIFO_EN, bypass, latched sources, 6D positions
held for a duration, the click engine with its time limit, latency and window, what a read of a
source restarts, how a source is set again after it, and chip restart. Test names below omit the
shared `LIS3DH` prefix.

| Evidence | Test |
| --- | --- |
| All rate, range, bandwidth and scale encodings, including the 1.344 kHz ODR code and the default bandwidth | `rate, range, bandwidth and scale encodings` |
| Under both overwrite behaviors: empty, 31, 32 and overrun, a stall that fills the FIFO during a burst, unknown loss and the next frame's gap | `empty, 31 and full FIFO with a mid-pass overwrite and one retained gap` |
| Loss before the first delivered frame sets no `gap_before` | `loss before the first delivered frame leaves that frame without a gap` |
| The batches admitted at each rate on a 400 kHz bus, with and without a pin | `batches admitted at each rate on a 400 kHz bus` |
| The service deadline with a stall in both passes, with and without a pin | `service deadline tolerates a stall in each pass` |
| Activity detection cleared at handoff, streaming followed by polling and the self-test, self-test bounds and readiness timeout | `activity handoff, streaming to polling and self-test` |
| Under both overwrite behaviors: coherent polled reads at every rate at 50 kHz; a current frame for every poll at gaps on both sides of a full FIFO, at every rate and at the slow, nominal and fast chip rate; the bound on the wait; no old frame after a FIFO that filled during a read | `polled sample sets at every rate on a 50 kHz bus`, `every slow poll returns a current frame at every rate and chip speed`, `polled wait for a frame is bounded`, `polled reads stay current after the FIFO fills during a read` |
| Orientation at every accepted range and angle with 40 mg of offset, including a stationary face through startup | `6D position at every angle and range with offset`, `a board on a face through start reports it once` |
| All three sources fit after late event configuration | `admission reserves all three sources enabled after configure` |
| Restarts before each transfer and during settle or recovery | `reset before each start, FIFO pass, recovery, poll and temperature transfer`, `restart during the start settle wait`, `restart during FIFO recovery` |
| A source latched during start, service, or stop, including a failed stop with a source already latched | `event sources latch during start, service and stop`, `start drops sources latched after the last read of stop and keeps the first face`, `bus failure at each init, start, streaming, recovery, poll and stop transfer` |
| One event for one tap however often its source is read, and the next tap not hidden by it | `a tap is one event however often it is read in its sample`, `a tap read after its sample does not hide the next one` |
| Falls, taps and turns not suppressed by reads: a fall longer than a batch while streaming, and a tap, a fall and a turn that also cause wake-ups | `free fall longer than a batch is found while streaming`, `a tap or a fall is found beside the wake-ups it causes`, `a face is found beside wake-ups that go on` |
| The ringing of a tap reported once and not counted as dropped, the quiet time from a late read, none at 0 ms or in a new session, and ringing that `stop` reads | `a tap that rings is one event for the quiet time`, `the quiet time runs from a late read`, `without a quiet time every tap of the chip is an event`, `a new session has no quiet time`, `stop does not report the ringing of a tap` |
| A face held for the duration at every rate, and a shorter one on another axis not reported, at start or later | `a face holds for at least 50 ms and one sample at every rate`, `a tap beside the face at rest is no turn` |
| Events only, for a caller that serves INT1 edges and follows `more`: a face and a double tap after a single interrupt, and INT1 never left high without `more` | `a face that has held needs one interrupt`, `double taps in a row reach a caller that follows more` |
| A tap found however late the service comes and whichever FIFO source shares INT1 | `a FIFO source on INT1 does not lose a tap, however late the service` |
| No events without INT1 | `without INT1 offers no events` |
| Event staging, source decoding and retention, fault after startup-only or eligible data | `staged events, rounded fields, and source decoding`, `startup-only loss exclusion and fault after an eligible burst`, `reports an acknowledged event before a later failure of the same service` |
| A latched error goes to the next fallible call, whichever it is, once and without bus access; a short output slice is refused before any work | `the next fallible call receives a latched error once`, `short output slice latches nothing` |
| Temperature readiness and signed conversion, batch 1 and 16 routing, and clock-pair retry | `relative temperature waits two slow periods and preserves signed differences`, `watermark routing and bounded clock-pair retries` |

`accelerometer-only TestDevice rejects gyro ranges and streams without gyro data`
covers the capability contract. `MPU stream interface instantiation`,
`ICM Stream initialization, configuration and sampling register fixture`, and
`LSM6DS3TR-C refuses streaming with one sensor off` cover the existing two-sensor chips.

### Hardware

"The board" in this document is an Adafruit Circuit Playground Bluefruit with the chip on a 400 kHz
bus and INT1 wired.

Through the driver, with the board lying still, by the `accel_` checks of
`examples/nordic/nrf5x/src/selftest/circuit_playground.zig`:

- identity, the self-test within the limits of DS Table 4, and one g at rest;
- streams without a loss at 100 Hz in batches of one, at 400 Hz in batches of 16 and at 1.344 kHz;
- a FIFO left alone until it overflowed: the next `service` reports a loss of unknown size, and the
  stream goes on with one `gap_before`;
- a face held through `start` with orientation events reported once and correctly, at a second `start`
  without a move in between as well.

Through the driver, with the self-test as the stimulus: a tap that rings is one event, and
falls and wake-ups are found. A fall that lasts is reported again.

Through the driver, with the board moved by hand, at 400 Hz with the default bandwidth, a tap
threshold of 400 mg and a shock time of 20 ms:

- Single and double taps on a table: compared with the raw samples, every knock above the threshold,
  and every pair, gave one event. The peaks of ordinary taps ranged from just above the threshold
  to more than three times as much, so a light one can stay below it.
- All six faces by turning the board, and wake-up by picking it up. Taps on the table gave no face.
- Drops of about 10 cm, held at one end and with a cable attached: the first part of each fall read up
  to 570 mg, and all three axes stayed below 350 mg for 23 to 43 ms. With 350 mg for 30 ms only the
  longest gave an event. In a replay of the samples, 450 mg for 20 ms finds every drop, and nothing in
  the taps and the handling between them.

On the chip's registers, with the driver idle. The `hardware_probe` example in
`examples/nordic/nrf5x` repeats all of these but the last two:

- Rate: data ready timed against the crystal at every rate of the table, within 2% of nominal.
- FIFO resolution: in high-resolution mode no FIFO sample had a bit below the tenth set, while the
  output registers had such bits.
- Overwrite: after a loss of a few frames, a burst of 32 returned them oldest first. The chip's
  self-test, switched on near the end, marked the time.
- Batch of one: data ready gave one edge for each frame and every read cleared INT1.
- Power-down: with a latched source whose condition held, reading it cleared it and it was set again
  for as long as it was watched. It happened at every moment of the sample period at 10 Hz and at
  only some of them at higher rates.
- Reads and events, with the self-test as the stimulus, at 100 Hz, 400 Hz and 1.344 kHz: a source read
  within the sample that set it was set again until that sample was over. A condition that lasted set
  a generator with a duration of zero again every third sample. Reading a generator's source more
  often than its duration kept it from ever being set, and reading `CLICK_SRC` every few samples kept
  most taps, and every double tap, from being recognized. Reading the other generator's source, or a
  generator's source for a tap, made no difference.
- 6D position mode with the direction of the face that was up cleared set nothing, with the board
  still and while the self-test moved its output. The mode also worked with a duration of 4.

From a recording of taps by hand, raw samples at 1.344 kHz:

- A tap is a few spikes of 1 to 7 g, each a few milliseconds long. It rings for about 17 ms on a
  table and 130 ms in the hand.
- In a simulation on the recording at 400 Hz with a 600 mg threshold, a filter at 44 Hz lost every
  tap on the table. One at 200 Hz kept every ordinary one; light taps stayed below the threshold.
- The spikes pass the 60 degree threshold on another axis for at most 7.5 ms at 200 Hz bandwidth.
- With a `TIME_LATENCY` of 100 ms, most taps still gave a second event 4 to 23 ms after the first,
  with a read of `CLICK_SRC` in between. That the read ends the latency is inferred: a model of the
  engine in which it does reproduces the events closely.

## Open questions

- Rate tolerance: undocumented, and measured on one chip only; a chip beyond ±10% needs a wider
  margin.
- One face straight after another, with no sample between them that shows neither: not known whether
  the chip then starts the duration again. If not, the second can be reported before it has held.
- SPI, which the auxiliary bus speeds would need for 5.376 kHz.
- Low-power (eight-bit) operation and the chip's own activity switching: the interface has no
  power request yet, and battery consumers would be the ones to define it.
