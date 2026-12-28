# CH32V startup and time base

Covers: core/src/microzig.zig, port/wch/ch32v/build.zig, port/wch/ch32v/src/boards/, port/wch/ch32v/src/chips/, port/wch/ch32v/src/cpus/, port/wch/ch32v/src/hals/, examples/wch/ch32v/

## Purpose

A shared HAL startup sequence establishes clock rates, counter ownership and deadline
readiness on CH32V20x and CH32V30x before a driver touches hardware. Firmware chooses its clock
preset and time base at comptime. CH32V003 and CH32V103 keep their legacy startup and use none of
the options below.

## Code map

HAL and board paths are relative to `port/wch/ch32v/src/`, and example paths to
`examples/wch/ch32v/src/`.

- `core/src/microzig.zig:microzig_main` calls the root `init` when the firmware declares one,
  otherwise the HAL `init`. It never calls `board.init`.
- `cpus/main.zig:_system_init` installs the vector table, runs `clocks.cpu_startup` with
  interrupts masked, then enables global interrupts. On V003 and V103 it calls the family's
  `system_init` instead.
- `hals/clocks.zig:init` is the startup transition: it applies the preset or adopts the inherited
  tree, starts the selected counter and publishes Ready. `ensure_ready` runs it only if it has not
  completed; the V20x/V30x HAL `init` and the board initializers use `ensure_ready`.
- `hals/clocks.zig:try_get_freqs` decodes the live rates, `is_ready` and `is_configured` answer
  driver admission, and `note_claim` seals the tree.
- `hals/time.zig:selection` resolves the time base. `start`, `freeze` and `enable_irq` belong to
  the transition. `systick_deadline.zig` reads SysTick.
- `hals/ch32v20x.zig:HAL_Options` and `hals/ch32v30x.zig:HAL_Options` hold the application's
  `timebase`, `use_tim2_timebase` and `clock_preset`.
- `boards/`: each V20x/V30x board declares a `clock_preset` and an `init` that finishes the
  board's own setup on the established tree.

### Startup paths

| Path | Clock tree | Time base |
| --- | --- | --- |
| V003 chip or board | the family's `system_init` selects HSI. The board's `clock_config` is a rate declaration and is not applied | none; the application owns SysTick |
| V103 chip or board | `system_init`, then the HAL `init` applies the 48 MHz HSI PLL (`clocks.init_legacy`) | none (see Open questions in [CH32V peripherals](ch32v-peripherals.md)) |
| V20x or V30x chip, no board | HSI from `cpu_startup`, adopted without a preset | `.tim2` when core calls `hal.init`, `.systick` under a root `init`, once that `init` calls `clocks.init` or `clocks.ensure_ready`. A root `init` replaces `hal.init`, so one that calls neither leaves the time base off |
| V20x or V30x board | the board's `clock_preset`, whichever entry runs first, unless the application overrides it. With `null` it stays on HSI, as without a board | as above |
| Later `board.init` from `main` | V20x and V30x reuse the established tree; V103 applies its preset again | V20x and V30x reuse the running counter; V103 has none |
| Root `init` calling `board.init` or `clocks.init` | the resolved preset | `.systick` unless the application selects another |

| Board | Preset | `board.init` also |
| --- | --- | --- |
| LANA TNY, QT Py CH32V203 | HSI PLL, 48 MHz | enables the USBD clock |
| Suzuduino Uno V1b | HSI PLL, 48 MHz | enables the USBFS clock |
| nanoCH32V203 | 8 MHz crystal, 48 MHz | enables the USBFS clock |
| nanoCH32V305, CH32Vx03C-R0-1v0 (file not exported by `build.zig`) | HSI PLL, 48 MHz | |
| CH32V307V-R1-1v0 | 8 MHz crystal, 48 MHz | enables the USBHS clock with its PHY reference |
| YD-CH32V307VCT6 | 8 MHz crystal, 96 MHz | sets up the LEDs and returns a `PolledClock` |
| YD-CH32V307VCT6 on USBFS (`yd_ch32v307vct6_usbfs`) | 8 MHz crystal, 96 MHz | sets up the LEDs and enables the USBFS clock |

Examples that depart from these defaults:

- `blinky_systick.zig` and `blinky_wfe.zig` select `.none`, because the application owns SysTick.
  `blinky_systick.zig` also builds for V003, so it sets the option only where the HAL has it.
- `blinky.zig` sets `clock_preset = null`: its software delay assumes HSI.
- `dma.zig` and the `selftest_*` images that take tick measurements or hold off TIM2 service select
  `.systick`.
