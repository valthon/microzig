# CH32V startup and time base

Covers: core/src/microzig.zig, port/wch/ch32v/build.zig, port/wch/ch32v/src/boards/, port/wch/ch32v/src/chips/, port/wch/ch32v/src/cpus/, port/wch/ch32v/src/hals/, examples/wch/ch32v/

## Purpose

Use a shared HAL startup sequence to establish clock rates, counter ownership and deadline
readiness before a driver touches hardware. Firmware can choose its clock preset and time base
at comptime. The inventory below records main's behavior. The standard and migration describe
the intended implementation.

## Code map

- `core/src/microzig.zig:microzig_main` selects the root initializer or the HAL initializer.
- `port/wch/ch32v/src/boards/` supplies clock presets and explicit board initialization.
- `port/wch/ch32v/src/hals/clocks.zig:init` applies an RCC preset. `get_freqs` decodes rates.
- `port/wch/ch32v/src/hals/time.zig:init` and `systick_deadline.zig` own boot time and deadline checks.

### Startup paths on main

Source references in this table and its key refer to main at the baseline for this design.
HAL and board paths are relative to `port/wch/ch32v/src/`, and example paths to
`examples/wch/ch32v/src/`.

Core enters the root `init` when present, otherwise HAL `init`. It never calls
`board.init` on its own (`core/src/microzig.zig:186–195`). Before either call, the CPU
installs vectors, enables global IRQ service and calls family `system_init`
(`cpus/main.zig:258–291,331–381`). The IRQ column lists the peripheral lines enabled
by the path, independent of vector declarations and the global mask.

- **CPU HSI** means the family's `system_init` requests HSI and disables inherited
  HSE/PLL without a separate SWS wait. V20x/V30x also normalize both APB dividers
  (`cpus/qingkev2-rv32ec.zig:61–105`, `cpus/qingkev3-rv32imac.zig:97–115`,
  `cpus/qingkev4-rv32imac.zig:159–179`, `cpus/qingkev4-rv32imacf.zig:199–250`).
  V003 also lowers `FLASH.ACTLR.LATENCY` before requesting HSI
  (`cpus/qingkev2-rv32ec.zig:61–78`). V003 retains its existing startup. The
  standardized ordering below applies to V20x/V30x.
- **Live** means SYSCLK from RCC SWS, chip HSI rate or the recorded/board HSE rate,
  and the PLL configuration if selected. HCLK, PCLK1, PCLK2 and ADCCLK follow the live
  dividers. An inherited external source with no declaration is decoded using the
  fallback HSE constant. **Preset** means the live decoder reports the preset's nominal
  target, HCLK and PCLK2 at SYSCLK, PCLK1 at its programmed division, and ADCCLK
  from the current divider. The HSI PLL and HSE PLL board presets below divide PCLK1
  by two (`hals/clocks.zig:159–169,192–218,250–282,309–404`). A direct-HSE
  `clocks.init` leaves bus dividers in place (`hals/clocks.zig:252–260`).
- **TIM2 + delay** means `time.init` samples live rates, starts TIM2 and enables
  its update IRQ. It initializes an IRQ-free SysTick as a delay counter on the first
  call. On repeated calls it may skip work when the TIM2 input rate matches, and it
  scales ticks between a clock switch and re-init using the old rate
  (`hals/time.zig:41–62,85–124`). **Polled** means `PolledClock.init` starts
  IRQ-free SysTick and derives its scale from HCLK. Global HAL boot time still reads
  TIM2 on main (`hals/time.zig:64–83,161–181`).

