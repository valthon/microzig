# ESP scheduler (`hal.rtos`)

Covers: port/espressif/esp/src/hal/rtos.zig, port/espressif/esp/src/hal/radio/task_prepare.zig, port/espressif/esp/src/hal/radio/osi.zig, port/espressif/esp/src/hal/radio/blob_osi.zig, port/espressif/esp/src/hal/radio/timer.zig, port/espressif/esp/src/hal/radio/coex_timer_wait.zig, port/espressif/esp/src/hal/radio/ieee802154/phy_tracker_h2.zig, port/espressif/esp/src/hal/radio/ble/npl.zig, port/espressif/esp/src/hal/radio/ble/controller.zig, port/espressif/esp/src/hal/radio/test_coex_host.zig, port/espressif/esp/src/hal/coex_callback_test.zig, port/espressif/esp/build.zig, examples/espressif/esp/src/rtos.zig, examples/espressif/esp/src/selftest_rtos.zig, examples/espressif/esp/build.zig

## Purpose

A single-core, priority-preemptive scheduler for the RISC-V ESP chips (C3, C6, H2). It runs
application tasks and the radio blobs' worker tasks (Wi-Fi, BLE, 802.15.4) and offers the blocking
primitives they use: `sleep`, `Mutex`, `Semaphore`, `Queue`, `Signal`, `join`. A SYSTIMER
periodic alarm drives the tick. A software interrupt requests dispatch from an ISR or a task with interrupts already masked. It does
not do SMP, tickless idle or stack-overflow detection. A `u32` count of seconds, milliseconds or
microseconds converts to ticks without saturation at any tick rate, and a finite `sleep`,
`Mutex`, `Semaphore`, `Queue` or `Signal` wait keeps that converted deadline across sleep
slices until it is met or the wait is satisfied; the single-shot primitives take at most one
slice. Invariant 10 gives the rounding bounds.

## Code map

- `rtos.zig:RTOS_State`: ready queue, two sleep queues (current and overflow), tick counter.
- `rtos.zig:make_ready`, `yield_inner`, `interrupt_handler_c`: every list move.
- `rtos.zig:change_priority`, `set_base_priority`, `update_effective_priority`: priorities.
- `rtos.zig:PriorityWaitQueue`, `WaitRegistration`: the wait list behind `Mutex`, `Semaphore` and
  `TypeErasedQueue`, and the one registration a blocked task holds.
- `rtos.zig:Signal`, `join`, `detach_task`, `free_exited_task`, `wait_and_free`: one-waiter waits
  and task teardown.
- `rtos.zig:Duration`, `ResolvedTimeout`: time conversions.
- `task_prepare.zig:prepare_task`: allocates `Task`, argument tuple and stack in one block.
- `osi.zig:RecursiveMutex`: the blob's recursive mutex, which inherits through the same primitives.
- `rtos.zig:portable_phy`: enables the reserved PHY priority and cache-off dispatch guard
  for portable 802.15.4 targets.

## Invariants

1. **One guard.** Every field in the ownership table marked "critical section" is written only
   with interrupts masked. Each function that writes one enters a critical section itself
   (sections nest), or is documented "inside a critical section" and asserts in safety builds
   that interrupts are masked. Host tests model nesting and interrupt restoration.
2. **One list, one registration.** A task is on at most one scheduler list (ready, sleep 0,
   sleep 1), and `task.state` names it. Moves go through `make_ready`, `detach_task`, `yield_inner` or interrupt
   dispatch, each of which removes before it inserts. A blocked task holds at most one wait
   registration, `task.wait: WaitRegistration`, a tagged union of `none`, `queue` (a
   `PriorityWaitQueue` node and, for a mutex wait, a pointer to its `MutexState`), `signal` (a `Signal`'s `awaiter`
   slot) and `join` (the target task). The registration of a joiner `J` is `J.wait = .join(T)`;
   the *claim* is `T.joiner = J`, a separate field that outlives the wait (invariant 6).
3. **Whoever ends a wait unlinks it.** `make_ready` clears the registration of the task it makes
   ready, so every waker (`wake_one`/`wake_all`, `Signal.put*`, target exit, a driver's
   `make_ready`) unlinks under the same critical section; `service_ticks` on expiry and `detach_task`
   do the same (FreeRTOS `xTaskIncrementTick` and `xTaskRemoveFromEventList`). No exit path of any
   wait leaves a registration behind, and no wait list ever holds a task that is ready or running.
   Target exit clears only the joiner's registration, never the claim.
4. **Waits re-check their condition.** A wake is a hint. A timed call can attempt immediate
   progress on entry, including with a zero timeout. After parking or yielding to a peer it
   checks the same absolute deadline before retrying the predicate or transferring more data.
   A timed-out waiter passes available progress to a peer before returning. Detaching a ready
   task drops its wake, as FreeRTOS `vTaskDelete` does. `join` loops until its target exits.
   `sleep` checks its absolute deadline after every wake, so an explicit `make_ready` cannot
   shorten it.
5. **Wake per unit of progress.** `TypeErasedQueue` wakes one getter when it adds data and one
   eligible putter when it frees space. Streaming puts can use any space. An atomic `put_front`
   registers the size it needs, and a wake skips it if that much space is unavailable. A
   woken waiter passes remaining progress to an eligible peer before returning or parking again.
   This lets `put(&.{a, b})` serve two `get_one` waiters and lets small writes proceed while a
   larger front write waits for space. With interrupts masked on entry, a wake from a partial
   transfer or front-put repark pends dispatch. The caller still parks if it needs more progress,
   with the same minimum and deadline as a call entered with interrupts enabled.
