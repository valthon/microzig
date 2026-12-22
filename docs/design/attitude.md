# Attitude estimation (design)

Covers: modules/fusion/, modules/foundation-libc/src/modules/math.zig, drivers/src/imu/mount.zig, drivers/src/imu/stillness.zig, drivers/src/imu/mount_check.zig, port/nordic/nrf5x/src/boards/xiao_nrf52840_sense.zig, examples/nordic/nrf5x/src/attitude.zig, examples/nordic/nrf5x/src/imu_mount_check.zig, examples/nordic/nrf5x/src/imu_common.zig

## Purpose

`modules/fusion` turns the frames of any `drivers.base.IMU` into an attitude. It wraps
xioTechnologies Fusion, the AHRS that [imu.md](imu.md) traces as the reference consumer, and adds
the glue the interface makes necessary: count scaling, the board mount, calibration, per-frame
periods from timestamps, gyroscope bias tracking, and data gaps. Outputs: the quaternion and Euler
angles (body to earth, NWU by default, or ENU or NED), gravity and linear acceleration in the
board frame, and acceleration in the earth frame.

It is six-axis only. Heading (yaw) has no absolute reference and drifts with the residual gyro
bias. `drivers.base.IMU` frames can carry magnetometer samples ([imu.md](imu.md)), but
`Attitude` does not use them yet (open questions).

## Code map

- `modules/fusion/build.zig`: compiles the Fusion C sources at the pinned upstream tag, with
  `FUSION_USE_NORMAL_SQRT` when the target has a hardware square root (decisions below).
  Freestanding targets link `foundation-libc`, as `modules/openthread` does.
- `modules/fusion/src/c.zig`: the translated headers. Nothing else imports it.
- `modules/fusion/src/shim.c`: pointer-only entry points for the Fusion functions `root.zig`
  uses that pass or return a `FusionVector`, `FusionQuaternion`, `FusionEuler` or
  `FusionAhrsFlags` by value (invariants below). Wrapping another such function, such as
  `FusionAhrsUpdateExternalHeading` or `FusionCompass`, starts with an entry here.
- `modules/fusion/src/root.zig`: `Ahrs` and `Bias`, typed wrappers with Zig settings structs and
  `[3]f32` / `Quaternion` values; `Euler`, `Convention`, `Flags`.
- `modules/fusion/src/attitude.zig:Attitude`: the IMU consumer. `init(settings, applied, mount)`,
  `reconfigure(applied)`, `update(frame) Result`, and getters for the outputs.
- `modules/foundation-libc/src/modules/math.zig`: implements the `math.h` functions Fusion calls
  that compiler-rt does not provide (`asinf`, `atan2f`, `powf`), from `std.math`.
- `drivers/src/imu/stillness.zig:Stillness`: a window detector over gyro and accelerometer
  vectors; still when every gyro axis varies by less than a threshold across the window, the
  accelerometer norm stays within 5 % of 1 g and, where the caller sets one, gravity's direction
  varies by less than an angle limit. It reports the window's mean vectors. Shared by
  `MountCheck` and `Attitude`.
- `drivers/src/imu/mount.zig:Mount.from_gravity`: the mount whose board +z and board +x are
  given signed chip axes; `null` unless the two are perpendicular.
- `drivers/src/imu/mount_check.zig:MountCheck`: measures a mount from prompted poses (below).
- `examples/nordic/nrf5x/src/imu_common.zig`: the IMU, bus, interrupt and USB CDC setup that
  `imu_stream`, `attitude` and `imu_mount_check` share; an example may set its own `imu_config`.
- `examples/nordic/nrf5x/src/attitude.zig`: streams the XIAO nRF52840 Sense IMU into
  `Attitude` and prints one CSV row per frame over USB CDC, with the cycles each update took.
- `examples/nordic/nrf5x/src/imu_mount_check.zig`: runs `MountCheck` on raw chip axes, prompts
  each pose over USB CDC and prints the measured mount.
