# ESP USB Serial/JTAG across sleep

Covers: port/espressif/esp/src/hal/usb_serial_jtag.zig, port/espressif/esp/src/hal/sleep.zig, port/espressif/esp/src/hal/sleep_c3_api.zig, port/espressif/esp/src/hal/sleep_c3_deep.zig, port/espressif/esp/src/hal/sleep_c6.zig, port/espressif/esp/src/hal/sleep_h2.zig, port/espressif/esp/src/hal/pmu_analog_c6.zig, port/espressif/esp/src/hal/pmu_analog_h2.zig, port/espressif/esp/src/hal/pmu_c6.zig, port/espressif/esp/src/hal/lp_companion_hp.zig, port/espressif/esp/src/hal/clocks/sleep_c6.zig

## Purpose

The USB Serial/JTAG PHY on the ESP32-C3, C6, H2 and S31 takes its 48 MHz clock from BBPLL, and
sleep stops or detunes that clock. Every ESP sleep entry point follows one rule for the
port: the host never sees an attached device that cannot answer, and USB recovery waits stay outside
the wake timer and sleep watchdog budgets. A return before the request skips recovery waits
unless C6 software o-code already dropped the pads. It does not keep USB
working during sleep and it adds no USB wake source. It covers sleep, wake and PMU setup; clock
reconfiguration while awake is outside it. The S31 has no sleep API yet; when it gets one it
takes the C6 rules unchanged.

The code map identifies the sleep, clock and USB transactions.

## Code map

- `usb_serial_jtag.zig:Disconnect` is the detach transaction, in three calls. `begin` samples
  the host when asked without consuming USB latches and computes the `CONF0` value for
  the pads-off state, with the pads still on. `drop_pads` stores that value: one write,
  RAM-resident, with no other access. `finish` is told
  whether the PHY clock is good and uses its recorded pad state to decide whether to wait.
  `ReattachOptions` and the attachment record stay.
- `sleep.zig` (C3 light), `sleep_c3_deep.zig`, `sleep_c6.zig:enter` and `sleep_h2.zig:enter`
  apply the policy and the order below. `Diagnostics.usb_bus_reset` stays, and the H2 gains it
  with `usb_policy`, `usb_reattach` and `UsbSerialJtagActive`.
- `pmu_analog_c6.zig:ocode_init` requires the pads off when software calibration is due.
  `pmu_c6.zig:apply_companion_cold` brackets it at startup.
- `clocks/esp32_c6.zig:pll_uncalibrated` and `pmu_analog_h2.zig:restore_pll` say whether the PHY
  clock is good. `wdt.zig:SleepGuard` is the sleep watchdog.
- `sleep_h2.zig:reset_after_pll_failure` loses its own pad writes: the pads are off before any
  request.

C3, C6 and H2 use the same USB policy for both sleep modes. The caller
chooses whether to refuse attached pads, detach without host accounting or
detach and wait for a host. See the [C3 sleep](esp32c3-sleep.md),
[H2 sleep](esp32h2-sleep.md), [C6 LP core](esp32c6-lp-core.md) and
[USB logger](usb_serial_jtag_logger.md) contracts.

## Invariants

1. **Pads on means clock good.** From the sleep request until the PHY clock is good again, and
   during software o-code calibration, `CONF0.USB_PAD_ENABLE` is clear. The clock is good when
   BBPLL is powered and calibrated and the PHY clock is not gated. The C6 companion bench entry
   is the one exception, for the reasons under its entry-point row.
2. **Dropping the pads costs no time.** It is one `CONF0` write: pad off, pull override, D+
   pulled down. The caller's interrupt mask keeps the logger from running through recovery.
3. **The pad write is the last thing before the request**, after the last check of the RAM
   routine that issues the request. Every refusal and every error decided before the request
   returns with the pads never dropped: the host sees nothing and `finish` waits for nothing.
   The one exception is a C6 call that has to run software o-code: it drops the pads before the
   calibration and keeps them off.
