# ESP32-H2 sleep and low-power support

Covers: port/espressif/esp/README.md, port/espressif/esp/build.zig, port/espressif/esp/src/hal.zig, port/espressif/esp/src/hal/clocks.zig, port/espressif/esp/src/hal/clocks/, port/espressif/esp/src/hal/system.zig, port/espressif/esp/src/hal/gpio/esp32_c6.zig, port/espressif/esp/src/hal/sleep.zig, port/espressif/esp/src/hal/sleep_c6.zig, port/espressif/esp/src/hal/pmu_c6.zig, port/espressif/esp/src/hal/pmu_c6_idf.zig, port/espressif/esp/src/hal/pmu_c6_idf_vectors.zon, port/espressif/esp/src/hal/pmu_analog_c6.zig, port/espressif/esp/src/hal/lp_timer.zig, port/espressif/esp/src/hal/systimer.zig, port/espressif/esp/src/hal/wdt.zig, port/espressif/esp/src/hal/wdt/, port/espressif/esp/src/hal/usb_serial_jtag.zig, port/espressif/esp/src/chips/ESP32-H2.svd, port/espressif/esp/patches/esp32_h2.zon, examples/espressif/esp/src/, examples/espressif/esp/tools/

## Purpose

Port C6 synchronous sleep, LP timer and RTC watchdog to H2. Timer and EXT1 support both modes.
Ordinary GPIO wake requires light sleep with retained peripherals. The application owns
USB Serial/JTAG detachment and reattachment, and the host proves the restored link.
Scope excludes automatic idle sleep, radio coordination, light-sleep power-down and wake stubs.

Both sleep entry points are unavailable in ESP32-H2 BLE images. See the clock and
controller lifecycle constraints in [ESP32-H2 BLE](esp32-h2-ble.md).

## Code map

- `port/espressif/esp/src/hal.zig`: add `hal.sleep` as an alias of `hal.clocks.sleep` and
  export H2 `hal.lp_timer`. Keep void startup; extend the existing C6-style wake-pad cleanup.
- `hal/clocks.zig` and `hal/clocks/esp32_h2.zig`: select the H2 sleep backend.
  `hal/sleep_h2.zig` and `hal/clocks/sleep_h2.zig` hold entry, wake decoding and
  calibrated clock save/restore. `hal/system.zig:init` establishes the H2 LP_FAST source.
- `hal/lp_timer_h2.zig`: share one snapshot path between both counter APIs and arbitrate
  the H2 comparator between standalone alarms and sleep.
  `hal/wdt.zig:Rtc`: retain the H2 application API and adapt the C6 guard.

## Invariants

- One chip-wide foreground sleep transaction. Quiesce radio, flash, DMA, UART, console and
  scheduler clients. Reject known live resource owners. Use generated `Mmio` and port patches.
- Light sleep restores clocks, cache, owned sources and pads before returning. Deep success
  reboots from flash. Once requested, keep sources armed until wake, reject or reset.
- Read raw evidence before clearing owned latches. After reset, use the current reset reason
  to interpret wake status. Sleep retires its own wake sources before console recovery. With the USB pads enabled, `.refuse` returns
  `UsbSerialJtagActive`. `.detach` detaches and reattaches when sleep returns.
  `.detach_and_wait_for_host` additionally uses `usb_reattach` and reports the
  bounded bus reset wait in `Diagnostics.usb_bus_reset` on light or deep
  sleep returns, including errors. The field is null when the wait did not run. The PHY
  depends on BBPLL and USB powers off in deep sleep. (TRM §§11.4.2.2, 11.6, 33.4.)

## Design tables

TRM is [H2 TRM v1.2][trm], datasheet is [H2 datasheet v1.3][datasheet], and IDF is
[ESP-IDF v6.1.1][idf]. Paths start at `components/`. PMU/RTC clock sources are under
`esp_hw_support/port/esp32h2/`. H2 LL headers use `esp_hal_{pmu,rtc_timer,wdt,gpio,clock}/esp32h2/include/hal/`.

### Phases

| Phase | Hardware and owner | Exit |
| --- | --- | --- |
| Boot | ROM and loader, then HAL startup. | Capture boot evidence, initialize LP_FAST, apply the startup wake-ownership policy and start clients. |
| Active | App owns regular resources. Target 0 can have a standalone owner. | Foreground can enter Probe or Prepare. |
| Probe | Verify selectors before temporary TIMG0 calibration and analog reads. Compare prospective rows. | Restore temporary gates and return to Active. |
| Prepare | Validate selectors and wake pads before PMU writes, then initialize once, install guard, switch to XTAL and arm sources. | Unwind on error, else issue SLEEP_REQ from IRAM. |
| Requested | PMU decides reject or sleep. | Reject goes to Restore; accepted request goes to Asleep. |
| Asleep | Light stalls HP; deep powers it down. | Light wake returns to Restore; deep wake or watchdog reset starts Boot. |
| Restore | Capture evidence, disarm owned sources and restore hardware. | Return to Active. If shared target drain fails, retain that target as Uncertain. A PLL restore failure leaves the USB pads off through PLL retry and watchdog reset. |