- `modules/fusion/tools/replay.zig` (`zig build replay -Dnormal_sqrt=<bool> -Dcapture=<csv>`): replays
  the raw columns of an `attitude` capture through `Attitude` on the host, built with the
  capture's square-root setting, and compares the quaternions. Fusion's C sources build with
  `-ffp-contract=off` on every target, so the host does not fuse multiply-adds that the device
  does not.

## Decisions

- **Wrap the C library, do not port it.** Fusion (MIT) is about 2,000 lines of portable C99,
  headers included; this module pins v1.3.4. Wrapping keeps the reference behavior exactly and
  makes an upstream release a hash bump; `modules/openthread` and `modules/zigbee` set the
  pattern. A Zig port would run the same float arithmetic and would have to be re-verified
  against upstream on every release.
- **Hardware square root when the target has one.** Fusion normalises with a fast inverse square
  root unless `FUSION_USE_NORMAL_SQRT` is defined. The build defines it when the target's float
  ABI is hard and the CPU has a single-precision square root (`VSQRT.F32` on an FPv4-SP
  Cortex-M4F, `fsqrt.s` from the RISC-V `F` extension); otherwise upstream's default stands. A
  build option overrides it.
- **The FPU is the target's business.** The nRF52 targets build soft-float today
  (`port/nordic/nrf5x/build.zig`: `abi = .eabi`, no `vfp4d16sp`, and the soft-float SoftDevice
  Controller and MPSL archives), so Fusion runs in software there although the nRF52840 has an
  FPv4-SP FPU (`cpu.fpuPresent` in nrfx's `bsp/stable/mdk/nrf52/nrf52840/nrf52840.svd`).
  Switching the port to hard float changes the ABI of every nRF image and its prebuilt archives,
  so it is its own change. The example's cycle count measures what that change buys.
- **Board axes, then calibration, then bias, then AHRS.** `Attitude` scales counts with
  `Applied` to g and dps and applies the board's `Mount`, so Fusion never sees chip axes and one
  `Mount` per board stays the only place axes turn, as [imu.md](imu.md) requires. An optional
  `Calibration` follows (misalignment matrix, sensitivity and offset per sensor, in board axes and
  in g and dps; Fusion's `FusionModelInertial`; identity by default). Each gyro vector then passes
  through `Bias` (`FusionBias`, upstream defaults: 3 dps stationary threshold, 3 s period), as
  upstream's advanced example does. AHRS settings default to that example's: gain 0.5,
  acceleration rejection 10°, rejection timeout 5 s, NWU.
- **Seeding the bias.** `FusionBias` learns only while the offset-corrected gyro stays under its
  threshold, and the LSM6DS3TR-C's typical zero-rate level is ±3 dps (DocID030071 Rev 3 §4.1,
  Table 3, `G_TyOff`), so a part can sit outside it forever. When `Stillness` holds for the bias
  period with noise-level limits (every gyro axis varies by under 1 dps, gravity's direction by
  under 2°), the corrected gyro mean still exceeds the threshold, and every axis of the raw mean
  is within 10 dps (about three times `G_TyOff`), `Attitude` sets the `Bias` offset to the raw
  mean; `FusionBias` tracks from there. A slow steady turn about the vertical under that cap
  cannot be told from bias without a magnetometer (open questions).
- **Keeping the heading.** `FusionAhrsUpdateNoMagnetometer` zeroes the heading on every update
  while Fusion's startup flag is set (`FusionAhrs.c`), and both `FusionAhrsRestart` and Fusion's
  internal overrange restart set that flag. `Attitude` therefore calls
  `FusionAhrsUpdateNoMagnetometer` only during the first startup after `init` or `reconfigure`
  (until Fusion's startup flag first clears; a row 4 restart inside it does not end it),
  where a heading of zero defines the earth frame, and `FusionAhrsUpdate` with a zero
  magnetometer (no heading feedback) for every other update. A gap restart or an overrange then
  keeps the heading, which nothing else can recover without a magnetometer, while the startup
  gain pulls roll and pitch back to the accelerometer.

## Invariants

- `Attitude` needs both sensors and a usable rate: `init` and `reconfigure` return
  `error.Unsupported` when `applied.accel_range_g` or `applied.gyro_range_dps` is null, or the
  nominal period exceeds 100 ms (a rate under 10 Hz). Fusion's feedback step is the gain times
  the period, applied to the error as an angular rate, so one update removes about that fraction
  of a small error; with the startup gain of 10 it overshoots once the product passes 1.
- During Fusion's startup an update's period is clamped to 100 ms, for the same reason. Out of
  startup (gain 0.5) the period is used as measured, up to `max_gap_us`.
- `max_gap_us` defaults to the larger of 100 ms and three nominal periods. `init` and
  `reconfigure` reject a value under two nominal periods or over 1 s.
- The nominal rate sets Fusion's sample-count timeouts (startup ramp, rejection timeout, bias
  stationary period). The period of each update is the difference of consecutive applied
  `timestamp_us` values; only a first frame or a restart uses the nominal period.
- `gyroscopeRange` is `applied.gyro_range_dps`, so Fusion's overrange recovery triggers at 98 %
  of the configured range, as upstream recommends.
- A frame is never applied twice and never applied with a period of zero or less.
- A gap restart keeps the quaternion and the bias offset. `reconfigure` restarts the filter and
  the bias timer, keeps the bias offset, the settings and the convention, and takes the new
  scales; frames from the old configuration are not passed in after it.
- `c.zig` types never appear in a public signature.
- No struct or union crosses the Zig to C boundary by value. Zig 0.17.1 passes Fusion's
  12-byte vector unions to C differently from the Arm AAPCS: it aligns each to an even core
  register and pads it to 16 bytes, so `FusionAhrsUpdate` read its gyroscope and accelerometer
  from the wrong registers and stack slots on the nRF52840 while the host was correct.
  `root.zig` calls C only through `call`, which rejects such a signature at compile time, and
  the by-value calls happen between C functions in `shim.c`. A test checks that `root.zig` names
  no C function outside `call`, only the Fusion state and settings types; `c.zig` is imported
  nowhere else.

## Design tables

`Attitude` is foreground-only: it holds no interrupt state and is called from the loop that
services the IMU. Each frame takes the first row that matches, top to bottom. `dt` is its
`timestamp_us` minus the last applied frame's, and `startup` is Fusion's startup flag before the
update. `gap` in the result is set whenever the frame has `gap_before`, whatever the row.

| # | Frame | Action | `Result` |
| --- | --- | --- | --- |
| 1 | accel or gyro flag clear | drop; nothing changes, the next frame can still be first | `skipped` |
| 2 | first applied frame since `init` or `reconfigure` | update with the nominal period | `applied` |
| 3 | `dt <= 0` | drop; the last timestamp stays | `skipped` |
| 4 | `dt > max_gap_us` | restart keeping the quaternion, update with the nominal period | `restarted` |
| 5 | any other frame | update with `dt`, clamped to 100 ms while `startup` (across a gap, the rate is assumed constant) | `applied` |

A consumer that reads frames slower than the nominal rate, such as a polled `read_frame` loop,
lands in row 5 and leaves startup normally. A startup frame with a measured period over 100 ms
integrates only 100 ms of rotation; that loss is accepted, since the startup gain is already
pulling the attitude to the accelerometer.

## Board axes and the mount check

The XIAO nRF52840 Sense board frame: +z out of the face that carries the USB-C receptacle,
+x along the long axis toward the USB-C receptacle, +y = z × x (the left edge seen from that face
with the receptacle pointing away). The LSM6DS3TR-C's accelerometer and gyroscope share the
package axes (DocID030071 Rev 3 §3, Figure 1), so one mount serves both.

Seeed publishes no axis drawing for the board, so the mount is measured. A still pose says only
which chip axis is up, not which board axis the operator meant, so `MountCheck` prompts the poses
in a fixed order and waits for each, at any pace: top face up (board +z up), USB-C pointing up
(board +x up), left edge up (board +y up). A pose is accepted when `Stillness` (gyro variation
under 1 dps per axis) holds for 2 s and the mean gravity lies within 10° of a chip axis; that axis
and its sign are the pose's reading. The first two readings give `Mount.from_gravity`; the third
must equal the mount's board +y. On the board the check measures `.nx_ny_z`: the LSM6DS3TR-C sits
rotated 180° about board z, which the board file's `imu_mount` records.

Between consecutive poses `MountCheck` integrates the gyro as a quaternion, after subtracting the
mean gyro of the most recent still window before the move. While waiting in the
accepted source pose it refreshes the gravity and bias from successive 2 s windows,
keeps the move quaternion at identity and leaves the move clock unset. Motion starts
that clock at the preceding sample and begins integration; operator waiting time and
its drift never enter the move. The same anchoring applies after either accepted pose
and after the board returns to the source pose of an inconclusive move. It rotates the first pose's measured gravity by
that quaternion and requires it to match the second pose's measured gravity within 15°. The
LSM6DS3TR-C's typical zero-g offset of ±40 mg (Table 3, `LA_TyOff`) alone tilts each measured
gravity by about 2.3°, while a wrong axis or sign gives an error near 90°. This holds
whatever the operator does about the vertical while moving, and checks that the gyroscope turns
the same way as the accelerometer reports. The result prints each move's duration and angle
error. Residual bias grows with a move's length, so a move longer than 60 s whose error exceeds
the tolerance is reported as inconclusive, not as a failure. Within the tolerance it still passes:
a wrong gyro mapping gives an error of 90° or more for these quarter turns, and drift would have
to supply the missing rotation about the right axis, in the right direction and to within 15°.
A move longer than 10 min is inconclusive either way. Holding the board in mid-air, away from any
axis, is part of the move and does not re-anchor it. A move in which any gyro sample reached 98 % of the
configured range is also inconclusive, because the clipped rate shortens the integrated
rotation; the mount check example configures the full ±2000 dps range (DocID030071 Rev 3 §4.1,
Table 3) so that only a violent move clips. After an inconclusive move the check keeps the poses
already accepted and asks for the board to be put back in the pose the move started from. It
ignores every still window until one lies within about 25° of that pose's measured gravity, then
re-anchors there, reports the return (result `resumed`) and measures the move again; the example
prompt says to hold the board still there for the 2 s window. A board left where the inconclusive move ended is
never taken as a pose, however it is disturbed: its gravity is more than 25° from the source
pose's, or the window there would have re-anchored the move instead of ending it.
Nothing waits on the operator with a deadline. Once complete, reopening the port prints the
measured mount and the verdict again.

## Prior art

- [xioTechnologies Fusion](https://github.com/xioTechnologies/Fusion) v1.3.4: the algorithm,
  wrapped unchanged. Its `FusionRemap` alignments are the same 24 rotations as `Mount`.
- Madgwick, "AHRS algorithms and calibration solutions to facilitate new applications using
  low-cost MEMS" (PhD thesis, University of Bristol, 2014), chapter 7: the revised AHRS that
  Fusion implements. It differs from Madgwick's 2010 gradient-descent filter, and like Mahony,
  Hamel and Pflimlin's complementary filter (IEEE TAC 2008) it feeds back an error as an angular
  rate. Fusion adds the startup ramp, acceleration rejection and overrange recovery.
- Arduino `MadgwickAHRS` and Adafruit `Adafruit_AHRS`, Rust `ahrs` 0.8.0: Madgwick and Mahony
  filters with a fixed sample period and no gap handling. `Attitude` takes the period from
  timestamps and handles gaps because `drivers.base.IMU` reports both.
- `modules/openthread/build.zig`: wrapping an upstream C library as a lazy dependency and linking
  `foundation-libc` on freestanding targets. Reused as is.
- [imu.md](imu.md), consumer trace: the Fusion rows this design implements.
- `examples/nordic/nrf5x/src/imu_stream.zig`: the IMU, bus, interrupt and USB CDC setup, now in
  `imu_common.zig` and shared by all three examples.
- Linux IIO `mount_matrix`
  ([docs](https://www.kernel.org/doc/Documentation/devicetree/bindings/iio/mount-matrix.txt)):
  a per-board rotation from chip to device axes.

## Shared patterns

- [Base driver interfaces](base-interfaces.md): `Attitude` consumes the IMU handle's frames and
  never owns the device.

## Evidence

- Frame table, heading across a gap restart and an overrange, leaving startup at 10 Hz and with
  frames slower than the nominal rate, and bias seeding: host tests reject a steady turn above
  the 10 dps cap and a steady non-vertical turn whose gravity direction changes by more than
  2° over the window. A slow vertical turn under the cap is seeded, documenting the known
  limit. Host tests in
  `modules/fusion/src/attitude.zig` drive `Attitude` with `IMU.Frame` values for each row.
- Equivalence with upstream usage: a host test quantises upstream's
  `Examples/Python/sensor_data.csv` to counts at 2000 dps and 16 g, replays it through `Attitude`,
  and through direct Fusion calls arranged as upstream's advanced example with the same quantised
  inputs, no magnetometer and the nominal first period, and requires identical quaternions.
- Physical sanity: host tests for a constant rotation rate (the integrated angle) and a static
  tilt (convergence to the accelerometer's inclination).
- The same tests run on soft-float 32-bit Arm, the nRF52840's calling convention:
  `zig build test -Dtarget=arm-linux-musleabi -Dtest_normal_sqrt=false` in `modules/fusion`,
  on a machine that runs Arm Linux binaries (qemu-user).
- `Mount.from_gravity`, `Stillness` and `MountCheck`: host tests in `drivers/src/imu/`, including
  every one of the 24 rotations and a move with a turn about the vertical.
- On the XIAO nRF52840 Sense: `imu_mount_check` measures `imu_mount`; `attitude` reports roll and
  pitch at the prompted poses, and its capture replays on the host, with the same square-root
  setting, to the same quaternions within the tolerance the replay tool states.

## Open questions

- Hard float on the nRF52 targets ([#232](https://github.com/valthon/microzig/issues/232)): its own change, measured by the example's cycle count. Once
  it lands, a disassembly check that Fusion's normalisation uses `vsqrt.f32`.
- Magnetometer heading, which would also tell a slow steady turn from gyro bias. The IMU
  interface carries magnetometer samples and imu.md traces Fusion's nine-axis update as a
  consumer; `Attitude` passing them, with hard- and soft-iron calibration and magnetic
  rejection, is its own change, tested on a board that has a magnetometer.

## Capture boundaries

The attitude CSV format 1 header starts a new filter initialized from scratch, including
quaternion, bias, stillness window and startup history. Its applied scales, ranges, rate,
mount and square-root mode plus the format 1 fixed settings (the defaults printed in the
settings comment) specify everything replay needs. A reconnect (which abandons unconfirmed USB
rows) or a service failure (after which the driver is initialized again) ends the segment.
Before another frame is serialized, the example emits a fresh header and initializes the filter
again, so heading and learned bias do not persist across capture boundaries. A known sensor loss
or a rejected batch does not end the segment: its `loss` or `reject` row is printed inline, the
first frame sampled after the loss carries `gap=1` (frames drained before the loss was detected
may follow the row with `gap=0`), and `Attitude` handles the gap by the frame table, on the board
and in replay alike, since every row of the segment reaches the host. Firmware updates
only frames serialized in that segment; buffered frames abandoned at reconnect are discarded.
Replay initializes on every header, even within one file, and permits a torn terminal frame or header
line immediately before a fresh header or EOF. A complete delivered row is always checked.
Host replay tests cover a dropped applied row, a torn reconnect row, a capture opened
only after reconnect, and a short and a long sensor loss inside one segment.