| Path on main | RCC owner, rate readback | Time base and IRQ enables | Bootloader-left HSE/PLL | Standard profile and compatibility |
| --- | --- | --- | --- | --- |
| Implicit CH32V003 HAL, bare chip | CPU HSI. Shared `get_freqs` references APB fields absent from the V003 register layout (`hals/ch32v003.zig:6–13`, `hals/clocks.zig:378–396`, `chips/ch32v003.svd:253–305`). | None | CPU HSI | Unchanged legacy startup and rate API. |
| CH32V003F4P6-R0-1v1 board | Same as bare chip. Board declares a preset with no initializer (`boards/CH32V003F4P6-R0-1v1.zig:7–15`). | None | CPU HSI | Unchanged, `none`. The declaration alone does not apply a preset. |
| Implicit CH32V103 HAL, bare chip or board | CPU then HAL HSI PLL, preset readback (`hals/ch32v103.zig:12–19`). | None | CPU HSI then preset | Unchanged, HSI PLL with `none`. |
| Implicit CH32V20x HAL, bare chip or board | CPU HSI, live readback (`hals/ch32v20x.zig:22–33`). | TIM2 + delay, TIM2 IRQ with HAL vector | CPU HSI on reset entry. If reached directly with inherited RCC, time uses live decode and inherits timer mode. | Keep `tim2`. Validate adopted rates, use HSI fallback for unknown inputs, initialize counter modes. |
| Implicit CH32V30x HAL, bare chip or board other than YD | CPU HSI, live readback (`hals/ch32v30x.zig:15–27`). | TIM2 + delay, TIM2 IRQ with HAL vector | Same CPU HSI or direct adoption as V20x, with connectivity decode where selected | Same startup `tim2` rules as V20x. |
| YD through implicit CH32V30x HAL | CPU HSI, live. Board has its own initializer but core selects HAL (`core/src/microzig.zig:186–195`, `hals/ch32v30x.zig:19–27`, `boards/YD_CH32V307VCT6.zig:20–29`). | TIM2 + delay, TIM2 IRQ with HAL vector | Same as implicit CH32V30x | Keep implicit `tim2` and its vector. In the mixed path below, board init attaches to this clock. |
| Explicit CH32V103-R1-1v1 init | Board reapplies HSI PLL, preset readback (`boards/CH32V103-R1-1v1.zig:8–20`). | Attempts TIM2 + delay. The shared routine references missing SysTick registers before TIM2 enable, and HAL has no default TIM2 handler (`hals/time.zig:41–62,89–124`, `chips/ch32v103.svd:11255–11273`, `hals/ch32v103.zig:1–19`). | CPU HSI then preset. With direct inherited entry, old PLL setup is not safely retired. | Keep the clock preset. Use `none` until a supported V103 counter implementation and vector can deliver the intended TIM2 time. |
| Explicit CH32Vx03C-R0-1v0 init | Board HSI PLL, preset (`boards/CH32Vx03C-R0-1v0.zig:8–20`). | TIM2 + delay, TIM2 IRQ | CPU HSI then preset, or unsafe active-PLL rewrite on direct inherited entry | Keep preset with safe startup. Time base by entry: `tim2` when `board.init` runs after implicit startup, `systick` from a root `init`. |
| Explicit LANA TNY init | Board HSI PLL, preset, then USBD gate/configuration (`boards/LANA_TNY.zig:17–30`, `hals/clocks.zig:426–435`). | TIM2 + delay, TIM2 IRQ | CPU HSI then preset, or unsafe active-PLL rewrite on direct inherited entry | Keep preset and USB setup with safe startup. Time base by entry, as for CH32Vx03C. |
| Explicit Suzuduino Uno V1b init | Board HSI PLL, preset, then USBFS setup (`boards/Suzuduino_Uno_V1b.zig:14–20,38–43`, `hals/clocks.zig:410–421`). | TIM2 + delay, TIM2 IRQ | CPU HSI then preset, or unsafe active-PLL rewrite on direct inherited entry | Keep preset and USB setup with safe startup. Time base by entry, as for CH32Vx03C. |
| Explicit nanoCH32V305 init | Board HSI PLL, preset (`boards/nanoCH32V305.zig:9–15,26–30`). | TIM2 + delay, TIM2 IRQ | CPU HSI then preset, or unsafe active-PLL rewrite on direct inherited entry | Keep preset with safe startup. Time base by entry: `tim2` when `board.init` runs after implicit startup, `systick` from a root `init`. |
| Explicit nanoCH32V203 init | Board HSE PLL, preset, then USBFS setup (`boards/nanoCH32V203.zig:14–28`). | TIM2 + delay, TIM2 IRQ | CPU HSI then HSE PLL. Direct inherited entry can retain an old active PLL or divider state (`hals/clocks.zig:250–282`). | Keep preset and USB setup with safe startup. Time base by entry, as for CH32Vx03C. |
| Explicit CH32V307V-R1-1v0 init | Board HSE PLL, preset, USBHS gate/reference setup (`boards/CH32V307V-R1-1v0.zig:13–20,29–37`, `hals/clocks.zig:496–518`). | TIM2 + delay, TIM2 IRQ | CPU HSI then HSE PLL, or unsafe rewrite on direct inherited entry | Keep preset and USB setup with safe startup. Time base by entry, as for CH32Vx03C. |
| Explicit YD board init | Board HSE PLL, preset, then LED setup (`boards/YD_CH32V307VCT6.zig:4–9,20–29`). | Polled, no IRQ line enabled. Implicit HAL TIM2 can still be running if the caller did not override it. | CPU HSI then HSE PLL, or unsafe rewrite on direct inherited entry | When used alone, default to `systick`. In mixed firmware, default to `tim2` and attach the returned handle to the running timeline. Keep LED setup. |
| Custom root `init` | Root alone after CPU setup. Getters read live RCC (`core/src/microzig.zig:186–195`, `hals/clocks.zig:333–404`). | Root decides which counters/IRQs to start. Skipping HAL init alone does not remove HAL default vectors (`cpus/main.zig:345–381`). | CPU HSI. Direct entry depends on the root's RCC handling. | Unchanged override precedence. Use the common sequence with an explicit profile for startup. |
| Root or foreground `clocks.init` only | Caller sets preset, live readback (`hals/clocks.zig:159–169,333–404`). | Starts no counter or IRQ | CPU HSI then preset. A direct HSI preset writes SW and waits indefinitely for SWS without first enabling HSI. It can hang if the bootloader left HSI off. PLL presets can rewrite an active tree (`hals/clocks.zig:173–244,250–282`). | Enable HSI and confirm HSIRDY before writing SW. Finish startup by starting the selected counter. Use `none` to retain RCC-only behavior. Reject late writes. |
| Root or foreground `clocks.init` + `PolledClock.init` with no previous HAL time | Caller sets preset, polled clock reads live HCLK (`hals/clocks.zig:159–169`, `hals/time.zig:64–83`). | Polled, no IRQ enabled, TIM2 free | Same as clock-only path before the polled counter starts | The foreground SysTick profile starts SysTick in `clocks.init` and leaves TIM2 free. `PolledClock.init` attaches after Ready. |
| Ethernet echo root | YD init, preset. The shared echo application's root `init` calls the platform adapter, which masks IRQs and calls `board.init` (`net/ethernet_echo.zig:11–14,38`, `../../../shared/ethernet_echo.zig:36–38`). | Polled, globally masks IRQs | CPU HSI then YD HSE PLL | Unchanged foreground behavior through YD `systick`. |
| SD card root | YD init, preset (`sd_card.zig:73–77`). | Polled, globally masks IRQs | CPU HSI then YD HSE PLL | Unchanged foreground behavior through YD `systick`. |
| SD Ethernet root | Alias of Ethernet echo init, same preset. The SD read-back host takes the polled clock that init returned (`sd_ethernet.zig:7–9,23–29`, `net/ethernet_echo.zig:11–14`). | Polled, globally masks IRQs | CPU HSI then YD HSE PLL | Unchanged foreground behavior through YD `systick`. |
| USB console helper | Called by Ethernet/SD main. Enables USBHS reference and device, live system clocks still from YD (`../build.zig:90–108`, `net/ethernet_echo.zig:15–17`, `../../../shared/ethernet_echo.zig:52`, `sd_card.zig:79–84`, `net/usb_console.zig:27–33`). | Uses caller's polling clock and mask (`net/usb_console.zig:48–51`). | Inherits YD path | Unchanged helper after time and clocks are ready. |
| SysTick blinky | Implicit family startup, then main takes SysTick. CPU HSI remains the live system source (`blinky_systick.zig:15–24,34–73`, `../build.zig:52–68,110–113`). | SysTick compare IRQ, plus TIM2 IRQ on V20x/V30x | CPU HSI | On V20x/V30x, set `timebase = .none` at comptime and retain application SysTick. The V003 instance is unchanged and uses no HAL option (`hals/ch32v003.zig:1–13`, `core/src/microzig.zig:106–112`). |
| nanoCH32V203 WFE blinky | Implicit HAL, then board preset and application SysTick (`blinky_wfe.zig:18–23,30–55`, `../build.zig:69–70`). | TIM2 IRQ plus SysTick compare IRQ | CPU HSI then nano HSE PLL | Apply the board preset with `timebase = .none`. Keep application SysTick IRQ and remove unused TIM2. |
| LANA TNY DMA benchmark | Implicit HAL, then LANA TNY preset via `board.init` (`../build.zig:75–79`, `dma.zig:40–46`). | TIM2 + delay, TIM2 IRQ. Measures DMA and CPU copies by reading SysTick directly (`dma.zig:25–38,54–80`). | CPU HSI then LANA preset | Apply the LANA preset at startup with `timebase = .systick`. Measure both copies with `hal.time.get_ticks()`. |
| Ordinary examples calling `board.init` in main | Implicit HAL followed by the relevant board row. Pin and peripheral setup follows (`board_blinky.zig:25`, `i2c_accel.zig:36`, `i2c_bus_scan.zig:23`, `i2c_eeprom.zig:31`, `i2c_eeprom_dma.zig:33`, `i2c_position_sensor.zig:26`, `sharp_niceview.zig:58`, `spi_flash_w25q.zig:71`, `spi_loopback.zig:39`, `uart_echo.zig:18`, `uart_log.zig:21`, `usb_cdc.zig:48`, `ws2812.zig:17`). | Board row for startup. Driver IRQs, if any, are subsequent peripheral setup. | CPU HSI then board preset | Move the board preset into implicit startup or a root override so it is applied before Ready. Run remaining board setup after Ready without changing the preset. |
| Software-delay blinky | Implicit family path, main only applies pins and spins using a CPU-frequency constant (`blinky.zig:24–54`, `../build.zig:52–68,110–116`). | Family default, spin loop for application delay | Family default | Unchanged startup and software delay. A board-targeted V20x/V30x image of it (`ch32v307v_r1_1v0_blinky`, `../build.zig`) sets `clock_preset = null` so it keeps running on HSI, which its delay constant assumes. |
| Optional V003 `rcc_init_hsi_pll` | Caller uses family-specific trim, flash latency and HSI PLL setup (`hals/ch32v003.zig:18–34`). No usable shared getter as above. | No counter or IRQ enabled by the helper | CPU HSI on normal entry. Direct caller can rewrite an already-active tree. | Unchanged legacy helper. |