- `adc_timer_compile.zig` sets `use_tim2_timebase = false`, because it constructs a TIM2 driver.
- The Ethernet and SD card examples run with interrupts masked. They declare a root `init`, so they
  get `.systick` without an option.

## Invariants

These rules hold on V20x and V30x.

### Time base

- An image has one HAL time base, fixed at comptime (`hals/time.zig:selection`). `.tim2` reserves
  TIM2 and its update IRQ, `.systick` reads SysTick without an interrupt, and `.none` claims
  neither. The same value drives the vector table, the interrupt enable, counter ownership and
  driver admission.
- The first of these that is set decides: the application's `microzig_options.hal.timebase` or its
  alias `use_tim2_timebase` (`true` is `.tim2`, `false` is `.systick`), the board's
  `timebase_default` (its `root` value when the firmware root declares `init`, otherwise its
  `implicit` value), then the family default. Setting both application options to different values
  is a compile error. No in-tree board declares a `timebase_default`.
- The family default is `.tim2` when core calls `hal.init`, and `.systick` when the firmware root
  declares its own `init`, which leaves TIM2 free.
- `clocks.init` is the only place a HAL counter starts, at the final clock rate, at the end of the
  transition. Any inherited count is discarded, so boot time is zero at Ready.
- A HAL deadline is an absolute timestamp on `hal.time.get_time_since_boot` or, for a short
  peripheral wait, a tick budget from `tick_deadline_after`. Both, and every wait, use the selected
  counter. A wait rounds up to whole ticks and adds one tick for the phase of the start sample, so
  it is never shorter than requested. A zero wait returns at once, before any check.
- `PolledClock.init` attaches to the running counter and records a local origin. It never starts or
  resets hardware.
- `get_ticks` returns the raw tick count since Ready and `tick_hz` its rate, for measurements finer
  than a microsecond. Both panic with `.none`.
- With `.tim2`, HAL time needs the TIM2 IRQ serviced before a second rollover. A bounded critical
  section may still read the time, because the read includes one pending rollover.
- `sleep_us`, `sleep_ms`, `delay_us`, `deadline_in_us`, `deadline_in_ms` and `deadline_after` panic
  unless the time base is usable (`hals/time.zig:is_usable`): the counter runs and, with `.tim2`,
  global interrupts and the TIM2 IRQ are enabled. Drivers make the same check at admission and
  return an error. Reading the time and `tick_deadline_after` do not check it.
- `delay_us_admitted` and `deadline_after_admitted` skip the check, for a wait inside an operation
  that its foreground entry point has already admitted. No code measures how long TIM2 service is
  held off: with `.tim2`, their caller keeps it within half a rollover period, and an image that
  cannot keep that bound selects `.systick`.

### Clock tree

- An image has at most one preset, resolved at comptime: `microzig_options.hal.clock_preset` if the
  application sets it, otherwise the board's `clock_preset`. An explicit `null` means no preset.
- With a preset, startup applies it. Without one, startup keeps the running tree if it can decode
  its rates, and switches to HSI if not.
- The first driver claim or an applied preset seals the tree until reset, and releasing the driver
  does not unseal it. `clocks.init` then returns `error.ClockLocked` and changes nothing.
  `clocks.ensure_ready` and `board.init` succeed on a sealed tree because they only reuse it.
- Application writes to the system clock registers after startup are outside the contract.
  Peripheral gates, local dividers, PLL3 (Ethernet), the USBHS PHY reference and the backup domain
  belong to their drivers.
- Rates are decoded from the live registers. An inherited HSE tree is adopted only if its crystal
  rate is declared.
- Flash operations, timed RTC access and IWDG start also require that a preset was applied
  (`clocks.is_configured`).
- Where USBPRE affects the system PLL input, only startup writes it. There `enable_usbfs_clock` and
  `enable_usbd_clock` check it and return `error.UnsupportedClock` before any write if it does not
  suit USB. On other variants they program the USB divider themselves (RM V2.5 §3.4.2).

### Clock switching

- Every change of tree goes through HSI (`clocks.zig:switch_to_hsi`): enable HSI and wait for
  HSIRDY, select it and wait for SWS, reset the bus dividers, stop the PLLs and wait for their ready
  bits to clear, then stop HSE and wait for HSERDY to clear. PLL and HSE fields are written only
  after that (RM V2.5 §3.3.2, §3.3.4, §3.4.1, §3.4.2, §3.4.12).