6. **One reaper and no abandoned ownership.** Only `join` claims a task. A second joiner
   panics. Repeated joins by the claimant reuse the claim. First acquisition increments
   the claimant's `claims_held` under the guard, including when the target has already exited.
   The claim remains counted after `join` returns. `free_exited_task` validates the exited
   target and its claim, releases the claim and decrements its holder's count, and marks
   the target reaped before leaving the guard and calling the allocator. Further operations
   on a reaped handle panic while its storage is valid.

   Detach and self-exit reject a task with a nonempty `owned_mutexes` list or nonzero `claims_held` before
   changing its state or registrations. Each regular or recursive mutex contributes one
   held mutex until final release. An unowned task can exit with an incoming claim and can
   be detached by its claimant. A task blocked in `join` owns a claim and cannot be detached.

   Operations that can block and task join, detach, and reap reject ISR context before
   changing state. Explicit nonblocking attempts are allowed in an ISR. Reaping also
   requires interrupts enabled. `wait_and_free` checks that requirement
   before joining. Task-only operations cannot use the interrupted task's identity even if
   the C trap wrapper has enabled interrupts.
7. **Allocation metadata is always recorded.** `Task.allocation_alignment` and `Task.wait` exist in
   every configuration; every free uses the recorded alignment. `join_and_free_with_args` is
   removed; its caller uses `wait_and_free`.
8. **Exact priority inheritance.** A task's effective `priority` is the maximum of its base
   priority and the highest effective waiter priority on each mutex it owns. A null
   `base_priority` means the initial `priority`; the first effective change saves that
   base. Regular and recursive mutexes use the same intrusive ownership list. Only the
   first acquisition and final release change the list, and ISR ownership is separate.
   A mutex stays at one address while owned or queued on. The deletion adapters reject
   held mutexes and mutexes with registered waiters.
   `recompute_effective_priority` scans the held mutexes, re-buckets ready tasks and reorders
   changed waiters. A changed mutex waiter propagates its priority to the upstream owner.
   In a mutex wait cycle, the tasks share the maximum of their bases and donations from
   outside the cycle. This lets expired waits withdraw donations even in a deadlock.
   This is stricter than FreeRTOS. FreeRTOS disinherits on release of the last held mutex
   and only disinherits after a waiter times out if the owner holds one mutex. When the
   running task drops in priority, compare the
   entire ready queue against its new priority. A foreground wake yields immediately
   when interrupts were enabled on entry. An ISR or a foreground wake entered with
   interrupts masked requests a software interrupt. The pending interrupt can switch
   tasks once the outer section restores interrupts. Only an interrupt that services at
   least one tick can rotate equal-priority tasks or consume the cooperative-switch
   suppression flag. Software-only dispatch and a duplicate alarm sample can switch
   only to a strictly higher-priority task.
