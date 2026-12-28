# ESP shared registers and the SYSTIMER counter read

Covers: port/espressif/esp/src/cpus/esp_riscv.zig, port/espressif/esp/src/cpus/esp_riscv/, port/espressif/esp/src/hal.zig, port/espressif/esp/src/hal/systimer.zig, port/espressif/esp/src/hal/systimer_read.zig, port/espressif/esp/src/shared_registers.zig, port/espressif/esp/src/shared_registers_test.zig, port/espressif/esp/src/systimer_panic_runner.zig, examples/espressif/esp/src/selftest_shared_regs.zig, port/espressif/esp/src/hal/time.zig, port/espressif/esp/src/hal/system/, port/espressif/esp/src/hal/dedicated_gpio.zig, port/espressif/esp/src/hal/timer.zig, port/espressif/esp/src/hal/timer/, port/espressif/esp/src/hal/wdt.zig, port/espressif/esp/src/hal/wdt/, port/espressif/esp/src/hal/ledc.zig, port/espressif/esp/src/hal/rmt/, port/espressif/esp/src/hal/gdma.zig, port/espressif/esp/src/hal/parl_io.zig, port/espressif/esp/src/hal/temperature/, port/espressif/esp/src/hal/adc/, port/espressif/esp/src/hal/pcnt.zig, port/espressif/esp/src/hal/gpio/, port/espressif/esp/src/hal/pmu_analog_c6.zig, port/espressif/esp/src/hal/analog/esp32_c6.zig, port/espressif/esp/src/hal/clocks/, port/espressif/esp/src/hal/lp_timer.zig, port/espressif/esp/src/hal/mcpwm.zig, port/espressif/esp/src/hal/sleep.zig, port/espressif/esp/src/hal/sleep_c6.zig, port/espressif/esp/src/hal/rom.zig, port/espressif/esp/src/hal/usb_serial_jtag.zig, port/espressif/esp/src/hal/radio.zig, port/espressif/esp/src/hal/radio/osi.zig, port/espressif/esp/src/hal/radio/bluetooth.zig, port/espressif/esp/src/hal/radio/ieee802154/ack_aes.zig, port/espressif/esp/src/hal/radio/stop_panic_runner.zig, examples/espressif/esp/src/debug_attach_probe.zig

## Purpose

