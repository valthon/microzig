# Inertial measurement units (design)

Covers: drivers/src/base/IMU.zig, drivers/src/imu/, drivers/src/sensor/LSM6DS3TR_C.zig, drivers/src/sensor/MPU_6050.zig, drivers/src/sensor/ICM_20948.zig, drivers/src/root.zig, port/nordic/nrf5x/src/hal/drivers.zig, port/nordic/nrf5x/src/boards/xiao_nrf52840_sense.zig, examples/nordic/nrf5x/src/selftest/sense.zig

## Purpose

`drivers.base.IMU` is one runtime interface for accelerometer and gyroscope chips, so that
work above the chip (attitude fusion, gyro bias tracking, motion logging, gesture and wake
logic) is written once and runs on any IMU a board carries. The interface streams timestamped
frames out of the chip's FIFO on its watermark interrupt, reports the chip's embedded motion
events (tap, free fall, wake-up, orientation, steps), and says what each chip can do instead of
assuming it. Chip drivers implement it; boards say how the chip is mounted and powered.

It does not do fusion, calibration or filtering: those are consumers (see the consumer trace).
Magnetometers and on-chip fusion engines (quaternion outputs) are left out of the first version
(open questions).

## Code map

The phase 2 implementation follows this map.

- `drivers/src/base/IMU.zig`: the handle (`ptr`, `vtable`) and the types below, plus
  `TestDevice` and frame scaling helpers.
- `drivers/src/imu/mount.zig:Mount`: a signed axis permutation (one of the 24 proper
  rotations) from the chip frame to the board frame, applied by consumers.
- `drivers/src/imu/time_sync.zig:TimeSync`: maps a chip sample clock onto the host
  microsecond clock (timing rules). Pure, host-tested.
- `drivers/src/sensor/LSM6DS3TR_C.zig`: grows from today's polled reader into the first full
  implementation. `LSM6DS3TR_C.Stream(comptime max_batch_frames)` holds a decode buffer of
  `max_batch_frames × 9` words, which no DMA ever targets. The existing
  `who_am_i`, `configure`, `data_ready` and `read_sample` stay as the chip-level polled API.
- `drivers/src/sensor/MPU_6050.zig`, `ICM_20948.zig`: gain an `imu()` adapter in phase 3,
  keeping their own APIs.
- `port/nordic/nrf5x/src/hal/drivers.zig`: gains an `I2C_Device` adapter over the TWIM
  (`hal.i2cdma`). `I2C_DMA_Device(tx_bytes, rx_bytes)` owns both staging buffers
  (nRF52840 `RXD.MAXCNT` is 16 bits,
  `hal/i2cdma.zig`), and copies into the caller's buffer only after the transfer has stopped.
  It never splits a transfer: a request larger than its storage returns `Unsupported`, and it
  publishes the size so a driver sizes its reads. The IMU driver issues each FIFO burst as
  its own register read of whole frames; consecutive reads continue where the last stopped,
  because the FIFO output register always yields the oldest unread word (AN5130 §8.4). When a transfer does not stop (`BusStuck`), the storage stays the
  adapter's until the bus is recovered, as base-interfaces.md requires of DMA that outlives a
  call. The board keeps the adapter stationary in DMA-accessible RAM even across
  sensor teardown.
- `port/nordic/nrf5x/src/boards/xiao_nrf52840_sense.zig`: gains `imu_mount` and keeps the
  existing power, bus and INT1 pin names.
- `examples/nordic/nrf5x/src/imu_stream.zig` streams board-axis raw counts, scales
  and gap flags over USB CDC. It reports cumulative known USB drops separately from
  rows with unconfirmed delivery, at most one unconfirmed row per reconnect. The
  Sense self-test shares its IRQ and TWIM setup.
  A 1 ms timer wake bounds USB polling latency and the self-test's waits.

## Interface

```zig
pub const Capabilities = struct {
    accel_ranges_g: []const u16,      // e.g. 2, 4, 8, 16
    gyro_ranges_dps: []const u16,     // empty = no gyroscope
    rates_mhz: []const u32,           // output data rates in millihertz (12.5 Hz = 12_500)
    fifo_frames: u16,                 // frames the FIFO holds in the stream layout; 0 = none
    max_batch_frames: u16,            // largest batch `configure` accepts: half the FIFO,
                                      // or less if the driver's decode buffer is smaller
    chip_timestamp: bool,             // frames carry the chip's own sample clock
    interrupt: bool,                  // a watermark or event interrupt pin is wired
    events: EventSet,                 // embedded motion functions offered
};

pub const EventSet = packed struct(u8) {
    single_tap: bool, double_tap: bool, free_fall: bool, wake_up: bool,
    orientation: bool, tilt: bool, step: bool, significant_motion: bool,
};

pub const Config = struct {
    rate_mhz: u32,                    // the driver picks the lowest supported rate >= this
    accel_range_g: ?u16,              // null = accelerometer off
    gyro_range_dps: ?u16,             // null = gyroscope off
    batch_frames: u16,                // watermark: 1 ..= max_batch_frames; 0 = no streaming
};

pub const Applied = struct {          // what the chip is actually doing
    rate_mhz: u32, accel_range_g: ?u16, gyro_range_dps: ?u16, batch_frames: u16,
    accel_ng_per_lsb: u32,            // nano-g per count
    gyro_ndps_per_lsb: u32,           // nano-degrees per second per count
    service_deadline_us: ?u32,        // streaming: latest service after a watermark edge
};

pub const EventConfig = struct {      // physical units; the driver encodes per range and rate
    enabled: EventSet,
    tap_threshold_mg: u16, tap_quiet_ms: u16, tap_shock_ms: u16, double_tap_gap_ms: u16,
    free_fall_threshold_mg: u16, free_fall_ms: u16,
    wake_up_threshold_mg: u16, wake_up_ms: u16,
    orientation_threshold_deg: u8,    // 50, 60, 70 or 80 on the LSM6DS3TR-C
};

pub const Axis = enum { x, y, z };
pub const Face = enum { x_up, x_down, y_up, y_down, z_up, z_down }; // chip axes

pub const MotionEvent = union(enum) {
    tap: struct { axis: Axis, negative: bool, double: bool },
    free_fall, wake_up: struct { axes: [3]bool },
    orientation: struct { face: Face }, tilt, step, significant_motion,
};

pub const Frame = struct {
    timestamp_us: u64,                // host monotonic clock (ClockDevice): at sampling when
                                      // streamed, at the read for `read_frame`
    accel: [3]i32,                    // raw counts, chip axes
    gyro: [3]i32,
    flags: packed struct(u8) { accel: bool, gyro: bool, gap_before: bool, _: u5 = 0 },
};

pub const Serviced = struct {
    frames: usize,                    // frames written, even if a later operation faults
    lost_frames: ?u32,                // exact loss count only if all losses in the call are resolved
                                      // null also covers loss after the last returned frame
    dropped_events: u16,              // repeats of a queued event that found its slot full
    more: bool,                       // service again before waiting, including for a deferred error
    drained: bool,                    // the FIFO held less than one frame at the end of
                                      // this call, and no frame waits for a time anchor
    lost_since_last: bool,            // this call reports a loss of stream data
                                      // a later frame may carry `gap_before`
};

pub const Error = error{             // bus-independent; drivers map their bus errors
    NotInitialized, NotConfigured, Busy, Faulted, InvalidConfig, NotFound, NotReady,
    BusError,                         // a transfer failed (NACK, arbitration, bus stuck), or
                                      // the bus adapter refused it (its `Unsupported`)
    Timeout,                          // a transfer did not finish in the adapter's timeout
};

// VTable (one row per call in "Entry points × phases"):
// capabilities() Capabilities, init() Error!void, deinit() void,
// configure(Config) Error!Applied, configure_events(EventConfig) Error!void,
// start(.{ .stream: bool }) Error!void, stop() Error!void,
// pending() bool (ISR-safe read of the flag; see Notification),
// interrupt() void (ISR-safe), service([]Frame) Error!Serviced,
// next_event() ?MotionEvent, read_frame() Error!Frame,
// read_temperature() Error!i32 (milli-degrees C)
```

