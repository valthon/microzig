# RP2xxx sleep, dormant and POWMAN low power

Covers: port/raspberrypi/rp2xxx/src/hal.zig, port/raspberrypi/rp2xxx/src/hal/low_power.zig, port/raspberrypi/rp2xxx/src/hal/clocks.zig, port/raspberrypi/rp2xxx/src/hal/clocks/, port/raspberrypi/rp2xxx/src/hal/pll.zig, port/raspberrypi/rp2xxx/src/hal/resets.zig, port/raspberrypi/rp2xxx/src/hal/always_on_timer.zig, port/raspberrypi/rp2xxx/src/hal/rtc.zig, port/raspberrypi/rp2xxx/src/hal/gpio.zig, port/raspberrypi/rp2xxx/src/hal/multicore.zig, port/raspberrypi/rp2xxx/src/hal/time.zig, port/raspberrypi/rp2xxx/src/hal/system_timer.zig, port/raspberrypi/rp2xxx/src/hal/watchdog.zig, port/raspberrypi/rp2xxx/src/hal/uart.zig, port/raspberrypi/rp2xxx/src/hal/usb.zig, port/raspberrypi/rp2xxx/src/hal/dma.zig, port/raspberrypi/rp2xxx/ld/rp2350/, port/raspberrypi/rp2xxx/tools/pio-hwtest/

Status: implemented. The self-test passes on a Pico 2 W (Arm and RISC-V) and a XIAO RP2040.
Datasheets: RP2040 Datasheet and RP2350 Datasheet (current
Raspberry Pi releases), cited as "2040 §x" and "2350 §x". SDK: pico-sdk 2.3.1
`src/rp2_common/pico_low_power/low_power.c` (cited `low_power.c:N`) and
`hardware_powman/powman.c` (cited `powman.c:N`). A statement marked *hypothesis* is not in a
datasheet; the self-test case named with it settles it.

## Purpose

`hal.low_power` lets firmware stop the clocks of an RP2040 or RP2350 and wake on a timer or a
GPIO: SLEEP (processors in WFI, clocks gated per `SLEEP_EN`), DORMANT (oscillators stopped by a
DORMANT write), and on RP2350 the POWMAN P1 states, which power the switched core down so the chip
restarts on wake. After SLEEP and DORMANT the call returns with clocks restored; after P1 the boot
reports why it woke and whether retained data survived. It does not detach USB, flush other
drivers, stop core 1 or pick pins for the application: it checks that those owners are idle and
returns `Busy` otherwise.