The board export list on main excludes the CH32Vx03C board file and the later QT Py board
(`port/wch/ch32v/build.zig:267–286`). On the integrated base, the QT Py's HSI preset is applied at
startup. Its time base follows the entry: `tim2` for images that call `board.init` from
`main`, `systick` for a root `init` such as `selftest_console.zig`.

The legacy active-PLL and divider hazards follow from the write sequences cited above
and the RCC programming constraints in RM V2.5 §3.3.4 and §3.4.1–§3.4.2.

## Invariants

- Select a single HAL time base at comptime using `timebase: enum { tim2, systick, none }`.
  The application override in `microzig_options.hal.timebase` takes precedence over the
  board default for the declared startup entry, then the family default. The V20x/V30x
  family default depends only on the entry: `.tim2` when core calls `hal.init` (main's
  implicit path), `.systick` when the firmware root declares its own `init` (main's
  foreground pattern, which left TIM2 free). Boards follow the family default unless their
  board file declares otherwise; no in-tree board does, so the YD rule below is the family
  rule. Keep
  `use_tim2_timebase` as an application compatibility alias. An explicitly supplied
  `true` means `.tim2` and `false` means `.systick`. If both application options are
  supplied, compile only when they agree. Omission of either option is distinct from
  setting it. A legacy alias override can replace a board default without conflict.
  `.tim2` reserves TIM2 and its update IRQ, `.systick` uses IRQ-free SysTick, and
  `.none` claims neither device. The same resolved enum drives vectors, interrupt enables,
  counter ownership and readiness. The V20x/V30x builds of SysTick blinky and nano WFE
  select `.none` even on boards that normally default to TIM2.
- V20x/V30x CPU entry and direct startup both use the same interrupt handoff under the
  global interrupt mask. Clear all implemented maskable PFIC enables and pending bits
  with writes to `IRER` and `IPRR`. Reset `ITHRESDR.THRESHOLD` to its reset value
  and disable every VTF address entry. CPU entry installs the firmware vector table
  before `system_init`, and direct startup runs with that table already installed.
  RM V2.5
  §9.5.2.9, §9.5.2.12–§9.5.2.16, §9.5.2.21–§9.5.2.24 and §9.5.2.29–§9.5.2.32.
  CPU entry completes the handoff before enabling global service. Direct startup
  completes it before restoring global service. In both paths the selected time
  profile and drivers are the sole owners of subsequent vector and line enables.
  Reconcile and clear each source and its PFIC pending bit before enabling its line.
  Publish Ready and enable the selected time IRQ in the same critical section.