4. **USB waits happen at reattach**, after the wake sources are disarmed, the clocks are
   restored and the sleep watchdog is released. There are two: the detach hold, and
   the bus reset wait when the policy asks for it and a host was counted. Both belong to the caller's own budget, and
   every return that dropped the pads pays them the same way.
5. **No clock, no pads.** If the PHY clock is not good after wake, `finish` releases the logger
   and the caller's interrupt enables, leaves the pads off, skips every wait, and sleep returns
   its error. No HAL call turns on pads it did not itself turn off, so the port stays off until
   reset.
6. **Light and deep sleep use the same order.** A deep sleep that succeeds ends in a reset, and
   startup brings USB up as after any reset.
7. **Pads the application disabled are never touched.** Every policy then runs without a USB
   transaction.

### Policy

C3, C6 and H2 share the same `usb_policy` enum.

| `usb_policy` | Pads enabled at entry | What sleep does |
| --- | --- | --- |
| `.refuse` (default) | `UsbSerialJtagActive` | not entered |
| `.detach` | admitted if the logger can detach | drop the pads, request, reattach on return; no host accounting |
| `.detach_and_wait_for_host` | admitted if the logger can detach | as `.detach`, with a SOF sample before the call's timer starts and a bus reset wait after the reattach (`ReattachOptions`) |

With the pads enabled, either detach policy returns `UsbSerialJtagActive` if
a raw TX grant or another active logger owner prevents detachment. The check
runs under the sleep mask before USB preparation. Serialize sleep against
direct USB users, call-driven TX and logger shutdown through return.

Sleep policies drop enabled pads before the request. The separate C6 companion bench entry
can keep its USB session. A caller that wants USB to survive a short pause uses WFI.

Sleep holds the interrupt mask through `begin`, `drop_pads` and `finish`.
The radio admission check protects the C6 `begin` recheck. The logger
admission check excludes an existing service grant before recovery publishes
a new hold. The mask prevents a new grant and keeps service mode stable
until recovery, so the call-driven hold path cannot run in service mode.
`drop_pads` uses the prepared value only for an enabled pad configuration.
Sleep calls `finish` once and releases only a reservation that `begin` took.

### What stops the PHY clock

| Chip | Light sleep | Deep sleep | Rejected request | PMU setup | Clock good when |
| --- | --- | --- | --- | --- | --- |
| C3 | RTC FSM gates the APB and PHY clocks; BBPLL stays powered (TRM v1.4 §30.4, register 9.1) | digital domain off | not established | none | `SYSCLK_CONF` restored |
| C6 | PMU powers BBPLL down in `HP_SLEEP`; it comes back uncalibrated (TRM v1.2 §32.2, §12.4.2) | HP domain off | clock keeps running (TRM v1.2 §12.4.2.2) | software o-code powers BBPLL down, once after power-on, on parts with no burned o-code | `pll_uncalibrated` is false |
| H2 | as C6 (TRM v1.2 §33.4, §11.4) | HP domain off | `restore_pll` restarts calibration | none | `restore_pll` returned; a failure resets the chip |
| S31 | no sleep API | no sleep API | no sleep API | `usb_serial_jtag.init` starts BBPLL before it opens the USB gates | `ensure_usb_bbpll` returned |

## Design tables

### Order of a sleep

| Step | Work | On an error | Time charged to |
| --- | --- | --- | --- |
| 1 | Validate arguments and policy, check radio and clock state, and check ownership of the timer, calibration engine, watchdog and wake pads as applicable | return, USB untouched | nothing |
| 2 | `begin`: for `.detach_and_wait_for_host`, sample host evidence without folding reset or clearing token latches | cannot fail | caller, before the wake timer starts |
| 3 | Snapshot the entry time (C6, H2), as IDF anchors its wake alarm | | starts the wake timer |
| 4 | PMU setup on first use and slow-clock calibration (C6, H2) | step 10 | wake timer |
| 5 | C6, software o-code due: `drop_pads`, then calibrate. PMU setup counts as done only after this succeeds | step 10 | wake timer |
| 6 | Sleep watchdog on, UART drain, clocks to XTAL, arm the wake sources, expiry and wake-pad checks, in flash and then in the RAM request routine | step 10 | wake timer, watchdog |
| 7 | `drop_pads`, unless step 5 did | cannot fail | no time |
| 8 | Request; sleep; wake or reject. A deep sleep that succeeds resets here | | watchdog |
| 9 | Restore clocks, check the PHY clock, retire wake and reject sources, and release the sleep watchdog. H2 drains the LP alarm after releasing the watchdog | step 10 | watchdog, then the H2 drain’s own timeout |
| 10 | `finish`. Pads never dropped: release the logger, nothing else. Dropped and clock good: wait the hold, restore the pads, then the bus reset wait if a host was counted. Dropped and clock not good: release the logger, pads stay off | | caller |