The HAL owns every wake source and every wake line it uses for the duration of a call. It does not
share them with application configuration and does not try to preserve or reason about it: where
the application has configured something the call would use, or something outside the request
that could end the mode, Check refuses with a named error before any write (section "Wake
ownership"). Restore undoes exactly the changes Prepare recorded and nothing else.

The clock tree, the RTC and the AON timer are admitted by an allow-list: Check accepts only a
configuration that the HAL itself applied and recorded, and whose registers still match that
record. Anything else, including a configuration that would work, is refused with
`UnsupportedConfig` (section "Admitted configurations"). Validating configurations the
application built another way is not attempted in this version (open question 20).

## Code map

- `hal/low_power.zig:sleep(wake, opts)`: SLEEP until a wake source fires; both chips.
- `hal/low_power.zig:dormant(wake, source, opts)`: DORMANT on `source` (table "Dormant sources"),
  then re-applies `opts.clocks` (default `hal.clock_config`); returns the slept time when a running
  RTC or AON timer measured it. On RP2350, continuous AON counting through
  `.xosc` or `.rosc` DORMANT is a hypothesis, including with GPIO-only wake (OQ13).
- `hal/low_power.zig:power_down(domains, wake, opts)`: RP2350 only; does not return on success.
- `hal/low_power.zig:retry_restore()`: re-runs the Restore entries a `Timeout` left undone.
- `hal/low_power.zig:wake_reason()`: RP2350 only; the boot-captured record of the last P1 exit.
- `hal/low_power.zig:capture_boot_evidence()`: RP2350 only; called once from `hal.zig:init_sequence`
  before it disables the watchdog or applies clocks.
- `hal/low_power.zig:persistent`: RP2350 only; a variable in section `.powman_persistent`.
- `hal/low_power_plan.zig`: the pure decisions (ownership checks over a register snapshot, the RTC
  calendar arithmetic, the Restore record) that the host tests run on.
- `ld/rp2350/arm_sections.ld`, `ld/rp2350/riscv_sections.ld`: new `.powman_persistent (NOLOAD)`
  output section in region `ram1` (SRAM8), with an address assert.
- `hal/multicore.zig`: new `park()` (called on core 1), `unpark()` (core 0) and `core1_state`.
- `cpus/hazard3.zig:executing_isr` reads `MEICONTEXT.PREEMPT` so custom external vectors and the
  default IRQ dispatcher use the same context check (RP2350 §3.8.6.1, Table 432).
- `hal/watchdog.zig`: on RP2040 records the system TIMER time of every `LOAD` write (`apply`,
  `update`) and of every enable and disable, and `remaining_us()` returns the load minus the
  TIMER time spent enabled since the last `LOAD` write (host test `watchdog remaining across
  disable`). RP2040 `CTRL.TIME` is not a reliable remaining-time counter (SDK
  `hardware/watchdog.h`). `system_timer.write`, changes to `set_paused` state, and HAL reset
  operations that assert or release TIMER (RP2040 §2.14) invalidate earlier records. Redundant
  assertions and releases preserve the timing generation. The estimate reports zero until a new
  `LOAD` is recorded with TIMER running (D6). RP2350 reads `CTRL.TIME`.
- `hal/clocks.zig` (`config.Global.apply`, `apply_bounded`, `start_ticks`): keep the clock
  record; `hal.zig:init_sequence` keeps the boot record (table "Records").
- `hal/rtc.zig`: keeps the RTC record; its setters bound their waits from the clock record's
  clk_rtc (rule C2).
- `hal/always_on_timer.zig`: keeps the AON record, one per chip, whichever `Timer` instance
  calls the setter or boot restores the saved software divider record after P1 (rule C3).
- `hal/low_power.zig`: RP2350 AON dormant admission requires `.lposc` (OQ13).
- `hal/gpio.zig`: internal helpers over the `PROC0_INTEx` and `DORMANT_WAKE_INTEx` nibbles of one
  pin, used by `low_power` only. There is no public dormant-wake setter: a dormant enable the
  application sets is a foreign wake source (rule O3).
- `hal/always_on_timer.zig`, `hal/rtc.zig`, `hal/system_timer.zig`: the timer wake sources;
  `always_on_timer.zig` gets the fixes listed under "Prerequisite fixes".
- `clocks/common.zig`, `clocks/rp2040.zig`, `clocks/rp2350.zig`, `pll.zig`, `resets.zig`,
  `rtc.zig`: the polls listed under "Bounded waits" gain bounds.
- `tools/pio-hwtest/pio_hwtest.py`: reopen the serial port after re-enumeration using the
  board's USB serial identity. Validate the XOSC witness handshake and join both reports.

### Public API and availability

| Item | RP2040 | RP2350 Arm | RP2350 RISC-V |
| --- | --- | --- | --- |
| `sleep` with `.system_timer`, `.gpio`, `.any_irq` | yes | yes | yes |
| `sleep` with `.rtc_alarm` | yes | `@compileError` (use `.aon_alarm`) | `@compileError` |
| `sleep` with `.aon_alarm` | `@compileError` (use `.rtc_alarm`) | yes | yes |
| `dormant` source `.xosc`, `.rosc` | yes, wake `.gpio`; `.rtc_alarm` is a `@compileError` (clk_rtc stops) | `.gpio`; AON alarm on XOSC refuted on Pico 2 W (OQ13) | same |
| `opts.clocks` partial (`ref` or `sys` null, as `preset.output_to_gpio` returns), with a GPIN source, a divided clk_ref, or `input.freq` not derived from the config (rule C0) | `@compileError` | same | same |
| `dormant` source `.xosc_for_rtc` | yes, wake `.gpio`, `.rtc_alarm` | `@compileError` | `@compileError` |
| `dormant` source `.lposc` | `@compileError` | yes, wake `.gpio`, `.aon_alarm` | yes, same |
| `dormant` with `.system_timer` or `.any_irq` | `@compileError` (no clock) | same | same |
| `power_down`, `wake_reason`, `persistent` | `@compileError` | yes | yes |
| any `low_power` item, image with `image_def_exe_security = .non_secure` | n/a | `@compileError` | n/a |

The last row: every POWMAN register except the AON timer's is Secure-only, and the timer's are
writable from Non-secure only with `TIMER.NONSEC_WRITE` (2350 Table 544 bit 0, §12.10.1);
`PWRUP_ON_ALARM` is Secure-only (2350 §12.10.4). RISC-V machine mode counts as Secure. The option
lives at `hal.bootmeta.image_def_exe_security` (`hal.zig:62`, default `.secure`).

`Wake` is a set (several sources at once). The RTC wake takes a full date and time (year, month,
day, hour, minute, second); every field is matched and the day of the week is not. Dormant wake
sampling reads latched GPIO edges before live levels (RP2040 §2.19.3, RP2350 §9.5). If no source
is visible after oscillator restart, an armed GPIO route reports `gpio_unknown` with a zero
pin mask. In the absence of an armed GPIO route that return reports `unknown`.

Errors, all returned by Check before any write unless the row says otherwise:

| Error | Meaning |
| --- | --- |
| `NoWakeSource` | empty wake set |
| `Busy` | an owner is live (core 1, DMA, USB, UART), a transaction is running or failed, or the caller is an ISR |
| `InvalidPin` | pin not usable for the requested wake (P1: not a PWRUP-capable pin or more than 4); `opts.isolate_pins` names a wake pin |
| `WakePinUnusable` | a wake pin's pad has input disabled (`IE` = 0) or, on RP2350, is isolated (`ISO` = 1); the HAL does not change wake pads (rule O4) |
| `WakeSourceOwned` | a wake source, wake line or wake pin the call needs is configured by the application, or an armed source outside the request could end the mode (rules O1-O3) |
| `WakeIrqForced` | a software force on a wake line or wake route: peripheral `INTF`, IO `PROC0_INTF`/`DORMANT_WAKE_INTF`, Hazard3 `MEIFA` (rule O5) |
| `WakeIrqPending` | the CPU pending bit of a wake line is already set (Arm `ISPR`); SysTick pending with `TICKINT` = 0; or, for a wake set without `.any_irq`, SysTick or PendSV is already pending (rule O5) |
| `WatchdogConflict` | the watchdog is enabled and the call cannot bound its sleep in the watchdog's time base (rules D1-D8) |
| `UnsupportedConfig` | the clock tree, the RTC or the AON timer setup is not one the HAL applied and recorded, or a register no longer matches the record: no record, `opts.clocks` is not the recorded config (a partial config applied on top, such as `preset.output_to_gpio`'s, replaces the record), a live field differs, an RTC record mid-transition, `FORCE_NOTLEAPYEAR` set, an AON GPIO time reference (rules C1-C3) |
| `WakeSourceStopped` | a requested timer cannot fire (rule W1) |
| `InvalidDeadline` | an RTC target the RTC cannot match: a field out of range, or a date that does not exist under the RTC's leap rule (rule W4) |
| `DeadlineTooClose` | the deadline is inside the source's minimum lead, or passed while arming (from Prepare) |
| `DeadlineTooFar` | system TIMER deadline 2^31 µs or more ahead |
| `Rejected` | POWMAN `REQ_IGNORED` or `BAD_SW_REQ` without `PWRUP_WHILE_WAITING`, read after the original request and before any cancel write, or an invalid state for the current P0 state |
| `Woken` | `power_down` only: a wake aborted the request in `WAITING` (`PWRUP_WHILE_WAITING` set); the call returns in place. This result is effectively unreachable in the observed Hazard3 path. |
| `Timeout` | a bounded hardware wait expired; from Restore this leaves `restore_failed`. After a P1 request without an abort bit, return only if the cancellation has been confirmed. P1-commit never returns. |

## Invariants

- One transaction at a time, from core 0, in thread context. The `phase` variable moves from
  `active` to `check` by compare-and-swap; any other value makes the call return `Busy`. A caller
  that is an ISR gets `Busy` on Arm when `IPSR != 0`, or in a Hazard3 external handler when
  `MEICONTEXT.PREEMPT != 0` (RP2350 §3.8.6.1). The interrupt mask does not indicate ISR context.
  Hazard3 timer, software and exception vectors do not set this external interrupt context.
- Core 1 is `.parked` (`multicore.park()`) or still in the bootrom wait (never launched);
  `.running` or `.unparking` → `Busy`. For `power_down` the bootrom wait is accepted
  only once the self-test case "P1, core 1 never launched" passes; until then it is `Busy` (open
  question 9).
- Exclusive wake ownership. Every wake source the call arms (an alarm, a PWRUP slot, a pin's
  event enable) and every CPU line it enables (table "Wake interrupt lines") is the HAL's alone
  from Prepare to Restore. Check refuses (rules O1-O5) instead of sharing, preserving, inheriting,
  replaying or clearing application state: no application alarm, pin enable, peripheral enable,
  force or pending bit is ever on a line the HAL uses, so the HAL never decides on the
  application's behalf whether one of its events was a wake.
- `.any_irq` adds the application's own enabled interrupts as wake events and nothing else. It
  never makes an alarm or pin the application configured a HAL wake source (O1 refuses an armed
  RTC or AON alarm in every call), and the HAL neither clears, sets nor replays the pending or
  enable state of an application line. When a WFI return has no HAL source raw-pending, the HAL
  reports `.any_irq` only if some application line is enabled and pending; it makes no claim about
  which line or why.
- Entry saves the caller's mask (PRIMASK on Arm, `mstatus.MIE` on Hazard3) and masks; every exit
  path writes the saved value back, so a caller that had interrupts off gets them back off.
  Masked WFI still wakes on an enabled pending interrupt (Armv6-M and Armv8-M ARM, WFI wake-up
  events; Hazard3 `wfi` ignores `mstatus.MIE`, 2350 §3.8.1.23). For a wake set without `.any_irq`
  Prepare records and disables every enabled line that is not a HAL wake line: NVIC `ISER` (Arm)
  or `MEIEA` (Hazard3), and the core-local sources (Arm SysTick `TICKINT`; Hazard3 `mie.MTIE`,
  `mie.MSIE`). A pending bit on a line it disabled stays set and untouched, and its handler runs
  once Restore re-enables the line and the caller's interrupts are on. Arm PendSV cannot be
  disabled and a SysTick already pending ends WFI whatever `TICKINT` holds, so either one pending
  at entry is `WakeIrqPending` (O5), read from `ICSR.PENDSTSET`. `TICKINT` is exposed only in
  SysTick `CTRL` (`SYST_CSR`), and reading that register clears `COUNTFLAG` (2040 Table 89, 2350
  Table 195), so on Arm Check reads `CTRL` exactly once in every call, `.any_irq` included, and
  hands the value to Prepare. For a wake set without `.any_irq` Prepare records it and writes it
  back with `TICKINT` = 0; Restore writes the recorded value without reading `CTRL` again
  (`COUNTFLAG` is read-only, so the write leaves it alone). A wake set with `.any_irq` writes
  SysTick nothing; it uses the value read to refuse `PENDSTSET` = 1 with `TICKINT` = 0 (a pending
  SysTick that ends WFI and that no handler will take, O5), and to count `PENDSTSET` with
  `TICKINT` = 1 as an application wake. The one read is a stated contract of every entry point,
  refused calls included: an application that polls `COUNTFLAG` across a call loses one
  count-to-zero indication. No RP2xxx code in this tree reads `COUNTFLAG`.
- On Hazard3 the HAL sets `mie.MEIE` to let its own lines end `wfi`, and with `MEIE` set any line
  enabled in `MEIEA` can end it too. Prepare therefore records `mie` before writing it. With
  `.any_irq` and the recorded `MEIE` = 0, the application's external lines were masked by the
  caller, so Prepare records and disables every `MEIEA` line that is not a HAL wake line, as for
  a wake set without `.any_irq`, and only the core-local lines enabled in the recorded `mie` can
  be application wakes. Every `.any_irq` test of an application line (`MEIPA & MEIEA`,
  `mip & mie`) uses the recorded `mie`, never the live one (host test `any_irq with meie clear
  at entry disables application lines`).
- Prepare then arms each HAL source, enables the HAL wake lines (and on Hazard3 sets `mie.MEIE`,
  recorded), re-checks every armed source's raw status, and only then executes WFI. Because Check
  refused any pending or forced wake line (O5), no stale pending bit can end the first WFI.
- A WFI return with no HAL source raw-pending acknowledges the CPU pending bit of each HAL wake
  line (Arm `ICPR`; on Hazard3 `MEIPA` follows the source and needs nothing), re-reads the raw
  status, and executes WFI again, unless `.any_irq` is set and an application line is enabled and
  pending (Arm `ISPR & ISER` outside the HAL lines, `ICSR.PENDSTSET` with the `TICKINT` read at
  Check, `ICSR.PENDSVSET`; Hazard3 `MEIPA & MEIEA` outside the HAL lines, `mip & mie`, both with
  the recorded `mie`). A GPIO level that
  deasserted after waking WFI leaves only its Arm `ISPR` bit, which this clears, so it cannot keep
  WFI returning. Clearing the pending bit of a HAL line is safe because no other source is on it.
  This answers both the lost wake (the pico-sdk loop `while (!event) __wfi();` runs unmasked) and
  the spin a pending interrupt would cause while masked.
- Restore runs the Restore record (section "Restore record") and nothing else. A wake latch is
  cleared at its source (W1C or enable cleared), then the CPU pending bit of its line (Arm `ICPR`),
  then the enables are restored, then the caller's saved mask is written back. The same order
  holds on every path that ends a wait: Restore, the P1 abort (step 4 below) and `multicore.park`.
  The HAL's own wake therefore never reaches an application handler or the default
  `@panic("unhandled interrupt")` (`core/src/interrupt.zig:71`).
- `SLEEP_EN0/1`, `SCB.SCR.SLEEPDEEP` (Arm), `SLEEPCTRL.WICENREQ` (Secure Cortex-M33, RP2350
  §3.7.5.1) and `MSLEEP` (Hazard3) are recorded before entry and restored on every exit path,
  errors after Check included. Masked WFI transactions on Cortex-M33 request NVIC wake and
  bound the wait for `WICENACK` to clear before WFI.
- Every timer wake is checked twice: before any write (rules W1 and W4, the source can fire and
  the target exists) and after the last clock change, just before WFI or the DORMANT write (rules
  W2 and W3, the deadline is still ahead by the minimum lead).
- Clocks are restored by re-applying the comptime `opts.clocks`, which Check has found to be the
  recorded configuration with every register still matching it (rule C1, `UnsupportedConfig`).
  The re-apply records it again.
- W1C bits are cleared by writing only that bit, never by a read-modify-write of the register that
  holds them (NO_SLOP §2.1). In this design they are `POWMAN.TIMER.ALARM` (bit 6),
  `POWMAN.STATE.PWRUP_WHILE_WAITING` (bit 9) and `STATE.REQ_IGNORED` (bit 8), `PWRUPx.STATUS`
  (bit 9), `POWMAN.INTR.VREG_OUTPUT_LOW` (bit 0; `INTR` bits 1-3 are read-only, Table 556), the
  system TIMER `INTR` alarm bits, and the IO_BANK0 `INTR` edge bits. Protected POWMAN writes carry
  the `0x5afe` password in bits 31:16; single-bit changes to protected registers use the SET/CLR
  aliases with the password, as the SDK's `powman_set_bits`/`powman_clear_bits` do. POWMAN
  registers after offset `0xac`, including the scratch, boot and interrupt registers, are
  unprotected and keep their full data width (2350 §6.4).
- Raw wake evidence is read before any latch is cleared, and at boot before `init_sequence`
  changes POWMAN, the AON timer or the watchdog.
- Hardware waits use the limits in "Bounded waits". The exceptions are a committed P1
  transition, which waits for power loss, and an unresolved P1 cancellation once its
  read bound expires. The latter continues read-only observation with wakes armed
  because returning could resume the application just before losing power. D1 requires
  the watchdog off. If POWMAN never resolves or completes the transition, external
  reset is the only recovery.
- The HAL owns `POWMAN.SCRATCH6`, `SCRATCH7` and `BOOT0..3`; `SCRATCH0..5` belong to the
  application. Two registers because the record and the entry time do not fit one 32-bit register
  (2350 Table 554); the same pair the SDK uses (`low_power.c:708-748`), so code ported from the SDK
  already leaves them alone.

## Wake ownership

Check reads one register snapshot and applies these rules before any write. Each rule names the
state it refuses and why preserving that state is not offered.

| Rule | Applies to | Refused state | Error |
| --- | --- | --- | --- |
| O1: no armed alarm outside the HAL | every call | RP2040 RTC: `IRQ_SETUP_0.MATCH_ENA` = 1, `MATCH_ACTIVE` = 1 or `RTC.INTE` = 1. RP2350 AON: `TIMER.ALARM_ENAB` = 1 or `PWRUP_ON_ALARM` = 1 | `WakeSourceOwned` |
| O1 | a call with `.system_timer` | the alarm in `opts.timer_alarm`: `ARMED` = 1 or its `INTE` bit set; RP2350 `LOCKED` = 1 | `WakeSourceOwned` |
| O1 | a call that enables a POWMAN line (AON sleep, `power_down`) | `POWMAN.INTE` ≠ 0 (which `INTE` bits reach which line is undocumented, open question 14, so the HAL needs all of them) | `WakeSourceOwned` |
| O1 | every `power_down` | any `PWRUPx.ENABLE` = 1 | `WakeSourceOwned` |
| O2: the GPIO wake line is the HAL's | a sleep with `.gpio` | any Bank 0 `PROC0_INTEx` nibble ≠ 0, for any pin; any `PROC0_INTFx` ≠ 0 (`WakeIrqForced`) | `WakeSourceOwned` |
| O3: the dormant route is the HAL's | every `dormant` | any `DORMANT_WAKE_INTEx` ≠ 0 in IO_BANK0 or IO_QSPI; any `DORMANT_WAKE_INTFx` ≠ 0 in either bank (`WakeIrqForced`) (2040 §2.19.3, 2350 §9.5: both banks feed dormant wake) | `WakeSourceOwned` |
| O3 | every requested pin, all modes | its `PROC0`, `PROC1` or `DORMANT_WAKE` enable nibble ≠ 0: the edge latch in `INTR` is shared by all three routes, so clearing it for the HAL's wake would take an event from another owner | `WakeSourceOwned` |
| O4: the HAL does not change wake pads | every requested pin (sleep, dormant, P1) | `PADS_BANK0.GPIOx.IE` = 0; RP2350 `ISO` = 1 (the isolation latch holds the pad's control signals, 2350 §9.7) | `WakePinUnusable` |
| O5: no force or pending on a HAL line | every CPU line the call enables, every route it arms | peripheral `INTF` of the HAL source (system TIMER, RTC, POWMAN, IO `PROC0_INTF`, `DORMANT_WAKE_INTF`); Hazard3 `MEIFA` bit of the line (`MEIPA` includes it, 2350 §3.8.6.1.2) | `WakeIrqForced` |
| O5 | Arm, every CPU line the call enables or whose source it enables (an RTC dormant: `RTC_IRQ`, which Restore acknowledges) | the line's `ISPR` bit already set | `WakeIrqPending` |
| O5 | Arm, a wake set without `.any_irq` | `ICSR.PENDSVSET` or `ICSR.PENDSTSET` set | `WakeIrqPending` |
| O5 | Arm, a wake set with `.any_irq` | `ICSR.PENDSTSET` set while the SysTick `CTRL` read at Check has `TICKINT` = 0: it ends WFI and no handler takes it, so the WFI loop would spin | `WakeIrqPending` |

A latch with no owner (a system TIMER `INTR` bit with `INTE` clear and not `ARMED`, an IO_BANK0
edge bit with no enable on any route, `TIMER.ALARM` with `ALARM_ENAB` clear, a `PWRUPx.STATUS`
with `ENABLE` clear) is stale evidence of an event nobody asked for: Prepare clears it before
arming, as the arming sequences already require. That is the only application-visible state
Prepare clears that it did not set, and it is listed per source in "Events × phases".

What the application does to use a refused source: disable its alarm, pin enable or `INTE` bit,
clear its force, let its pending interrupt run, configure and release the wake pad, then call
again. Ownership is for one call: Restore leaves the source disarmed and disabled, as Check found
it.

## Admitted configurations

Every rule the HAL needs about clocks (the watchdog and system TIMER tick rates, the clk_rtc
frequency behind the RTC wait bounds, which oscillator feeds clk_sys while a wake pad is touched,
how fast the loop-count bounds run) holds for the configurations the HAL applies itself. Check
therefore admits a call only when the clock tree, the RTC and the AON timer are in a state the
HAL applied and recorded, and the registers still match that record. It does not try to decide
whether some other configuration would also work.

### Rule C0: admissible `opts.clocks` (comptime)

`opts.clocks` (default `hal.clock_config`) is comptime, so these are `@compileError`s that name
the field, checked where `sleep`, `dormant` or `power_down` is instantiated:

- `ref` and `sys` are set: `opts.clocks` is a full `Global`. A partial config, one that leaves
  `ref` or `sys` null and gives `sys_freq` instead, is not admitted: as `opts.clocks` it is this
  `@compileError`, and applied through `clocks` (as `clocks.config.preset.output_to_gpio(...)
  .apply()` does, on top of the boot config) it replaces the clock record, so every later call is
  `UnsupportedConfig` (C1) until a full `Global` is applied again. A partial apply changes only
  the fields it sets, so the registers then hold a mix no single `Global` describes.
- No generator takes `src_gpin0` or `src_gpin1`. A GPIN's frequency is in no register and its
  pad is the application's, so neither Check nor the bounds can know it (2040 §2.15.6.4, 2350
  §8.1.6.4).
- clk_ref is XOSC with integer divisor 1, at `xosc_freq`. The watchdog tick and the system TIMER
  tick count clk_ref cycles (2040 §4.7.2, 2350 §8.5.1), so a fixed clk_ref is what lets the tick
  record (C1) mean 1 µs.
- Every generator's `input.freq` equals the frequency the config itself gives its source
  (`get_frequency(source)`), so the frequencies the HAL computes from the config (clk_rtc for the
  RTC bounds, clk_sys for the busy waits) are the ones the registers produce.
- RP2040 `.xosc_for_rtc`: `rtc` is set and XOSC can produce its frequency (section "Dormant
  sources").

`clocks.config.preset.default()` on both chips (clk_ref XOSC / 1 at 12 MHz) passes all five.

An application that adds a GPOUT (or any other generator) to the boot configuration puts it in
one full `Global`, applies that, and passes the same constant as `opts.clocks`; Restore then
re-applies the GPOUT with everything else:

```zig
const clock_config = comptime blk: {
    var cfg = hal.clock_config;
    cfg.gpout0 = .{
        .input = .{ .source = .clk_sys, .freq = cfg.get_frequency(.clk_sys).? },
        .integer_divisor = 1000,
    };
    break :blk cfg;
};

clock_config.apply(); // in place of preset.output_to_gpio(.{ .gpout0 = ... }, hal.clock_config).apply()
// ...
const slept = try low_power.dormant(wake, .xosc_for_rtc, .{ .clocks = clock_config });
```

The example `gpio_clock_output.zig` keeps `output_to_gpio`; it does not use `low_power`.

### Records

| Record | Kept by | Written | Contents | No record when |
| --- | --- | --- | --- | --- |
| clock record | `clocks.config.Global.apply` / `apply_bounded` (config part), `clocks.start_ticks` (tick part) | config part: cleared on entry to `apply`, set to the applied `Global` when it returns without error, partial configs included (C0). Tick part: set only by `start_ticks`; `apply` never clears or changes it, so Restore's re-apply keeps it. `init_sequence` (`default_startup_procedure`) runs `apply` then `start_ticks`; `low_power` Restore runs `apply` only | config part: the identity of the applied `Global` (exact, not a hash: the address of a per-config comptime constant, so equal configs share it and different ones never do). Tick part: the tick cycle count and the tick generators `start_ticks` enabled | config part: before `init_sequence`, after an `apply` that returned `Timeout` or was interrupted. Tick part: before `start_ticks` |
| boot record | `hal.zig:init_sequence` | once, before `main` | ROSC `CTRL.FREQ_RANGE`, `FREQA`, `FREQB`, `DIV`; `CLOCKS.WAKE_EN0/1`. No HAL API writes these registers afterwards (`random.zig` toggles only `ROSC.CTRL.ENABLE` and puts it back) | never |
| RTC record (RP2040) | `rtc.zig` | `rtc.apply` stores the clk_rtc frequency it was applied with and `.enabling`, then `.enabled` once `RTC_ACTIVE` follows; `rtc.enable` / `rtc.disable` store `.enabling` / `.disabling` before the write and `.enabled` / `.disabled` once `RTC_ACTIVE` follows; a setter whose target already holds (enable and active bits both equal it) stores the target state without a write. A `Timeout` leaves the transitional value (table in "RTC setters") | the clk_rtc frequency; the state | before the first `rtc.apply` |
| AON record (RP2350) | `always_on_timer.zig`, one per chip | every tick-source, 1 Hz sync and frequency setter, before its write. Boot restores saved software dividers only when the reset retained the hardware dividers | the requested tick source (`.lposc`, `.xosc`, `.gpio_1khz`), the 1 Hz sync request, the `LPOSC_FREQ_KHZ_INT/FRAC` and `XOSC_FREQ_KHZ_INT/FRAC` values last written | A reset of POWMAN or its timer leaves the divider defaults and clears source admission. The application can admit the source by configuring or starting the timer through the HAL |

### Rules C1-C3

| Rule | Applies to | Check reads and compares | Refused state | Error |
| --- | --- | --- | --- | --- |
| C1: clocks are the recorded config | every call | the clock record exists and its identity is `opts.clocks`. Then, against `opts.clocks`: each generator's `CTRL.SRC`, `AUXSRC`, `ENABLE`, `KILL` and the whole `DIV` register, and `SELECTED` one-hot on the glitchless muxes, for each generator the config sets; `PLL_SYS` and `PLL_USB` `CS`, `PWR`, `FBDIV_INT`, `PRIM`, for each PLL the config sets. A generator or PLL the config leaves `null` is not compared, except that dormant requires an omitted PLL to be held in reset or powered down (2040 §2.11.3, 2350 §6.5.3): `apply` never disables or powers down anything, and the HAL computes no rate from it (C0 requires `ref` and `sys`; a call that needs clk_rtc is C2's); XOSC `CTRL` and `STARTUP` against the board's values (`xosc.matches_config`); `CLK_SYS_RESUS_CTRL.ENABLE` = 0. Against the boot record: ROSC `CTRL.FREQ_RANGE`, `FREQA`, `FREQB`, `DIV`, ROSC `STATUS.STABLE` = 1, `WAKE_EN0/1`. Against the tick record: RP2040 `WATCHDOG.TICK.ENABLE` and `CYCLES`; RP2350 `TICKS.*_CTRL.ENABLE` and `*_CYCLES` of every generator `start_ticks` enabled, `WATCHDOG` and `TIMER0/1` included, all at `xosc_freq / 1 MHz` | no record; another config recorded; any compared field different | `UnsupportedConfig` |
| C2: the RTC is the recorded one (RP2040) | a call with `.rtc_alarm`; every RP2040 `dormant` for its slept time | the RTC record exists, its frequency is `opts.clocks` clk_rtc's, its state is `.enabled` or `.disabled`; `CTRL.RTC_ENABLE` and `RTC_ACTIVE` both equal the state; `CTRL.FORCE_NOTLEAPYEAR` = 0 (no HAL API sets it); `CLKDIV_M1` = frequency − 1 | with `.rtc_alarm`: any of these fails → `UnsupportedConfig`; all pass with state `.disabled` → `WakeSourceStopped` (W1). Without `.rtc_alarm` nothing is refused: `dormant` reports no slept time (`null`) unless C2 passes with `.enabled` | as stated |
| C3: the AON setup is the recorded one (RP2350) | a call that uses or switches the AON tick while `TIMER.RUN` = 1: an AON wake, every `dormant`, `power_down` | the AON record's source is `.lposc` or `.xosc` and no 1 Hz sync is requested; `TIMER.USING_LPOSC` / `USING_XOSC` equals that source (a switch still pending is `Busy`, as before); `USE_GPIO_1HZ`, `USING_GPIO_1HZ`, `USING_GPIO_1KHZ` and `EXT_TIME_REF.DRIVE_LPCK` all 0; the four frequency registers equal the record; with `.xosc`, the record's XOSC frequency is `xosc_freq` (clk_ref, C0) | a GPIO 1 kHz tick, 1 Hz sync or `DRIVE_LPCK` (an external reference the HAL cannot see, 2350 §12.10.7), or any compared field different | `UnsupportedConfig` |

Applying a configuration to an auxiliary-only clock generator lowers `ENABLE` before clearing
`KILL`, then switches the source and re-enables the generator (RP2040 and RP2350
`CLOCKS.CLK_*_CTRL`).

With `TIMER.RUN` = 0 the AON timer is not used: an AON wake is `WakeSourceStopped` (W1), and
`dormant` and `power_down` make no tick switch and report no time.

### Detection, not contract

Check compares the live registers with the record field by field instead of trusting the record.
The application can write any peripheral register through `microzig.chip.peripherals`, and a
record alone cannot see that; a register comparison does. So a write outside the HAL that changes
an admitted value is detected and refused. The comparison is one read of each register, taken
after the caller's interrupts are masked, with core 1 parked and DMA idle (both `Busy`
otherwise), so nothing can change a compared register between Check and Prepare.

Four things are not compared, and are contracts of the API instead, because no register shows
them:

- Fields that set no frequency and no gate the HAL relies on: GPOUT `DC50`, `INVERT`, `PHASE`,
  `NUDGE`; the frequency counter; ROSC `RANDOM` and `PHASE`.
- The crystal frequency itself: `xosc_freq` is the board's constant.
- RP2040 system TIMER writes that bypass `system_timer` (direct `TIMELW`/`TIMEHW` or `PAUSE`
  writes) and TIMER resets that bypass `resets` leave no trace the watchdog estimate can check
  (D6). Callers serialize operations that change TIMER timing across cores.
- RP2040 watchdog `LOAD` writes that bypass `watchdog.zig` (`WATCHDOG.LOAD` written directly):
  `CTRL.TIME` reads back the last value set, not the time left (SDK `hardware/watchdog.h:147`),
  so nothing shows a reload `watchdog.zig` did not record. `remaining_us()` then counts from the
  recorded load and time, and D2 and D8 compare deadlines with that figure; a direct load shorter
  than the recorded time left would let the watchdog reset the chip mid-sleep. D6 depends on this
  contract as it does on the TIMER one. RP2350 reads the time left from `CTRL.TIME` and needs
  neither contract.

A record that matches is also why Restore can re-apply `opts.clocks` and put the AON tick source
back without reasoning about what the application set: Check proved they are the same thing.

### RTC setters (RP2040)

`rtc.enable`, `rtc.disable`, `alarm.configure`, `alarm.enable` and `alarm.disable` bound their
waits from the clock record's clk_rtc frequency, not from a preset and not only after
`rtc.apply`: 4 clk_rtc periods (Bounded waits). The target state holds only when the enable bit
and its active bit both equal the target: `CTRL.RTC_ENABLE` and `RTC_ACTIVE` for `rtc.enable` and
`rtc.disable`; `IRQ_SETUP_0.MATCH_ENA` and `MATCH_ACTIVE` for `alarm.enable`, `alarm.disable` and
the disable step of `alarm.configure`. Then the setter returns without writing or waiting.
Otherwise it writes the enable bit and waits for the active bit, even when the active bit alone
already equals the target (a write after a `Timeout` left the two apart). With no clock record, or
a recorded config without clk_rtc, a setter whose target does not hold returns `Timeout` without
writing, because the RTC cannot synchronise.

What each path stores in the RTC record (`rtc.enable`; `rtc.disable` is the same with `.disabling`
and `.disabled`):

| Path | RTC record |
| --- | --- |
| no RTC record yet (before the first `rtc.apply`) | none created; the bits are written and waited on as below |
| target holds, no write | state `.enabled` |
| write, active bit follows | `.enabling` before the write, `.enabled` after |
| write, `Timeout` | `.enabling`, left (C2 refuses until a later setter or `rtc.apply` completes) |
| target does not hold, no clk_rtc recorded: `Timeout`, no write | unchanged |

`alarm.*` setters store nothing in the RTC record on any path; O1 reads the alarm registers
directly.

## Design tables

### Phases

| Phase | Hardware doing | Entered by | Left by (event or call) | Owner of the transition |
| --- | --- | --- | --- | --- |
| `boot` | RP2350: CHIP_RESET, LAST_SWCORE_PWRUP, PWRUPx, TIMER, SCRATCH6/7 unread | reset | `capture_boot_evidence` returns | foreground (`init_sequence`) |
| `active` | normal clocks | boot, Restore done, `retry_restore` succeeds | a `sleep`/`dormant`/`power_down` call | foreground |
| `check` | unchanged | the call (CAS from `active`) | all owners idle, rules C1-C3, O, D and W1/W4 pass → `prepare`; else error → `active` with nothing written | foreground |
| `prepare` | interrupts masked, wake sources armed; dormant: clocks moved onto the dormant source | `check` passed | lead check passed → `asleep` or `power_down_wait`; raw wake already pending, `DeadlineTooClose` → `restore` | foreground |
| `asleep` | sleep: processors in WFI, clocks gated per `SLEEP_EN`; dormant: oscillators stopped | WFI or the DORMANT write | wake event (hardware) | hardware |
| `power_down_wait` | POWMAN accepts, waits, rejects or starts changing | `STATE.REQ` written | P1-commit → `power_down_committed`; proven abort of the original request or confirmed cancel → `restore` | hardware, then foreground |
| `power_down_committed` | POWMAN `CHANGING`, then P1 | P1-commit: `CHANGING`, `REQ` equals this call’s saved P1 request with SWCORE off requested, no abort bit | software waits with WFI or polls until power loss; next executable phase is `boot` | hardware |
| `restore` | wake sources released first; then oscillators restarting, PLLs relocking | wake, or an early exit from `prepare` | done → `active`; a bounded wait expires → `restore_failed` | foreground |
| `restore_failed` | every wake source released and every enable, sleep bit and mask restored; left undone only: clocks (clk_sys and clk_ref on the woken oscillator, PLL-fed clocks possibly stopped), the AON tick source, or an unconfirmed P1 cancel | `Timeout` in Restore | `retry_restore()` succeeds → `active`; reset | foreground |

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `low_power.phase` | foreground core 0 | foreground (both cores) | compare-and-swap |
| Restore record | `low_power` Prepare (append before each change), Restore and `retry_restore` (mark done) | `low_power` | phase: written only in `prepare`..`restore` and by `retry_restore` |
| `multicore.core1_state` (`bootrom_wait` default, `running`, `parking`, `parked`, `unparking`, `fifo_push`) | `launch_core1` (core 0) → `running`; `unpark` (core 0) `parked` → `unparking`, and back to `parked` if the push fails; `park` (core 1) → `parked`, then → `running` | `low_power` Check (core 0) | Both cores use compare-and-swap for transitions that compete with the other core. Check uses an acquire load and refuses either transient state. |
| Core 1 sleep bits while parked | `park()` on core 1: Arm `SCR.SLEEPDEEP`; Hazard3 `MSLEEP.POWERDOWN` only, never `DEEPSLEEP` (RP2350-E4) | hardware | core-local |
| Core 0 sleep bits | `low_power`: Arm `SCR.SLEEPDEEP`; Hazard3 `MSLEEP.POWERDOWN` and `DEEPSLEEP` (`low_power.c:133-145`) | hardware | recorded, restored on every exit |
| NVIC `ISER` of non-wake lines (Arm), `MEIEA` and `mie` (Hazard3), SysTick `TICKINT` | `low_power` from Prepare to Restore (wake set without `.any_irq`) | hardware | interrupts masked; recorded, restored |
| Pending bits of application lines (`ISPR`, `MEIPA`, `ICSR`) | application, hardware | `low_power` (read only) | never written by the HAL |
| CPU pending bit of a HAL wake line | hardware | `low_power` | the line is the HAL's (O5); cleared by the HAL only |
| DMA channels | drivers | `low_power` Check | any `CTRL.BUSY` → `Busy`; never aborted (RP2040-E13, RP2350-E5/E8) |
| USB controller | `hal.usb` | `low_power` Check | dormant or P1 with `MAIN_CTRL.CONTROLLER_EN` set → `Busy` (the app calls `usb.deinit`); sleep keeps clk_usb and USBCTRL clocks in `SLEEP_EN` instead |
| UARTs | drivers, logger | `low_power` Check | for every UART with `UARTEN` set, `UARTFR.BUSY` must clear within the drain bound, else `Busy` |
| Watchdog (`CTRL`, `LOAD`, its tick) | application (`watchdog.zig`) | `low_power` Check | never written by `low_power`; rules D1-D8 |
| Clock generators, PLLs, XOSC, GPOUT generators, tick generators | `hal.clocks` (`Global.apply`, `start_ticks`), which keep the clock record; `low_power` from Prepare to Restore; a generator or PLL `opts.clocks` leaves `null`: the application, outside Prepare to Restore | `low_power` Check | C1: `opts.clocks` is the recorded full config and every field it sets matches; omitted PLLs must already be off for dormant. Dormant may stop an omitted generator with its source without Restore restarting it |
| Clock record | `clocks`: `apply` the config part (cleared on entry, set on success), `start_ticks` the tick part (never touched by `apply`) | `low_power` Check | written only by `clocks`; Restore's re-apply sets the config part again and leaves the tick part; a `Timeout` in Restore leaves the config part cleared, so the next call is refused until `retry_restore` or an application `apply` succeeds |
| ROSC frequency fields, `WAKE_EN0/1` | bootrom; never the HAL | `low_power` Check | boot record; C1 |
| RTC record (RP2040) | `rtc.zig` (`apply`, `enable`, `disable`) | `low_power` Check | C2 |
| AON record (RP2350) | `always_on_timer.zig` setters | `low_power` Check | C3 |
| `SLEEP_EN0/1` | `low_power` during `asleep` (sleep) | hardware | recorded, restored on every exit |
| System TIMER alarm `opts.timer_alarm` (default alarm 3 of TIMER0 on RP2350, of TIMER on RP2040), its `INTE` bit | `low_power` while armed | hardware | O1, O5; Restore disarms it, clears its `INTR`, `ICPR`, clears the `INTE` bit it set |
| RTC alarm (`IRQ_SETUP_0/1`), `RTC.INTE` (RP2040) | `low_power` while armed | hardware | O1, O5; Restore clears `INTE`, `ICPR`, then `MATCH_ENA`; no wait (W5) |
| AON alarm, `ALARM_ENAB`, `PWRUP_ON_ALARM`, `POWMAN.INTE` (RP2350) | `low_power` while armed | hardware | O1, O5; Restore and boot disable the alarm and clear `ALARM`; Restore clears the `INTE` bits it set |
| AON tick source (RP2350) | application through `always_on_timer` (AON record); `low_power` from Prepare to Restore | hardware | C3 makes the live source the recorded one (LPOSC or XOSC). Prepare moves it to LPOSC for dormant and P1 (`low_power.c:595`); Restore puts the recorded source back (`low_power.c:626`); each switch waits for `USING_*`. `always_on_timer` source setters return `Busy` in `restore_failed` |
| clk_rtc divider and source (RP2040 `.xosc_for_rtc`) | `low_power` from Prepare to Restore | RTC | `CLK_RTC_DIV` changed, `RTC.CLKDIV_M1` never touched |
| IO_BANK0 `DORMANT_WAKE_INTEx` and `PROC0_INTEx` nibble of each wake pin | `low_power` | hardware | O2, O3 (zero at Check); Restore writes zero |
| IO_BANK0 `INTR` edge bit of each wake pin | hardware | `low_power` | no enable on any route (O3), so the HAL clears it before enabling and in Restore |
| Pad `IE` and `ISO` of wake pins | application (`gpio.set_function`, pad setters) | `low_power` Check | read only (O4) |
| Pad `IE` of pins in `opts.isolate_pins` | `low_power` from Prepare to Restore | hardware | recorded; Restore sets back only the `IE` bits it cleared |
| `POWMAN.STATE.REQ`, `PWRUP0..3`, `SEQ_CFG.HW_PWRUP_SRAM0/1` | `low_power` | hardware | O1; `SEQ_CFG` is kept across an SWCORE power-down and its writes are ignored while `CHANGING` (2350 Table 523): Prepare writes both bits 0 (power up on wake) before every request (`powman.c:255-260`); P1-commit freezes the complete wake configuration until boot |
| `POWMAN.SCRATCH6/7`, `BOOT0..3` | `low_power` | `capture_boot_evidence` | single writer. Sleep and dormant use SCRATCH7 for the AON alarm and its IRQ. P1 also records the planned power state and saves the AON divider record in BOOT1/2. Zero BOOT0 disables the boot vector (2350 §5.2.3). Disarm before clearing ownership. Boot or confirmed P1 cancellation consumes the entry evidence and divider payload |
| `DBG_PWRCFG.IGNORE` | `low_power` when `opts.ignore_debugger` (default off) | POWMAN | recorded only when the HAL sets it. Cleared after a confirmed cancel or after a retained reset with that ownership recorded |
| `VREG_CTRL.UNLOCK` | `low_power` when `opts.vreg_unlock` (default on) | VREG | cannot be relocked until a POWMAN reset (2350 Table 511, §6.3.2) |
| `.powman_persistent` contents | application | application | zeroed by `capture_boot_evidence` unless the last exit was from a recorded P1 that kept SRAM1 |

### Wake interrupt lines

| Wake | Line (RP2040 / RP2350) | Source enable set by `low_power` | Cleared at source | Notes |
| --- | --- | --- | --- | --- |
| system TIMER alarm n | `TIMER_IRQ_n` (0..3) / `TIMER0_IRQ_n` (0..3) | timer `INTE` bit n | `INTR` bit n W1C | sleep only |
| RTC alarm | `RTC_IRQ` (25) / n/a | `RTC.INTE`, then `IRQ_SETUP_0.MATCH_ENA` | `RTC.INTE` cleared (the line drops), `ICPR`, then `MATCH_ENA` cleared | sleep and dormant; dormant sets `INTE` as the SDK does (`rtc.c:176`); whether the dormant wake needs it is undocumented (2040 §4.8.3 sends "the alarm interrupt" to the oscillators) |
| AON alarm | n/a / `POWMAN_IRQ_TIMER` (45) | `POWMAN.INTE.TIMER` | `TIMER.ALARM` W1C | sleep; dormant wakes without it |
| P1 wait abort | n/a / `POWMAN_IRQ_POW` (44) and `POWMAN_IRQ_TIMER` (45) | `INTE.PWRUP_WHILE_WAITING`, `INTE.STATE_REQ_IGNORED` | `STATE` bits 9 and 8 W1C | which `INTE` bits reach which line is not documented: both lines are enabled and the self-test logs which fired (open question 14) |
| GPIO | `IO_IRQ_BANK0` (13 / 21) | `PROC0_INTEx` for the pin's event | edge: `INTR` W1C; level: not latched (2040 §2.19.3, 2350 §9.5), so the pin's `INTE` is cleared first | sleep only; no other pin enabled on the line (O2) |
| core 1 unpark | `SIO_IRQ_PROC1` (16) / `SIO_IRQ_FIFO` (25, per core) | — | FIFO read by `park()`, then `ICPR` | enabled by `park()` on core 1 only |

On Hazard3 `mie.MEIE` must be set for any of these to end `wfi`; Prepare sets it whenever it
enables a line, in every mode including `.any_irq`, and Restore restores it. DORMANT is not left
through an interrupt: the oscillator restarts and execution continues after the DORMANT write, so
dormant enables no CPU lines; Restore clears the pending bit only of `RTC_IRQ`, whose source it
enabled and which O5 found clear at Check, so the bit it clears is one the HAL's alarm caused.

### Events × phases

| Event | `prepare` | `asleep` (sleep) | `asleep` (dormant) | `power_down_wait` | `restore` | Cleared |
| --- | --- | --- | --- | --- | --- | --- |
| system TIMER alarm (ours) | stale `INTR` cleared before arming (no owner, O1); post-arm check (W3): fired → skip WFI; missed → `DeadlineTooClose` | line pending → WFI returns | impossible (`@compileError`) | impossible (`@compileError`) | disarm if still `ARMED` | `INTR` W1C before arming and in Restore, then `ICPR` |
| RTC alarm match (ours) | post-arm check (W3) | `RTC_IRQ` → WFI returns | wakes (trigger type: hypothesis, case "dormant, RTC already matching") | n/a | alarm released (W5) | `INTE`, `ICPR`, `MATCH_ENA` in Restore |
| AON alarm event (ours) | stale `ALARM` W1C before arming (no owner, O1); post-arm check (W3) | `POWMAN_IRQ_TIMER` → WFI returns | wakes on the event, not the `ALARM` bit (2350 §6.5.3.1), so it must happen after the DORMANT write (W2) | `WAITING`: sets `PWRUP_WHILE_WAITING` → interrupt → step 4, `Woken`; after P1-commit: keep the alarm armed; an expiry during `CHANGING` powers up after the sequence → boot, `.alarm` (2350 §6.2.3.2) | n/a | `ALARM` W1C before arming, in Restore and at boot, then `ICPR` of line 45 |
| GPIO processor IRQ (ours) | stale edge latch cleared before enable (no owner, O3); raw re-check: asserted → skip WFI | `IO_IRQ_BANK0` → WFI returns | impossible (no clock) | n/a | event reported | edge W1C; level: `INTE` cleared, then `ICPR` |
| GPIO level deasserted after waking WFI | n/a | Arm `ISPR` left set with no raw status: acknowledged (`ICPR`), re-check, WFI again | n/a | n/a | n/a | `ICPR` in the WFI loop |
| GPIO `DORMANT_WAKE` (ours) | stale edge latch cleared before enable (no owner, O3); raw level re-checked: asserted → skip the DORMANT write | n/a | oscillator restarts (edge or level: hypothesis on whether an event asserted before the write wakes, case "dormant, GPIO level asserted at entry") | n/a | event reported | `DORMANT_WAKE_INTE` cleared, then edge W1C; no CPU line touched |
| application alarm, pin or source (armed before the call) | impossible: refused by Check (O1-O3) | impossible | impossible | impossible | n/a | — |
| application interrupt, wake set without `.any_irq` | its line disabled (recorded); its pending bit untouched | cannot end WFI | n/a | disabled | handler runs once Restore re-enables it and the caller's interrupts are on | by its handler |
| application interrupt (`.any_irq`) | raw pending → skip WFI, report `.any_irq` | WFI returns; no HAL source pending and the line enabled and pending → report `.any_irq`, Restore; the handler runs when the caller's interrupts are on | `@compileError` | n/a | — | by its handler; never by the HAL |
| software force on a HAL line | impossible: refused by Check (O5) | impossible | impossible | impossible | n/a | — |
| spurious WFI return | n/a | acknowledge the HAL lines' CPU pending bits, re-check, WFI again | n/a | classify STATE first; only if still `WAITING` with no abort acknowledge both POWMAN pending bits, then classify again; counted against the step-3 bound | n/a | CPU pending bits of HAL lines only |
| `CHANGING`, `REQ` equals the saved P1 request (SWCORE off), no abort bit | n/a | n/a | n/a | P1-commit at any read of the original request, including the last read at a bound or a cancel confirming the original request is still changing. Preserve wake sources and boot evidence and wait for power loss. | no entry into Restore | boot handles the wake evidence |
| Cancellation in progress with `CHANGING` and `REQ = CURRENT` in P0 | n/a | n/a | n/a | Await cancellation confirmation. It is a P0 transition or no-op, so it cannot satisfy P1-commit. Preserve wake sources until confirmation if the original request has no proven abort. | after confirmation, resume normal cleanup | n/a |
| PWRUPx GPIO (ours) | configured in the SDK order without the pad write: config, `STATUS` W1C, then `ENABLE` (`powman.c:293-310`); the pad is already input-enabled and not isolated (O4) | n/a | n/a | armed only after power-down completes (2350 §6.2.3.2): a level still asserted then powers up; an edge during `WAITING`/`CHANGING` is lost, so P1 GPIO wake is level-only | n/a | `ENABLE` = 0, then `STATUS` W1C, at boot and in Restore |
| `REQ_IGNORED` or `BAD_SW_REQ` | n/a | n/a | n/a | after the original request and before any cancel write, without `PWRUP_WHILE_WAITING` → step 4, `Rejected`; with it → step 4, `Woken`. Rejection bits raised by the cancel do not establish an abort of the original request. | n/a | `STATE` bits 8 and 9 W1C and `ICPR` of lines 44 and 45 before enabling (step 1), before the request, and in step 4 |
| debugger power-up request (CSYSPWRUPREQ) | n/a | n/a | n/a | unless `DBG_PWRCFG.IGNORE`, the original `STATE.REQ` write sets `REQ_IGNORED` (2350 §6.2.3.3); observing it before a cancel write sends the call to step 4 and returns `Rejected`; a probe attaching during `WAITING` is a hypothesis settled by the "P1, debugger" case (`PWRUP_WHILE_WAITING` → `Woken`, or the step-3 bound → `Timeout`) | n/a | — |

### Entry points × phases

Calls from core 0's thread cannot happen while that thread is inside a transaction; the cells
cover callers on core 1 and in ISRs. During `check` to `restore` core 0 is masked and core 1 is
parked, so those callers wait until Restore has written back the caller's mask and core 1 is
unparked: "defer" below.

| Call | `boot` | `active` | `check`..`restore`, `power_down_wait`, `power_down_committed` | `restore_failed` |
| --- | --- | --- | --- | --- |
| `sleep`, `dormant`, `power_down` | defer (`boot` ends before `main`) | run, interrupts on or off; from an ISR (Arm `IPSR != 0`, Hazard3 `MEICONTEXT.PREEMPT != 0`) `Busy` | `Busy` (CAS fails) | `Busy` |
| `retry_restore` | defer | run (no-op) | `Busy` | run (only the entries not done) |
| `wake_reason` | defer | run | defer | run |
| `init_sequence` | capture boot evidence, then continue initialization in `active` | before `main`: initialize clocks and peripherals, then perform the startup synchronization below on applicable boots | n/a | n/a |
| `capture_boot_evidence` | run | run (no-op after the first) | run (no-op) | run (no-op) |
| access to `persistent` | defer (zeroed or kept first) | run | defer | run |
| `gpio` interrupt enable, force and pad setters | defer | run (an enable, force or pad change on a pin the next transaction needs makes its Check refuse) | defer | run (Restore has already released every wake pin) |
| `multicore.park` (core 1) | defer | run | defer (core 1 is inside `park`) | run |
| `multicore.unpark` | defer | run | defer | run |
| `multicore.launch_core1` | defer | run | defer | run |
| `rtc` and `system_timer` alarm setters, AON alarm setters | defer | run (an armed alarm makes the next Check refuse, O1) | defer | run (Restore has already released every alarm) |
| `always_on_timer` tick-source setters | defer | run | defer | `Busy` until `retry_restore` succeeds (Restore may still owe the source switch) |
| `clocks` apply | defer | run (a different config makes the next Check refuse unless it is that call's `opts.clocks`, C1) | defer | run; a successful apply of a full `Global` (`ref` and `sys` set, C0) marks the Restore clock entry done (the clock record now names the application's config), so `retry_restore` does not re-apply over it; a partial apply does not, because it leaves clk_ref and clk_sys where Restore stopped |
| `rtc` enable and disable | defer | run (updates the RTC record) | defer | run |
| `watchdog`, `usb`, `uart`, `dma` | defer | run | defer | run |

### RP2350 Secure Arm startup sleep synchronization

At the end of `init_sequence`, `sync_arm_sleep_after_flash_update()` reads
the boot type from ROM `get_sys_info` (§5.4.8.17). It synchronizes the
clock-request handshake (§6.5.2) before the application applies sleep gates
when the type is `FLASH_UPDATE` (§5.2.4.1). If the ROM lookup or boot-info
read cannot establish that type, or all software-only IRQs are already pending,
the helper returns without changing interrupt state.

With the caller's interrupt mask saved and interrupts masked, the helper saves
the NVIC enables and enables only a non-pending software-only IRQ (Table 95).
An aligned store/WFI pair in SRAM pends that IRQ and completes the sleep
handshake. The helper clears its pending bit and restores the enables and
caller's mask.

### Restore record

P1-commit never enters Restore or creates a retry obligation. A P1 timeout without an abort bit
reaches Restore only after cancellation is confirmed with wake sources still armed.

Prepare appends an entry before each change it makes: what it changes and the value it found. It
appends nothing for state it only reads. Restore walks the record in this order, marks each entry
done when it completes, and touches nothing outside it:

1. Release the wake sources and lines: disarm each HAL alarm and PWRUP slot, clear its latch and
   the `INTE` bits the HAL set, clear the CPU pending bit of each HAL line, write zero to the pin
   nibbles the HAL set. None of these waits, so this step always completes (W5 for the RTC).
2. P1 only: confirm the cancel after an explicit abort, or consume the cancel confirmation
   already obtained before entry to Restore on an unclassified timeout (step 4); clear `SCRATCH6/7` and `IGNORE`
   only once `WAITING` and `CHANGING` are both clear.
3. Clocks: the clk_rtc divider, the oscillators, PLLs and `opts.clocks`; then the AON tick source
   the record holds. These are the bounded waits; an expiry leaves the entry not done and goes on.
4. Restore enables (`ISER`/`MEIEA`, `TICKINT`, `mie`), the `IE` bits of `opts.isolate_pins` it
   cleared, `SLEEP_EN0/1`, the sleep bits, then the caller's mask.

Any entry not done after step 4 makes the call return `Timeout` and leaves `restore_failed`.
`retry_restore` runs only the entries not done, in the same order, and reads the hardware again
before each (a P1 cancel is re-read, not re-written). Because step 1 always completes, the retry
never touches a wake source, so an alarm or pin the application configures in `restore_failed`
is not disturbed.

### Wake-time rules

| Rule | Source | Check | Error |
| --- | --- | --- | --- |
| W1: the source can fire | AON | `TIMER.RUN` = 1 (it resets to 0 and the HAL never starts it, `low_power.c:565`); the tick source is LPOSC or XOSC (C3) | `WakeSourceStopped` |
| W1 | RTC | C2 passes with the RTC record `.enabled` (a matching `.disabled` record is this error); for dormant, `.xosc_for_rtc` only, the other sources are a `@compileError` because clk_rtc stops (2040 §4.8.5.5) | `WakeSourceStopped` |
| W1 | system TIMER | `PAUSE` = 0; RP2350 `SOURCE` = 0 (the 1 µs tick, not clk_sys cycles). Its tick generator's enable and cycle count are C1's (2040 §4.6.4, 2350 §12.8.4) | `WakeSourceStopped` |
| W1 | sleep, every HAL source, `.any_irq` included | the HAL sets the source's `SLEEP_EN` keep bits itself (table "Clocks per mode"), so a gate the caller chose cannot stop it | — |
| W2: minimum lead | AON, dormant | target ≥ now + 10 ms | `DeadlineTooClose` |
| W2 | AON, P1 | target ≥ now + 10 ms | `DeadlineTooClose` |
| W2 | RTC, dormant | target ≥ now + 2 s | `DeadlineTooClose` |
| W2 | any source, sleep | none: masked WFI and W3 cover it | — |
| W3: passed while arming | system TIMER | accept only `target - now < 2^31` µs (`DeadlineTooFar`); after the `ALARMn` write read `TIMERAWL`; if `(target - now)` as `i32` ≤ 0 and `ARMED` is still 1 the match was missed: disarm | `DeadlineTooClose` |
| W3 | AON | compare semantics undocumented (2350 §12.10.4): after arming, read the time (UPPER, LOWER, UPPER); time ≥ target and `ALARM` = 0 → missed | `DeadlineTooClose` |
| W3 | RTC | the alarm matches every field of the target, so a passed second never matches; after arming, read the RTC: `seconds(now)` ≥ `seconds(target)` (W4) and no match → missed | `DeadlineTooClose` |
| W4: the RTC target exists | RTC | year 0-4095, month 1-12, hour 0-23, minute and second 0-59, day 1 to the month's length under the leap rule below; the current RTC date passes the same test | `InvalidDeadline` |
| W5: RTC release does not wait | RTC | Restore clears `RTC.INTE` (the line drops at once), `ICPR`, then `MATCH_ENA`, and does not wait on `MATCH_ACTIVE`; the next Check refuses while `MATCH_ACTIVE` = 1 (O1) | — |

"now" in W2 is read after the last clock or tick-source switch, immediately before the DORMANT
write or the `STATE` write, so the window the SDK's minimum covers (`low_power.c:573`) is smaller
here. The leads are the SDK's `PICO_LOW_POWER_MIN_*` values (`low_power.h`); the self-test
measures the read-to-write path, and a lower lead is open question 12. Each rule gets a host test
at its boundary (Spec rules).

RTC calendar arithmetic (W2, W3, W4 and the dormant slept time). The RTC treats a year as leap
when `YEAR` is divisible by 4, unless `CTRL.FORCE_NOTLEAPYEAR` is set (2040 §4.8.2). No HAL API
sets that bit, so C2 refuses it in every call that uses the RTC, and the arithmetic has one
predicate: `leap(y)` = `y % 4 == 0`, and

`seconds(y, mo, d, h, mi, s)` = 86400 × (Σ over years `yy` < `y` of 365 + `leap(yy)` + Σ over
months before `mo` of their length in `y` under `leap(y)` + `d` − 1) + 3600 `h` + 60 `mi` + `s`.

Year bases and months use the same predicate, so the difference of two `seconds` values counts
exactly the days the RTC will step through, across year boundaries included. A target of Feb 29
in a year not divisible by 4 does not exist and is `InvalidDeadline` (W4); so is such a current
date (set through `set_datetime`), whose next steps the datasheet does not define.

### Watchdog rules

The watchdog is the application's; `low_power` never writes it. Only a system TIMER deadline is a
bound in the watchdog's time base, so rules D1-D8 hold whenever `CTRL.ENABLE` = 1; with it clear
they do not apply.

| Rule | Check | Reason | Error |
| --- | --- | --- | --- |
| D1 | `power_down` | the watchdog cannot be serviced across P1 | `WatchdogConflict` |
| D2 | `sleep` needs `.system_timer` in the wake set with `target + Prepare wait bounds + 1 ms ≤ now + watchdog.remaining_us()`; an RTC or AON deadline does not count | the AON tick runs on LPOSC (±20 % untrimmed, 2350 §8.4) or a GPIO and the RTC on clk_rtc: neither is the watchdog's time base. Prepare charges the RTC match synchronization and Cortex-M33 WIC acknowledgement when present. The final 1 ms covers Restore (author's choice) | `WatchdogConflict` |
| D3 | removed: C1 compares every tick generator with the clock record (all enabled at `xosc_freq / 1 MHz` cycles of the undivided XOSC clk_ref, C0), so the TIMER and the watchdog count the same 1 µs tick whenever Check admits a call; `TIMER.PAUSE` = 0 is W1's | — | — |
| D4 | for each core k: `TIMER.DBGPAUSE.DBGk` = 1 requires watchdog `CTRL.PAUSE_DBGk` = 1 (both reset to 1: 2040 §4.6 `DBGPAUSE`, §4.7 `CTRL`; 2350 §12.8 `DBGPAUSE`, §12.9 `CTRL`). `watchdog.apply` with `pause_during_debug = false` fails this | a watchdog that runs while the TIMER is paused for debug consumes time the TIMER does not see; the other direction only makes the estimate low | `WatchdogConflict` |
| D5 | the sleep keep set adds `SLEEP_EN1.CLK_SYS_WATCHDOG` (RP2040 bit 12, RP2350 bit 28) next to the TIMER's bits, in every mode including `.any_irq` | both counters run through the sleep, so the estimate stays exact and the watchdog keeps guarding | — |
| D6 | RP2040: `watchdog.zig`'s record is live: its enable state equals `CTRL.ENABLE`, and the TIMER stamp recorded at the last `LOAD` is valid and unchanged. A counter write, pause state change, or HAL operation that asserts or releases TIMER reset invalidates earlier stamps. While TIMER is paused or reset is incomplete, no valid stamp can be taken. D2 and D8 rely on these checks and the register access contracts in "Detection, not contract" | `remaining_us()` subtracts TIMER time from the programmed LOAD recorded by the HAL, in microseconds under RP2040-E1. It returns zero for an invalidated stamp. `CTRL.TIME` is unreliable on RP2040 | `WatchdogConflict` |
| D7 | dormant with the watchdog enabled: source `.xosc` only. There clk_ref stays on XOSC / 1 through Prepare, DORMANT and Restore (C0 and table "Dormant sources"), so the tick stays the recorded 1 µs, and the watchdog and the TIMER freeze together while XOSC is dormant (2040 §4.7.2, 2350 §8.5.1). `.rosc`, `.xosc_for_rtc` and `.lposc` move clk_ref to ROSC or LPOSC, where the tick runs at a rate the HAL did not choose (ROSC up to 24 MHz on RP2350, 2350 §8.3.1). Also the system TIMER `opts.timer` has `PAUSE` = 0 and, on RP2350, `SOURCE` = 0, because it bounds the waits D8 counts | whether the watchdog counter advances with clk_sys stopped is not documented, and a tick off clk_ref at an unknown rate cannot be budgeted | `WatchdogConflict` |
| D8 | dormant `.xosc` with the watchdog enabled: `remaining_us()` ≥ the sum of the bounds of every wait Prepare and Restore run while the watchdog counts (Bounded waits: mux `SELECTED`, ROSC stop, XOSC `STABLE`, PLL lock and `RESET_DONE` for each PLL in `opts.clocks`, AON `USING_*`) + 1 ms. On this path each of those waits is bounded in system TIMER microseconds, not loop reads | the TIMER counts the watchdog's own tick (C1), so a bound in TIMER time is exact in watchdog time whatever a register read costs; a loop-read bound is not (2350 §2.1.4 gives only a minimum of three cycles per APB read) | `WatchdogConflict` |