- A preset names crystal or bypass mode. HSEBYP is written only while HSE is stopped (RM V2.5
  §3.4.1).
- The bus division a faster source needs is set before that source is selected.
- Each wait is bounded by a poll count, not by HAL time. An expired wait fails startup.
- Startup leaves the reset causes and the backup domain unchanged.

### Interrupts and clock security

- Startup runs with interrupts masked and first clears what the previous code left: PFIC enables and
  pending bits, the priority threshold and the VTF entries (RM V2.5 §9.5.2). After that, only the
  owner of an interrupt line enables it, once it has cleared the source and its pending bit.
- The TIM2 IRQ is enabled in the same critical section that publishes Ready.
- Startup turns the clock security system (CSS) off and acknowledges a pending failure. The default
  NMI handler acknowledges one that arrives later. Both record it, and a recorded failure rules out
  HSE: an HSE preset fails, and an inherited HSE tree is replaced by HSI (RM V2.5 §3.3.6, §3.4.3).
  An application NMI handler takes over this duty.
- CSS stays off after startup. Turning it on is outside the contract.
- A bootloader that jumps to the firmware without a reset must first turn CSS off and clear its
  pending event, because an NMI before CPU entry sets `mtvec` would use the bootloader's vector. A
  reset leaves CSS off (RM V2.5 §3.4.1).

### Driver admission

- A driver checks Ready before it changes hardware or claims a resource, even for untimed work such
  as a DMA reservation.
- It then checks its arguments and ownership, that the time base can serve any wait in the calling
  context, and the clock rates it needs. A failed claim is rolled back.
- These calls need no Ready and do not seal the tree: backup data access without a deadline, IWDG
  and WWDG feed, and reading or clearing the reset cause.

## Design tables

Terms used below:

- **CPU entry** is `cpus/main.zig:_system_init` calling `clocks.cpu_startup`. It runs first in
  firmware, so `clocks.init` finds the chip on HSI.
- **Direct entry** is `clocks.init` without a CPU entry before it, as in the host tests. Only then
  can it find another clock tree or a running counter.
- **The handoff** is `clocks.zig:interrupt_handoff`, which clears the inherited interrupt and CSS
  state. CPU entry runs it, or `clocks.init` on direct entry.

### Phases

| Phase | State | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| Startup | drivers refused, no HAL time | reset or jump into the firmware | `clocks.init` | foreground; CPU entry runs with interrupts masked |
| Switching | drivers refused, tree being set up, HAL counter stopped | `clocks.init` | tree set up and counter started, or an error | `clocks.init`, interrupts masked |
| Ready | tree fixed, HAL counter running unless `.none` | end of `clocks.init` | reset | foreground, drivers and the TIM2 ISR |
| Failed | drivers refused, no HAL time | an expired wait, a recorded HSE failure with an HSE preset, or a tree that cannot be decoded | reset | foreground |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Time base and preset | comptime declarations | startup, vector table, drivers | immutable |
| System clock selection: SW, main PLL, HSE mode, bus dividers | `cpu_startup`, `clocks.init` | rate decoder, USB clock helpers | written before Ready only, interrupts masked |
| USB divider where it does not feed the system PLL, PLL3 and PREDIV2, USBHS PHY reference | `enable_usbfs_clock`, `enable_usbd_clock`, `eth.init`, `enable_usbhs_clock` | the same drivers | foreground, after Ready |
| PFIC enables, pending bits, threshold, VTF | the handoff, then the owner of each line | CPU | the handoff runs before any interrupt can be taken |
| CSS enable and pending failure | the handoff; the NMI handler acknowledges | startup | the firmware's vector table is installed first |
| `hse_failed` | the handoff and the NMI handler | startup, rate decoder | atomic, never cleared |
| `phase`, `ever_claimed` | startup, driver claims | startup, drivers | critical section |
| Counter setup and tick rate | `time.start` | HAL time | written before Ready only |
| TIM2 rollover count | TIM2 ISR | HAL time | critical section; a pending rollover is added to the sample |
| `PolledClock.origin` | `PolledClock.init` | its holder | immutable |

### Events × phases