Units are g and degrees per second, the units the in-tree drivers, the LSM6DS3TR-C datasheet
and the Fusion library use. Samples stay raw counts with an integer scale, so a CPU without an
FPU (ESP32-C3) pays nothing until a consumer converts; helpers convert to `f32` g, dps, m/s²
and rad/s. Every LSM6DS3TR-C sensitivity is a whole number of nano-units (DS §4.1 Table 3:
0.061 mg to 0.488 mg, 4.375 mdps to 70 mdps). A chip whose sensitivity is not rounds to the
nearest nano-unit: at most half a nano-unit per count, about 8 ppm of a 0.061 mg/LSB scale,
far inside any datasheet's sensitivity tolerance. `i32` leaves room for 20-bit outputs.

## Invariants

- A driver never touches the bus from interrupt context. `interrupt` sets one atomic pending
  flag and nothing else; every bus transfer happens in the foreground.
- `service` reads whole frames only, starting at a frame boundary, and checks the chip's
  position marker (LSM6DS3TR-C: `FIFO_PATTERN`) before every burst. A misaligned FIFO is
  realigned by discarding words, and the next frame carries `gap_before`.
- The driver checks `FIFO_STATUS2.OVER_RUN` in the status snapshots before and
  after each burst. The LSM6DS3TR-C signals overwrite with this bit (DS §§5.5.3,
  9.54 and AN5130 §§8.1.7, 8.2.3). An observed overrun rejects the burst and
  resets the FIFO. The depth tells the driver how many words it can read at the
  snapshot. It cannot establish whether an overwrite occurred. For example, a
  burst can free slots that a new sample fills before the next status snapshot.
  The driver uses actual depth for sizing reads and recording observed headroom.
  An asserted `OVER_RUN` records zero headroom because `DIFF_FIFO` reads zero
  in that state (AN5130 §8.1.7).
- If `FIFO_EMPTY` is clear after the burst, the pattern index must equal the
  one read before the burst plus the words read, modulo the pattern length.
  An empty FIFO has no next unread word for `FIFO_PATTERN` to describe
  (DS §§9.54–9.56). The overrun check still applies. ST does not specify how
  long the overrun bit stays set, so the pattern and frame timestamp checks
  also catch discontinuities, including a missing whole frame when a valid
  predecessor exists. Each frame's chip timestamp must
  follow the previous one by between half and one and a half sample periods. Until
  cadence is measured, use half the fast-side period and one and a half times the
  slow-side period as the bounds (the period is
  not a whole number of 25 µs ticks, and the chip's ODR accuracy is unknown, but one lost
  frame doubles the step). A burst whose pattern check fails is discarded whole; otherwise the
  first eligible frame whose step falls outside that window is repaired only when
  its neighbours corroborate two periods, the next frame is corroborated by its
  successor, and the stored low byte is zero and a carry candidate fits both neighbours (see observed FIFO corruption below).
  Without a next neighbour it waits; inconsistent neighbours end the published part.
  The first sample after entering continuous mode and any settling samples are skipped
  before cadence validation. Discarded words and frames do not seed validation or
  update the clock estimate. The
  FIFO is reset on either integrity failure as for an overrun and the next frame carries `gap_before`. A phase 2
  self-test delays DMA submission after the snapshot to force an overwrite inside
  the transfer window after establishing a valid cadence and checks that the
  driver publishes no frame from that burst.
- While streaming, every lost or discarded frame is reported by `gap_before` on the next
  delivered frame with a predecessor. FIFO overrun, realignment and a rejected burst
  are losses. The required settling samples after `start` and the first sample after
  re-entering continuous mode on reset are excluded from loss accounting. The reset
  itself reports its loss even if the stream has yet to deliver its first frame. (`stop` discards without reporting; see below the
  entry-point table.) A loss resolved during the same service can contribute to
  `lost_frames`. The count uses the chip timestamp jump divided by the longest accepted run's mean cadence,
  rounded to the nearest frame and unwrapped with the host clock (timing rules).
  The count is null until a valid adjacent frame interval has established cadence;
  where the chip has no timestamp and an overrun hides how many were overwritten, it is null
  (unknown), never a guess.
- `timestamp_us` never decreases, and the interval between consecutive frames without
  `gap_before` follows chip time (timing rules).