Light retains CPU context, HP SRAM, flash supply and peripherals; deep retains LP SRAM and the slow clock (TRM §§11.4–11.6).
In the H2 IDF power plan, set `xpd_bbpll` and `xpd_bbpll_i2c` to zero in HP_SLEEP and one in HP_ACTIVE (`pmu_param.h`, `pmu_param.c`).
Save MSPI selection/divider/gates, CPU/AHB/APB settings, the crypto clock source and the ROM's
CPU ticks per microsecond. Switch to XTAL and suspend cache in IRAM before the strobe.
On wake or reject, stay on XTAL with cache suspended through the bias fix and BBPLL enable and 96 MHz calibration, even for a saved XTAL CPU root.
Use IDF's analog-gate and stop/start sequence, an XTAL-bounded poll of readable `BBPLL_CAL_DONE` after start, and IDF's 10 µs settle delay before stopping calibration and restoring gates. Add missing analog master fields via the port patch.
The temporary bus setting selects XTAL with divide-by-one at CPU, AHB and APB.
Poll for `BUS_CLK_UPDATE` to clear, then immediately tell ROM the CPU runs at 32 MHz.
Only then can the IRAM path call a ROM delay. MSPI selects XTAL while cache is suspended.
Restore the saved MSPI gates, divider and source after PLL calibration, then restore and
latch the saved CPU/AHB/APB state, restore the exact saved ROM value and select the saved crypto
clock source. Resume cache before flash access. The final RAM lead check precedes the USB pad write and the sleep
request. On return, wake sources and the sleep watchdog are released before the
USB detach hold and any bus reset wait. If PLL restore fails, keep CPU and
MSPI on XTAL with cache suspended and leave the USB pads off. Gate BBPLL output
and power down BBPLL and its analog I2C circuit in the order used by ESP-IDF
v6.1.1 `esp_hal_clock/esp32h2/include/hal/clk_tree_ll.h:clk_ll_bbpll_disable`.
Retry PLL calibration once with the regular bound. Keep a
recalibrated BBPLL running into reset. If the retry also fails, power it down and still
request the watchdog reset. In that case USB recovery depends on clock initialization
during boot. A failed bus update goes directly to watchdog reset because its clock source
is unknown.

The USB controller's bus clock and its BBPLL-derived 48 MHz PHY clock are separate
(TRM v1.2 §§7.2.4, 33.4). During the PLL fault, an APB-accessible controller can still
have an unusable PHY. USB recovery requires a fresh enumeration after the terminal watchdog
reset. RWDT action 4 resets HP and LP (`0x10`) and leaves analog outside its reset
scope (TRM v1.2 Figure 7.1-1, Table 7.1-1 and Table 14.2-1).

ESP-IDF v6.1.1 `esp_system/port/soc/esp32h2/system_internal.c:esp_restart_noos` switches
to XTAL and retains a working BBPLL for ROM USB logging when doing an orderly CPU
reset. Its RWDT fallback reaches an RTC reset, and `esp_system/panic.c` uses stage-0
`RESET_RTC` for fault recovery. H2 IDF `rtc_clk_bbpll_configure` waits for calibration
without a local timeout. The H2 sleep fault path uses that stage-0 system reset
from IRAM (`hal/wdt.zig:H2_SleepGuard.reset_from_iram`), with the RTC slow clock
independent of BBPLL. The IDF loader then runs clock initialization on the watchdog
reset path (`bootloader_support/src/bootloader_clock_init.c:bootloader_clock_configure`);
HAL startup recognizes `0x10` and uses its existing controller reset and 100 ms
detach before restoring the pad (TRM v1.2 registers 7.34 and 33.3). The system reset
returns the USB pad to its enabled reset default. The retry supplies the PHY clock
before ROM and lets the existing startup path force a fresh host enumeration.
The PLL-timeout test requires a fresh CDC nonce exchange and retained evidence
of successful retry calibration and readback of the short stage-0 watchdog's
enable, action, hold, flash-boot protection and sleep pause. Both modes default
to enabled in the generated register initializer and are explicitly cleared.
Flash-boot protection can assert a system reset independently of `WDT_EN` and
the selected stage-0 action (TRM v1.2 §14.2.2.4, ESP-IDF v6.1.1
`esp_hal_wdt/esp32h2/include/hal/lpwdt_ll.h`). An interrupt-only bench
diagnostic read back `CONFIG0` with flash-boot protection set and reset with
cause `0x10`; with it cleared, the diagnostic no longer reset but an immediate
rearm expired only intermittently.

RWDT runs on `RTC_SLOW_CLK` (TRM v1.2 §§14.2.2.1–14.2.2.2). Allow 1 ms
after disabling it before changing its hold and rearming. On the bench, with
flash-boot protection disabled, an immediate rearm expired only intermittently
whether sleep pause was set or clear, while the rearm after the disable
interval (or an extra feed after enabling) expired every time. This points to
a timing dependency when
rearming the live slow-clock counter. A missed expiry leaves firmware in IRAM
with USB still detached and startup unable to run.

A failed retry records a distinct milestone after the
same readback. Expiry of the original guard leaves the preceding terminal milestone.
Pass the witness as a scalar so the cache-off reset path can load it from a register.
Keep the CPU executing in IRAM until reset.
(TRM §§7.2.4, 7.3.1, 33.4, IDF `rtc_clk.c:rtc_clk_bbpll_configure`, `clk_tree_ll.h`, `soc/esp32h2/include/modem/i2c_ana_mst_reg.h`, `pmu_sleep.c`, `esp_hw_support/sleep_modes.c`, `sleep_cache.c`.)