| Event | Startup | Switching | Ready | Failed |
| --- | --- | --- | --- | --- |
| Inherited interrupt | cleared by the handoff | cleared by the handoff on direct entry; lines stay disabled | n/a | lines stay disabled |
| CSS failure (NMI) | recorded and acknowledged | same; an HSE preset then fails | not expected: CSS is off | not expected: CSS is off |
| Oscillator, PLL or SWS acknowledgment | next step of the HSI switch | next step of the switch | n/a | n/a |
| A wait expires | panic, phase Failed | error, phase Failed | n/a | n/a |
| TIM2 update | an inherited one is discarded | an inherited one is discarded | the ISR extends the count | n/a |
| Driver claim | refused | refused | seals the tree | refused |

### Entry points × phases

| Call | Startup | Switching | Ready | Failed |
| --- | --- | --- | --- | --- |
| `clocks.cpu_startup` | handoff, stop the counter, switch to HSI | n/a | n/a | n/a |
| `clocks.init` | runs the transition, after the handoff on direct entry | `ClockUnavailable` | `ClockLocked` if a preset was applied or a driver has claimed; otherwise nothing | `ClockUnavailable` |
| `clocks.ensure_ready`, and the HAL `init` and `board.init` that use it | as `clocks.init` | `ClockUnavailable` | nothing; `board.init` goes on with the board's own setup | `ClockUnavailable`; the HAL `init` and `board.init` panic on any error |
| `clocks.try_get_freqs` | rates, or null if they cannot be decoded | null | rates | null |
| `enable_usbfs_clock`, `enable_usbd_clock` | `ClockUnavailable` | `ClockUnavailable` | enable, or `UnsupportedClock` | `ClockUnavailable` |
| `PolledClock.init` | `ClockUnavailable` | `ClockUnavailable` | attach, or `ClockUnavailable` with `.none` | `ClockUnavailable` |
| HAL time reads, `tick_deadline_after`, `delay_us_admitted`, `deadline_after_admitted` | panic | panic | run; panic with `.none` | panic |
| `sleep_us`, `sleep_ms`, `delay_us`, `deadline_in_us`, `deadline_in_ms`, `deadline_after` | panic | panic | run; panic with `.none`, and with `.tim2` while global interrupts or the TIM2 IRQ are masked | panic |
| Calls that need no Ready (Driver admission) | run | run | run | run |
| Every other driver call | the driver's unavailable error | same | admitted if its needs are met | same |

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Oscillator, PLL and source switch | HSI ready: DS V2.7 Table 4-13 tSU(HSI). PLL lock: Table 4-15 tLOCK maximum. HSE start: Table 4-11 gives only a typical tSU(HSE), so the HSE bound is a design margin (see Open questions). Each poll is bounded by a loop count computed for the fastest clock the CPU can be running at that step (the datasheet's maximum SYSCLK before the switch to HSI, HSI after it), so the bound is never shorter than the time it stands for | DS V2.7 Tables 4-11, 4-13, 4-15; RM V2.5 §3.3.2, §3.3.4, §3.4.1–§3.4.2 | Startup acknowledgments |
| TIM2 tick and rollover | The prescaler divides the timer input clock f (PCLK1, doubled when the APB1 divider is not 1) by max(1, floor(f / 1 MHz)), so the tick is 1 MHz when f is a whole number of MHz, faster (but below 2 MHz) for any other f above 1 MHz, and f itself for an adopted clock below 1 MHz. HAL time converts ticks with that exact rate (`hals/time.zig:start`, `tick_numerator`). The 16-bit counter rolls over every 2^16 ticks. Admission in `.tim2` mode checks that global interrupts and the TIM2 IRQ are enabled, not a duration: the caller of an `*_admitted` wait keeps any hold-off of TIM2 service within half a rollover period | RM V2.5 §3.3.1, §15.4.5, §15.4.12–§15.4.13 | Time and admission |
| SysTick rate and snapshot | HCLK. The two halves of the count are read coherently; the compare interrupt is off | RM V2.5 §9.5.5 | Time in SysTick mode |
| Delay quantization and range | Round up and add one tick for the start sample. Long sleeps are split | DRIVER_DESIGN.md §5 | HAL waits |
| Boot-time origin | Zero at Ready. Inherited counts are discarded | Startup contract | Monotonic boot time |

### Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| RM V2.5 §3.4.1–§3.4.2, §3.4.12 | Enable HSI before requesting it, wait for SWS before relaxing limits, and wait for PLL unlock before field writes | `standard direct startup falls back from unknown HSE, clears PFIC and locks after a DMA claim` checks the divider order and the final state. The fake registers acknowledge at once, so no test covers the HSI, SWS and PLL-unlock waits |
| RM V2.5 §9.5.2.9, §9.5.2.12–§9.5.2.16, §9.5.2.21–§9.5.2.24, §9.5.2.29–§9.5.2.32 | Both entries reset PFIC dispatch state before global interrupt service | the same test for direct entry, `CPU startup shares the handoff and leaves time stopped until Ready` for CPU entry |
| RM V2.5 §3.3.6, §3.4.3 | Service CSS NMI on the firmware vector, latch HSE failure and clear CSSF. Disable inherited CSS and use HSI or fail an HSE preset if failure was latched | `direct startup sees pending CSS and refuses an HSE preset`; the CPU startup test covers the NMI handler |
| RM V2.5 §3.4.1 | Keep inherited HSE mode only with a matching preset or no preset. Change HSEBYP only after switching to HSI and stopping HSE | `explicit null adopts the inherited crystal tree`, `explicit null adopts the inherited bypass tree without time`, `preset replaces inherited HSE mode`, `preset fails if inherited HSE never stops` (an expired wait) |
| RM V2.5 §3.4.2 | USB setup can only read system-affecting USBPRE. A conflict fails before writes | `USB divider conflict preserves an inherited HSE PLL` |
| RM V2.5 §9.5.5, §15.4.1, §15.4.5 | Freeze an inherited running counter, reconcile its pending wrap, then clear it and discard its count | the direct startup test starts from a running one-pulse TIM2 with an update pending and expects zero ticks at Ready |
| Startup contract | The calls that need no Ready work before it. Power, tamper and timed backup calls refuse before Ready and write no register | the direct startup test: backup data and reset cause work before Ready; power, tamper and timed backup calls refuse without a gate write |
| Startup contract | A successful driver claim locks the tree through reset. All timed APIs share one epoch | the direct startup test: `ClockLocked` after a claim and release; `overridden SysTick runs on the same clock as deadlines` for one shared epoch |
| Startup contract | Start selected time only on transition completion. Reject pre-Ready attachment and driver admission except the calls that need no Ready | the direct startup test: `PolledClock.init` and a DMA claim refuse before Ready; the bypass test covers `.none` |
| DRIVER_DESIGN.md §5 | Relative waits round up and cover start-sample uncertainty on the selected time base | `slow SysTick pads a sub-tick deadline for sample phase`, `TIM2 admitted recovery deadline and USB delays can sample under the mask` |
| Startup contract | The time base is resolved once, at comptime. `board.init` after startup or after `clocks.init` attaches to the running counter and writes neither RCC nor a time counter | `YD board default preserves a foreground application's TIM2`, `YD board reuses implicit or explicitly selected TIM2` |

The tests are in `hals/clock_handoff_tests.zig`. `build.zig` runs each one in its own process,
because the clock state lasts until reset.

### Driver needs and admission results

An operation without a more specific error returns `ClockUnavailable`. Only the time service can use
the HAL's counter, so constructing a TIM2 driver needs a time base that leaves TIM2 free. Paths in
this table are relative to `port/wch/ch32v/src/hals/`.

| Driver | Rate, deadline and ownership needs | Missing requirement or admission failure |
| --- | --- | --- |
| I²C (`i2c.zig:apply`, DMA transfer calls) | PCLK1 for bus setup. Timed bus and DMA waits need the HAL timeline. Reserve DMA before START. | `ClockUnavailable` for setup or unusable time, `Timeout` for an expired deadline, `DmaBusy` for contention. `apply` panics where `try_apply` returns the error. |
| SPI (`spi.zig:apply`, transfer calls) | Instance PCLK, plus time for timed polling and DMA completion. Claim both channels before enabling requests. | `ClockUnavailable`, transfer status errors, `Timeout` and `DmaBusy`. `apply` panics where `try_apply` returns the error. |
| USART (`usart.zig:apply`, blocking I/O) | Instance PCLK for baud. Check time for deadline-taking operations. | `ClockUnavailable` for setup and for a finite deadline without usable time. `apply`, `reader` and `writer` panic instead. |
| USBD and USB clock helpers (`usbd.zig:try_init`, `clocks.zig`) | Verify startup-owned USBPRE where it affects SYSCLK. USBD needs usable HAL time for reset and reconnect. Preserve CAN/shared-vector admission. | `UnsupportedClock` for incompatible USB clock configuration, `ClockUnavailable` for unavailable time, both before changing USB state. `init` panics where `try_init` returns the error. |
| SDIO (`sdio.zig:enable`, transfers) | HCLK and HAL deadlines. Validate pins, range and routing. Serialize DMA2 gate snapshot, enable, claim and rollback. Reserve DMA before programming the data path. | `UnsupportedClock` for time or rate, `PinsInUse`, `PinsRoutedToEthernet` or `DmaChannelInUse` for resource conflicts. |
| Ethernet (`eth.zig:init`) | HCLK, ready HSE with known rate, auxiliary PLL availability and HAL deadlines. Own descriptor DMA. | `UnsupportedClock` for time, HSE or rate, `ClockInUse` for PLL conflict. |
| DMA (`dma.zig:Channel`) | Controller gate and channel ownership. Raw claim, arm and poll require Ready and need no rate query or deadline. The timed caller supplies its deadline. | `ClockUnavailable` before Ready, `Busy` for a claimed channel, `DmaTransferFailed` for a transfer error. |
| ADC (`adc.zig:init`, reads and DMA scans) | PCLK2 and shared ADC divider. HAL deadlines for calibration/conversion. Reserve DMA before enabling requests. | `Timeout` for unavailable HAL time or undecodable bus rate, `ClockTooFast` for ADC rate above limit. |
| Timer (`timer.zig:init_frequency`, capture and burst) | Instance timer input clock for frequency-derived configuration. Timed capture and burst need HAL deadlines. Raw timer configuration requires Ready and needs no deadline. | `Busy` and `ChannelUnavailable` for invalid state, `ClockUnavailable` before Ready or for missing time or rate, `Overcapture` and `Timeout` for admitted operations. |
| Flash (`flash.zig:Region`) | Explicitly configured clock and operation-specific rate limits. Timed calls require usable HAL time. The image-wide R0WAIT assertion admits TIM2 for program and erase. The self-test image that opts out of the assertion selects `.systick`. | `ClockUnconfigured` for missing clock or usable time, `ClockTooFast` for rate limit, `Timeout` for expiry. |
| Watchdogs (`watchdog.zig`) | Both starts require Ready. IWDG also uses LSI and a HAL deadline. WWDG derives timing from PCLK1. Feed and reset-cause access need no Ready. | Both starts and `take_early_warning` return `ClockUnconfigured` before Ready. IWDG start also refuses a tree no preset configured. |
| RTC, backup and power (`rtc.zig`, `backup.zig`, `power.zig`) | RTC needs a valid backup-domain source and HAL deadlines. Untimed backup data read and write need no Ready. Tamper setup and acknowledgment, public backup-access setup and deadline-taking backup data calls require Ready. | `ClockUnconfigured` before Ready for the operations that require it, RTC `SourceLocked`, backup `TamperLatched` and timed `Timeout`. |
| CAN (`can.zig:init`, `admit_clock`) | PCLK1 for bit timing and HAL deadlines for mode changes. Check allocation, queues and filters before enabling clocks. | `ClockUnavailable` for time or an undecodable rate, `InvalidTiming` for unusable timing. |

## Prior art

- RP2xxx: `port/raspberrypi/rp2xxx/src/hal.zig:init_sequence` takes a clock config from a root
  initializer and runs the shared reset and clock sequence. CH32V keeps that shape and adds
  arbitration of the time counters, because it has no dedicated system timer.
- ESP: `port/espressif/esp/src/hal.zig:init_sequence` applies the clock config before it enables
  SYSTIMER. CH32V uses the same order. Its tick scale also depends on the bus clocks, so the counter
  starts only after the last clock change.
- Nordic: `port/nordic/nrf5x/src/hal.zig:init` picks the RTC for `hal.time` at comptime ([nRF
  BLE](nrf-ble.md)). CH32V fixes counter ownership at comptime in the same way.

## Shared patterns

- [Interrupt handling](interrupts.md) describes vector ownership and critical sections.
- [CH32V peripherals](ch32v-peripherals.md) specifies per-operation waits, DMA ownership,
  capture completion and USB/CAN sharing.

## Open questions

- V003 does not use this startup. Moving it needs the clock limits for each setting of
  `FLASH.ACTLR.LATENCY` (`chips/ch32v003.svd`) and the order for switching a running clock. The RM
  gives neither.
- Stop and Standby are not supported by the port yet: Stop resumes on HSI (RM V2.5 §2.3.3),
  which this design's fixed Ready tree cannot follow. A low-power design must define how the
  tree, the time-base scale and peripheral divisors are restored before Stop is admitted.
- HSE startup bound: DS V2.7 Table 4-11 gives only a typical tSU(HSE). The startup margin over
  it is a design choice until a crystal board's start time is measured.
