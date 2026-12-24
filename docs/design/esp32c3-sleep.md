# ESP32-C3 deep sleep

Covers: port/espressif/esp/src/hal/sleep.zig, port/espressif/esp/src/hal/sleep_c3_api.zig, port/espressif/esp/src/hal/sleep_c3_deep.zig, port/espressif/esp/src/hal/sleep_c3_plan.zig, port/espressif/esp/src/hal.zig, port/espressif/esp/build.zig, port/espressif/esp/ld/esp32_c3/, port/espressif/esp/tools/c3_deep_hal.zig, examples/espressif/esp/src/selftest_sleep_c3_deep.zig

## Purpose

[Issue #191](https://github.com/valthon/microzig/issues/191) adds deep sleep to the ESP32-C3 HAL for flash-booted firmware.
An application can wake on an RTC timer, one or more RTC-domain GPIOs, or either source, then
read the boot cause and recover retained data after reset. The existing light-sleep API keeps
its defaults. IDF parity here covers the wake hardware and restart contract.

## Code map

- `port/espressif/esp/src/hal/sleep.zig:Config, WakeCause, Diagnostics, Error, rtc_ticks,
  enter_light_sleep` are the stock light API. The opted-in `sleep_c3_api.zig` exposes
  `enter_deep_sleep`, `BootCause`, `ResetReason`, `wake_cause` and internal `startup`.
  It adapts light calls to the original implementation and keeps the original types in
  stock builds so the deep-only fields do not alter stock light-sleep binaries.
  Light sleep sets the ROM delay rate for undivided XTAL and restores the caller's
  exact ROM ticks per microsecond after restoring the clock on every return.
- `hal.zig:init_sequence` calls startup before cache setup in the opted-in HAL. `port/espressif/esp/src/hal/clocks.zig:sleep` keeps the existing export.
- `port/espressif/esp/src/hal/wdt/esp32_c3.zig:Rtc` provides the stage/reset primitives for
  the self-test. `port/espressif/esp/ld/esp32_c3/rom_functions.ld:rtc_get_reset_reason` supplies
  the ROM reset-reason accessor.
- `port/espressif/esp/ld/esp32_c3/image_boot_sections.ld` places retained data.
  `port/espressif/esp/build.zig:with_c3_deep_sleep` pairs the linker layout and HAL marker.
  `port/espressif/esp/src/cpus/esp_riscv.zig:_start_c` provides normal memory initialization
  before HAL init. The implementation checks the actual ELF and flash image layout.
- `examples/espressif/esp/src/selftest_sleep_c3_deep.zig` is the planned bench entry point, built
  in one selectable case per image through `examples/espressif/esp/build.zig`.

The references below use the current Espressif [TRM v1.4][trm], [datasheet v2.5][data],
[errata summary][errata] and the [ESP-IDF v6.1.1 source][idf]. IDF path suffixes in citations
are relative to that source tree or to the component named in the citation.

## Invariants

- The application calls in foreground after HAL init with flash programs/erases, radio, DMA
  and peripheral transactions quiesced. It owns pad wiring and boot straps. One local
  critical section spans the transaction and restores interrupts on a returning refusal.
- Success transfers ownership to the RTC FSM. The old stack, USB state and main RAM are
  discarded. A failure that returns restores active configuration before unmasking interrupts.
  An ambiguous request parks the CPU in IRAM. An enabled caller watchdog replaces
  the HAL safety net. If the RTC FSM never completes, recovery requires the watchdog’s
  `RESET_RTC` action or an external reset of the RTC domain.
- A boot snapshot is immutable until reset. Snapshot the read-only aggregate cause and GPIO status before
  clearing status, disarming GPIO wake or releasing holds. Only a deep reset
  publishes a boot wake.
- The HAL only releases RTC pad holds acquired by its own attempt. Entry owns the sleep
  compare and its flags, and the complete RTC GPIO wake selection. Callers with a separate
  RTC sleep manager must relinquish these resources before entry. The startup hook
  leaves those registers alone without a valid record of a HAL-owned attempt.
- Register access uses generated `Mmio`. Dedicated W1C registers get writes of owned bits only.
  Patch the C3 register descriptions if a required field or access type is missing.

### Digital GPIO interrupts on borrowed pads

Deep sleep masks the selected digital triggers and fences before sampling pending
GPIO status or changing pad routing, pulls or output enable. The RTC uses a
separate wake detector. On refusal the HAL restores the pad first, acknowledges
only newly pending status on selected pins, then restores their triggers. A
caller edge latched before the mask remains pending. [TRM v1.4 registers 5.11–5.14][trm]

C3 light sleep uses one shared trigger type for digital GPIO interrupts and
level wake. ESP-IDF v6.1.1 sets that type to a level in
`components/esp_driver_gpio/src/gpio.c:gpio_wakeup_enable` and selects the GPIO
wake source in `components/esp_hw_support/sleep_modes.c:esp_sleep_enable_gpio_wakeup`.
The wake level owns the detector while it is armed. MicroZig masks the selected
pin's digital trigger and CPU/NMI delivery before recording pending status. It
then installs the wake level with delivery masked. On every return it disables
the wake trigger, acknowledges new status on that pin, and restores the original
pin configuration. An edge latched before masking remains pending. Edges on the
borrowed pin during the override cannot be reconstructed from the shared latch.
Other pins keep their digital trigger and pending status. [TRM v1.4 registers
5.11–5.15][trm] [ESP-IDF v6.1.1][idf]

## Design tables

### Phases

| Phase | Hardware doing | Entered by | Left by (event or call) | Owner of the transition |
| --- | --- | --- | --- | --- |
| Boot | ROM and flash bootloader hand off to HAL | Cold, deep-wake or other reset | Snapshot and cleanup complete | ROM, then startup |
| Awake | Application and ordinary light sleep own active peripherals | Startup or rollback complete | Valid deep-sleep call enters Prepare | Foreground |
| Prepare | CPU running with interrupts masked, RTC wake configured before handoff | Validation and resource admission | Refusal rolls back, or `SLEEP_EN` enters Requested | Foreground |
| Requested | RTC arbitrates wake/reject and starts power sequencing | Fenced sleep request | Reject rolls back, accepted entry powers down, active deadline expires into Recovery | RTC FSM and foreground |
| Recovery | CPU parks in IRAM. A caller-owned RWDT replaces the HAL safety net | Active poll bound expires without confirmed reject | RTC wake can enter Boot. An unresolved request requires watchdog `RESET_RTC` (RTC-system reset). With the watchdog paused in sleep, a stalled FSM requires an external RTC-domain reset ([IDF pause policy][wdt-pause]) | Foreground stops access. Reset owner depends on the active source |
| Asleep | RTC clock, timer, GPIO detection and retained memory remain available | Accepted sleep request | Enabled wake or watchdog reset goes to Boot | RTC FSM or RWDT |
| Rollback | CPU active, snapshot captured before restoring registers | Prepare error or confirmed hardware reject | Restore configuration and return the error | Foreground |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| Requested timer, GPIO masks, pull mode and USB consent | Caller by value | Validation and Prepare | Value copy for one attempt |
| Clock, power, bias, isolation and flash-rail configuration plus undo snapshot | Prepare and Rollback | RTC FSM on handoff, foreground on rollback | Local interrupt exclusion and quiesced peripherals |
| RTC compare, wake enable, reject enable and sleep request | Prepare and Rollback | RTC FSM and startup | Exclusive sleep ownership, local interrupt exclusion |
| Aggregate `SLP_WAKEUP_CAUSE.WAKEUP_CAUSE` | RTC FSM updates on wake | Foreground and startup | Read-only. Qualify by current wake event or deep-reset reason |
| GPIO wake status, MAIN_TIMER, wake/reject interrupts and reject cause | RTC produces status. Sleep path clears only through their dedicated commands | Foreground and startup | Snapshot before clearing. Apply the per-source clear order below |
| RTC pad setup, per-pad holds and retained hold record | Prepare takes, Rollback or startup releases | RTC detector and startup | Publish valid record before taking ownership. Retire after cleanup |
| RWDT | Prepare arms only if disabled. Rollback restores the saved configuration and write key if this call armed it | RTC hardware and startup | Keyed writes. Caller-owned watchdog is untouched |
| `OPTION1.FORCE_DOWNLOAD_BOOT` | Prepare saves and clears, Rollback restores | ROM boot and entry | Modify only the owned bit under interrupt exclusion |
| `BootCause` and startup-complete flag | Startup once | Foreground after init | Initialize before enabling application pad users or interrupts |
| `Diagnostics` | Foreground only | Caller after refusal or wake if explicitly retained | Caller-provided memory. Deep entry ignores the light-only trace callback |

### Events × phases

| Event | Boot | Awake | Prepare | Requested | Asleep | Recovery | Rollback | Cleared |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| GPIO asserted | Snapshot latched pins | Ordinary pad input | After settling, selected active digital level or newly latched selected RTC status refuses entry | RTC reject wins before acceptance. Accepted entry can wake immediately | Wake and latch GPIO bitmap | RTC may still cause a wake reset. CPU does not sample | Preserve diagnostic snapshot before pad restore | Pulse GPIO status clear before each arm and after boot capture with selection disabled |
| Timer compare | Snapshot wake bit | Stale sleep alarm has no owner | Expired or too close returns `TimerExpired` | RTC may reject before acceptance or wake after acceptance | Wake and latch timer bit | RTC may still cause a wake reset. CPU does not sample | Mask timer wake and MAIN_TIMER interrupt before clearing the flag | Strobe the compare, fence, then W1C MAIN_TIMER. On rollback and owned startup cleanup, mask both delivery paths, park, fence, W1C, then retire the record |
| GPIO and timer both latched | Publish both bits if present | No boot-cause change | Check pending timer and asserted pads before the request | Reject indication takes priority while CPU remains active | Hardware decides which bits latch | Deep-wake reset preserves the bitmap. RWDT system reset clears it | Capture raw state before clearing | Same per-source clears as above |
| Event latches while interrupts are masked at handoff | Snapshot remains valid | Next deep attempt establishes fresh status | Reconcile timer and GPIO immediately before request | Hardware reject mask covers the final sample-to-request gap. After acceptance preserve wake attribution through reset | Wake via RTC | No further CPU latch reads or clears until Boot | A late alarm cannot satisfy the next attempt | Clear owned GPIO status, sleep interrupts and reject cause before re-arm. Clear MAIN_TIMER after the compare strobe and fence |
| Hardware reject indication | Never a boot wake | Stale flag ignored | Clear old reject cause and interrupt before request | Snapshot status and rollback with `Rejected` | Cannot reject after acceptance | No rollback after the active bound. Wait for a reset | Clear request, mask and acknowledge | `STATE0` reject-cause clear command and reject W1C |
| Wake indication or no FSM completion while CPU still runs | Boot classifies the resulting reset | Ignore stale sleep flags | No accepted request yet | Give the RTC time to finish, then park in IRAM | CPU off | Wait for RTC wake, watchdog `RESET_RTC` or an external RTC-domain reset | Roll back only before acceptance or on confirmed reject | Next arm clears the interrupt flags. Hardware updates aggregate cause on wake |
| Deep-wake digital reset `0x05` | Read wake bitmap and GPIO status before cleanup. RTC STORE survives, subject to ROM writes | No effect | Cannot precede a request | Accepted wake resets core | Reset into Boot | Wake can win before watchdog expiry | No accepted request | With a valid record, retire the timer compare, release owned holds, clear status and retire the record |
| CPU/core resets `0x03, 0x07, 0x08, 0x09, 0x0b, 0x0c, 0x0d, 0x11, 0x14, 0x15, 0x16, 0x17` | Wake bitmap, GPIO status and STORE survive reset, subject to ROM writes. Publish empty wake. Clean up a valid Prepare record. A valid Requested record requires an RTC-system reset before cleanup | Restart | Restart | Restart | No CPU-initiated reset | RTC sequencing survives. Independent RWDT RESET_RTC or external RTC-domain reset restores the flash boot path | Restart | Clean up only a valid Prepare record. Leave a Requested attempt to RTC-system reset |
| RTC-domain or chip resets: power-on/chip `0x01`, brownout `0x0f`, RTC watchdog `0x10`, super watchdog `0x12`, clock glitch `0x13` | Wake bitmap, GPIO status and STORE reset. Discard the HAL hold record and publish empty wake | Restart | Restart | Restart | Bench RWDT can trigger `0x10` | RTC-domain reset returns rail sequencing to reset state | Restart | RTC reset restores wake cause, GPIO status, STORE registers and pad holds to reset values |
| Unlisted reset reason | Publish raw reason and empty wake. Discard the hold record without releasing pads on its authority | Restart if hardware resets | Restart if hardware resets | Restart if hardware resets | Restart if hardware resets | RTC state unclassified | Restart if hardware resets | Boot treats RTC status and STORE values as untrusted |

### Entry points × phases

| Call | Boot | Awake | Prepare | Requested | Asleep | Recovery | Rollback |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `enter_deep_sleep` | Requires HAL init | Validate and run in foreground | Re-entry forbidden | CPU unavailable to callers | CPU off | CPU parked | Re-entry forbidden |
| `enter_light_sleep` | Requires normal HAL init | Run existing path | Re-entry forbidden | CPU unavailable to callers | CPU off | CPU parked | Re-entry forbidden |
| `wake_cause` | Available after startup publishes | Return boot snapshot | Cached value remains stable | CPU unavailable to callers | CPU off | CPU parked | Cached value remains stable |
| `rtc_ticks` | Run once register bridge accessible | Run | Entry may sample with interrupts masked | Private bounded status handling only | CPU off | CPU parked | Entry may sample before clock restore |
| Internal `startup` | Run after ordinary RAM init, before peripheral init | Repeated HAL init leaves snapshot intact | Never called | Enter only after reset | Enter only after reset | Enter only after reset | Never called |
| Comptime `retained_section` | Build checks opt-in marker | Build checks opt-in marker | Build checks opt-in marker | Build checks opt-in marker | Build checks opt-in marker | Build checks opt-in marker | Build checks opt-in marker |

### Timing budget

| Quantity | Value | Source (document, section) | Used in |
| --- | --- | --- | --- |
| RTC compare and range | 48-bit. Relative deep request `1..2^47-1` ticks | TRM §§9.3.3, 9.8 registers 9.2–9.6. Existing C3 light-sleep half-range rule | Wrapping target and unambiguous modular expiry test |
| RTC snapshot bridge | Existing `rtc_ticks` delay of 10 µs | C3 `sleep.zig:rtc_ticks` and TRM §9.3.2 | APB snapshot propagation |
| Last timer admission check | At least four slow ticks remaining and MAIN_TIMER raw clear | Existing C3 light-sleep guard. TRM §§9.4.4, 9.8 registers 9.3, 9.14, 9.17 cover hardware arbitration | Late timer refusal. RTC reject covers the remaining race |
| FSM clock waits | PLL 20, XTAL 100, RC_FAST 20 slow-clock cycles | IDF `esp_hw_support/port/esp32c3/include/soc/rtc.h:91–93`, `rtc_sleep.c:263–268` | Restore deep defaults in TIMER1 |
| Active request poll | 150 RTC_SLOW_CLK ticks from just before the request | Software bound using C3 `rtc_ticks` and TRM §§9.3.2–9.3.3 | Allow immediate wake reset or reject. On expiry park in IRAM without changing the watchdog |
| RTC slow clock | RC_SLOW, nominal 136 kHz. API takes ticks | TRM §6.2.3 and [IDF clock constant][c3-rc-slow] | Timer and watchdog deadline. Calibrate for wall time |
| Flash ready | Board flash must satisfy ROM boot timing on power-up, including its eFuse setting | TRM §§4.6, 7.2 and IDF `efuse/esp32c3/esp_efuse_table.csv:135` | Enable VDD_SPI cycling only with a flash boot arrangement qualified by the timer and watchdog recovery cases |
| GPIO pad settling | `rom.delay_us(settle_us + 10)`. Default 1,000 µs plus 10 µs software pad. Board may specify 100–10,000 µs | C3 HAL ROM delay at XTAL with updated bookkeeping. Datasheet §5.2/Table 5-4 specifies input thresholds and typical pulls | Wait after final pad write before sampling |
| Production RWDT safety net | 136,000 effective RC_SLOW cycles before eFuse scaling, paused in sleep | [IDF setup][wdt-prepare] [C3 reset default and pause control][wdt-pause] | Protect entry and wake boot while the CPU is active |
| Bench recovery and timer slack | 1,500,000 effective RTC ticks plus the requested timer interval if present. Timer verdict allows 150,000 ticks from compare to first boot sample | Bench budgets in ticks. Calibrate RC_SLOW for wall time. [TRM §§9.3.3, 12.2.2][trm] | Independent recovery reset and bounded timer verdict |

### Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| TRM §§5.10.1, 9.4.3 and registers 9.22–9.25, 9.60 | Accept only free GPIO0–5, reject 32 kHz ownership, enforce the pad-settle range, and reconcile digital and RTC status only after settling | `c3_deep_gpio_masks_and_admission` |
| TRM §§9.3.3, 9.4.4 and registers 9.3, 9.17 | Validate the half-range, wrap target correctly, reject remaining distance below four or in the past. Strobe the compare, fence, then W1C MAIN_TIMER | `c3_deep_timer_order_and_wrap`, `c3_deep_next_timer_owner` |
| TRM §9.4.4 and IDF `esp_hw_support/sleep_modes.c:1081–1094,1344–1355` | Prioritize reject over a coincident wake indication while CPU is active. Park without further writes on an ambiguous outcome | `c3_deep_request_outcome` |
| TRM §§5.10.2, 9.6 and IDF `esp_hw_support/sleep_gpio.c:382–410` | Require a valid attempt record to disarm or clear status. Retire it after releasing owned holds | `c3_deep_boot_capture_and_cleanup` |
| IDF `soc/esp32c3/include/soc/reset_reasons.h:29–44` and `esp_hw_support/sleep_modes.c:2540–2572` | Gate wake decode on the reset reason. Preserve timer and GPIO together and keep unknown raw bits | `c3_deep_boot_decode` |
| TRM §§6.1, 9.8, 12.2.2 and IDF [C3 RWDT LL][rwdt-ll] | Cover all stage-0 scales, arm only when disabled and restore its configuration and write key on rollback | `c3_deep_watchdog_setup_and_ownership`, `a refused sleep restores the borrowed RTC watchdog configuration` |
| TRM §7.2 and register 9.55 | Clear forced-download override before entry and restore the incoming bit on a returning refusal | `c3_deep_boot_override` |

### Public contract and admission

`enter_deep_sleep(config: Config) Error!noreturn` uses the existing relative `timer_ticks`.
Add optional `deep_gpio: ?Deep_GPIO_Wake = null` to `Config`. It contains `low_mask: u32 = 0`,
`high_mask: u32 = 0`, `pull: enum { internal, external } = .internal` and
`settle_us: u16 = 1000`. Each bit is a GPIO number and each pin has its own polarity.
Accept existing `gpio` as the single-pin shorthand with the default pull and settle
budget. `gpio` and `deep_gpio` are mutually exclusive. Add
`deep_gpio01_available: u2 = 0` to `Config`. A set bit certifies the board has no
crystal, external 32 kHz input, or other owner connected to or using that selected
pad. Set both bits only if both pads are available.

On the opted-in target the light-sleep path ignores the new fields and continues to use
`gpio`. Stock targets keep the original light-only types to preserve their images.

Keep the existing `Error` tags. Check in this order:

1. Return `InvalidTimer` for zero or at least the half-range. Return `InvalidPin` for an invalid
   or empty GPIO selection, overlap, both GPIO fields set, settle outside the stated
   range, or missing board ownership of a selected GPIO0/1. Return `NoWakeSource`
   when neither source is specified.
2. Mask interrupts. Return `UnsupportedClock` unless RTC_SLOW_CLK uses RC_SLOW and
   the active CPU uses a valid XTAL divider or the C3 HAL 80/160 MHz PLL configuration
   from `hal/clocks/esp32_c3.zig`. HAL XTAL configs require whole MHz for the
   ROM delay rate. The rollback host test uses 1 MHz (XTAL / 40), the slowest HAL
   rate: it checks that applying it sets the ROM to one tick per microsecond, then
   sets a different ROM value and checks that rollback restores the divider and
   that value.
   Read the active registers. When selecting GPIO0/1,
   also require software ownership of oscillator power (`XTAL32K_XPD_FORCE=1`),
   `XPD_XTAL_32K=0`, `XTAL32K_EXT_CLK_FO=0`, `XTAL32K_WDT_EN=0` and
   `DIG_XTAL32K_EN=0`. Return `InvalidPin` on a conflict before changing pulls or
   muxes. `XTAL32K_GPIO_SEL` only selects the path, so its value cannot certify
   a free pad. Keep both the register checks and the board declaration. This release
   omits RC_FAST/256 bias and external-clock failover profiles.
   [TRM §§5.10.1, 6.2, 9.3.2 and registers 9.22, 9.25][trm] [Datasheet §§2.1, 4.1.3.3][data]
   [IDF C3 external 32 kHz pad setup][xtal-pad-src]
3. Return `UsbSerialJtagActive` for enabled USB pads without `allow_usb_loss`.
   Return `Rejected` for pre-held selected RTC pads, global digital autohold enable,
   latched global autohold, global digital force-hold, RTC global force-hold with
   RTC GPIO selected, any held flash pad, or an enabled caller RWDT whose
   stage 0 is not `RESET_RTC` or whose later stages specify an action other
   than off or `RESET_RTC`. After setup, return `Rejected` for a selected active
   digital input, a selected RTC latch from this attempt, or confirmed hardware
   rejection. `TimerExpired` means the compare is too close or has passed before
   the request. The light-sleep `Timeout` remains in `Error`. An ambiguous deep
   request parks execution until reset. An admitted caller watchdog replaces the
   HAL safety net. If the RTC FSM never completes, recovery requires caller-configured `RESET_RTC`
   (`hal.wdt.RtcAction.reset_system`, RTC-system reset) or an external reset of
   the RTC domain.

Extend `Diagnostics` with default-null `timer_entry_ticks: ?u48` and
`timer_compare_readback: ?u48`. Clear diagnostics on entry. Leave both null
without a compare. After arming, store the entry snapshot and actual low/high
target fields before the final admission check. An app can put diagnostics in
retained memory to inspect a successful attempt. Copy the original raw diagnostic
fields on confirmed hardware reject before cleanup. Raw wake on reject may be
from an earlier attempt. Software refusals leave those raw fields zero. `usb_bus_reset` stays null and deep entry ignores `trace`, so no
application callback consumes the guarded interval.

Add `gpio_mask: u6 = 0` to `WakeCause`. Existing light sleep keeps its original fields and
returns zero for the new mask. `BootCause{ reset: ResetReason, wake: WakeCause }` is returned
by `wake_cause()`. Use a non-exhaustive `ResetReason` backed by the ROM reason field with names
for `power_on = 0x01`, `deep_sleep = 0x05`, `rtc_watchdog_core = 0x09`,
`rtc_watchdog_cpu = 0x0d` and `rtc_watchdog = 0x10`. Other values preserve the ROM number,
including the MWDT and super-watchdog codes. Cold boot and any watchdog reset have an all-zero
wake, even if old RTC flags read nonzero. Cold-power and chip-level super-watchdog share
code `0x01` in IDF and this API leaves that ambiguity intact. On deep wake retain the raw
17 bits, decode timer `0x8` and GPIO `0x4` independently and return the GPIO status bitmap
only if the GPIO cause is present. Read the status latch itself, never infer the pin from
its level after reboot. The bitmap means every pin hardware latched, without a first-pin
or simultaneous-event ordering guarantee. [TRM §§9.4.3, 9.8][trm]
[IDF reset codes and decoder][reset-src] [IDF wake queries][wake-src]

### Prepare, commit and recover

1. Keep a stack-local undo record. Save and clear
   `RTC_CNTL.OPTION1.FORCE_DOWNLOAD_BOOT` before arming the guard. On returning
   refusal restore only that bit after restoring flash and watchdog state.
   Admission errors before the save leave the bit untouched.
   [TRM §7.2 and register 9.55][trm]
   [C3 watchdog self-test](../../examples/espressif/esp/src/selftest_rwdt.zig#L85)

   Publish the retained attempt record before changing any owned wake selection,
   sleep status or pad hold. Use a zero mask for timer-only entry. Install the
   safety net if needed and save modified IO_MUX, GPIO routing, clock, power and
   analog settings. Save the ROM's current CPU ticks per microsecond with
   `ets_get_cpu_frequency` before changing clocks. Treat the timer alarm command
   and clearable status as consumed. Never replay a command or status bit from a
   register snapshot.
2. Switch the CPU to undivided XTAL with ROM delay bookkeeping updated, then set up
   GPIO. GPIO0–5 are the VDD3P3_RTC pads. This is `RTC_CNTL.GPIO_WAKEUP`,
   distinct from the digital `GPIO.PIN[]` selection used by light sleep. Disable all six
   old enables and mask every selected pad’s digital GPIO trigger and delivery before
   the first pad configuration write. Configure each chosen pad for GPIO input with matrix output enable
   steered to disabled GPIO_ENABLE and active IO_MUX settings selected (`SLP_SEL`
   off). Clear dedicated-GPIO output override on selected pads and restore it on
   refusal. Leave other functions undisturbed. Under
   `.internal`, use pull-up for low wake and pull-down for high wake. Under `.external`,
   disable both and require the board to drive or bias an inactive level. Never apply the
   internal pull against a deliberate external bias. The board guarantees that its
   chosen pull or driver brings the pad inside the inactive VIH/VIL limit within
   `settle_us` after remux, including its capacitance, pull tolerance and any output
   handoff. Datasheet pull resistance is typical. Characterize boards with larger
   loads and use a longer budget or an active external driver. Do not rely on hardware
   filter delay to charge the pad.

   In a timer-only attempt leave all six RTC enables off, skip pad preparation
   and the GPIO settle and sampling steps. Otherwise leave enables off during
   pad changes. After the last pad write use `rom.delay_us(settle_us + 10)`
   with XTAL delay bookkeeping updated. Then read `GPIO.IN` and reject if a selected level is
   active. Set the selected `RTC_CNTL.PAD_HOLD` bits. Configure the RTC pin clock gate, GPIO filter and per-pin type (4 low,
   5 high). Pulse `GPIO_WAKEUP_STATUS_CLR` high then low with the pin enables still
   off, and enable only the selected pins last. Hold freezes the pad configuration
   while the pin level can change.

   Before programming the timer, read `GPIO.IN`, then the selected bits of the
   `RTC_CNTL.GPIO_WAKEUP` status latch, then `GPIO.IN` again. After arming the timer
   repeat those same three reads immediately before the timer raw check and fence.
   Either digital sample matching its requested polarity, or any newly latched
   selected RTC bit, refuses entry. A zero RTC status cannot override an asserted
   digital level because the RTC status is a latched wake report, not a live pad
   sample. Clear stale status only during disarmed setup and on retirement, never
   between these checks and the request. The FSM's enabled reject sources cover
   events after the last read.
   [TRM §§5.5.2, 5.8–5.10, 9.4.3 and registers 9.23, 9.60][trm]
   [Datasheet §5.2/Table 5-4][data] [IDF C3 wake mask][gpio-src]
   [IDF GPIO preparation][gpio-prepare] [IDF C3 GPIO LL][gpio-ll]
   [IDF dedicated GPIO control][dedicated-src]
3. Leave the active flash
   clock usable throughout preparation and any reject path. Let the FSM gate main XTAL,
   RC_FAST and PLL at acceptance by removing force-up/no-gating overrides, without
   commanding their immediate power-off. Keep RC_SLOW running. Enable `DG_WRAP_PD_EN`
   and delegate digital wrap and pad isolation to the FSM, dropping force-up/no-isolate
   overrides. Clear DG_WRAP_FORCE_NORST and leave FORCE_RST clear so the FSM owns
   the digital reset. The digital regulator, core, SRAM, digital peripherals and radio lose
   power. Wi-Fi and BT are set to power down, with force-up and force-no-isolation
   cleared. CPU and peripheral power-down follow the wrap. Preserve their separate
   light-sleep PD enables and clear force-up/no-isolation for the deep profile. Disable
   the retention DMA. Keep TIMER1.CPU_STALL_EN at its ROM default of 1. The
   RTC controller stalls the CPU on accepted entry without a software WFI. The C3
   has no separate RTC_PERIPH switch (`SOC_PM_SUPPORT_RTC_PERIPH_PD` absent). Keep the RTC/PMU functions and fast memory
   available, including the RTC pad detector for GPIO wake. Clear fast-memory force
   power-down and set force low-power-up. Match IDF's `LSLP_MEM_FORCE_PU` setting inside
   the wrap, which still loses power in deep sleep. Restore the deep defaults in TIMER1.
   [TRM §§9.3–9.6 and registers 9.1, 9.8][trm] [IDF C3 power setup][c3-init]
   [IDF C3 clock switch][clk-src]
4. Force the low-power RTC regulator on. Use the IDF normal deep profile with RTC bias
   code 25 (nominal 0.7 V profile), digital sleep bias code 0, and sleep bias enable and
   sleep current power-down both 1. Write DIG_REG block `0x6d`, host 0, offsets 5 and 7,
   bits 4:0 as in light sleep, and program the deep fields in BIAS_CONF. Use attenuation
   15 on ECO3 and later, and 0 on ECO2 and earlier per IDF's high-temperature workaround.
   Use the IDF monitor defaults, clear the ULP bias clock force (`0x61`, host 0, register
   0 bit 2), and remove forced analog I2C/pbus power as in `rtc_sleep_init`. Leave the
   ultra-low regulator-off profile out because it gives up RTC input support and
   high-temperature memory retention. [IDF C3 bias profile and register sequence][c3-bias]
5. With an independent `RESET_RTC` watchdog armed, clear SDIO force and enable
   FSM power-down of the VDD_SPI flash rail. Use a RAM-resident
   handoff and reject tail with constants and callees in IRAM/DRAM or ROM, and a normal DRAM
   stack. Finish flash work before the call and keep the flash pins under MSPI control
   until the FSM isolates the digital pads. IDF forces the rail off on deep entry. Its
   flash DPD (the serial flash command) deep branch is P4-specific and the explicit MSPI
   CS hold block is in the light branch. The C3's RTC_CNTL per-pad digital holds and
   global autohold cover digital pads including flash pads when enabled. Leave them
   clear for MSPI in this profile so ROM can use the bus immediately on wake. The
   design takes no SPI pad hold requiring application code to release it after boot.
   On confirmed reject the rail and MSPI remain usable. ROM restores access and boots
   from flash after accepted sleep, with valid straps and the forced-download bit cleared. The system-reset fallback below restores RTC rail
   control before ROM can fetch flash. Both paths require the board flash to meet the
   qualified boot straps, voltage and readiness timing.
   [TRM §§5.9, 7.2, 9.3–9.6][trm] [IDF forced rail policy][rail-src]
   [IDF flash sequencing][flash-src]
6. Prepare this attempt’s wake and reject masks with deep rejection enabled
   and light rejection disabled. Keep timer wake masked until the new compare
   replaces the parked one and MAIN_TIMER has been cleared. Mask CPU interrupt delivery
   for sleep events. Before requesting sleep clear their wake/reject interrupt
   flags and reject cause. GPIO status was cleared while disarmed in step 2.
   Clear the optional ROM wake entry
   (STORE6 = 0) before the request and restore its old value on failure. Do not select
   an RTC vector or publish a stub CRC. Arm the timer last using a fresh `rtc_ticks()`
   snapshot, low target, high target, then high target plus the alarm
   command, a fence, and MAIN_TIMER W1C. This retires the old compare before clearing its last possible event. Enable timer wake after arming. Copy the optional diagnostic readback, then take the final RTC snapshot
   in both timer and GPIO-only cases. Check the remaining timer distance when armed. Then run the final ordered GPIO
   check and read MAIN_TIMER raw last if the timer is armed. For timer wake require
   at least four ticks of distance at the snapshot and a clear raw alarm before the fence and `SLEEP_EN`. The RTC reject mask
   closes the check-to-request race for a level or timer that asserts at the boundary.
   After final checks publish the Requested tag and fence before writing
   `SLEEP_EN`. Recovery keeps that tag. On acceptance any late assertion
   may cause an immediate *fresh boot*.
   [TRM §§9.3.3, 9.4.3–9.4.4, 9.6, 9.8][trm]
   [IDF C3 timer LL][timer-src] [IDF deep request][request-src]
7. Poll only the owned raw reject/wake bits from the RAM tail. On confirmed reject
   capture diagnostics, clear the request and disable wake selection before
   clearing GPIO status, interrupt flags and reject cause. Restore pad configuration
   while held and release only this attempt's holds. On every returning refusal,
   clear digital status only for selected pads whose status was clear before
   reconfiguration, then restore their triggers and delivery after all pad writes.
   [TRM §5.7 and registers 5.12–5.14][trm]
   Restore other saved
   configuration while keeping the retired timer delivery paths masked. Restore the power/analog and
   clock configuration before returning to flash. On every returning rollback,
   restore the saved ROM CPU ticks per microsecond after the CPU clock registers.
   Restore the borrowed RWDT configuration and write key, then restore the
   forced-download bit before unlocking interrupts.
   After releasing holds, mask both timer delivery paths, park the compare,
   fence, W1C MAIN_TIMER and retire the record, as at startup. A software GPIO
   refusal before timer ownership leaves the previous compare and its delivery intact.
   Poll from IRAM using the existing `rtc_ticks()` snapshot sequence. After 150
   ticks check once more for reject, then park in IRAM on an ambiguous result.
   Leave the RTC, power controls and watchdog alone. A wake can finish normally.
   `RESET_RTC`, the same watchdog action as the HAL safety net, resets RTC rail
   and hold controls before ROM boots flash. CPU and core resets leave those
   controls intact. Recovery from a CPU/core reset during Requested or Recovery
   relies on the RTC-domain reset from the already armed watchdog or an external
   RTC-domain reset. The watchdog can act before any flash-loaded code runs.
   If it cannot expire, for example while paused, recovery requires an external
   RTC-domain reset.
   [TRM §§6.1, 7.2, 9.3.1 and 12.2.2.2][trm] [IDF reject entry points][try-src]
   [IDF SDIO reset fields][sdio-src]

### Pad isolation, USB and watchdog

The default isolates powered-down digital pads through the RTC FSM with no global digital
autohold. Do not overwrite a held application pad to simulate isolation. The application
configures unused RTC pads as floating, disabled I/O where board wiring permits and owns
any non-wake RTC holds. Preserve those holds. Existing GPIO configuration is the knob for
unused RTC pads and the new pull option is the knob for wake pads. IDF's
`esp_sleep_config_gpio_isolate` sets sleep direction disabled and sleep pulls floating
(with UART/MSPI exceptions). Its digital-pad isolation before deep sleep is conditional
on deep hold on targets like C3. The C3 profile leaves global hold disabled and delegates
digital isolation to the FSM, so software never remuxes flash or USB pads for isolation.
Retained digital output state and arbitrary domain overrides are outside this profile.
[TRM §§5.9–5.10, 9.3.1 and register 9.30][trm]
[IDF GPIO sleep profiles][isolation-profile] [IDF deep isolation][isolation-src]

USB-Serial/JTAG loses the entire session for deep sleep. `allow_usb_loss = true` is
required when pads are enabled, irrespective of `usb_policy`. Both values of the light
`usb_policy` and `usb_reattach` have no deep effect. Leave USB registers alone on entry
and reject, and use normal USB boot and HAL init on a successful reset. The host waits
for detach and looks up and reopens the CDC device after reboot. No light-sleep
disconnect/replay state survives. IDF's pad/clock backup and restore are invoked in
its light-sleep branch. Flush outstanding application USB logs with
`hal.usb_serial_jtag.logger.flush(deadline)` before calling, with interrupts enabled,
and handle a flush timeout before deciding to sleep. For UART, drain TX to idle before
calling. The sleep function has no logging or transport drain.
[TRM §§7.3, 30.3.4, 30.4][trm] [IDF light-only call site][usb-caller]
[IDF console path][usb-src]
[MicroZig logger contract](usb_serial_jtag_logger.md)

When RWDT is disabled, arm the IDF safety net with 136,000 effective RC_SLOW
cycles before eFuse scaling. IDF passes the C3 nominal frequency as the
one-second tick count. Use stage 0 `.reset_system`, other stages off,
flash-boot and chip-reset overrides clear, and `WDT_PAUSE_IN_SLP=1`. Convert effective ticks to the C3
`Rtc.configure` raw HOLD using the eFuse scale `1 << (WDT_DELAY_SEL + 1)`.
On a returning refusal restore the saved `WDTCONFIG0` and `WDTCONFIG1` under
write-protect unlock, then restore the saved `WDTWPROTECT` key.

For an enabled caller watchdog, `sleep_modes.c:1265–1273` skips reinitialization
but IDF's shared C3 `rtc_sleep_init` still writes pause at `rtc_sleep.c:247–250`.
After validating stage actions, this HAL leaves caller-owned RWDT registers untouched during
entry and rollback, including pause. The bench watchdog therefore counts
through sleep as configured by its harness.
[IDF setup][wdt-prepare] [IDF rate selection][c3-rc-select] [IDF clock constant][c3-rc-slow]
[IDF ownership][wdt-entry] [IDF reject cleanup][wdt-exit]
[IDF RWDT init][wdt-init] [IDF C3 pause write][wdt-pause]
[IDF C3 RWDT LL][rwdt-ll] [TRM §9.8 register 9.31 and §12.2.2][trm]

### Restart, retained data and ROM stub

Run `sleep.startup()` at the front of opted-in C3 `hal.init_sequence`, after normal
BSS initialization. The opted-in HAL calls startup before the stock
cache initializer and before `wdt.disable_at_boot`, clock changes,
`system.init` or any pad setup. Custom initializers call the same routine at the
equivalent point. Bootloader qualification requires preserving RTC fast RAM and the
wake cause, GPIO latch and enable fields through handoff. An opted-in build uses the
ordinary image-boot path. Capture the cause before watchdog cleanup. The second stage excludes the retained region
from load/zero/heap ranges, including optional bootloader retention areas. IDF reads
CPU0's ROM reset reason and the RTC wake cause at boot, and clears selection before
releasing the holds. [IDF C3 boot and hold cleanup][boot-src]

The retained hold record has an aligned 32-bit phase tag, a six-bit GPIO mask
and its six-bit complement. Prepare uses `0x4333_534c`. Requested uses
`0x4333_5352` and also covers Recovery. Store both values as bytes with their
top two bits zero. A record is valid only if the tag matches either phase, both bytes are in
`0..0x3f`, and their XOR is `0x3f`. A zero mask is valid and owns sleep status
without owning pad holds. To publish, clear the tag, write the mask and
complement, fence, write the Prepare tag last, then fence before any owned
hardware writes. Advance to Requested with one aligned tag store and a fence. To retire, clear the tag first after cleanup and fence before
handing ownership back. The payload can remain. Anything else is no record.

Read `rtc_get_reset_reason(0)` first and apply the reset classes in the events
table. On deep reset snapshot aggregate wake, GPIO status and wake selection,
even without a valid record. Deep wake proves the RTC completed the request.
Clean up a valid record on deep wake, or only a Prepare record on a listed
CPU/core reset. Disable GPIO wake selection, release the recorded holds
(intersect with captured selection on deep reset) and clear the owned non-timer
status. Then mask both timer delivery paths, park the compare, fence, W1C
MAIN_TIMER and retire the record. With no valid record leave sleep registers,
pad holds and the record untouched. On an RTC-domain, chip or unknown reset
retire a valid record without applying it. Publish wake only for deep reset.

If a non-deep CPU/core reset finds a valid Requested record, leave the record,
sleep registers, rail controls and holds untouched. ROM may be unable to fetch
flash while VDD_SPI is still under FSM control, so recovery relies on the
independent RTC-domain reset described in the entry sequence. If startup does
execute, it defensively requests an RTC-system reset through the watchdog. It
programs stage 0 `WDTCONFIG0.WDT_STG0`
to `RESET_RTC` (4) using the HAL safety-net setup, with pause cleared for
this reset, then wait for expiry. This exceptional boot path writes only the
watchdog registers needed to generate the reset. The resulting `0x10` boot
has no live RTC request and invalidates the record. `OPTIONS0.SW_SYS_RST`
only resets the digital core despite its name.
[TRM Table 6.1-1 and §9.8 registers 9.1, 9.31–9.37][trm]

Use dedicated clear operations during startup cleanup, rollback and re-arm.
With GPIO selection disabled, pulse `GPIO_WAKEUP.RTC_GPIO_WAKEUP_STATUS_CLR`
high then low. Acknowledge sleep wake/reject interrupts with the corresponding
`INT_CLR_RTC` W1C bits. Clear the reject cause with
`STATE0.RTC_SLP_REJECT_CAUSE_CLR`. On rollback and valid-record startup cleanup,
mask timer wake and disable MAIN_TIMER interrupt. Replace the compare with
`rtc_ticks() +% (1 << 47)` in u48, writing the low and high target fields
then strobing `ALARM_EN`. Fence before clearing raw MAIN_TIMER with W1C and
retiring the record. Both delivery paths stay masked until the next owner
programs its target, clears the raw flag and enables delivery. The far target
follows the C6 parking helper.
[C6 timer parking](../../port/espressif/esp/src/hal/lp_timer_park.zig)
[TRM §9.8 registers 9.2–9.3, 9.17][trm]

`SLP_WAKEUP_CAUSE.WAKEUP_CAUSE` is read-only. Hardware
publishes the next wake bitmap. Ignore any older value outside a current wake
event or a deep-reset snapshot. Never reset RTC to retire stale status.
[TRM §§5.9, 6.1, 9.4.3 and registers 9.7, 9.17, 9.54, 9.56, 9.60][trm]
[IDF reset snapshot][reset-src] [IDF GPIO cleanup][boot-src] [IDF GPIO status LL][rtc-ll]

The C3 has one 8 KiB RTC FAST memory region at `0x5000_0000`. The port's C3 image,
direct and flashless linker fragments currently have no corresponding `.rtc` output
section. Add `.rtc.noinit` (including `.rtc.noinit.*`) as a 16-byte-aligned NOLOAD output
section in the qualified image-boot linker layout, isolated from BSS, the stack and
the heap. Reserve the top 256 bytes for bootloader use and require the bootloader's
configured reservation to fit there, with a linker assertion for the application
bound. Use a private first record at a fixed address for HAL hold cleanup and leave
the remaining space for application declarations. Verify NOLOAD is absent from flash
load records and the startup zero list. Apps put uninitialized values there with
`linksection(hal.sleep.retained_section())`. This comptime accessor validates the
target marker described below. Apps explicitly initialize their values on cold start and reuse
them only after validating deep reset plus their own cookie, format and integrity
check. A watchdog fallback never assumes the region survived. This is the
`RTC_NOINIT_ATTR` contract and supports initialized state by explicit cold-boot
initialization. Automatic `RTC_DATA_ATTR` load semantics are deferred because they
also require bootloader segment/initialization support.
[TRM §§3.3, 9.4.1, 9.6][trm] [IDF RTC linker layout and attributes][mem-src]

ROM powers up the digital domain and boots from SPI after wake. It can execute a
registered RTC wake stub when the entry and retained memory CRC permit it. IDF
registers `esp_wake_deep_sleep` through STORE6 and supplies the CRC in STORE7, using a
register-only CRC/commit sequence in `rtc_deep_sleep_start` when the stack can live in
RTC memory. The standard C3 default stub has no C3-specific initialization. This
profile disables the optional entry and uses the normal ROM-to-flash boot path.
A programmable stub is deferred until an RTC executable section, ROM/RTC-only
dependency checks and a CRC and stack contract are available.
[TRM §9.6 and Figure 9.6-1][trm] [IDF wake stub guide and implementation][stub-src]

### IDF v6.1.1 parity

IDF's deprecated `esp_deep_sleep_enable_gpio_wakeup` was removed in 6.0. Its supported
successor is the peripheral-power-down API. For C3 it has the same six-pad, level
wake hardware, with independent pin programming. [IDF 6.0 migration guide][migration]

| IDF API or facility | Disposition in the C3 HAL | Contract and reason |
| --- | --- | --- |
| `esp_sleep_enable_timer_wakeup` | Added to deep through existing `Config.timer_ticks`. Exists for light in `sleep.zig` | Per-call ticks avoid implicit wall-time calibration. |
| `esp_sleep_enable_gpio_wakeup_on_hp_periph_powerdown`, old `esp_deep_sleep_enable_gpio_wakeup`, `esp_sleep_is_valid_wakeup_gpio` | Added as `Config.deep_gpio` and admission | Six-pad mask, mixed levels through disjoint masks. Validation part of the call. [GPIO source][gpio-src] |
| `gpio_wakeup_enable_on_hp_periph_powerdown_sleep` | Added through `Config.deep_gpio` | Entry exclusively programs the RTC wake detector. Per-pin level selection comes from the low and high masks. [IDF GPIO header][gpio-header] |
| `gpio_wakeup_disable_on_hp_periph_powerdown_sleep` | Added through per-attempt omission and cleanup | Entry disarms unselected pads. Startup disarms only a recorded HAL attempt. No public persistent detector ownership. [IDF GPIO header][gpio-header] |
| `esp_sleep_disable_wakeup_source` | Added by per-call configuration | Omission disables the source on that attempt, including any stale hardware enables. No persistent wake configuration to clear. |
| `esp_deep_sleep_start`, `esp_deep_sleep_try_to_start`, `esp_deep_sleep`, `esp_deep_sleep_try` | Added via one `enter_deep_sleep` | Handles timer and GPIO and returns errors only before accepted sleep. Timer-only shorthand is the same call with just `timer_ticks`. |
| `esp_sleep_get_wakeup_cause`, `esp_sleep_get_wakeup_causes`, `esp_sleep_get_gpio_wakeup_status`, `esp_sleep_wakeup_io_bit2num` | Added in `wake_cause` | Expose raw aggregate, every supported cause and a GPIO-number bitmap. No IDF timer-first priority or separate bit-to-pin translation. [IDF wake queries][wake-src] |
| `esp_sleep_pd_config`, `esp_sleep_sub_mode_config`, `esp_sleep_sub_mode_force_disable` | Fixed policy in this design | RTC FAST kept, VDD_SPI/digital/XTAL off with RTC regulator on. General domain/clock overrides, including the internal IDF ultra-low sub-mode, are deferred because wake input and high-temperature retention require the normal profile. [IDF power defaults][c3-init] [IDF sub-mode controls][sub-mode] |
| `CONFIG_ESP_SLEEP_ENABLE_RTC_WDT_IN_SLEEP` | Out of scope in production | IDF marks it experimental and defaults it off. The bench alone can run a recovery watchdog through sleep. [IDF watchdog Kconfig][wdt-src] |
| `esp_sleep_sub_mode_dump_config` | Out of scope | The HAL has a fixed profile and no mutable sub-mode reference counts to query. [IDF sub-mode controls][sub-mode] |
| `gpio_force_hold_all` | Out of scope | Global RTC/digital hold can capture flash and wake pads outside this transaction's ownership. An incompatible global hold refuses entry. [IDF GPIO header][gpio-header] |
| `gpio_force_unhold_all` | Out of scope | Blanket unhold would release unrelated application holds. Startup releases only recorded wake pads. [IDF GPIO header][gpio-header] |
| `gpio_hold_en/dis`, `gpio_deep_sleep_hold_en/dis` | Add paired internal RTC wake-pad hold. Application per-pad hold APIs and global digital hold APIs are out of scope | Preserve pre-existing holds on non-wake pads. Application hold on selected or flash pads refuses entry. Public unrelated-pad hold and digital output retention need separate ownership and release contracts. [IDF GPIO hold][isolation-src] |
| `gpio_sleep_set_direction`, `gpio_sleep_set_pull_mode`, `gpio_sleep_sel_en`, `gpio_sleep_sel_dis`, `esp_sleep_config_gpio_isolate`, `esp_sleep_enable_gpio_switch` | Add deep pad policy. General sleep-profile setters out of scope | RTC wake pads use held active input settings. Digital isolation belongs to the FSM, unused RTC pad setup to the application. [IDF GPIO isolation][isolation-src] |
| `rtc_gpio_is_valid_gpio` and `RTC_GPIO_IS_VALID_GPIO` | No RTC IO subsystem here. Wake validation added through admission | RTC IO validity is a different capability from GPIO0–5 RTC wake. IDF declares the validity helper even on C3. [IDF RTC IO header][rtc-io-header] |
| `rtc_io_number_get` and the remaining `rtc_gpio_*` APIs, including RTC-only force hold, isolate and wake APIs | Out of scope on C3 | Declarations require `SOC_RTCIO_PIN_COUNT > 0`. C3 GPIO0–5 use regular IO_MUX plus RTC wake and hold registers. [IDF RTC IO header][rtc-io-header] [IDF caps][gpio-src] |
| `gpio_wakeup_enable` and `gpio_wakeup_disable` | Existing light-sleep pad selection in `sleep.zig:enter_light_sleep` | These ordinary GPIO wake controls are separate from the RTC detector used in deep sleep. [IDF GPIO header][gpio-header] |
| Ordinary GPIO input, level, mode, drive, pulls and routing | Existing `hal/gpio.zig:Pin` configuration and read/write methods | Apps configure unused pads through existing GPIO calls. Entry owns the selected wake pads' input and pull settings. GPIO interrupts, ISR registration and diagnostic dumps need no deep-sleep hook. [IDF GPIO header][gpio-header] |
| `esp_wake_deep_sleep`, `esp_default_wake_deep_sleep`, `esp_set_deep_sleep_wake_stub`, `esp_get_deep_sleep_wake_stub`, `esp_set_deep_sleep_wake_stub_default_entry`, `esp_wake_stub_*` | Out of scope | Normal ROM boot is the only path. No supported stub to replace, inspect, re-sleep or query before boot. [IDF stub guide][stub-src] |
| `esp_deep_sleep_register_hook`, `esp_deep_sleep_deregister_hook`, `esp_sleep_set_console_uart_handling_mode`, `esp_deep_sleep_disable_rom_logging` | Out of scope | Apps flush and quiesce before entry. No callbacks at commit and no new ROM logging policy. IDF invokes callbacks before arming the FSM. [IDF sleep modes][idf] |
| `esp_sleep_enable_gpio_wakeup`, `esp_sleep_enable_uart_wakeup`, Wi-Fi/BT wake enable/disable, Wi-Fi beacon wake, USB wake enable/disable | Ordinary GPIO exists in light only. Remaining sources outside C3 deep sleep | UART wake interrupt and Wi-Fi/BT wake caps are present but TRM Table 9.4-2 restricts them to light sleep. USB wake support is absent on C3. [IDF caps][gpio-src] [TRM §9.4.3][trm] |
| EXT0, EXT1 and associated IO/status APIs, touch, ULP/LP core, VAD and VBAT APIs | Out of scope on C3 | C3 lacks `SOC_PM_SUPPORT_EXT0_WAKEUP`, `SOC_PM_SUPPORT_EXT1_WAKEUP`, touch sensor/ULP/LP core and LP VAD/VBAT capabilities. RTC-domain GPIO wake is its own trigger. [IDF caps][gpio-src] |
| XTAL32K watchdog wake | Out of scope in the RC_SLOW profile | TRM exposes a separate crystal-failure wake bit with an external slow crystal. No corresponding public C3 deep-sleep source setter in `esp_sleep.h`. [TRM §§9.4.3, 13][trm] |
| `esp_sleep_enable_lowpower_analog_mode`, CPU retention setup/teardown and light-sleep-only calls | Out of scope for deep | The public low-power analog call is ESP32-specific. CPU retention resumes a light-sleep context, whereas C3 deep restarts the image. [IDF sleep header][sleep-header] |

## Prior art

- C3 `hal/sleep.zig:enter_light_sleep` demonstrates the correct RTC compare arming order,
  conservative USB pad check, critical-section ownership and C3 regi2c access. Deep
  uses RTC GPIOs, a separate deep bias and rail profile, rejects an asserted level
  before commit, and ends in reset.
- C6 `hal/sleep_c6.zig` and `hal/clocks/sleep_c6.zig`, H2 `hal/sleep_h2.zig` and
  [H2 design](esp32h2-sleep.md) show the reset/wake API shape and early EXT1 hold release.
  C3 uses RTC_CNTL instead of their PMU/EXT1 machinery.
- IDF `deep_sleep_start`, `rtc_sleep_init` and `rtc_deep_sleep_start` supply the C3
  sequence, including reject masks, GPIO status, bias, rail and clock defaults.

## Shared patterns

- [ESP shared registers](esp-shared-registers.md) defines masked ownership and bounded
  snapshot handling for shared register blocks.
- [USB Serial/JTAG logger](usb_serial_jtag_logger.md) defines flush and host recovery.
- [ESP IEEE 802.15.4](esp-ieee802154.md) and [C6 LP core](esp32c6-lp-core.md) establish
  baseline versus opted-in build comparison.

## Evidence

### Opt-in and identity

The opt-in is a build-graph operation. Add `esp.with_c3_deep_sleep(target)` in
`port/espressif/esp/build.zig`, following `with_ble` and `uses_boot_layout`.
It accepts the stock C3 image-boot target or a board derivative sharing that
linker layout, rejects direct boot, RAM images, other chips and unrecognized
custom layouts, and derives one target with both changes:

- Append the C3 RTC NOLOAD linker fragment and add the RTC FAST region to the
  derived chip memory map. The fragment supplies the bounds and an absolute layout
  marker. It accepts only the reserved RTC input sections and asserts their bounds.
- Build and run the Zig host tool `tools/c3_deep_hal.zig` to derive the opted-in
  HAL source tree and linker overlay. The derived HAL selects the deep API in
  `clocks.sleep`, calls startup ahead of cache initialization and shares the
  diagnostics type with light sleep. The HAL import carries the enabled marker. Compiling an
  opt-in test in the stock HAL changed anonymous ELF symbol names even when the
  allocated sections and DWARF were identical. The flash image embeds the whole
  ELF hash, so the stock build keeps the original HAL source.
  The firmware-root HAL options carry no independent opt-in. Pass the returned
  target directly to `MicroBuild.add_firmware` so its HAL and linker selections
  come from the same object. An enabled startup unit references the linker marker
  and bounds, producing a link error if a caller overrides the linker script alone.
  The enabled layout also asserts that the opted-in HAL's exported startup anchor
  is defined, so an override to just the stock HAL fails at link time. A
  `Target.patch_elf` verification step checks the resulting RTC section bounds
  and type before exposing the ELF to the packager. Call the ESP port build type’s configure_c3_deep_image helper before installing firmware so the checker receives linked relocations and symbols. Strip a separate ELF copy only after verification.

Append a separate diagnostic fragment only to the stock C3 image, direct and
flashless script lists. It collects emitted
`.rtc.noinit` and `.rtc.noinit.*` inputs in a non-loadable diagnostic section
using `KEEP`, and assert its size is zero with a message to use the opted-in
image target. This catches raw `linksection` declarations that reach the linker.
The opted-in linker gives the handoff, timer snapshot, recovery wait and rollback
their own IRAM section. The shared BLE RAM-placement checker requires the named request,
clock snapshot, rollback and park functions in RAM, plus the bench request when linked. It follows linked relocations
and same-section direct jumps from this section in every optimization mode. The handoff returns a plain
outcome after rollback so Debug error tracing runs only after restoring the active
flash policy. Opted-in light sleep uses the same caller-owned diagnostics object
as its trace callbacks, with the extra timer fields cleared by the light path.

A source declaration removed by the compiler produces no retained data.
The section accessor is available on the opted-in target. Calling it on a stock
target gives a missing-member compile error.
Custom linker/HAL overrides are outside the pairing contract. Empty diagnostic
sections must leave the stock installed images byte-identical. The only existing
C3 image-boot builds that change are those explicitly switched to the derived
target, including applications that only read boot cause or use retained data, and
images that call C3 light sleep, whose GPIO wake now masks the pin's interrupt
delivery while the wake trigger is installed. In the examples these are the
light-sleep selftest stages that sleep
(`*selftest_sleep.*`, `*selftest_sleep_s3.*`, `*selftest_sleep_s4.*` and
`*selftest_sleep_s6.*`, in every boot flavor).

Run `port/espressif/esp/tools/compare_c3_sleep_images.sh BASE TIP` with pinned Zig
(`ZIG` can select its executable) to compare the committed trees. A tip that is
meant to change some images names them in `C3_SLEEP_COMPARE_EXPECT_CHANGED`, a
space-separated list of installed-file globs; any other difference fails.
Build base and implementation with the pinned Zig and identical inputs, optimization,
package paths and fresh output directories. Run `zig build -Doptimize=ReleaseSmall` in
`examples/espressif/esp` on both trees and the touched port and ESP host test steps
on the implementation. Prove deterministic baseline output with
a repeat build, then compare all existing installed ESP firmware bytes and ELF
allocatable-section bytes and addresses, including C3 light-sleep/image/direct and
flashless examples and C6/H2 controls. Compare raw outputs where applicable. An ELF
hash in the flash image, segment checksum or appended digest can only differ if the
repeat-baseline comparison demonstrates that same metadata variability. Verify both
checksums and digests and compare all remaining bytes. For an opted-in fixture inspect
the linker map, ELF section/program headers, disassembly of the RAM tail and packaged
flash segments. Check RTC bounds, exclusion from load and BSS, once-only startup before
clock/pad writes, and diagnostics for the derived target on direct and flashless
builds. Add failing build fixtures for the section accessor and an emitted raw
`.rtc.noinit` input on each stock C3 layout, and separate fixtures for overriding
only the linker script or only the HAL. Use the host tests
in the spec table for pure validation, ordered mocked register operations and reset
decode. The implementation records its build, host test and bench output.

Host watchdog tests refuse a non-`RESET_RTC` stage 0 or an incompatible
later stage before changing sleep or watchdog registers. With compatible
stages, entry preserves the caller watchdog including pause and HOLD. A
returning refusal restores the configuration and write key of the borrowed
RWDT after a pre-arm refusal, timer expiry or hardware reject.

Host reset tests cover both successful hold-cleanup branches, then simulate an
app holding that same pad followed by an ordinary core reset. The old record
must be invalid and the app hold must survive. A first opted-in core boot with
no attempt preserves another manager’s GPIO selection, holds and pending timer
flag with zero cleanup writes. Exercise uninitialized and interrupted record
publication in both reset branches, and timer-only ownership with a zero mask.
With a Prepare record, reset the core after arming a future compare. Verify
startup masks both delivery paths, parks the compare, fences, then clears raw
MAIN_TIMER. Inject expiry of the old compare between masking and the park
strobe and assert raw MAIN_TIMER is clear when startup retires the record.
Re-enable delivery across the old target
in the register model and require no old event. Also verify the next-owner
sequence programs its compare before clearing and enabling delivery.
Separately reset the core with a Requested or Recovery attempt. Require only
watchdog reset writes if the HAL executes. In a separate model path apply the
independent RTC-system reset without executing the HAL on the core-reset boot.
Verify empty wake, no live request and record retirement after the RTC reset.
The bench RWDT recovery case verifies the physical flash handoff.

Use ordered host reads to test late software refusals. Each case must return
the named error, skip `SLEEP_EN` and complete rollback, including record
retirement and timer parking when armed:

- An asserted first GPIO sample after settling returns `Rejected`.
- Keep the first sample and earlier ordered check inactive. At the final
  GPIO check, separately assert either digital sample or supply a selected
  RTC status bit with both digital samples inactive. Each returns `Rejected`.
- A one-tick timer with raw MAIN_TIMER set returns `TimerExpired`. Separately
  provide sufficient sampled lead with raw MAIN_TIMER set at the final read.
  This also returns `TimerExpired` and isolates the raw-event check.

### Bench self-tests

Build case-selected images following `selftest_sleep_h2_wake.zig` and
`selftest_sleep_c6_wake.zig`. Each boots into an idle serial command loop on cold or
watchdog reset and waits for a fresh CDC request. The host tracks the pending token.
The image records the token, case, expected mask and canary in `.rtc.noinit` with a
tag and checksum. Send the arm line with a bounded USB write that waits for the
endpoint to drain. A send error stops the attempt because flushing the logger
cannot recover an arm line it already dropped. Deep-wake startup consumes
the continuation exactly once, validates it and reports via fresh logger state after
the host reopens CDC. If the journal is invalid, report failure for the host's pending
case. On an in-place refusal consume the same continuation and report in the same boot.
A watchdog boot reports its reset reason. The host matches it to the pending run
even if RTC memory was lost. Keep the verdict until the next sleep command
replaces it. Each status query retries the whole verdict with a bounded USB
write, including the error name or failed check before a failing terminal
line. Every console line starts with a delimiter to separate it from any
partial write. The host uses the last complete set.
Reconnection starts with a status query. A missing
wake or lost console is a test failure, even if the host must use an independent
reset to re-establish communication. Normal power-on cause is sampled on a fresh
power cycle. An initial watchdog boot accepts commands as before and is never treated as
a previous wake. When retain sees the power-on reset classification, status queries return a
tokenless verdict based on volatile readback after explicit initialization,
until a sleep command replaces it. The host uses the observed power cycle to qualify
that verdict. [IDF reset decode][reset-src]

The example-only `Bench` configuration follows H2's `watchdog_runs` and
`reset_ticks` pattern. Its harness arms stage 0 with the test's effective
deadline, RTC system reset and pause disabled before calling entry. Production
entry sees an already enabled RWDT and leaves it alone. All bench attempts use
1,500,000 effective ticks plus the requested timer interval, if any.
For 1,500,000 ticks use raw HOLD 750,000 / 375,000 / 187,500 / 93,750 for eFuse
values 0–3. For the added timer ticks round the quotient up. The harness checks
readback and waits for the calibrated deadline plus CDC reattach time.
[H2 bench configuration](../../port/espressif/esp/src/hal/sleep_h2.zig#L38)
[TRM §§9.8, 12.2.2][trm] [IDF C3 RWDT LL][rwdt-ll]

In the recovery case the bench-only entry writes a tagged run token and
`request_pending` breadcrumb to RTC FAST memory and fences it immediately
before `SLEEP_EN`, after all refusal checks. Leave GPIO inactive and omit the
timer. The host observes VDD_SPI off once on the same attempt, which distinguishes
accepted entry from a stall between publishing the breadcrumb and power-down.
Use only rail state, with no edge timing or current measurement. On next boot
require the breadcrumb, matching token, RWDT system reset, empty wake and the
expected SPI image. Missing breadcrumb or rail-off state fails this case.
This bench record is separate from the HAL hold record and is checked for its
tag and token even on RWDT system reset. [TRM §§6.1, 9.3.1, 9.6][trm]

The asserted mode 1 bench request also drives its selected RTC wake pad after
publishing the breadcrumb. The external driver stays High-Z. Wake preparation
already routes the GPIO matrix output and enables the pad input. The bench
handoff uses the interrupt mask already applied during pad preparation,
stages a push-pull active level, releases that pad's hold and allows the
configured GPIO settling interval before setting `SLEEP_EN`. The RTC detector
still sees the pad and the enabled deep reject path handles that active level.
On reject the HAL snapshots diagnostics and disarms the request and detector.
Its bench handoff disables the injected output and restores the latch and pad
driver setting before the common HAL rollback restores routing, IO MUX, output
enable and holds. The common rollback restores digital interrupt state for
all selected pads. The example verifies the configuration readbacks before its deferred
watchdog and boot override cleanup. [TRM v1.4 §§5.5.2, 5.9–5.11, 9.4.3–9.4.4
and registers 5.12, 5.14, 9.24 and 9.60][trm]

### Floating high-level wake input

The high-level cases entered deep sleep with an externally driven low level.
With the stimulus released on GPIO4, and again with GPIO5 unwired, asserted
mode 1 returned `Rejected` before the request breadcrumb. The leading
hypothesis is that the normal input stays high with the weak pull-down. A
ROM-download observation showed GPIO5 high with the pull-down bit set, but
it only measured a digital read in ROM state. A board load, pad state, or an
input-path effect could produce that result. The root cause requires the
application-mode probe and a repeat of asserted mode 1.

The latest Espressif English TRM checked was v1.4. Datasheet v2.5 Table 2-1
lists input enable and no default weak pull for GPIO4/MTMS and GPIO5/MTDI,
as for the GPIO3 control. The eFuse-dependent JTAG pull-up footnote is for
MTCK. Table 2-4 lists JTAG as function 0 on GPIO4/5 and GPIO as function 1.
The HAL selects function 1, enables input, disables output at the GPIO
matrix and sets both active pull fields explicitly. A previous pull-up or
JTAG mux setting should be overwritten unless the pad is held or its
configuration fails to take effect. The raw IO MUX readback identifies
what was written, while the logic sample shows what the input sees.
[Datasheet Tables 2-1, 2-4 and 5-4][data] [TRM §§5.4.4, 5.5.2, 5.9,
5.12, 5.15.2][trm]

ESP-IDF v6.1.1 replaced `esp_deep_sleep_enable_gpio_wakeup` with
`esp_sleep_enable_gpio_wakeup_on_hp_periph_powerdown`. Its high-level path
also clears the active pull-up, sets the active pull-down when internal
resistors are enabled, holds the pad and clears RTC wake status. Its C3
pull helpers use the same IO MUX bits and its level helper reads GPIO_IN.
The startup isolation routine sets sleep direction and pulls and can
enable sleep selection globally. The wake registration path disables sleep
selection for the wake pad under that same configuration. The HAL clears
SLP_SEL explicitly. TRM §5.8 describes selection of the sleep pull fields
in light sleep and provides no basis for those fields overriding the
active pull before a deep-sleep request.
[IDF 6.0 migration guide][gpio-migration] [IDF v6.1.1 sleep_modes.c:2254–2334][gpio-config-v6]
[IDF v6.1.1 C3 gpio_ll.h:48–92][gpio-pulls-v6]
[IDF v6.1.1 C3 gpio_ll.h:325–338][gpio-level-v6]
[IDF v6.1.1 C3 io_mux_reg.h:18–56][iomux-v6]
[IDF v6.1.1 sleep_gpio.c:123–130][isolation-profile]
[IDF v6.1.1 sleep_gpio.c:170–199,413–418][isolation-switch-v6]
[IDF v6.1.1 gpio.c:1064–1089][gpio-register-v6] [TRM §5.8][trm]

A refusal records its check and both the live GPIO and RTC status bitmaps
before rollback. For `post_arm` and `final_gpio`, `levels` and
`last_levels` are the two GPIO_IN reads bracketing `gpio_status`. The other
stages have one level sample. The pre-arm and admission status reads are
diagnostic snapshots. Only a selected status bit or an active level can
fail the bracketed checks. The bench appends these fields and the FSM
reject and raw interrupt bits to the `FAIL` line when it has a refusal.

Flash `selftest_sleep_c3_deep_pad_probe` as an image-boot example, boot the
application and send `?` on USB CDC with GPIO3, GPIO4 and GPIO5 disconnected.
For each pin the image applies the HAL pad configuration with pull-down
from the state inherited at boot, then pull-up, then a direct switch back
to pull-down, and finally no pull. It restores the original pad
configuration after the full sequence. The first down trial and the down
trial after pull-up distinguish a persistent bias from behavior that
depends on the previous level.

The image reports initial state and nominal 0 µs, 10 µs, 1 ms, 10 ms and
100 ms disarmed samples for every step. Each step also samples immediately
and 1 ms after the normal hold and arm sequence. The detector is disarmed
and the hold released before changing the pull, with the current pull
left in place until the next IO MUX write. Output is emitted after the
sequence. The single SELFTEST verdict checks the mux and pull readbacks
for each step and the final GPIO_IN level for each biased step. The
no-pull step checks that both pulls are off and reports the level without
scoring its polarity. Armed samples are diagnostic. Use the asserted
image for the original arming time and final entry checks.

| Hypothesis | Probe and refusal signature |
|---|---|
| Residual pull-up, mux or sleep-select setting | The initial value may differ across pins or boots. A readback with WPU still set, WPD clear, SLP_SEL set or the wrong mux function after pull-down configuration points to ineffective configuration. A selected pad hold or global hold can block admission before any pad write. [TRM §§5.8–5.10, register 9.30][trm] |
| Slow settling from charge or external loading | Correct IO MUX with input high at early pull-down samples and low later, or the reverse on pull-up. A high bit around the configured settle budget can explain `pre_arm_level`. Persistent high through the last sample suggests bias, an ineffective pull or a sensing problem. If the first pull-down works and only the direct transition from pull-up fails, the level depends on pad history. A GPIO3 pass with GPIO4/5 failures narrows the difference to the pads or their loads. [Datasheet Table 5-4][data] |
| RTC filter, stale or newly latched wake | Inactive digital samples with the selected RTC status bit after arming show a status-only path. Compare the disarmed and armed samples and the original `post_arm` or `final_gpio` refusal. The HAL clears status with selection disabled immediately before enabling it. A latch that appears after arming may record a transient between digital reads. The TRM describes the filter enable and status register without specifying an arm-to-valid-status delay. [TRM registers 9.23 and 9.60][trm] [IDF v6.1.1 C3 gpio_ll.h:728–738][gpio-ll] |
| Live level read or hold interaction | GPIO_IN is the documented live input with FUN_IE set. An unexpected GPIO_IN bit with correct IO MUX in the disarmed trace directs attention to the pad or the digital input path. Compare against pad voltage to distinguish them. Correct disarmed levels followed by a level change only on arm implicate hold or arming, and `post_arm` distinguishes a live level from RTC status alone. [TRM §§5.4.4, 5.9–5.10 and register 9.60][trm] |
| Admission or later entry work | A passing pad probe with `admission` on the original attempt directs attention to config validation, clock and USB consent, or the hold and watchdog ownership checks. GPIO0/1 crystal ownership cannot affect GPIO3–5. A clean arming trace with `final_gpio` on the original attempt localizes the refusal to a later live sample or RTC latch, after power setup. [TRM §§4.6, 5.9–5.10, 6.2, 9.3.2 and registers 9.30, 9.51–9.52][trm] |

Store the independently requested timer interval and `Diagnostics` in the
retained test record. On the first application statement after HAL startup
read `rtc_ticks()`. Require the saved actual compare readback to equal
`timer_entry_ticks +% requested_ticks` as a u48. Require the unsigned wrapping
difference between the boot sample and that same entry snapshot to be at least
`requested_ticks` and less than `requested_ticks + 150_000`, plus a deep reset
with timer-only cause. The slack covers RTC wake and flash/application startup.
Seed MAIN_TIMER on the re-arm run with a real earlier alarm while wake and
interrupt delivery are masked. Apply the same target, elapsed time and cause
assertions to the new request. Read back the boot override after restart and
verify the installed flash image's identification and the matching retained run
token. A ROM download session or missing application report fails.

GPIO cases use one free RTC pad such as GPIO4. A Pico 2 W can drive the level
with a common ground. Keep the pin inactive at entry and assert it after the
expected start of sleep. Timer cases need no stimulus wiring. The refusals
case needs GPIO4 inactive, so drive a wired stimulus low for it. Keep the boot
straps valid. [Datasheet §§2, 3, 4.1.3.5][data]

| Case | Proof required | Expected terminal line |
| --- | --- | --- |
| Timer only | Cold boot reports empty wake. Seed forced-download before each entry with valid SPI straps. Require exact compare, elapsed bounds, timer-only deep reset, override clear, and the installed SPI application report. Send the next token from the timer-woken boot to verify re-entry. | `SELFTEST sleep_c3_deep_timer DONE pass=1 fail=0` |
| GPIO high | GPIO-only arm with internal pull-down, verify inactive before entry, drive GPIO4 high after detach, verify deep reset, GPIO only and bit 4. Confirm the pad can be reconfigured on boot. | `SELFTEST sleep_c3_deep_gpio_high DONE pass=1 fail=0` |
| GPIO low | GPIO-only arm with internal pull-up, drive GPIO4 low after detach, verify deep reset, GPIO only and bit 4. Repeat with externally driven inactive/active levels and internal pulls off. | `SELFTEST sleep_c3_deep_gpio_low DONE pass=1 fail=0` |
| Multiple GPIOs and combined sources | Arm GPIO3 and GPIO4, one per polarity, with a long timer. Drive GPIO4 and GPIO3 in separate boots with one stimulus lead, verifying the selected bit and no timer each time. On another run leave both inactive and require timer only. Host decode tests exercise both cause bits together without requiring simultaneous capture on the bench. | `SELFTEST sleep_c3_deep_multi DONE pass=1 fail=0` |
| Retained data | Seed the counter with a nonzero value before first entry so a cleared word fails on the first wake. Across consecutive timer wakes check the application canary and the saved pre-sleep counter, then increment the counter after each verified wake. Check an ordinary BSS sentinel has reset. Power cycle, send a status query and require a passing tokenless cold-initialization verdict. | `SELFTEST sleep_c3_deep_retain DONE pass=1 fail=0` |
| Asserted GPIO | In mode 0, seed forced-download and hold GPIO4 active externally. Require in-place `Rejected`, a `pre_arm_level` sample with GPIO4 active, and zero hardware reject diagnostics. In mode 1, leave the stimulus as an input and arm GPIO3 for a low level with the internal pull-up, which holds it inactive. The C3 drives GPIO3 low at the bench handoff. Require same-boot `Rejected`, the matching request breadcrumb, GPIO reject cause and raw reject set. Both modes require restored clocks, pads including GPIO output state, and USB configuration, with unchanged bench watchdog configuration and the incoming boot override. | `SELFTEST sleep_c3_deep_asserted DONE pass=1 fail=0` |
| Admission refusals | Drive the GPIO4 stimulus low for the run; the pre-held pad check needs GPIO4 inactive. The image exercises zero/half-range timer, invalid pin, empty/out-of-range/overlapping masks, both GPIO forms, both settle bounds, missing GPIO0/1 declaration, no source, enabled USB without consent, a pre-held wake pad and an incompatible caller watchdog. Each must be refused at admission with active configuration unchanged. Host tests cover the 32 kHz ownership bits, non-RC_SLOW, unsupported CPU clock with RC_SLOW, enabled or latched autohold, digital or RTC force-hold and held flash pad through the same production predicates. | `SELFTEST sleep_c3_deep_refusals DONE pass=1 fail=0` |
| Expired compare and re-arm | Clear only the bench watchdog's `WDT_EN`, relock writes and verify that it is disabled with the remaining `WDTCONFIG0` settings intact. Request one tick and require production `TimerExpired` with `WDTCONFIG0`, `WDTCONFIG1` and `WDTWPROTECT` unchanged before re-arming the bench watchdog. Repeat the request with the bench watchdog armed. Then seed stale MAIN_TIMER and run a new timer attempt. Require exact compare readback, the bounded elapsed interval and timer-only wake. | `SELFTEST sleep_c3_deep_expired DONE pass=1 fail=0` |
| RWDT recovery | Keep GPIO-only wake inactive. Require matching retained request breadcrumb and rail-off state on this attempt, followed by the installed SPI image, `.rtc_watchdog`, empty wake and one verdict. | `SELFTEST sleep_c3_deep_recovery DONE pass=1 fail=0` |
| Pad settling | Start with the selected pad driven active, then release it to the inactive pull with a load within the declared settle budget. Require successful entry and wake from a later assertion. A pad held active through settling must return `Rejected` with the selected pad active in the `pre_arm_level` sample and zero hardware reject diagnostics. | `SELFTEST sleep_c3_deep_pad_settle DONE pass=1 fail=0` |
| USB restart | Flush a token before entry, observe host detach for the sleep interval, reopen on reboot and read matching boot result from the fresh logger. Exercise the active-USB refusal and consent in separate attempts. | `SELFTEST sleep_c3_deep_usb DONE pass=1 fail=0` |

Current measurement is deferred. Datasheet v2.5 §5.6 Table 5-9 gives **5 µA
typical** for deep sleep with the RTC timer plus memory and **130 µA typical** for
light sleep with VDD_SPI and Wi-Fi off and GPIOs high-impedance. The C3's existing
light implementation keeps additional domains up, so its current need not match
that light-sleep condition. The GPIO deep profile targets the same low-current class
with inactive inputs and no opposing pulls. The figures describe the chip under the listed modes, excluding board
regulators, external loads and test wiring. [Datasheet §5.6][data]

## Open questions

- Does the qualified bootloader preserve RTC data and the raw latches through flash
  boot with STORE6 cleared? The timer, GPIO and retention cases settle ROM handoff.
- Does RTC rejection preserve the active flash/USB path under a boundary assertion?
  The asserted-level case requires both the software refusal and a hardware reject
  with GPIO reject cause and restored active state.
- Does the bench watchdog recover a GPIO-only attempt? The recovery case verifies
  accepted entry, RTC system reset and SPI application boot. Host register tests check that an
  ambiguous active request parks without modifying the watchdog.
- Does the board meet the timer slack and pad settle budgets?
  The timer, re-arm and pad-settle cases qualify those limits.
- Does the ECO2 high-temperature bias workaround retain memory through the operating
  range on older silicon? Run the retention and GPIO cases on ECO2 and newer devices
  at the datasheet's temperature limits before claiming that hardware coverage.

[trm]: https://documentation.espressif.com/esp32-c3_technical_reference_manual_en.pdf
[data]: https://documentation.espressif.com/esp32-c3_datasheet_en.pdf
[errata]: https://docs.espressif.com/projects/esp-chip-errata/en/latest/esp32c3/02-errata-summary/index.html
[idf]: https://github.com/espressif/esp-idf/tree/v6.1.1
[reset-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_system/port/soc/esp32c3/reset_reason.c#L16-L71
[wake-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_modes.c#L2540-L2572
[gpio-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/soc/esp32c3/include/soc/soc_caps.h#L170-L259
[c3-init]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/port/esp32c3/rtc_sleep.c#L178-L268
[c3-bias]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/port/esp32c3/rtc_sleep.c#L64-L125
[flash-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_modes.c#L817-L887
[request-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/port/esp32c3/rtc_sleep.c#L273-L382
[isolation-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_gpio.c#L287-L410
[usb-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_console.c#L17-L50
[wdt-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/Kconfig#L272-L299
[boot-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_gpio.c#L382-L410
[mem-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_system/ld/esp32c3/memory.ld.in#L82-L129
[stub-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/docs/en/api-guides/deep-sleep-stub.rst#L15-L64
[migration]: https://github.com/espressif/esp-idf/blob/v6.1.1/docs/en/migration-guides/release-6.x/6.0/system.rst#L115-L146
[sleep-header]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/include/esp_sleep.h
[gpio-prepare]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_modes.c#L2246-L2331
[gpio-ll]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hal_gpio/esp32c3/include/hal/gpio_ll.h#L728-L738
[clk-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/port/esp32c3/rtc_clk.c#L315-L346
[rail-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_modes.c#L1278-L1288
[timer-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hal_rtc_timer/esp32c3/include/hal/rtc_timer_ll.h#L24-L46
[try-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_modes.c#L1344-L1355
[rtc-ll]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hal_pmu/esp32c3/include/hal/rtc_cntl_ll.h#L18-L72
[isolation-profile]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_gpio.c#L122-L169
[usb-caller]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_modes.c#L610-L624
[wdt-prepare]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_modes.c#L737-L758
[dedicated-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/include/esp_private/sleep_gpio.h#L48-L66
[rwdt-ll]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hal_wdt/esp32c3/include/hal/rwdt_ll.h#L92-L128
[rwdt-efuse]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/hal/esp32c3/include/hal/efuse_ll.h#L27-L32
[sdio-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/soc/esp32c3/register/soc/rtc_cntl_reg.h#L1107-L1153
[sub-mode]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/include/esp_private/esp_sleep_internal.h#L22-L74
[xtal-pad-src]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/port/esp32c3/rtc_clk.c#L43-L64
[wdt-entry]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_modes.c#L1239-L1274
[wdt-exit]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_modes.c#L1305-L1325
[wdt-pause]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/port/esp32c3/rtc_sleep.c#L245-L250
[gpio-header]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_driver_gpio/include/driver/gpio.h
[rtc-io-header]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_driver_gpio/include/driver/rtc_io.h
[wdt-init]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hal_wdt/wdt_hal_iram.c#L37-L61
[c3-rc-select]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/port/esp32c3/rtc_clk.c#L137-L143
[c3-rc-slow]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/soc/esp32c3/include/soc/clk_tree_defs.h#L40

[gpio-migration]: https://github.com/espressif/esp-idf/blob/v6.1.1/docs/en/migration-guides/release-6.x/6.0/system.rst#L119
[gpio-config-v6]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_modes.c#L2254-L2334
[gpio-pulls-v6]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hal_gpio/esp32c3/include/hal/gpio_ll.h#L48-L92
[gpio-level-v6]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hal_gpio/esp32c3/include/hal/gpio_ll.h#L325-L338
[iomux-v6]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/soc/esp32c3/register/soc/io_mux_reg.h#L18-L56
[gpio-register-v6]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_driver_gpio/src/gpio.c#L1064-L1089
[isolation-switch-v6]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/sleep_gpio.c#L170-L199