**Crypto clock.** `PCR.SEC_CONF` selects the clock of every crypto engine: AES, SHA, RSA, ECC,
RSA_DS, HMAC, ECDSA_DS and XTS_AES, which decrypts flash (TRM Table 7.2-4, Register 7.72).
`Config.apply` and sleep are its only writers:

| Step | Crypto clock | Reason |
| --- | --- | --- |
| `Config.apply`, same source as before | not written | A calculation may be running, and BBPLL stays on, so its clock does not stop |
| `Config.apply`, new source: `PLL_F96M_CLK` for a PLL CPU clock, XTAL for a crystal CPU clock | written once, after `BUS_CLK_UPDATE` clears | Both sources run throughout |
| Sleep, before the CPU and bus clocks change | XTAL | No engine depends on BBPLL when it stops |
| Wake or reject, after the CPU and bus clocks are restored | the saved source | BBPLL is calibrated |
| The PLL restore or the bus update after it fails | stays on XTAL | The path ends in a reset |

The source changes only while the engines are idle. RSA masks interrupts for a whole operation. AES
and SHA mask them for one block and set the engine up again for the next, so a change between two
blocks is safe. Neither writer can meet a running block or operation. ECC calculates with interrupts enabled and holds an
ownership flag (`ecc/owner.zig`). Both writers read it in the critical section that switches the
clocks, before their first write. `Config.apply` panics, as it does for clocks that the BLE
controller pins: it has no error result, and waiting for a preempted task of lower priority would
never end. Sleep returns `Busy`.

With flash encryption, instruction fetches from flash also run on this clock. Sleep switches it with
the cache suspended. `Config.apply` runs from flash with the cache active, and the TRM does not say
what a change does to a fetch in progress. The port does not supply flash encryption. Support for it
has to settle this first, for example by changing the clock from IRAM with the cache suspended.

**Crypto clock across resets.** IDF selects `PLL_F96M_CLK` at startup, also for a crystal CPU clock
(`esp_security/src/esp32h2/esp_crypto_clk.h`), and returns to XTAL before its CPU-reset restart,
because ROM crypto can hang on a clock whose parent is off
(`esp_system/port/soc/esp32h2/system_internal.c`). The HAL does not return to XTAL:

| Reset | Selection at boot | Why it is safe |
| --- | --- | --- |
| Chip reset | XTAL, the register's reset value | The crystal always runs |
| CPU reset, and the core reset from USB Serial/JTAG (cause `0x15`) | what the last program selected | BBPLL keeps running: only a chip reset reaches the analog part (TRM Figure 7.1-1). The ROM never writes `SEC_CONF` |
| Other core and system resets | XTAL, or what the last program selected | the same |
| Deep sleep, and the reset after a failed PLL restore | XTAL | Sleep selects XTAL before BBPLL stops |

HAL startup therefore selects the source at every boot and assumes nothing about the old one. The
HAL has no CPU-reset restart for the H2. One that follows IDF must select XTAL before the reset.

**LP clock profile.** The H2 loader can retain a valid LP_FAST selector, including XTAL/2
(`LP_CLK_CONF` resets to `0x4` in the H2 SVD). In `system.init`, after CPU clock setup and
before LP clients, set `HP_SLEEP_LP_CK_POWER.HP_SLEEP_XPD_FOSC_CLK` and wait
`SOC_DELAY_RC_FAST_ENABLE`, set `LP_CLKRST.LP_CLK_CONF.FAST_CLK_SEL=0`, then wait
`SOC_DELAY_RTC_FAST_CLK_SWITCH`. Leave LP_SLOW selection alone. Custom startup supplies
this profile before use. Both sleep entries and `probe_registers` accept only powered RC_FAST
(`FAST_CLK_SEL=0`) and RC_SLOW (`SLOW_CLK_SEL=0`). Return `UnsupportedClock` for other settings,
including XTAL/2 and LP_PLL, before calibration or writes. Keep RC_FAST powered through PMU
setup. (TRM §7.2.4, IDF `rtc_clk.c:rtc_clk_8m_enable` and
`rtc_clk_fast_src_set`, `clk_tree_ll.h`, `bootloader_clock_init.c:bootloader_clock_configure`.)

### Ownership

| State | Guard and lifetime |
| --- | --- |
| PMU initialized flag, PMU masks, clock/analog and per-call saves | One backend for the chip, no constructible PMU controller. The C6-style boot-local initialized flag changes only after the first valid entry completes setup under the critical section. Foreground serializes the transaction and probe. |
| EXT1 | Claim the selection/latch only if both are empty and requested pads are unheld. Borrow LP IO gate; caller owns mux, inputs and pulls. Publish selector before installing any holds, as C6 does. |
| Ordinary GPIO | Own the bank wake route and one selected pin. Require all readable `GPIO.PIN[n].WAKEUP_ENABLE` bits clear, and selected pin `INT_TYPE`, `INT_ENA` and raw pending clear. Caller supplies the digital input configuration, including effective sleep settings. |
| Target 0 | Reserve for this HAL. Sleep and standalone polling are exclusive. Reserve UPDATE and BUF0. Keep the main IRQ enable off and the CPU source unrouted. |
| Guard | Preserve a running application RWDT in normal mode and refuse it in bench guard mode. Both chips hold the caller's interrupt critical section through guard installation and restoration and use the shared register helpers for protected access. Restore saved settings on return only. Use the checked bench marker for reset diagnostics. |

