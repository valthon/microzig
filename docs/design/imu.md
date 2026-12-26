# Inertial measurement units

Covers: drivers/src/base/IMU.zig, drivers/src/imu/, drivers/src/sensor/LSM6DS3TR_C.zig, drivers/src/sensor/MPU_6050.zig, drivers/src/sensor/ICM_20948.zig, drivers/src/root.zig, port/nordic/nrf5x/src/hal/drivers.zig, port/nordic/nrf5x/src/boards/xiao_nrf52840_sense.zig, examples/nordic/nrf5x/src/selftest/sense.zig

## Purpose

`drivers.base.IMU` is one runtime interface for accelerometer and gyroscope chips, and for the
magnetometer that shares such a chip's sample clock and FIFO, so that work above the chip
(attitude fusion with or without heading, gyro bias tracking, motion logging, gesture and wake
logic) is written once and runs on any IMU a board carries. The interface streams timestamped
frames out of the chip's FIFO on its watermark or data-ready interrupt, reports the chip's embedded motion
events (tap, free fall, wake-up, orientation, steps), and says what each chip can do instead of
assuming it. Chip drivers implement it; boards say how the chip is mounted and powered.

It does not do fusion, calibration or filtering: those are consumers (see the consumer trace).
On-chip fusion engines (quaternion outputs) are left out of the first version, and so is a
magnetometer on its own bus with its own clock (open questions).

## Code map

The phase 2 implementation follows this map.

- `drivers/src/base/IMU.zig`: the handle (`ptr`, `vtable`) and the types below, plus
  `TestDevice` and frame scaling helpers.
- `drivers/src/imu/mount.zig:Mount`: a signed axis permutation (one of the 24 proper
  rotations) from the chip frame to the board frame, applied by consumers. Phase 3 adds
  `Mount.compose(first, then) Mount`, so a board turns magnetometer axes into board axes with
  one mount (`imu_mount` composed after `Capabilities.mag.to_chip`).
- `drivers/src/imu/time_sync.zig:TimeSync`: maps a chip sample clock onto the host
  microsecond clock (timing rules). Pure, host-tested. Phase 3 moves its estimator into
  `ChipClock(comptime Count: type)` so that a frame counter can drive it too (interface
  changes in phase 3); `TimeSync` keeps its names and behaviour.
- `drivers/src/sensor/LSM6DS3TR_C.zig`: grows from today's polled reader into the first full
  implementation. `LSM6DS3TR_C.Stream(comptime max_batch_frames)` holds a decode buffer of
  `max_batch_frames × 9` words, which no DMA ever targets. The existing
  `who_am_i`, `configure`, `data_ready` and `read_sample` stay as the chip-level polled API.
- `drivers/src/sensor/MPU_6050.zig`, `ICM_20948.zig`: gain `MPU_6050.Stream(comptime
  max_batch_frames)` and `ICM_20948(options).Stream(comptime max_batch_frames, comptime mag: bool)` in
  phase 3, each with an `imu()` handle, and keep their own polled APIs. `mag` selects the
  AK09916 path; without it the ICM-20948 stream has the MPU-6050's 12-byte record. Both streams take an `I2C_Device`, the chip
  address, a `ClockDevice`, whether an interrupt pin is wired, the SCL frequency and the
  adapter's largest read, as `LSM6DS3TR_C.Stream` does. The polled `MPU_6050` keeps its
  `DatagramDevice`: one struct cannot hold both bus types, and the stream needs the register
  read with a repeated start that the datasheets document (PS-MPU-6000A-00 §9.3, DS-000189
  §6.3) and the `I2C_Device` adapters that the nRF TWIM and RP2xxx ports provide. Each decode
  buffer holds the reachable `Capabilities.max_batch_frames` records (12 bytes, or 21 with
  the AK09916), capped at 21 records without the AK09916 and 12 with it for the ICM-20948;
  no DMA ever targets it.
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
    chip_timestamp: bool,             // frames carry the chip's own sample clock; false:
                                      // time comes from the frame count (timing rules)
    interrupt: bool,                  // a pin is wired that sets `pending` at least once per
                                      // batch while streaming and for every enabled event
    events: EventSet,                 // embedded motion functions offered; a chip that
                                      // needs the pin to find them offers none without it
    bandwidth_select: bool = false,   // `Config.bandwidth_mhz` accepted (phase 3)
    temperature: Temperature = .absolute,
    mag: ?MagCapabilities = null,     // a magnetometer on the IMU's sample clock (phase 3)
};

pub const Temperature = enum {
    none,                             // `read_temperature` returns `InvalidConfig`
    relative,                         // only differences are meaningful, the offset is unspecified
    absolute,
};

pub const MagCapabilities = struct {  // phase 3
    rates_mhz: []const u32,           // the magnetometer's own measurement rates
    ngauss_per_lsb: u32,              // nano-gauss per count, the same at every rate
    to_chip: Mount,                   // magnetometer axes to the accel/gyro chip axes
    streamed: bool,                   // samples ride in the FIFO frames, not only `read_frame`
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
    bandwidth_mhz: ?u32 = null,       // filter 3 dB ceiling for both sensors; null = the
                                      // chip's rule for the rate (phase 3)
    mag_rate_mhz: ?u32 = null,        // null = magnetometer off; else the lowest
                                      // `MagCapabilities.rates_mhz` entry >= this (phase 3)
};

pub const Applied = struct {          // what the chip is actually doing
    rate_mhz: u32, accel_range_g: ?u16, gyro_range_dps: ?u16, batch_frames: u16,
    accel_ng_per_lsb: u32,            // nano-g per count
    gyro_ndps_per_lsb: u32,           // nano-degrees per second per count
    service_deadline_us: ?u32,        // streaming: latest service after the FIFO reaches
                                      // `batch_frames` (the watermark edge, where there is one)
    accel_bandwidth_mhz: ?u32 = null, // filter 3 dB bandwidth; null = sensor off or not
    gyro_bandwidth_mhz: ?u32 = null,  // stated by the datasheet (phase 3)
    mag_rate_mhz: ?u32 = null,        // null = magnetometer off (phase 3)
    mag_ngauss_per_lsb: u32 = 0,      // 0 when off (phase 3)
};

pub const EventConfig = struct {      // physical units; the driver encodes per range and rate
    enabled: EventSet,
    tap_threshold_mg: u16, tap_quiet_ms: u16, tap_shock_ms: u16,
    double_tap_gap_ms: u16,           // second-tap window length, starting after tap_quiet_ms
                                      // (LSM6DS3TR-C: AN5130 §5.5.3; LIS3DH: AN3308 §8.3.6)
    free_fall_threshold_mg: u16, free_fall_ms: u16,
    wake_up_threshold_mg: u16, wake_up_ms: u16,
    orientation_threshold_deg: u8,    // 50, 60, 70 or 80 on the LSM6DS3TR-C
};

pub const Axis = enum { x, y, z };
pub const Face = enum { x_up, x_down, y_up, y_down, z_up, z_down }; // chip axes

pub const MotionEvent = union(enum) {
    tap: struct { axis: Axis, negative: bool, double: bool },
    free_fall, wake_up: struct { axes: ?[3]bool }, // null: the chip does not say which axis
    orientation: struct { face: Face }, tilt, step, significant_motion,
};

pub const Frame = struct {
    timestamp_us: u64,                // host monotonic clock (ClockDevice): at sampling when
                                      // streamed, at the read for `read_frame`
    accel: [3]i32,                    // raw counts, chip axes
    gyro: [3]i32,
    mag: [3]i32 = @splat(0),          // raw counts, magnetometer axes: the latest sample,
                                      // held until the next (phase 3)
    flags: packed struct(u8) {
        accel: bool, gyro: bool, gap_before: bool,
        mag: bool = false,            // `mag` holds a sample taken since `start` (phase 3)
        mag_new: bool = false,        // this frame is the first to carry that sample
        mag_overflow: bool = false,   // that sample saturated; its counts are not a field
        mag_gap: bool = false,        // the magnetometer skipped or lost a sample before it
        _: u1 = 0,
    },
};

pub const Serviced = struct {
    frames: usize,                    // frames written, even if a later operation faults
    lost_frames: ?u32,                // exact loss count only if all losses in the call are resolved
                                      // null also covers loss after the last returned frame
    dropped_events: u16,              // repeats of a queued event that found its slot full
    more: bool,                       // service again before waiting, including for a deferred error
    drained: bool,                    // every whole frame the call's last FIFO level read
                                      // showed was returned, and no frame waits for a time
                                      // anchor, output space or following frames for validation
    lost_since_last: bool,            // this call reports a loss of stream data
                                      // a later frame may carry `gap_before`
};