Some ESP RISC-V registers hold bits for several independent owners: one enable bit per CPU
interrupt, the enable bits of both SYSTIMER units and all three alarms, one clock bit per
peripheral. Foreground code, interrupt handlers, RTOS tasks and radio blob callbacks update them.
This doc sets how those updates stay atomic without masking interrupts across an unbounded wait
([#107](https://github.com/valthon/microzig/issues/107)), and how `hal.time` reads the SYSTIMER
counter so that the read itself always returns
([#92](https://github.com/valthon/microzig/issues/92)). It applies to the C3, the C6 and the H2,
which share these files. It does not cover registers owned by one handle
(one UART's `CONF0`, one pin's `GPIO.PIN[n]`, one alarm's target, a strobe bit in a word whose
other bits belong to the same owner), whose owner serialises its own calls.

## Code map

- `cpus/esp_riscv.zig:interrupt`: `enable`, `disable`, `set_type` update the CPU interrupt
  controller's shared enable and type words; `clear_pending` pulses the shared clear word;
  `set_priority`, `map`, `set_priority_threshold` write per-interrupt or whole-value registers.
- `cpus/esp_riscv/esp32_c3.zig`, `esp32_c6.zig`, `esp32_h2.zig`: the register pointers. C3: `INTERRUPT_CORE0`;
  C6 (and H2): `PLIC_MX`.
- `hal/systimer.zig`: `Unit.apply` (clock, reset, `CONF`), `Unit.write` (load a count),
  `Counter` (per-access asm register IO, rule 8), `Unit.try_read` (bounded snapshot, may fail), `Unit.read` and `Unit.read_or_fallback` (rule 6),
  `Alarm.set_enabled` (`CONF`), `Alarm.set_interrupt_enabled` (`INT_ENA`),
  `Alarm.clear_interrupt` (`INT_CLR`).
- `hal/time.zig`: `get_time_since_boot` and `sleep_us` use unit 0 through `Unit.read_extended`
  (rule 9). Fatal diagnostics use `get_time_since_boot_for_panic`, through the extended fallback read.
- `hal/system/esp32_c3.zig`: helpers over the shared `SYSTEM.PERIP_CLK_ENx` / `PERIP_RST_ENx`
  words. `hal/system/esp32_c6.zig:write_bit`: the per-peripheral `PCR` registers.

## Invariants

1. A read-modify-write of a shared register that this design guards runs inside
   `const cs = microzig.interrupt.enter_critical_section(); defer cs.leave();`, and a new section
   holds only reads, writes and bit arithmetic: no poll, wait, sleep or log. A ROM analog-bus
   (`regi2c`) call may hold the guard across the bus wait, as ESP-IDF does. The C3 Wi-Fi PHY
   self-test holds a section for one bounded SYSTIMER read at lifecycle callback entry so a
   competing reader cannot replace its timestamp before publication. Sections nest. Existing sections that already wrap longer sequences (bounded polls in
   `analog/esp32_c6.zig:write_mask`, `usb_serial_jtag.zig:Disconnect.begin`, sleep entry, clock
   configuration, radio init) are unchanged; their masked time is an open question.
2. A multi-register sequence that only works as a whole runs in one critical section: a watchdog
   write-protect unlock, change and lock; a reset pulse (set, then clear); the C3 two-word clock and
   reset helpers.
3. A span that saves a shared word and later writes the saved copy back (across a sleep, a bus
   access or a calibration) restores only the bits it owns, or runs with interrupts masked for the
   whole span. A raw write-back of the full word outside a section held for the span is a finding.
   Where the span holds polls or sleeps, the section is the caller's: the function states it as a
   precondition and checks it with `std.debug.assert(!microzig.interrupt.globally_enabled())`.
4. A register whose other bits are read-only or write-only is written with `.write`, never
   `.modify`. A strobe in a word with read-write bits of the same owner keeps `.modify`.
5. `Unit.try_read() error{Timeout}!u52` makes up to `reissue_limit` attempts. Each
   attempt requests two latches in sequence. For each latch it writes UPDATE, polls
   VALUE_VALID up to `poll_limit` times, then tries LO, HI, LO up to `poll_limit` times
   for a stable snapshot. An exhausted loop or equal snapshots (rule 7) retries with
   a new pair. Exhausting the pair budget returns `error.Timeout`. Worst case is
   `2 × reissue_limit × (3 × poll_limit + 1)` register reads and `2 × reissue_limit` writes.
6. `Unit.read() u52` returns the hardware snapshot on success and folds it into `last`
   (rule 9), which also seeds the panic clock. `Unit.write` resets the seed to the loaded value. On the first
   `error.Timeout`, `Unit.read` records the failure and panics naming the unit. Later reads
   return and store `last` plus one microsecond's worth of ticks, wrapping at 52 bits.
   `Unit.read_or_fallback` records the first timeout and advances the synthetic count immediately.
   All seed and failure updates use a critical section. The USB logger uses this non-panicking read
   for every timestamp and deadline after fatal takeover. Each line shares an elapsed-time budget
   in the corresponding 48-bit microsecond domain. The sleep self-test skips its
   clock-dependent heartbeat and beacon while fatal logging is active.
7. Return the second stable snapshot only when it differs from the first. A dropped
   UPDATE can leave VALUE_VALID asserted but leaves VALUE unchanged. An accepted
   predecessor clears VALUE_VALID while pending. A stable valid first snapshot thus
   drains or supersedes requests already in flight before this read. A different
   second snapshot requires a later latch, either our second request or a nested
   reader's request. Within the same counter epoch the latch sequence cannot go
   backward. A coincidentally equal value also retries. Comparing the full count
   for change accommodates native 52-bit rollover (about 8.9 years at 16 MHz).
   A serialized `Unit.write` starts a new epoch.
8. The `Unit.read`, `Unit.try_read` and `Unit.read_or_fallback` hardware path runs the
   UPDATE write, the VALUE_VALID poll, and the LO, HI, LO loop in separate volatile
   asm blocks. Each builds every SYSTIMER address from an immediate and declares
   a0 (x10) clobbered. A debugger attach can write 0x20000000 into a0 whatever the
   hart is doing (Evidence). Inside these blocks no live value sits in a0 and each
   address lives in t0 only for the access it serves. Code between and around the
   blocks may use a0 (Debug builds do).
9. **Wrap-extended timeline.** The synthetic state of rule 6 also holds a revolution count.
   Every successful `Unit.read`, `Unit.read_resident`, `Unit.read_or_fallback` and
   `Unit.read_extended` folds its sample `v` under the state's critical section;
   `read_resident` inlines the same fold so it stays in RAM (ESP scheduler invariant 11). The
   first fold after boot seeds: `last` becomes `v` with no comparison, and a
   `seeded` flag records it. A later fold measures `d = v -% last` modulo 2^52. If `d < 2^51`
   the sample is current: `v < last` starts a new revolution, and `last` becomes `v`.
   Otherwise the sample is older than `last`, taken before a preempting reader folded a newer
   one: it belongs to its own revolution, the previous one when `v > last`, computed with
   saturating subtraction so revolution 0 stays 0, and it leaves `last` and the revolution
   unchanged. While `failed` is set (rule 6), the synthetic count is the only fold. A synthetic advance
   (rule 6) that wraps `last` also starts a new revolution. `Unit.read_extended() u64` returns
   `revolution × 2^52 + v`, the panic-clock fallback returns the same form, and `hal.time`
   divides by `ticks_per_us`. With the read rate below, time since boot keeps increasing across a wrap, for 2^64
   counter ticks (over 36,000 years at 16 MHz). `Unit.read` and `Unit.try_read` still return
   the raw 52-bit count for callers that subtract modulo 2^52. `Unit.write` resets `last` to
   the loaded value, marks the state seeded, keeps the revolution and leaves `failed` as it is: a caller that loads
   unit 0 owns the meaning of the result.

   The window holds if successive folds are less than 2^51 counter ticks apart (about 4.46
   years at 16 MHz) and every reader folds its sample within that time of taking it. Every
   `hal.time` read folds. RTOS images also fold from the tick ISR at least once a day
   ([ESP scheduler invariant 10](esp-rtos.md#invariants)) once `hal.time` has been read once, so
   they need no further reader. An image
   without the RTOS must read `hal.time` at least once per window; one that reads less often
   classifies the late sample as stale, and a stale sample never moves `last`. Its own value
   can still be right (revolution 0, no wrap since the last fold), but the next wrap can then
   go uncounted, so time since boot moves backward and a deadline made before the wrap can
   stall; after that the timeline stays one revolution behind for good.
   `hal.time.get_time_since_boot` states this requirement in its API comment.
   The USB logger's elapsed-time arithmetic in the
   48-bit microsecond domain (rule 6) sees the same low bits as before, so it is unchanged.

## Design tables

### Ownership: shared registers and how each is guarded

| Register (chip) | Bits owned by | Writers | Guard |
| --- | --- | --- | --- |
| CPU interrupt enable word (C3 `CPU_INT_ENABLE`, C6 and H2 `PLIC_MX` enable) | every CPU interrupt | `interrupt.enable`/`disable`: drivers, ISRs, `radio/osi.zig:ints_on/ints_off` (blob tasks, C3 and C6) | section (rule 1) |
| CPU interrupt type word | every CPU interrupt | `interrupt.set_type` | section (rule 1) |
| CPU interrupt clear word | every CPU interrupt | `interrupt.clear_pending` (1 << n, then 0) | one section around the pulse (rule 2) |
| priority, threshold, source map | one interrupt / the CPU / one source | plain writes | none: `_handle_interrupt` restores the threshold it saved with `MIE` clear |
| CLIC chips (ESP32-S31): `CLIC_INT_CTRL[n]` `IE`, `ATTR`, `CTL`, `IP` bytes; `mintthresh` | one interrupt / the CPU | `interrupt.*` | none: one byte per interrupt, no shared enable, type or clear word; the trap path writes no threshold ([ESP CLIC design](esp-clic.md)) |
| `SYSTIMER.CONF` | units 0-1, alarms 0-2 | `Unit.apply`, `Alarm.set_enabled` | section (rule 1) |
| `SYSTIMER.INT_ENA` | alarms 0-2 | `Alarm.set_interrupt_enabled` | section (rule 1) |
| `SYSTIMER.INT_CLR`, `UNITn_OP` | alarms / unit n | `clear_interrupt` (RTOS tick ISR), `Unit.try_read` | `.write` (rule 4). Freshness uses two latches (rule 7). |
| `SYSTIMER.UNITn_LOAD*`, unit disable | unit n | `Unit.write`, `Unit.apply(.disabled)` | caller-owned: changing unit n while another context reads it breaks rule 7; `hal.time` never changes unit 0 after `init` |
| SYSTIMER synthetic state and revolution count | unit n | `Unit.read`, `Unit.read_resident`, `Unit.read_or_fallback`, `Unit.read_extended`, the RTOS tick ISR's timeline fold (unit 0, rule 9); `Unit.write` resets the seed | section (rules 6 and 9) |
| C3 `SYSTEM.PERIP_CLK_EN0/1`, `PERIP_RST_EN0/1` | every peripheral | `system` helpers from most peripherals' init; `usb_serial_jtag.zig`, `aes.zig` and `sha.zig` directly (already inside a section) | one section per helper call covering both words; `peripheral_reset` holds one section for set and clear (rule 2) |
| C3 `SYSTEM.CPU_PERI_CLK_EN`, `CPU_PERI_RST_EN` | dedicated GPIO, assist-debug | `dedicated_gpio.zig` | section |
| C6 and H2 `PCR.*_CONF` with several writers: `TIMERGROUPn_CONF` (timer, `clocks/sleep_c6.zig`, `clocks/sleep_h2.zig`), `MODEM_APB_CONF` (analog, `pmu_analog_c6.zig`), `SYSTIMER_FUNC_CLK_CONF` (each `Unit.apply`), `PARL_IO_CONF` (`parl_io.zig`), `TSENS_CLK_CONF` (temperature), `SARADC_CONF` (ADC, temperature, sleep, `write_bit`), `AES_CONF`, `SHA_CONF`, `DS_CONF`, `HMAC_CONF`, on the H2 `ECDSA_CONF` (`aes.zig`, `sha.zig`, `rsa.zig`, `ecc.zig`; `radio/ieee802154/ack_aes.zig`, from the ACK ISR) | one peripheral, several modules | `write_bit` and direct `.modify` | section in `write_bit` (and `peripheral_reset`'s pulse), and at each direct writer not already inside one. `ecc.zig` needs none for `ECDSA_CONF`: every writer of that register only clears `ECDSA_RST_EN`. The owner of the RSA engine alone writes `RSA_CONF` ([ESP RSA accelerator](esp-rsa.md)) |
| H2 `PCR.SEC_CONF` (crypto clock source) | peripheral-wide clock configuration | `clocks/esp32_h2.zig:Config.apply`, `clocks/sleep_h2.zig` | the section both hold, which also covers their check that no task owns ECC or RSA |
| C3 `APB_CTRL.WIFI_CLK_EN`, `WIFI_RST_EN` | Wi-Fi, BT, PHY blocks | `radio.zig` init (guarded); `osi.zig` PHY enable/disable and `wifi_reset_mac` blob callbacks | section in the callbacks |
| `TIMGn.INT_ENA_TIMERS`, `TIMGn.REGCLK` | timer 0 and the MWDT of one group | `timer.zig`, `wdt.zig` | section |
| `TIMGn.WDTCONFIG0` and the RTC/LP WDT config words | one watchdog, changed through unlock, change, lock | `wdt.zig`, `wdt/*`, `timer.zig`, `hal.zig` | one section per sequence (rule 2) |
| `LEDC.CONF` (C3), `PCR.LEDC_SCLK_CONF` (C6), `RMT.SYS_CONF` / `PCR.RMT_SCLK_CONF` (C6), `DMA.MISC_CONF` | peripheral-wide clock configuration | `ledc.zig`, `ledc/esp32_c6.zig`, `rmt/esp32_c6.zig`, `gdma.zig` | section |
| `RMT.SYS_CONF` (C3) | one peripheral-wide clock configuration | `rmt/esp32_c3.zig` | whole-word write |
| `LEDC.INT_CLR`, `TIMGn.WDTFEED`, `LP_WDT.FEED` | channels / one watchdog | `ledc.zig`, `wdt*` | `.write` (rule 4) |
| C6 `PMU.IMM_HP_CK_POWER` (every field write-only) | BBPLL, clocks, sleep, PMU | `clocks/esp32_c6.zig`, `clocks/sleep_c6.zig`, `pmu_analog_c6.zig` | `.write` (rule 4), no section |
| C6 and H2 `MODEM_SYSCON`/`MODEM_LPCON` clock and reset words | Wi-Fi, BLE, 802.15.4, coex, ADC, PMU | C6: `analog/esp32_c6.zig`, `bluetooth.zig`, `adc/esp32_c6.zig` (guarded), `pmu_analog_c6.zig`; H2: `radio/esp32_h2.zig:apply_shared_clocks` (three clock words, guarded) | section where not already inside one; spans per rule 3 |
| analog `regi2c` bus | PLL, ADC, temperature, sleep, PHY | C3 ROM wrappers in `rom.zig`, C6 `pmu_analog_c6.zig:Bus` clients, C3/C6/H2 PHY blobs | C3 wrappers and PHY hooks share the MicroZig interrupt guard. C6 also guards the `Bus` span per rule 3. `radio/phy_i2c.zig` saves the outer interrupt state and restores it after the last nested exit. ESP-IDF forwards the PHY hooks to its analog bus lock. |

Rule 3 spans, all held under a caller's section today and given the precondition check:
`pmu_analog_c6.zig:Bus.begin/end` (writes back `MODEM_LPCON.CLK_CONF`, `CLK_CONF_FORCE_ON`,
`MODEM_LPCON`/`MODEM_SYSCON.CLK_CONF_POWER_ST`, `PCR.MODEM_APB_CONF`, `I2C_ANA_MST.ANA_CONF1`;
callers in `sleep_c6.zig` and `clocks/sleep_c6.zig:Saved.restore`),
`clocks/sleep_c6.zig:calibrate` (`PCR.TIMERGROUP0_CONF`; callers in `sleep_c6.zig`), `usb_serial_jtag.zig:Disconnect` (`INT_ENA`, `CONF0`; callers `reconnect` and
the sleep paths), `wdt.zig:C6_SleepGuard`. `analog/esp32_c6.zig:write_mask` holds its own section.

Caller-owned: the slow-clock calibration sequence on `TIMG0.RTCCALICFG*`, run by
`analog/esp32_c6.zig:calibrate_slow_clock` during radio init and by sleep entry. Radio init sets
a calibration-in-progress flag before releasing its clock setup section. `sleep_blocked`
checks the flag, and radio init clears it when calibration returns or fails.
Not shared, so unchanged: `LP_AON.STORE1` (one 32-bit field);
strobes in single-owner words (`LP_TIMER.UPDATE`, C3 `RTC_CNTL.TIME_UPDATE`, `MCPWM.UPDATE_CFG`, the
super-watchdog feed bit). Already guarded: `PCNT.CTRL`, `GPIO_SD.ETM_TASK_Pn_CFG`, GPIO pin
`INT_ENA`, the C6 `LP_PERI`/`LP_CLKRST` words and the C6/H2 `LP_AON.GPIO_MUX` word. No archive in the pinned
`esp-wifi-sys` package references the ROM's interrupt-enable functions (`esprv_intc_int_enable`,
`ets_isr_mask`, `ets_isr_unmask`).

### Events × phases: `Unit.try_read`

Each attempt uses two consecutive latch sequences. Each goes through **requested** (UPDATE
written), **latched** (VALUE_VALID set), and **reading** (the LO, HI, LO loop). An accepted
request clears VALUE_VALID while pending. A dropped request can leave it asserted.

| Event | First latch | Second latch |
| --- | --- | --- |
| predecessor already pending at entry | VALUE_VALID gates the read until the predecessor completes or a newer request supersedes it. Its count can serve as the first snapshot. | a different stable count requires a later latch |
| UPDATE dropped with VALUE_VALID still asserted | the previous count may serve as the first snapshot | unchanged VALUE rejects the pair. A later latch can still supply a fresh count. |
| nested read (ISR or another RTOS task) | its UPDATE may advance VALUE. If LO changes during the read, reread both halves. | same, then apply the pair comparison |
| our reissue while another context is reading | its LO may change and force it to reread both halves | same |
| debugger halt, then resume | the probe's base registers survive (Evidence). No request or latch corruption has been seen. | same |
| debugger attach | can write 0x20000000 into a0. Rule 8 keeps a0 free inside MMIO blocks. | same |
| unit unclocked, held in reset or disabled | polling can time out or a sticky VALID can expose old VALUE | unchanged VALUE or timeout retries within the pair budget |
| `Unit.apply(.disabled)` or `Unit.write` from another context | caller-owned (ownership table) | caller-owned |
| light sleep while a reader is preempted | lost latch consumes a retry | same if the latch is lost or the count stays equal |
| fatal diagnostics read the clock | bounded read until the first timeout, then advance the synthetic count (rule 6) | same |
| a preempting reader folds a newer sample before this one folds | n/a | the older sample keeps its own revolution and does not move `last` (rule 9) |

### Entry points

The interrupt-controller, SYSTIMER, clock and watchdog functions in the ownership table may be
called from foreground, ISR, RTOS task or blob-callback context, except the caller-owned rows, and
none returns `Busy`. The SYSTIMER read entry points wait for at most rule 5's retry budget.
The latch protocol preserves the caller's interrupt state. The read wrappers mask only to
access the synthetic clock state. A caller holding a section can extend its mask by the full
read time.
`Unit.read` keeps its signature for the existing callers. `Unit.read_extended` and the
extended fallback read are new; `hal.time` is their caller. The RTOS tick ISR folds unit 0
through a resident, non-panicking entry that uses `try_read` (rule 9).

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| `UPDATE` → `VALUE_VALID` latency | not specified | C3 TRM v1.4 §10.5.1 and C6 TRM v1.2 §13.5.1 prescribe the poll without a bound | measured by a self-test that repeats the poll on the raw registers and records the largest poll count, at 160 MHz, from flash and from RAM |
| stale latch | must never occur (rule 7) | not specified by the TRMs | the self-test spins a known number of CPU cycles (`MPCCR` on the C3 and C6 HP cores, per ESP-IDF v6.1.1 `rv_utils_get_cycle_count` and `SOC_CPU_HAS_CSR_PC`) between two reads with no read in between and checks the second count advanced by at least that time; any shortfall is a stale latch |
| `try_read` worst case (rule 5) | 176.4 µs at 160 MHz (C3/C6), 352.8 µs at their 80 MHz default, and 294 µs at 96 MHz (H2), under the per-access assumption below | this design: the longest it may extend a caller's critical section | choosing `poll_limit`, `reissue_limit` |
| `poll_limit`, `reissue_limit` | 32 and 3 | 32 is more than 10× the largest poll count `selftest_shared_regs` measured on the C3 and C6 at 160 MHz, from flash and from RAM. The worst case is 582 reads plus 6 writes. The timing estimate assumes 48 CPU cycles per access including loop overhead. The per-access cost is unmeasured | `Unit.try_read` |
| new critical sections | reads, writes and bit arithmetic only | rule 1 | every guarded update |
| fold window | 2^51 counter ticks, about 4.46 years at 16 MHz; the 52-bit count wraps after about 8.92 years | arithmetic | rule 9 |
| RTOS timeline fold | `timeline_refresh_ticks` is the largest power of two whose product with the rounded RTOS alarm period is at most one day in SYSTIMER counter ticks. The ISR takes at most one `try_read` per interval or catch-up that crosses a boundary. | rule 9 and [ESP scheduler invariant 10](esp-rtos.md#invariants) | tick ISR |

## Prior art

- `hal/timer/esp32_c3.zig:read`, `hal/timer/esp32_c6.zig:read`: bounded TIMG snapshot waits that
  return `error.Timeout`; `Unit.try_read` follows them, and `Unit.read` adds rule 6 because
  `hal.time`'s interface cannot fail. `hal/lp_timer.zig:now` snapshots under a critical section.
- `hal/timer.zig:Group.enable_clock`: an existing section around a clock and reset update.
- `radio/stop_panic_runner.zig`: the host harness for code that must panic.
- ESP-IDF v6.1.1: `components/riscv/include/riscv/rv_utils.h:rv_utils_intr_enable/disable` clear
  `mstatus.MIE` and raise the threshold around the enable-word update; `rv_utils_intr_set_type`
  is unguarded. `components/esp_timer/src/esp_timer_impl_systimer.c` guards `CONF` and alarm
  updates with `s_time_update_lock`, and `esp_timer_impl_advance` holds it across
  `systimer_hal_get_counter_value`, whose poll (`components/esp_hal_systimer/systimer_hal.c`) is
  unbounded. `components/esp_hw_support/regi2c_ctrl.c` locks the analog bus around each access.
  We also guard `set_type` (same word shape) and bound the poll.
- esp-hal 1.2.3 (`esp-hal/src/timer/systimer.rs`): `CONF_LOCK` and `INT_ENA_LOCK` around `CONF`
  and `INT_ENA`; `read_count` takes no lock and polls unbounded. Its CPU interrupt enable and
  type updates (`interrupt/riscv/basic.rs`, `plic.rs`, also reached at run time through
  `enable_direct` and `CpuInterrupt::enable`/`set_kind`) are unguarded.
- Wrap extension (rule 9): ESP-IDF v6.1.1 `esp_timer_impl_get_time`
  (`components/esp_timer/src/esp_timer_impl_systimer.c`) converts the raw 52-bit count to
  microseconds with no extension, so its clock also falls back to zero at the wrap. Zephyr
  v4.5.0 `drivers/timer/esp32_sys_timer.c` declares `TIMER_CORE_COUNTER_WIDTH 52`, and
  `drivers/timer/system_timer_generic.h` masks every counter delta to that width, accumulates
  it into a 64-bit tick count, and keeps successive announcements within half the counter
  span. Linux v7.3 `kernel/time/sched_clock.c` folds masked deltas into a 64-bit epoch and
  re-arms `sched_clock_poll` before the counter can wrap. Rule 9 uses the same masked delta
  and half-span window; the RTOS tick ISR plays the role of the periodic poll.
- In this tree, two radio paths already extend unit 0 for their own domain and stay as they
  are. `radio/ble/npl.zig:State.observe_clock` keeps a per-controller `u64` baseline in the
  BLE callout worker, which samples unit 0 at least once per poll, and its host tests drive
  that baseline directly. `radio/ieee802154/portable_core.zig:PublicClock.sample` extends in
  the 48-bit microsecond domain from one producer context and returns `error.AmbiguousSample`
  for a delta outside the half span, because there a stale sample is a fault. Rule 9 serves
  many concurrent readers, so a stale sample is expected there and keeps its own revolution.

## Shared patterns

- [Interrupt handling and ISR routing](interrupts.md): critical sections nest; this doc says which
  register updates take one.
- [ESP USB Serial/JTAG logger](usb_serial_jtag_logger.md): its panic-path deadlines read
  `hal.time` and compute elapsed time across synthetic rollover (rule 6).

## Evidence

- Rules 1 and 2: `shared_registers_test.zig` drives the common `update(word, clear_mask, set_mask)`
  with raw, packed-MMIO and C3 register-pair fakes whose ISR update lands between read and write
  unless a section is held, and records one section across the CPU clear pulse, the C3 reset pulse
  and the watchdog unlock, update, latch and relock. The ownership table is the review checklist
  for which production sites use it.
- Rules 5 to 7: the same suite runs `systimer_read.zig`'s generic loops against fakes that drop the
  UPDATE with and without VALUE_VALID asserted, complete a pending predecessor after a dropped UPDATE, never latch, re-latch between LO and HI, exhaust the LO budget, and return an older
  snapshot after a newer one, plus rollover and reload; `systimer_panic_runner.zig` checks the
  first-timeout panic and the synthetic count inside the panic handler; the USB logger suite checks
  a stalled panic write still times out and an uninitialized SYSTIMER still allows a full panic message.
- Rule 9: host tests fold samples across the 2^52 wrap through the real `State` and check the
  first fold seeds above 2^51 without a revolution, the extended count keeps increasing,
  a late fold beyond the window at revolution 0 with no wrap in between returns its own time, that a stale sample folded after a newer one (on either side
  of the wrap) returns its own revolution without moving `last`, that a synthetic advance
  across the wrap carries, and that `hal.time`'s microseconds and the BLE and radio-timer
  millisecond clocks keep increasing across the wrap.
- Rule 8: `systimer.zig:Counter.request`, `Counter.wait_valid` and
  `Counter.snapshot` each use one asm block. Cross-target builds compile these blocks
  and hardware runs exercise the wait timing.
- On hardware, `selftest_shared_regs` (C3 and C6, flash and RAM images; run on an ESP32-C3
  rev v0.4 and an ESP32-C6 rev v0.2, also across repeated OpenOCD attaches; the H2 has no TIMG
  HAL yet, so it has no lost-update run; `selftest_h2` checks the H2's SYSTIMER through `hal.time`) changes the guarded words
  from a software-interrupt ISR and the foreground and reports lost updates per register, the
  `VALUE_VALID` poll maximum, any stale latch, and whether unit 0 advances 10 ms (read with
  `Unit.try_read`) within a cycle-counter deadline.
- The a0 write: `debug_attach_probe` (C3, C6 and H2) counts changes to registers held across
  tight loops. On an ESP32-C3 (rev v0.4), an ESP32-C6 (rev v0.2) and an ESP32-H2 (rev v1.2) with openocd-esp32
  v0.12.0-esp32-20260831, OpenOCD attaches wrote 0x20000000 into a0 whether a0 was a load's base
  (loops A, B), a loop counter (the old loop D) or a sentinel held during RAM loads (loop E) or
  during `UNIT0_OP` loads based on a1 (loop F); the a1 marker and the RAM loop's base were never
  hit, and halt and resume cycles changed nothing. Loop D samples the hardened single read
  (`read_op`), not the full wait. Whether the chip or the attach sequence writes a0 is not known.

## Open questions

- The per-access cost behind the worst case of `try_read` is assumed, not measured.
- A debugger attach can overwrite a0 anywhere, not only in SYSTIMER code; rule 8 protects only the
  `Unit.read`/`Unit.try_read` waits, where `hal.time` spends idle time. Elsewhere a live value in a0
  at the moment of an attach is lost: a poll loop can hang, a computed deadline or address can be
  wrong, or a read-modify-write can store to address 0x20000000.
- The existing long critical sections in rule 1 (bounded polls up to 100000 iterations, the 10 ms
  detach hold in `Disconnect.finish`) extend interrupt latency; not changed here.
- Whether `hal.time` should stall unit 0 while the CPU is halted, as ESP-IDF does
  (`esp_timer_impl_early_init`, `systimer_hal_counter_can_stall_by_cpu`); kept `.enabled`.