- Before CPU entry installs `mtvec`, NMI dispatch would use whatever vector the previous
  code left. A reset leaves CSS off (`CSSON` resets to 0, RM V2.5 §3.4.1), so a cold start
  has no CSS NMI in that window. A bootloader that jumps to the firmware without a reset
  must disable CSS and clear its pending event before the jump; that is the port's
  precondition for warm entry.
- After `mtvec` is installed, the HAL default NMI handler is active during both startup entries. On CSS NMI it
  records HSE failure, clears CSSF with CSSC, and returns. An application NMI override
  takes over this duty. Startup disables CSS and clears pending CSS at handoff, recording
  any CSSF already set before acknowledging it. The boot-lifetime failure latch is
  visible to startup even when NMI preempts the masked foreground. After CSS cleanup,
  re-read SWS and consult the latch. A recorded failure rules out inherited HSE and
  HSE-derived PLL adoption. Use the safe HSI fallback, or fail a preset that requires
  HSE. The port leaves CSS disabled. Enabling it after Ready, including any resulting
  automatic source change, is outside the startup contract. RM V2.5 §3.3.6 and §3.4.3.
- YD defaults to SysTick for a foreground root override that starts through `board.init`,
  and to TIM2 when core calls `hal.init`. Use the declared root override to select
  the foreground default at vector generation. In mixed firmware the implicit selection
  governs. The later `board.init` sets up the LEDs and returns a `PolledClock` view of
  the running timeline with a local origin. It neither reprograms the clock tree nor
  resets, replaces or claims a counter. The board's `clock_preset` is applied by the initial startup in every case, so the later board call sees the board rates.
  The existing YD foreground opt-in in `hals/clock_handoff_tests.zig:209–215` maps to
  `use_tim2_timebase = true`: board startup selects the TIM2 vector and the shared
  clock transition starts TIM2 and enables its IRQ. The board returns a view of TIM2. Those waits require IRQ service.
- Clock presets are declared at comptime, in one place: a board file may declare
  `pub const clock_preset: hal.clocks.Preset`, and the application may override it with
  `microzig_options.hal.clock_preset` (an explicit `null` means adopt or fall back to HSI,
  no preset). Both startup entries apply the resolved preset during the transition, so
  `board.init` no longer programs RCC: it performs the board's remaining setup on the
  established tree. A board declares a per-entry time-base default only if it departs from
  the family default, as `pub const timebase_default: struct { implicit: Timebase, root: Timebase }`.
  Examples that ran on HSI because they never called `board.init` keep doing so by
  setting `clock_preset = null`; the migration lists them. `clocks.init` takes no
  argument: it applies the resolved preset, so an image has exactly one preset. A root
  `init` that needs a different preset declares it in `microzig_options.hal.clock_preset`.
- Startup validates and adopts the inherited tree, falls back to safe HSI for an
  unknown or invalid inherited tree, or applies the declared preset. The common
  transition starts the selected counter at its end and then publishes Ready.
  This is the only counter start site. Default `hal.init` runs the transition for
  implicit startup. Direct `clocks.init` runs it for application or board startup.
  A `none` profile reaches Ready with valid rates and no HAL counter. A second
  call before any driver claim is a no-op. Any call to `clocks.init` after a driver
  claim or applied configuration returns `error.ClockLocked` before any change, even
  after deinit.
  Application writes to the system RCC tree after startup are outside the contract.
  Peripheral gates, local dividers and the backup domain remain with their owners.
- `PolledClock.init` attaches to the selected running counter only. It returns
  `error.ClockUnavailable` before Ready or with `none`. The handle records a local
  origin on HAL time. It does not start or reset hardware.
- Decode live RCC rates from the acknowledged source, readiness and variant dividers.
  Record external oscillator provenance and whether a preset was explicitly applied.
  Flash, timed RTC access and IWDG need that explicit configuration. For inherited HSE,
  require the declared rate and an explicit divider when the lot-dependent USBPRE
  encoding is active. On variants where USBPRE can affect the system PLL input, startup
  is its sole writer. The preset declares the value, and adoption preserves and verifies
  the inherited value. `enable_usbfs_clock` and `enable_usbd_clock` validate that value
  for the requested USB clock and return `error.UnsupportedClock` before any write or
  gate enable if it conflicts. On other variants the helpers program the independent
  USB divider before enabling the gate as before. ADCPRE remains live.
  RM V2.5 §3.4.2, RCC_CFGR0 USBPRE and PLL source fields.
- V20x/V30x CPU `system_init` and the startup coordinator share one safe switch-to-HSI
  routine. Enable HSI and wait for HSIRDY, write SW, then wait for SWS. Only after that
  acknowledgment set safe bus dividers and retire inherited PLLs. Wait until each
  affected PLL ready bit deasserts, then disable unused HSE and complete source cleanup.
  Replace the CPU's combined SW/divider write and immediate oscillator shutdown with
  this routine. Defer target PLL source, multiplier, predivider and system-affecting
  USBPRE writes to the preset coordinator with the relevant PLLs stopped. Do not clear
  the connectivity prescaler register wholesale at CPU entry. Before selecting the
  final source, wait for its ready or lock indication and install any bus division
  needed at the faster rate. Keep startup polling bounded independently of HAL time
  and preserve reset causes and the backup domain.
  RM V2.5 §3.3.2, §3.3.4, §3.4.1–§3.4.2 and §3.4.12.
- An HSE preset declares crystal or bypass mode explicitly. Existing presets select
  crystal. Adoption can retain the inherited mode if there is no preset or its
  declared mode matches. When replacing a different mode, first switch to acknowledged
  HSI and retire any PLL using HSE. Clear HSEON and wait for HSERDY to deassert before
  writing HSEBYP. Then enable HSE and wait for HSERDY before selecting it or its PLL.
  Main likewise clears inherited HSEBYP after disabling HSE on reset entry
  (`cpus/qingkev4-rv32imac.zig:162–179`, `cpus/qingkev4-rv32imacf.zig:202–219`).
  RM V2.5 §3.4.1.