pub const Error = error{             // bus-independent; drivers map their bus errors
    NotInitialized, NotConfigured, Busy, Faulted, InvalidConfig, NotFound, NotReady,
    BusError,                         // a transfer failed (NACK, arbitration, bus stuck), or
                                      // the bus adapter refused it (its `Unsupported`)
    Timeout,                          // a transfer did not finish in the adapter's timeout, or
                                      // the chip gave no data within the driver's bound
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
far inside any datasheet's sensitivity tolerance. The MPU-6050 and ICM-20948 state counts per
unit (16,384 LSB/g to 131 LSB/dps and below: RM-MPU-6000A-00 §4.17, PS-MPU-6000A-00 §6.1,
DS-000189 §3.1 Table 1 and §3.2 Table 2), so their scales round this way. `i32` leaves room for 20-bit outputs.

The magnetometer scale is nano-gauss per count, the same nano-unit pattern. Gauss is the unit
Linux IIO and Zephyr report fields in, and Fusion takes the magnetometer "in any calibrated
units" (`FusionAhrs.c`, `FusionAhrsUpdate`), so the unit only has to be exact and common. The
AK09916's 0.15 µT per count (AK09916C datasheet 015007392-E-02 §8.3; DS-000189 §3.3 Table 3)
is 1,500,000 nG exactly. A scale that is not a whole number rounds to the nearest nano-gauss:
at most half a nano-gauss per count, 10 ppm of a 0.05 mG/LSB scale, where whole micro-gauss
would err by 1% and whole nano-tesla by 10% at that scale. A `u32` holds 4.29 G per count.
Helpers convert to `f32` gauss and microtesla.

## Invariants

- A driver never touches the bus from interrupt context. `interrupt` sets one atomic pending
  flag and nothing else; every bus transfer happens in the foreground.
- `service` reads whole frames only, starting at a frame boundary, and checks the chip's
  position marker (LSM6DS3TR-C: `FIFO_PATTERN`) before every burst where the chip has one. A
  misaligned FIFO is realigned by discarding words, and the next frame carries `gap_before`.
  A chip without a marker (MPU-6050, ICM-20948) keeps alignment by construction and resets
  the FIFO whenever it cannot prove it (chips without a timestamp or position marker).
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
  predecessor exists. The ordinary cadence window checks the step from the previous
  published tick. Before a period is established, the bounds are half the fast-side period
  and one and a half times the slow-side period. With a period estimate, the bounds are
  half and one and a half times the rounded estimate. A burst whose pattern check fails is
  discarded whole. The driver checks the stored tick and its carry candidates against the
  prediction once anchored. Before anchoring, the reference comes from the previous tick plus
  a known step or from up to two following frames, or three when two leave the first frame
  ambiguous. A frame that needs following frames waits for them, across a burst boundary if
  needed. An anchored outlier that cannot be repaired goes through the ordinary window. A
  missing whole frame after a valid predecessor fails it. A first frame with no previous tick
  is judged by its readings (see "Before an anchor"). One that fits no reading, or fits both
  a torn and a clean reading that stay ambiguous, is dropped with unknown loss, without a
  reset. When the readings identify a clean first frame followed by missing frames, the
  first frame is published and the next frame fails the ordinary window.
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
  itself reports eligible-data loss even if the stream has yet to deliver its first frame.
  A transfer failure affecting only a known span of required startup/reset discards retains
  acknowledged progress, but reports zero loss. A span containing any eligible frame reports
  unknown loss on failure. Before a reliable count is available, the epoch's earliest eligible
  sample time bounds that distinction; a FIFO reset starts a new bound. Wall time alone does
  not turn an unread, known settling span into deliverable data. For frame-count streams,
  overflow and integrity failure invalidate the count evidence, but not an epoch-time proof
  that no eligible sample can yet exist. `stop` and `deinit`, including their FIFO resets,
  deliberately discard without creating stream loss; retained loss from before cleanup remains. A loss resolved during the same service can contribute to
  `lost_frames`. The count uses the chip timestamp jump, unwrapped with the host clock (timing
  rules), and a period band from the longest corroborated run and the current estimate.
  `lost_frames` is null (unknown) if the current estimate is absent or unsettled, either
  endpoint is unbounded, the cadence after the gap cannot be corroborated within the band
  in the reporting call, or the band and endpoint allowance fail to give a unique count.
  An overrun is also reported as unknown loss (see "Timestamp carry tear and repair").
- `timestamp_us` never decreases, and the interval between consecutive frames without
  `gap_before` follows chip time (timing rules).
- Timestamp validation can hold a frame until up to two following frames are read, or three
  when a first frame is ambiguous. This can happen before an anchor, including after startup,
  reset, realignment, a dropped first frame or a period clear, and when an anchored outlier has
  a carry candidate. For watermark-only service, the wait for three followers takes up to three
  slow-side periods at a one-frame watermark, four at a two-frame watermark, or one watermark
  interval at larger watermarks. While a frame is held, `drained` is
  false. Holding preserves ownership, ordering, loss reporting and rejection records.
- `configure` and `configure_events` run only in `idle`, where the sensors are powered down,
  as the embedded-function registers require (AN5130 §2.1). A changed range or rate re-encodes
  the stored `EventConfig`; if a threshold cannot be represented, `configure` returns
  `InvalidConfig` and preserves the last applied configuration.
- `configure` rejects: `batch_frames` above `max_batch_frames`; a rate the bus cannot drain
  within half its bandwidth; a range not in `Capabilities`; a `rate_mhz` above every
  supported rate (any other value is rounded up to the lowest supported rate at or above it,
  which `Applied` reports); and all accelerometers and gyroscopes off.
- `start` rejects with `InvalidConfig` when `.stream = true` and `batch_frames` is 0 or a
  supported accelerometer or gyroscope is configured off. A chip with no gyroscope
  streams with `gyro_range_dps` null. For the LSM6DS3TR-C, FIFO writes follow the
  accelerometer and gyroscope data-ready, with a FIFO rate
  no higher than both sensors' rates (DS §5.5), and ST's timestamp batching sequence runs
  with the accelerometer on (AN5130 §8.8); the NuttX driver reports a stalled FIFO on this
  part with either sensor powered down. On the MPU-6050 and ICM-20948 the frame layout holds
  both sensors, and with the gyroscope off the sample clock falls back to the internal
  oscillator (RM-MPU-6000A-00 §4.29; DS-000189 §14.6), whose tolerance is several times the
  PLL's (PS-MPU-6000A-00 §6.6; DS-000189 §3.4 Table 5). A consumer that wants the
  accelerometer alone on one of these three chips polls it in `sampling`. The driver also
  rejects any enabled event with the accelerometer off (every embedded function runs on accelerometer data);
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
  true })` with `fifo_frames` 0, `start(.{ .stream = true })` with the magnetometer on when
  `MagCapabilities.streamed` is false, and `configure_events` with a bit `Capabilities.events`
  lacks.
- Chip axes in, chip axes out. Only `Mount` moves axes into the board frame, and only boards
  define mounts. Magnetometer counts stay in the magnetometer's own axes, which can differ
  from the accelerometer's in the same package (the ICM-20948's do, DS-000189 §15 Figures 12
  and 13); `MagCapabilities.to_chip` turns them into the chip axes and the board's
  `imu_mount` follows, composed into one `Mount`.
- Magnetometer (phase 3). `configure` rejects with `InvalidConfig`: `mag_rate_mhz` when
  `Capabilities.mag` is null, above every `MagCapabilities.rates_mhz` entry, or above the
  applied frame rate (every magnetometer sample must reach at least one frame). A frame's
  `mag` holds the latest sample taken since `start` and repeats it until the next, so a
  consumer that updates per frame (Fusion) always has one; `mag_new` marks the one frame per
  sample that first carries it, and a consumer that needs the sample's own time uses that
  frame's `timestamp_us` with the bound each chip's tables give. A sample identical in every
  byte to the one before it can go unmarked: its frames carry the same `mag` either way, and
  each chip's rules say when. `mag_overflow` marks a
  sample whose counts are not a field measurement; the counts are still delivered.
  `mag_gap` marks a sample after one the chip skipped or the driver could not read: the first
  new sample in a frame the chip wrote after the failure, so the mark is never early. `stop`,
  `deinit` and every FIFO reset clear `mag`, so the first frame after them carries none until
  a fresh sample arrives. `gap_before` still means a lost frame only. In `sampling`,
  `read_frame` fills the same fields, judged against the sample the previous `read_frame`
  returned: samples taken between two calls and never returned are not gaps, as IMU samples
  between two calls are not.
- Filter bandwidth (phase 3). `bandwidth_mhz` null selects each chip's documented rule for the rate.
  On the MPU-6050, ICM-20948 and LIS3DH that is the widest setting whose 3 dB bandwidth is at most
  half the rate. A value selects, per sensor, the widest setting whose 3 dB bandwidth is at or below
  it, independent of the rule (a consumer can trade aliasing for delay); `InvalidConfig` when no
  setting is that narrow or `Capabilities.bandwidth_select` is false. `Applied` reports the
  bandwidths the datasheet states for the chosen settings.

## Design tables

The tables are for the LSM6DS3TR-C implementation on the XIAO nRF52840 Sense, the first and the
reference one. Every other implementation fills the same tables in its own section: the
MPU-6050 and ICM-20948 follow the stream example below.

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
| `read_frame` | `NotInitialized` | `Busy` (sensors off) | run, never waits (the [LIS3DH](lis3dh.md) does, with a bound, after a long gap between calls): `NotReady` until the settle time after `start` has passed (timing budget) and whenever `STATUS_REG` shows no new data; the first read after settling also flushes any output held by BDU and returns `NotReady`. Otherwise one burst of the output registers, stamped with the host clock read after it | `Busy` (the FIFO owns the data) | `Faulted` |
| `read_temperature` | `NotInitialized` | `Busy` (sensors off) | run | run | `Faulted` |

`stop` discards the frames still in the FIFO and does not count them: the chip gives no
bounded way to stop the FIFO and then count it (a rate change takes effect only after the
current period, AN5130 §3.9). A consumer that needs every frame calls `service` until
`drained` before `stop`. A call can return zero frames while waiting for an anchor or for
following frames, or after resetting an unsafe backlog. The call reports the reset through
`lost_since_last` even if no later frame carries `gap_before`. Stop discards frames sampled
after the last drain and any held frames without reporting loss. A held frame is decided
when its followers arrive. While it waits, `drained = false` tells the caller to keep servicing.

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
| Frame hold for timestamp references | up to three raw frames, for at most three slow-side periods at a one-frame watermark, four at a two-frame watermark, or one watermark interval at larger watermarks | "Timestamp carry tear and repair" | delivery latency, `drained` |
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
  timestamp (MPU-6050, ICM-20948) use the frame count as chip time, with the pair defined
  under "Time from the frame count" below.
- **Loss precision.** The period band runs from the smaller to the larger of the longest
  corroborated run's mean and the current, settled estimate, widened by the period allowance
  `max(1 tick, P / 385)` and the run's endpoint quantization. A timestamp jump gives a
  count only when the fewest and the most whole periods that fit it, with `2t` of endpoint
  allowance, agree, and both endpoints are bounded (see "Timestamp carry tear and repair").
  The cadence after the gap must also agree with the band in the same call.
  A service result carries a numeric count only when every loss recorded in that call is
  resolved exactly. Any unresolved loss, including an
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

The chip driver keeps the first rejection record until the consumer clears `rejection`.
A cadence drop or reset records the retained frames followed by the new burst. If that sequence
exceeds the record's capacity, the raw words start at the rejected frame and include the
lookahead used in the decision. The index points to the rejected frame in those words.
The record also holds the previous tick when available, the ordinary cadence bounds, and the
pattern and depth before and after the new FIFO read. A pattern or overrun rejection during a
FIFO read records the burst affected by that fault.

The stream example sends the record as one `reject` row with decoded ticks and raw words
before it services the chip again, and keeps it across a USB reconnect until the row is
confirmed. The inclusive bounds describe the ordinary step check. Startup readings and repair
projections can reject a frame even when a step fits those bounds.

### Timestamp carry tear and repair

XIAO nRF52840 Sense captures at 104 Hz show occasional FIFO timestamp tears near a low-byte
carry. The neighbouring ticks place the timestamp at the carry boundary, while the stored upper
bytes hold their pre-carry value and the low byte varies. The sample words are continuous with
their neighbours. ST documents the FIFO byte layout in AN5130 Rev 1 §8.8, Table 73. The tear is
an observation from the captures. The repair model assumes that a torn tick is earlier than the
true tick by 1 to 256 ticks and that the true tick is `B - 1` or `B`, where `B` is a multiple
of 256.

| Previous / stored / next tick | Stored timestamp | Value from the neighbours |
| --- | --- | --- |
| 0x481979 / 0x481A00 / 0x481C85 | low byte 0x00 | 0x481AFF |
| 0x8FCD79 / 0x8FCE00 / 0x8FD086 | low byte 0x00 | 0x8FCEFF |
| 0x5B237A / 0x5B2400 / 0x5B2686 | low byte 0x00 | 0x5B2500 |
| 0x8F7779 / 0x8F7834 / 0x8F7A86 | low byte 0x34 | 0x8F78FF |

#### State

The driver predicts the next tick from a period estimate in units of 1/256 tick (`period_q8`)
and an anchor holding a tick and the number of frames published since it. A settle count
records how many corroborated updates the estimate has had since it was set, saturating at 64.
An endpoint flag records whether the last published tick is a bounded endpoint (see "Loss
count"). Up to two raw frames are held, or three when a first frame waits for a third
follower. Every buffer that carries held frames, including the ready-frame buffer that
publishes them, is sized for the largest hold. All of this is foreground-owned, like the
decode buffer.

- `start` and `configure` clear the period, the settle count and the held frames.
- FIFO reset and realignment keep the period and the settle count, and clear the anchor,
  anchoring candidate, establishment step, both failure counters, the current run and the
  previous tick.
- Clearing the period clears the settle count and the state that reset clears, except the
  previous tick.

#### Prediction, tolerance and candidates

The projection `project(n)` is the anchor tick plus `round(n * period_q8 / 256)` modulo 24
bits. The predicted tick `pred` is `project(anchor.frames + 1)`. Tick differences used for
prediction are signed modulo 24 bits.

The tolerance is `t = 8 + floor(P / 64)`, where `P` is the period in ticks that the reference
uses: the rounded estimate once one exists, otherwise the step the reference is built from.

- **The fixed part** covers the steps measured on the board: 104 Hz steps within one tick of
  nominal, and at 416 Hz steps within one tick with a rare step of four to five ticks. It also
  covers 25 µs quantization and the estimate's own error.
- **The proportional part** allows for gradual period drift at the slow rates. There is no
  board data below 104 Hz (open question).

A reference is near a carry when `B - 1` or `B` is within the carry threshold, where `B` is the
nearest multiple of 256 modulo 24 bits. That threshold is `t` for the anchored prediction
(A1, A2), the anchoring projection (W3), and the forward and midpoint references (P1, P5).
Near a carry, the stored tick must be within one tick of the reference to corroborate W3 or
qualify as a bounded endpoint. The backward reference has a wider stored-tick window,
`t + r`. Whether the first frame is bounded comes from its readings (R1 to R3). The slowest
FIFO ODR (DS §9.8, Table 41) bounds the largest period at establishment, so `2t + 1` stays
below the 256-tick carry spacing at every rate.
Because `t` is also below half a period at every ODR the stream accepts, one tolerance window
never holds two frames.

The carry candidates are the stored tick with its low byte cleared plus 0xFF, and plus 0x100,
modulo 24 bits. They cover a carry into either upper byte and the 24-bit wrap. The two
candidates are adjacent ticks, so both can lie within `t` of a reference. The driver uses the
candidate closer to the reference, and only when it is within `t`. A tie goes to the `+ 0x100`
candidate; with whole-tick references the two distances always differ by one, so the tie rule
only makes the choice total. The captured tears need the closer-candidate rule: three resolve to
`B - 1` and one to `B`.

The ordinary window checks the step from the previous published tick and passes when there is
no previous tick. Before a period is established, its bounds are half the fast-side period and
one and a half times the slow-side period. With an estimate, they are half and one and a half
times the rounded estimate. Rejection diagnostics report the bounds in force.

#### Before an anchor

Without an anchor there is no prediction. The reference for a frame comes from frames that do
not depend on it:

- **Forward reference:** with a previous tick and a known step, the previous tick plus that
  step. The known step is the rounded estimate, or the establishment step when there is no
  estimate.
- **Midpoint reference:** with a previous tick, half the span from the previous tick to the
  next frame, added to the previous tick. It is used only when that span is within a quarter
  of the step `q` of `2q`.
- **Backward reference:** with no previous tick, the next frame minus `q`.

`q` is the estimate when one exists. Otherwise, with a known establishment step and a single
follower, `q` is that step; with two followers, `q` is the step between them.

For the backward reference, let `j` be five ticks, the largest step deviation in the XIAO
nRF52840 Sense captures at 416 Hz described above. The current frame's true interval to its
first follower can differ from nominal by `j`. If `q` is measured from the next interval, it
can differ from nominal by `j` in the opposite direction, so the backward reference error
bound `r` is `2j`. If `q` comes from the estimate, `r` is `j` plus the estimate error
allowance. Use the loss-count period allowance rounded up, cover at least `j` before the
estimate settles, and allow one more tick for rounding the estimate to a whole tick.

**Readings.** With no previous tick, the frame `n0` and its followers `n1` and `n2` are judged
by readings. Each reading assumes at most one anomaly among the three frames.

| Reading | Assumes | Ticks compared |
| --- | --- | --- |
| C | all clean | `n0`, `n1`, `n2` as stored |
| T0 | `n0` torn | the closer carry candidate of `n0`, `n1`, `n2` |
| T1 | `n1` torn | `n0`, either carry candidate of `n1`, `n2` |
| T2 | `n2` torn | `n0`, `n1`, either carry candidate of `n2` |
| G | whole frames missing between `n0` and `n1` | `n0`, `n1`, `n2` as stored, with `k` steps from `n0` to `n1`, `k` at least two |

A reading fits when its step from `n1` to `n2` passes the ordinary window and, with an
estimate, is within `t` of the estimate, and its span from `n0` to `n1` is within `t + k r` of
`k q`. Here `q` is the estimate, or the reading's own step from `n1` to `n2`, and `k` is one
except in G. For G, only the two whole numbers of steps nearest the span need testing, because
`r` is below `q`. C and T0 together are the backward check: the stored tick, or its closer
carry candidate, within `t + r` of `n1 - q`. When a third follower `n3` is held, a reading
also needs its step from `n2` to `n3` to fit, with `n2` taken as that reading has it.

A frame that cannot be judged from frames already published waits:

| Frame | Waits for | Happens |
| --- | --- | --- |
| No previous tick | two following frames | the first frame after `start`, a FIFO reset or a realignment, and the frame after a dropped first frame |
| No previous tick, and a torn and a clean reading of the frame both fit without C | a third following frame | a first frame whose stored tick is near a carry |
| Previous tick but no known step | two following frames | the second frame after `start`, the second after a FIFO reset or realignment when there is no estimate, and the first frame after a period clear |
| Previous tick and known step, forward check failed | one following frame | any pre-anchor frame whose stored tick is more than `t` from the forward reference |

A waiting frame is held raw, across a burst boundary if needed, together with any following
frame already read, at most three frames. While a frame is held, `service` reports
`drained = false`. The held frame is decided when a later service reads its followers.

The rows below are evaluated in order for each frame without an anchor. "Continue" means the
frame goes on to the ordinary-window rows with the tick chosen.

| # | Condition | Foreground action |
| --- | --- | --- |
| P1 | Previous tick and known step, stored tick within `t` of the forward reference | Continue with the stored tick. |
| P2 | Not enough following frames yet | Hold the frame as in the table above. |
| P3 | Two followers, and their step fails the ordinary window or, with an estimate, differs from it by more than `t` | The followers give no reference. Continue with the stored tick. With no previous tick, the one anomaly the model allows is among the followers, so the stored tick is bounded when there is no estimate or the estimate is settled. |
| P4 | Previous tick, and the span to the next frame is more than `q / 4` from `2q` | The neighbours give no reference. Continue with the stored tick. |
| P5 | Previous tick and stored tick within `t` of the midpoint | Continue with the stored tick. |
| P6 | Previous tick and no carry candidate within `t` of the midpoint | Continue with the stored tick. |
| P7 | No previous tick | Decide by the readings (R1 to R5). |
| P8 | Previous tick and a carry candidate within `t` of the midpoint | Continue with the closer carry candidate. Count the repair and set the `timestamp_repair` reason. |

| # | Readings that fit | Foreground action |
| --- | --- | --- |
| R1 | Some reading other than T0, and not T0 | Continue with the stored tick, bounded. |
| R2 | C and T0 | Continue with the stored tick, unbounded. |
| R3 | T0 alone | Continue with the closer carry candidate, bounded. Count the repair and set the `timestamp_repair` reason. |
| R4 | T0 and one of T1, T2 or G, without C | Hold for a third follower and judge again with it. If the readings still disagree, record the raw frames, drop the frame, mark unknown loss and record the `cadence` reason. Keep the FIFO running. The next frame has no previous tick. |
| R5 | None | Drop as in R4. |

Then, for every frame that continued:

| # | Condition | Foreground action |
| --- | --- | --- |
| W1 | The step from the previous tick fails the ordinary window | Reset the FIFO and report loss. |
| W2 | No period estimate | Publish. Save the step. When two successive steps differ by at most two ticks, set the estimate to their mean, clear the settle count, anchor, and start a cadence run with both intervals. |
| W3 | Period estimate, no anchor | Publish. Project one interval from the previous anchoring candidate. Anchor when the tick is within `t` of that projection away from a carry, or within one tick near a carry, and start the run with that interval. Otherwise save the tick as the next candidate. Four failed pairs clear the period. |

A held frame that is published, as stored or repaired, therefore goes through the same window,
establishment and anchoring steps as any other pre-anchor frame. Its tick becomes the previous
tick for the next frame.

**Why the readings decide the first frame.** With no previous tick, an outlying stored tick has
three explanations inside the model: the frame tore, a follower tore and moved the reference, or
frames are missing before the first follower. Each explanation is a reading. The true reading
always fits when there is no estimate or the estimate is settled, because its allowances cover
the board's step jitter and the reference error. With an unsettled estimate the followers' step
check can reject the true reading. If that check fails, P3 leaves the tick unbounded, so no
count depends on it. The driver acts only on what every fitting reading says about the first
frame.

When T0 does not fit, the frame is not torn and its stored tick is the true tick. When T0 alone
fits, the frame is torn, and its closer carry candidate is within one tick of the true tick.
When C and T0 both fit, the stored and true ticks both lie within `t + r` of the reference, so
the stored tick is kept but cannot bound a count. When T0 and a clean reading other than C
both fit, a third follower decides between them where it can, and otherwise the frame is
dropped with unknown loss. The FIFO keeps running, because no frame is known to be missing. A
clean first frame followed by missing frames is published when only clean readings fit, and the
next frame fails the ordinary window (W1), which resets the FIFO and reports the loss.

#### Anchored

| # | Condition | Foreground action |
| --- | --- | --- |
| A1 | Within `t` of `pred` away from a carry, or within one tick of `pred` | Publish as stored. The anchor span divided by the number of intervals gives a period measurement. Move the estimate one sixteenth of the way toward it, add one to the settle count, add the span and intervals to the run, and anchor here. |
| A2 | More than one tick from `pred` but within `t` near a carry | Publish as stored. Advance the frame count without changing the period, anchor tick or run. When the frame count is already at least three, anchor here instead and break the run. |
| A3 | Outside `t` with the closer carry candidate within `t` of `pred` and the required followers available | Check each follower against its own projection with tolerance `t`. If either falls outside its window, decide by A5. When both fit, publish the candidate, advance the frame count as in A2, count the repair and set the `timestamp_repair` reason. |
| A4 | Outside `t` at burst end with either following frame not yet read, the closer carry candidate within `t` of `pred`, and every following frame already read within `t` of its projection | Hold up to two raw frames and report `drained = false`. Decide the frame by A3 or A5 when the following frames arrive. |
| A5 | Outside `t` with no fitting carry candidate, or with a fitting candidate ruled out by a follower | If a follower rules out repair, record the rejection, reset the FIFO and report loss even if the stored step fits the ordinary window. If no candidate fits, apply the ordinary window. On a pass, publish, increment the anchor frame count and the miss count, and break the run. On a failure, record the rejection, reset the FIFO and report loss. At the miss limit, clear the period. Anchoring clears the miss and failed-pair counters. |

A tear followed by a missing frame fails A3 because the next frame sits a period past its
projection. A5 resets the FIFO and reports loss.

| Event | Action |
| --- | --- |
| `stop` or `deinit` | Discard held frames under the stop contract, without stream loss. |
| Fault, or a FIFO integrity reset | Discard held frames and report them as loss under the loss rules. |

The frame count reaches at most four, so the current-frame prediction spans at most five periods
and repair lookahead spans at most seven.

Anchored neutral (A2) and repaired (A3) frames contribute no interval to the estimate or the
run. A frame repaired before an anchor (P8) contributes its step to establishment (W2) and can
therefore start the run: its reference came from neighbours on both sides that do not depend on
it. A repaired frame reports no loss and no gap of its own. The foreground-owned, saturating
`repaired_timestamps` counter is cleared at start and included in the stream diagnostics and
loss rows.

#### Delivery latency

Only frames at the end of a read wait for timestamp validation, in the pre-anchor waits and
A4 above. The service that reads the required followers decides the held frame. For
watermark-only service, the worst case is a held frame at the end of a batch. The next
watermark comes after another `batch_frames` samples, so the wait for `k` followers is at
most `ceil(k / batch_frames)` watermark intervals. The table gives the equivalent in
slow-side sample periods, using 90% of nominal ODR.

| Watermark | One follower | Two followers | Three followers |
| --- | --- | --- | --- |
| One frame | 1 | 2 | 3 |
| Two frames | 2 | 2 | 4 |
| Three or more frames | `batch_frames` | `batch_frames` | `batch_frames` |

Held frames do not delay the FIFO deadline: they are already out of the FIFO. While a frame is
held, `drained` is false. A consumer draining before `stop` keeps calling `service`, and the
held frame is published once its followers are read. Followers of a frame that has anchored are
never held for lack of a reference, so the drain ends.

#### Loss count

`lost_frames` is a count or null. A count is given only when the evidence admits a single
value, on the assumption that the period stays within the band across the gap (see "Limits of
the repair model"). The count needs:

- **A current, settled estimate.** With no estimate (never set, or cleared after two misses or
  four failed pairs), the count is null. The estimate counts as settled after 64 corroborated
  updates since it was set: an establishment error of up to five ticks, the board's largest
  step, decays to `5 * (15/16)^64`, below a tenth of a tick.
- **Bounded endpoints.** Both the last tick before the gap and the first tick after it must be
  bounded. A1 accepts a tick within one tick of its reference, or within `t` when the
  reference is away from a carry. Its endpoint is bounded only if the anchor was already
  corroborated. When A2 or A3 moves the anchor without corroboration, the next A1 restores
  corroboration for subsequent frames. A repair in A3 qualifies as a bounded endpoint only
  when it uses a corroborated anchor and leaves that anchor in place. Agreement of the
  followers with the projections does not independently verify the repaired tick.
  W2 and W3 start with a corroborated anchor only when both the previous and current ticks
  are bounded. P1 and P5 use the same acceptance rule as A1 and require a bounded previous
  tick, as does the midpoint repair in P8. The no-previous-tick readings bound the stored
  tick in R1 and the repaired tick in R3 under the one-anomaly model. R2 leaves the endpoint
  unbounded. P3 qualifies only without a previous tick and with either no estimate or a
  settled estimate. A2, A5, P4 and P6 leave the endpoint unbounded.
  Bounded is an acceptance decision. The stored tick can differ from the true tick by more
  than one tick. The count calculation allows `t` per endpoint, evaluated at the low end
  of the period band.
- **Corroborating cadence after the gap.** Every fitting reading must place the interval
  between the followers within the pre-gap period band, including the next interval when
  a third follower is held. If follower evidence is unavailable or any fitting reading
  places an interval outside the band, the reporting call gives an unknown count.

The period band runs from the smaller to the larger of the longest corroborated run's mean and
the current estimate, widened on each side by `d + 2 / k` ticks. `k` is the run's interval count
and `2 / k` its endpoint quantization. `d = max(1 tick, P / 385)` is the allowance for the
estimate's error from the true period:

- At 104 Hz and above, keep a one-tick allowance. Ordinary step jitter dominates the settled
  estimate error. The rare 416 Hz step contributes a transient of five sixteenths of a tick.
  The simulated maximum settled error was about 0.9 tick, against about 1.08 ticks needed for
  a wrong count at 104 Hz.
- Below 104 Hz, `d` scales with the period, on the assumption that drift is a fraction of the
  rate. There is no board data at those rates (open question).

The endpoint allowance `E` is `2t`, with `t` taken at the band's low end. `lost_frames` is a count
only when the fewest and the most whole periods that fit the gap agree:
`ceil((gap - E) / high) = floor((gap + E) / low)`. The count is that number minus one. Otherwise
it is null.

When the true period is inside the band and the gap is within `E` of a whole number of true
periods, the count is exact for gaps strictly below `(low - 2E) / (high - low)` periods. At equality,
adjacent interval counts can share an endpoint. From that point on, the count depends on
whether the bounds still agree. The table approximates the cutoff for a long run whose mean
is close to the estimate, so the band is about `2d` wide:

| Rate | `t` | `d` | `E` | Approximate cutoff (periods) |
| --- | --- | --- | --- | --- |
| 12.5 Hz | 58 | 8.3 | 114 | about 178 |
| 26 Hz | 32 | 4.0 | 62 | about 176 |
| 52 Hz | 20 | 2.0 | 38 | about 173 |
| 104 Hz | 14 | 1.0 | 26 | about 165 |
| 208 Hz | 11 | 1.0 | 20 | about 75 |
| 416 Hz | 9 | 1.0 | 18 | about 29 |

The FIFO loss policy reports an overrun as unknown loss, regardless of whether the timestamps
would yield a unique count.

When the true period stays inside the band throughout the gap and the gap error fits the
endpoint allowance, the true interval count is among the candidates. A wrong pre-anchor
repair that starts the run can shift the run mean toward the estimate and narrow the band.
If a repair widens the band by expanding its bounds and the gap error still fits the endpoint
allowance, the true count remains a candidate. The wider band can make the count ambiguous.
The cadence check after the gap does not establish that the period stayed inside the band
during the gap.

#### Limits of the repair model

A tick inside the stored acceptance window is published as stored, including a tear that lands
in that window. The first frame can retain a tear when it fits both C and T0 (R2).
Its tick is unbounded, but its step can still seed establishment (W2), so the error can reach
the first estimate and the first cadence run. Corroborated updates reduce the estimate's share
of it; the run's share stays in that run's mean. The true timestamp error can be up to
`t + 2r` when the true and stored ticks lie on opposite sides of the reference. A tick kept by
R2 is unbounded. Distinguishing an accepted tear from a clean outlier needs more precise jitter
data.

The first establishing estimate is the mean of two steps. When both steps carry the rare large
step in the same direction it can be off by more than one tick. The driver carries the
estimate forward, so later frames can still see the establishment error. Corroborated updates
gradually correct it, and the count calculation requires a settled estimate.

When an anchored stored tick falls outside `t` and its closer carry candidate fits, cumulative
jitter can still put a follower outside its projection window. The driver then records the
rejection, resets the FIFO and reports loss even if the stored step fits the ordinary window.
Keeping the follower window tight makes moving a clean tick onto a carry unlikely, but does
not rule it out: when the projection error accumulated over the frames since the anchor
approaches `t`, a clean tick can fall outside its window while its carry candidate and both
followers fit their projections. A clean frame with the same readings
can also trigger this reset.

When the period is within the tolerance of a multiple of 256 ticks, successive frames can
keep landing near carries. Those frames can move the anchor without corroborating the
period. The estimate can stay unsettled and loss counts stay null. If the estimate settled
before the frames reached the carries, an anchor taken from an uncorroborated frame bounds no
endpoint until A1 confirms it; the confirming frame itself stays unbounded. Two tears in
adjacent frames can pass that confirmation, which is outside the model. Carry-aligned frames
also stop corroborating the period, so the band can go stale; a true period outside the band
violates the count's assumption and can make a count wrong even with clean endpoints.

The cadence check after a gap reads single intervals, so it cannot tell a period change during
the gap from step jitter of the same size. A count assumes that the period across the gap
stays within the band. A change during the gap that one post-gap interval does not expose can
make the count wrong.

The estimator assumes gradual drift. An abrupt period change, a missing frame immediately before
or after a tear, two tears within three frames, and jitter as large as `t` fall outside the
repair model. A missing frame with a valid predecessor is an integrity failure (A5). With no
predecessor, a first frame that fits no reading, or whose torn and clean readings stay
ambiguous, is dropped (R4, R5). At 208 Hz and 416 Hz, a first-frame tear of one or two periods
also fits G, so such a frame is dropped rather than repaired. Two anomalies among a first frame
and its followers, such as a missing frame before a torn follower, fall outside the model and
can repair a clean first frame onto a carry.

No other validator is relaxed. FIFO overrun and pattern or realignment failures undermine word
ownership and axis alignment, so timestamp corroboration cannot repair them, and they keep their
reset and loss policy. Free-running timestamp reads already use paired reads with bounded
retries, and a time-anchor failure defers FIFO consumption. Configuration and motion-event
validation have no redundant observation that could establish a corrected field.

### Validated frames waiting for output space

Timestamp-reference waits (pre-anchor frames and anchored outliers) keep at most three raw
frames and may wait for new hardware data. Output waits queue at most three fully validated,
timestamped frames. The next service returns queued output before any bus access, time-anchor
refresh or deferred error. Such a return sets
more=true and drained=false. A later service reconciles FIFO status and retained reports, so an
empty FIFO can finish draining without a new hardware frame. Queued frames survive faults and
FIFO integrity resets. Stop and deinit discard them under the same stop contract, and start
clears the queue. Both queues are foreground-owned.

Raw frames wait only for the following frames their timestamp reference needs, and
validated output waits only for caller space. Validated output is available independently of
FIFO depth, the watermark and a fresh clock anchor.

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

## Chips without a timestamp or position marker

The MPU-6050 and ICM-20948 FIFOs hold sample bytes only: no chip timestamp, no pattern index
and no watermark that the datasheets document. This section holds what both implementations
share. Their own tables follow it. Citations are to RM-MPU-6000A-00 Rev 4.2 (RM),
PS-MPU-6000A-00 (PS) and DS-000189 Rev 1.6 (DS). PS citations are to Rev 3.3: Rev 3.4 is the
latest, but no copy of it was reachable, so its changes are not reflected here.

### FIFO frame and alignment

- **Frame.** Accelerometer X, Y, Z then gyroscope X, Y, Z, each big-endian, 12 bytes; the
  temperature is not queued. The MPU-6050 writes enabled registers in register order (RM §4.31:
  `ACCEL_XOUT_H` 59 to 64, then `GYRO_XOUT_H` 67 to 72, with `FIFO_EN` = 0x78, §4.6). The
  ICM-20948 enables the same set with `FIFO_EN_2` = 0x1E (DS §8.57) and `FIFO_EN_1` = 0
  (§8.56); the DS does not state the record order, so the driver follows PX4's register-order
  layout (prior art) and the order is an open question with a bench check. With the AK09916,
  `FIFO_EN_1` = 0x01 (`SLV_0_FIFO_EN`) adds the nine bytes slave 0 reads into
  `EXT_SLV_SENS_DATA_00` to `_08` (DS §4.12: slave 0–3 results "can be written to the FIFO";
  §8.32 to §8.40), a 21-byte record. The driver expects them after the gyroscope, in register
  order (`EXT_SLV_SENS_DATA_00` is 0x3B, after `GYRO_ZOUT_L` at 0x38 and the unqueued
  temperature); that is part of the same open question. `record` below is 12 or 21.
- **Alignment by construction.** Nothing marks a frame boundary, so the driver never lets the
  read position leave one. The FIFO is reset with writes stopped, and writes resume with whole
  frames at the sample rate (RM §4.27 and §4.31; DS §8.57 and §8.58). Every read takes
  `floor(count / record)` frames, never more than the count (RM §4.31: reading an empty FIFO
  repeats the last byte), and nothing else reads `FIFO_R_W`.
- **Count, then data.** Each pass reads the count high byte first in one two-byte burst, which
  latches both bytes (RM §4.30; DS §8.60), then reads whole frames from `FIFO_R_W` in bursts
  (PS §7.17 and DS §4.16: the FIFO supports burst reads). Each burst is one register read of at
  most the adapter's largest read and the decode buffer, as on the Sense.
- **Remainder check.** The count is in bytes (RM §4.30; DS §8.60), and neither datasheet says
  whether a count can land inside a frame write. A remainder of the count modulo `record` is
  tolerated once (the next frame may be mid-write). The same nonzero remainder in two consecutive
  count reads with no growth between them is an integrity failure: the driver resets the FIFO
  and reports the loss as unknown.

### Overflow

The count only grows between the driver's reads, because only the driver removes bytes. An
overflow since the last read therefore leaves the count within one frame of capacity at the next
read, and an overflow during a pass needs more arrivals than the pass's guard. Two detectors:

- **Count threshold.** A count at or above `capacity − guard_bytes` is treated as an overflow.
  `guard_bytes` is `record` times the arrivals at the fast-side rate during one count read and
  the pass's bursts, rounded up, plus one record: the LSM6DS3TR-C guard computed in bytes. Linux
  keeps a three-sample margin for the same reason (prior art).
- **Overflow flag.** MPU-6050 `INT_STATUS.FIFO_OFLOW_INT` (bit 4, RM §4.16); ICM-20948
  `INT_STATUS_2.FIFO_OVERFLOW_INT[4:0]` (DS §8.14), where any bit of `INT_STATUS_2 & 0x1F`
  counts. With a single FIFO (`FIFO_CFG` = 0, DS §8.64) only bit 0 should set; counting every
  bit can only cause an unneeded reset, never a missed one. The status is read on every wake
  (Notification), after the last burst of every pass, and once in each reset to clear it. This
  catches an overflow while the host was preempted between the count read and the burst, which
  the threshold cannot see. Linux reports that acknowledging interrupts through the status
  register is unreliable on some parts; that remark is about clearing a latched pin, so the flag
  serves as a detector here and the count stays the first one.

What survives an overflow differs by chip:

| Chip | FIFO mode when full | Frames in the FIFO | Loss | Source |
| --- | --- | --- | --- | --- |
| MPU-6050 | stream only: the oldest bytes are lost, so the read position may have moved | discarded with the pass | unknown (`lost_frames` null) in the detecting call | RM §4.31; `CONFIG` has no mode bit (§4.3) |
| ICM-20948 | snapshot (`FIFO_MODE` = 0x01): "when the FIFO is full, additional writes will not be written", so the oldest frames are intact | published over this and later calls by the overflow drain below, when a usable anchor exists; otherwise discarded | unknown, after the intact frames, in the detecting call | DS §8.59 |

The MPU-6050 then resets the FIFO, rebases the clock and marks the next frame `gap_before`.

**ICM-20948 overflow drain.** `streaming` has a sub-state, `overflow_drain`, entered when
either detector fires:

1. Leave `FIFO_EN_2` and `FIFO_EN_1` unchanged: the complete record layout stays enabled
   (DS §8.56–§8.59). Disabling them in separate transactions would allow partial-layout writes.
   `USER_CTRL.FIFO_EN` cannot stop DMA writes (§8.2), and holding `FIFO_RST` would erase the
   prefix (§8.58), so neither is a non-destructive write barrier.
2. Read the count again and freeze a logical prefix: `n = floor(count / record)` frames,
   indices `consumed` to `consumed + n − 1`. Snapshot mode never replaces unread bytes, so
   this prefix stays intact while complete-layout writes append after it, including when reads
   free space. The count may keep growing; later arrivals and any trailing partial record
   from a full FIFO are outside the prefix and are discarded by reset.
3. Publish the `n` frames in order over this and later calls, one batch per call (never more
   than the output slice), timed by `ChipClock` from the anchors taken before the overflow. No
   pair is taken in this sub-state: only the frozen prefix belongs to the drain. While frames remain,
   the call returns `more = true` and `drained = false`. Frames that do not fit stay in the
   FIFO, not in the output queue, so the two-frame queue for validated frames is not involved.
4. After the last of them, run the reset sequence (which discards later arrivals), rebase
   `ChipClock`, and leave `overflow_drain`. The first frame after the reset carries
   `gap_before`.

No frame is published with a guessed time. If no anchor is usable when the overflow is
detected (none since the last reset), or the last one passes the 100 s anchor limit during the
drain, the frames still in the FIFO are discarded and the reset runs at once. The call that
detects the overflow reports the loss: `lost_since_last` = true and `lost_frames` null (the
unknown loss lies after every frame that call or the drain can return, which the `Serviced`
contract covers). Later drain calls report no further loss. `stop` and `deinit` during the drain
discard the rest under the stop contract.

### FIFO capacity

| Chip | Capacity | Frames | `max_batch_frames` | Source |
| --- | --- | --- | --- | --- |
| MPU-6050 | 1024 bytes | 85 | 42 | PS §7.17 |
| ICM-20948 | 512 bytes assumed | 42 | 21 | DS §4.16 says 4 kbytes but "will vary depending on DMP feature-set"; PX4 and Klipper both use 512 (prior art). Assuming the smaller size is the safe side: a larger FIFO only makes the threshold early. Open question, measured on the bench |
| ICM-20948 with the AK09916 (21-byte record) | 512 bytes assumed | 24 | 12 | as above |

`Capabilities` cannot depend on `Config`, so `ICM_20948(options).Stream(_, true)` reports the
magnetometer layout (24 frames, at most 12 per batch) whether or not `mag_rate_mhz` turns the
magnetometer on; every `batch_frames` it accepts is accepted in both layouts. `Applied`'s
deadline uses the record of the applied configuration.

### Reset sequences

- **MPU-6050** (RM §4.27: `FIFO_RESET` acts only while `USER_CTRL.FIFO_EN` is 0, and the FIFO
  cannot be written or read while disabled): `USER_CTRL` = 0x00, `USER_CTRL` = 0x04
  (`FIFO_RESET`), `FIFO_EN` = 0x78, `USER_CTRL` = 0x40 (`FIFO_EN`), read `INT_STATUS`.
  MotionDriver and Linux use the same order. The self-clearing reset is not the barrier:
  `USER_CTRL.FIFO_EN` remains zero while `FIFO_EN` establishes the entire layout (§4.6),
  including at start, overflow and remainder recovery. Stop and deinit clear `USER_CTRL`
  without re-enabling it.
- **ICM-20948** (DS §8.57 and §8.56: `FIFO_EN_2` and `FIFO_EN_1` gate the writes; §8.58:
  "Assert and hold to set FIFO size to 0. Assert and de-assert to reset FIFO"; §8.2:
  `USER_CTRL.FIFO_EN` = 0 disables FIFO access from the serial interface, so it stays set from
  `start` to `stop`): assert `FIFO_RST` = 0x1F, write `FIFO_EN_2` = 0x1E, write
  `FIFO_EN_1` = 0x01 with the AK09916 enabled or 0x00 otherwise, then release `FIFO_RST` =
  0x00 and read `INT_STATUS` to `INT_STATUS_2` in one burst. Both source registers are set
  while reset holds every FIFO at size zero. This same four-write sequence runs at start,
  remainder recovery and after overflow drain (or an unusable anchor). It also replaces a
  retained magnetometer layout when a later start disables the AK09916. A failed layout
  write leaves reset held; a failed release cannot expose a partial layout. Stop and deinit
  instead write only `FIFO_RST` = 0x1F and leave it asserted until the next streaming start
  or full-chip init, without changing either source gate. Deinit continues best-effort
  shutdown after a reset-write failure with the complete source layout unchanged.
  Klipper and PX4 assert all five reset bits; holding them across the source writes is the
  alignment barrier here. `FIFO_MODE` = 0x01 is written once in `init`, after the device reset, and no later write
  changes it: the field is
  `FIFO_MODE[4:0]`, one bit per FIFO, and 0x01 selects snapshot for FIFO 0 whether the field is
  read as a value or as bits (PX4 writes bit 0).

In both, the status read after the reset clears the chip's flags. Its sources are retained
inside the acknowledging helper before returning: a previously unreported overflow contributes
unknown loss, while an overflow already reported for the old epoch is not reported twice.
The other sources follow Notification; resetting FIFO validity does not clear retained reports.

### Time from the frame count

With no chip clock in the FIFO, chip time is the frame index: the number of frames the chip has
written since the last FIFO reset. The driver knows it exactly while no overflow occurs, as
`consumed + floor(count / record)`. The timestamp marks when the frame reached the FIFO; the
DLPF delay before that (RM §4.3) is not subtracted (open question).

- **Pair.** Each count read is bracketed by host clock reads `t_a` before and `t_b` after. The
  last complete frame, index `N = consumed + floor(count / record) − 1`, finished before the
  count latched (at or before `t_b`), and frame `N + 1` had not finished by `t_a`, so frame `N`
  finished within `[t_a − P_slow, t_b]`, where `P_slow` is the slow-side sample period (each
  chip's admission margin below its centre rate). The pair is `N` with that interval: its
  midpoint, and its width `t_b − t_a + P_slow`. The quantization by one sample period is in the
  width, not hidden. No pair comes from a count at or above the overflow threshold, from `N <
  0`, or from a count read in `overflow_drain`.
- **Bracket limit.** One count read's rounded wire time at the configured SCL plus the 1,730 µs
  scheduling allowance; a wider bracket is dropped and counted, as on the Sense, and up to four
  count reads are tried per service.
- **Estimator.** `ChipClock(u32)` (interface changes in phase 3) runs the `TimeSync` estimator
  over frame indices: the centre rate as the nominal (one centre sample period per tick),
  clamped to half and twice it, a window of the larger of 1 s and 256 nominal periods, and the
  100 s anchor limit. Brackets are all about one period wide, so the minimum filter chooses
  little; what bounds the rate is the window. One window's estimate is off by at most
  `(P_slow + bracket) / (window / 2)`: at 256 periods, 0.86% plus the bracket over 128 periods.
  The smoothing averages successive estimates. Until the first window closes, the centre rate
  stands: on the MPU-6050 the nominal rate, with the PLL within ±1% (PS §6.6); on the
  ICM-20948 the nominal rate corrected by `TIMEBASE_CORRECTION_PLL` (ICM-20948 tables).
- **Accuracy.** A frame's absolute host time is within about half a sample period plus half the
  bracket of when it reached the FIFO. Spacing between frames follows the estimated rate, and
  publication applies the Sense rules unchanged: each step slews toward the anchor by at most an
  eighth of the predicted interval, never goes below the previous `timestamp_us`, and never
  beyond the clock at publication. Fusion uses the spacing (consumer trace).
- **Loss.** The only way to lose a frame is an overflow or an integrity reset, and both lose an
  unknown number of frames, so `lost_frames` is 0 or null, never a guess. `lost_since_last` and
  `gap_before` follow the invariants.
- **Rebase.** Every FIFO reset (start, overflow, remainder failure) restarts the index at 0 and
  calls `ChipClock.rebase`, which drops the anchors and keeps the rate estimate. Frames wait for
  the first pair after the reset, like frames with no usable anchor on the Sense: the FIFO
  stays undrained, with `more = true` and `drained = false`. A count read gives a pair in the same
  pass, so this wait normally ends in that pass.
- **Startup.** Frames with an index below the startup discard count are dropped without loss:
  `ceil(discard_us × fast-side rate)`, from each chip's timing budget.

This is Klipper's scheme for these chips (a sample count regressed against bracketed host
reads, prior art), on the shared estimator. Linux instead stamps each data-ready interrupt in
the ISR and spaces the FIFO between stamps; that needs a host clock read in interrupt context,
which `ClockDevice` does not promise and the ISR invariant forbids.

### Notification

Neither chip has a FIFO threshold interrupt that this design can use: the MPU-6050 has none (RM
§4.15), and the ICM-20948 has a watermark enable and status (DS §8.10, §8.15) but no documented
threshold register, so the driver does not use them. The pin runs in pulse mode instead: a
50 µs pulse per interrupt with status bits that latch until read (RM §4.14 `LATCH_INT_EN` = 0,
`INT_RD_CLEAR` = 0; DS §8.6 `INT1_LATCH__EN` = 0, `INT_ANYRD_2CLEAR` = 0; DS §3.4 Table 5), active
high and push-pull. The port glue arms an edge interrupt that calls `interrupt`; a 50 µs pulse
needs an edge detector, not a level read.

- **Power-loss check.** Every `service` in `sampling` and `streaming` starts with a one-byte read
  of `PWR_MGMT_1`. The driver writes 0x01 at `init` and never changes it before `deinit`; a chip
  that lost power reads its reset value instead (0x40 on the MPU-6050, RM §3; 0x41 on the
  ICM-20948, DS §8.4), so any other value puts the driver in `faulted` and the call returns
  `Faulted`. `read_frame` runs the same check before each `NotReady` it returns from a fresh
  status read. `WHO_AM_I` is checked by `init` only.
- **Status on every wake.** After the power-loss check, every `service` in `sampling` and
  `streaming` reads the status:
  MPU-6050 `INT_STATUS` (one byte, RM §4.16); ICM-20948 `INT_STATUS`, `INT_STATUS_1` and
  `INT_STATUS_2` in one three-byte burst from 0x19 (DS §8.12 to §8.14, consecutive addresses).
  A streaming pass then runs, in this order: `I2C_MST_STATUS` with the AK09916 on, the count
  read (up to four), the bursts, and the status read after the last burst.
  Every successful status read, wherever it happens, retains its sources before any later
  transaction: data ready enters epoch readiness, overflow retains its acknowledgement immediately,
  and ICM-20948 WOM is queued directly into its `next_event` slot by the status helper.
  The magnetometer data-read helper likewise retains decoded DOR/HOFL and sample state before
  the following master-status read; every master-status helper retains NACK before another read.
  Fault and lifecycle calls cannot clear undelivered acknowledgements. Epoch changes invalidate
  readiness and held samples, but transfer their undelivered state into retained reports instead
  of letting stale readiness or a pre-start magnetometer sample qualify new data. An intentionally
  discarded sampling-ready acknowledgement retains a zero-frame progress report (`more` true,
  `drained` false), without adding stream loss under the stop-discard contract. Magnetometer
  gaps survive until reported with a fresh sample. Only `Serviced`, `next_event`, or a successful
  sample delivery consumes its corresponding retained state.
  Streaming delivery consumes readiness corresponding to the count snapshot it drained,
  including required discards. A new data-ready acknowledgement from the status read after
  that snapshot belongs to a later sample and remains retained; an older, already consumed
  acknowledgement cannot make a later unrelated fault look like new stream loss.
- **No dependence on repeated pulses.** Neither document says whether the pin pulses for a new
  sample while the status bit from an earlier one is still set (open question, bench check).
  The design does not need it: the wake's status read clears the bits, so the next data-ready
  sets one again from clear, which is the case RM §4.14 and DS §8.6 describe. A wake therefore
  follows every service within one sample period, and admission counts one wake per sample.
- **Data ready.** It is enabled to the pin in `sampling` and `streaming` (RM §4.15
  `DATA_RDY_EN`; DS §8.8 `RAW_DATA_0_RDY_EN`), so `pending` is set every sample. The FIFO overflow
  interrupt is also enabled while streaming (RM §4.15 `FIFO_OFLOW_EN`; DS §8.9
  `FIFO_OVERFLOW_EN`).
- **Every call drains.** Each `service` in `streaming` reads the count and returns every whole
  frame it shows, up to one batch (`batch_frames`, never more than the output slice); a count
  above that returns `more = true`. No wake reads the level and leaves frames behind, so a
  consumer woken every sample drains every sample, and `batch_frames` sets the largest burst,
  the deadline and, with no pin, the service period.
- **`drained` needs no second count read.** It is true when the call returned every whole frame
  its last count read showed and holds nothing back (no frame awaiting an anchor or output
  space, no `overflow_drain` frames left). Frames that arrived after that read are the next
  call's. "Service until `drained`, then `stop`" ends: each call either returns everything its
  read showed or a full batch, and admission keeps a batch's bus time under half the time a
  batch takes to arrive, so the backlog shrinks every call.
- **Wake-up (ICM-20948).** `WOM_INT` comes from the same burst, so it is read on every wake,
  not once per batch.
- A pulse cannot stay asserted, so the Sense's edge trap (a level that never falls) cannot occur,
  and `service` does not read the pin. A pulse during `service` sets the flag again after the
  call cleared it.
- **No pin.** `Capabilities.interrupt` is false. The consumer calls `service` again no later
  than `batch_frames` fast-side sample periods plus `service_deadline_us` after a call that
  returned `drained`, and at once after one that returned `more`. The FIFO reaches
  `batch_frames` at the earliest `batch_frames` fast-side periods after the drained call's count
  read; the frames that arrive during the rest of that call are inside `guard_frames`.

### One loss decision for frame-count streams

Every loss-producing path uses the same predicate. It requires `streaming`, no deliberate
`stop`/`deinit` discard (including their resets), and evidence that eligible data may have been
consumed, overwritten or abandoned. A known span uses the remaining required-discard count;
an invalidated/unknown span uses the epoch's earliest eligible time. A false predicate retains
acknowledged progress rather than manufacturing stream loss. Existing retained loss is never
cleared by this decision or by cleanup; only its `Serviced` report clears it.

Sampling-phase overflow acknowledgements are progress, not stream loss. An unrelated bus error
before any acknowledged or consumed data returns directly without a synthetic loss, following
the LSM6DS3TR-C contract. Cleanup faults likewise cannot create loss even after an eligible
frame has been delivered, but acknowledged events and progress remain readable.

### Rules that follow

- **Bus.** `configure` rejects an adapter with `InvalidConfig` when `max_read_bytes`
  cannot hold the `read_frame` burst: 14 bytes on the MPU-6050, 12 on the ICM-20948,
  or 23 on the ICM-20948 with the AK09916 configured. This applies to sampling and
  FIFO configurations; FIFO reads also fit whole records within that limit. Admission counts the rounded wire time, at the configured SCL, of everything a
  streaming pass sends (Notification): the power-loss check, the status read (one byte on the
  MPU-6050, three on the ICM-20948), `I2C_MST_STATUS` with the AK09916, up to four count reads,
  the bursts of one batch and the status read after the last burst; and, for a pass that meets
  an overflow or an integrity failure, what that pass adds: on the MPU-6050 the reset sequence
  (four writes and the status read), on the ICM-20948 the prefix count
  read again and the reset sequence (four writes and the status burst). That total must fit the
  Sense bounds: half the batch period at the fast-side rate, and a full period with the
  scheduling allowance. With a pin, one wake per sample must also fit within half the
  fast-side sample period: the power-loss check, the status read, `I2C_MST_STATUS` with the
  AK09916, one count read, one frame and the status read after it. A reset is not in the
  per-sample figure: it empties the FIFO, so it adds to the batch bound, which already holds it,
  and leaves no backlog for the next wake. In `sampling` only the read size is checked:
  the consumer chooses how often it calls `read_frame` and `service`.

Bus admission at the largest batch, with the highest rate in each chip's rate table that passes:

| Configuration | SCL | Wake per sample (pin) | One batch with an overflow (no pin) |
| --- | --- | --- | --- |
| MPU-6050 at 1 kHz, batch 42 | 400 kHz | 720 µs against 454.5 µs: rejected; 500 Hz and below pass | 12,487.5 µs against 19,090.9 µs: passes |
| MPU-6050, batch 42 | 100 kHz | 2,880 µs: rejected at 200 Hz (2,272.7 µs); 125 Hz and below pass | 49,950 µs: rejected at 1 kHz (19,090.9 µs); 250 Hz and below pass |
| ICM-20948 at 1125 Hz, batch 21 | 400 kHz | 810 µs against 423.3 µs: rejected; 562.5 Hz and below pass | 7,065 µs against 8,888.9 µs: passes |
| ICM-20948, batch 21 | 100 kHz | 3,240 µs: 140.625 Hz and below pass | 28,260 µs: 281.25 Hz and below pass |
| ICM-20948 with the AK09916 at 1125 Hz, batch 12 | 400 kHz | 1,102.5 µs against 423.3 µs: rejected; 375 Hz and below pass | 7,155 µs against 5,079.4 µs: rejected; 562.5 Hz and below pass |
| ICM-20948 with the AK09916, batch 12 | 100 kHz | 4,410 µs: 93.75 Hz and below pass | 28,620 µs: 187.5 Hz and below pass |

The ICM overflow extra is now one two-byte count read (5 wire bytes), four one-byte
register writes (12 wire bytes), and one three-byte status read (6 wire bytes): 23 wire
bytes, 517.5 µs at 400 kHz or 2,070 µs at 100 kHz, in either layout. The complete batches
above add respectively 314 or 318 wire bytes including that extra (252 data bytes, fixed
traffic 36 or 40, 3 burst-overhead bytes, and the extra 23). Wire time is wire bytes ×
9 / SCL; the admitted rate rows and deadlines do not change.

With a pin the batch bound applies as well; in every row above it passes wherever the
per-sample bound does. `configure` rejects what does not fit. A board that wants the top rates
gives the driver no pin (`interrupt` false) and services on the no-pin period (decision for
David).

- **Deadline.** `(fifo_frames − batch_frames − guard_frames) / fast-side rate − t_fixed`, as on
  the Sense, with `fifo_frames` from the capacity table for the applied record. `t_fixed` is the
  pass's traffic other than the bursts: the power-loss check, the status read,
  `I2C_MST_STATUS` with the AK09916, four count reads and the status read after the last burst.
  An overflow's extra traffic is not in it: by then the deadline has already been missed.
- **Margins.** The fast-side and slow-side rates are the centre rate plus and minus each chip's
  margin: 10% on the MPU-6050, 5% on the ICM-20948 around its corrected centre (each chip's
  timing budget).

## MPU-6050 design tables

Phases, ISR rule, notification loop and stop contract are the Sense's unless a row says
otherwise. The chip offers no embedded events here. Its motion detection is not documented
consistently: RM Rev 4.2 has no motion registers (PS §8.1 names the function and refers to the
RM); the older RM Rev 4.0 lists `MOT_THR` (§4.6), `MOT_EN` (§4.16), `MOT_INT` (§4.17) and
`MOT_DETECT_CTRL` (§4.28) but no duration register; and PS Rev 3.3 states the threshold unit as
1 mg per LSB in §8.1 ("`MOT_THR` specified in 1 mg increments", with a counter threshold
`MOT_DUR` in 1 ms increments that RM Rev 4.0 does not list) and in its revision history, but as
32 mg per LSB in its §6.2 table ("Intelligence function increment"). MotionDriver's
MPU-6050 branch of its low-power motion function is empty, and Linux offers wake-on-motion only
from the MPU-6500 on (prior art). With the unit unresolved a threshold in mg cannot be encoded,
so `Capabilities.events` is empty (open question, decision for David). `Capabilities.mag` is
null (magnetometer below).

### Phases

| Phase | Chip doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `off` | unpowered, asleep or not probed; `applied` null | construction, `deinit` | `init` | foreground |
| `idle` | awake, every axis in standby (`PWR_MGMT_2` = 0x3F), FIFO disabled; the clock falls back to the internal oscillator (RM §4.29) | `init`, `stop` | `start`, `deinit`, bus fault | foreground |
| `sampling` | sensors on at `applied`, PLL clock (`CLKSEL` = 1), FIFO disabled, data-ready enabled | `start(.{ .stream = false })` | `stop`, `deinit`, bus fault | foreground |
| `streaming` | as `sampling`, plus the FIFO on with accelerometer and gyroscope (12-byte frames), overflow interrupt enabled | `start(.{ .stream = true })` | `stop`, `deinit`, bus fault | foreground |
| `faulted` | unknown: a bus error, a `WHO_AM_I` mismatch or a lost `PWR_MGMT_1` setting; `applied` null | any bus error, power loss | `init`, `deinit` | foreground |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase`, `config`, `applied` | foreground | foreground | none, as on the Sense |
| `irq_pending` | ISR sets, foreground clears (`service`) | foreground | atomic load and swap |
| status latches (`data_ready_seen`, `overflow_seen`) | foreground: every `INT_STATUS` read ORs into them; each consumer clears its own | foreground | none |
| decode buffer (`max_batch_frames × 12` bytes) | foreground (adapter copy-out) | foreground | none |
| frame index (`consumed`), overflow threshold, startup discard count, remainder seen | foreground | foreground | none |
| `ChipClock(u32)` state, last delivered `timestamp_us` | foreground | foreground | none |
| the I²C bus | foreground | foreground | the board serializes the bus |