At startup disable the XTAL, CPU-stall and system-reset hardware captures. These
triggers share BUF0 with the software UPDATE command. Keep all three disabled
throughout HAL ownership. Each software snapshot writes UPDATE with the three
enables clear and reads both halves inside the same critical section. Both
counter APIs, deadline and drain checks, and bench timestamps use this sequence.
Raw capture users cannot share the counter with this HAL. The ESP-IDF v6.1.1
`lp_timer_struct.h` layout agrees with the generated field positions. (TRM
v1.2 §11.4.3 and register 11.46.)

Program complete PMU masks as on C6. Reject foreign GPIO bank enables and EXT1 selection
or pending status with `Busy`, even outside the requested mask. Leave unrequested paths
alone when their PMU bit is masked (TRM Table 11.4-1, §6.4, IDF `gpio_ll.h`, `rtc_io_ll.h`,
`esp_hw_support/sleep_modes.c`).

**EXT1 pad setup.** Channels 0–7 map to GPIO7–14. Accept available bonded GPIO8–14; GPIO7 gives `InvalidPin`.
Before PMU writes, check the caller's digital route (`LP_AON.GPIO_MUX.SEL=0` on selected channels) and active input (`IO_MUX.GPIO[n].FUN_IE=1`). IDF configures both.
Enable borrowed `LP_IO_CK_EN` with bounded readback, then program and order selector/levels before the first hold. Restore the gate on return; startup leaves its boot value.
(TRM §6.3, datasheet Table 2-1, IDF `esp_hal_gpio/esp32h2/rtc_io_periph.c`, `rtc_io_ll.h`, `sleep_modes.c:ext1_wakeup_prepare`.)

The retained-peripheral light profile uses `HP_SLEEP_DIG_PAD_SLP_SEL=1`, as in H2 IDF
`pmu_param.h:PMU_SLEEP_DIGITAL_LSLP_CONFIG_DEFAULT`. Require active `FUN_IE=1` for both
wake paths. If the pin's `SLP_SEL=1`, also require sleep `MCU_IE=1`; with `SLP_SEL=0`
the active settings carry through. Reject invalid input with `InvalidPin` before PMU writes
or gate changes. The caller owns both sets of pad settings (TRM §6.8 and Table 6.8-1, §11.10).

**Image boot boundary.** Use the port's H2 image path behind the pinned IDF loader. The
hardware reset domains below describe the state entering ROM, before loader effects.
`bootloader_support/src/bootloader_clock_init.c:bootloader_clock_configure` may set clocks
and clears PMU wake/reject raw interrupts and LP watchdog interrupts and their enables on H2.
`bootloader_support/src/esp32h2/bootloader_esp32h2.c` changes analog bias/gates and Super
watchdog autofeed. `bootloader_support/src/bootloader_init.c:bootloader_config_wdt` disables
flash-boot protection and may arm a new action-4 RWDT. Treat watchdog state at app entry as
loader handoff state. Run the existing H2 `wdt.disable_at_boot` policy and never restore a
pre-reset guard configuration over it.

The pinned loader reads the reset reason and its cited IRQ clear writes do not target the
PMU cause words or EXT1 selector/status. At HAL init, capture `LP_CLKRST.RESET_CAUSE`,
`PMU.SLP_WAKEUP_STATUS0` and EXT1 status before writes. Use the cause word on deep reset
`0x05`; otherwise store zero wake data in boot-local RAM. As on C6, consume a valid
bench marker on first observation before reporting or arming. Report unexpected resets separately.
On a return, `finish` clears any installed guard marker during prepare unwind, rejection or
light wake, and the deep test clears its own marker if deep entry returns an error. These
are the C6 `wdt.zig:C6_SleepGuard.finish` and `selftest_sleep_c6.zig:deep_test` rules.
Reserve markers in H2 LP SRAM (`0x5000_0000..0x5000_0fff`) outside load segments and BSS. IDF
`bootloader_support/src/esp_image_format.c:should_load` can reload RTC load segments on
non-deep reset. A loader that clobbers needed cause or marker evidence before app entry is
outside this profile; validate the cited handoff on the actual flashed image. (TRM §§4.3,
7.1.4, 11.6, 11.10, IDF `soc/esp32h2/include/soc/reset_reasons.h`.)

| State at hardware reset | CPU-only | Digital core / deep | System | Chip | Power-on |
| --- | --- | --- | --- | --- | --- |
| EXT1 selector/latch/holds, target 0 and LP guard | LP state survives. Apply EXT1 ownership policy. Disable, drain and clear old target alarm before Free. | Same; snapshot deep cause first. | LP state resets. | Reset. | Reset. |
| Ordinary GPIO, IRQ config and pending | May survive; use narrow pin marker below. | HP GPIO resets; discard marker. | Reset. | Reset. | Reset. |
| LP count and small test/ownership markers | Count continues. Validate markers. | Same. | Count continues; validate guard marker. | Resnapshot; discard markers. | New baseline. |
| Boot cause and PMU initialized/target owner software state | New boot-local state. | Same. | Same. | Same. | Same. |