### Dormant sources

| Source | Chip | clk_ref | clk_sys | DORMANT written to | Kept running | Stopped first | Timer wake |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `.xosc` | both | XOSC | clk_ref | XOSC | LPOSC (RP2350, always on) | PLLs, ROSC | RP2040: none (clk_rtc stops); RP2350: none (XOSC alarm refuted, OQ13) |
| `.rosc` | both | ROSC | clk_ref | ROSC | LPOSC (RP2350) | PLLs, XOSC | none, including in test builds |
| `.xosc_for_rtc` | RP2040 | ROSC | clk_ref | ROSC | XOSC, for clk_rtc | PLLs | RTC |
| `.lposc` | RP2350 | LPOSC | ROSC through the aux mux | ROSC | LPOSC, XOSC stopped | PLLs, XOSC | AON on LPOSC |

The `.lposc` row is the SDK's sequence (`low_power.c:433-468`, `557-559`); LPOSC has no DORMANT
register. Production RP2350 accepts an AON wake only from `.lposc`, as the SDK does
(`low_power.c:594-597`). The fixture-only XOSC alarm was removed (OQ13).
The PLLs are stopped before their reference (2040 §2.11.3, 2350 §6.5.3); only the oscillator that
was written DORMANT restarts on wake (2350 §6.5.3.1), so Restore re-initialises every oscillator
it stopped. On RP2350 the AON tick is moved to LPOSC for every dormant source, to measure slept time. On both `.xosc` and `.rosc`, clk_ref follows the oscillator written
DORMANT and stops. Continuous AON counting, and thus the slept time reported for either
mode, remains a hypothesis (OQ13). RP2350 §6.5.3 specifies LPOSC or an external clock for
AON dormant wake.