### Events × phases

| Event | `off` | `idle` | `sampling` | `streaming` | `faulted` | Cleared |
| --- | --- | --- | --- | --- | --- | --- |
| INT pulse (data ready or FIFO overflow) | glue keeps the IRQ off | sets pending; nothing is enabled outside `self_test`; the next `service` clears the flag | sets pending; `service` reads `INT_STATUS` into the latches | sets pending; `service` reads `INT_STATUS`, the count, and every whole frame up to one batch | sets pending; `service` returns `Faulted` | `INT_STATUS` read (RM §4.16) |
| Pulse during `start`, `stop`, `init`, `deinit` | n/a | flag stays set; the next `service` clears it | flag stays set | flag stays set | flag stays set | by `service` |
| FIFO overflow (count threshold or `overflow_seen`) | n/a | impossible (FIFO off) | impossible | `service` discards the pass, resets the FIFO, reports unknown loss, rebases | n/a | by the reset |
| Count remainder repeated | n/a | n/a | n/a | integrity reset, as for an overflow | n/a | by the reset |
| Frame index wrap (32 bits) | n/a | n/a | n/a | unwrapped with the host clock like the LSM6DS3TR-C counter; a wrap takes over 49 days at 1 kHz | n/a | n/a |
| Power loss | n/a | undetected until an access fails or the first `service` after `start` runs the power-loss check | the next access fails, or the power-loss check reads `PWR_MGMT_1` as anything but 0x01 (its reset value is 0x40, RM §3): `faulted` | same | stays | `init` |