(TRM Figure 7.1-1, Table 7.1-1, §§11.4.3, 11.6.) Boot cleanup runs in normal HAL
startup before pad clients, as on C6. A custom init must invoke that cleanup before
reconfiguring pads. The only new pad marker is the borrowed ordinary GPIO pin number
with validity, published before changing that pin. C6 EXT1 can recover ownership from the
LP selector; the bank-wide H2 GPIO path supplies no wake transaction pin selector. On CPU-only
reset, validate the pin marker and use the same teardown as on return. Clear the marker after
cleanup or after a reset that clears HP GPIO. No retained PMU journal or global startup barrier.

Use C6's `microzig.options.hal.release_ext1_holds_at_startup` option on H2. Enabled
reserves the EXT1 selector/latch for the HAL across resets. After capturing boot evidence,
disable selection, release only holds identified by the old selector and clear the HAL-owned latch,
including if selection is already zero. H2 clears it at boot because acquisition refuses
pending status, while C6 leaves it for the next arm to clear. Disabled means manual ownership:
startup may read evidence but writes no EXT1 selector, latch or pad hold. Raw EXT1 users must
choose this option. After HAL sleep under manual ownership, the caller reads boot evidence,
disables its old selection, releases its selected holds and acknowledges its latch before
asking the HAL to acquire EXT1 again. Preserve unrelated holds in either mode. Use the
separate clear command after disabling selection (IDF `hal/esp32h2/include/hal/lp_aon_ll.h`,
`esp_hw_support/sleep_gpio.c:esp_deep_sleep_wakeup_io_reset`).

### Events × phases

| Event | Active | Probe / Prepare | Requested / Asleep | Restore | Boot |
| --- | --- | --- | --- | --- | --- |
| Target 0 match | Standalone owns alarm raw bit. | Probe leaves target alone; require alarm bit clear before arm. | Timer match may wake or reject. | Disable, drain, sample and clear only owned alarm. | Disable, drain and clear old alarm before Free. |
| EXT1 status | Foreign owner handles its own latch. | Refuse nonempty selector or latch; publish selector before holds. | Requested level may reject or wake. | Snapshot, disable selection, release selected holds, clear owned latch and restore gate. | Snapshot first. Automatic mode cleans selector, holds and latch; manual mode preserves them. |
| Ordinary GPIO status | Preserve foreign bits. | Refuse a busy pin or bank. | GPIO level may reject or wake in light sleep. | Mask delivery, disable wake and set borrowed `INT_TYPE=0`, then take final raw sample and W1C only the borrowed bit. Restore pin state last. | CPU-only recovery uses the same ordering on the marked pin. |
| PMU terminal | No active request. | Clear stale wake/reject flags and reject cause before strobe. | IRAM polls terminal flags. | Sample before clearing; prefer rejection if both flags show. | Use reset cause and PMU cause word after loader. |
| RWDT | Application policy. | Feed/enable C6-style guard where applicable. | Normal guard pauses, bench guard can run. | Disable and restore own guard, retire its marker. | Consume valid bench marker regardless of reset reason. Guard reset is `0x10`; use loader WDT policy. |

GPIO teardown order applies to prepare unwind, reject, light wake and CPU-only recovery.
Masking IRQ delivery and turning off wake alone leave level detection running. Disable
`INT_TYPE` and order that write before the final sample and selective `GPIO.STATUS_W1TC`.
Keep the detector disabled until the pin is handed back with its original idle settings. (TRM §§6.4, 11.10,
14.6, IDF `gpio_ll.h`, `rtc_timer_ll.h`, `pmu_ll.h`, `lpwdt_ll.h`.)

### Entry points × phases

| Entry | Boot | Active | Probe / Prepare / Requested | Asleep | Restore |
| --- | --- | --- | --- | --- | --- |
| Both sleep entries | Defer to startup cleanup. | Validate LP clocks and sources before writes. Empty mask gives `NoWakeSource`. | Busy. | Defer. | Busy. |
| `probe_registers` | Defer. | Foreground before clients. Validate clocks, report EXT1 gate/mux/input readback and run bounded calibration; no PMU init or alarm writes. | Busy. | Defer. | Busy. |
| `rtc_ticks`, `lp_timer.now`, `wake_cause` | Startup owns reads. | Snapshot under serialization; read current boot cause. | Transaction owner only. | Defer. | Transaction owner only. |
| `arm_after`, `pending`, `acknowledge`, `disable` | Defer to shared target startup drain. | See target contract below. | Busy for other owners. | Defer. | Sleep owner only. |
| Watchdog, pads and clocks | Normal HAL startup. | Run for resource owner. | Defer to transaction. | Defer. | Defer to transaction. |

Use C6 relative `timer_ticks`, `gpio` shorthand for EXT1, and `ext1` masks translated from
physical GPIO numbers. Ordinary GPIO is a separate light-only option. Reject incompatible
wake options and invalid pins. Only the backend initializes PMU; callers cannot create a
second owner. Raw external PMU writers are outside the ownership contract.