Step 2 cannot return `RadioActive` on the C6: step 1 made the same check under the same mask.
The late checks of step 6 are the ones that run with the cache suspended: the H2 alarm lead
checks in `sleep_h2.zig:request` and the C3 deep expiry and wake-pad checks in
`sleep_c3_plan.zig:commit_attempt`. Step 7 follows them in the same routine.

"Watchdog" is the temporary sleep watchdog, or the application's RTC watchdog when that is
already running, in which case the HAL installs none (IDF does the same). C6 and H2 use
`SleepGuard`. C3 deep sleep borrows the RTC watchdog and releases it in its RAM rollback, before
step 10. H2 releases its guard before parking, draining and acknowledging the LP alarm.
The drain has its own timeout and completes or returns `AlarmQuiescenceUnknown` before
`finish`. C3 light sleep has none. The C3 has no steps 3 to 5 and arms its timer relative to
step 6, so nothing before that is charged to its wake timer.

### Wake and reject cleanup

Before `finish` starts a USB wait, sleep retires the wake and reject sources
it armed and clears their latches. Cleanup added for USB recovery only
touches stages the attempt reached. Preparation keeps each chip’s existing
clear rules. C3 deep sleep clears the RTC GPIO wake latch while configuring
wake pads, including on timer-only attempts. C6 clears the EXT1 status bank
when it installs an EXT1 selection. See [C3 sleep](esp32c3-sleep.md),
[C6 LP core](esp32c6-lp-core.md) and [H2 sleep](esp32h2-sleep.md).