### Entry points × phases

| Call | `off` | `idle` | `sampling` | `streaming` | `faulted` |
| --- | --- | --- | --- | --- | --- |
| `init` | run: `WHO_AM_I` = 0x68 (RM §4.32; `NotFound` otherwise); `PWR_MGMT_1` = 0x01 and read it back (a chip that does not keep it is faulty before the reset hides it); `PWR_MGMT_1` = 0x80 (`DEVICE_RESET`); 100 ms with no bus access; `PWR_MGMT_1` must read 0x40 (RM §3 reset value) and `WHO_AM_I` 0x68; `SIGNAL_PATH_RESET` = 0x07, 100 ms (RM §4.28 note); wake with `CLKSEL` = 1 and every axis in standby, `INT_PIN_CFG` = 0x00, `USER_CTRL` = 0x00, to `idle`. Any NACK or other bus error, including one during or after the reset, is `BusError` and leaves the driver `faulted` | `Busy` | `Busy` | `Busy` | run: as from `off` |
| `deinit` (void; attempt every step even after an error, always end in `off`) | no-op | run: `SLEEP` = 1, to `off` | run: interrupts off, `SLEEP` = 1, to `off` | run: interrupts off, FIFO off, `SLEEP` = 1, to `off` | run: best effort, to `off` |
| `configure` | `NotInitialized` | run: writes `SMPLRT_DIV`, `CONFIG`, `GYRO_CONFIG`, `ACCEL_CONFIG` (RM §4.2 to §4.5) immediately, since `idle` is awake; `mag_rate_mhz` is `InvalidConfig` | `Busy` | `Busy` | `Faulted` |
| `configure_events` | `NotInitialized` | run: `InvalidConfig` for any enabled bit (no events) | `Busy` | `Busy` | `Faulted` |
| `start` | `NotInitialized` | run: sensors on, invalidate epoch latches while preserving undelivered reports, `INT_ENABLE` = 0x01 (`DATA_RDY_EN`); streaming adds the FIFO reset sequence and `INT_ENABLE` = 0x11 (`FIFO_OFLOW_EN` too); `InvalidConfig` per the invariants | `Busy` | `Busy` | `Faulted` |
| `stop` | `NotInitialized` | no-op | run: `INT_ENABLE` = 0x00, every axis to standby, read `INT_STATUS`, invalidate epoch latches while preserving undelivered reports, to `idle` | run: as `sampling`, plus `USER_CTRL` = 0x00 (discarding the FIFO under the stop contract) | `Faulted` |
| `service` | retained counters or `NotInitialized` | clears the flag, reports retained counters | clears the flag, runs the power-loss check, reads `INT_STATUS` into the latches | run: power-loss check, status, count, frames, status after the last burst (Notification) | deferred error, retained counters, or `Faulted` |
| `next_event` | drains retained events (none) | none | none | none | none |
| `read_frame` | `NotInitialized` | `Busy` | run: `NotReady` until the discard time after `start` has passed; otherwise it takes `data_ready_seen`, or reads `INT_STATUS` when that latch is clear; when `DATA_RDY_INT` is clear too it runs the power-loss check (so a polling consumer meets a power loss as `faulted`, not as `NotReady` forever) and returns `NotReady`; with data ready, one 14-byte burst from `ACCEL_XOUT_H`, temperature dropped, stamped after the read, and the latch cleared. The read registers are copied together while the interface is idle, so a burst is one sampling instant (RM §4.17) | `Busy` | `Faulted` |
| `read_temperature` | `NotInitialized` | `Busy` | run | run: from `TEMP_OUT`, not the FIFO | `Faulted` |
| `self_test` (chip API, not in the interface) | `NotInitialized` | run: the relative method of RM §4.1 (sequence below the table); returns per-axis pass and the measured change and stays in `idle` | `Busy` | `Busy` | `Faulted` |

`stop` waits for nothing: with no events, no source can latch after its last read.

Every bus error in a call this table runs (a NACK, an adapter error or its timeout) is
`BusError` and leaves the driver `faulted`, as in the Phases table; so is a `Timeout` in
`self_test`. The checks that find a wrong chip state leave it `faulted` too: a wrong
`WHO_AM_I` in `init` returns `NotFound`, a `PWR_MGMT_1` that does not read back 0x01 before the
reset or 0x40 after it returns `Faulted`, and the power-loss check returns `Faulted` from the
`service` or `read_frame` that ran it. The one exception is `deinit`: it keeps going after an
error, attempts every remaining step of its sequence, always ends in `off` and returns nothing.
The next `init` re-probes and resets the chip.

`self_test` runs from `idle`, every wait bounded:

1. Test settings, as RM §4.1 asks: `SMPLRT_DIV` = 0 and `CONFIG` = 0x01 (1 kHz, 184 / 188 Hz
   filter), `GYRO_CONFIG` = 0x00 (±250 dps), `ACCEL_CONFIG` = 0x10 (±8 g), `INT_ENABLE` = 0x01
   (`DATA_RDY_EN`), then `PWR_MGMT_2` = 0x00 (every axis on).
2. Wait 200 ms with no bus access.
3. Read `INT_STATUS` to clear it, then take 50 samples. For each, read `INT_STATUS` until
   `DATA_RDY_INT` is set, then one 14-byte burst from `ACCEL_XOUT_H`. If the bit is not set
   within two slow-side sample periods (2.222 ms) after the previous burst ended (or the
   clearing read), the test stops with `Timeout`. Average each axis.
4. `GYRO_CONFIG` = 0xE0 and `ACCEL_CONFIG` = 0xF0: the self-test bit of every axis (`XG_ST`..`ZG_ST`,
   §4.4; `XA_ST`..`ZA_ST`, §4.5), ranges unchanged. Wait 200 ms with no bus access, then step 3
   again.
5. Read `SELF_TEST_X` to `SELF_TEST_A` in one four-byte burst from 0x0D and compute each axis's
   factory trim by RM §4.1. The response is the step 4 average minus the step 3 average; the
   change is (response − trim) / trim, and the axis passes within −14% to +14% (PS §6.1, §6.2).
   An axis whose code is 0 has a factory trim of 0 (RM §4.1), so it has no change to judge:
   it fails, with no change reported.
6. Restore: `GYRO_CONFIG`, `ACCEL_CONFIG`, `SMPLRT_DIV` and `CONFIG` to the last `configure`'s
   values (their reset value 0x00 if there was none), `INT_ENABLE` = 0x00, `PWR_MGMT_2` = 0x3F,
   and read `INT_STATUS` to clear it.