- If startup takes over a running selected counter, freeze it under the interrupt mask
  before sampling and before the first RCC switch, including the CPU HSI switch. Reconcile any pending TIM2 update against the stopped count before clearing
  the latch and pending interrupt, then discard the inherited count: no HAL epoch can
  survive into startup (CPU entry zeroes `.bss` before `mtvec`, and no HAL counter is
  started before the transition ends), so boot time starts at zero at Ready. Start the
  counter at the final rate at the end of the transition. The CPU HSI helper leaves
  it stopped. RM V2.5 §9.5.2, §9.5.5 and §15.4.1, §15.4.5.
- Every HAL deadline, including CAN `recover`, `sleep`, `wake`, `deinit`, USART
  `reader`, `writer` and deadline-taking blocking reads/writes, and backup `read_before`
  and `write_before`, is an absolute timestamp on `hal.time.get_time_since_boot`.
  SDIO and Ethernet form and compare their deadlines from HAL boot time as well.
  `delay_us`, `sleep_us` and `sleep_ms` also wait on the selected counter. Round up
  the requested duration to counter ticks and include the start-sample quantization
  so the wait lasts at least the requested time. Split large waits before arithmetic
  would overflow. A zero duration returns immediately. Apply the same context checks
  as for deadlines. Void wait wrappers
  diagnose unavailable time immediately. USBD admits its waits before writing hardware,
  and USBD and the self-tests keep their existing delay calls. `PolledClock`
  reports elapsed time from its local origin using that timeline. For measurements finer
  than a microsecond, `hal.time.get_ticks()` returns the selected counter's raw tick count
  since Ready as a `u64` on the same epoch, and `hal.time.tick_hz()` its rate in Hz as a `u32`
  (`.systick`: HCLK, since SysTick runs with `STCLK` = 1 as on main,
  `hals/systick_deadline.zig:start_segment`; `.tim2`: the timer input clock divided by
  the prescaler below). Convert with that rate in Hz, never a truncated per-µs integer. It is unavailable with `.none`. Its relative readings
  are for elapsed-time computations. Use the HAL deadline constructors for absolute
  deadlines. Migrate callers that use the old raw SysTick helpers by rebuilding deadlines
  from their original durations on HAL time. A saved untagged raw timestamp cannot be
  converted reliably. Retire the raw deadline constructors and update producers and
  consumers together.
- Driver admission requires Ready, including untimed DMA reservations and timer
  setup. The gate-only exemptions are backup data read and write without a deadline,
  IWDG and WWDG feed, and reset-cause read and clear. They require only their existing
  gate or access prerequisites and do not seal the startup clock tree. Watchdog
  start, public backup-access setup, tamper setup and acknowledgment,
  `take_early_warning`, and deadline-taking backup calls return `ClockUnconfigured`
  before Ready. All admitted calls check Ready before changing hardware or claiming
  resources. Once Ready, validate arguments and ownership, verify the selected
  time base can serve any wait in its calling context, then obtain required rates through the
  fallible decoder. Form the deadline and reserve resources before issuing the hardware
  action. Roll back failed claims. Recheck deadlines at release where required. TIM2
  timed operations require IRQ service before a wrap can be lost. Bounded critical
  sections may sample the selected counter, including a pending TIM2 wrap, for the final
  check. If the operation can prevent TIM2 service long enough to lose a wrap, it
  requires SysTick mode or fails timed admission with its listed unavailable error.

## Design tables

### Phases

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| Startup | Both entries sanitize inherited PFIC and CSS state. CPU entry freezes a running selected counter before normalizing to HSI. Direct entry can still receive the inherited RCC tree. Driver admission closed | CPU or direct startup entry | Begin common startup transition | CPU and startup foreground |
| Switching | Driver admission closed. Freeze an inherited running selected counter before sampling. Validate or configure the tree | Default HAL or application clock entry | Start the selected counter and publish Ready, or enter Failed | Startup foreground with interrupts masked |
| Ready | Final tree and selected time running, or clock-only with `none` | Common transition finishes | Reset | Foreground and selected TIM2 ISR |
| Failed | Switch failed and admission closed | Startup wait exhausted | Reset | Foreground |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Time selection and preset | Comptime board/application declaration | Startup, vector generation and drivers | Immutable |
| System RCC and oscillator provenance, including USBPRE where it affects SYSCLK | CPU HSI helper and startup coordinator | Rate decoder and admission, USB helpers | CPU and coordinator share the ordered HSI routine. Only startup writes system-affecting USBPRE |
| PFIC enables, pending bits, priority threshold and VTF state | Shared interrupt handoff, then selected time profile and driver owners | CPU hardware | Both entries run the handoff with global interrupts masked before dispatch is permitted |
| RCC CSS enable and pending event | Startup disables CSS. NMI handler and startup acknowledge CSSF | RCC, NMI handler and startup | Firmware NMI vector is active across both entries. CSSC clears the pending event |
| HSE failure latch | NMI handler and startup before acknowledging CSSF | Startup | Monotonic atomic latch, initialized before the firmware NMI vector is installed |
| HSE mode | Preset coordinator when replacing inherited mode | Startup and rate decoder | Acknowledged HSI and retired HSE-dependent PLLs. Write HSEBYP only after HSEON and HSERDY are clear |
| Startup phase and ever-claimed latch | Startup and driver admission | Clock setup and drivers | Critical section across claim and startup checks. Release never clears the latch |
| Counter configuration, scale and accumulated epoch | Startup, with wrap extension from TIM2 ISR | HAL time and PolledClock | Critical section. Freeze before sampling at the startup switch |
| Counter and event latch | Selected timer hardware, startup and TIM2 ISR | HAL time | Reconcile pending TIM2 update with the sampled count. Read SysTick coherently |
| Local PolledClock origin | Foreground view creation | View holder | Immutable after creation |