| Sleep path | Source | Stage that gives cleanup ownership | Retirement and latch handling |
| --- | --- | --- | --- |
| C3 light | RTC main timer, including a GPIO trial's fallback | RTC compare loaded | Remove RTC timer wake selection. Replace the loaded compare with a parked target, then fence and W1C `RTC_MAIN_TIMER_INT_CLR`. Writing zero to the write-only alarm command leaves the old compare live. C3 TRM v1.4 §9.8 registers 9.3, 9.14 and 9.17. |
| C3 light | Digital GPIO | GPIO wake trigger armed | Disable the borrowed pad's level wake and delivery before clearing newly pending GPIO status. Preserve the caller's original pending bits and restore its pin configuration. |
| C3 light | RTC wake and reject terminal flags | RTC terminal flags cleared immediately before the request | End the sleep request and clear the owned RTC W1C wake and reject flags after capturing diagnostics. Restore the caller's wake and reject configuration. |
| C3 deep | RTC main timer, including a GPIO fallback | Wake-pad preparation completed | Mask RTC timer wake and interrupt delivery. Replace the compare with a half-range target, fence and W1C the main timer latch in RAM rollback. |
| C3 deep | RTC GPIO | RTC GPIO detector armed | Disable the detector, clear RTC GPIO wake status only for an armed detector, restore pad configuration and release the owned holds. Preserve pre-existing caller-owned GPIO interrupt state. |
| C3 deep | RTC wake and reject terminal flags | RTC wake and reject selections programmed, terminal flags cleared, then request issued | End the request and clear the sleep terminal flags and reject cause during RAM rollback. |
| C6 light and deep | LP timer target 0 | LP compare loaded | If PMU selections were armed, remove the timer wake and reject selection. Replace the compare with a parked value and strobe TAR_EN0, fence, then W1C the timer's SoC wake latch. TAR_EN0 is write-only, like the target-1 trigger documented in `lp_timer_park.zig`. |
| C6 light and deep | EXT1 | This attempt installed an EXT1 selection | Remove EXT1 selection and release the owned holds. Pulse `EXT_WAKEUP_STATUS_CLR` while selection is disabled, before restoring prior configuration. The AON latch has its own clear strobe. |
| C6 light | HP UART0 and UART1 | PMU selections armed | Remove UART wake and reject selection and clear PMU terminal status. Preserve application-owned UART interrupt status. The caller's active-mode traffic or UART reset rearms the edge detector as documented in C6 TRM v1.2 §27.4.8. |
| C6 light and deep | LP software doorbell and companion exception | PMU selections armed | Remove both sleep-owned PMU selections. The LP companion contract clears the software doorbell after mailbox consumption and the exception at cold launch. It requires both raw latches to survive a returned sleep attempt. Leave both consumer-owned raw latches intact. |
| C6 light and deep | PMU wake and reject terminal flags and reject cause | PMU selections armed and terminal flags cleared | Clear the HP wake and reject masks before W1C of the terminal flags and reject cause. |
| H2 light and deep | LP timer target 0 | LP compare loaded | Retire the PMU selections if armed, park the loaded compare, wait for the documented four-tick drain, then W1C the alarm latch. On `AlarmQuiescenceUnknown`, the bounded disarm attempt precedes USB recovery with a good PHY clock and the sleep call returns the error. |
| H2 light and deep | EXT1 | EXT1 selection programmed | Disable selection, restore and release the owned pad holds, and pulse the AON status-clear strobe. |
| H2 light | Digital GPIO | GPIO wake trigger armed | Disarm the borrowed GPIO wake and level trigger, then W1C only the borrowed GPIO status bit. Preserve unrelated GPIO events. |
| H2 light and deep | PMU wake and reject terminal flags and reject cause | PMU selections programmed, terminal cleanup after a completed request | Remove wake and reject selection. After a completed request, clear its terminal flags and reject cause. |

### Phases

| Phase | Pads | PHY clock | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- | --- |
| Attached | on | good | boot, reattach | step 5 or 7, `apply_companion_cold`, `reconnect` | foreground, under the caller's mask |
| Opened | on | good | step 2 | step 5 or 7; step 10 when nothing was dropped | foreground, same mask; the logger queues |
| Detached | off | any | `drop_pads` | step 10 with a good clock; pads off for good without one; reset on deep success | foreground, same mask |
| Reattaching | on | good | pads restored | bus reset seen or timeout; at once without host accounting | foreground; the host supplies the reset |
| Pads off | off | any | application, or a clock that did not come back | application or reset | application |

### Ownership