The RM gives no settling time or sample count. The 200 ms waits and the 50 samples at 1 kHz
with the 188 Hz filter are MotionDriver's (`get_st_biases`, prior art), whose start-up wait
covers the 30 ms gyro settling (PS §6.1) and the 10 ms PLL settling (PS §6.6). MotionDriver
tests the accelerometer at ±16 g; the design keeps RM §4.1's ±8 g, the range its trim formula is
stated for. A wired pin pulses every sample during the test; the next `service` in `idle`
clears the flag.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Register access after power-up | 100 ms, board policy | PS Rev 3.3 §9.1 refers to a "Start-Up Time for Register Read/Write" in §6.3 that Rev 3.3 lacks (open question) | board glue before `init` |
| Reset waits | 100 ms after `DEVICE_RESET`, 100 ms after `SIGNAL_PATH_RESET`, no bus access during either | RM §4.28 note (stated for SPI; the driver follows it on I²C too) | `init` |
| I²C clock | 400 kHz max | PS §6.7 | bus budget |
| Rates | 1 kHz / (1 + `SMPLRT_DIV`) with the DLPF on; listed below | RM §4.2, §4.3 | `rates_mhz` |
| FIFO | 1024 bytes, 85 frames, `max_batch_frames` 42 | PS §7.17 | capacity table |
| Clock tolerance | PLL ±1% at 25 °C (min/max), ±1% typical over temperature; internal oscillator ±5%, −15% to +10% | PS §6.6 | admission margin (10% around the nominal rate), estimator seed |
| PLL settling | 1 ms typical, 10 ms max | PS §6.6 | startup discard |
| Gyro zero-rate settling from power-on | 30 ms to ±1 dps | PS §6.1 | startup discard |
| Startup discard | 60 ms plus the selected DLPF delay | Linux's 60 ms MPU-6050 gyro start-up (prior art), which covers PS §6.1 plus §6.6; delay per RM §4.3 | `start`, `read_frame` |
| Count read bracket | one two-byte read plus 1,730 µs; about 1,850 µs at 400 kHz | arithmetic, Sense allowance | pair validation |
| Pulse width | 50 µs | RM §4.14 | glue: edge detection |
| Wire time at 400 kHz | power-loss check 90 µs, status 90 µs, count 112.5 µs, frame 337.5 µs, `read_frame` 382.5 µs, one register write 67.5 µs; at 100 kHz four times each | arithmetic, nine clocks per byte with address and register bytes | Bus rule |
| Deadline example | at 100 Hz and batch 42: guard 3 frames, `t_fixed` 720 µs, 362.9 ms | deadline rule | `Applied` |
| Bus | 400 kHz: 1 kHz passes without a pin and is rejected with one (a wake per sample costs 720 µs against 454.5 µs); 500 Hz and below pass with a pin. 100 kHz: 250 Hz and below without a pin, 125 Hz and below with one | Bus rule table | admission |
| `self_test` | 200 ms after the axes start, 200 ms after the self-test bits; 50 samples per phase at 1 kHz, each `DATA_RDY_INT` within two slow-side periods (2.222 ms) of the previous burst; at 400 kHz a sample costs 472.5 µs on the bus, inside the 1,111.1 µs slow-side period, so the test takes about 511.1 ms plus its register writes, and the sample timeouts bound it at 622.2 ms plus the writes | MotionDriver `get_st_biases` (prior art); PS §6.1, §6.6; arithmetic | `self_test` |
| Temperature | °C = raw / 340 + 36.53, so milli-degrees = raw × 50 / 17 + 36,530 | RM §4.18; PS §6.3 (340 LSB/°C, −521 LSB at 35 °C agrees) | `read_temperature` |
| Scales | 16,384 / 8,192 / 4,096 / 2,048 LSB/g; 131 / 65.5 / 32.8 / 16.4 LSB/dps | RM §4.17, §4.19 | `Applied` |

Rates and the filter per rate. With `bandwidth_mhz` null the driver picks the widest DLPF whose
3 dB bandwidth (both sensors) is at most half the rate, as MotionDriver and Linux do. That is
3 dB down at the Nyquist frequency, not alias-free: content above it folds back attenuated by
the filter's roll-off, which the RM does not tabulate. The narrowest filter is 5 Hz, so no rate
below 10 Hz meets the rule. Only rates that are a whole number of millihertz are listed.

| `SMPLRT_DIV` | Rate (Hz) | `DLPF_CFG` | Bandwidth accel / gyro (Hz) | Delay accel / gyro (ms) |
| --- | --- | --- | --- | --- |
| 0 | 1000 | 1 | 184 / 188 | 2.0 / 1.9 |
| 1 | 500 | 1 | 184 / 188 | 2.0 / 1.9 |
| 3 | 250 | 2 | 94 / 98 | 3.0 / 2.8 |
| 4 | 200 | 2 | 94 / 98 | 3.0 / 2.8 |
| 7 | 125 | 3 | 44 / 42 | 4.9 / 4.8 |
| 9 | 100 | 3 | 44 / 42 | 4.9 / 4.8 |
| 15 | 62.5 | 4 | 21 / 20 | 8.5 / 8.3 |
| 19 | 50 | 4 | 21 / 20 | 8.5 / 8.3 |
| 24 | 40 | 5 | 10 / 10 | 13.8 / 13.4 |
| 31 | 31.25 | 5 | 10 / 10 | 13.8 / 13.4 |
| 39 | 25 | 5 | 10 / 10 | 13.8 / 13.4 |
| 49 | 20 | 5 | 10 / 10 | 13.8 / 13.4 |
| 63 | 15.625 | 6 | 5 / 5 | 19.0 / 18.6 |
| 79 | 12.5 | 6 | 5 / 5 | 19.0 / 18.6 |
| 99 | 10 | 6 | 5 / 5 | 19.0 / 18.6 |

Rules that follow:

- **Clock.** `CLKSEL` = 1 whenever a sensor runs; the gyroscope must be on for the PLL (RM
  §4.29), which the start invariant already requires for streaming.
- **Data ready in `sampling`.** `read_frame` relies on `DATA_RDY_INT`, which RM §4.16 describes as
  set when the interrupt "has been generated", so `DATA_RDY_EN` is set in `sampling` too. A wired
  pin then pulses every sample; with no events there is nothing else to wait for in `sampling`.
  Because `service` and `read_frame` both read `INT_STATUS`, the latches keep the bit for
  whichever needs it.
- **Filter selection.** `Capabilities.bandwidth_select` is true. `bandwidth_mhz` picks the widest
  `DLPF_CFG` whose bandwidths are both at or below it. `DLPF_CFG` 0 (260 Hz accel, 256 Hz gyro,
  RM §4.3) runs the gyroscope at 8 kHz, so `SMPLRT_DIV` becomes `8 × (1 + d) − 1` for the
  table's divider `d` (RM §4.2), which fits the 8-bit register for rates down to 31.25 Hz;
  below that, cfg 0 is `InvalidConfig`. The accelerometer still outputs at 1 kHz (RM §4.2 note),
  which is at or above every listed rate, so no frame repeats an accelerometer sample.
  `DLPF_CFG` 7 is reserved (RM §4.3) and never used.
- **Offsets.** Not offered. Linux writes accelerometer and gyroscope offset registers at
  addresses RM Rev 4.2 does not list (prior art), so their format is undocumented here;
  consumers calibrate in software (Fusion's offset and inertial calibration, consumer trace).
- **Magnetometer.** The chip has an auxiliary I²C master that can read up to four external
  sensors into `EXT_SENS_DATA` and the FIFO (RM §4.6 to §4.13, §4.20) and a bypass mode (§4.14).
  It is not offered now: the RM names no magnetometer for it, no board in the tree wires one,
  and Linux exposes the MPU-6050's auxiliary bus only as a bypass I²C gate (prior art). The
  ICM-20948 path below is the template; adding a part means a `MagCapabilities` and the same
  slave 0 to FIFO wiring (decision for David). `Capabilities.mag` is null.
- **Polled API.** The existing `MPU_6050` struct and its `DatagramDevice` stay as they are.

## ICM-20948 design tables

Phases, ISR rule, notification loop and stop contract are the Sense's unless a row says
otherwise. `ICM_20948(options).Stream(_, mag)` builds the driver with or without the AK09916 path; rows
marked "with the AK09916" apply only to `mag` = true, which also needs `Config.mag_rate_mhz`
non-null at run time to turn the magnetometer on.

### Phases

| Phase | Chip doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `off` | unpowered, asleep or not probed; `applied` null | construction, `deinit` | `init` | foreground |
| `idle` | awake, accelerometer and gyroscope disabled (`PWR_MGMT_2` = 0x3F, DS §8.5), low-noise settings, FIFO writes off, register bank 0; with the AK09916: I²C master on, slave 0 off, AK09916 in power-down | `init`, `stop` | `start`, `deinit`, bus fault | foreground |
| `sampling` | sensors on at `applied` in low-noise mode, data-ready and (if enabled) wake-on-motion to the pin; with the magnetometer on, the AK09916 in continuous mode and slave 0 reading it every master cycle | `start(.{ .stream = false })` | `stop`, `deinit`, bus fault | foreground |
| `streaming` | as `sampling`, plus FIFO writes of 12-byte frames, or 21-byte frames with the magnetometer on, in snapshot mode, overflow interrupt enabled; sub-state `overflow_drain` with a frozen unread prefix (chips without a timestamp) | `start(.{ .stream = true })` | `stop`, `deinit`, bus fault | foreground |
| `faulted` | unknown: a bus error, a `WHO_AM_I` mismatch or a lost `PWR_MGMT_1` setting; `applied` null; register bank unknown | any bus error, power loss | `init`, `deinit` | foreground |

### Ownership

As the MPU-6050, plus:

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| selected register bank | foreground; bank 0 at every return except from `faulted` | foreground | none |
| `TIMEBASE_CORRECTION_PLL` code (read at `init`) | foreground | foreground | none |
| WOM event slot and revision (with epoch readiness and overflow recovery state) | foreground: every successful status burst queues WOM immediately, before another transaction | foreground | none |
| wake-up event slot | foreground (`service` queues from `wom_seen`) | foreground (`next_event`) | none |
| `overflow_drain` state: intact frames left | foreground | foreground | none |
| magnetometer state: held sample and its flags, the previous record's (or `read_frame`'s) nine slave 0 bytes, the comparison bytes, `mag_gap` pending, `mag_nack_seen` with the frame index after which it applies | foreground | foreground | none |

### Events × phases

| Event | `off` | `idle` | `sampling` | `streaming` | `faulted` | Cleared |
| --- | --- | --- | --- | --- | --- | --- |
| INT1 pulse (data ready, FIFO overflow or wake-on-motion) | glue keeps the IRQ off | sets pending; nothing can assert (sensors off) | sets pending; `service` reads the status burst into the latches and queues a wake-up from `wom_seen` | sets pending; `service` reads the status burst, the count and every whole frame up to one batch, then queues a wake-up | sets pending; `service` returns `Faulted` | `INT_STATUS` to `INT_STATUS_2` in one burst (DS §8.12 to §8.14) |
| Pulse during `start`, `stop`, `init`, `deinit` | n/a | flag stays set; `stop` already queued any wake-up | flag stays set | flag stays set | flag stays set | by `service` |
| FIFO overflow (count threshold or `overflow_seen`) | n/a | impossible | impossible | `service` freezes the unread prefix and enters `overflow_drain` (intact frames published over later calls), or discards them with no usable anchor; reports unknown loss; then resets and rebases | n/a | by the reset |
| Count remainder repeated | n/a | n/a | n/a | integrity reset | n/a | by the reset |
| Frame index wrap | n/a | n/a | n/a | as the MPU-6050 | n/a | n/a |
| Slave 0 NACK (`I2C_MST_STATUS.I2C_SLV0_NACK`, DS §8.11), with the AK09916 | n/a | slave 0 off | read by each `service` after the status burst and by each `read_frame` after its burst; `mag_gap` on the first new sample a later `read_frame` returns | read by each pass before its count read; `mag_gap` on the first new sample in a record above that count (written after the read) | n/a | reading `I2C_MST_STATUS` (any read clears every bit) |
| Slave 0 bytes that are not an AK09916 read (a fixed bit set; freshness rule) | n/a | n/a | not a sample: the held sample stays, `mag_gap` on the next new one | same | n/a | n/a |
| Slave 4 NACK (`I2C_SLV4_NACK`) or no `I2C_SLV4_DONE` within the 10 ms bound, in `init`, `start`, `stop`, `deinit` or `mag_self_test` | n/a | `BusError` or `Timeout`: `faulted` (`deinit`: `off`) | `faulted` | `faulted` | n/a | `init` resets the master in the bring-up |
| AK09916 skipped a sample (`ST1.DOR`, DS §13.2) or saturated (`ST2.HOFL`, §13.4) | n/a | n/a | in the slave 0 bytes: `mag_gap` or `mag_overflow` on the sample, when a record or `read_frame` takes the read that carries it (freshness rule) | same | n/a | `DOR`: the next slave 0 read (§13.2), seen or not; `HOFL`: the next measurement |
| Power loss | n/a | undetected until an access fails or the first `service` after `start` runs the power-loss check | the next access fails, or the power-loss check reads `PWR_MGMT_1` as anything but 0x01 (its reset value is 0x41, DS §8.4): `faulted` | same | stays | `init` |

### Entry points × phases

| Call | `off` | `idle` | `sampling` | `streaming` | `faulted` |
| --- | --- | --- | --- | --- | --- |
| `init` | run: `REG_BANK_SEL` = 0x00 first (a fault can leave another bank selected; the register is in every bank, DS §8.65, §9.14, §10.20, §11.25); `WHO_AM_I` = 0xEA (§8.1; `NotFound` otherwise); `PWR_MGMT_1` = 0x01 and read it back; `PWR_MGMT_1` = 0x80 (`DEVICE_RESET`); 100 ms with no bus access; `PWR_MGMT_1` must read 0x41 (its reset value, which differs from the 0x01 written before, so the reset is seen to have happened) and `WHO_AM_I` 0xEA; then `PWR_MGMT_1` = 0x01 (awake, `LP_EN` = 0, `CLKSEL` = 1), `PWR_MGMT_2` = 0x3F, `LP_CONFIG` = 0x40 (its reset value: only `I2C_MST_CYCLE`, §8.3), `USER_CTRL` = 0x00, `INT_PIN_CFG` = 0x00, `FIFO_CFG` = 0x00, `FIFO_MODE` = 0x01; read `TIMEBASE_CORRECTION_PLL` from bank 1; with the AK09916, the magnetometer bring-up below; back to bank 0, to `idle`. Any NACK or other bus error, including one on the reset write or after the wait, is `BusError` and leaves the driver `faulted`; `init` from `faulted` repeats the whole sequence | `Busy` | `Busy` | `Busy` | run: as from `off` |
| `deinit` (void; attempt every step even after an error, always end in `off`) | no-op | run: with the AK09916, `CNTL2` = 0x00 through slave 4; `SLEEP` = 1, to `off` | run: `stop`'s sequence (sensors and slave 0 off first), then as `idle` | run: as `sampling` | run: best effort, bank 0 first, to `off` |
| `configure` | `NotInitialized` | run: bank 2: `GYRO_SMPLRT_DIV`, `ACCEL_SMPLRT_DIV_1`/`_2` (same divider), `GYRO_CONFIG_1` and `ACCEL_CONFIG` (FCHOICE 1, range, filter per the table or `bandwidth_mhz`); back to bank 0. The wake-up threshold is not touched: it is 4 mg per LSB at every range and rate (DS §10.14). `wake_up_ms` is checked against the new rate. `mag_rate_mhz` is checked against the magnetometer rules | `Busy` | `Busy` | `Faulted` |
| `configure_events` | `NotInitialized` | run: wake-up only; bank 2 `ACCEL_INTEL_CTRL` = 0x03 or 0x00, `ACCEL_WOM_THR`; back to bank 0 | `Busy` | `Busy` | `Faulted` |
| `start` | `NotInitialized` | run: invalidate epoch latches while preserving undelivered reports; with the magnetometer on, its start below first, while the accelerometer and gyroscope are still off (master cycle rule); `PWR_MGMT_2` for the enabled sensors; bank 2 `ODR_ALIGN_EN` = 0x01 and the dividers rewritten; back to bank 0; `INT_ENABLE` = 0x08 (`WOM_INT_EN`) if enabled, else 0x00; `INT_ENABLE_1` = 0x01 (`RAW_DATA_0_RDY_EN`). Streaming adds `USER_CTRL` = 0x40 (`FIFO_EN`; 0x60 with `I2C_MST_EN`), the FIFO reset sequence and `INT_ENABLE_2` = 0x01 | `Busy` | `Busy` | `Faulted` |
| `stop` | `NotInitialized` | no-op | run: read the status burst and queue, sensors off, wait one slow-side period, read and queue again, `INT_ENABLE`, `INT_ENABLE_1`, `INT_ENABLE_2` = 0x00; with the magnetometer on, its stop below; invalidate epoch latches and `mag`, preserving undelivered reports; to `idle` | run: `FIFO_RST` = 0x1F held until the next streaming start (discarding under the stop contract, `overflow_drain` frames too), `USER_CTRL` back to 0x00 or 0x20, then as `sampling` | `Faulted` |
| `service` | retained counters or `NotInitialized` | clears the flag, reports retained counters | run: power-loss check, status burst; with the magnetometer on, `I2C_MST_STATUS` into `mag_nack_seen`; events | run: power-loss check, status burst, `I2C_MST_STATUS` with the magnetometer on, count, frames and the status burst after the last one (Notification), events | deferred error, retained counters, or `Faulted` |
| `next_event` | drains retained events | run | run | run | run |
| `read_frame` | `NotInitialized` | `Busy` | run: `NotReady` until the discard time after `start` has passed; otherwise it takes `data_ready_seen`, or reads the status burst when that latch is clear; when `INT_STATUS_1.RAW_DATA_0_RDY_INT` (DS §8.13) is clear too it runs the power-loss check and returns `NotReady`; with data ready, one 12-byte burst from `ACCEL_XOUT_H` (§8.18 to §8.29), or with the magnetometer on one 23-byte burst to `EXT_SLV_SENS_DATA_08` (§8.18 to §8.40, temperature dropped) followed by an `I2C_MST_STATUS` read, with the magnetometer fields set by the freshness rule against the previous `read_frame`; stamped after the burst, and the latch cleared | `Busy` | `Faulted` |
| `read_temperature` | `NotInitialized` | `Busy` | run | run | `Faulted` |
| `mag_self_test` (chip API, with the AK09916) | `NotInitialized` | run: the AK09916's self-test (magnetometer table); returns pass and the three counts and stays in `idle` | `Busy` | `Busy` | `Faulted` |

Every bus error in a call this table runs is `BusError` and leaves the driver `faulted`, as in the
Phases table, and so are the slave 4 errors: `I2C_SLV4_NACK` (`BusError`) and a transfer with
no `I2C_SLV4_DONE` within its bound (`Timeout`), in whichever call runs the transfer (`init`,
`start`, `stop`, `deinit`, `mag_self_test`); so is a `Timeout` waiting for the self-test's
`DRDY`. The checks that find a wrong chip state leave it `faulted` too: a wrong `WHO_AM_I`,
`WIA1` or `WIA2` in `init` returns `NotFound`, a `PWR_MGMT_1` that does not read back 0x01
before the reset or 0x41 after it returns `Faulted`, and the power-loss check returns `Faulted`
from the `service` or `read_frame` that ran it. The one exception is `deinit`: it keeps going
after an error, bank 0 first, attempts every remaining step of its sequence, always ends in
`off` and returns nothing. The next `init` re-probes and resets the chip and the I²C master.