9. **Portable PHY priority.** The portable target enables a scheduler priority above
   `Priority.highest`. `reserve_phy_priority` sets that base through `set_base_priority`.
   It survives mutex release and can be donated to other tasks. Spawn and public priority
   changes enforce the application range. Only the ESP32-C6 IEEE 802.15.4 coexistence
   target uses the parked restart cutoff. It uses the ordinary scheduler deadlines
   and bounds each wait slice by the live hardware cutoff. When that set includes
   BLE, the serialized lifecycle contributes a temporary floor to the owner's
   effective priority alongside mutex inheritance. The
   [association pause](esp-ieee802154-coex.md#wi-fi-association-pause)
   reserves the next priority above the PHY worker in C6 images with Wi-Fi
   and the portable 802.15.4 MAC.
   Use it for the admission task so a SYSTIMER expiry can dispatch it from an
   ISR wake without equal-priority tick rotation. Public task entry points
   retain the application priority ceiling.
10. **Durations.** `Duration` counts ticks in a `u64`. Conversions from a `u32` count of
    seconds (`from_s`), milliseconds or microseconds use the tick rate in Hz with a 64-bit
    intermediate and are exact: the largest product, `maxInt(u32)` × 99,999 Hz, is below 2^49,
    and the largest result, `maxInt(u32)` s at 99,999 Hz, is below 2^49 ticks, so no conversion
    saturates. Callers that scale a count before converting do it in the conversion, not in
    `u32`: `hal.time.sleep_ms` multiplies in `u64`, and the blob OSI `sleep(seconds)` uses
    `from_s`. `ResolvedTimeout.after_at` adds a duration to the serviced count
    with saturation and clamps the sum below the `non_blocking` and `never` sentinels. The
    clamp is unreachable in practice: the serviced count needs millions of years of uptime at
    the highest tick rate to come near it, and it still yields a finite deadline.

    The sleep queues keep a `u32` expiry and two epochs, so one sleep request, a *slice*, lasts
    at most `maxInt(u32)` ticks. `ResolvedTimeout.remaining` returns the ticks left, capped at
    one slice, and every `Duration` is capped at one slice before it becomes a `RemainingWait`,
    whose `expired` and `forever` sentinels lie just above that range; no conversion into
    `RemainingWait` or a slice truncates. Every finite wait (`sleep`, `Mutex`, `Semaphore`, `Queue`, `Signal`) keeps its
    absolute `u64` deadline, re-reads it after each wake (invariant 4) and sleeps another slice
    until the deadline passes, so its total length does not depend on the slice size. Callers
    of `ResolvedTimeout.tick` get one slice and loop the same way. The single-shot primitives
    take at most one slice: `YieldAction.sleep` clamps a longer `Duration` to one slice, and
    `PriorityWaitQueue.wait` returns after a wake, its timeout or one slice, whichever comes
    first. Its return is a hint like any wake; a caller with a longer deadline loops on a
    `ResolvedTimeout`. Interfaces with a narrower tick type saturate at their own type's
    largest finite value: the blob OSI `task_ms_to_tick` returns `i32` ticks, capped at
    `maxInt(i32)`, below the `OSI_FUNCS_TIME_BLOCKING` sentinel. Every consumer that narrows
    `to_ticks()` (the blob OSI, `select_next`, `coex_callback_test.zig`, and the
    `rtos_link_only.zig` asm operand, which cannot hold a `u64` on RV32) takes one slice or its
    own type's cap, never a truncation.

    Let `T` be the nominal tick period. With
    tick service current at registration and expiry serviced on time, rounding down
    (`from_ms`/`from_us`) gives an expiry in (request − 2T, request]. Rounding up and adding a
    tick for phase (`from_ms_at_least`/`from_us_at_least`) gives an expiry in
    [request, request + 2T]. A zero duration stays nonblocking. Alarm rounding can shift both
    bounds, and interrupt or task dispatch latency can delay the return.
    If tick service is behind at registration, the deadline is relative to the serviced count,
    matching FreeRTOS `xTickCount`. Catch-up can shorten either nominal delay by the tick backlog
    (for example, ticks elapsed during a masked interval), to as little as immediate expiry on
    interrupt restore. Callers that need a wall-clock minimum must recheck a native clock deadline.
    The alarm period is `round(systimer_hz / tick_hz)` SYSTIMER ticks. The periodic alarm uses a
    dedicated counter loaded with zero before the schedule starts. Only the tick ISR reads that
    counter during scheduling. It clears the alarm latch before sampling and services every
    complete period since the last serviced boundary. `now_ticks` returns the serviced count,
    matching FreeRTOS `xTickCount` while ticks are pending. Finite waits retain one absolute
    deadline and compute remaining time with interrupts masked. Sleep insertion uses that
    remaining duration and the same serviced count, so both select the same deadline and epoch.

    The tick ISR also keeps `hal.time`'s wrap-extended timeline current
    ([shared registers rule 9](esp-shared-registers.md#invariants)). When servicing moves the
    count across a multiple of `timeline_refresh_ticks`, the ISR takes one bounded unit 0
    snapshot with `try_read` and folds it into the timeline. At compile time, choose the largest
    power of two whose product with the rounded `alarm_period` is at most `86400 × systimer_hz`
    counter ticks. The boundary test uses the 64-bit serviced count, because the interval
    reaches 2^32 ticks at 49,767 Hz and above. A successful extended `hal.time` read,
    including the extended panic-fallback read,
    enables refresh. Raw reads and unit loads can seed the fold without enabling refresh.
    The ISR never folds while the synthetic fallback is active (shared registers rule 6), so a real
    sample cannot overwrite the synthetic count. A failed snapshot is skipped without
    recording a failure or panicking: the refresh is a background keep-alive, and a unit that
    stays broken still panics at the next `hal.time` read, which is where shared registers rule 6 reports it.
    The check is one comparison per serviced interrupt; the snapshot runs at most once per
    interval, plus once per catch-up that crosses a boundary. The tick ISR already takes one
    unit 1 `try_read` per tick with the same worst case, so this adds no new latency class.
11. **The scheduler itself runs from RAM.** In ReleaseSmall images, every
    scheduler function except the lifecycle functions in table 7 is linked into `.ram_text`,
    in every image that links `hal.rtos`. That covers the tick and dispatch path, every
    synchronization operation and the queue and list helpers they share. These functions
    fetch no code or constant from flash: no jump table, no anonymous aggregate, no panic
    message, no compiler-rt or libc routine outside ROM. A panic leaves through a cold
    function named `fail` or `fail_*`, which forms its message in flash. The scheduler masks
    interrupts and sets the dispatch interrupt pending through port-local helpers in
    `rtos.zig` that are `inline` or in `.ram_text`, not through the out-of-line helpers in
    `core/` and `modules/riscv32-common`, which other ports share. Debug and ReleaseSafe
    images keep safety panics whose messages are in flash. Other optimize modes are not
    checked.

    The invariant bounds what the scheduler fetches, not what runs after it. A dispatch can
    switch to a task whose code is in flash. In images without the portable 802.15.4 MAC, the
    flash cache is turned off only inside `hal.flash` and light sleep entry (`sleep_c6.zig`,
    `sleep_h2.zig`), both with every interrupt masked, so neither a tick nor an ISR wake can
    dispatch while it is off. In portable images, `interrupt_handler_c`
    acknowledges a pending software dispatch interrupt before calling
    `dispatch_from_interrupt`. The latter checks cache availability before
    removing a task from the ready queue. If cache is off, the task stays
    ready. The next eligible scheduler interrupt after cache resumes
    considers that task again, including a serviced periodic tick if
    there has been no intervening software dispatch. Cache resume itself
    does not issue a dispatch request. An ISR wake can therefore defer
    execution through the cache-off interval and until the next eligible
    scheduler opportunity.

    ESP-IDF v6.1.1 keeps in internal RAM the `FromISR` functions, the list insertion and
    removal they use, `xTaskGetSchedulerState`, the tick and the context switch, and leaves
    task-context FreeRTOS calls in flash (`components/freertos/linker.lf`,
    `FREERTOS_IN_IRAM=n`). MicroZig also keeps its task-context synchronization calls in RAM,
    because one timed operation serves both contexts: an ISR or RAM code may call
    `lock_with_timeout`, `take_with_timeout`, a queue `put` or `get`, or
    `Signal.wait_with_timeout` with `.non_blocking`.

## Design tables

### 1. Phases (task states)

| State | Lists the task is on | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `none` | none | `prepare_task` | `make_ready` (spawn), `detach_task` | foreground (spawner) |
| `ready` | ready queue | `make_ready`, `service_ticks` (sleep expired), `yield_inner(.reschedule)`, preemption in ISR | dispatch (`yield_inner`, ISR), `detach_task` | both, under the critical section |
| `running` | none | dispatch | `yield_inner` (any action), preemption in ISR | the task itself, or the ISR |
| `sleep_queue_0/1` | one sleep queue; maybe one registration | `yield_inner(.sleep)` | `service_ticks`, `make_ready`, `detach_task` | both, under the critical section |
| `suspended` | none; maybe one registration | `yield_inner(.wait)` | `make_ready`, `detach_task` | both, under the critical section |
| `exited` | none; `joiner` claim may remain | `yield_inner(.exit)`, `detach_task` | `free_exited_task` | the claimant, else the code holding the handle |
| `reaped` | none | `free_exited_task` | memory freed | the reaper |

The tick-overflow swap of the two sleep queues swaps the role *pointers*; a task's state tag names
the array slot it is on, so it stays correct across the swap.

### 2. Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `task.state`, `task.node` | foreground, tick ISR | both | critical section |
| `task.ticks` (sleep deadline) | `yield_inner(.sleep)` | `service_ticks` | critical section |
| `task.context` | `context_switch`, tick ISR | dispatch | critical section (written by the outgoing side before the switch) |
| `ready_queue`, `sleep_queues`, role pointers | foreground, tick ISR | both | critical section |
| `current_ticks`, `overflow_count` (serviced time) | `service_ticks` | `now_ticks`, `service_ticks` | critical section |
| `last_tick_target` | init, `service_ticks` | `service_ticks` | critical section |
| unit 0 timeline state (`last`, revolution, `seeded`, `failed`, refresh eligibility) | SYSTIMER read wrappers, unit loads, tick ISR fold. Only successful extended reads enable refresh. | same | critical section ([shared registers rule 9](esp-shared-registers.md#invariants)) |
| `current_task` | dispatch | anyone | critical section to write; a task reading its own entry needs none |
| `task.priority`, `task.base_priority` | `set_base_priority`, the inheritance recomputation | dispatch, wait queues, inheritance | critical section |
| `task.owned_mutexes`, `MutexState.owner`, `MutexState.next_owned` | `acquire_mutex`, `release_mutex` | inheritance, lock and task teardown paths | critical section |
| `task.wait`, `waiter.node` | `enqueue`, `make_ready`, tick ISR, `detach_task` | same | critical section |
| `Signal.awaiter` | `wait*`, `make_ready` (via `put*`), tick ISR, `detach_task` | same | critical section |
| `Signal.value` | `put*`, `wait*`, `clear` | same | critical section |
| `task.joiner` (incoming claim), `task.claims_held` (outgoing count) | `join`, `free_exited_task` | `join`, `detach_task`, exit, `free_exited_task` | critical section |
| `Mutex.interrupt_owner`, `Semaphore.current_value`, queue `start`/`len` | their methods | same | critical section |
| `task.allocation_alignment` | `prepare_task`, before publication | `free_exited_task` | published by `make_ready` |
| `just_switched_tasks_cooperatively` | dispatch, tick ISR | tick ISR | critical section |
| `initialized` | `init` | `is_initialized` | written once before the tick can be delivered |

### 3. Events × states

| Event | `none` | `ready` | `running` | sleeping | `suspended` | `exited` | `reaped` |
| --- | --- | --- | --- | --- | --- | --- | --- |
| service tick expiry | n/a | n/a | n/a | clear registration and ready when due | n/a | n/a | n/a |
| `make_ready` (any caller) | ready | no-op | no-op | clear registration and ready | clear registration and ready | no-op | no-op |
| `wake_one`/`wake_all`, `Signal.put*` | impossible | impossible | impossible | clear registration and ready | clear registration and ready | impossible | impossible |
| target exit (entry is its joiner) | impossible | leave queued once, keep claim | impossible | clear a registered join wait and ready, keep claim | clear registered join wait and ready, keep claim | impossible | impossible |
| `detach_task` | exited | remove and exit | panic | clear registration, remove, exited | clear registration, exited | no-op | panic |
| `change_priority` | set base and effective | set base, re-bucket if effective priority changes | set base and recompute effective priority | set base, recompute effective priority and propagate a change through the mutex wait chain | same as sleeping | ignore target | panic |

| Inheritance input event | Recompute path |
| --- | --- |
| Task initialized | Effective priority starts at the base with an empty ownership list. |
| Application or reserved radio base changes | `set_base_priority` recomputes the target task. |
| First acquire / final release | `acquire_mutex` recomputes the new owner after linking the mutex, even with waiters left over from release. `release_mutex` unlinks it and recomputes the former owner before waking a waiter. |
| Waiter enqueues | `PriorityWaitQueue.enqueue` registers the wait and recomputes the mutex owner. |
| Waiter leaves by wake, expiry or task detach | `clear_wait` unlinks the waiter and recomputes the owner if the mutex has a task owner. |
| A blocked waiter's effective priority changes | The recomputation reorders the waiter and follows its mutex's current owner. |
| Recursive relock / partial unlock, or ISR-only lock / unlock | No task ownership change. Any wake still uses `clear_wait`. |

Walking the wait chain uses constant stack space. Recomputing each visited task
scans its owned mutexes and reads the head of each priority-sorted wait queue.
Reordering a changed waiter can scan its queue.

Wake and expiry may disinherit a mutex owner when they clear a registration. A drop in the
running task's priority can cause a switch to a task already in the ready queue. A woken sleeper
or timed waiter checks its deadline when dispatched. Queue and Signal wakers can only select a
registered task. Normal `join` suspends, while the exit path also handles a registered sleeper.
Detach rejects a foreign claim, held mutex or outgoing claim before changing state and may
reschedule after unlinking a mutex waiter. A join waiter always has an outgoing claim. As with detach, `change_priority` can dispatch a higher-priority ready task.

### 4. Entry points × target state

| Call | `none` | `ready` / sleeping / `suspended` | `running` (self) | `exited` | `reaped` |
| --- | --- | --- | --- | --- | --- |
| `join(t)` | claim, loop until exited | claim, loop until exited | panic | claim or reuse own claim, return | panic |
| `detach_task(t)` | exited | exited | panic | no-op | panic |
| `free_exited_task(t)` | panic | panic | panic | release incoming claim and reap under the guard, free after leaving | panic |
| `wait_and_free(t)` | join then reap and free | join then reap and free | panic | claim or reuse own claim, then reap and free | panic |
| `yield(.exit)` (spawned task) | n/a | n/a | panic if it owns a mutex or claim, else exit and wake a registered joiner without releasing its claim | n/a | n/a |

All handle operations reject ISR context before changing state and reject a foreign
incoming claim. Detach also rejects a held mutex or outgoing claim. Free and wait-and-free
require interrupts enabled on entry, before joining or reaping. An unclaimed exited task stays
allocated until its handle owner frees it. See Open questions.

Sleep and an operation given a timeout other than `.non_blocking` require task context.
Explicit nonblocking mutex lock, semaphore take, queue put/put-front/get, and Signal wait may
run in ISR context. They attempt progress under the guard and return without registering.
An ISR try-lock reserves an available mutex for the current interrupt, independently of the
interrupted task. The same handler must release it before returning. An ISR cannot enter a
mutex recursively or release a task's mutex. Blocking mutex waits and priority inheritance
continue to use task owners.

`Signal.wait*` panics when a caller would register a second waiter. An expired attempt returns
before looking at the slot. `make_ready` requires a critical section and works in either
context. Guarded synchronization `*_from_isr` methods enter that section themselves and
never switch stacks. When a successful nonblocking ISR operation wakes a higher-priority task,
the operation can request a software interrupt for dispatch after the handler returns.


### 5. Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Delayed tick service | Advance by `floor((counter -% last_tick_target) / alarm_period)` and retain the fractional period. The hardware repeats from the zero-based counter schedule. Clear before reading so a later match stays pending. The modulo delta requires less than one 52-bit counter revolution between samples. | ESP-IDF v6.1.1 [`components/freertos/port_systick.c`](https://github.com/espressif/esp-idf/blob/v6.1.1/components/freertos/port_systick.c), `vSystimerSetup` and `SysTickIsrHandler` | tick catch-up |
| SYSTIMER counter rate | `systimer.ticks_per_us()`; 16 MHz on C3, C6 and H2 | the chips' TRMs, System Timer chapter (section cited in code); ESP-IDF v6.1.1 `esp_hw_support/port/<chip>/systimer.c` | alarm period |
| tick rate | `Options.tick_freq`, 1 Hz to below 100 kHz | `TickFrequency.from_hz` | conversions |
| alarm period | `round(systimer_hz / tick_hz)` SYSTIMER ticks; at most half a SYSTIMER tick of error per RTOS tick | arithmetic | `init` |
| Round down, `from_ms(t)` / `from_us(t)` | `floor(t / T)` ticks. With current tick service, expiry is in (t − 2T, t]. With service behind by `B` of complete periods, the nominal delay can shorten by up to `B`, down to immediate expiry at catch-up. | FreeRTOS `pdMS_TO_TICKS` and serviced `xTickCount` | blob OSI, applications |
| Round up and pad, `from_ms_at_least(t)` / `from_us_at_least(t)` | Zero for `t = 0`, otherwise `ceil(t / T) + 1` ticks. With current tick service, expiry is in [t, t + 2T]. With service behind by `B`, the same backlog can shorten the nominal delay by up to `B`. Recheck a native deadline for a wall-clock minimum. | DRIVER_DESIGN.md §5 and serviced `xTickCount` | settle times, deadlines |
| longest converted wait | `maxInt(u32)` s, ms or µs, below 2^49 ticks at any tick rate; no saturation | arithmetic; Zephyr v4.5.0 `CONFIG_TIMEOUT_64BIT` (default y) and `k_ms_to_ticks_ceil64` | `Duration` |
| longest finite deadline | `maxInt(u64) − 2` serviced ticks | arithmetic | `ResolvedTimeout.after_at` |
| sleep slice | at most `maxInt(u32)` ticks per sleep-queue insertion; finite waits loop on the absolute deadline | FreeRTOS-Kernel V11.3.3 `xTaskCheckForTimeOut` re-arms a wait from its `TimeOut_t` | `ResolvedTimeout.remaining`, `select_next` |
| `timeline_refresh_ticks` | largest power of two whose product with the rounded `alarm_period` is at most `86400 × systimer_hz` counter ticks, far inside the 2^51-count window of shared registers rule 9 | this design | tick ISR |

Here `T` is the nominal tick period. These ranges assume timely
expiry service. Add the alarm period rounding error to the bounds. A late interrupt or a
higher-priority ready task can delay resumption beyond the expiry.

The firmware timing check measures nominal behavior at 1 kHz and 3 kHz with current tick
service. It accepts `sleep(from_ms(1000))` in (1000 ms − 2T − E, 1000 ms + E] and
`sleep(from_ms_at_least(1000))` in [1000 ms − E, 1000 ms + 2T + E], where E allows half
a SYSTIMER counter tick of alarm rounding per scheduler tick. The masked catch-up scenario
checks serviced ticks and deferred dispatch separately.

### 6. Spec rules

Not a standard implementation; the API comments in `rtos.zig` are the contract.

### 7. Placement

| Code | Section | ESP-IDF v6.1.1 counterpart (`components/freertos/linker.lf`) |
| --- | --- | --- |
| Tick interrupt, dispatch, `select_next`, `yield_from_isr`, `idle` | `.ram_vectors`, `.ram_text` | `xTaskIncrementTick`, `vTaskSwitchContext`, `vPortYieldFromISR`, `portasm` |
| `make_ready`, `clear_wait`, `require_unowned_task` and the priority recomputation | `.ram_text` | `xTaskRemoveFromEventList`, `prvResetNextTaskUnblockTime` |
| `ReadyPriorityQueue`, `ReadyTaskConstraint`, `DoublyLinkedList`, `PriorityWaitQueue` | `.ram_text` | `list.c` `vListInsertEnd`, `uxListRemove` |
| `Semaphore`, `Mutex`, `MutexState`, `acquire_mutex`, `release_mutex`, `TypeErasedQueue`, `Queue(T)`, `Signal(T)`: every method, `*_from_isr` and timed forms alike | `.ram_text` | `queue.c` `FromISR` functions and their copy helpers (RAM); `xQueueSemaphoreTake`, `xQueueGenericSend`, `xQueueReceive` (flash) |
| `sleep`, `yield`, `yield_inner`, `get_current_task`, `in_isr`, `is_initialized`, `now_ticks`, `Duration`, `ResolvedTimeout`, the tick ISR's unit 0 timeline fold | `.ram_text` or inlined into the caller | `xTaskGetTickCount`, `xTaskGetTickCountFromISR`, `xTaskGetSchedulerState`, `xPortInIsrContext` |
| Lifecycle: `init`, `init_scheduler`, `spawn`, `join`, `rtos.detach_task`, `RTOS_State.detach_task`, `free_exited_task`, `wait_and_free`, `change_priority`, `set_base_priority`, `log_task_info`, `Context.format`, `task_prepare.prepare_task`; in portable images `reserve_phy_priority` and `require_application_priority` | flash | `xTaskCreate*`, `vTaskDelete`, `vTaskPrioritySet` (flash) |

Lifecycle functions run in task context with the flash cache on. These functions
may call the allocator and other RAM functions. The RAM scheduler paths do not
call them. BLE images use `with_ble` to place the standard allocator separately
for controller allocation callbacks. See [Callbacks in RAM](esp32-h2-ble.md#callbacks-in-ram).

H2 images map the ROM's 64-bit division routines and `memcpy`, `memmove` and `memset`, as C3
and C6 images already do. The addresses come from IDF v6.1.1 `esp32h2.rom.libgcc.ld`,
`esp32h2.rom.libc.ld` and `esp32h2.rom.libc-suboptimal_for_misaligned_mem.ld`. IDF links the
first two by default; it links the third only with `LIBC_OPTIMIZED_MISALIGNED_ACCESS` off and
otherwise uses IRAM copies of `memcpy` and `memmove`. MicroZig takes the ROM copies, as its C6
port already does. `ld/esp32_h2/ble_rom.ld`, which added a subset for BLE images only, goes.
H2 images whose code uses those routines change; C3 and C6 images do not.

The portable 802.15.4 linker script drops its `DoublyLinkedList`, `ReadyPriorityQueue` and
`ReadyTaskConstraint` patterns, which the source now places. It keeps the lines for standard-library helpers that Debug builds emit out of line,
and the core and CPU helpers, which other portable code calls too.

Switches in RAM functions are written so that LLVM emits no jump table (ranges and `if`
chains over the few states), aggregate constants become scalars, and `@panic` becomes a
call to a `fail` function. Internally, the wait loops pass a scalar remaining
duration with dedicated values for expiry and no deadline. The public
`ResolvedTimeout.tick` converts it to the optional-duration error union inline.
The placement check proves each image it reads.

## Prior art

- FreeRTOS-Kernel V11.3.3 `tasks.c`, which ESP-IDF v6.1.1 `components/freertos` builds on:
  `xTaskIncrementTick` and `xTaskRemoveFromEventList` unlink the event-list item of the task they
  wake (invariant 3). `vTaskDelete` removes task list entries and drops an already granted wake.
  `vTaskPrioritySet`, `xTaskPriorityInherit`, `xTaskPriorityDisinherit` and
  `vTaskPriorityDisinheritAfterTimeout` with `uxBasePriority`/`uxMutexesHeld` (invariant 8,
  with exact recomputation across held mutexes in MicroZig); queues wake one waiter per
  item (invariant 5). Differs: no idle-task reaper; a task is freed by its joiner or by the driver
  that detached it, and the claim makes that ownership checkable.
- ESP-IDF v6.1.1 RISC-V `vPortYield` pends a software interrupt and waits for it only outside
  a critical section. [FreeRTOS RISC-V port](https://github.com/espressif/esp-idf/blob/v6.1.1/components/freertos/FreeRTOS-Kernel/portable/riscv/port.c)
- Long waits (invariant 10): FreeRTOS-Kernel V11.3.3 `pdMS_TO_TICKS` (`include/projdefs.h`)
  computes in 64 bits and casts to `TickType_t`, so on a 32-bit tick type a long request wraps
  silently, and `portMAX_DELAY` means forever. ESP-IDF v6.1.1 ships FreeRTOS V10.5.1
  (`components/freertos/FreeRTOS-Kernel/include/freertos/task.h`), whose `pdMS_TO_TICKS`
  multiplies in `TickType_t`, so with its 32-bit tick a long request already overflows in the
  multiply. Zephyr v4.5.0 stores timeouts in 64 bits by default (`CONFIG_TIMEOUT_64BIT`,
  `kernel/Kconfig`) with `k_ms_to_ticks_ceil64` conversions. MicroZig follows Zephyr for the
  duration type and keeps FreeRTOS's 32-bit sleep queues, re-arming slices from one absolute
  deadline as `xTaskCheckForTimeOut` re-arms a wait from its `TimeOut_t`.
- POSIX `pthread_join`: joining twice is undefined there; here a second joiner panics.
- In this tree: `osi.zig`/`blob_osi.zig` map by-handle task deletion onto `detach_task` and
  `free_exited_task`. The Wi-Fi PP worker normally exits on its own after acknowledging the
  shutdown post. The blob's allocation-failure and rejected-post paths request by-handle deletion.
  The Wi-Fi owner retains the PP handle until it joins and reaps the worker. BLE self-deletion
  exits on the current stack and publishes the task to the callout worker for reclamation. BLE
  by-handle deletion uses the same removal entry. The radio timer exits
  between scans after leaving the timer critical section. The H2 PHY tracker releases its mutex on the
  stop return, and its caller drops the same mutex before waking and reaping the tracker.
  `coex.zig` and `wifi.zig` host tests that
  build a registration by hand use a `PriorityWaitQueue` test helper instead; the coex case that
  builds a ready task still linked on a wait list (now an impossible state) is rebuilt as a
  suspended waiter.

## Shared patterns

- [interrupts.md](interrupts.md): critical sections nest (`enter_critical_section` restores the
  saved MIE), and `rtos.in_isr()` reads `mscratch`.
- [esp-radio.md](esp-radio.md): the blob OSI maps FreeRTOS semaphores, queues and task deletion onto
  these primitives.

## Evidence

- Invariants 1–8: host tests in `rtos.zig` drive `TestScheduler` through each cell of tables 3 and
  4, with a tick injected at each interleaving point: two gives against a timed-out first waiter,
  Signal and queue sends from foreground or ISR after expiry and before resume, exit while the
  joiner is ready, a second joiner, detach of an unowned waiter, and rejection of teardown while
  a mutex or claim is held. Tests also cover batched queue wake, mixed-size putter handoff,
  deletion after an unconsumed wake, cooperative deadline retry, tick dispatch after disinheritance,
  deferred dispatch on outer critical-section exit, tick-only equal-priority rotation, ISR rescheduling, and ISR entry
  rejection even with interrupts enabled. The C6 coex, BLE NPL and Wi-Fi OSI callback tests
  exercise immediate progress and unavailable objects in ISR context.
- Invariant 7: `examples/espressif/esp/src/rtos.zig` joins and frees its producer on every chip,
  radio configurations included.
- Invariant 8: the exact inheritance host cases cover both unlock orders, waiter timeout and
  detach, priority changes across a wait chain and wait cycle, acquisition with waiters still
  queued, and regular and recursive mutexes held by the same task.
- Invariant 9: the host test of the generated portable scheduler checks that a PHY task
  retains its reserved priority after releasing a mutex it was waiting on.
- Invariant 11: `zig build test-ram-placement -Doptimize=ReleaseSmall` in
  `examples/espressif/esp` reads `selftest_rtos` on C3, C6 and H2, a portable 802.15.4 image
  and the checked BLE images. In each image it walks every scheduler function in table 7
  except the lifecycle functions, and fails on a reference into flash other than a call to a
  `fail` function, or on a non-lifecycle scheduler function linked outside RAM text.
  Every selected firmware image must provide scheduler roots. The walk follows
  linked RAM symbols regardless of spelling. The interrupt stack's end address
  is allowed at the trap vector's stack setup site. The ReleaseSmall build of the examples runs it too. Functions an image does not instantiate are not checked
  there, so a link-only image that references every public scheduler method on each chip is
  among those read. Each link-only image must retain its named entry points.
- Invariant 10: host tests inject several elapsed periods, a duplicate counter sample, and counter
  and sleep-list rollover. A pending gap before semaphore registration checks that the deadline
  uses serviced time. Conversion tests cover 400 Hz, 1 kHz, 2 kHz and 3 kHz, including
  `maxInt(u32)` s, ms and µs without saturation, `hal.time.sleep_ms` and the blob OSI
  `sleep` beyond the old `u32` products, and `task_ms_to_tick` at its `i32` cap. Durations of
  exactly 2^32 and 2^32 + 1 ticks passed to `PriorityWaitQueue.wait` and `yield(.sleep)` take
  one slice and neither assert nor wait forever. Long-wait tests start the serviced count just
  below a `u32` boundary and check that `sleep`, a semaphore take and a `Signal` wait longer
  than one slice re-arm after each slice and return no earlier than their deadline, and that a
  wake inside a later slice still ends the wait. A timeline-refresh test checks the tick
  services one snapshot per `timeline_refresh_ticks` crossing, none before `hal.time`'s first
  sample, none while the synthetic fallback is active, and that a skipped failed snapshot does not disable the refresh: no retry before the
  next crossing, and a snapshot again at that crossing.
  The RAM placement check covers the fold through the existing tick-path symbols.
- Hardware: `selftest_rtos` and `selftest_rtos_3khz` exercise timeout and ISR wake, batched queue
  progress, claim lifetime, detaching unowned registered waiters, spurious sleep wakes, and
  mutex inheritance, deferred wake and tick catch-up on interrupt restore. On the first failure the image reports it and parks with
  that scenario's stack and arena intact.

## Open questions

- A task that exits with no joiner and no retained handle stays allocated; FreeRTOS frees it from
  the idle task. Whether MicroZig should record the allocator at spawn and reap such tasks.

## ESP32-S31 core and FP ownership

The S31 scheduler belongs exclusively to core 0. A runtime RTOS call on
core 1, including an initialized/status query, is a programming error:
it clears local MIE, publishes the terminal secondary fault with reason
`rtos_wrong_core`, and parks before accessing scheduler state. Core 0 can
read and report that fault; API signatures do not change. Compile-time
value construction does not access the scheduler.

The secondary vector table rejects the primary RTOS handler, including casts
between C and naked handler pointer types. Wrappers cannot be identified by
pointer equality, so the S31 naked dispatch entry also checks the hart before
loading or writing the primary interrupt stack or saving an FP task context.
It temporarily saves one integer register on the caller core's current private
stack, restores that register and SP, and leaves `mscratch` unchanged. A rejected
secondary tails directly to the terminal `rtos_wrong_core` fault. C dispatch,
cooperative switching, task allocation and task-entry callbacks have explicit
guards before scheduler access; assertions are not ownership checks.

S31 contexts eagerly preserve all 32 single-precision registers and `fcsr`
on voluntary and interrupt-driven switches. The private 156-byte
`S31_Context`, selected by `SwitchContext` for tasks and internal switch
paths, includes
saved `mstatus`, `mcause` and `mtval`; interrupt-stack allocation rounds to
160 bytes to retain 16-byte alignment. Other chips retain the original
three-word public `Context` type and its original linker-visible methods.
The integer assembly templates remain byte-for-byte unchanged; S31 alone
injects FP save/restore instructions at compile time. Even blank-line
changes to legacy assembly strings can reorder generated constant data,
so this preserves firmware byte identity on the other chips.
FP accesses temporarily enable FS, and restoration
writes the saved status last, preserving FS Off as well as Initial, Clean
and Dirty. New contexts have zero FP state and FS Initial, MPP Machine.
When forced dispatch selects a voluntarily saved context, its saved MPP
describes the last trap rather than the task's current Machine privilege.
That return path temporarily sets MPP to Machine and clears MPIE before
`mret`, keeping MIE clear until the resumed voluntary critical section
leaves. It preserves the stored context. An interrupted context instead
uses its original trap status and MPP, with CLIC MPIL normalized to zero.
The integer forced-switch frame retains `mepc`; the scheduler runs with
interrupts masked throughout save, selection and restoration. This is an
eager policy, independent of the unsupported FLW/FSW first-use trap
(ESP-IDF v6.1.1 `soc/esp32s31/include/soc/soc_caps.h:194`).

S31 uses FROM_CPU_2 as the default RTOS dispatch source, including images
that leave core 1 held. S31 previously had no supported RTOS configuration.
Keeping this default independent of multicore options avoids an options
type-initialization dependency cycle; other chips retain FROM_CPU_0.

### S31 task return level

Every frame the S31 scheduler returns through uses `mcause.Interrupt=1`
and `mcause.MPIL=0`. This applies to initial main entry, newly constructed
tasks, cooperative switches and both forced-dispatch exits, including an
interrupted continuation. Tasks therefore run at CLIC thread level zero;
level-one doorbells remain serviceable. Return normalization preserves the
stored context and the existing MPP, MPIE and critical-section contracts.
Voluntary returns synthesize Machine MPP and clear MPIE until the resumed
guard leaves; interrupted returns restore their trap status.

On the S31 HP core, `mret` restores `mintstatus.MIL` from `mcause.MPIL`
only when `mcause.Interrupt=1`. With `Interrupt=0`, MIL stays at its prior
level. This is a board-established hardware fact: `mret_level_probe` in
`selftest_s31` raises MIL to `0x3f`, then compares otherwise identical
returns with MPIL zero. The exception-form return retains `0x3f`; the
interrupt-form return restores zero. The probe restores thread level and
saved trap CSRs before scheduler startup. Its starting levels,
interrupt-form result and cleanup level are checked, while both returned
levels are reported.

The HP CLIC chapter is unpublished in the supplied TRM. ESP-IDF v6.1.1
`components/riscv/include/esp_private/vectors_const.h:21` defines MPIL;
`components/riscv/vectors.S:547-555` describes restoration but does not
specify this Interrupt-bit condition. The board probe supplies that evidence.
Host assembly tests cover frame construction and return normalization;
`rtos_peer_traffic` checks thread level at every send on the board.