`.xosc_for_rtc` keeps clk_rtc at the frequency the RTC was set up for: the microzig default is
PLL_USB 48 MHz / 733 ≈ 65484.3 Hz (`clocks/rp2040.zig:361-370`), and Prepare switches clk_rtc to
XOSC 12 MHz / 183.25 (`CLK_RTC_DIV` INT 183, FRAC 64, exactly the same frequency); Restore switches
it back by re-applying `opts.clocks`. The divider is computed at comptime from `opts.clocks`; a
frequency that XOSC cannot produce exactly at the 1/256 divider resolution is a `@compileError`.
`RTC.CLKDIV_M1` is never touched (2040 §4.8.4 advises against changing it while enabled). Each
aux switch stops clk_rtc for a few source cycles (2040 §2.15.3.2), so the RTC loses up to about one
clk_rtc period per switch (*hypothesis*). The wire-free RTC fixture compares whole-second RTC
progress across repeated dormant cycles and cannot resolve a single clk_rtc period. With `.xosc`
or `.rosc` the RTC stops: `dormant` returns `null` for the slept time and the RTC is behind by the
dormant time. The slept time is reported from the RTC only when C2 passes with the RTC `.enabled`.

### Clocks per mode

| Clock | SLEEP | DORMANT RP2040 | DORMANT RP2350 |
| --- | --- | --- | --- |
| clk_sys destinations | gated per `SLEEP_EN0/1` (2040 §2.11.2, 2350 §6.5.2) | stopped | stopped |
| clk_rtc | per `SLEEP_EN` | XOSC / 183.25 in `.xosc_for_rtc`, else stopped | n/a |
| XOSC, ROSC | running | table "Dormant sources" | table "Dormant sources" |
| LPOSC, AON timer | n/a | n/a | running on `.lposc` (2350 §8.4, §12.10); continuous AON counting on `.xosc`/`.rosc` is a hypothesis (OQ13) |
| system TIMER | runs if its clock and tick are kept | frozen (clk_ref and clk_sys stopped) | frozen: clk_sys stopped; with `.lposc` the tick generators still run on clk_ref (2350 §8.5.1) and the TIMER is assumed not to count without clk_sys (*hypothesis*; case "dormant, timer" checks the TIMER witness) |
| GPOUT0..3 | per `SLEEP_EN` | a GPOUT set in `opts.clocks` (a full `Global`, C0) and sourced directly from XOSC keeps running in `.xosc_for_rtc`; the others stop with their source, and Restore's re-apply of `opts.clocks` restarts every GPOUT the config sets. A GPOUT the config leaves `null` is the application's: not compared (C1), not restarted | a GPOUT set in `opts.clocks` and sourced directly from LPOSC keeps running in `.lposc`; the others as RP2040 |