`DATA_RDY_STATUS` (DS §8.63) is not used: it reports FIFO and SRAM copies ("only bit 0 is
relevant in a single FIFO configuration"), not the sensor registers `read_frame` reads.

### Magnetometer (AK09916, `Stream(_, true)`)

The AK09916 is a second die in the package on the ICM-20948's auxiliary I²C bus at address 0x0C
(DS §3.3; AK09916C datasheet 015007392-E-02 §10.1.1.4). The host reaches it only through the
ICM-20948's I²C master: slave 4 for single register transfers, slave 0 for the sample read
(DS §11). Bypass mode (`INT_PIN_CFG.BYPASS_EN`, §8.6) is not used: it puts the AK09916 on the
host bus, where its samples would need their own reads and their own time.

| Step | Writes and reads | Source |
| --- | --- | --- |
| Slave 4 transfer | bank 0: read `I2C_MST_STATUS` once and drop it, so a `I2C_SLV4_DONE` left by an earlier transfer cannot end this one (the read clears every bit); bank 3: `I2C_SLV4_ADDR` = 0x0C (write) or 0x8C (read), `I2C_SLV4_REG`, `I2C_SLV4_DO` first for a write, `I2C_SLV4_CTRL` = 0x80; bank 0: read `I2C_MST_STATUS`, with a 100 µs sleep between reads, until `I2C_SLV4_DONE` (bit 6), for at most 10 ms on the host clock from the `I2C_SLV4_CTRL` write; `I2C_SLV4_NACK` (bit 4) is `BusError`; at the bound, `I2C_SLV4_CTRL` = 0x00 and `Timeout`; either leaves the driver `faulted`; a read then takes `I2C_SLV4_DI` from bank 3. Runs only with the accelerometer and gyroscope off (master cycle rule) | DS §8.11 ("A read of this register clears all status bits"), §11.20 to §11.24 ("Bit is cleared when a single transfer is complete. Be sure to write I2C_SLV4_DO first."); Zephyr reads `I2C_MST_STATUS` before the transfer and polls the same way (prior art) |
| Bring-up (`init`) | `USER_CTRL` = 0x02 (`I2C_MST_RST`, self-clearing), 1 ms; bank 3: `I2C_MST_CTRL` = 0x17 (`I2C_MST_P_NSR`, `I2C_MST_CLK` 7 = 345.6 kHz), `I2C_MST_ODR_CONFIG` = 0x00, `I2C_MST_DELAY_CTRL` = 0x80 (`DELAY_ES_SHADOW`), `I2C_SLV0_CTRL` = 0x00; bank 0: `USER_CTRL` = 0x20 (`I2C_MST_EN`); slave 4 writes `CNTL3` = 0x01 (`SRST`), then 100 ms; slave 4 reads `WIA1` = 0x48 and `WIA2` = 0x09, `NotFound` otherwise; `CNTL2` = 0x00 | DS §8.2, §11.1 to §11.3, §14.5 Table 23 (CLK 7 recommended for 400 kHz parts); AK09916C §9.2, §11.3.1; DS §13.1, §13.6; Zephyr uses 1 ms after `I2C_MST_RST`, and PX4 100 ms after `SRST` (AKM gives no reset time) |
| Start (magnetometer on) | with the accelerometer and gyroscope still off: slave 4 `CNTL2` = 0x00, wait 100 µs on the host clock after its `I2C_SLV4_DONE`, `CNTL2` = 0x02, 0x04, 0x06 or 0x08 for 10, 20, 50 or 100 Hz; bank 3: `I2C_SLV0_ADDR` = 0x8C, `I2C_SLV0_REG` = 0x10 (`ST1`), `I2C_SLV0_CTRL` = 0x89 (enable, 9 bytes, no byte swap); streaming also sets `FIFO_EN_1` = 0x01 in the reset sequence | AK09916C §8.2 (Twait ≥ 100 µs between modes), §9.3; DS §13.5, §11.4 to §11.6, §8.56 |
| Sample read | slave 0 reads `ST1`, `HXL`..`HZH`, `TMPS`, `ST2` (0x10 to 0x18) every master cycle into `EXT_SLV_SENS_DATA_00`..`_08`, and each FIFO record copies the latest. The cycle is the IMU sample or 1.1 kHz (master cycle rule). `DELAY_ES_SHADOW` keeps a record from mixing two reads. Reading through `ST2` ends the read as AKM requires, and clears `DRDY` and `DOR`, so a read that no record or `read_frame` takes clears them unseen | DS §11.6 ("reading data from this slave at the sample rate"), §11.1, §8.3, §11.3, §13.2, §13.4; AK09916C §9.4.3 |
| Decode | X, Y, Z little-endian two's complement, ±32752 counts, 0.15 µT per count; `ST1.DRDY` = 1: the read was the first since a new measurement; `ST1.DOR` = 1: a measurement was skipped before it; `ST2.HOFL` = 1: the measurement saturated. `DRDY` = 0 does not mean the sample is old to the driver: the read that showed `DRDY` = 1 may never have reached a record | DS §13.2 to §13.4, Table 22; AK09916C §8.3, §9.4.3 |
| Freshness | per record in FIFO order, or per `read_frame` burst; the sample is the six bytes `HXL`..`HZH` with `HOFL`. (1) A read whose fixed bits are not zero (`ST1` bits 7:2, `TMPS`, `ST2` bits 7 and 2:0) is not an AK09916 read: the held sample stays and the next new sample carries `mag_gap`. (2) Otherwise the sample is new (`mag_new`) when it differs from the comparison bytes, or when `DRDY` = 1 and the nine bytes differ from the previous record's (the previous `read_frame`'s). (3) Otherwise it repeats the held sample. A new sample becomes the held sample and the comparison bytes; `DOR` = 1 in its read adds `mag_gap`, `HOFL` = 1 sets `mag_overflow`. The rule needs no particular number of slave 0 reads per record: with one per record, every sample's `DRDY` = 1 read reaches a record; with more (the master on its own cycle, or `read_frame` at the consumer's pace), the changed bytes mark a sample whose `DRDY` = 1 read was overwritten first. Unmarked, with the same `mag` in the frames either way: a sample equal to the held one whose `DRDY` = 1 read no record took, and a sample whose record equals the previous record in all nine bytes, which a stale copy of a NACKed read would also produce (what a NACKed read leaves in `EXT_SLV_SENS_DATA` is not documented). After `start` there are no comparison bytes, so the first sample must show `DRDY` = 1 and bytes from before `start` never pass for a new one. With `read_frame` at a slow magnetometer rate and a fast frame rate, the consumer can miss those reads and `flags.mag` can stay false for seconds; a FIFO reset clears the held sample but keeps the comparison bytes | AK09916C §11.3.3, §11.3.5, §11.3.6 (fixed bits), §9.4.3.2, §9.4.3.4; DS §8.11; design rule |
| Stop | after the accelerometer and gyroscope are off: bank 3 `I2C_SLV0_CTRL` = 0x00, back to bank 0; slave 4 `CNTL2` = 0x00 | DS §11.6, §13.5 |
| Self-test (`mag_self_test`, from `idle`: slave 0 off, AK09916 in power-down) | slave 4 write `CNTL2` = 0x00; wait 100 µs on the host clock after its `I2C_SLV4_DONE`; slave 4 write `CNTL2` = 0x10; slave 4 reads of `ST1`, back to back, until `DRDY` = 1: a read that began 8.2 ms or more after the self-test write's `I2C_SLV4_DONE` and still shows `DRDY` = 0 ends the test with `Timeout` (`faulted`); then slave 4 reads of `HXL` to `HZH` and last `ST2`, which ends the read; pass when −200 ≤ HX ≤ 200, −200 ≤ HY ≤ 200 and −1000 ≤ HZ ≤ −200. The AK09916 returns to power-down by itself | AK09916C §9.4.4 (sequence, criteria; reads as in single measurement mode), §8.3 (TSM max 8.2 ms), §8.2 (Twait), §9.4.3.2 (`ST2` ends a read); reading `ST1` alone does not clear `DRDY` (§11.3.3) |

Magnetometer rules:

- **Rates.** `MagCapabilities.rates_mhz` = 10,000, 20,000, 50,000, 100,000 (AK09916C §9.3), the
  same four Linux, Zephyr and PX4 choose from. The mode runs on the AK09916's own oscillator,
  whose accuracy AKM does not give (open question). `configure` rejects a magnetometer rate
  above the frame rate, so every sample can reach a record; with 100 Hz that allows the rates
  from 1125 Hz down to 112.5 Hz. With one slave 0 read per record, a sample the oscillator
  difference makes slave 0 miss shows as `DOR` on the next. With the master on its own 1.1 kHz
  cycle every sample is read, but two samples inside one frame period leave the first in no
  record and with no `DOR`; at 112.5 Hz that needs the AK09916 6.88% faster than the frame
  clock's slow side (106.875 Hz). The self-test measures the rate (open question).
- **Master cycle.** DS §11.1 says the I²C master runs at the gyroscope rate while the gyroscope
  is on, at the accelerometer rate while only it is on, and at `I2C_MST_ODR_CONFIG`'s rate
  (1.1 kHz at 0) while both are off; §11.6 says slave 0 reads "at the sample rate". But §8.3
  says that with `LP_CONFIG.I2C_MST_CYCLE` = 1, which the design keeps as PX4 and Zephyr do,
  the rate "is determined by I2C_MST_ODR_CONFIG register", and Zephyr's AK09916 code says its
  master reads an order of magnitude more often than the data changes (prior art). With both
  sensors off the two readings agree on 1.1 kHz, so every slave 4 transfer runs with them off:
  the bring-up in `init`, the magnetometer start before `start` powers the sensors, the stop
  after `stop` powers them down, `deinit` after `stop`'s sequence, and `mag_self_test` in
  `idle`. While the sensors run, the freshness rule holds under either reading; only the time
  bound changes. The self-test settles which (open question): at 100 Hz with 112.5 Hz frames,
  records with `DRDY` = 1 arrive at about 100 per second with one read per record and about
  10.23 per second with the master at 1.1 kHz. If it shows 1.1 kHz, the self-test repeats the
  count with `LP_CONFIG` = 0x00, and the setting that reads once per record becomes the
  design's (decision for David with the result).
- **Scale and axes.** `ngauss_per_lsb` = 1,500,000. The AK09916's axes are X, −Y, −Z of the
  accelerometer's (DS §15 Figures 12 and 13), so `to_chip` = `.x_ny_nz`; Zephyr applies the
  same signs (prior art).
- **Time.** A magnetometer sample reaches the consumer on the IMU frames, stamped on the same
  host clock. The first slave 0 read after its measurement ended came within one master cycle,
  and the first record after that read carries the sample (whether a record holds this cycle's
  read or the previous one is not documented), so the measurement ended within one slow-side
  frame period plus one slow-side master cycle before the `mag_new` frame's `timestamp_us`: two
  frame periods with one read per record, one frame period plus one 1.1 kHz cycle with the
  master on its own cycle. It began at most 8.2 ms (TSM max, AK09916C §8.3) before it ended. In
  `read_frame` the sample is the newest one the AK09916 had finished one master cycle before
  the burst; how old that is depends on the consumer's polling, not the driver.
- **Overflow and gaps.** `mag_overflow` follows `HOFL` (the counts are delivered, not a field
  measurement). `mag_gap` follows `DOR` in a read a record or `read_frame` takes, a slave 0
  NACK, a read that fails the fixed-bit check, and every FIFO reset or `overflow_drain`
  discard after which the held sample is cleared. A `DOR` in a read nobody takes is cleared
  unseen. With one read per record that cannot happen, because every read reaches a record; with
  the master on its own 1.1 kHz cycle, a skip needs every read for one magnetometer period to
  fail (11 at 100 Hz, 110 at 10 Hz); a NACKed read sets `I2C_SLV0_NACK` (DS §8.11), which marks
  the gap, and the DS documents no other way for a read to fail. FIFO loss itself is
  `gap_before`.
- **Bus.** The auxiliary bus carries one nine-byte read per master cycle: 312.5 µs at
  345.6 kHz, within the 888.9 µs period at 1125 Hz and the 909.1 µs cycle at 1.1 kHz. The host
  bus carries nine more bytes per frame and one `I2C_MST_STATUS` read per pass (Bus rule
  table). A slave 4 transfer is a single byte (DS §11.22): a write is 78.1 µs on the auxiliary
  bus and a read 104.2 µs. It starts on a master cycle, 1.1 kHz with the sensors off (master
  cycle rule): 909.1 µs nominal, 1,069.5 µs with the clock 15% slow (the ±5% and ±10% over
  temperature that DS §3.4 Table 5 gives with the gyroscope off, added). The bound of 10 ms is
  11 nominal cycles, 9.35 at 15% slow. At 400 kHz the host side is 495 µs of register traffic
  for a write and 652.5 µs for a read, with polls 190 µs apart, so a transfer that starts on
  the next cycle completes within 1,832.6 µs (write) or 2,016.2 µs (read).
- **Self-test.** `mag_self_test` is the AK09916's own (AK09916C §9.4.4). It is a chip API, not
  in the interface, like the MPU-6050's `self_test`.
- **Not used.** Linux's MPU-9x50 path triggers a single measurement each period with slave 1
  and slows the read with `I2C_SLV4_DLY` (prior art); the delay field's period is documented
  against `I2C_MST_ODR_CONFIG` only (DS §11.3, §11.22), not the gyroscope rate in use, so the
  design uses continuous mode, as Zephyr and PX4 do.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Register access after power-up | 11 ms typical, 100 ms max | DS §3.4 Table 5 | board glue before `init` |
| Reset | 100 ms fixed wait with no bus access, then `PWR_MGMT_1` = 0x41 and `WHO_AM_I`; the DS gives no reset time, and Zephyr and PX4 both wait 100 ms | DS §8.4 and prior art | `init` |
| I²C clock | 400 kHz | DS §6.1, Table 6 | bus budget |
| Rates | 1125 Hz / (1 + divider), with the gyro DLPF on and `GYRO_DLPFCFG` 1 to 6 so the divider applies; listed below | DS §3.1 Table 1, §10.1, §10.12; §10.1's text says 1.1 kHz (open question) | `rates_mhz` |
| FIFO | 512 bytes assumed: 42 frames, `max_batch_frames` 21; with the AK09916, 24 and 12 | capacity table | `fifo_frames` |
| Clock tolerance | with the gyroscope on: ±9% part to part, ±1% after `TIMEBASE_CORRECTION_PLL`, ±1% typical over temperature; accelerometer only: ±5%, ±10% over temperature | DS §3.4 Table 5, §14.4, §14.6 | centre rate, admission margin |
| Centre rate | nominal × (1 + code × 0.00079), where the code is the signed byte `TIMEBASE_CORRECTION_PLL` and a positive code is a faster clock ("0x0C … ~0.94% faster"): 1.00948 × nominal at +12, 0.99052 at −12, 1.10033 at +127, 0.89888 at −128 | DS §9.13 (signed, ±10%), §14.4 | estimator seed, fast and slow sides |
| Admission margin | 5% around the centre rate: the corrected clock is within ±1% plus ±1% over temperature, which leaves three points of headroom | DS §3.4 Table 5 | fast and slow sides, deadline |
| Gyro start-up | 35 ms from full-chip sleep | DS §3.1 Table 1 | startup discard |
| Accel start-up | 20 ms from sleep, 30 ms cold | DS §3.2 Table 2 | startup discard |
| Startup discard | 35 ms plus one over the selected gyro 3 dB bandwidth (6.6 ms to 175 ms), driver policy: the DS gives no filter delay. The allowance exceeds every MPU-6050 DLPF delay at a comparable bandwidth (RM §4.3); the bench checks it | DS §3.1 Table 1; §14.1 says the number of unsettled samples depends on filter and rate without giving it | `start`, `read_frame` |
| Count read bracket | as the MPU-6050 | arithmetic | pair validation |
| Pulse width | 50 µs | DS §3.4 Table 5, §8.6 | glue |
| Wire time at 400 kHz | power-loss check 90 µs, status burst 135 µs, `I2C_MST_STATUS` 90 µs, count 112.5 µs, frame 337.5 µs (540 µs with the AK09916), `read_frame` 337.5 µs (585 µs with the AK09916, plus 90 µs for its `I2C_MST_STATUS`), one register write 67.5 µs; at 100 kHz four times each | arithmetic, nine clocks per byte with address and register bytes | Bus rule |
| Deadline examples | 112.5 Hz, batch 21: guard 2 frames, `t_fixed` 810 µs, 160.0 ms; with the AK09916, batch 12: guard 2 frames, `t_fixed` 900 µs, 83.8 ms | deadline rule, centre rate plus 5% | `Applied` |
| Bus | 400 kHz: 1125 Hz passes without a pin and is rejected with one (810 µs against 423.3 µs per sample); 562.5 Hz and below pass with a pin. With the AK09916: 562.5 Hz and below without a pin, 375 Hz and below with one. 100 kHz: 281.25 Hz and below without a pin, 140.625 Hz with one; with the AK09916, 187.5 Hz and 93.75 Hz | Bus rule table | admission |
| Temperature | °C = (raw − 0) / 333.87 + 21, so milli-degrees = raw × 100,000 / 33,387 + 21,000 | DS §8.31; §3.4 Table 5 (333.87 LSB/°C, 0 LSB at 21 °C) | `read_temperature` |
| Scales | 16,384 / 8,192 / 4,096 / 2,048 LSB/g; 131 / 65.5 / 32.8 / 16.4 LSB/dps; magnetometer 0.15 µT per LSB | DS §3.2 Table 2, §3.1 Table 1, §3.3 Table 3 | `Applied` |
| Wake-on-motion threshold | 4 mg per LSB, 0 to 1020 mg, every range | DS §10.14 | `configure_events` |
| Magnetometer | 10, 20, 50, 100 Hz; measurement 7.2 ms typical, 8.2 ms max; mode change through power-down with Twait ≥ 100 µs, waited as 100 µs after the power-down write's `I2C_SLV4_DONE` | AK09916C §8.2, §8.3, §9.3 | magnetometer rules |
| Slave 4 transfer | master cycle 1.1 kHz with the sensors off; expected within 1,832.6 µs (write) or 2,016.2 µs (read) at 400 kHz; bound 10 ms, then `Timeout` | DS §11.1, §3.4 Table 5; arithmetic | slave 4 rule |
| `mag_self_test` | two writes, 100 µs, at most 8.2 ms of `ST1` reads plus the read in flight, seven reads: expected within 28.1 ms at 400 kHz; 108.3 ms with every transfer at its bound | AK09916C §8.2, §8.3, §9.4.4; arithmetic | `mag_self_test` |

Rates and filters, by the MPU-6050 rule with each sensor's own table: the widest setting whose
3 dB bandwidth is at most half the rate (gyro DS §10.2 Table 16, accelerometer §10.15 Table 18).
The gyro uses `GYRO_DLPFCFG` 1 to 6 only, because the divider applies only "when FCHOICE=1 and
(0 < DLPF_CFG < 7)" (§10.1). The accelerometer's divider has no such condition (§10.12), so all
eight `ACCEL_DLPFCFG` values are open to it, including 7 (473 Hz), which the rule picks at
1125 Hz; Zephyr also offers the accelerometer settings 0 and 7 (prior art). The narrowest
filter is 5.7 Hz, so 12.5 Hz is the lowest rate.