- `configure` and `configure_events` run only in `idle`, where the sensors are powered down,
  as the embedded-function registers require (AN5130 §2.1). A changed range or rate re-encodes
  the stored `EventConfig`; if a threshold cannot be represented, `configure` returns
  `InvalidConfig` and preserves the last applied configuration.
- `configure` rejects: `batch_frames` above `max_batch_frames`; a rate the bus cannot drain
  within half its bandwidth; a range not in `Capabilities`; a `rate_mhz` above every
  supported rate (any other value is rounded up to the lowest supported rate at or above it,
  which `Applied` reports); and both sensors off.
- `start` rejects with `InvalidConfig`: `.stream = true` with `batch_frames` 0 or with either
  sensor off. FIFO writes follow the accelerometer and gyroscope data-ready, with a FIFO rate
  no higher than both sensors' rates (DS §5.5), and ST's timestamp batching sequence runs
  with the accelerometer on (AN5130 §8.8); the NuttX driver reports a stalled FIFO on this
  part with either sensor powered down. A consumer that wants the accelerometer alone polls it
  in `sampling`. Also rejected: any enabled
  event with the accelerometer off (every embedded function runs on accelerometer data);
  tilt, step or significant motion below 26 Hz (AN5130 §6, §6.1). `configure_events`
  rejects single and double tap enabled together: the chip then latches only the double tap
  and pulses the single tap (AN5130 §5.5.3), which a slow wake would miss.
- Argument rules: `EventConfig` fields of disabled events are ignored, not validated.
  `configure_events` can precede the first `configure`. Validation that needs a
  range or rate runs as soon as that input is known. Independent constraints and
  the maxima at the most permissive supported range and ODR are checked when the
  event request is made. A request that depends on a missing range or ODR is staged
  separately from the last valid event configuration until that input is supplied. If later
  encoding fails, the driver rejects the staged request and retains the last valid
  one. Thresholds round up to representable settings. Timing requests round up at
  the fast-side ODR bound so the programmed intervals cover the requested time,
  including the chip's special default tap window encodings.
  `batch_frames` is ignored in `sampling`. `Capabilities.max_batch_frames` is the smaller of
  half the FIFO and the decode buffer `Stream` was built with.
- `Capabilities` states exactly what the implementation does; a consumer never probes by
  calling and catching an error. A request outside it is `InvalidConfig`: `start(.{ .stream =
  true })` with `fifo_frames` 0, and `configure_events` with a bit `Capabilities.events` lacks.
- Chip axes in, chip axes out. Only `Mount` moves axes into the board frame, and only boards
  define mounts.

## Design tables

The tables are for the LSM6DS3TR-C implementation on the XIAO nRF52840 Sense, the first and the
reference one. Every other implementation fills the same tables in its own section.

### Phases

| Phase | Chip doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `off` | unpowered or not probed; `applied` null | construction, `deinit` | `init` (board powered the chip and waited Ton) | foreground |
| `idle` | probed, sensors powered down, FIFO bypass | `init`, `stop` | `start`, `deinit`, bus fault | foreground |
| `sampling` | sensors on at `applied`, FIFO bypass, enabled events armed | `start(.{ .stream = false })` | `stop`, `deinit`, bus fault | foreground |
| `streaming` | as `sampling`, plus FIFO continuous mode with the timestamp data set | `start(.{ .stream = true })` | `stop`, `deinit`, bus fault | foreground |
| `faulted` | unknown: a bus error or a WHO_AM_I mismatch; `applied` null | any bus error, power loss | `init` (re-probe, software reset, to `idle`), `deinit` | foreground |