| Target 0 state | Arm / sleep acquisition | Pending, acknowledgement and release |
| --- | --- | --- |
| Boot drain failed | Standalone arm and both sleep entries (including GPIO-only) return `BootDrainFailed`. Reset runs startup again. | Pending, acknowledgement and disable return `BootDrainFailed`. Counter reads still work. |
| Free | Claim only with the alarm bit clear and IRQ off. If dirty, repeat ownerless boot drain/clear before claiming. | Status and teardown return `NotOwner`. |
| Armed / Fired | Other token or sleep gets `Busy`. Current token gets `AlreadyArmed` or `AlarmPending` on rearm. | Current token reads raw; acknowledge gives `NoPending` if clear. Drain before W1C. Acknowledgement leaves token Idle, explicit cancel releases. |
| Owned Idle | Current token may rearm. Others and sleep get `Busy`. | Pending false; acknowledge gives `NoPending`; disable releases. |
| Uncertain | Return `AlarmQuiescenceUnknown` to the owner on rearm and `Busy` to others and sleep. | Current token may read raw without clearing. Foreground acknowledgement of a pending match or explicit cancel retries bounded drain. Success permits W1C and returns to Idle or Free respectively; another timeout retains ownership. Other tokens get `NotOwner`. |
| Sleep-owned | Standalone calls get `Busy`. | Sleep drains before release. If drain fails, return `AlarmQuiescenceUnknown` and retain a sleep-owned Uncertain state. Next foreground sleep attempt may retry cleanup before acquisition. |

Use `LP_TIMER.INT_RAW.SOC_WAKEUP_INT_RAW` for acquisition, pending, acknowledgement, expiry rollback, cancellation and sleep/boot teardown. Ignore overflow in IDF's whole-word getter.
At boot discard old tokens, park and drain target 0, then W1C `INT_CLR.SOC_WAKEUP_INT_CLR` before publishing Free. Use only that W1C bit for acknowledgement, cancellation and sleep restore too. Preserve `OVERFLOW_RAW`.

On post-enable expiry, park and drain while retaining the candidate token. A final raw
match makes either a fresh arm or an Idle rearm succeed as Fired. Leave raw set for
`pending` and acknowledgement. A proven empty sample returns `TimerExpired`, releases a
fresh claim to Free or restores an existing claim to Owned Idle. A drain timeout leaves
either claim Uncertain. Rollback never issues W1C.

Arm, acknowledge, disable, probe and sleep are foreground-only. An unrelated ISR may poll
with a current token. A failed boot drain leaves no token and keeps the boot-failure state until reset.
A drain failure while cleaning an already-dirty unowned comparator also enters this state.
Other clients continue. C6 standalone code has a separate target 1.
Use target enable plus the PMU wake bit for sleep. Read main IRQ enable and
`INTERRUPT_CORE0.LP_RTC_TIMER_INTR_MAP` to refuse a foreign route. (TRM §§1.6–1.7, 11.10.3,
IDF `rtc_timer_ll.h`, `soc/esp32h2/include/soc/interrupts.h`.)

### Timing budget

| Quantity | Rule and source |
| --- | --- |
| RTC tick range and alarm lead | Use 48-bit LP_SLOW_CLK ticks. Reject zero and half-range-plus. Anchor at entry and recheck before SLEEP_REQ. Use IDF's 16-tick lead plus validated request margin. Standalone validates the target before and just after enable. (TRM §§11.4.3, 11.10.3, IDF `sleep_modes.c:timer_wakeup_prepare`.) |
| H2 comparator drain | The write-only target enable reads zero on the bench. Writing zero, with or without `MAIN_TIMER_ALARM_LOAD`, left the original match armed on the H2 rev v1.2 fixture. Changing target low suppressed that match. Park by moving the full target one high-word unit (2^32 ticks) behind the current count. Write high first and order the replacement before a new snapshot. The parked equality is outside the next half-range and neither the CPU route nor the PMU wake mask is enabled while free. Wait four LP ticks before sampling raw and cap polls independently of LP time. Hardware testing on rev v1.2 with RC_SLOW observed raw matches as late as one tick after the ordered replacement. (TRM §11.10.3, IDF `rtc_timer_ll.h` and `lp_timer_reg.h`.) |
| Clocks and power | XTAL 32 MHz; calibrate slow and RC_FAST with H2 TIMG0 selection, ECO divider and timeouts. Derive PMU wait fields from H2 IDF durations and HP/LP domain rules. Bound pre/post-request waits as C6 does. (TRM §§7.2.3, 7.3.1, 13.4.5, IDF `rtc_time.c`, `pmu_param.h:PMU_SLEEP_MC_DEFAULT`, `pmu_sleep.c`.) |
| RWDT | RTC slow ticks, 32-bit holds, stage-0 scale `2^(WDT_DELAY_SEL+1)`. C6/IDF nominal 1 s active guard; bench mode allows requested timer duration plus recovery margin, or an earlier deliberate reset. (TRM §§14.2.2, 14.6, IDF `lpwdt_ll.h`, `sleep_modes.c:sleep_rtc_wdt_prepare`.) |

### Spec rules