### Events × phases

| Event | Startup | Switching | Ready | Failed | Cleared |
| --- | --- | --- | --- | --- | --- |
| Inherited peripheral IRQ | Both entries clear PFIC enables and pending bits, reset threshold, disable VTF | Keep lines disabled while reconciling the selected counter | Owner enables only after reconciling stale status and pending state | Keep lines disabled | Handoff clears inherited PFIC state. Owner clears peripheral and PFIC pending state before enabling |
| Inherited CSS event or fallback | Default NMI records failure and acknowledges the event. Startup disables CSS and records and clears any remaining CSSF | Consult the latch and SWS. Fall back to HSI or fail an HSE preset if a failure was recorded | CSS stays disabled | CSS stays disabled | CSSC in the handler or handoff |
| Oscillator ready, PLL ready/unlock, SWS | Run shared HSI sequence at CPU entry, or validate inherited state on direct entry | Advance only on expected acknowledgment | Check active source for admission | Keep admission closed | Hardware updates status |
| TIM2 update | Inherited pending state | Freeze count, reconcile the pending wrap, then clear and discard the inherited count | ISR extends epoch. Read includes pending wrap | Mask the owned line | ISR, or startup after reconciling a frozen count |
| SysTick count or inherited compare | Inherited pending state | Freeze and sample before clearing stale compare state | Coherent reads of the selected counter | No timed admission | Startup clears owned stale compare state |
| Startup transition completes | Admission closed | Reconcile and start selected counter, publish Ready, then enable its IRQ if needed | No second start | Admission closed | Reset only |
| Driver claim succeeds | Admission closed | Admission closed | Set clock lock latch | Admission closed | Reset only |
| HSE mode differs from preset | Inherited mode is recorded | On HSI, stop HSE, wait for HSERDY to clear, set HSEBYP and restart HSE | Fixed mode | Keep admission closed | Hardware updates readiness |
| Startup poll limit expires | Fail if initializing clock | Enter Failed | n/a | n/a | Reset |

### Entry points × phases

