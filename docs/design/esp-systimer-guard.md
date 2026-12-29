# ESP32-C6 SYSTIMER guard

Covers: port/espressif/esp/src/hal/systimer_guard.zig, port/espressif/esp/src/hal/systimer_guard_logic.zig, port/espressif/esp/src/hal/systimer_read.zig, port/espressif/esp/src/hal/rtos.zig, port/espressif/esp/src/hal/sleep_c6.zig, port/espressif/esp/src/hal/systimer.zig, port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig, examples/espressif/esp/src/selftest_systimer_guard.zig

## Purpose

On some ESP32-C6 boards, bits of a running SYSTIMER counter go from 1 to 0 while a radio transmits
([espressif/esp-idf#19036](https://github.com/espressif/esp-idf/issues/19036), open at Espressif). The
counter then goes on from the lower value. Unit 0 serves `hal.time`, unit 1 serves the RTOS tick, and
both can be hit. Without a repair, a loss in unit 0 puts `hal.time` back by up to days, and everything
that waits for a later time waits for the lost time again. A loss in unit 1 stops the tick until the
counter has reached its old alarm value again, and with it every sleeping task.

The guard ends these lasting effects: it looks for a loss at every tick, and nominally every 20 ms if the
tick has stopped or is slow, and puts the counter back. It does not prevent the fault and does not hide it. In the time between a loss and its
repair a reader can get a count that is too low (invariant 5).

## Code map

- `systimer_guard.zig:check`: compares the two units and repairs the one that is behind. Resident in
  RAM, called with interrupts masked.
- `systimer_guard.zig:suspend_for_sleep`, `resume_after_sleep`: hand LP timer target 0 to `sleep_c6.zig` and back.
- `systimer_guard.zig:status`: number of repairs and the last lost amount, per unit.
- `systimer_guard_logic.zig:decide`: what a set of samples means. Pure, runs on the host.
- `systimer_read.zig:State.fold`: never returns less than it has returned before.
- `rtos.zig:service_tick_alarm`, `interrupt_handler_c`: the periodic callers of `check`.
- `rtos.zig:wait_budget`: limits how long a wait trusts one raw sample.
- `portable_core.zig:recover_public_clock`: the 802.15.4 driver's caller.

## Invariants

1. **Repair in the counter, not beside it.** The guard loads the corrected count into the unit that
   lost bits. The SYSTIMER alarms compare with the hardware count, and the 802.15.4 driver, the
   coexistence cutoffs and `wait_ticks` read it raw, so an offset in software would leave them wrong.
   By the manual an alarm whose target passed meanwhile fires at once after the load (C6 TRM v1.2 §13.4.2, Table
   13.4-2). `selftest_systimer_guard` tests it for an alarm that was armed before.
2. **The units differ by a constant.** Both count the same 16 MHz clock, so `unit1 - unit0` modulo
   2^52 stays what it was when the tick was started (`offset`). `check` reads unit 0, unit 1, unit 0 and unit 1 in
   one masked section (the bracket). The first unit 1 sample was taken between the two unit 0 samples, so the difference at that moment
   lies between it less the second and it less the first unit 0 sample. `check` judges this whole
   range less `offset`, never a single value of it. The second unit 1 sample only measures time: a loss in unit 0
   inside a slow bracket can make the range look narrow, but then either the unit 1 samples lie far apart or the
   range lies far from zero.

   | Bracket | Meaning | Action |
   | --- | --- | --- |
   | a sample is missing, the two samples of a unit lie more than `bracket_limit` apart, or the range comes within `limit` of the half wrap (2^51) | not usable | none (invariant 8) |
   | the whole range is within `limit` of zero | the units agree | none. While `settling`, invariant 9 |
   | anything else | the unit on the side of the middle of the range has lost bits | load it from the other (invariant 9) |

   The limits are chosen so that in a usable bracket healthy units always agree and a loss of bit 10 or more that is
   in the samples never does (table 5). The rows are the same while `watching` and `settling`. A check is **conclusive**
   if its last bracket shows that the units agree, so also after a repair that is confirmed in the same call.
3. **The unit that is behind has lost bits.** Every raw capture of the fault on SYSTIMER shows cleared
   bits only. The other unit is right and gives the count to load. Which one is behind can be told while
   the measured range stays clear of the half wrap, as it does for every single bit up to 50. Closer to
   the half wrap it can fit both units, and neither is loaded. The units start at zero and need more than four years without
   a reset to lose that much. If both have lost bits since the last check, the smaller loss stays (Open questions).
4. **Time never goes back for a reader of `hal.time`.** `State.fold` returns the last count for a
   sample that is older, and so do the raw reads that fold (`Unit.read`, `read_resident`,
   `read_raw_resident`, which the BLE callouts use). `fold` cannot tell a preempted reader's older
   sample from a counter that lost bits, and the last count is a valid "now" for both. Between a
   loss and its repair `hal.time` stands still, and after the repair it goes on at the right time. A
   repair never touches the fold state.
5. **What a reader may see before the repair.** Until the next conclusive check (table 5)
   a sample can be too low by the lost amount. A deadline judged in that time can be taken as not yet
   reached, and one computed in it can lie too early. This is accepted. The raw reads and their time
   budgets do not change. Three things must not outlast the repair:
   - A distance of 2^51 or more between a caller's own samples means "not yet", never "elapsed". `Cutoff` and the
     802.15.4 public clock do so already. `wait_until`, `wait_ticks_resident` and the PHY frequency-hop fallback in
     `osi.zig` change.
   - A scheduler wait bounded by a raw cutoff sleeps for `wait_slice` at most and then compares with the cutoff
     again. A single low sample would otherwise become a sleep as long as the lost time, on a scheduler clock
     that is right. All such waits, on mutexes and semaphores alike, get their length from
     `rtos.zig:wait_budget`, and their loops compute it again after each wake.
   - The 802.15.4 driver reports its clock fault for a sample behind its own last one, as before. A new
     baseline of its public clock, the first one or one after a fault, starts from the unit 0 count of a
     conclusive `check`, and the clock must advance from that count. On a low counter the baseline would turn the
     repair into a jump of the driver's clock. Without a conclusive check the fault stays latched and the next
     Enable tries again.
6. **A tick is never serviced from a bad count.** The tick service runs `check` first and uses the unit 1
   count it returns, repaired if need be. `service_ticks` ignores a count that lies behind the last
   tick: taken as a distance, it would be close to 2^52, end every sleep and move the tick count by years.
7. **The tick has an explicit target and a second source.** The tick interrupt comes from unit 1, so a
   loss there silences it. In a guarded image the tick alarm is in target mode, and each service sets it
   to `last_tick_target` plus one period. That is a boundary of the scheduler's own count, so a repair does
   not shift the tick, and the manual says what happens if the target has passed. LP timer target 0
   runs from the LP slow clock. It is armed 20 ms ahead and moved on by the tick, so at the usual tick rates it
   fires only if the tick has stopped, and at slow ones it does the checking between ticks. It only
   wakes the guard. Its clock is usually an RC oscillator and says nothing about the lost amount. It shares the scheduler's CPU
   interrupt, and both sources run the same service: `check`, `service_ticks`, next tick target, next LP target.
8. **An unusable bracket changes nothing.** No unit is loaded, no `offset` taken and no phase left, and the next check
   starts from new samples. If unit 1 answered, its count is
   still serviced under invariant 6, so a silent unit 0 does not stop the scheduler. A read-back without an answer after
   a repair leaves the count of the bracket before it. If unit 1 did not
   answer at all, the tick traps, as it does without the guard.
9. **A repair ends with a measured offset.** Right before a load, `check` samples the good unit once more. Unit 1 gets that
   count plus `offset`, unit 0 gets it less `offset`, both modulo 2^52. The load
   still takes effect a little later, so the units do not come back to exactly `offset`. After a load the guard
   is `settling`, and each further bracket, in the same call or a later one, falls under invariant 2 with the old `offset`:
   - The units agree: the middle of the range is the new `offset`, the guard is `watching`, and the check is conclusive.
   - A unit is behind: the load had no effect, so the whole loss is still in the range, or it came late. The unit is loaded again and
     the guard stays `settling`.
   - The bracket is not usable: nothing is loaded, and the guard stays `settling`.

   The start uses the same path: the middle of the first usable bracket is a provisional `offset`, and the guard starts `settling`. A loss before that becomes part of the constant. It is shorter than the time since the
   reset, and the fold hides it. The first tick target is one period after the unit 1 count
   returned by the startup bracket. If that bracket cannot seed an offset, the next usable
   bracket seeds it. A check takes at most two brackets, so read-back and a repeated load
   cannot keep the scheduler in the interrupt.
10. **Off means absent.** Without the guard an image has none of its code, state or interrupt routes, and
    its tick alarm stays periodic. The changes to `fold`, `service_ticks` and the waits stay for every chip.
    The 802.15.4 driver then takes its baselines from its own samples, as before.

A guarded unit is always `.enabled` and is never written by anything else: `Unit.write` and any other
`Unit.apply` on it panic, since a unit that stops with the CPU or restarts looks like a loss.

`hal.systimer_guard` is `.auto`, `.on` or `.off`. `.auto` is on for an ESP32-C6 image with the RTOS and
a radio, unless it has an LP core companion, which owns the LP timer. `.on` in an image that cannot
have it is a compile error. The radios an image selects decide, not the ones it starts: Wi-Fi is selected by default,
so with `.auto` an ESP32-C6 image with the RTOS and without a companion has the guard even if it starts no radio. To write
unit 0 itself, such an image has to say `.off`. Unit 1 belongs to the RTOS either way. The fault has not been reported for the ESP32-C3 and the ESP32-H2.

## Design tables

### 1. Phases

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `off` | target 0 parked | boot | `rtos.init`: units running, provisional `offset` taken from a usable bracket, target 0 armed | foreground, masked |
| `watching` | both units count, target 0 armed | the units agree while `settling`, `resume_after_sleep` if it was left for the sleep | a load, `suspend_for_sleep` | any caller of `check`, sleep |
| `settling` | both units count, target 0 armed, a load may still be without effect | `rtos.init`, a load, `resume_after_sleep` if it was left for the sleep | the units agree (invariant 9), `suspend_for_sleep` | any caller of `check`, sleep |
| `suspended` | target 0 belongs to `sleep_c6.zig` | `suspend_for_sleep` | `resume_after_sleep` | sleep, masked throughout |

### 2. Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| phase, `offset`, `status` | `rtos.init`, `check`, the two sleep calls | the same, `status` | critical section |
| `UNITn_LOAD*` | `check`, and `Unit.write` before the guard starts | hardware | critical section |
| fold state of unit 0 | the readers ([shared registers, rule 9](esp-shared-registers.md#invariants)) | the readers | critical section. The guard never writes it |
| tick alarm target | the tick service | hardware | critical section |
| LP timer target 0 and its interrupt enable | the guard, `sleep_c6.zig` while `suspended` | hardware | phase |
| LP timer snapshot (`UPDATE`, `BUF0`) | `lp_timer.now` | its caller | critical section, as before |

### 3. Events × phases

| Event | `watching`, `settling` | `suspended` |
| --- | --- | --- |
| unit 0 loses bits | the next tick or target 0 repairs it. Until then `hal.time` stands still and an alarm on unit 0 is late | found by `resume_after_sleep` |
| unit 1 loses bits | the tick alarm comes late by the lost time or target 0 fires, whichever is first. `check` repairs unit 1, and the same service catches up the missed ticks and sets the next target | the same |
| unit 1 loses bits while its alarm is pending | invariant 6 | the same |
| the load has not taken effect at the read-back | the deviation is still the loss, so the units do not agree: a usable bracket loads again, any other leaves it to the next check | the same |
| a unit loses bits inside the bracket | if the lost amount is in the samples that make the range, the bracket is not usable or shows the loss. If it is not, the samples are good and the next usable bracket shows it. At the start it becomes part of the constant (invariant 9). | the same |
| both units lose bits between two checks | invariant 3 | the same |
| interrupts masked for longer than 20 ms | each of target 0 and the tick that came due is pending at the end. If both are, the first one served does the work and the other finds less than a tick to service | not applicable |
| target 0 fires although the tick is alive | the same service: nothing to repair, perhaps nothing to service | not possible, sleep owns it |
| unit 0 stops answering | invariant 8. `hal.time` panics at its next read, as before | the same |
| light sleep or deep sleep that is entered, refused or fails | not applicable | both units stop together or both go on, so `offset` holds. `suspend_for_sleep` checks, retires a pending compare and clears its latch. Both calls sit in `sleep_c6.zig:enter`, which light and timed deep sleep share. `resume_after_sleep` runs on every path that returns after `suspend_for_sleep`, including the one on which the clocks could not be restored, after the sleep code has cleaned up target 0 and dealt with the clocks and before interrupts are restored. It checks and arms target 0 |

The level of the alarm that is served is cleared before `check`, so a match that comes during it stays pending.

### 4. Entry points × phases

| Call | `off` | `watching`, `settling` | `suspended` | Context |
| --- | --- | --- | --- | --- |
| `check` | reads both units | runs. Returns the count of each unit that answered and whether the check was conclusive | reads both units | masked. ISR, task or cache-off code |
| `status` | zeros | runs | runs | any |
| `suspend_for_sleep` | nothing | checks, parks target 0 | panics | masked, `sleep_c6.zig` |
| `resume_after_sleep` | nothing | panics | runs | masked, `sleep_c6.zig` |

### 5. Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| `bracket_limit` | 16 µs (256 counts) | above three ordinary snapshots at every CPU clock, 40 MHz included, which the self-test measures. A bracket that spans more is not usable | invariant 2 |
| `limit` | 32 µs (512 counts) | `offset` is the middle of a range of at most 16 µs, so it is off by 8 µs at most. Healthy units then lie within 24 µs of zero, and a loss of 64 µs, bit 10, at least 40 µs away. A bracket that hides 48 µs or more of a loss in unit 0 behind its own length fails for one of its units. Bit 10 is the smallest one in the raw captures of the issue, from an ESP32-P4. A load that takes effect within 8 µs settles at the first usable bracket, a later one can cost another load | invariants 2 and 9 |
| `wait_slice` | 20 ms in scheduler ticks, at least one tick (so 1 s at 1 Hz) | like the distance of target 0. A grant still makes the waiter ready at once, so a low sample can only delay a timeout, by about one slice after the repair | invariant 5 |
| distance of target 0 | 20 ms of the selected LP slow clock, at the nominal 136 kHz of the RC oscillator or at 32.768 kHz. The error of the RC oscillator moves it by a few per cent | later than a tick delayed by a few milliseconds of masked code | invariant 7 |
| move of target 0 | every eighth tick at 1 kHz, every tick from 8 ms periods up | keeps the LP timer writes rare | invariant 7 |
| time from a loss to the first check | until the next compare that can still fire, plus the time interrupts are masked. For unit 0 that is the next tick or target 0. After a loss in unit 1 the tick comes late by the lost time, so it is target 0 if that is earlier | table 3 | invariant 5 |
| time between attempts | the same interval, for each check that is not conclusive | no bound on the repair follows from it. A snapshot that fails once usually succeeds at the next check | invariants 5 and 8 |
| cost per tick | without a deviation three bounded snapshots and three register writes more than without the guard. Measured by the self-test | invariants 2 and 7 | tick ISR |
| repair error | the skew of one check plus the latency of the load. Measured by the self-test | invariant 9 | `hal.time` after a repair |

### 6. Spec rules

- Loading a unit changes the count at once and the unit goes on from the loaded value (C6 TRM v1.2
  §13.4.1). The manual itself prescribes this load to correct the count after light sleep (§13.5.4).
- A target up to 2^51 - 1 behind the count fires immediately, one that is ahead fires when it is
  reached (§13.4.2, Table 13.4-2).
- LP timer target 0 and its interrupt go to the HP CPU (§12.4.3). The interrupt source is
  `LP_RTC_TIMER`.

## Prior art

- `systimer_read.zig`: the bounded snapshot and the fold of [shared registers, rules 5 to 9](esp-shared-registers.md#invariants).
  The guard uses the same reads. Only the value for an older sample changes.
- `sleep_c6.zig:alarm_plan`, `cleanup_plan`: how target 0 is armed and retired. The guard uses the same order of writes.
- ESP-IDF v6.1.1 (`esp_timer_impl_systimer.c`, `freertos/port_systick.c`) uses the two units as we do and has
  no check. `esp_timer_impl_advance` loads unit 0 for light sleep. esp-hal and Zephyr have no check either.
- [danjurgens/esp32c6-systimer-backstep](https://github.com/danjurgens/esp32c6-systimer-backstep) and
  [meeowgler/esphome-systimer-guard](https://github.com/meeowgler/esphome-systimer-guard) compare the
  counters every millisecond from a timer or a task and load unit 0. The second one found with the RTC
  timer that unit 1 loses bits too, and counts that without a repair. The design here is our own
  from the published findings. It also restores unit 1, and it keeps working when the tick stops.
- Rejected: SYSTIMER from RC_FAST instead of the crystal. The fault did not come back in the one published test, but the clock
  is about 500 ppm off, too far for 802.15.4 timed operations.
- Rejected: less Wi-Fi transmit power by default. It made the fault rarer on affected boards but costs range
  on all boards, and 802.15.4 alone has caused the fault as well. An application can still choose it.
- Rejected: a general-purpose timer as the second source. It counts the same crystal clock and has shown the
  same fault on the ESP32-P4, and it would take a timer from the application.
- Rejected: hiding the fault from every raw reader. It would need a check inside the short, bounded reads of the
  radio code, to improve decisions made in the few milliseconds after a rare event.

## Shared patterns

- [esp-shared-registers](esp-shared-registers.md): critical sections, bounded snapshots, the fold.
- [esp-rtos](esp-rtos.md): invariant 10 (durations) relies on a tick count that does not jump, invariant 11 on code in RAM.
- [esp-ieee802154-coex](esp-ieee802154-coex.md): the raw users of unit 0.

## Evidence

The fault cannot be called up, but its effect can: loading a unit with some bits of its count cleared
leaves the counter in the same state.

- Invariants 2, 3, 6, 8 and 9: host tests of `decide` and of the tick service, with offsets of either sign, with every single bit from 10 to 50 and
  groups of bits below 51 cleared in unit 0 and in unit 1, before and after the 52-bit wrap, with the alarm
  pending and not pending, with slow snapshots of healthy units, with unit 0 silent for several ticks, with a loss
  at every point inside brackets of any length, and with a load that is late, that never takes effect or whose read-back is missing. The start is tested with a loss inside its first bracket. The load that is late
  or has no effect is also tested with the smallest loss, bit 10, at every position of the unit 1 sample in the bracket and for
  brackets up to and above `bracket_limit`, and across a sleep. Losses close to half a wrap load the right unit or none.
- Invariant 4: host test of `fold` with a loss, with a preempted reader and with a reader preempted across a repair.
- Invariant 5: host tests of the three waits with a sample behind their start, of a wait on a held mutex and on an empty semaphore whose
  first sample is low and which must still end near its cutoff, and of the 802.15.4 driver's first baseline and its
  recovery on a low counter, with the check conclusive, without a usable bracket and still settling, that is repaired afterwards.
- Invariants 1 and 7, the sleep row of table 3 and the timing budget: `selftest_systimer_guard` on an ESP32-C6. It loads
  such counts into the running units at 1 kHz and at 1 Hz, with the tick alarm pending and not, with and
  without 802.15.4 reception, and after a refused, a failed and a completed light sleep. It also makes the restore of the PLL fail, so that the
  CPU stays at 40 MHz, and measures snapshots and loads there. One case at 1 Hz makes the first check
  unusable and measures the time to the first check and to the repair separately. Another moves unit 1 across the target of
  an armed alarm without writing the target again. It compares
  `hal.time`, the length of `rtos.sleep`, the tick count and the next hardware ticks with the CPU cycle counter.

## Open questions

- A unit can stop answering snapshots. `hal.time` then panics as before
  ([shared registers, rule 6](esp-shared-registers.md#invariants)). Whether a reset of SYSTIMER ends that state is not known.
- Losses in both units within one check interval have been captured on an ESP32-P4, not on an ESP32-C6. The smaller loss then
  stays. A repair needs a third clock that is accurate enough, and the RC slow clock is not.
- An image without the RTOS has no periodic check. `hal.time` stands still there for the lost time.
- The ESP32-P4 has the same fault. It needs a wake-up source of its own.