Keeping the direct GPOUT generators lets the no-wiring fixture drive its own dormant GPIO wake
edge; the dormant GPIO cases check whether the pad actually toggles once clk_sys stops.

`SLEEP_EN` during sleep: for a wake set without `.any_irq`, the keep set per HAL source (below)
plus `opts.keep`; everything else is cleared. With `.any_irq`, the value found plus the keep set
of every HAL source in the call: the HAL clears no bit, because the application's interrupts may
need clocks it does not know about, and sets the bits its own sources need (W1).

| Wake source | RP2040 bits kept | RP2350 bits kept | Source |
| --- | --- | --- | --- |
| system TIMER | `SLEEP_EN1.CLK_SYS_TIMER` (bit 5) | `SLEEP_EN1.CLK_SYS_TIMER0` (19) or `TIMER1` (20), `CLK_REF_TICKS` (17), `CLK_SYS_TICKS` (18) | RP2350 SLEEP_EN1 and §8.5 |
| watchdog enabled (D5) | `SLEEP_EN1.CLK_SYS_WATCHDOG` (12) | `SLEEP_EN1.CLK_SYS_WATCHDOG` (28), `CLK_REF_TICKS` (17), `CLK_SYS_TICKS` (18) | 2040 SLEEP_EN1 table, 2350 SLEEP_EN1 table |
| RTC alarm | `SLEEP_EN0.CLK_RTC_RTC` (21) | n/a | `low_power.c:344` |
| AON alarm | n/a | `SLEEP_EN0.CLK_REF_POWMAN` (23) | `low_power.c:344` |
| GPIO | `SLEEP_EN0.CLK_SYS_IO` (8) | `SLEEP_EN0.CLK_SYS_IO` (13) | *hypothesis* (edge detection needs IO_BANK0's clock); case "sleep, GPIO edge" |
| USB enabled (sleep only) | `SLEEP_EN1.CLK_USB_USBCTRL` (11), `CLK_SYS_USBCTRL` (10) | `SLEEP_EN1.CLK_USB` (27), `CLK_SYS_USBCTRL` (26) | 2040 Table 251, 2350 SLEEP_EN1 |

Sleep requires deep sleep on both processors (2040 §2.11.5.1, 2350 §6.5.6.1): core 0 sets its bits
(Ownership) and core 1 is parked with its own, or in the bootrom wait, which on RP2040 is "WFE with
SCR.SLEEPDEEP enabled" (2040 §2.8.2). The RP2350 bootrom wait is a *hypothesis*; case "sleep,
core 1 never launched".

### `multicore.park`

Called by core 1 only. Both cores reserve the FIFO for the exchange while core 1 is parked. `park`
returns `Busy` when called from core 0 or an ISR, or when the FIFO already reports a fault (the
fault also asserts the FIFO IRQ). It saves its mask (PRIMASK or `mstatus.MIE`) and masks, saves
its own interrupt enables and sleep bits, clears the pending bit of its FIFO line and then enables
only that line (table "Wake interrupt lines"), sets its sleep bits (Ownership), stores
`core1_state = .parked` with release ordering, and loops on WFI until the FIFO holds the unpark
word. It then reads the word, clears the FIFO line's pending bit (Arm `ICPR`; on Hazard3 the read
empties the FIFO, which drops the level), restores its enables and sleep bits, writes back its
saved mask, stores `.running`, and returns. A FIFO word other than the unpark word ends `park`
with that word returned, so nothing is dropped. WFI, not WFE or `h3.block`, to match the documented POWMAN handshake (2350 §6.2.3.1). Hazard3 has an observed
deviation described below. Core 0 cannot see whether a word it pushed is still unread (`FIFO_ST.RDY` reports only that its
TX FIFO is not full, 2350 Table 37), so the state records it. `unpark` (core 0) moves
`core1_state` from `.parked` to `.unparking` by compare-and-swap and then pushes the unpark word.
If the state is not `.parked`, or the FIFO cannot take the word, it returns `Busy`; after a failed
push it moves the state back to `.parked` by compare-and-swap from `.unparking`, so the revert
fails harmlessly if core 1 has already stored `.running`. `park` stores `.running` after it pops the word, and
Check treats `.unparking` like `.running`.
All HAL FIFO pushes to a parked core 1 use the same state transition; callers must not bypass it with raw SIO FIFO writes.
`parking` reserves park publication while core 1 checks for an already queued word. `fifo_push`
reserves an ordinary push while core 1 is running or exiting park. Neither reservation holds an
SIO spinlock over the FIFO access, so the core 1 reset can discard an in-flight park reservation.
On RP2040, launch holds the atomics runtime lock on core 0 through the PROC1 reset assertion so
core 1 cannot be reset inside an emulated compare-and-swap (RP2040 §2.3.1.3, §2.13.3).
`launch_core1` sets `.running` after the PSM reset of core 1. Whether a parked core 1 lets the chip reach SLEEP and P1 is settled
by the cases "sleep, core 1 parked" and "P1, core 1 parked".

### POWMAN states and restart (RP2350)

`power_down` takes the domains to keep, `{ xip, sram0, sram1 }`. `STATE.REQ` uses the Pc.m coding
directly: bit 3 SWCORE, bit 2 XIP, bit 1 SRAM0, bit 0 SRAM1, 1 = powered down, so P1.0 keeps all
and P1.7 (`0xF`) keeps none (2350 Table 507, Table 524). A request is valid only from a P0 state in
which every kept domain is on (2350 §6.2.3); otherwise `Rejected` before any write. Check also
needs `PSM.FRCE_OFF` clear except PROC1 (RP2350-E19), the watchdog disabled (D1), no PWRUP slot or
AON alarm armed (O1), every wake pad input-enabled and not isolated (O4), and the image Secure.

Sequence (`powman.c:191-233` order, with the abort path the SDK leaves out):

1. Prepare: `BOOT0` and `BOOT3` ← 0; `BOOT1/2` ← software AON divider record; `SCRATCH7` ← record;
   `SEQ_CFG.HW_PWRUP_SRAM0/1` ← 0; PWRUPx in the SDK order, without its pad write (O4); alarm:
   `ALARM` W1C, set the time, `PWRUP_ON_ALARM` = 1, `ALARM_ENAB` = 1 (`powman.c:265-276`; O1
   guarantees it was disabled); `IGNORE` if opted in; AON tick to LPOSC; `VREG_CTRL.UNLOCK` if
   `opts.vreg_unlock`; interrupt enables per the invariants: `STATE` W1C of bits 8 and 9, pending
   bits of lines 44 and 45 cleared (O5 refused them pending at Check; the W1C may have dropped a
   level the HAL caused), then `INTE.PWRUP_WHILE_WAITING`, `INTE.STATE_REQ_IGNORED` and both
   POWMAN lines enabled; W2 check.