| State | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `CONF0` pad enable and pull override | `Disconnect.drop_pads`, `finish` | sleep admission, `ocode_init` | caller's interrupt mask from `begin` through `finish` |
| `pll_uncalibrated` (C6) | PMU sleep completion, `ocode_init`, calibration | clock restore, step 10 | interrupts masked |
| Logger detach request, hold, `INT_ENA`, attachment record | `Disconnect` | logger body, `wait_for_host` | [logger design](usb_serial_jtag_logger.md#invariants) |

### Events × phases

| Event | Attached | Detached | Reattaching | Cleared |
| --- | --- | --- | --- | --- |
| Host SOF | step 2 counts a host | impossible, pads off | not used | not cleared here |
| Host bus reset | logger folds it; a pending one counts a host in step 2 | impossible | ends the wait as seen | `finish` clears the latch before it restores the pads |
| PMU reject | impossible, step 7 precedes the request | step 9 | impossible | sleep cleanup |
| PMU wake | impossible | step 9. C6 and H2 calibrate. On H2, the bounded LP alarm drain attempt precedes normal USB recovery if the PHY clock is good. Sleep returns `AlarmQuiescenceUnknown` if the drain timed out. | impossible | sleep cleanup |
| PHY clock not good | impossible | C6: pads stay off, error returned. H2: retry, then reset | impossible, step 10 follows step 9 | not applicable |
| Watchdog expiry | system reset | system reset. Reset restores the pad defaults, and H2 startup forces a new enumeration | impossible when the sleep watchdog is the one running; otherwise the caller's budget | reset |

Opened is Attached as far as the host can tell. Its events stay latched under the caller's mask
until step 10.

### Entry points × phases

Sleep holds its mask from step 1 to step 10, so no call meets Opened, Detached or Reattaching
from outside. `reconnect` is the same transaction with nothing between `drop_pads` and `finish`. A `finish`
that follows no `drop_pads` restores the interrupt enables and releases the call-driven
reservation. Reset and token latches, the hold phase and service requests stay as they were.
After a drop with a good clock, recovery publishes the new service hold on reattach.

| Call | Attached | Pads off |
| --- | --- | --- |
| `enter_light_sleep`, `enter_deep_sleep` with `.refuse` | `UsbSerialJtagActive` | run, USB untouched |
| `enter_light_sleep`, `enter_deep_sleep` with another policy | run steps 2, 5, 7 and 10 | run, USB untouched |
| `enter_companion_bench_deep_sleep` (C6 bench builds) | run with no USB transaction and no pad check; `usb_policy` must be the default | same |
| `ocode_init`, software calibration due | not allowed; the caller detaches | run |
| `apply_companion_cold` at power-on (C6 companion startup) | detach, o-code, hold, reattach without host accounting | run |
| `usb_serial_jtag.reconnect` | detach, hold, reattach, bus reset wait if a host was counted | returns null |
| Logger calls | [logger design](usb_serial_jtag_logger.md#entry-points) | its "Service detached" column inside a transaction, an absent host afterwards |

The bench entry may keep the pads on because a companion build runs o-code at startup, never in
a sleep call; a C6 rejection leaves the clock running; and a successful deep sleep removes the
pull-up with the clock. The bench reports rejections over the same USB session.

`apply_companion_cold` runs in the startup critical section, after `time.init` and before the
logger's service mode starts, which is where `recover_usb_at_startup` already calls `reconnect`.
No radio can be live there. Startup records its existing cold setup error when o-code or the
BBPLL calibration after it fails; the pads stay off only when BBPLL did not calibrate, as after a
sleep.

### Timing budget

| Quantity | Value | Source | Charged to |
| --- | --- | --- | --- |
| Detach hold before reattach | 10 ms | ESP-IoT-Solution, "Using USB-Serial-JTAG pins as normal GPIO"; a hub sees the disconnect within 2.5 µs (USB 2.0 §7.1.7.3) | step 10; startup for `apply_companion_cold` |
| Hold start | the start of `finish`, not the pad write, so `drop_pads` reads no clock and the pads stay off for at least the hold after any sleep | this design | step 10 |
| SOF sample | up to 3 ms | one SOF per 1 ms frame (USB 2.0 §8.4.3) | step 2, `.detach_and_wait_for_host` only |
| Bus reset wait | up to `bus_reset_timeout`, default 1 s; the host debounces an attach for at least 100 ms first (USB 2.0 §7.1.7.3) | `usb_serial_jtag.zig:ReattachOptions` | step 10 |
| Software o-code | up to 10 ms | IDF `ocode_init.c`, `pmu_analog_c6.zig:calibrate_ocode` | wake timer, or startup |
| Sleep watchdog | 1 s, stage 0 system reset | IDF `sleep_modes.c`, `wdt.zig:SleepGuard` | steps 6 to 9 |
| Full-speed clock tolerance | ±0.25 % | USB 2.0 §7.1.11 | why an uncalibrated BBPLL counts as no clock |

An application that keeps its own RTC watchdog running across sleep allows for steps 2 to 9 as
it does today, plus the hold and its `bus_reset_timeout` on a return that follows a request,
woken or rejected, and on a C6 call that ran software o-code. No other return waits on USB.

### Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| USB 2.0 §7.1.7.3 | The D+ pull-up is on only while the device can answer | `sleep never requests with the pads enabled`, `pads stay off when the PLL does not calibrate` |
| USB 2.0 §7.1.7.3 | A detach lasts the full hold before the pull-up returns | `finish waits the full hold after a drop` |

## Prior art

- [ESP-IDF v6.1.1](https://github.com/espressif/esp-idf/tree/v6.1.1/components)
  `esp_hw_support/sleep_modes.c:misc_modules_sleep_prepare`, `misc_modules_wake_prepare` and
  `sleep_console.c`: disable the pad and the bus clock before the PMU request and restore them
  after the clocks. This design keeps that order. IDF leaves the pull-up on, has no hold, waits
  for BBPLL calibration without a bound, and never refuses sleep; its console guide says the
  host may need a replug. Here the pull override makes the host see a disconnect, the default
  refuses, and a clock that does not come back keeps the port off.
- IDF `usb_serial_jtag_connection_monitor.c`, with `CONFIG_USJ_NO_AUTO_LS_ON_CONNECTION`, blocks
  automatic light sleep while a host sends SOFs. `.refuse` is the same stance for a manual sleep.
- IDF `esp32c6/pmu_init.c` runs software o-code at power-on with the pads on. Here the pads are
  off for it.
- [esp-hal pull request 6808](https://github.com/esp-rs/esp-hal/pull/6808) forces the pull-ups
  off before light sleep on the P4, for the same reason as invariant 1.
- `usb_serial_jtag.zig:Disconnect` is reused; the code map lists its changes.
- [ESP32-H2 sleep](esp32h2-sleep.md): the PLL failure path already detaches and powers BBPLL
  down with no wait between, as steps 7 and 8 do. It keeps its retry and reset.
- [ESP32-S31 bring-up](esp32-s31.md) starts BBPLL before the USB gates, which is invariant 1 at
  init.
- [RP2xxx low power](rp2xxx-low-power.md) returns `Busy` for dormant with USB enabled and leaves
  recovery to the application. `.refuse` is the same default.

## Shared patterns

- [ESP USB Serial/JTAG logger](usb_serial_jtag_logger.md): the detach request, the hold after
  reattach and the attachment record. `Disconnect` keeps its masked-caller contract.
- [ESP32-C6 LP core](esp32c6-lp-core.md#hp-clock-transitions-during-sleep): when
  `pll_uncalibrated` is set and cleared.

## Evidence

The host evidence and planned bench checks cover the following paths.

- Invariant 1: `sleep never requests with the pads enabled`, light and deep, per chip, on the
  recording register backends in `examples/espressif/esp/tools/sleep_c6_plan_test.zig` and the
  C3 and H2 sleep host tests, with the companion bench entry as the named exception; `software
  o-code runs with the pads off`, from a sleep call and from companion cold start.
- Invariants 2 and 3: `the pad write is the last access before the request`; `a return before
  the request never drops the pads and never waits`, one case per error of steps 1, 4 and 6,
  the H2 lead checks and the C3 deep `commit_attempt` checks included. The public-entry suites
  classify every error in each entry's error set, including errors that belong to a different
  mode or to companion startup; `a short timed sleep is
  not expired by the detach`.
- Invariant 4: `usb waits follow the sleep watchdog release`.
- Invariant 5: `pads stay off when the PLL does not calibrate`, for an XTAL and a PLL caller.
- Hardware, per chip with a host on the port: each policy across a completed, a rejected and an
  expired sleep, light and deep, with the runner checking that the port leaves and returns only
  when step 5 or 7 ran and that the console works after. On the C6, a forced calibration
  timeout leaves the port absent until the image resets itself, a forced software o-code is
  seen by the host as one disconnect, and the companion bench still reports a rejection on the
  session it started with.

## Open questions

- Should the hold count the time since the pad write, on the LP timer? It would save up to
  10 ms awake per wake when the pads are enabled.
- Should a C6 whose BBPLL does not calibrate after wake reset, as the H2 does, instead of
  returning with the port off?
- `clocks/esp32_c3.zig:Config.apply` reconfigures BBPLL while awake with the pads the ROM
  enabled. Does the PHY clock stop long enough for a host to notice?