| Divider | Rate (Hz) | `GYRO_DLPFCFG` (3 dB Hz) | `ACCEL_DLPFCFG` (3 dB Hz) |
| --- | --- | --- | --- |
| 0 | 1125 | 1 (151.8) | 7 (473) |
| 1 | 562.5 | 1 (151.8) | 1 (246) |
| 2 | 375 | 1 (151.8) | 2 (111.4) |
| 3 | 281.25 | 2 (119.5) | 2 (111.4) |
| 4 | 225 | 3 (51.2) | 2 (111.4) |
| 5 | 187.5 | 3 (51.2) | 3 (50.4) |
| 7 | 140.625 | 3 (51.2) | 3 (50.4) |
| 8 | 125 | 3 (51.2) | 3 (50.4) |
| 9 | 112.5 | 3 (51.2) | 3 (50.4) |
| 11 | 93.75 | 4 (23.9) | 4 (23.9) |
| 14 | 75 | 4 (23.9) | 4 (23.9) |
| 17 | 62.5 | 4 (23.9) | 4 (23.9) |
| 19 | 56.25 | 4 (23.9) | 4 (23.9) |
| 23 | 46.875 | 5 (11.6) | 5 (11.5) |
| 24 | 45 | 5 (11.6) | 5 (11.5) |
| 29 | 37.5 | 5 (11.6) | 5 (11.5) |
| 35 | 31.25 | 5 (11.6) | 5 (11.5) |
| 39 | 28.125 | 5 (11.6) | 5 (11.5) |
| 44 | 25 | 5 (11.6) | 5 (11.5) |
| 49 | 22.5 | 6 (5.7) | 6 (5.7) |
| 59 | 18.75 | 6 (5.7) | 6 (5.7) |
| 71 | 15.625 | 6 (5.7) | 6 (5.7) |
| 74 | 15 | 6 (5.7) | 6 (5.7) |
| 89 | 12.5 | 6 (5.7) | 6 (5.7) |

Accelerometer settings 0 and 1 have the same 3 dB bandwidth (246 Hz); the driver uses 1.

Rules that follow:

- **Banks.** Service touches bank 0 only (count, FIFO, status, data and temperature, DS §8).
  `init`, `configure`, `configure_events`, `start`, `stop` and the slave 4 transfers select banks
  1, 2 or 3 and return to bank 0 before they return; a bus error on the way leaves the bank
  unknown, which `faulted` records and `init` repairs.
- **Power modes.** Low-noise only: `ACCEL_CYCLE` = `GYRO_CYCLE` = 0 and `LP_EN` = 0.
  Duty-cycled sensor modes switch filters and give unsettled samples on the way back (DS
  §14.1), and `LP_EN` = 1 blocks writes to most registers (§14.7). `LP_CONFIG.I2C_MST_CYCLE`
  stays at its reset value 1 (§8.3), as in PX4 and Zephyr; it governs only the I²C master. The
  I²C master is on only with the AK09916 (`USER_CTRL.I2C_MST_EN`, §8.2), and the DMP stays off
  (`DMP_EN` = 0); DS §14.3's note about DMP and FIFO access over I²C from several threads does
  not arise, because one foreground owns the bus.
- **Same divider.** The FIFO rate is the gyro rate (DS §10.1), and the accelerometer divider is
  set equal (§10.12); `ODR_ALIGN_EN` aligns their start when `start` rewrites the dividers
  (§10.10). PX4 records at the gyro rate as well.
- **Filter selection.** `Capabilities.bandwidth_select` is true: `bandwidth_mhz` picks the gyro
  setting from 1 to 6 and the accelerometer setting from all eight, each the widest at or below
  it.
- **Wake-up.** The only embedded event: wake-on-motion comparing each sample with the previous
  one (`ACCEL_INTEL_CTRL` = 0x03, DS §10.13). The threshold rounds up to 4 mg steps and is
  `InvalidConfig` above 1020 mg; it does not depend on range or rate, so `configure` never
  re-encodes it. There is no duration register, so the chip fires on one sample: `wake_up_ms`
  is accepted up to one fast-side sample period and `InvalidConfig` above it, which `configure`
  rechecks for a new rate. `WOM_INT` (DS §8.12) names no axis, so `MotionEvent.wake_up.axes` is
  null. It is read from every wake's status burst. Data ready stays enabled to the pin in
  `sampling` (Notification), so with a pin a consumer waiting for motion is also woken every
  sample; if the bench shows `RAW_DATA_0_RDY_INT` sets with its enable clear, `sampling`
  leaves the enable off whenever wake-up is enabled (open question).