| Call | Startup | Switching | Ready | Failed |
| --- | --- | --- | --- | --- |
| CPU `system_init` | Run shared interrupt and CSS handoff, freeze selected counter and run the shared HSI routine without starting HAL time | Not an entry point here | Not an entry point here | Fail startup |
| USBFS and USBD clock helpers | `ClockUnavailable` | `ClockUnavailable` | Verify startup-owned USBPRE or set the independent divider. Return `UnsupportedClock` on conflict | `ClockUnavailable` |
| HAL init, board init, root startup sequence | Run common transition. Direct entry first runs the shared interrupt and CSS handoff under the global mask | Reject reentry | Reuse established clock: `board.init` does not call `clocks.init` once Ready, so a driver claimed before it cannot make it fail. Run remaining board setup that leaves the system tree and time base intact | Fail startup |
| `clocks.init` | Run transition with the resolved comptime preset. Direct entry first runs the shared interrupt and CSS handoff under the global mask | Active coordinator only | `ClockLocked` after a claim or applied configuration. Before any claim, a no-op | Fail startup |
| `try_get_freqs` and rate wrappers | Decode if possible | Unavailable to callers | Decode live rates | Fallible query unavailable |
| HAL time, relative waits and deadline creation | Unavailable | Unavailable | Run with usable time, otherwise report unavailability | Unavailable |
| `PolledClock.init` | `ClockUnavailable` | `ClockUnavailable` | Attach to selected running counter, or `ClockUnavailable` with `none` | `ClockUnavailable` |
| Gate-only exempt accessors | Run with required gate or register access | Run with required gate or register access | Run | Run with required gate or register access |
| Driver admission including untimed DMA and timer setup | Driver's unavailable error | Driver's unavailable error | Check requirements then admit against the fixed tree | Driver's unavailable error |
| Driver stop and deinit | No owned instance | No owned instance | Run under peripheral guard. Keep tree sealed | Allow cleanup independent of failed resources |

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Oscillator, PLL and source switch | HSI ready: DS V2.7 Table 4-13 tSU(HSI). PLL lock: Table 4-15 tLOCK maximum. HSE start: Table 4-11 gives only a typical tSU(HSE), so the HSE bound is a design margin (open question until measured on a crystal board). Each poll is bounded by a loop count computed for the fastest clock the CPU can be running at that step (the datasheet's maximum SYSCLK on direct entry, HSI after the switch), so the bound is never shorter than the time it stands for | DS V2.7 Tables 4-11, 4-13, 4-15; RM V2.5 §3.3.2, §3.3.4, §3.4.1–§3.4.2 | Startup acknowledgments |
| TIM2 tick and rollover | The prescaler divides the timer input clock f (PCLK1, doubled when the APB1 divider is not 1) by max(1, floor(f / 1 MHz)), so the tick is 1 MHz when f is a whole number of MHz and slightly faster otherwise. HAL time converts ticks with that exact rate, keeping main's scale correction (`hals/time.zig:init`, `tick_numerator`). The 16-bit counter rolls over every 2^16 ticks. An operation that can hold off TIM2 service for more than half a rollover period is not admitted in `.tim2` mode | RM V2.5 §3.3.1, §15.4.5, §15.4.12–§15.4.13 | Time and admission |
| SysTick rate and snapshot | HCLK-based scale. Use coherent split reads and disable compare IRQ | RM V2.5 §9.5.5 | Time in SysTick mode |
| Delay quantization and range | Round up and pad for the start-sample quantum. Split long sleeps and preserve the no-deadline sentinel | DRIVER_DESIGN.md §5 | HAL waits |
| Boot-time origin | Zero at Ready. Inherited counts are discarded | Startup contract | Monotonic boot time |

### Spec rules

| Clause | Rule | Host verification to add |
| --- | --- | --- |
| RM V2.5 §3.4.1–§3.4.2, §3.4.12 | Enable HSI before requesting it, wait for SWS before relaxing limits, and wait for PLL unlock before field writes | Inherited HSE with HSI off, early divider writes, PLL still locked |
| RM V2.5 §9.5.2.9, §9.5.2.12–§9.5.2.16, §9.5.2.21–§9.5.2.24, §9.5.2.29–§9.5.2.32 | Both entries reset PFIC dispatch state before global interrupt service | CPU and direct entry with inherited enables, pending bits, nondefault threshold and VTF routing |
| RM V2.5 §3.3.6, §3.4.3 | Service CSS NMI on the firmware vector, latch HSE failure and clear CSSF. Disable inherited CSS and use HSI or fail an HSE preset if failure was latched | CSS event before the handoff acknowledgment on both entries, plus pending CSSF without handler dispatch |
| RM V2.5 §3.4.1 | Keep inherited HSE mode only with a matching preset or no preset. Change HSEBYP only after switching to HSI and stopping HSE | Adopt crystal or bypass, replace each mode with the other, and reject an HSE that never stops |
| RM V2.5 §3.4.2 | USB setup can only read system-affecting USBPRE. A conflict fails before writes | Inherited HSE PLL using USBPRE, conflicting USB setup and independent USB divider |
| RM V2.5 §9.5.5, §15.4.1, §15.4.5 | Freeze an inherited running counter, reconcile its pending wrap, then clear it and discard its count | Wrap at the freeze boundary and inherited timer mode |
| Startup contract | Gate-only accessors work before Ready. Checked watchdog, power and backup entries reject before MMIO side effects | Pre-Ready untimed backup and reset-cause access, failed start and failed tamper setup |
| Startup contract | A successful driver claim locks the tree through reset. All timed APIs share one epoch | Reconfigure after claim and deinit, compare CAN and HAL expiration in both modes |
| Startup contract | Start selected time only on transition completion. Reject pre-Ready attachment and driver admission subject to the gate-only exceptions. | Foreground clocks.init followed by attach, clock-only profile and pre-Ready DMA/timer setup |
| DRIVER_DESIGN.md §5 | Relative waits round up and cover start-sample uncertainty on the selected time base | Sub-tick request, worst sample phase and TIM2 context without rollover service |
| Startup contract | Default resolves once. A mixed YD board call attaches without writes to RCC or time counters | Implicit HAL, foreground default, foreground TIM2 opt-in, mixed path, enum none and conflicting alias |

### Driver needs and admission results

The listed results are the target contract. Retain existing error names where available.
`ClockUnavailable` is the common addition for operations with no suitable existing error.
Void setup APIs need a checked entry or checked return type, with any retained compatibility
wrapper diagnosing the failure immediately. Source references here are to the integrated HAL.
No driver other than the time service can take the HAL's counters. TIM2 driver construction
requires a profile that leaves TIM2 free.

| Driver | Rate, deadline and ownership needs | Missing requirement or admission failure |
| --- | --- | --- |
| I²C (`i2c.zig:apply`, DMA transfer calls) | PCLK1 for bus setup. Timed bus and DMA waits need the HAL timeline. Reserve DMA before START. | Add `ClockUnavailable` for setup or unusable time. Keep `Timeout` for an expired deadline and `DmaBusy` for contention. |
| SPI (`spi.zig:apply`, transfer calls) | Instance PCLK, plus time for timed polling and DMA completion. Claim both channels before enabling requests. | Add `ClockUnavailable`. Keep transfer status errors, `Timeout` and `DmaBusy`. |
| USART (`usart.zig:apply`, blocking I/O) | Instance PCLK for baud. Check time for deadline-taking operations. | Add `ClockUnavailable` where needed. Keep ordinary transfer errors and the immediate read API. |
| USBD and USB clock helpers (`usbd.zig:init`, `clocks.zig`) | Verify startup-owned USBPRE where it affects SYSCLK. USBD needs usable HAL time for reset and reconnect. Preserve CAN/shared-vector admission. | `UnsupportedClock` for incompatible USB clock configuration. Add `ClockUnavailable` for unavailable time before changing USB state. |
| SDIO (`sdio.zig:enable`, transfers) | HCLK and HAL deadlines. Validate pins, range and routing. Serialize DMA2 gate snapshot, enable, claim and rollback. Reserve DMA before programming the data path. | `UnsupportedClock` for time or rate, existing pin/DMA errors for resource conflicts. |
| Ethernet (`eth.zig:init`) | HCLK, ready HSE with known rate, auxiliary PLL availability and HAL deadlines. Own descriptor DMA. | `UnsupportedClock` for time, HSE or rate, `ClockInUse` for PLL conflict. |
| DMA (`dma.zig:Channel`) | Controller gate and channel ownership. Raw claim, arm and poll require Ready and need no rate query or deadline. The timed caller supplies its deadline. | Add `ClockUnavailable` before Ready. Preserve DMA claim and transfer errors. |
| ADC (`adc.zig:init`, reads and DMA scans) | PCLK2 and shared ADC divider. HAL deadlines for calibration/conversion. Reserve DMA before enabling requests. | Existing `Timeout` for unavailable HAL time or undecodable bus rate, `ClockTooFast` for ADC rate above limit. |
| Timer (`timer.zig:init_frequency`, capture and burst) | Instance timer input clock for frequency-derived configuration. Timed capture and burst need HAL deadlines. Raw timer configuration requires Ready and needs no deadline. | Keep `Busy` and `ChannelUnavailable` for invalid state before querying time/rates. Add `ClockUnavailable` before Ready or for missing time/rate. Keep `Overcapture` and `Timeout` for admitted operations. |
| Flash (`flash.zig:Region`) | Explicitly configured clock and operation-specific rate limits. Timed calls require usable HAL time. The image-wide R0WAIT assertion admits TIM2 for program and erase. The bench image that opts out selects SysTick. | `ClockUnconfigured` for missing clock or usable time, `ClockTooFast` for rate limit, `Timeout` for expiry. |
| Watchdogs (`watchdog.zig`) | Both starts require Ready. IWDG also uses LSI and a HAL deadline. WWDG derives timing from PCLK1. Feed and reset-cause access are gate-only exemptions. | Both starts and `take_early_warning` return `ClockUnconfigured` before Ready. Keep window and ownership errors. |
| RTC, backup and power (`rtc.zig`, `backup.zig`, `power.zig`) | RTC needs a valid backup-domain source and HAL deadlines. Untimed backup data read and write are gate-only exemptions. Tamper setup and acknowledgment, public backup-access setup and deadline-taking backup data calls require Ready. | `ClockUnconfigured` before Ready for admitted operations. Keep RTC `SourceLocked`, backup `TamperLatched` and timed `Timeout`. |
| CAN (`can.zig:init`, `admit_clock`) | PCLK1 for bit timing and HAL deadlines for mode changes. Check allocation, queues and filters before enabling clocks. | `ClockUnavailable` for time or an undecodable rate, `InvalidTiming` for unusable timing. |

## Prior art

- RP2xxx's `port/raspberrypi/rp2xxx/src/hal.zig:init_sequence` lets a root initializer pass a
  clock config through the same reset and clock sequence. `hal/clocks.zig:default_startup_procedure`
  starts reference ticks and `hal/time.zig` reads the hardware timer. The
  [RP2350 SHA-256 design](rp2350-sha256.md) also uses boot initialization for singleton
  ownership. Reuse the shared sequence
  with a configurable preset. CH32V must also arbitrate its time counters explicitly.
- ESP's `port/espressif/esp/src/hal.zig:init_sequence` applies the clock config before enabling
  SYSTIMER via `hal/time.zig:init`. [ESP shared registers](esp-shared-registers.md) describes
  the stable counter snapshot, and [ESP RTOS](esp-rtos.md) uses native time for bounded waits.
  Reuse the initialization order and hardware snapshots. CH32V's scales depend on its active
  bus clocks and need explicit handoff.
- Nordic's `port/nordic/nrf5x/src/hal.zig:init` starts RTC time in ordinary builds and defers
  it to BLE bring-up in BLE builds. `hal/time.zig:start_ble` checks LFCLK and publishes ready
  after the reserved counter starts. [Nordic BLE](nrf-ble.md) traces the RTC0/RTC1 ownership
  change. Reuse compile-time ownership and explicit readiness. CH32V has no BLE stack that
  dictates its timer choice.

## Shared patterns

- [Interrupt handling](interrupts.md) describes vector ownership and critical sections.
- [CH32V peripherals](ch32v-peripherals.md) specifies per-operation waits, DMA ownership,
  capture completion and USB/CAN sharing.

## Migration

- Move the CPU HSI reset sequence into the helper shared by the V20x/V30x coordinator.
  Drop the `config` argument from `clocks.init` and move each board's preset into its
  `clock_preset` declaration.
  Move main's global interrupt enable (`mstatus.mie`) from before `system_init` to after
  the interrupt handoff.
  Use the firmware NMI vector for CSS and share PFIC and CSS handoff across both entries.
  Add explicit HSE mode to presets and stop HSE before changing bypass. Reconcile each owned line
  before enabling it. Assign system-affecting USBPRE to the preset and check it in USB helpers.
- Route HAL, board and example entry points through the startup sequence with the profiles
  mapped above. Start the selected counter at transition completion and make
  `PolledClock.init` attach only.
- Split RCC programming, live decoding and time readiness. Add bounded handoff, complete
  variant presets, freeze-before-sample accounting and the boot-lifetime clock lock.
- Set `clock_preset = null` in every board-targeted V20x/V30x example image that never
  called `board.init`; in this tree that is `ch32v307v_r1_1v0_blinky`. Chip-targeted
  images declare no preset, and V003/V103 images stay on their legacy paths.
- Remove `use_tim2_timebase = false` from the YD board file: the family root default
  already gives it SysTick, and boards state only a `timebase_default` that departs from it.
- Resolve enum `timebase` and the compatibility alias before vector generation. Make vector
  installation, IRQ service and timer availability follow that choice.
  Move driver checks ahead of rate queries, deadline construction and hardware side effects.
  Reject driver admission before Ready except the listed gate-only accessors. Retarget relative waits and every raw
  deadline producer and consumer to HAL time, including CAN and backup. Select SysTick
  for the QT Py measurement images listed in the peripheral design and the LANA TNY DMA
  benchmark. Take measurement samples with `hal.time.get_ticks()`.
- Admit TIM2 flash page and block operations under the whole-image R0WAIT bound. Require
  SysTick in the beyond-R0WAIT bench image.
- Implement phase-reference staging, ordered completion reads and armed-idle restore
  in timer capture DMA. Validate and reserve before any capture writes, remove the
  opening-window classifier, and update capture callers and bench checks.
- Exercise standard and overridden startup, inherited clock modes, the claim lock,
  driver admission without time, pending rollover and the capture traces in the peripheral
  design before qualifying the implementation on hardware.

## Open questions

- V003 stays on its legacy startup. The main SVD identifies `FLASH.ACTLR.LATENCY`
  (`chips/ch32v003.svd:7660–7676`). No applicable RM section was found for its safe
  flash wait-state thresholds and warm-switch ordering.
- Stop and Standby are not supported by the port yet: Stop resumes on HSI (RM V2.5 §2.3.3),
  which this design's fixed Ready tree cannot follow. A low-power design must define how the
  tree, the time-base scale and peripheral divisors are restored before Stop is admitted.
- HSE startup bound: DS V2.7 Table 4-11 gives only a typical tSU(HSE). The startup margin over
  it is a design choice until a crystal board's start time is measured.