| Source | Rule | Check |
| --- | --- | --- |
| TRM Table 11.4-1, IDF H2 `pmu_bit_defs.h`, `soc_caps.h` | Timer bit 4 and EXT1 bit 1 work in light/deep. Ordinary GPIO bit 2 is bank-wide and light-only. USB wake is unsupported in IDF. | Empty/mixed mask, foreign GPIO enables, unsupported mode. |
| IDF `esp_hal_gpio/esp32h2/rtc_io_periph.c`, `rtc_io_ll.h`, `sleep_modes.c:ext1_wakeup_prepare` | Translate bonded GPIO8–14 to RTC channels 1–7 and use the digital input path with per-pin levels. Hold indices are physical GPIO numbers. | Invalid GPIO7, mux/input/gate checks, polarity, prior selection/pending, and selective cleanup. |
| TRM §§11.4.3, 11.10.3, IDF `rtc_timer_ll.h` | UPDATE then BUF0. Share target 0, mask the alarm bit, drain before clearing. | Wrap, ownership, unreadable enable, late match, warm stale alarm and overflow-only raw status. |
| TRM Table 7.1-1, §14.6, IDF `reset_reasons.h` and `lpwdt_ll.h` | Deep `0x05` and RTC system watchdog reset `0x10` are distinct. Preserve raw stage-0 HOLD semantics for app callers. | Fresh boot result, stage scaling, loader handoff. |

## Prior art

**Inherited from the C6**

| Behavior and separate follow-up | C6 location |
| --- | --- |
| A request waits for terminal wake/reject or watchdog reset, with no retained request checkpoint. Reset mid-strobe and an LP slow-clock stall defeating RWDT are shared recovery gaps. | `sleep_c6.zig:request_sleep`, `wdt.zig:C6_SleepGuard`, ESP port README C6 sleep section |
| PMU initializes lazily on the first valid entry, with one backend flag and no persistent init poison. Retry/partial-init recovery across resets is a shared issue. | `sleep_c6.zig:enter`, `pmu_c6.zig:init_plan`, `pmu_analog_c6.zig` |
| Publish EXT1 selection before installing holds. Automatic startup releases selected holds; manual mode leaves EXT1 with the app. Interruption between disabling selection and releasing its holds remains a shared gap. | `sleep_c6.zig:enter_on_xtal/release_ext1_holds_at_startup`, `hal.zig:init_sequence` |
| Target 0 clears only the alarm bit after disable. H2 adds boot drain/clear before exposing the same comparator to standalone clients. | `sleep_c6.zig:alarm_plan/cleanup_plan`, `lp_timer.zig` |
| Use current boot cause. Consume valid markers before reporting, even on unexpected reset. Guard finish and a returning deep entry error retire their own markers. | `sleep_c6.zig:wake_cause`, `wdt.zig:C6_SleepGuard.take_recovery/finish`, `selftest_sleep_c6.zig:main/deep_test` |
| Validate empty wake mask before entry and run a foreground register probe without entering sleep. | `sleep.zig:enter_light_sleep` (C3), `sleep_c6.zig:enter/probe_registers` |

Reuse `clocks/sleep_c6.zig` save/restore, replacing its clock programming with H2
CPU/AHB/APB and crypto clock snapshot and PCR update, following IDF `rtc_clk.c`. Rebuild the C6
`pmu_c6.zig`/`pmu_c6_idf.zig` masked plans and vectors from H2 `pmu_init.c`,
`pmu_param.c`, `pmu_sleep.c`, including fuse fallback and analog finish. Adapt
`pmu_analog_c6.zig` bounded borrowing to H2 `esp_hal_regi2c/esp32h2/include/hal/regi2c_ctrl_ll.h`.
Use H2 regulator handoff and finish bias write. Leave C6 OCODE, PLL reprogramming and SAR
sequences chip-specific. Compare [esp-hal v1.2.0][esp-hal]
`esp-hal/src/rtc_cntl/sleep/{esp32h2,pmu_common,timer,wakeup}.rs`; use IDF as the register
oracle. H2 has no LP CPU, LP UART or LP I2C. HP UART wake is outside the first profile
(TRM §§11.4.1, 28, datasheet §§4.1.1, 4.2, IDF H2 `soc_caps.h`).

## Shared patterns

- [Interrupt handling and ISR routing](interrupts.md) for serialization.
- [ESP USB Serial/JTAG logger](usb_serial_jtag_logger.md) for console output after wake/boot.
- [ESP radio stack and coexistence](esp-radio.md) for the radio ownership check.

## Evidence

ReleaseSmall builds compile the firmware fixtures. Host tests check the LP clock selector
validator and the alarm and overflow bit masks, including how an alarm clear preserves
an overflow latch. Firmware fixtures exercise the PMU register plan, timer ownership
transitions and comparator drain on the board. Disassembly verifies the PLL fault path
executes from IRAM and calls ROM delays with the flash cache suspended.

Hardware testing used the Waveshare ESP32-H2-Zero rev v1.2 with the ESP-IDF v6.0.2
loader and native USB Serial/JTAG. The sleep policy controls console detachment. A fresh
nonce exchange after wake or reset verifies that the reopened console reaches the firmware.