2. Request: `STATE` W1C of bits 8 and 9, then write the low 32 bits of the AON time to
   `SCRATCH6` immediately before writing `STATE.REQ`. Read `STATE` and classify it
   by the bits, never by which step read them, the same way at every read in steps 2 and 3:
   `PWRUP_WHILE_WAITING` set → step 4, then `Woken` (a power-up during `WAITING` halts the
   transition and sets both `PWRUP_WHILE_WAITING` and `REQ_IGNORED`, 2350 §6.2.3.1); otherwise
   `REQ_IGNORED` ("if there is a pending power up request, STATE.REQ_IGNORED is set and no further
   action is taken", same section) or `BAD_SW_REQ` set → step 4, then `Rejected`. A debugger
   power-up request that blocks entry therefore reads as `Rejected` whether the first read or a
   later poll sees it, and a wake that aborts an accepted request reads as `Woken` (host test
   `power_down classifies woken before ignored`). **P1-commit:** from one STATE
   snapshot, require `CHANGING = 1`, `STATE.REQ` equal to this call's original P1
   request (SWCORE bit set), and all three abort bits clear (2350 Table 524). Keep
   the original requested state separate from the value written for cancellation.
   Apply this predicate on request and cancel reads. At that
   point software waits for power loss using WFI or an observational poll. It never cancels
   the request, disarms a wake, clears evidence, enters Restore or returns, regardless of
   later reads or expiry of a software bound.
3. Wait: poll for `WAITING`, an abort bit or P1-commit for up to 500 reads, because the request can take
   several `clk_pow` cycles to reach the sequencer (`powman.c:222-233`). Then, with sleep bits
   set, WFI in a loop while `WAITING` with no abort bit. After every read apply step 2
   before deciding whether to retry or whether the bound expired. Only a return still in
   `WAITING` without an abort counts as spurious; past the bound in "Bounded waits" → step 4. No force
   can consume that bound (O5). Whether a WFI that returns at once still counts as "in
   `__wfi()`" for POWMAN is undocumented (*hypothesis*); clearing pending bits before enabling
   (step 1) keeps such returns out of the normal path.
4. Abort or uncommitted timeout. An explicit abort bit allows releasing the wake sources first,
   because a pending power-up request makes POWMAN ignore the next `REQ` write (2350 §6.2.3.1):
   PWRUPx `ENABLE` = 0 and `STATUS` W1C; `PWRUP_ON_ALARM` = 0, `ALARM_ENAB` = 0, `ALARM` W1C. Then
   write `REQ` = `CURRENT` (a request may be cancelled before both processors are in WFI; after
   `PWRUP_WHILE_WAITING` the transition is already halted, 2350 §6.2.3.1); bounded wait for
   `WAITING` and `CHANGING` clear; `STATE` W1C of bits 9 and 8 (the cancel itself may set 8);
   clear the pending bits of lines 44 and 45 and the `INTE` bits the HAL set. Clear `SCRATCH6/7`
   and `IGNORE` only once the cancel is confirmed. After a proven abort, a cancel timeout
   keeps them and leaves the entry for `retry_restore`. Then run general Restore
   (AON tick, enables, sleep bits, the caller's mask).
   A step-3 bound without an abort bit is not cancellation evidence. Keep the wake sources
   armed and request `REQ = CURRENT` only after classifying the latest STATE. Confirm that the
   original request is cancelled before releasing wakes or returning `Timeout`. Confirmation
   requires a post-write STATE with `REQ = CURRENT` and both `WAITING` and `CHANGING` clear.
   Keep wake sources armed while that write propagates. A sample with `REQ = CURRENT`
   in P0 and `CHANGING = 1` is a cancellation in progress, independent of whether the
   hardware actually raises CHANGING for an equal-state request. Continue confirmation
   (2350 §6.2.3.1 and Table 524). If the original request is proven aborted, follow its
   cleanup path. A new `REQ_IGNORED` or `BAD_SW_REQ` after the cancel write can describe the
   cancel itself and does not prove that the original request aborted. If P1-commit is
   observed for the original P1 request, wait for power loss.
   If cancellation remains unconfirmed at the read bound, keep wake sources and boot evidence
   armed and continue read-only observation until commitment, an abort, confirmed
   cancellation, or external reset. D1 disables the watchdog, so an unresolved sequencer
   requires external reset. Returning with an unresolved request could cut power after
   the application resumed. Returns are `Woken` or `Rejected` as classified in step 2,
   or `Timeout` after a confirmed timeout cancellation or an incomplete Restore following
   a proven abort.

HAL wake ownership record in `SCRATCH7`. Publish each claim before configuring the
resource and clear it after disarming. A sleep or dormant alarm uses the same
record without a P1 request or divider payload.

| Bits | Field |
| --- | --- |
| 31:20 | magic `0xA5C`; any other value means no record |
| 19:16 | requested `STATE.REQ`, or zero for an immediate sleep or dormant alarm |
| 15 | alarm armed |
| 14:11 | PWRUP0..3 armed |
| 10 | `IGNORE` set by this request |
| 9 | software AON divider record saved in `BOOT1/2` |
| 8 | timer IRQ owned by sleep |
| 7 | POWMAN state IRQs owned by power-down |
| 6:4 | reserved, 0 |
| 3:0 | format version |

`SCRATCH6` holds the low 32 bits of the AON millisecond time at the request; the time off is the
wrapping difference at boot, valid up to 2^32 ms (about 49.7 days).

Restart: the bootrom boots the flash image normally (RAM images are open question 5).
`capture_boot_evidence` reads `CHIP_RESET` (`HAD_SWCORE_PD`, bit 25, Table 521),
`LAST_SWCORE_PWRUP` and `CURRENT_PWRUP_REQ`, `PWRUP0..3`, `TIMER`, the AON time and
`SCRATCH6/7`. Boot restores the saved software dividers from a valid record only when the
reset evidence confirms the hardware dividers survived. A reset of POWMAN or its timer,
including RUN, or a saved payload without a known retaining reset discards the payload
and leaves source admission unset. A HAL source configuration
or timer start establishes a fresh record using the divider defaults unless the
application programs new dividers (2350 Tables 521, 555 and 560). A running AON timer
passes C3 before entry. For GPIO-only P1 with the timer stopped, Prepare still saves the HAL
record, so any direct divider writes need to match that record when the application starts
the timer and next calls an operation that checks C3. The timer keeps running through boot
when it was running before P1 (2350 Table 521). Boot consumes the valid ownership record
on any reset that retains POWMAN, including watchdog or debugger resets during sleep,
dormant or Prepare (2350 Tables 521–522). Boot disarms the recorded sources and clears
only their interrupt enables and a recorded debugger override. An empty record preserves
application wake configuration. A nonempty record with an unsupported version or invalid
encoding leaves ownership unknown. Boot then disarms all POWMAN wake slots, the AON alarm,
the HAL's POWMAN interrupt enables and debugger override, and erases the retained record
and divider payload. Only a recorded P1 restart with
`HAD_SWCORE_PD` supplies the P1 wake reason or preserves `.powman_persistent` if SRAM1
was kept. It does
not release pad isolation: ISO is released per pin "after the IO logic has been configured"
(2350 §6.2.3.5, §9.7), which `gpio.set_function` already does (`gpio.zig:454-458`).

`wake_reason()`:

| Condition at boot | `cause` |
| --- | --- |
| nonempty record with unsupported version or invalid encoding | `.foreign` |
| `HAD_SWCORE_PD` = 0, with empty or valid record | `.cold` |
| `HAD_SWCORE_PD` = 1, no valid record | `.foreign` (a power-down this HAL did not request) |
| valid record, alarm armed, alarm bit set in `LAST_SWCORE_PWRUP` | `.alarm` |
| valid record, an armed PWRUPx is recorded in `LAST_SWCORE_PWRUP` | `.gpio`, with the pin mask (several may be set) |
| valid record, none of the above | `.unknown` |

It also returns the time off (valid record and running AON timer only) and the raw registers read
at boot. The alarm flag and GPIO status can change during boot. Attribution uses
`LAST_SWCORE_PWRUP` (2350 Table 550), whose description
lists seven sources for its 7-bit field: chip reset, PWRUP0–3, CoreSight and alarm. The
field holds one bit per source in that order, bit 0 to bit 6. The text reads as values, but
the P1 self-test observes the bits: an alarm wake reads bit 6 and a PWRUP0 GPIO wake bit 1. Only a GPIO value naming a slot armed by
the recorded transaction contributes a pin. This preserves GPIO evidence
when the level deasserts before boot.

### Persistent data placement

`.powman_persistent (NOLOAD)` goes in `ram1` (SRAM8, `0x20080000`, 4 KiB; `build.zig` memory
regions, named by `tools/generate_linker_script.zig`), which is in the SRAM1 domain
(`0x20040000`-`0x20081fff`, 2350 §6.5.5). The section exports `__powman_persistent_start__` and
`__powman_persistent_end__`, and an `ASSERT` fails the link if it leaves `0x20040000`-`0x20082000`.
The RP2350 Arm and RISC-V flash scripts provide those bounds. Startup skips clearing when
a custom script omits them. Custom flash scripts that use persistent storage must place the
section in retained SRAM1 and define both bounds. Using
`persistent` in a RAM image or with `microzig.config.stack` in `ram1` is a `@compileError`. The
data survives exactly when `sram1` is kept. Whether the bootrom's flash boot path writes SRAM8 is
a *hypothesis* settled by case "P1, alarm" (pattern kept with SRAM1 on).

### Timing budget

| Quantity | Value | Source (document, section) | Used in |
| --- | --- | --- | --- |
| system TIMER alarm range | matches the low 32 bits: 2^32 µs ≈ 71.6 min; accepted below 2^31 µs | 2040 §4.6.3, 2350 §12.8.3 | W3, `DeadlineTooFar` |
| AON timer and alarm resolution | 1 ms | 2350 §12.10 | W2, time off |
| AON tick switch | up to one tick (1 ms); loses up to 2 periods of the new clock (62 µs to LPOSC) | 2350 §12.10.5 | bounded wait, slept-time error |
| RTC resolution; write latency | 1 s; writes take 2 clk_rtc periods | 2040 §4.8, §4.8.4 | W2, W5 |
| RTC leap test | `YEAR % 4 == 0`; `FORCE_NOTLEAPYEAR` refused (C2) | 2040 §4.8.2 | W4, RTC calendar arithmetic |
| minimum lead AON dormant, P1 | 10 ms each | `low_power.h` `PICO_LOW_POWER_MIN_DORMANT_TIME_MS`, `MIN_PSTATE_TIME_MS` (RP2350) | W2 |
| minimum lead RTC dormant | 2000 ms | `low_power.h` (RP2040) | W2 |
| XOSC startup delay | `DELAY` × 256 cycles: 0.98 ms on the Pico default, about 62.8 ms on the XIAO RP2040 (`xosc_startup_delay_multiplier = 64`) | 2040 §2.16.3, 2350 §8.2.4; `examples/raspberrypi/rp2xxx/src/boards/seeed_xiao_rp2040.zig` | STABLE bound |
| XOSC restart from dormant | > 1 ms on the Pico design | 2040 §2.16.5 | wake latency |
| ROSC restart from dormant | about 1 µs | 2040 §2.17.7 | wake latency |
| ROSC frequency | RP2040 1.8-12 MHz; RP2350 4.6-19.6 MHz, up to 24 MHz randomised; holds while the ROSC fields equal the boot record (C1) | 2040 §2.17.1, 2350 §8.3.1 | loop-count bounds; why D7 refuses a watchdog on ROSC-fed clk_ref |
| glitchless mux switch | 2 cycles of the old source to stop, 2 of the new to start | 2040 §2.15.3.2 | SELECTED bound |
| LPOSC accuracy | ±20 % untrimmed, ±1.5 % trimmed; drift up to ±14 % over temperature, ±20 % over voltage | 2350 §8.4 | AON leads, slept time; why D2 does not count an AON deadline |
| clk_rtc in `.xosc_for_rtc` | 12 MHz / 183.25 = 65484.3 Hz, the default's frequency | `clocks/rp2040.zig:361-370` (arithmetic) | divider |
| UART TX drain | 32 entries × 10 bit times at the programmed baud | 2040 §4.2, 2350 §12.1 | UART `Busy` bound |
| time off range | 2^32 ms ≈ 49.7 days | `SCRATCH6` width | `wake_reason` |
| watchdog time left | `remaining_us()`, a `u24` of µs; RP2040: the load minus the TIMER time spent enabled since the last `LOAD` write (D6); RP2350: `CTRL.TIME` | SDK `hardware/watchdog.h:147` (RP2040 returns the last value set) | D2 |
| sleep Restore margin against the watchdog | 1 ms | author's choice: a sleep's Restore runs no clock waits | D2 |
| dormant budget against the watchdog (`.xosc` only, D7) | sum of the TIMER-time bounds of Prepare's and Restore's waits + 1 ms | Bounded waits table; 2040 §4.7.2, 2350 §8.5.1 (one tick for both counters) | D8 |
| cost of one register read | APB reads take at least 3 cycles and can stall. After 65,535 cycles the bridge abandons a stalled transfer with a bus fault | 2350 §2.1.4 | why D8 bounds in TIMER time, not reads |

### Bounded waits

Two kinds of bound, chosen by whether the watchdog counts during the wait:

- With the watchdog enabled, sleep and `.xosc` dormant bound Prepare and Restore waits in system
  TIMER microseconds. The TIMER counts the watchdog's own 1 µs tick (C1, D2, D7, D8).
- Otherwise a bound counts loop iterations at the fastest clock the step can run on (the ROSC
  maximum while clk_sys is on ROSC, valid while the ROSC fields match the boot record, C1),
  because the system TIMER tick is wrong or stopped until clk_ref is restored. Such a bound only
  has to end the wait; a read slower than assumed makes it longer, never shorter.

Restore releases wake sources before its waits (Restore record step 1). P1 timeout
confirmation before Restore retains them. The Bound column
gives the time or read limit.

| Wait | Code | Bound | Source | On expiry |
| --- | --- | --- | --- | --- |
| XOSC `STABLE` | `clocks/common.zig:46` | 2 × the startup delay | 2040 §2.16.3 | `Timeout`, `restore_failed` |
| clock mux `SELECTED` | `clocks/common.zig:200,207,213`; `clocks/rp2040.zig:259,266`; `clocks/rp2350.zig:279,286` | 1 ms (4 cycles at 4 kHz) | 2040 §2.15.3.2 | `Timeout`, `restore_failed` |
| Auxiliary clock settle with TIMER | `clocks/common.zig` | settle interval and an independent read bound | RP2040 §2.15.3.2 and RP2350 §8.1.3.2 | `Timeout`, `restore_failed` if the read bound expires before the interval elapses |
| ROSC or XOSC stopped (`STATUS.STABLE` clear) in dormant Prepare; ROSC `STABLE` after its restart | `low_power_clocks.zig` | 1 ms (author's choice; ROSC restarts in about 1 µs, timing table) | 2040 §2.17.7 | `Timeout`; Prepare goes to Restore |
| PLL lock | `pll.zig` | provisional 10 ms acquisition budget; on RP2350 this includes a 100 µs lock qualification interval with the postdivider enabled, restarted on a live or latched unlock | RP2350 §8.6.4–5 defines live lock and W1C loss-of-lock status but gives no settling interval; qualification is a HAL policy (OQ16) | `Timeout`, `restore_failed`. Disable the RP2350 postdivider so a retry must qualify the output before routing it. |
| `RESET_DONE` | `pll.zig:38,43`, `resets.zig:116` | as PLL lock; the self-test prints each PLL's maximum reset read count | open question 16 | `Timeout`, `restore_failed` |
| RTC `RTC_ACTIVE`, `MATCH_ACTIVE` | `rtc.zig` setters | 4 periods of the clock record's clk_rtc; no write and no wait only when the enable bit and the active bit both equal the target; a target that does not hold with no clk_rtc in the record → `Timeout` without a write | 2040 §4.8.4 (2 periods) | `Timeout` from the setter and its `wall_clock` wrapper, never a panic (application setters only; Restore never waits on the RTC, W5) |
| RTC `MATCH_ACTIVE` in Prepare | `rtc.zig` | two recorded clk_rtc periods + 1 ms, with an earlier system TIMER deadline taking precedence. Use the recorded read bound if no TIMER is available | 2040 §4.8.4 | `DeadlineTooClose` if the TIMER deadline passed, otherwise `Timeout` |
| Cortex-M33 `WICENACK` in Prepare | `low_power_irq.zig` | 1 ms with a running TIMER, otherwise 150,000 reads | 2350 §3.7.5.1 | `Timeout` |
| AON `USING_*` after a tick switch | `always_on_timer.zig`, as `powman.c` | 2 ms | 2350 §12.10.5 (1 tick) | `Timeout`, `restore_failed` |
| POWMAN acceptance after the request | `low_power_powman.zig` | 500 reads | `powman.c:222-233` | classify the last read first; P1-commit never returns; otherwise step 4 with wakes retained until abort or confirmed cancel |
| POWMAN `WAITING` poll, self-test poll-only path | `low_power_powman.zig` | TIMER deadline or independent read bound after acceptance | self-test only | classify the last read; P1-commit never returns; otherwise step 4 |
| POWMAN cancel confirmation | `low_power_powman.zig` | 500 reads (SDK `WAITING` bound, `powman.c:191-233`); `CHANGING` with `REQ = CURRENT` in P0 remains a cancel in progress | open question 16 | after a proven abort, `Timeout` with evidence retained; otherwise preserve wakes and continue read-only observation, with external reset required if unresolved. P1-commit applies only if STATE still names the original P1 request and meets its predicate. |
| P1 step-3 WFI loop: spurious returns (no abort bit, still `WAITING`) | `low_power.zig` | 16 returns (author's choice; a real wake sets an abort bit, nothing else is enabled and no force is present, O5) | none: the datasheet does not bound `WAITING` | step 4; `Timeout` only after a confirmed cancel |
| UART `BUSY` | `low_power.zig` Check | UART TX drain | timing table | `Busy` |

### Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| 2040 §2.11.3, 2350 §6.5.3 | stop the PLLs before their reference oscillator | `dormant plan stops PLLs first` |
| 2350 §6.5.3.1 | only the oscillator written DORMANT restarts; Restore re-inits the others | `dormant plan restarts stopped oscillators` |
| 2350 §6.5.3.1 | AON wake is the event: lead W2 checked after the last switch | `aon lead rejects now + lead - 1` |
| 2040 §4.6.3, 2350 §12.8.3 | system TIMER deadline below 2^31 µs; passed while arming → `DeadlineTooClose` | `timer deadline boundaries` |
| admission (C0) | no GPIN source, clk_ref XOSC / 1, `ref` and `sys` set, `input.freq` derived from the config | compile tests `low_power rejects gpin clock source`, `low_power rejects divided clk_ref`, `low_power rejects partial clock config` (an `output_to_gpio` result), `low_power rejects declared input freq` |
| admission (C1), 2040 §4.7.2, 2350 §8.5.1 | no clock record, another config's record (a partial apply included), or any compared generator, PLL, XOSC, ROSC, `RESUS`, `WAKE_EN` or tick field different refuses; an omitted generator is not compared; dormant refuses an omitted PLL that is powered up; a failed `apply` clears the config part; `apply` never touches the tick part | `check refuses clocks outside the record` (one case per compared field), `check ignores generators the config leaves null`, `clock record cleared by failed apply`, `apply keeps tick record` |
| PLL restore, RP2350 §8.6.4–5 | clear loss-of-lock latches when starting qualification and keep consumers off the PLL until live lock holds through qualification; loss of lock restarts qualification within the same wait budget, and C1 still requires live lock | `RP2350 PLL restore waits past an initial lock followed by the dormant GPIO refusal` |
| admission (C2), 2040 §4.8.2, §4.8.4 | no RTC record, a transitional state, `RTC_ENABLE` ≠ `RTC_ACTIVE`, `FORCE_NOTLEAPYEAR` set, `CLKDIV_M1` or the recorded frequency not `opts.clocks` clk_rtc's refuses an RTC wake; a matching `.disabled` record is `WakeSourceStopped`; a GPIO-only dormant reports no slept time | `check refuses rtc outside the record`, `dormant slept time needs admitted rtc` |
| admission (C3), 2350 §12.10.5, §12.10.7 | a GPIO 1 kHz tick, 1 Hz sync, `DRIVE_LPCK`, or a source or frequency register different from the AON record refuses | `check refuses aon outside the record` |
| 2040 §4.8.4 | RTC setters bound waits from the clock record's clk_rtc; no write only when the enable and active bits both equal the target, and the record path as tabled; no clk_rtc → `Timeout` without a write | `rtc wait bound from clock record`, `rtc setter in target state does not wait`, `rtc setter after timeout writes` (enable `Timeout`, then `disable` with `RTC_ACTIVE` = 0 and `RTC_ENABLE` = 1 writes and waits), `rtc setter record per path` |
| 2040 §4.8.5.5 | RTC dormant wake only with `.xosc_for_rtc` (clk_rtc stops otherwise) | compile test `dormant rtc wake needs xosc_for_rtc` |
| 2040 §4.8.2 | one leap predicate (`YEAR % 4 == 0`) for year bases and months; Feb 29 in a year not divisible by 4 is not a target | `rtc seconds across year end`, `rtc target rejects feb 29 when not leap`, `rtc target field ranges` |
| 2040 §4.8.3, §4.8.4 | RTC release clears `INTE` before `MATCH_ENA` and never waits | `rtc release order` |
| ownership (O1) | an armed RTC or AON alarm, PWRUP slot, or the HAL's TIMER alarm refuses every call, `.any_irq` and GPIO-only included | `check refuses armed alarm outside request` |
| 2040 §2.19.3, 2350 §9.5 (O2, O3) | any foreign enable on the GPIO line, either dormant bank, or a requested pin's three routes refuses | `check refuses foreign gpio route`, `check refuses qspi dormant enable` |
| 2350 §9.7 (O4) | a wake pin with `IE` = 0 or `ISO` = 1 refuses | `check refuses unusable pad` |
| O5 | a force or (Arm) a pending bit on a HAL line refuses | `check refuses forced or pending line` |
| 2040 Table 89, 2350 Table 195 | SysTick `CTRL` is read once per call, `.any_irq` and refused calls included (the read clears `COUNTFLAG`); Restore writes the recorded value back without a read; `.any_irq` writes nothing | `systick ctrl read once` |
| O5, Armv6-M / Armv8-M WFI wake-up events | `PENDSTSET` with `TICKINT` = 0 refuses every call; with `TICKINT` = 1 under `.any_irq` it is an application wake | `check refuses pending systick without tickint` |
| 2350 §3.8.1.23 (Hazard3 `wfi` ignores `mstatus.MIE`) | `.any_irq` with `mie.MEIE` = 0 at entry disables application `MEIEA` lines; application wakes use the recorded `mie` | `any_irq with meie clear at entry disables application lines` |
| ownership (core 1) | `unpark` sets `.unparking` before the push; Check refuses `.unparking` until `park` stores `.running` | `check busy after unpark before core 1 runs` |
| 2040 §2.14 and §4.7.2, 2350 §8.5 (D1-D8) | watchdog: only a TIMER deadline counts; pause and debug-pause agreement; TIMER writes, pause state changes and HAL resets invalidate the RP2040 estimate; dormant only on `.xosc`, with the TIMER-time budget | `watchdog rules`, `watchdog remaining across disable`, `watchdog remaining across timer write`, `watchdog stamp is invalid after TIMER reset`, `watchdog dormant only on xosc`, `watchdog dormant restore budget boundary` |
| Restore record | Restore and `retry_restore` touch only recorded, not-done entries; wake sources released before Restore waits, after pre-Restore P1 timeout cancellation confirmation when required | `restore record order`, `retry skips released sources` |
| 2350 §12.10.4 | disable the alarm before setting its time; `ALARM` is W1C | `aon alarm write order` |
| 2350 §12.10.3 | read UPPER, LOWER, UPPER; retry on change | `aon get_time tear` |
| 2350 §12.10.3 | write `SET_TIME` only while stopped | `aon set_time stops first` |
| 2350 §12.10.3 | a write of `RUN` = 1 reloads `SET_TIME`: no write of `TIMER` carries `RUN` except start | `aon writes never reload` |
| 2350 §12.10.5.1 | write `LPOSC_FREQ`/`XOSC_FREQ` only with `RUN` = 0 or that source unused | `aon freq precondition` |
| 2350 Table 524, Table 507 | `REQ` = Pc.m bits, 1 = off; kept domains must be on now | `pstate encode` |
| 2350 §6.2.3.1 | abort: cancel by writing `REQ` = `CURRENT`; evidence cleared only after the cancel is confirmed | `power_down abort keeps evidence on timeout`; hardware: case "P1, wake while waiting" |
| 2350 §6.2.3.1 | On reads after the original request and before any cancel write, `PWRUP_WHILE_WAITING` → `Woken` takes precedence over `REQ_IGNORED` or `BAD_SW_REQ` → `Rejected`. Neither rejection bit alone proves the original request aborted after the cancel write. | `power_down classifies woken before ignored`; host traces with each of `BAD_SW_REQ` and `REQ_IGNORED` raised by cancellation while the original request can still be WAITING. Assert no `Rejected`, wake release, or return based on either bit. |
| 2350 Table 524 and §6.2.3.1–2 | P1-commit: `CHANGING=1`, `REQ` equals this call's original P1 request (SWCORE bit set), and all abort bits are clear. Preserve wake configuration and evidence and never return or enter Restore. A P0 cancel's own CHANGING continues confirmation. | host traces for immediate and late commitment, the timeout boundary, and the cancel race. Exercise cancel-induced CHANGING with `REQ = CURRENT` in P0 after either wait bound and assert no commit, then confirm cancellation and Restore. Assert no writes to wake or evidence registers after true commitment. |
| HAL policy (OQ18), 2350 §6.2.3.2 | P1 GPIO wake is level-only | compile test `power-down-rejects-edge` |
| 2350 Table 550 | Decode `LAST_SWCORE_PWRUP` as one bit per source (bits 1–4 for PWRUP0–3, as observed on hardware) and count only a GPIO slot armed by the recorded transaction. | `last POWMAN GPIO wake survives cleared live status` |
| 2350 Table 523 | write `SEQ_CFG` before every request | `power_down plan writes seq_cfg` |
| 2350 §5.2.3 and Table 555 | zero `BOOT0` to disable the vector and save the HAL divider record in `BOOT1/2` | `P1 divider payload leaves the POWMAN boot vector disabled` |
| 2350 §6.2.3.5, §9.7 | release pad isolation per pin after configuring it, not at boot | `gpio.set_function` existing test |
| 2350 §6.3.2 | `VREG_CTRL.UNLOCK` cannot be relocked; "needed for low-power mode" is the SDK's comment (`low_power.c:119-127`), not the datasheet's | none: option, open question 6 |
| 2350 Table 544, §12.10.1 | Secure image only | compile test `non-secure-rejects-low-power` |
| 2040 §2.11.5.1, 2350 §6.5.6.1 | deep sleep on both processors; Hazard3 `DEEPSLEEP` on core 0 only | none: case "sleep, core 1 parked" |
| NO_SLOP §2.1 | W1C bits written alone | `aon w1c not rmw` |

The decisions above are pure functions of the request and a register snapshot (a "plan" in
`low_power_plan.zig`), so the host tests run on the plan.

### Errata

| Erratum | Effect here | Handling |
| --- | --- | --- |
| RP2040-E1 | watchdog counts down twice per tick | `watchdog.zig` scales `LOAD`; D6 counts TIMER time |
| RP2040-E7 | ROSC/XOSC COUNT unreliable | `xosc.wait_cycles` stops using COUNT (`clocks/common.zig:56`); waits count loop iterations or system TIMER time (Bounded waits) |
| RP2040-E10 | ROSC BADWRITE unreliable | not read |
| RP2040-E13, RP2350-E5, -E8 | DMA ABORT and CHAIN_TO hazards | busy DMA → `Busy`, never aborted |
| RP2040-E16, RP2350-E12 | USB needs clk_sys > 48 MHz | Restore re-applies the full config before the app re-inits USB |
| RP2350-E4 | core 1 must not set `DEEPSLEEP` | `DEEPSLEEP` on core 0 only; `park` uses `POWERDOWN` |
| RP2350-E9 | bank 0 leakage with input enabled (A2) | `opts.isolate_pins`, open question 8; never a wake pin |
| RP2350-E19 | POWMAN boot hangs if FRCE_OFF bits other than PROC1 are set (A2) | Check, `Busy` |

### Prerequisite fixes in `always_on_timer.zig`

Each lands with a host test before `low_power` uses the timer.

- Read-modify-writes of `TIMER` that write back a set W1C `ALARM` bit and so clear a pending
  alarm: `set_clock_source` (lines 37-51, mask `0xffff`), `enable` (167-172, `0xffff`), `disable`
  (175-180, `0xfffd`), `alarm.enable` and `alarm.disable` (199-212, `0xffef`), and through them
  `set_time` (157-164) and `alarm.set_time` (229-236); `set_power_up` and `clear_power_up`
  (257-270, `0xffdf`). The same writes also write back `RUN` = 1 while the timer runs, and
  "writing a 1 to TIMER.RUN loads the values from the SET_TIME registers" (2350 §12.10.3), so
  each can also jump the time to a stale `SET_TIME`. Fix: single-bit changes through the SET/CLR
  aliases with the password, which write no other bit. `alarm.clear_expired` (244-249) is already
  correct.
- `set_clock_source` stops the timer and sets `RUN` again, reloading `SET_TIME` (2350 §12.10.3).
  Fix: switch the tick with the `USE_*` strobes while running, as `powman.c` does; no stop is
  needed (2350 §12.10.5.1).
- `set_use_1hz_clock` (74-80) writes the password `0x5afe_000` instead of `0x5afe_0000`.
- `set_lposc_frequency` and `set_xosc_frequency` (107-113, 132-138) multiply Hz by 1000 instead of
  dividing, `@truncate` a float, and skip the `RUN`/`USING_*` precondition (2350 §12.10.5).
- `get_time` (146-150) reads LOWER then UPPER and can tear (2350 §12.10.3).

## Prior art

- [`esp32h2-sleep.md`](esp32h2-sleep.md): one chip-wide foreground transaction, `Busy` for live
  owners, raw evidence before clearing latches, wake cause from the boot, app-owned USB recovery.
  Reused as is; the phases differ because RP2xxx SLEEP and DORMANT return in place.
- [`esp32c6-lp-core.md`](esp32c6-lp-core.md): boot evidence captured before init, one writer per
  retained word. Reused for `SCRATCH6/7` and `.powman_persistent`.
- pico-sdk 2.3.1 `pico_low_power`: register sequences (`low_power_setup_clocks_for_dormant`,
  `low_power_wake_from_dormant`, `runtime_init_low_power_reboot_check`), the dormant sources, the
  `SLEEP_EN` keep sets, the minimum leads and AON-only-on-LPOSC admission (OQ13). The HAL uses masked
  WFI instead of the unmasked loop, a lead measured after the last switch, a missed-deadline
  check, core 1 and DMA checked, USB and stdio left to the app, clk_rtc kept at its configured
  frequency, slept time reported, P1 wait abort handled.
- Pico SDK `runtime_init_rp2350_sleep_fix` (`pico_low_power/low_power.c`) supplies the
  paired SRAM store/WFI. The HAL identifies `FLASH_UPDATE` from ROM boot info
  and borrows a non-pending software IRQ to preserve the application's pending bits.
- Narrower than the SDK on wake ownership, deliberately. The SDK takes what it needs and
  overwrites the application: `low_power_sleep_until_timer` claims any unused alarm
  (`low_power.c:270`); `aon_timer_enable_alarm` replaces an armed RTC or AON alarm and its handler
  (`aon_timer.c:111-172`, `rtc.c:146-176`); `low_power_sleep_until_gpio_pin_state` and the dormant
  variant set the pin's input enable and install the shared GPIO callback (`low_power.c:376-423`,
  `632-670`); with `exclusive` off they leave every other interrupt live, and with it on they
  re-enable the saved mask without regard to what it now holds (`low_power.c:201-214`). It does
  not look at forces, pending bits, other GPIO routes, the QSPI bank, pad isolation or the
  watchdog. This HAL instead refuses (rules C0-C3, O1-O5, D1-D8): an armed alarm or PWRUP slot, any other
  GPIO enable on the wake line or the dormant route, a pin enabled for another route, a force or
  pending bit on a wake line, an unusable wake pad, and a watchdog that only an AON or RTC deadline
  would bound. Earlier attempts to accept and preserve such state (keeping a caller's alarm as an
  `.any_irq` backstop, sharing the GPIO line with other pins, replaying pending bits, converting
  AON milliseconds into watchdog time) each produced wake sources that could not fire, wakes the
  HAL did not own, and lost or duplicated application interrupts. Refusal costs the application one
  disable call before entry; it keeps the state the HAL reasons about to what it armed itself.
- Narrower than the SDK on configuration, deliberately. The SDK's dormant path never looks at the
  application's clocks: it moves clk_ref and clk_sys to the dormant source and on wake calls
  `runtime_init_clocks()` (`low_power.c:425-541`), so whatever the application had configured is
  replaced by the SDK's boot configuration; it offers a GPIO 1 kHz AON tick and 1 Hz sync
  (`powman.c:165-175`) and lets `low_power` run over them. This HAL instead admits only the clock
  tree, RTC and AON setup it applied and recorded (rules C0-C3): no GPIN clock source, clk_ref on
  XOSC / 1, no AON GPIO time reference, no `FORCE_NOTLEAPYEAR`, and registers that still match the
  record. Each of those was, in an earlier revision, a configuration Check tried to validate in
  general and missed a case of: a GPIN feeding clk_sys or clk_ref, a divided clk_ref under the
  watchdog budget, a clk_rtc other than the one the RTC bounds assumed, an RTC part-way through a
  disable, an AON reference pad. The allow-list costs an application with such a configuration
  the call (`UnsupportedConfig`); it keeps every rate the HAL computes with to one it set itself.
  In return Restore puts back exactly what the application applied, where the SDK puts back its
  own defaults.
- pico-sdk `hardware_powman/powman.c`: race-free timer read, `WAITING` poll bound, GPIO wakeup and
  alarm enable order, `SEQ_CFG` write, LPOSC trim from OTP
  (`powman_timer_set_1khz_tick_source_lposc_with_hz`). Reused, except that `powman_enable_gpio_wakeup`
  sets the pad's input enable and this HAL requires it set already (O4).
- pico-extras `pico_sleep/sleep.c`: the older API; nothing reused beyond the SDK's version.
- `hal/multicore.zig:launch_core1`: the PSM reset of core 1 (lines 103-105) stays the only way to
  stop it; `park` adds a cooperative state instead of forcing it off.

## Shared patterns

- [`interrupts.md`](interrupts.md): the critical-section idiom (`defer cs.leave()`) and Hazard3
  external-interrupt enables used at entry.

## Evidence

The `low_power_selftest` fixture reports PASS/FAIL per case over USB CDC.
The host runner is in `port/raspberrypi/rp2xxx/tools/pio-hwtest/`.
Every dormant and P1 case takes USB down, so the runner reopens the board by its original USB
serial number; the firmware derives the serial from the board ID and keeps it across restarts.
Each mode-entry case requires evidence that the gated counter slowed or stopped
relative to a running reference. The sleep, platform-timer and core 1 cases use
PWM `CTR` or the system TIMER with the RTC, AON timer or an ungated TIMER as
appropriate. The wired guarded XOSC witness compares the Pico system TIMER
with the C6 SYSTIMER on an independent clock. GPIO wakes drive themselves
unless the case explicitly uses the wired C6 fixture. The hooks that skip the raw re-check
(test builds only) still require a working timer backstop. The guarded XOSC
companion case preserves the raw re-check and uses the C6 stimulus with the
manual recovery procedure below. Each case configures the AON tick
source and every other input it depends on at its start, so a repeated run does not inherit the
previous case's state. The bootrom-wait sleep runs before launching core 1, and skips on a
repeat command if core 1 was already launched. The bootrom-wait P1 case uses the reset from the
last alarm case and reports a failure if that reset did not leave core 1 in bootrom wait.

Fixture rules:

- Before every step that can hang (dormant, P1), the fixture writes the case and step marker to
  `WATCHDOG.SCRATCH0` and, on RP2350, to application-owned `POWMAN.SCRATCH5`. This lets the next
  boot print the failing step after a recovery reset clears the watchdog.
- Watchdog recovery reports the retained case and step. The RP2350 Arm fixture
  selects flash boot after watchdog reset (§5.2.4.1) and prints reset status,
  last power-up and SCRATCH7 in one CDC record. The XIAO RAM fixture selects
  its retained SRAM entry point (§2.8.1.1).
- The INFO-only `xosc_gpio_comparison` reports both GPIO latches. GPIO21 uses
  GPOUT0 to supply the wake and GPIO2 is a pulled-down static control
  (RP2350 §9.5). The C6 supplies the delayed watchdog witness. D7 freezes
  the watchdog in XOSC dormant, so a failed external wake requires manual
  recovery.
- The RP2040 platform-timer and core 1 RTC SLEEP witnesses suspend the fixture watchdog only around the
  RTC/TIMER sleep call. The TIMER remains armed as an independent backstop. The watchdog
  is re-armed on both success and error. Intentional D-rule refusal tests stay guarded.
- The P1 slot ownership probe uses a valid, inactive GPIO level. The reset source selector is
  invalid and ignored by the hardware (RP2350 Table 548). Force probes release their peripheral
  source before acknowledging the pending NVIC bits on the lines they own.
- For the ordinary suite, the runner identifies the board, sends one `r` and
  reads until SUMMARY or timeout. It reopens Pico CDC by USB serial and retries
  a write only if the port confirmed zero bytes sent. An unexpected reset reports
  `TEST <case> FAIL hang at <case>/<step>` and waits for a new command. Only the P1
  tests carry a stage across their expected wake reboot. XIAO watchdog
  recovery from `busy_and_stopped` reports its failure and resumes the remaining cases. The runner counts the
  Pico's ordinary TEST lines across those boots. SUMMARY ends the ordinary suite.
  Under the companion design, the ordinary GPIO21/GPIO2 comparison runs as
  `xosc_gpio_comparison` and emits INFO only, including any failure or recovery
  report. The ordinary TEST count excludes it. The separate, opt-in wired
  witness runs after SUMMARY with its own timeout and reserves
  `dormant_xosc_guarded` for the single host-generated TEST verdict.
- The RTC fixture reports whole seconds and cannot resolve one clk_rtc period per switch; that
  limit is stated with the `.xosc_for_rtc` hypothesis, not hidden by a pass.

| Case | XIAO RP2040 (RAM UF2, USB CDC) | Pico 2 W (flash UF2, USB CDC) |
| --- | --- | --- |
| sleep, timer | system TIMER alarm (PWM witness); RTC alarm (TIMER witness) | system TIMER alarm; AON alarm |
| sleep, GPIO edge | PWM output on a pin with input enabled: log counter and TIMER progress with `CLK_SYS_PWM` gated, then repeat with it in `opts.keep` and require the PWM edge to wake SLEEP | same |
| sleep, core 1 parked / never launched | AON-less: RTC alarm, TIMER witness | AON alarm, TIMER witness |
| deadline boundaries | Past and out-of-range system TIMER deadlines are refused. After verifying the RTC LOAD, a midnight target one second across year end reaches the lead check and is refused before midnight without a DORMANT write. A target three seconds after loading the pre-midnight date causes one DORMANT write and wakes by RTC at the requested date and time. Feb 29 in a year not divisible by 4 returns `InvalidDeadline`. | Same system TIMER refusals. An AON target one millisecond below the dormant lead returns `DeadlineTooClose`. |
| `UnsupportedConfig` refusals | each refused, then accepted after the application re-applies through the HAL: `CLK_REF_DIV` written directly after boot (`hal.clock_config.apply()` restores it); `preset.output_to_gpio(.{ .gpout0 = ... }, hal.clock_config).apply()` (then accepted after applying the full `Global` with `gpout0` and passing it as `opts.clocks`); `CLK_RTC_CTRL.ENABLE` cleared directly with the RTC running; `opts.clocks` a different config from the one applied; an RTC wake before any `rtc.apply`; `FORCE_NOTLEAPYEAR` set directly; `rtc.disable` returning `Timeout`, then an RTC wake (needs `rtc.enable` first). A refused call writes nothing: the case checks SLEEP_EN, the alarm registers and the pad registers unchanged | same for the clocks rows; AON: `set_use_1hz_clock(true)` with an AON wake (the bit is enough; no reference needed); `LPOSC_FREQ_KHZ_INT` written directly; each followed by a successful call after `set_use_1hz_clock(false)` or the frequency setter |
| ownership refusals | armed RTC alarm with a GPIO-only dormant → `WakeSourceOwned`; a `PROC1` edge enable on the wake pin → `WakeSourceOwned`; an `INTF` force on the TIMER alarm → `WakeIrqForced`; input-disabled wake pin → `WakePinUnusable`; each followed by a successful call after the application releases the state | same, plus an armed AON alarm and a PWRUP slot with a GPIO-only `power_down`, a QSPI dormant enable, an isolated wake pad |
| watchdog | sleep with a TIMER deadline inside and outside `remaining_us()`; `pause_during_debug = false` → `WatchdogConflict`; RTC-only sleep with the watchdog on → `WatchdogConflict`; `system_timer.write` after a `LOAD` → `WatchdogConflict` until the next `update`; report the remaining budget after petting, pausing and resuming; match activation at the applied RTC rate with a guarded TIMER backstop; `.xosc_for_rtc` dormant with the watchdog on → `WatchdogConflict` | same; AON-only sleep with the watchdog on → `WatchdogConflict`; `.rosc` and `.lposc` dormant with the watchdog on → `WatchdogConflict`; `.xosc` GPIO wake with watchdog enabled; the C6 witness must establish delayed wake and bounded Restore |
| dormant, timer | `.xosc_for_rtc` + RTC alarm, RTC drift over repeated cycles (mode unverified until it passes) | `.lposc` + AON alarm, TIMER witness stands still |
| dormant, GPIO edge | `.xosc_for_rtc` only: GPOUT3 from `xosc_clksrc` (aux 5) at about 1 Hz on GPIO 25, set as `gpout3` with source `.src_xosc` in one full `Global` (boot config plus `gpout3`) that the case applies and passes as `opts.clocks`, repeated until the RTC has advanced several seconds while the TIMER has not (*hypothesis* that GPOUT runs with clk_sys stopped) | `.lposc`: GPOUT0 on GPIO 21 from `lposc_clksrc` (aux 7), set as `gpout0` with source `.src_lposc` in the same way, same check against the AON timer |
| dormant, GPIO with `.xosc`/`.rosc` | gap: every on-chip clock stops (2040 §2.11.3), so no pin can toggle without wiring | `.xosc`: arm the pulled-down, undriven rising-edge input alongside GPOUT0 on GPIO21. The INFO-only `xosc_gpio_comparison` records whether each input latched. The timed `.xosc` witness uses C6-driven GP16 and a return mark on GP17. No separate RP2350 `.rosc` GPIO witness. |
| dormant, GPIO level asserted at entry | pull-up on a free pin: (a) normal path returns without dormant; (b) hook skips the re-check, RTC backstop | same, AON backstop |
| dormant, RTC already matching | hook: seconds-only alarm on the current second; wake at once vs after 60 s says level vs event | n/a |
| AON tick switch keeps time | n/a | AON time continuous across LPOSC ↔ XOSC switches |
| P1, alarm | n/a | each `domains` set: `wake_reason` `.alarm`, raw `LAST_SWCORE_PWRUP` logged, time off, pattern in `persistent` kept only with `sram1`, `SCRATCH0` kept |
| P1, GPIO level | n/a | `EXT_CTRL` (2350 §6.2.3.4) drives the PWRUP pin itself after power-down (*hypothesis* that its own output reaches the PWRUP input) |
| P1, wake while waiting | n/a | a lead one ms short is rejected; a hook holds core 1 awake and polls from the requesting core until the abort latches (request acceptance bounded at 500 STATE reads, then `WAITING` bounded by TIMER time and an independent read limit); Arm alarm in `WAITING` → `Woken`; log the lead-check-to-request time, state and cancel reads, and POWMAN line. Hazard3 uses the committed-transition characterization below, including post-reboot evidence. Hardware `Woken` coverage is Arm only for the observed path. |
| P1, core 1 parked / never launched | n/a | the second gates the bootrom-wait rule |
| P1, debugger | n/a | probe attached with `IGNORE` set by the test; once with the probe detached |
| `Busy` and stopped sources | DMA busy, USB enabled, core 1 running, RTC stopped; a call with interrupts off returns with them off; a call from an ISR → `Busy` | same (Hazard3 build also), plus AON `RUN` = 0 → `WakeSourceStopped` |

## C6-timed guarded XOSC witness

Use an ESP32-C6 Super Mini as an independent timing and wake source.
Connect C6 GPIO4 to Pico GP16 and Pico GP17 to C6 GPIO5, with common
ground. Reserve these pins for this witness. Leave GP14 and GP15 untouched and exclude GPOUT0 on GP21 from the wake set. Use the boot clock config
and arm GP16 rising only. The C6 drives GP16 actively low before arming
and between runs, including on RP2350 A2 (erratum RP2350-E9). Leave the
static GPIO2 control in the separate INFO-only `xosc_gpio_comparison` diagnostic.

Flash the C6 direct-boot image built from
`examples/espressif/esp/src/rp2350_xosc_witness.zig`. Reuse the ESP examples'
GPIO and SYSTIMER APIs (`selftest_gpio_irq.zig`, `systimer.zig`) and USB
Serial/JTAG report path (`systimer_usb_report.zig`). Keep the C6 awake on its
own time base. The runner verifies both serial identities, opens C6 USB
Serial/JTAG with RTS and DTR deasserted, disables hardware flow control and
keeps that port open without toggling either line. This avoids relying on
whether control-line assertion can reset the C6. C6 resets during the witness
are outside the supported fixture conditions. A reset or disconnect that the
runner detects invalidates the run. A silent C6 reset after preflight may
remove the stimulus and require a manual Pico power reset.

The runner follows this command sequence after the ordinary Pico SUMMARY.
Commands are newline terminated. Use a fresh protocol identifier for each attempt and
keep only one attempt active on either board. Bound each preflight reply
wait to one second.

1. While the C6 stimulus is disarmed, send `xosc-check <id>` to the C6.
   Wait for `C6 XOSC CHECK_READY id=<id>`, then send
   `xosc-strobe-check <id>` to the Pico. The Pico briefly drives GP17
   high and back low while awake. The C6 checks both transitions on GPIO5
   and replies `C6 XOSC PREFLIGHT id=<id> status=ok`. This step must precede
   arming so its rising edge cannot consume the dormant strobe.
2. Send `xosc-arm <id>` to the C6 and wait for
   `C6 XOSC ARMED id=<id>`. The C6 acknowledges only with GPIO5 low and
   GPIO4 actively driven low. It listens for a single dormant strobe and
   expires the arm after five seconds if none arrives. An expired or
   mismatched arm drives GPIO4 low and returns to disarmed.
3. Send `xosc-run <id>` to the Pico only after the matching C6 acknowledgement.
   The Pico configures GP16 as an enabled input and GP17 as SIO output low.
   It requires GP16 initially low, clears its old edge latches, and replies
   `INFO XOSC READY id=<id>` while awake. The host then sends
   `xosc-pulse <id>` to the armed C6. The C6 accepts this command once for
   the matching ID and drives GPIO4 high for 10 ms, then actively drives
   it low. The Pico must observe the fresh low–high–low pulse within one
   second of READY. A low level alone cannot authorize entry. After the
   pulse the Pico clears its preflight latches and still applies D7, D8 and
   the final raw wake check. A refused or expired command produces an INFO
   report with zero DORMANT writes. Ordinary `r` never dispatches this path.
   On an incomplete handshake the host sends `xosc-disarm <id>` to cancel
   the matching C6 attempt before the strobe. The C6 then drives GPIO4 low.
   The runner never replays an accepted `xosc-run` command.

| Phase | Pico 2 W | C6 |
| --- | --- | --- |
| Prepare | After successful preflight, print the protocol identifier and GPIO baseline before USB goes down. At the final entry mark, a self-test-only hook samples TIMER and raises GP17 immediately before the XOSC DORMANT write, after the raw wake check. Count the DORMANT write and keep GP17 high through DORMANT. | After the GPIO4 preflight pulse has ended, latch the single rising strobe on GPIO5 and schedule GPIO4 high 500 ms later on SYSTIMER. Record the actual drive timestamp. An edge before the preflight pulse ends invalidates the attempt. |
| Wake | At the earliest test hook after XOSC restarts, before clock Restore or log output, drive GP17 low and sample TIMER and the GP16 wake latch. Restore normally. Print the measurements as INFO. | Timestamp the falling GP17 wake mark on GPIO5 using the same clock. Retain the first mark. If it arrives before the stimulus, cancel the output transition and report early. Otherwise hold GPIO4 high until the mark or until 750 ms from the strobe, then actively drive it low. |

The C6 reports
`C6 XOSC id=<id> strobe_us=<n|none> drive_us=<n|none> wake_us=<n|none> status=<ok|early|timeout|invalid>`.
The Pico reports
`INFO XOSC id=<id> dormant_writes=<n> gpio=<mask> timer_us=<n> restore_us=<n> guard_budget_us=<n>`.
Neither firmware emits a TEST verdict for this case. The host joins the two
reports by ID after Pico CDC reopens. It requires one of each handshake reply
in command order before either terminal report, and one terminal report from
each board. Either terminal report can arrive first over the independent serial
ports. It emits one `TEST dormant_xosc_guarded PASS` only if
the C6 status is ok and all of the following hold:

- The Pico counted exactly one DORMANT write and only GP16 latched.
- The C6 drove GPIO4 at least 500 ms after the strobe. The Pico wake mark
  came after that drive and within 20 ms of it, including oscillator restart
  and timestamp latency. An early mark fails even if GP16 subsequently latches.
- Pico TIMER elapsed between the marks is less than half the C6
  strobe-to-wake interval. Measured Restore time is positive and below
  `guard_budget_us()`. AON remains diagnostic evidence only, per OQ13.

A failed explicit attempt emits one host-generated FAIL. The operator must
be available to replug the Pico before the runner starts the witness.
Verify wiring continuity and serial access before starting. A remotely controlled reset and
SWD recovery are unavailable. On a missing mark the C6 reports timeout and
actively drives GPIO4 low, and the runner stops for a manual power reset.
D7 freezes the watchdog, so retained markers are for diagnosis after reset.
For the wired attempt the Pico reports any recovered marker as INFO. The
host still owns the single FAIL verdict. Neither an AON alarm nor a system TIMER alarm backs up this transaction.
Without the companion and manual recovery path, the runner leaves the wired
witness unrun and reports the coverage gap.

#### Companion boot and readiness

Flash the C6 direct-boot image at offset zero and cold power-cycle the
companion. The `xosc-check` response establishes readiness. The one-shot
BOOT report may precede USB attachment. The ESP examples README describes
C6 reset limitations. SWD recovery from XOSC dormant remains unverified.

#### RP2040 `busy_and_stopped` fixture sequence

RP2040 §4.6 and §4.7.2 provide the shared TIMER/watchdog tick.
Section 4.7.3 and erratum E1 govern LOAD and the double decrement. The
calendar runs independently on clk_rtc (§4.8.4). LOAD and comparator
programming cross into that domain. Sections 4.8.5.2–4.8.5.4 govern
calendar readback and matching. For a guarded positive sleep, D2 budgets
the TIMER lead, Prepare and 1 ms of Restore, D4 requires debug-pause
agreement, D5 preserves the tick consumers, and D6 requires a load
record from the current TIMER epoch. D1 does not apply here. D7–D8
would apply to admitted dormant with the guard on, but the USB-busy
probe exits in Check.

| Sub-case in execution order | Watchdog, TIMER deadline and RTC state |
| --- | --- |
| Entry and stopped TIMER | `begin_case` loads the 8 s debug-paused guard and starts the normal calendar. Capture TIMER +20 ms before resetting TIMER0. Expect `WakeSourceStopped` while reset is asserted. Release reset and reload the guard against the new TIMER epoch before later sleeps. |
| DMA busy | Stall the PIO receive DMA, request TIMER +10 ms and expect `Busy`; release the DMA. The calendar remains running without an alarm. |
| Forced TIMER and GPIO ownership | With the guard on, force alarm 3 and expect `WakeIrqForced`. For GPIO18 fall with TIMER +10 ms, refuse the other core's route, disabled pin input and pending NVIC line in turn. Release each fixture condition. Accept the same wake set and use TIMER when no edge arrives. |
| TIMER gate and forced RTC | Remove TIMER0 from the initial SLEEP_EN, then request explicit TIMER +10 ms with any IRQ. W1 requires the HAL to keep TIMER0. Restore the mask. Load the calendar to second 0 and wait for readback. An RTC-only target at second 2 with INTF set must report `WakeIrqForced` before D2. Clear the force and pending IRQ. The masked external interrupt sub-case applies only to Hazard3. |
| Clock refusal probes | Detach CDC for clock changes because `Global.apply` can switch clk_sys to 12 MHz, below the USB minimum (§4.1.2.1 and E16). Test wrong clk_ref divisor, unapplied full config and partially applied record with TIMER +10 ms. Apply the full config and accept TIMER +10 ms. With RTC running, calendar at second 0 and FORCE_NOTLEAPYEAR set, reject the second-2 RTC target with TIMER +2.5 s as `UnsupportedConfig`. Restore clocks and reconnect CDC. |
| RTC synchronization at 4 kHz | Detach CDC. Disable alarm and calendar, apply the slow config, apply the RTC divider and check alarm enable/disable. Load second 0 and confirm readback. Reload the watchdog in the applied clock state before constructing TIMER +30 ms. Request RTC second 2 plus the TIMER backstop. D2 needs at most about 32.5 ms of watchdog budget (30 ms + two 250 µs periods + 2 ms margins). TIMER must wake and MATCH_ACTIVE must have been seen at arm. Restore normal clock and calendar config and reconnect CDC, even on refusal. |
| Busy and stopped calendar | With CDC on and the normal calendar clock applied, a dormant request for the RTC second-2 target must return `Busy` before D7. Stop clk_rtc and expect `UnsupportedConfig` for RTC plus TIMER +5 ms. A calendar disable must time out with the reference stopped. Restore clk_rtc and refuse the transitional RTC record, then enable and disable cleanly. With the record disabled, RTC plus TIMER +5 ms must return `WakeSourceStopped`. Re-enable the calendar. |
| Core 1 and masked ISR | With the guard still on and the calendar idle, unpark core 1 and expect `Busy` for TIMER +10 ms. Repark. Repeat using an application FIFO word. Repark and mask interrupts, then use TIMER +10 ms with an application IRQ pending. The TIMER wakes while the IRQ remains pending. Restore interrupt delivery and check that the ISR's nested sleep is refused. |
| Watchdog refusal and pet | Configure 100 ms with debug pause disabled and refuse TIMER +10 ms (D4). Reconfigure with debug pause enabled and refuse TIMER +150 ms and RTC-only second 2 (D2). Pet to 300 ms and accept TIMER +10 ms. Disable before logging. |
| Timing-generation and pause checks | Configure 300 ms. A TIMER write invalidates D6 and must refuse TIMER +10 ms. Reload, pause/unpause TIMER, then refuse TIMER +10 ms again. Disable and load 300 ms against the current epoch. Enable briefly, disable for 310 ms of USB polling, and require the estimated time to stay constant. Resume and accept TIMER +10 ms. Restore the fixture guard on exit. |

Use the programmed LOAD as the watchdog budget. RP2040 §4.7.2,
§4.7.3 and erratum E1 define the shared tick and doubled LOAD. The Pico
SDK watchdog header describes the RP2040 TIME readback defect. After
the RTC witness, reconnecting USB consumes time on the same tick and
D2 uses the remaining budget for subsequent sleeps.

On XIAO, watchdog recovery selects the retained RAM image entry instead of
the ROM USB trampoline. The fixture selects SIO and both processors in
`PSM.WDSEL` (RP2040 Table 200). The reset sequence places those blocks
after SRAM (Figure 27 and §2.13.2–4), so restarting there preserves SRAM. SCRATCH4 carries the ROM magic, SCRATCH5 the
entry check word, SCRATCH6 the initial stack and SCRATCH7 the RAM entry
(§2.8.1.1). Startup reinitializes the fixture and USB controller. If
SCRATCH0 identifies `busy_and_stopped`, report its failed step and run the
remaining dormant cases before SUMMARY.

## P1 commit handling and Hazard3 characterization

RP2350 §6.2.3.1 describes P1 entry as waiting for both processors to execute WFI.
RP2350 §3.8.6.3 and Table 433 define `MSLEEP` at CSR `0xbf0`. Its per-hart
fields control the effects of WFI or `h3.block`. They do not report the
processor's current run state or the power sequencer's handshake state.

The `p1_waiting` self-test on RP2350 Hazard3 characterizes an observed deviation
from §6.2.3.1: the sequencer reaches CHANGING with both harts running. The
signal that permits this transition is undocumented. On this path an alarm
during CHANGING reboots with cause
`.alarm` (§6.2.3.2). P1-commit prevents Restore from disarming the wake
sources after that transition begins (Table 524).

Keep the Arm WAITING abort probe and ownership and lead
refusals on both architectures. For Hazard3, issue the poll-only request with both
harts' sleep bits clear and core 1 acknowledged awake. Before issuing REQ, clear
application scratch evidence and initialize a persistent poll counter. Latch the
first STATE sample and require `CHANGING=1`, `WAITING=0`, `REQ=0xF`, with no
abort bits. The fixture's committed observer then polls and increments its
application-owned POWMAN scratch counter until power is lost. It never writes
POWMAN request, wake, or HAL evidence registers. Log the retained count on the
next boot as completed counter writes after CHANGING, a measure of execution
margin in polls. Report the retained first STATE sample and both harts’
MSLEEP readbacks. The hardware may cut power before a counter write completes.

Report `p1_waiting` PASS on Hazard3 only if the first sample meets that predicate,
no sample shows WAITING without an abort bit, and boot reports the requested
P1 state and cause `.alarm` with `off_ms >= alarm_delay_ms`. A zero retained
count is valid if no counter write completed. A WAITING sample without an abort
bit fails characterization and is evidence to revisit the Hazard3 live abort
probe. Return from a committed request also fails. The existing debugger
REQ_IGNORED path can still exercise live `Rejected` on Hazard3 with the
debugger request asserted and IGNORE clear. A detached run or a run with IGNORE
set covers successful P1 instead.

## Open questions

Each with the author's recommendation; decisions are the project owner's.

- OQ1. Restore clocks from a comptime config or a runtime snapshot? Comptime, admitted only as the
   recorded configuration with a full readback (C1).
- OQ2. Correct the system TIMER after dormant? No: report the slept time instead.
- OQ3. RP2040 dormant timer: `.xosc_for_rtc` (SDK mode, not in the datasheet) only; a GPIN clk_rtc
   is not admitted (C0). `.xosc_for_rtc` unverified until the self-test passes.
- OQ4. Scratch ownership: the HAL takes `SCRATCH6` and `SCRATCH7` (record and entry time); the
   application keeps `SCRATCH0..5`.
- OQ5. RAM images and P1: resume through the BOOT vector, or flash images only? Flash only first.
- OQ6. Unlock VREG for P1 (irreversible until a POWMAN reset)? Follow the SDK, behind an option
   defaulting on.
- OQ8. Low-leakage pins (RP2350-E9 on A2): an `opts.isolate_pins` mask, no automatic pin changes; it
   may not name a wake pin. (No AON GPIO reference is admitted, C3, so none can be isolated.)
- OQ9. Core 1 in the bootrom wait for P1: `Busy` until the self-test shows POWMAN accepts it.
- OQ10. `DBG_PWRCFG.IGNORE`: opt-in, set by the self-test.
- OQ11. Watchdog: sleep with it enabled only with a system TIMER deadline inside the time left, on the
    same tick and debug pause (D1-D8); P1, `.rosc`, `.lposc` and `.xosc_for_rtc` dormant refused
    (D7: only `.xosc` keeps the TIMER and the watchdog on one known tick). Allow an AON deadline once
    LPOSC is trimmed and its bound proven? Not in this version.
- OQ12. Lower the minimum leads once the self-test has measured the read-to-write path?
- OQ13. AON dormant wake requires `.lposc`. With clk_ref on XOSC, stopping XOSC
    can also stop the POWMAN clock (RP2350 Table 102). An LPOSC tick selection
    alone cannot restart XOSC with the AON alarm. Continuous AON counting
    for GPIO-woken `.xosc` or `.rosc` remains a hypothesis.
- OQ14. Which POWMAN `INTE` bits drive `POWMAN_IRQ_POW` vs `POWMAN_IRQ_TIMER`: undocumented; both
    enabled until the self-test logs it, and O1 requires `INTE` = 0 at entry.
- OQ16. Bounds for PLL lock, `RESET_DONE` and POWMAN `CHANGING`: not in the datasheets; set from
    self-test measurements with margin.
- OQ17. Is a GPIO `DORMANT_WAKE` or RTC wake asserted before the DORMANT write a wake (level) or lost
    (event)? Self-test cases above; until then the raw re-check narrows the window but does not
    close it.
- OQ18. P1 GPIO wake policy: admit level triggers only. Hardware supports level and edge
    triggers, but an edge during `WAITING`/`CHANGING` is lost (2350 §6.2.3.2).
- OQ19. Share a wake line with application sources (a GPIO line with other pins enabled, an armed
    alarm as an `.any_irq` backstop) in a later version? Not without a design that settles who
    clears each latch and pending bit; refused until then.
- OQ20. Admit configurations the HAL did not apply and record (a GPIN clock source, a divided clk_ref,
    clocks written outside `clocks.apply`, an AON GPIO time reference or 1 Hz sync,
    `FORCE_NOTLEAPYEAR`) in a later version? Not without a design that validates each one against
    every rate Check and Restore compute with; `UnsupportedConfig` until then (allow-list, C0-C3).
- OQ21. The Pico 2 W GPOUT0 route can produce an early GPIO21 rising latch when
    clk_ref stops in `.xosc` dormant. The separate static GPIO2 input serves
    as a control (RP2350 §9.5).