- **Offsets.** Not offered. The accelerometer offset registers hold the factory trim (DS §9.7 to
  §9.12) and the gyro's user offsets (§10.4 to §10.9) are documented, but a consumer calibrates
  in software (Fusion's calibration, consumer trace), which works the same on every chip
  (decision for David).
- **Self-test.** The accelerometer and gyroscope self-test responses are defined (DS §4.13)
  without pass limits in Tables 1 and 2, so they are not offered; the AK09916's is.
- **Polled API.** The existing `ICM_20948` struct keeps its API.

## Interface changes in phase 3

Each change with every consumer in the tree (searched in `drivers/`, `port/` and `examples/`; the
IMU's consumers are `drivers/src/base/IMU.zig` with `TestDevice`, `drivers/src/sensor/LSM6DS3TR_C.zig`,
`examples/nordic/nrf5x/src/imu_stream.zig`, `examples/nordic/nrf5x/src/selftest/sense.zig` and
the export in `drivers/src/root.zig`). Every new field has a default, so every existing literal
compiles unchanged.

| Change | Producers | Readers | Effect |
| --- | --- | --- | --- |
| `MotionEvent.wake_up` becomes `struct { axes: ?[3]bool }` | `LSM6DS3TR_C.zig` builds it from `WAKE_UP_SRC` with an array literal, which coerces to the optional; `IMU.zig` tests | none reads `axes` | source-compatible; the ICM-20948 reports null |
| `Capabilities.interrupt`, `chip_timestamp`, `Applied.service_deadline_us`: comments only | `IMU.TestDevice`, `LSM6DS3TR_C.Stream.capabilities` | none in the tree | meaning stated for chips with no watermark or timestamp |
| `Serviced.drained`: comment only, from "the FIFO held less than one frame at the end of this call" to "every whole frame the call's last FIFO level read showed was returned, and no frame waits" | `TestDevice.service` (sets it when nothing is left), `LSM6DS3TR_C.service` (sets it only when its last FIFO status read showed less than one frame and nothing is retained, which already meets the new wording) | the `IMU.zig` and `LSM6DS3TR_C.zig` tests; the examples read `more` only | same behaviour on the LSM6DS3TR-C and `TestDevice`; the new wording is what a chip without a watermark can promise without a further count read |
| `Capabilities.bandwidth_select: bool = false`, `Config.bandwidth_mhz: ?u32 = null`, `Applied.accel_bandwidth_mhz` and `gyro_bandwidth_mhz: ?u32 = null` | `TestDevice` and `LSM6DS3TR_C` keep the defaults (no selection offered; the LSM6DS3TR-C's filters are fixed by its design tables) | no reader in the tree | the MPU-6050 and ICM-20948 set and report them |
| `Capabilities.mag: ?MagCapabilities = null`, `MagCapabilities`, `Config.mag_rate_mhz: ?u32 = null`, `Applied.mag_rate_mhz: ?u32 = null`, `Applied.mag_ngauss_per_lsb: u32 = 0` | `TestDevice` and `LSM6DS3TR_C` keep the defaults; `TestDevice` gains an optional scripted `MagCapabilities` for consumer tests | `imu_stream.zig` (`stream_config` literal, unchanged), `selftest/sense.zig` | `configure` with `mag_rate_mhz` on a chip without one is `InvalidConfig` (LSM6DS3TR-C and `TestDevice` add that check) |
| `Frame.mag: [3]i32 = @splat(0)` and flags `mag`, `mag_new`, `mag_overflow`, `mag_gap` in the spare bits of the same `packed struct(u8)`; their meaning is the invariants': `mag_new` can leave a byte-identical sample unmarked, `mag_gap` is never early, and `read_frame` fills them in `sampling` | `TestDevice` (scripted frames), `LSM6DS3TR_C.read_frame` and `publish` (literals keep compiling, `mag` stays zero and its flags false), `IMU.zig` test literal | `imu_stream.zig` and `selftest/sense.zig` read `accel`, `gyro`, `timestamp_us` and `flags.gap_before` only; no reader in the tree reads the magnetometer flags | `@sizeOf(Frame)` grows from 40 to 48 bytes (checked at compile time for x86_64 and for a Cortex-M4 target): the Sense's two-frame output queue and the example's `[batch]Frame` buffer grow by 8 bytes per frame |
| `Mount.compose(first, then) Mount` in `drivers/src/imu/mount.zig` | new | Fusion 9-axis consumers: `imu_mount.compose` after `MagCapabilities.to_chip` | additive; `IMU.zig` imports `Mount` for `MagCapabilities.to_chip` |
| Helpers `mag_gauss(frame, applied) [3]f32` and `mag_ut(frame, applied) [3]f32` | `IMU.zig` | Fusion 9-axis consumers | additive |
| `TimeSync` estimator moves into `ChipClock(comptime Count: type)`: `init(nominal_q16, window_us)`, `Pair { chip: Count, midpoint: u64, width: u32 }`, `unwrap` as a method (it needs the nominal rate), `rebase()`, and `frame_pair(index, t_a, t_b, slow_period_us, limit_us) ?Pair` for the frame-count pair. Nominal rate and window are fields set by `init`. `TimeSync` stays the 25 µs, 1 s instance and keeps every declaration and field its readers use: `tick_us`, `max_pair_us`, `anchor_limit_us`, `Pair`, `validate`, the static `unwrap(from, to, elapsed)`, `observe`, `usable`, `host_time`, `rate`, `rejected_pairs`, `latest` and `.{}` initialization; whether it wraps or aliases `ChipClock(u24)` is the implementer's choice within that list | `time_sync.zig` and its tests | `LSM6DS3TR_C.zig` (`TimeSync`, `.Pair`, `validate`, `unwrap`, `tick_us`, `max_pair_us`, the `publish` argument), `examples/nordic/nrf5x/src/selftest/sense.zig` (`validate`, `tick_us`), `drivers/src/root.zig` (export; gains `imu.ChipClock`) | `Pair.width` widens from `u16` to `u32` because a frame-count pair is a sample period wide (over 100 ms at 10 Hz); no reader names the field type, so the readers compile unchanged and the `TimeSync` tests stay as they are |

The changes for a chip with no gyroscope are recorded in the
[LIS3DH design](lis3dh.md#interface-changes).

The magnetometer is an extension of `drivers.base.IMU`, not a companion interface. On the
ICM-20948 its samples arrive in the same FIFO records, on the same sample clock, through the
same `service` call and loss accounting, so a separate handle would split one stream in two
and need a second time base for samples the FIFO already orders. A magnetometer on its own bus
with its own clock (QMC5883L, LIS3MDL and the like) is a different shape: its own interface,
left as an open question.

No change is needed for:

- **`rates_mhz`.** Both chips list exact millihertz values (the tables above); a chip whose rates
  are not exact lists the subset that is, as these do.
- **`chip_timestamp` = false and `lost_frames`.** The invariants already allow null loss where an
  overrun hides the count.
- **`EventConfig` durations.** A chip without a duration register accepts only what one sample
  covers, by the existing encoding rule.
- **Filter delay.** Not in `Applied`; Fusion uses frame spacing, which the delay does not change
  (open question).
- **Self-test and calibration offsets.** Chip APIs (`self_test`, `mag_self_test`), not the
  interface: no consumer in the tree or in the Fusion path calls them through a handle.

## Consumer trace

| Consumer | What it calls | What it needs | Covered by |
| --- | --- | --- | --- |
| Fusion v1.3.4 AHRS (`FusionAhrsUpdateNoMagnetometer`, `FusionAhrsSetSamplePeriod`) | one update per frame | gyro in dps, accel in g, the period since the last frame, board axes | `Frame` and `Applied` scales, `timestamp_us` difference, `Mount` (Fusion's `FusionRemap` uses the same 24 alignments) |
| Fusion v1.3.4 9-axis AHRS (`FusionAhrsUpdate(ahrs, gyroscope, accelerometer, magnetometer)`, `FusionModelMagnetic` for hard and soft iron, `FusionCompass`) | one update per frame with the frame's `mag` | a magnetometer vector in board axes "in any calibrated units" every update, a zero vector when there is none (Fusion then ignores it), and to know a sample is new or saturated | `Capabilities.mag`, `mag_gauss` with `Applied.mag_ngauss_per_lsb`, `imu_mount.compose` after `to_chip` (one `Mount`), the held sample in every frame, `flags.mag` (pass zero until set), `mag_new`, `mag_overflow` (pass zero for that sample), `mag_gap` |
| Fusion `FusionBias` (gyro bias while still) | `FusionBiasUpdate` per frame | the sample rate | `Applied.rate_mhz` |
| Fusion after a data gap | `FusionAhrsRestart` or one long period | to know a gap happened | `gap_before`, `lost_frames` |
| Magnetometer calibration (hard and soft iron fit) | collects `mag_new` samples while the board turns | raw counts in one fixed frame, a scale, saturation marked | `mag` counts, `mag_ngauss_per_lsb`, `mag_overflow`; the fit is the consumer's (Fusion's `FusionModelMagnetic` applies it); a byte-identical sample left unmarked adds no point the fit lacks |
| Motion logger over USB CDC or BLE | `service` on each wake, then send | exact timestamps, configuration header, loss count | `timestamp_us`, `Applied`, `lost_frames` |
| Wake on tap or motion | `configure`, `configure_events`, `start(.{ .stream = false })`, wait, `service`, `next_event` | events armed with no FIFO running; latched events that survive a slow wake | `sampling` phase, `LIR` latching, `MotionEvent`; on the ICM-20948 the status latches |
| Wake logic on a chip that does not name the axis (ICM-20948) | as above | to know motion happened; the axis only where the chip reports it | `MotionEvent.wake_up.axes` null, `Capabilities.events` |
| Fusion on a chip without a timestamp (MPU-6050, ICM-20948) | one update per frame | a period close to the true one, not an absolute time | `timestamp_us` spacing from the estimated rate, slewed by at most an eighth of a period (time from the frame count) |
| A consumer draining before `stop` | `service` until `drained`, then `stop` | the loop to end while the pin flags every sample | `drained` from the call's own count read; each call drains up to a batch (Notification) |
| A polled app (no interrupt pin) | `configure`, `start(.{ .stream = false })`, `read_frame` in a loop, or `service` on the no-pin period | one fresh sample, or a stream with a stated service period | `read_frame` in `sampling`; `Capabilities.interrupt = false`; the no-pin period (Notification) |

Interface questions from DRIVER_DESIGN §7:

- **Correlation:** frames are ordered by `timestamp_us`; no request ids are needed. A
  magnetometer sample is correlated by the frame that first carries it (`mag_new`).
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
  masked, `if (!imu.pending()) wfi`, interrupts unmasked. On an nRF52 the sleep is
  `hal.power.wait_for_interrupt` ([nrf52-fpu.md](nrf52-fpu.md)). A Cortex-M `WFI` wakes on an
  interrupt that becomes pending while masked: its wakeup events include an exception that
  would preempt if PRIMASK were 0 (ARMv7-M Architecture Reference Manual, WFI; the phase 2
  self-test exercises it on the board), so an edge that lands
  after the last pin check, or between `start` and the first wait, is never slept through.
  `pending` reads the flag without clearing it; `service` clears it. The same loop serves the
  first wait after `start` and every later one; the example and self-test use it.
- **Unavailable:** calls in `off` return `NotInitialized` except for retained reports, and where the
  entry-point table specifies another result. Nothing waits on a clock in `off`.
- **Same meaning across chips:** axes are the chip's own; `Mount` is the only place they turn,
  and `MagCapabilities.to_chip` is a `Mount` too.

## Features against the reference drivers

What Linux IIO (`inv_mpu6050`, which also serves the MPU-9x50 magnetometer; the 2025
`inv_icm20948` series) and Zephyr (`mpu6050`, `icm20948` with `icm20948_ak09916`) expose, and
what this design does with each.

| Feature | Linux | Zephyr | This design |
| --- | --- | --- | --- |
| Sampling frequency | `sampling_frequency` attribute | MPU-6050: divider from devicetree; ICM-20948: none | `Config.rate_mhz`, rounded up to the rate tables |
| Scales and ranges | `in_accel_scale`, `in_anglvel_scale`, selectable | devicetree range | `Config` ranges; `Applied` scales in nano-units |
| Filter | chosen from the rate, no attribute | ICM-20948: both filters from devicetree; MPU-6050: none | the half-rate rule by default; `Config.bandwidth_mhz` selects any documented setting the divider allows |
| Calibration offsets | `calibbias` on the hardware offset registers (MPU-6050 registers not in RM Rev 4.2) | none | not offered: MPU-6050 registers undocumented in RM Rev 4.2; ICM-20948 accelerometer offsets hold the factory trim; software calibration in the consumer (decision for David) |
| Wake-on-motion | MPU-6500 and later; none on the MPU-6050 | none | ICM-20948 `wake_up`; MPU-6050 none (threshold unit unresolved, open question) |
| Temperature | `in_temp_raw`, offset, scale | channel | `read_temperature` in milli-degrees |
| Mount matrix | `mount_matrix` for the IMU, a separate one for the magnetometer | none | `Mount` for the board, `MagCapabilities.to_chip` for the magnetometer |
| FIFO | buffer with interrupt timestamps | none (single samples on data ready) | `service` with batches, overflow recovery and loss accounting |
| Data-ready trigger | yes | yes | the pin in `sampling` and `streaming`; `read_frame` readiness |
| Self-test | none exposed | none | MPU-6050 accelerometer and gyroscope (`self_test`), AK09916 (`mag_self_test`); ICM-20948 accelerometer and gyroscope have no documented limits |
| Auxiliary magnetometer | MPU-9x50 AK8963 through slave 0 into the FIFO; MPU-6050 auxiliary bus only as a bypass I²C gate | ICM-20948 AK09916 through slave 0, 100 Hz | ICM-20948 AK09916 through slave 0 into the FIFO at 10 to 100 Hz with new, gap and overflow flags; MPU-6050 not now (decision for David) |
| Magnetometer overflow | `HOFL` defined but never checked | `-EOVERFLOW` | `mag_overflow`, counts still delivered |

## Prior art

- `drivers/src/sensor/MPU_6050.zig`, `ICM_20948.zig`: per-chip polled APIs returning `f32`
  g and dps, with no FIFO, interrupt or timestamp paths. This design keeps their units and
  adds the streaming path they lack; they become implementations in phase 3. Their polled
  APIs stay; their scales and the ICM-20948's duty-cycled gyro setting are not reused (open
  questions).
- InvenSense MotionDriver `inv_mpu.c` (the copy SparkFun redistributes from InvenSense's
  downloads,
  [SparkFun_MPU-9250-DMP_Arduino_Library](https://github.com/sparkfun/SparkFun_MPU-9250-DMP_Arduino_Library/blob/master/src/util/inv_mpu.c);
  the file does not state its version): the FIFO reset order with writes and interrupts off,
  the filter at half the sample rate, an overflow check through `INT_STATUS` before reading
  the FIFO, and a low-power motion function whose MPU-6050 branch is empty. The reset order and
  the filter rule are reused; its one-packet-per-call read is not.
- Linux `inv_mpu6050` (`drivers/iio/imu/inv_mpu6050/inv_mpu_core.c`, `inv_mpu_ring.c`,
  `inv_mpu_iio.h`, and `drivers/iio/common/inv_sensors/inv_sensors_timestamp.c`): the same
  12-byte layout, a reset when the count nears capacity (a three-sample margin), the 60 ms
  MPU-6050 gyro start-up, pulse interrupts for edge-triggered lines, and the remark that
  acknowledging interrupts through the status register is unreliable on some parts. Its
  timestamps come from data-ready interrupt times taken in the ISR, which this design rejects
  (time from the frame count). Wake-on-motion is offered from the MPU-6500 on only.
- Linux `inv_mpu_magn.c` and `inv_mpu_aux.c` (the MPU-9x50's AK8963): slave 0 reads the data
  into the FIFO, slave 1 triggers a single measurement, the rate is held to the magnetometer's
  maximum with `I2C_SLV4_DLY` ("resulting in duplicated data for higher frequencies"), a
  separate magnetometer mount matrix, a scale in gauss, and `I2C_MST_STATUS` NACK checks.
  Reused: slave 0 into the FIFO, the NACK check, the separate mount; not reused: the triggered
  measurement and the delay (magnetometer rules).
- Linux `inv_icm20948`, the 2025 series that adds the chip
  ([PATCH 3/5](https://lkml.iu.edu/2508.3/09705.html)): direct register reads only, with no FIFO,
  buffer, sample-rate or filter code. It confirms the identity and power-up sequence and offers
  nothing for streaming.
- Zephyr `drivers/sensor/tdk/mpu6050` and `drivers/sensor/tdk/icm20948`
  ([tree](https://github.com/zephyrproject-rtos/zephyr/tree/main/drivers/sensor/tdk)): a
  data-ready trigger and single-sample reads, no FIFO. The ICM-20948 driver waits 100 ms after
  reset and uses the same temperature formula as DS §8.31. Its MPU-6050 driver takes the sample
  divider from devicetree and sets no filter; its ICM-20948 driver takes both filters from
  devicetree and sets no divider. Its `icm20948_ak09916.c` enables the I²C master, keeps
  `I2C_MST_CYCLE` set, sets the master ODR and `I2C_MST_CTRL` = P_NSR with 345.6 kHz,
  soft-resets the AK09916, waits 1 ms and checks `WIA2` through slave 4 with 100 µs polls of
  `I2C_MST_STATUS` (resetting the master between attempts), runs continuous mode at 100 Hz,
  reads nine bytes from `ST1` with slave 0, applies the axis signs (1, −1, −1) and reports
  `HOFL` as an error. Reused: the slave 4 transfer, the master settings, slave 0 from `ST1`,
  the axis signs.
- PX4 `src/drivers/imu/invensense/icm20948`
  ([tree](https://github.com/PX4/PX4-Autopilot/tree/main/src/drivers/imu/invensense/icm20948)):
  a 512-byte FIFO, the register-order 12-byte record, snapshot mode (`FIFO_MODE` bit 0), the
  `FIFO_RST` assert and de-assert, `USER_CTRL` with `FIFO_EN` and `I2C_MST_EN`, data ready on
  `INT_ENABLE_1`, a 100 ms reset wait with an identity and `PWR_MGMT_1` check, and records at the
  gyro rate. Its `ICM20948_AK09916.cpp` soft-resets the AK09916, waits 100 ms, checks `WIA1`,
  runs continuous mode 3 (50 Hz) and discards a sample with `HOFL` set. Reused here; its SPI path that reads count and data in one transfer
  has no I²C equivalent, and its unfiltered 9 kHz gyro mode is outside the rate table.
- Klipper `klippy/extras/mpu9250.py`, `icm20948.py`, `bulk_sensor.py` and
  `src/sensor_mpu9250.c` ([tree](https://github.com/Klipper3d/klipper)): a 512-byte FIFO for the
  ICM-20948 and for its MPU family driver, which also accepts the MPU-6050 (whose FIFO is 1024
  bytes, PS §7.17), the same reset and overflow-flag reads, and chip time from the sample count, regressed
  against host times that bracket each count read (`ClockSyncRegression`). That is the pair
  this design feeds to the shared estimator.
- AKM AK09916C datasheet 015007392-E-02: address, identity, modes, timing, data read sequence,
  overflow and self-test limits (magnetometer tables).
- MPU-6000/MPU-6050 Register Map Rev 4.0 (an older revision, as redistributed by Parallax): the
  motion-detection registers Rev 4.2 dropped, without a duration register or a unit that agrees
  with the PS.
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
  higher-order consumer, traced above. `FusionAhrsUpdate` takes the magnetometer "in any
  calibrated units" and ignores a zero vector; `FusionModelMagnetic` applies a hard and soft
  iron calibration the consumer supplies.

## Shared patterns

- [Base driver interfaces](base-interfaces.md): handles, borrowing and test devices.
- [Interrupt handling](interrupts.md): the board glue's GPIO interrupt route.

## Phases

1. This design, reviewed.
2. Interface, `Mount`, `TimeSync` (host tests), the nRF TWIM `I2C_Device` adapter, the
   LSM6DS3TR-C implementation with events, XIAO glue, an example that streams frames over USB
   CDC, and the sense self-test extended to FIFO, watermark, overrun recovery, timestamps and
   tap. Hardware: XIAO nRF52840 Sense.
3. `ChipClock` with `TimeSync` on top (host tests), the interface additions (`wake_up.axes`,
   bandwidth, the magnetometer fields, `Mount.compose`), and the MPU-6050 and ICM-20948 streams
   to their design tables, the ICM-20948 with and without the AK09916, each with a self-test
   that streams over USB CDC. Hardware: a XIAO RP2040 with each breakout, unless the bench
   offers better (open questions).
4. Fusion as a module, with an attitude example; 9-axis once phase 3's magnetometer lands
   (the #213 thread).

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

Phase 3 proves each table row with a register fixture: a scripted bus that answers reads
with given bytes and records every write and read, plus a fake `ClockDevice`.

All three implementations have regressions for zero-frame accounting before a later service
error: loss and acknowledged events are reported first, with `more` set and `drained` clear;
the next fallible call, whichever it is, returns the deferred error once and without I/O.
Retained accounting survives lifecycle transitions until returned in `Serviced`, and a known
overflow is reported only once per FIFO epoch. An output slice that is too short is refused
before any I/O, so an argument error is never deferred.

| Row | Host test |
| --- | --- |
| `init` per chip | the write and read sequence with exact bytes, the `PWR_MGMT_1` write and read-back before the reset, no bus access during the 100 ms wait on the fake clock, `NotFound` on a wrong identity, `faulted` when `PWR_MGMT_1` does not read its reset value after the wait, a NACK on the reset write leaving `faulted` and `init` from `faulted` repeating the sequence, the ICM-20948 bank write before the identity read |
| `configure` | each rate table row's divider and filter bytes (ICM-20948 accelerometer setting 7 at 1125 Hz), rounding up between rows, `InvalidConfig` above the top rate, range encodings and `Applied` scales; `bandwidth_mhz` per sensor, MPU-6050 setting 0 with the 8 kHz divider down to 31.25 Hz and `InvalidConfig` below; the ICM-20948 wake-up threshold byte unchanged across ranges and rates |
| Admission and deadline | each row of the Bus rule table at 400 kHz and 100 kHz, with and without a pin and with the AK09916, counting the power-loss check, `I2C_MST_STATUS`, the status read after the last burst and the overflow traffic; the deadline examples with their `t_fixed` |
| Reset sequences | samples between every consecutive enable/reset transaction at start, recovery, drain and teardown in both layouts, including a magnetometer-on/off restart; frozen overflow prefixes survive new arrivals while reads free space; MPU USER_CTRL blocks samples while its self-clearing reset and layout writes run; the exact write order and bytes (`FIFO_RST` 0x1F then 0x00, `FIFO_EN_1`/`_2`, `USER_CTRL.FIFO_EN` set before the first reset on the ICM-20948) and the status read, at `start` and after each failure |
| Alignment and remainder | reads of `floor(count / record)` frames only for both records, a single remainder tolerated, a repeated one reset with unknown loss |
| Count latch | the count read starts at the high byte, two bytes in one transfer |
| Overflow | count at and one below the threshold; the flag after a burst and in a wake's status read; `INT_STATUS_2` with each of bits 0 to 4; MPU-6050 discards the pass; ICM-20948 keeps the complete layout enabled, freezes a prefix from a second count read and publishes the intact frames one batch per call over later calls with `more` set and `drained` clear, then resets; with no usable anchor, or an anchor that expires mid-drain, it discards and resets at once; `lost_frames` null and `lost_since_last` in the detecting call only, `gap_before` on the first frame after the reset; `stop` during the drain |
| Pair | index and interval from a count read, the bracket limit, four attempts, no pair at the threshold, before the first frame or during the overflow drain |
| `ChipClock` | frame ticks at 10 Hz and 1125 Hz with injected count-read phase: the rate converges within the stated bound, `rebase` keeps the rate, spacing never steps more than an eighth of a period, `timestamp_us` never decreases; the ICM-20948 centre rate from `TIMEBASE_CORRECTION_PLL` codes +12, −12, +127 and −128; the existing `TimeSync` tests unchanged |
| Startup discard | the discard count per rate, with no loss reported |
| Temperature | both formulas at the datasheet points (MPU-6050 −521 counts at 35 °C, ICM-20948 0 counts at 21 °C) |
| Events | ICM-20948 wake-on-motion threshold rounding, the 1020 mg limit, `wake_up_ms` above one period rejected and rechecked by `configure`, `axes` null, `WOM_INT` taken from every wake's status burst; MPU-6050 rejects every event |
| Banks | every bank 1, 2 or 3 access returns to bank 0, and a bus error there faults |
| Notification | pulse configuration bytes; every wake runs the power-loss check and then reads the status, and `PWR_MGMT_1` other than 0x01 leaves `faulted`; the streaming pass order (`I2C_MST_STATUS` before the count read); latches keep a data-ready bit read by `service` for `read_frame` and an overflow bit read by `read_frame` for `service`; every call drains every whole frame its count shows up to one batch; "service until `drained`" ends with a pulse on every sample; a pulse during `service` leaves the flag set |
| `read_frame` | readiness from the latch or a fresh status read (`RAW_DATA_0_RDY_INT` on the ICM-20948, never `DATA_RDY_STATUS`), the power-loss check before each `NotReady` from a fresh status read (a reset value leaves `faulted`), the 12-, 14- and 23-byte bursts, the `I2C_MST_STATUS` read after the 23-byte burst |
| Magnetometer | the slave 4 transfer bytes with the `I2C_MST_STATUS` read before it (a stale `I2C_SLV4_DONE` does not end the transfer), the NACK and 10 ms timeout paths each leaving `faulted` from `init`, `start`, `stop` and `mag_self_test`, and `deinit` ending in `off`; every slave 4 transfer issued with `PWR_MGMT_2` = 0x3F; bring-up order with exact bytes and `NotFound` on a wrong `WIA1` or `WIA2`; start (with the 100 µs wait on the fake clock) and stop bytes per rate; decode of little-endian counts, `DRDY`, `DOR` and `HOFL` into the flags; the freshness rule over scripted record sequences for one read per record and for ten reads per record (a `DRDY` = 1 read overwritten before the record, then changed bytes), identical nine bytes with `DRDY` = 1 never new, a fixed bit set never new and `mag_gap` on the next, the first sample after `start` only with `DRDY` = 1, a FIFO reset keeping the comparison bytes; a slave 0 NACK putting `mag_gap` on the first new sample above the pass's count and, in `sampling`, on a later `read_frame`; `read_frame` flags against the previous call; `mag` held across frames and cleared by `stop` and a FIFO reset; `configure` rejecting a rate above the frame rate or without `Capabilities.mag`; `mag_self_test` writes, the `ST1` polls, `Timeout` when a poll begun 8.2 ms after the self-test write still shows `DRDY` = 0, the reads ending on `ST2`, and pass and fail against AKM's limits |
| `self_test` (MPU-6050) | the six-step sequence with exact bytes, no bus access during either 200 ms wait on the fake clock, 50 bursts per phase each after `DATA_RDY_INT`, `Timeout` and `faulted` when the bit stays clear for two slow-side periods, the factory-trim formula of RM §4.1, pass and fail at the ±14% limits, a zero code failing with no change, and the restored registers |
| `stop`, `deinit` | the write order, discard without loss, the ICM-20948 second status read after one period, the AK09916 powered down after the sensors and slave 0 are off; `deinit` from `sampling` and `streaming` running `stop`'s sequence first; an injected bus error in `deinit` followed by attempts of every remaining step, with the phase ending in `off` and no return value |
| `Capabilities` | rates, ranges, FIFO frames (24 and 12 with the AK09916), events, `interrupt`, `bandwidth_select` and `mag` per construction |

On hardware the self-tests measure what the datasheets leave open: the rate error against the
host clock, the ICM-20948 FIFO size and record order (with and without the AK09916 bytes),
overflow recovery, whether the status bits set with their enables clear, whether the pin pulses
for a new sample while an earlier status bit is still set, the startup discard, the self-tests
on each part, and for the AK09916: the master cycle (records with `DRDY` = 1 per second at
100 Hz and 112.5 Hz frames, about 100 with one read per record and about 10.23 at 1.1 kHz, with
`LP_CONFIG` = 0x40 and, if that shows 1.1 kHz, 0x00), the AK09916's rate against the frame clock
(the `DRDY` count per second in the setting that reads once per record, and the `DOR` count),
and the slave 0 NACK count.

## Open questions

- Which other IMUs are on the bench (David is locating them); they pick phase 3's hardware.
  The XIAO ESP32S3 Sense has no IMU (camera, microphone and SD card only, per Seeed's
  [datasheet](https://files.seeedstudio.com/Bazaar/product_pdf/102010635.pdf)).
- Whether the three timestamp registers latch together cannot be proven from
  outside over I²C. The bench probe reports torn observations as information
  only. A nonzero count proves the bytes can tear, and the double read stays
  because coherent observations cannot establish latching.
- Whether a latched event source survives sensor power-down: DocID030071 and AN5130 do not
  say. The sense self-test leaves a tap unread through power-down and prints the result.
  The production `stop` reads the sources before and after power-down either way.
- Chips that fuse on board (BNO08x): a `Capabilities` extension, after a consumer needs one.
- A magnetometer on its own bus with its own clock: its own interface, with its samples
  stamped on the host clock, once a board carries one. The `MagCapabilities` scale and axes
  would carry over.
- PS-MPU-6000A-00 citations are to Rev 3.3. Rev 3.4 is the latest, but no copy was reachable.
  Rev 3.3 §9.1 refers to a register read/write start-up time in §6.3 that its table lacks, so
  the board waits 100 ms before `init`.
- The ICM-20948 FIFO size: DS §4.16 says 4 kbytes, varying with the DMP feature set; the driver
  assumes 512 bytes. The self-test fills the FIFO in snapshot mode and reads where the count
  stops.
- The ICM-20948 gyro rate base: DS §10.1's text says 1.1 kHz, while §3.1 Table 1 and Table 16
  say 1125 Hz. The estimator absorbs either, but `Applied.rate_mhz` and the accelerometer pairing
  assume 1125 Hz. The self-test measures the rate against the host clock with the
  `TIMEBASE_CORRECTION_PLL` correction applied.
- The ICM-20948 FIFO record order, with and without the slave 0 bytes, and whether
  accelerometer and gyroscope samples pair one to one at equal dividers (DS states neither).
  The self-test checks gravity on the accelerometer axes, near zero on the gyroscope with the
  board still, and the Earth's field (with `ST1` and `ST2` bit patterns) in the slave 0 bytes.
- Whether a record's slave 0 bytes come from that sample cycle's read or the previous one, and
  what `EXT_SLV_SENS_DATA` holds after a NACKed read (DS §11.3, §11.6 do not say). A NACKed
  slave 0 read whose bytes pass the fixed-bit check but differ from the held sample is marked
  `mag_new`. The time bound covers both cycles; the freshness rule leaves a stale copy
  unmarked, and the NACK marks the gap.
- The I²C master's cycle while the sensors run with `LP_CONFIG.I2C_MST_CYCLE` = 1: the sample
  rate (DS §11.1, §11.6) or `I2C_MST_ODR_CONFIG`'s 1.1 kHz (DS §8.3; Zephyr's code reads it that
  way). The freshness rule and the slave 4 transfers hold under either; the time bound and the
  `DOR` coverage differ (Magnetometer, master cycle rule). The self-test counts `DRDY` = 1
  records at 100 Hz with 112.5 Hz frames, about 100 per second for one read per record and
  about 10.23 for 1.1 kHz, and repeats the count with `LP_CONFIG` = 0x00 if it shows 1.1 kHz;
  which setting the design keeps is David's decision with that result.
- The AK09916's oscillator accuracy (the AK09916C datasheet gives none) against the frame
  rate. With one read per record a missed sample shows as `DOR`; with the master on its own
  1.1 kHz cycle, a sample goes unmarked only with the AK09916 6.88% faster than the frame clock's
  slow side at 112.5 Hz. The self-test measures the rate from the `DRDY` = 1 count in the setting
  that reads once per record, and counts `DOR`.
- The AK09916's reset time after `SRST` (AK09916C §9.2 gives none): 100 ms as PX4, where Zephyr
  uses 1 ms.
- Whether a FIFO count can land inside a frame write (neither datasheet says). The remainder check
  tolerates one; the self-test counts remainders.
- Whether `DATA_RDY_INT`, `FIFO_OFLOW_INT`, `RAW_DATA_0_RDY_INT` and `FIFO_OVERFLOW_INT` set
  with their interrupt enables clear (RM §4.15, §4.16; DS §8.7 to §8.9 describe the enables as
  propagating to the pin). The driver keeps data ready and overflow enabled wherever it relies on
  them, so the design does not depend on the answer; if the bits do set, the ICM-20948 can leave
  `RAW_DATA_0_RDY_EN` off in `sampling` with wake-up enabled, so a motion consumer is woken only
  by motion.
- Whether the pin pulses for a new sample while an earlier status bit is still set. The design
  reads and clears the status on every wake, so it does not depend on the answer; the self-test
  records it.
- Whether the ICM-20948 output registers copy together for a burst read: the RM states it for the
  MPU-6050 (§4.17), the DS does not. `read_frame` reads in one burst either way.
- Filter delay is not subtracted from timestamps: the RM gives it per setting (§4.3), the DS does
  not. A consumer that aligns IMU frames with other sensors needs it in `Applied`.
- MPU-6050 motion detection: RM Rev 4.2 omits the registers, RM Rev 4.0 lists them without a
  duration, and PS Rev 3.3 gives the threshold step as 32 mg in its §6.2 table and 1 mg in §8.1
  and its revision history (§8.1 also gives the duration in 1 ms steps). A bench measurement of the threshold step on the part would settle the
  unit; until then the MPU-6050 offers no events.
- The in-tree polled drivers' scales: `ICM_20948` divides by the largest `i16` over the range
  instead of the datasheet sensitivity, and its sample mode turns on gyro duty cycling
  (`LP_CONFIG.GYRO_CYCLE`). The streams use the datasheet values; the polled API is unchanged
  in phase 3.
- Fusion as a wrapped C module or a Zig port: wrapped, see [attitude.md](attitude.md)
  ([#213](https://github.com/valthon/microzig/issues/213)).
- The period allowance below 104 Hz: the loss count's `max(1 tick, P / 385)` and the
 tolerance's `P / 64` scale with the period on the assumption that drift is a fraction of
 the rate. Board captures exist at 104 Hz and 416 Hz only.
- The estimate's movement over long runs at 208 Hz and 416 Hz: the one-tick allowance rests
 on a 15-minute capture at 104 Hz.
- Whether the chip can drop one FIFO frame with the pattern intact. The tear-plus-missing
 case and the first-frame backward check are handled without that knowledge (A5, R1 to R5).