| Bench case | Pass conditions |
| --- | --- |
| Register plan and target drain | Check stock startup selectors and probe on the bench. Exercise unsupported selectors in the host test. Switching the live PMU clock mux to an unpowered source can stop the PMU clock, so the fixture avoids writing unsupported selectors on the board. Both sleep entries and probe call the tested validator. Probe compares BBPLL and BBPLL-I2C power bits against IDF: both zero in `HP_SLEEP_HP_CK_POWER`, both one in `HP_ACTIVE_HP_CK_POWER`. Establish the drain bound on one owner. Warm-reset with an old standalone alarm pending, then check the first new token and first sleep in separate runs for no stale match. Inject drain failure and require both sleep and new timer claims to fail. |
| Light flash/clock restore | Exercise wake and reject with saved XTAL and PLL roots. Record in RAM the calibration, MSPI and clock restore order before cache resume. Verify a flash-backed read, restored dividers and host console response after return. Inject PLL timeout and require an RTC watchdog system reset from IRAM before cache resume. Confirm the reset reason and retained failure milestone after the USB nonce exchange. |
| Light timer | Compare calibrated LP ticks with CPU cycles across the strobe at the temporary 32 MHz clock. Require timer-only cause, entry-to-wake 99–120%, setup ≤30 ms, and stopped time ≥1 ms and ≥90% of the request-to-wake interval. Verify clock and RAM restoration. (TRM §§1.8, 11.4.3, 12.4.) |
| Deep timer and marker retirement | Require `0x05`, timer-only cause and matching marker. Compare pre-HAL evidence with the HAL report. A reset before wake consumes the marker as unexpected. Prepare failure after guard installation, rejection, light wake and deep entry error each retire their markers before a later unrelated reset. |
| Sleep guard | Set the watchdog deadline ahead of the fallback LP timer. Require an RTC watchdog reset (`0x10`) and a matching retained marker showing that the sleep request was issued. |
| GPIO and EXT1 | Drive GPIO10/11 and read back the same pad. Test gate initially off and on, confirm it is enabled when arming and restored on return, and exercise analog mux, disabled input and invalid GPIO7 refusal. Assert a test level with a later timer fallback and a bench-only reject-mask variant for immediate wake. Require the expected GPIO/EXT1 cause and pin evidence, no timer bit, and elapsed before fallback; deep EXT1 also requires `0x05`. Test reject separately and keep the level asserted through cleanup. Borrowed GPIO pending must clear; unrelated pending must survive. (TRM §§6.4, 6.9, 11.4.2.2, datasheet Table 2-1 and [board schematic][board].) |
| Light-sleep pad inputs | On each wake path set `FUN_IE=1`, `SLP_SEL=1`, `MCU_IE=0` and require `InvalidPin` before PMU or gate writes. Enable `MCU_IE` and keep the chip-driven output enabled in the sleep settings. Require the expected pin wake before timer fallback. |
| Ordinary GPIO CPU reset | Before strobe, trigger `LP_AON.CPUCORE0_CFG.CPU_CORE0_SW_RESET` with the borrowed level asserted and both its raw bit and a separate pin's raw bit pending. After USB recovery, report early cleanup snapshots. The borrowed pin's `INT_TYPE`, wake enable and pending bit must be clear, the unrelated pending bit must survive, and no deep wake is reported. (TRM Table 7.1-1 and reg. 7.90.) |
| EXT1 warm startup | Reset CPU/core during preparation after selector publication and after the first hold, before the strobe. Verify selective release and no stranded hold. After deep wake or reset with a pending latch, capture raw before cleanup and check clear. Only deep reset carries a wake cause. In manual mode, verify app selection, status and hold survive. |

For EXT1, require its cause bit, the matching EXT1 status and a wake before the timer
fallback. Hardware testing observed raw causes `0x02` and `0x06` with the digital
GPIO wake route disabled. The PMU can already report `0x16` before a pin-wake
request with the LP alarm clear. The fixtures allow those
pin and timer bits when they were present before entry and still require the
requested source bit, the selected pad and a wake before the fallback deadline.
Deep EXT1 also requires a clear early LP alarm. The manual fixture checks that
startup preserved the retained state and releases its pad before reporting a
cause failure so a subsequent warm launch does not inherit the fixture's hold.
The HAL reports the original PMU cause word (TRM v1.2 register 11.32).

Evidence class: ran on hardware (ESP32-H2 rev v1.2 with a CDC console). Repeated
consecutive recovery runs reported RTC watchdog reset `0x10`, the PLL-fault
milestone and a fresh CDC nonce exchange without a replug, and every other sleep
fixture passed at the same revision.

## Open questions

- Validate the comparator drain beyond the supported RC_SLOW profile and the rev v1.2 bench if those configurations are enabled later.
- Shared C6/H2 recovery gaps in the inherited table belong to a separate issue.

[idf]: https://github.com/espressif/esp-idf/tree/v6.1.1
[trm]: https://documentation.espressif.com/esp32-h2_technical_reference_manual_en.pdf
[datasheet]: https://documentation.espressif.com/esp32-h2_datasheet_en.pdf
[esp-hal]: https://github.com/esp-rs/esp-hal/tree/esp-hal-v1.2.0
[board]: https://files.waveshare.com/wiki/ESP32-H2-Zero/ESP32-H2-Zero-Schematic.pdf