The ISR never changes the phase and owns no phase: its only action is setting the pending flag.

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase` | foreground | foreground | none (foreground only) |
| `irq_pending` | ISR sets, foreground clears (`service`) | foreground (`pending`, `service`) | atomic load and swap |
| `config` (`Config`, `EventConfig` as requested) | foreground | foreground | none |
| Deferred event request awaiting a compatible range or ODR | foreground | foreground | none |
| `applied` (`?Applied`) | foreground, after the chip accepts; null in `off` and `faulted` | foreground | none |
| adapter DMA storage | the TWIM's EasyDMA | the adapter | owned by the adapter for its lifetime; never lent to a driver |
| decode buffer | foreground (the adapter's copy-out) | foreground | none (foreground only) |
| FIFO cursor (pattern index), last chip timestamp, last delivered `timestamp_us` | foreground | foreground | none |
| `TimeSync` state | foreground | foreground | none |
| motion event slots (one per `EventSet` bit) | foreground (`service` reads source registers) | foreground (`next_event`) | none |
| the I²C bus | foreground | foreground | the board serializes the bus |

`config` is never reused as current state: a failed `configure` leaves `applied` as it was;
a bus fault sets it null.

### Events × phases

INT1 is the only interrupt pin wired on the XIAO (`board.imu_int1`), so the FIFO watermark and
every embedded event share it as an OR (AN5130 §5.1). The watermark is level: it stays high
while the FIFO holds at least the threshold (§8.6). Embedded events latch with `LIR` until
their source register is read (§5.1). The port glue arms an edge interrupt on INT1 that calls
`interrupt`.

| Event | `off` | `idle` | `sampling` | `streaming` | `faulted` | Cleared |
| --- | --- | --- | --- | --- | --- | --- |
| INT1 rising edge | glue keeps the IRQ off | sets pending; nothing can assert (sensors off) | sets pending; `service` reads event sources | sets pending; `service` drains the FIFO, then reads event sources | sets pending; `service` returns `Faulted` | watermark: by draining below the threshold. Events: by reading `FUNC_SRC1`, `FUNC_SRC2`, `TAP_SRC`, `WAKE_UP_SRC`, `D6D_SRC` |
| INT1 still high after `service` cleared what it read (a watermark or event arrived meanwhile) | n/a | impossible: `stop` reads the sources again after powering the sensors down, so nothing latches after its last read | `service` reads the pin (Digital_IO) last and returns `more = true` | same | n/a | the caller services again before waiting |
| Edge during `start`, `stop`, `init` or `deinit` | n/a | flag stays set; `stop` already queued any event behind it, so the next `service` finds nothing and clears it | flag stays set; the next `service` handles it | same | flag stays set | by `service` |
| FIFO overrun (`OVER_RUN`; `DIFF_FIFO` reads 0, AN5130 §8.1.7) | n/a | impossible (bypass) | impossible (bypass) | `service` resets the FIFO (bypass, then continuous), discards the first sample (DS §5.5), reports the unresolved loss in this call, and marks the next frame `gap_before` if it has a predecessor | n/a | by the reset |
| Chip timestamp wrap (24 bits, AN5130 §6.5) | n/a | n/a | n/a | unwrapped in software; the saturation interrupt is not routed | n/a | not routed |
| Power loss (board gate off, brown-out) | n/a | the next bus access fails, WHO_AM_I mismatches, or CTRL3_C no longer has BDU and IF_INC set: `faulted` | same | same | stays | `init` |

The second row is the edge-triggered-pin trap: a line that never falls makes no second edge,
so a consumer that waits after `service` would wait forever. `Serviced.more` closes it; a port
whose GPIO offers level detection (nRF `DETECT`) may use that instead.

### Entry points × phases

| Call | `off` | `idle` | `sampling` | `streaming` | `faulted` |
| --- | --- | --- | --- | --- | --- |
| `capabilities` | run | run | run | run | run |
| `init` | run: probe WHO_AM_I (`NotFound` on mismatch), software reset, to `idle` | `Busy` | `Busy` | `Busy` | run: as from `off` |
| `deinit` | no-op | run: to `off` | run: sensors off, to `off` | run: FIFO bypass, sensors off, to `off` | run: best effort, to `off` |
| `configure` | `NotInitialized` | run | `Busy` | `Busy` | `Faulted` |
| `configure_events` | `NotInitialized` | run | `Busy` | `Busy` | `Faulted` |
| `start` | `NotInitialized` | run; `NotConfigured` without a prior successful `configure`; `InvalidConfig` for the combinations the invariants list | `Busy` | `Busy` | `Faulted` |
| `stop` | `NotInitialized` | no-op | run: read and queue every event source, sensors off, wait one sample period for the change to take effect, read and queue them again, to `idle` | run: FIFO bypass (discarding what is queued), read and queue event sources, sensors off, wait one sample period for the change to take effect, read and queue them again, to `idle` | `Faulted` |
| `interrupt` | sets the flag | sets the flag | sets the flag | sets the flag | sets the flag |
| `pending` | reads the flag | reads the flag | reads the flag | reads the flag | reads the flag |
| `service` | retained counters or `NotInitialized` | clears the flag and reports any retained counters | run: events | run: frames, then events; `InvalidConfig` for a slice shorter than `batch_frames` | deferred error, retained counters, or `Faulted` |
| `next_event` | drains retained events | run (drains what was queued) | run | run | run |
| `read_frame` | `NotInitialized` | `Busy` (sensors off) | run, never waits: `NotReady` until the settle time after `start` has passed (timing budget) and whenever `STATUS_REG` shows no new data; the first read after settling also flushes any output held by BDU and returns `NotReady`. Otherwise one burst of the output registers, stamped with the host clock read after it | `Busy` (the FIFO owns the data) | `Faulted` |
| `read_temperature` | `NotInitialized` | `Busy` (sensors off) | run | run | `Faulted` |

`stop` discards the frames still in the FIFO and does not count them: the chip gives no
bounded way to stop the FIFO and then count it (a rate change takes effect only after the
current period, AN5130 §3.9). A consumer that needs every frame calls `service` until
`drained` before `stop`; `frames == 0` alone does not mean empty (a call can wait for an
anchor or reset an unsafe backlog). A reset in the final calls is reported by
`lost_since_last` even when no later frame arrives to carry `gap_before`. The frames sampled
after that last drain are the ones lost. This includes a retained timestamp outlier
and any corroborating neighbour awaiting a successor: stop discards both without reporting loss. Until then,
`drained = false` tells a caller draining before stop that it still waits.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Turn-on time after the board enables power | 35 ms | LSM6DS3TR-C DocID030071 Rev 3 §4.2 Table 4 (Ton) | board glue before `init` |
| I²C clock | 400 kHz max | §4.4.2 Table 7 | bus budget |
| FIFO depth | 2048 words of 16 bits (4 kbyte) | §5.5; AN5130 Rev 1 §8.1.7 Table 64. DS §5.5.2's "4096 samples" contradicts both | `fifo_frames` |
| Frame in the stream layout | 9 words: gyro, accel, timestamp data sets (streaming needs both sensors on) | DS §5.5.6; AN5130 §8.8 Table 73 | `fifo_frames` = 227 |
| Watermark | 1 word resolution, 0–2047; set to `batch_frames × 9` | DS §9.4–9.5; AN5130 §8.6 | `max_batch_frames` = 113 (half the FIFO) |
| Consumer service deadline after a watermark edge | (`fifo_frames` − `batch_frames` − `guard_frames`) / worst-case ODR − `t_fixed`. ODR is nominal plus 10%. `guard_frames` is arrivals at that ODR during the worst batch split, rounded up, plus one. `t_fixed` covers fixed service transactions (Bus rule). At 104 Hz nominal and batch 113, the deadline is about 0.89 s | arithmetic from the rows above | reported in `Applied` |
| Timestamp pair bracket | Two six-byte I²C reads at configured SCL, rounded up per read, plus 1,730 µs. 2,000 µs at 400 kHz and 3,890 µs at 50 kHz. | DS §§4.4.2, 9.59–9.61 and the host scheduling allowance | Pair validation and stream admission |
| Maximum timestamp pair bracket | 6,300 µs, with a 100 µs reserve below the low-byte carry interval. Streaming SCL must be at least 23,633 Hz and pass the batch budget. | AN5130 §6.5 and bracket arithmetic | Torn-read rejection |
| Sync attempts and anchor limits | Up to four pairs per service. 100 s unwrap and anchor limit, with a 1 s estimator window. | The Time and Bus rules below | Retries and clock correlation |
| Software-reset poll | 35 ms deadline with 100 µs sleeps between polls. A four-byte poll takes at most 1.524 ms at the minimum streaming SCL. | Driver policy and DS §9.15 | Initialization only |
| Chip timestamp | 24-bit, 25 µs per LSB (`TIMER_HR` = 1), wraps after 419.4 s | AN5130 §6.5 | `TimeSync`, unwrap |
| Gyro turn-on from power-down | 70 ms, then Table 15 discards | AN5130 §3.9 Table 14 | `start`: streamed frames sampled in the first 70 ms are discarded; `read_frame` returns `NotReady` for that time |
| Samples to discard after turn-on | gyro 2–540 by rate (Table 15); accel per Table 13 | AN5130 §3.9 (Tables 13 and 15: the driver keeps both sensors in high-performance mode, `XL_HM_MODE` and `G_HM_MODE` clear, and LPF1 and the accelerometer's LPF2 and slope filter off) | `start` and `read_frame`, as above |
| First FIFO sample after a mode switch | discard 1 | DS §5.5 | `start`, overrun reset |
| Bus time per frame at 400 kHz | about 0.41 ms (18 bytes at 9 clocks each); measured on the bench in phase 2 | arithmetic from Table 7 | payload only; the Bus rule adds each batch's other transactions |
| Host clock resolution | 30.5 µs: `hal.time` counts RTC0, or RTC1 in a BLE image, at 32.768 kHz | port/nordic/nrf5x/src/hal/time.zig | `TimeSync` error |
| Chip ODR accuracy | not given in the datasheet | (open question) | why `TimeSync` estimates rate |

Rules that follow:

- **Time.** Frames carry the chip's timestamp (data set 4), so spacing within a stream is exact
  in chip time. `TimeSync` maps chip time to host time with an offset and a rate. Each
  `service` in `streaming` takes one sync pair: host clock `t0`, burst read A of
  `TIMESTAMP0_REG`..`TIMESTAMP2_REG` (DS §9.59–9.61, low byte first), host clock `t1`, burst
  read B, host clock `t2`. The datasheet does not say the three bytes latch together, and a
  carry between the low byte and the upper bytes makes a read 256 ticks (6.4 ms) off. So the
  pair is B with the bracket `[t1, t2]`, kept only when `t2 − t0` fits the
  configured bracket limit and `0 ≤ B − A ≤ (t2 − t0) / 25 µs + 2`, with
  `B − A` taken modulo 2^24. At the 6,300 µs ceiling this bound is
  254 ticks. The reserve leaves room for the host clock's resolution and keeps
  pairs shorter than the interval between low-byte carries. This rejects a
  single torn read and prevents both reads from spanning separate carries in
  one accepted pair.
  A rejected pair is dropped and counted, and `service` tries again, up to four pairs per
  call, before it drains. These pairs correlate the host and chip clocks.
  FIFO burst validation uses the status snapshots and the timestamps embedded
  in the frames. An anchor is usable while the host interval since its last
  accepted pair is under 100 s (below). At the slowest supported ODR, even
  a full FIFO holds about 20.2 s of samples using the 90% rate bound.
  The largest watermark spans about 10.1 s at that rate. Both fit inside the
  anchor limit, and the 1 s estimator window sets a minimum observation span
  without imposing a service deadline. With no usable anchor (none since `start`, or the last
  one expired), `service` leaves the FIFO undrained and returns `more = true` and
  `drained = false`; frames are never published with a guessed time, and a sustained failure
  ends in an overrun that is reported as one. Expiry takes precedence: a call whose pairs all
  fail extrapolates from the last estimate only while that anchor is usable. Chip
  values are unwrapped with the host clock: the number of 2^24-tick wraps since the last
  accepted pair is the one that brings the chip interval nearest the host interval. That
  choice is certain only while the host interval predicts the chip interval within half a
  wrap (209.7 s), so it is used only when the host interval it spans is under 100 s, which
  leaves room for a rate error of half the interval. That applies to every chip interval the
  driver unwraps: from the last accepted pair to a new one, and, for a loss count, from the
  last delivered frame to the next, using the host times `TimeSync` assigns them. Past that
  bound, `TimeSync` re-anchors on the next accepted pair. An expired anchor affects host
  time correlation alone. The driver continues to check adjacent FIFO timestamps in chip
  time, and it reports any actual overrun or integrity failure through the usual paths.
  An unresolved loss after an expired anchor has an unknown count. The chip value is paired with the bracket's midpoint,
  weighted by its width. The current bracket bounds the phase adjustment from the older,
  narrow-bracket estimate. Every `start(.{ .stream = true })` resets
  the chip counter (`AAh` to `TIMESTAMP2_REG`, AN5130 §6.5) and the `TimeSync` state, because
  the counter stops while both sensors are powered down (§6.5). The pair depends on
  no interrupt, so taps, missing edges and edges during transitions cannot corrupt it. The
  estimator prefers the narrowest brackets over a window (a minimum filter), and corrections
  are slewed toward the estimate within an eighth of each predicted interval. A delivered
  `timestamp_us` never goes below the previous one or beyond the clock at publication. Chips without a
  timestamp (MPU-6050) use the frame count as chip time.
- **Loss precision.** Estimate the period P in ticks from the longest run of
  consecutive accepted frames in this stream, using span divided by k frame
  intervals. A timestamp jump across any gap gives an exact count only if
  the quantization error bound `gap_ticks * 2 / (k * P) + 2 / P` is below
  half a frame. A service result carries a numeric count only when every loss
  recorded in that call is resolved exactly. Any unresolved loss, including an
  overrun or a failed burst or reset after the last returned frame, makes
  `lost_frames` null and sets `lost_since_last` even when a prefix was returned.
  A later frame still marks an already reported gap with `gap_before`. The earlier
  unknown loss adds no count or loss notification to that later service result. The USB loss row serializes null as `unknown`.
- **Partial service and reconciliation.** After `service` writes a frame,
  records a loss or reset, or acknowledges a motion event, a later failure
  returns `Serviced` with that progress, including a zero-frame result. The
  driver enters `faulted` and the next fallible call receives the latched
  error. The partial result sets `more` and clears `drained`. If the call
  made no reportable progress, it returns the error directly. `stop` always
  returns its error, and events already acknowledged remain readable through
  `next_event`.
- **Retained accounting.** Loss and dropped-event counters clear only when
  returned in `Serviced`. Initialization, shutdown and event reconfiguration
  preserve them. A call in `off` or `faulted` can return outstanding counters
  without accessing hardware, after any deferred error has been reported.
  Queued events remain readable through `next_event` across initialization and
  shutdown. Callers that finish a session can drain these reports before
  releasing the driver object. As before, deliberate FIFO disposal by `stop`
  or `deinit` is outside the streaming loss count.
- **USB loss and error rows.** The CSV stream sends a separate numbered loss
  record when `Serviced` reports a positive or unknown frame loss,
  `lost_since_last`, or dropped events. It includes `lost_frames` (or `unknown`),
  `lost_since_last`, `dropped_events`, and the service’s nonzero reason counters.
  A service error produces a numbered error record before recovery starts. Error records
  include the failed operation and the driver's nonzero reason counters.
  The stream retains each record until USB confirms transfer and resends it
  with the same number on reconnection. The hardware FIFO may overrun during
  backpressure. A later service reports that loss.
- **Bus.** Admission counts the rounded wire time of the identity and CTRL3_C reads,
  initial and final FIFO status, both status reads and the data transfer for each
  burst, four sync pairs, both event source reads, and the two FIFO mode writes
  if service encounters an overrun or an integrity failure. It budgets one frame
  per burst and includes address and register bytes. Wire time must fit within
  half the batch period at nominal ODR plus 10%, and the same wire time plus one
  accepted-pair scheduling allowance must fit within a full batch period. The
  advertised FIFO service deadline also reserves this allowance. Delays that
  repeatedly invalidate pairs are outside that scheduling budget.
  The slower-side bound remains appropriate for settling and power-down waits.
  `start(.{ .stream = true })` rejects an adapter that cannot hold one whole frame.
  `service` takes an output slice of at least `batch_frames` frames.
  An interrupt wake below the watermark checks status and events without taking sync pairs
  or draining frames, so each such wake has a fixed bus cost. An explicit call without a
  pending edge can drain a partial batch for shutdown. If the edge arrived during shutdown,
  service it and call again until `drained`. Each pass handles up to one batch, and reports
  `more` when the watermark, a missing anchor, or INT1 requires another pass. Event rates
  are human-scale (taps, steps), and the budget does not bound them.
- **TWIM deadlines.** The addressed DMA adapter uses a mandatory finite
  transfer deadline. An omitted timeout selects 20 ms. An explicit duration
  that cannot produce a finite absolute deadline returns Timeout before DMA starts.
  The caller supplies the FIFO read size the adapter can complete within its
  deadline at the configured SCL. A one-frame addressed read takes at most 8 ms
  at the minimum streaming SCL. The Sense adapter uses 400 kHz and an
  eight-frame maximum, around 3.31 ms on the wire. STOP recovery uses
  the HAL's separate bounded wait and retains staging while DMA is pending.
- **FIFO headroom.** `max_batch_frames` is half of `fifo_frames`, so a full batch can arrive
  while the previous one drains.
- **Timestamp resolution.** The driver owns `TIMER_HR` = 1 for the 25 µs timestamp, so it does
  not offer the pedometer's step-count-delta interrupt, which needs `TIMER_HR` = 0 (AN5130
  §6.1).
- **Taps.** A latched single tap needs `LIR` and `INT1_DOUBLE_TAP` set and `SINGLE_DOUBLE_TAP`
  clear (AN5130 §5.5.1, §5.5.3); with `SINGLE_DOUBLE_TAP` set only the double tap latches. So
  the driver offers single or double tap, never both at once (invariants).

### Steady-stream recovery

| Check or event | Effect of host delay on a healthy stream | Recovery |
| --- | --- | --- |
| Sync pair rejection or anchor expiry | Preemption can widen the pair. A stale anchor can expire when accepted pairs are unavailable. | Retry the pair, wait with FIFO contents intact if no anchor is usable, then refresh the mapping. |
| FIFO refill before the post-burst status read | The chip can fill slots freed by the burst while the host is preempted. | Use the overrun flag, pattern and frame cadence checks. Depth alone cannot reject the burst. |
| FIFO overrun | Enough host delay can exhaust real FIFO capacity even with a healthy chip. | Report the loss and reset. |
| Invalid pattern, realignment, or invalid chip timestamp step | Host delay within FIFO capacity cannot change the next unread word or the step between chip timestamps. | Discard the affected data and report loss. |
| Bus transfer failure | A failed data transfer or its validation can leave partially consumed or unverified data. | Fault the device and report any affected data. Errors before FIFO consumption leave the data untouched. |
| Initial settling or first sample after reset | These are required discards independent of host scheduling. | Skip the samples before checking cadence. |

### Rejected-burst record

The chip driver keeps the first rejected burst it consumed until the consumer clears
`rejection`. The record holds the raw FIFO words, the pattern and depth before and after the
read, the index of the failing frame, the previous tick and the cadence bounds. The stream
example sends it as one `reject` row with decoded ticks and raw words before it services the
chip again, and keeps it across a USB reconnect until the row is confirmed. Cadence bounds apply
to twice the modulo-24-bit step: `lower <= 2 * step <= 3 * upper`. TimeSync correlation does not
enter this check.

### Timestamp carry tear and repair

The LSM6DS3TR-C sometimes stores a FIFO timestamp whose low byte has already carried to 0x00 while
the upper bytes still hold their value from before the carry. The sample words in that frame
match their neighbours. ST does not document this; it was observed on the XIAO nRF52840 Sense at
104 Hz, in about one frame per 100,000:

| Previous / stored / next tick | Stored timestamp | Value from the neighbours |
| --- | --- | --- |
| 0x481979 / 0x481A00 / 0x481C85 | low byte carried | 0x481AFF |
| 0x8FCD79 / 0x8FCE00 / 0x8FD086 | low byte carried | 0x8FCEFF |
| 0x5B237A / 0x5B2400 / 0x5B2686 | carried into the middle byte, which reads stale | about 0x5B2500 |

The driver repairs such a frame instead of dropping the burst. Phases, ISR notification,
entry-point permissions and bus timing budgets are those of the tables above. The carry
candidates are the stored value plus 0xFF and plus 0x100, modulo 24 bits. They cover a carry into
either upper byte and the 24-bit wrap. An independent successor corroborates the next timestamp.

| State / event | Foreground action |
| --- | --- |
| Cadence failure with next frame available | Require the modulo-24-bit span from previous to next to lie between lower and three times upper (two periods under the existing cadence window). Interpolate the midpoint, rounding down one tick when odd, and require both resulting intervals to pass the cadence bounds. Require a stored low byte of zero, and at least one carry candidate that passes the same bounds against both neighbours. Require the next-to-successor cadence to pass. |
| Cadence failure at burst end | Retain the outlier and, if available, its next frame (at most two raw frames). Wait for the successor without changing the predecessor or the clock estimate. |
| Retained frame and next burst | Validate and publish in order, within caller output capacity. |
| No next burst | Remain streaming with drained=false and no busy retry for the retained frame alone. Wait for normal notification or caller service. |
| Stop/deinit | Discard the retained frames under the stop discard contract. |
| Fault / integrity reset | Discard the retained frames and report loss. |

The retained raw frames and the cumulative, saturating `repaired_timestamps` counter are
foreground-owned, like the decode buffer, and start clears both. A repair also sets the
per-service `timestamp_repair` reason, and the stream's diagnostic and loss rows include the
cumulative counter. A repaired frame reports no loss and no gap. Inconsistent neighbours, a
nonzero stored low byte, carry candidates outside the cadence bounds and an uncorroborated next
frame all reject. Host tests replay the captured bursts and cover both burst boundaries.

No other validator is relaxed. FIFO overrun and pattern or realignment failures undermine word
ownership and axis alignment, so timestamp corroboration cannot repair them, and they keep their
reset and loss policy. Free-running timestamp reads already use paired reads with bounded
retries, and a time-anchor failure defers FIFO consumption. Configuration and motion-event
validation have no redundant observation that could establish a corrected field.

### Validated frames waiting for output space

Corroboration waits keep at most two raw frames and may wait for new hardware data. Output
waits instead queue at most two fully validated, timestamped frames. The next service returns
queued output before any bus access, time-anchor refresh or deferred error. Such a return sets
more=true and drained=false. A later service reconciles FIFO status and retained reports, so an
empty FIFO can finish draining without a new hardware frame. Queued frames survive faults and
FIFO integrity resets. Stop and deinit discard them under the same stop contract, and start
clears the queue. Both queues are foreground-owned.

Raw outliers alone wait for corroboration, their next neighbours wait for a successor, and
validated output waits only for caller space. No validated-output path depends on FIFO depth,
the watermark or a fresh clock anchor.

### Tap interrupt routing

Single tap sets MD1_CFG to 0x48. INT1_SINGLE_TAP routes the event to INT1, and INT1_DOUBLE_TAP
together with TAP_CFG.LIR latches it until TAP_SRC is read (AN5130 Rev 1 §§5.5.1, 5.5.3;
DocID030071 Rev 3 §9.81). Double tap alone sets 0x08. The other events (free fall, wake-up,
orientation, tilt, step and significant motion) use their own MD1_CFG or INT1_CTRL bits.
CTRL10_C, like the other embedded-function registers, is written before the sensors power up.

At 416 Hz and ±2 g the self-test's single tap programs TAP_CFG=0x8f (all axes, interrupts,
latch), TAP_THS_6D=8 (500 mg), INT_DUR2=0x0a (shock and quiet of 2, rounded up for 20 ms and
10 ms at the fast ODR bound) and WAKE_UP_THS=0 (single tap only). AN5130's D4D_EN setting does
not affect tap recognition. In the sampling phase, service reads TAP_SRC, which acknowledges it,
and queues an enabled tap for next_event. The GPIO ISR records an edge in the pending flag, and
the foreground also checks the INT1 level, so a latched INT1 is not missed. When no tap arrives,
the self-test prints the tap setup and source registers before stop clears the sources.

### Stream example: port closure and continuity

A CDC DTR fall or a USB configuration change closes the port, even when USB stays configured. On
closure the example counts queued and partly serialized frames as `usb_dropped`, and a submitted
frame awaiting completion as `usb_unconfirmed`. It pauses transmission until DTR is asserted
again. Driver service cannot replace a batch while its last row awaits USB confirmation. A
repeated closure after the batch is cleared counts no frame again.

USB completion confirms the endpoint transfer, not that the host application read the bytes. A
host can discard bytes it has already acknowledged, for example its read buffer on close, and the
device cannot count those. So the counters need not explain the whole timestamp jump across a
reconnect, and the stream does not claim continuity there. The CSV `gap` column means sensor loss
or continuity the device cannot prove. The first frame after every reconnect header has `gap=1`,
even when no drop was counted. Headers and diagnostic rows do not consume this marker, and later
frames carry the sensor gap flag.

## Consumer trace

| Consumer | What it calls | What it needs | Covered by |
| --- | --- | --- | --- |
| Fusion v1.3.4 AHRS (`FusionAhrsUpdateNoMagnetometer`, `FusionAhrsSetSamplePeriod`) | one update per frame | gyro in dps, accel in g, the period since the last frame, board axes | `Frame` and `Applied` scales, `timestamp_us` difference, `Mount` (Fusion's `FusionRemap` uses the same 24 alignments) |
| Fusion `FusionBias` (gyro bias while still) | `FusionBiasUpdate` per frame | the sample rate | `Applied.rate_mhz` |
| Fusion after a data gap | `FusionAhrsRestart` or one long period | to know a gap happened | `gap_before`, `lost_frames` |
| Motion logger over USB CDC or BLE | `service` on each wake, then send | exact timestamps, configuration header, loss count | `timestamp_us`, `Applied`, `lost_frames` |
| Wake on tap or motion | `configure`, `configure_events`, `start(.{ .stream = false })`, wait, `service`, `next_event` | events armed with no FIFO running; latched events that survive a slow wake | `sampling` phase, `LIR` latching, `MotionEvent` |
| A polled app (no interrupt pin) | `configure`, `start(.{ .stream = false })`, `read_frame` in a loop | one fresh sample | `read_frame` in `sampling`; `Capabilities.interrupt = false` |

Interface questions from DRIVER_DESIGN §7:

- **Correlation:** frames are ordered by `timestamp_us`; no request ids are needed.
- **Buffer lifetime:** `service` fills the caller's `[]Frame` and borrows nothing after it
  returns. FIFO bursts land in the adapter's DMA storage and are copied out after the
  transfer stops.
- **Event completeness:** each latched source bit becomes one `MotionEvent` in that event's
  slot. The driver queues sources from each successful transaction before reading
  the next group and retains an observed FIFO overrun until recovery. Timestamp
  reads are observations of a free-running counter. A repeat that finds its slot full is counted in `dropped_events`; a different event
  is never lost.
- **Notification:** the glue ISR calls `interrupt`; the consumer services until
  `more == false`, then waits with the check made atomic with going to sleep: interrupts
  masked, `if (!imu.pending()) wfi`, interrupts unmasked. A Cortex-M `WFI` wakes on an
  interrupt that becomes pending while masked: its wakeup events include an exception that
  would preempt if PRIMASK were 0 (ARMv7-M Architecture Reference Manual, WFI; the phase 2
  self-test exercises it on the board), so an edge that lands
  after the last pin check, or between `start` and the first wait, is never slept through.
  `pending` reads the flag without clearing it; `service` clears it. The same loop serves the
  first wait after `start` and every later one; the example and self-test use it.
- **Unavailable:** calls in `off` return `NotInitialized` except for retained reports, and where the
  entry-point table specifies another result. Nothing waits on a clock in `off`.
- **Same meaning across chips:** axes are the chip's own; `Mount` is the only place they turn.

## Prior art

- `drivers/src/sensor/MPU_6050.zig`, `ICM_20948.zig`: per-chip polled APIs returning `f32`
  g and dps, with no FIFO, interrupt or timestamp paths. This design keeps their units and
  adds the streaming path they lack; they become implementations in phase 3.
- `drivers/src/sensor/LSM6DS3TR_C.zig` and `examples/nordic/nrf5x/src/selftest/sense.zig`:
  the polled reader and the board power, Ton and bus sequence this design keeps.
- `drivers/src/base/IEEE802154_Radio.zig`: reported capabilities instead of probing, and an
  ISR that only notifies while the foreground drains until empty. Both are reused.
- [Base driver interfaces](base-interfaces.md): handle and vtable conventions, buffer borrow
  rules and `TestDevice`, reused unchanged.
- Zephyr's sensor read-and-decode API and `sensor_stream` with `SENSOR_TRIG_FIFO_WATERMARK`
  ([docs](https://docs.zephyrproject.org/latest/hardware/peripherals/sensor/read_and_decode.html),
  [6-DoF FIFO sample](https://docs.zephyrproject.org/latest/samples/sensor/6dof_fifo_stream/README.html)):
  configuration kept apart from streaming, and a drain on the watermark. It decodes to `q31`
  with a shift and needs an RTIO bus; this tree has no RTIO executor, and exact integer counts
  need no rescaling, so frames stay raw with an integer scale.
- Linux IIO and its `st_lsm6dsx` driver
  ([IIO core](https://docs.kernel.org/driver-api/iio/core.html),
  `drivers/iio/imu/st_lsm6dsx/st_lsm6dsx_buffer.c`): raw counts plus a per-type scale, a
  hardware FIFO watermark, a mount matrix, and the same LSM6DS3TR-C timestamp data set. It
  anchors chip time to the host time taken when the buffer is enabled and resets the counter
  before it saturates; this design also tracks the chip clock's rate against the host clock,
  because the datasheet gives no ODR accuracy.
- Rust `accelerometer` 0.12.0 ([docs.rs](https://docs.rs/crate/accelerometer/latest)): a
  raw and a scaled accelerometer trait, no gyroscope, FIFO or events. It shows the gap.
- [xioTechnologies Fusion](https://github.com/xioTechnologies/Fusion) v1.3.4 (MIT): the first
  higher-order consumer, traced above.

## Shared patterns

- [Base driver interfaces](base-interfaces.md): handles, borrowing and test devices.
- [Interrupt handling](interrupts.md): the board glue's GPIO interrupt route.

## Phases

1. This design, reviewed.
2. Interface, `Mount`, `TimeSync` (host tests), the nRF TWIM `I2C_Device` adapter, the
   LSM6DS3TR-C implementation with events, XIAO glue, an example that streams frames over USB
   CDC, and the sense self-test extended to FIFO, watermark, overrun recovery, timestamps and
   tap. Hardware: XIAO nRF52840 Sense.
3. MPU-6050 and ICM-20948 adapters, and whichever other IMUs are on the bench.
4. Fusion as a module, with an attitude example.

## Evidence

Phase 2 has host tests for `Mount`, `TimeSync`, configuration encoding, FIFO decode,
overwrite and integrity checks, timestamp repair, tap routing and event reconciliation.
On the XIAO nRF52840 Sense, the sense self-test measures what the design leaves to the
board: the chip's ODR error against the host clock, the near-overrun guard margin, a
latched single tap, and whether a latched tap source survives sensor power-down
(printed as `survived=true` or `false`). The timestamp probe reports the number of
proven torn bursts as information only, and a zero count leaves latching unresolved.
The USB stream example gives loss and rejected bursts rows of their own, and marks a
reconnect with a new header and `gap=1` on the next frame.

## Open questions

- Which other IMUs are on the bench (David is locating them); they pick phase 3's hardware.
  The XIAO ESP32S3 Sense has no IMU (camera, microphone and SD card only, per Seeed's
  [datasheet](https://files.seeedstudio.com/Bazaar/product_pdf/102010635.pdf)).
- The IMU's mounting on the XIAO nRF52840 Sense: `imu_mount` is provisional identity
  until the bench measures the chip axes against the board axes.
- Whether the three timestamp registers latch together cannot be proven from
  outside over I²C. The bench probe reports torn observations as information
  only. A nonzero count proves the bytes can tear, and the double read stays
  because coherent observations cannot establish latching.
- Whether a latched event source survives sensor power-down: DocID030071 and AN5130 do not
  say. The sense self-test leaves a tap unread through power-down and prints the result.
  The production `stop` reads the sources before and after power-down either way.
- Magnetometers (ICM-20948's AK09916) and chips that fuse on board (BNO08x): a
  `Capabilities` extension, after a second consumer needs them.
- Fusion as a wrapped C module (as `modules/openthread` wraps OpenThread) or a Zig port:
  decided in phase 4.
