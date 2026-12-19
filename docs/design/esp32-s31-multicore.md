# ESP32-S31 core 1 and FP task contexts

Covers: port/espressif/esp/src/cpus/, port/espressif/esp/src/hal/rtos.zig, port/espressif/esp/src/hal/system/esp32_s31.zig, examples/espressif/esp/src/selftest_s31.zig

Status: core-1 launch, per-core CLIC, doorbells and core-0 FP tasks pass
on the Waveshare ESP32-S31-Zero, including startup and RTOS-fault scenarios.

## Purpose

Phase 3 adds an explicitly launched bare-metal core 1, local interrupt control on
both cores, cross-core doorbells, and an FP-safe **core-0-only** RTOS. These are
one first implementation step: no task migration, second scheduler, remote RTOS
object operations, or SMP locks in this step. A later SMP step needs its own
reviewed scheduler ownership, allocator, ISR-routing and cache-off rendezvous
contract. Running two copies of today's scheduler is not an intermediate step.

The reference baseline is the supplied ESP-IDF v6.1.1 release. All IDF citations
below are `components/` paths at that tag; the source is available in the local
read-only checkout. The TRM Pre-release v0.2 HP CPU and system-register chapters
are unpublished (see [bring-up sources](esp32-s31.md)); IDF file:line citations
therefore supply the register contracts here. Numbers described as software
policy are not hardware timing guarantees.

## Code map

- `cpus/esp_riscv.zig:_start`, `init_interrupts` and vector generation: factor a
  secondary entry without repeating BSS/data initialization or global HAL init.
- `cpus/esp_riscv/clic.zig:init_clic`, `interrupt`: retain the
  [CLIC contract](esp-clic.md); make all ordinary operations local-core operations.
- `hal/system/esp32_s31.zig` and `multicore_s31.zig`: `multicore.launch_core1`, `core_id`, and doorbell
  endpoint API. These are S31 HAL facilities, not portable driver interfaces.
- `hal/rtos.zig:Context`, dispatch handler, `yield_inner`, task preparation:
  extend every context construction/save/restore path together.
- `selftest_s31.zig`: the board checks below; no wiring is needed.

## Invariants

1. Core 0 alone initializes shared clocks, PSRAM, cache/MMU, APM, data and BSS.
   Core 1 installs its own CSRs and protection before application code. Core 1
   never changes the shared protection or clock policy.
2. Launch is one-shot until system reset. The descriptor is copied into HAL-owned internal SRAM before publication. Both
   core-1 stacks are caller-owned, stationary internal SRAM with static lifetime. No PSRAM
   stacks, dynamic stack reuse, remote reset, shutdown, or relaunch API.
3. A local critical section protects only local interrupt interleavings. Shared
   publication uses aligned native-word atomics in internal SRAM. Application
   data needs its own ownership protocol; a doorbell is not a mutex or a queue.
   Existing `microzig.interrupt.Mutex` does not become a cross-core mutex.
4. RTOS entry points and objects belong to core 0. Core 1 may not call even
   `*_from_isr` operations. A core-0 doorbell handler may translate an application
   message into a core-0 RTOS operation. Public RTOS entry rejects core 1 before
   touching scheduler state. A call from core 1 is a programming error: it
   publishes the first terminal secondary fault with an RTOS-misuse reason
   readable by core 0, disables local interrupts and parks before accessing
   scheduler state, without changing API signatures. This includes status
   queries and object methods. Core 1 logging uses an explicit message to core 0.
   Known primary RTOS, USB logger and reset entries are rejected in the secondary
   table, including C/naked pointer casts. Runtime guards still cover wrappers:
   naked dispatch checks the hart before selecting the primary stack or saving
   its context; C dispatch, allocation and task-entry callbacks check explicitly
   before shared state. Primary reset checks precede primary SP selection and
   BSS initialization. USB handler/logger/device boundaries similarly fault with
   `primary_handler_wrong_core` before hooks, singleton state or MMIO. Core-1
   rejection may use its current private stack, never the primary IRQ stack.
   The global `hal.init`/`init_sequence` path and direct S31 `system.init` or
   `system.early_init` calls check ownership before watchdog, clock, reset,
   timer or scheduler initialization. Disabling the RTOS does not bypass this
   global-startup ownership check when multicore is enabled.
5. No flash erase, cache disable, PSRAM remapping, CPU-clock changes or shared
   peripheral reinitialization is allowed after launch in step 1. An application
   needing these keeps core 1 held. A future rendezvous is separate work.

## Design tables

### Startup register sequence

| Order / core | Action and contract | Reference (IDF v6.1.1) |
| --- | --- | --- |
| 1 / 0 | Finish phase-2 protection and shared initialization. Validate descriptor, disjoint stacks and entry; release-store `launch_state = starting` to publish the descriptor, then execute `fence iorw, iorw` before hardware release. Keep its phase-1 hold until launch. | Hold: `esp_system/port/cpu_start.c:741-744`; memory layout: [phase 2](esp32-s31.md#phases-2-and-later) |
| 2 / 0 | Unstall core 1 using PMU `hpcore1_sw_stall_code = 0xFF`, with a bounded stalled-status check. Enable `CORE1_CPU_CLK_EN`, then `CORE1_CLIC_CLK_EN`, then clear `CORE1_GLOBAL_RST_EN`. Preserve unrelated fields under the shared-register guard. | `esp_hw_support/cpu.c:38-43`; `hal/esp32s31/include/hal/cpu_utility_ll.h:41-49,70-83` |
| 3 / 0 | Call ROM `ets_set_appcpu_boot_addr` with the internal-RAM secondary trampoline. Follow IDF's release-before-ROM-publication order, not an invented boot-register write. The interrupt-matrix clock/reset helper is empty on S31. | `esp_system/port/cpu_start.c:328-337`; `esp_rom/esp32s31/ld/esp32s31.rom.ld:57`; `hal/esp32s31/include/hal/cpu_utility_ll.h:90-92` |
| 4 / 1 | Trampoline first clears MIE and establishes non-relaxed `gp`; acquire-load `launch_state` before reading the descriptor to establish its 16-byte-aligned SP and private interrupt stack / `mscratch`. If already failed, park without using descriptor contents. Do not use the reset stack or ordinary Zig code before SP/gp. Set FS Initial, initialize FP registers and `fcsr`, then restore FS Initial. | Secondary gp: `esp_system/port/cpu_start.c:225-237`; FP enable/save: `freertos/FreeRTOS-Kernel/portable/riscv/portasm.S:437-478,532-540` |
| 5 / 1 | Install exception `mtvec` mode 3 and `mtvt`, branch prediction and WFE policy as core 0 does; clear the ROM boot address. Use a separate core-1 vector table and trap stack. The implementation clears the ROM address after local protection and CLIC initialization, still before ready. | `esp_system/port/cpu_start.c:244-257`; alignment/mode: `riscv/vectors_clic.S:45-67` |
| 6 / 1 | From HP TCM with MIE clear, install and read back the same application PMA/PMP permissions as phase 2, using this core's actual lock snapshot. Do not assume core 0 CSR writes propagated. Accept only the phase-2 documented inherited lock pattern or unlocked entries; any other lock or mismatch faults before ready. Do not rerun global APM/cache setup. | `esp_system/port/cpu_start.c:259` (`bootloader_init_mem`); `esp_hw_support/cpu_region_protect/cpu_region_protect.c:127-222,278-328`; detailed layout and readback: [phase-2 protection](esp32-s31.md) |
| 7 / 1 | Park every core-1 matrix source, initialize local CLIC with MIE clear, install the reserved doorbell route, clear stale FROM_CPU_1, enable that line and read back routing, enable, trigger and priority. A mismatch publishes `route_failed` and parks core 1. Core-0 route failure latches failed before hardware release. Release-store `secondary_ready = 1` only after readbacks and trap state are complete. This is an acknowledgement, not permission to run: acquire-wait for core-0 acceptance as specified below, then enable MIE before calling the user entry. | Matrix clear: `esp_system/port/cpu_start.c:180-193,285-286`; route: `hal/include/hal/interrupt_clic_ll.h:35-48`; clear: `hal/esp32s31/include/hal/crosscore_int_ll.h:18-24` |

`launch_core1` takes a by-value `Descriptor`: entry (`noreturn`), opaque argument, foreground stack,
interrupt stack and startup timeout. It is core-0 foreground-only with interrupts
serviceable; reject ISR/masked calls, invalid ranges/alignment, already launched,
or an uninitialized time source before releasing hardware. A normal image that
never calls it keeps phase-1 behavior. A timeout enters a permanent failed state:
no descriptor or stack reclamation, even if the secondary publishes late. Report
failure on core 0; recovery is system reset, not an unsafe forced stop. Secondary
faults publish a small SRAM fault record and park without calling shared logging.

Implementation validation deliberately restricts stacks to statically allocated
application RAM between `_iram_text_end` and `microzig_heap_start`. It excludes
resident code, the heap/boot stack, core-0 trap stack, HAL publication metadata,
and overlapping secondary stacks. The entry must lie in the resident executable
RAM section (`.ram_text`). Reclaimed ROM RAM and heap-backed stacks are rejected:
these bounds make the one-shot lifetime and core-0 stack separation checkable
before hardware release. The input descriptor itself may be temporary because
the HAL copies it; its pointed-to stacks and argument retain their static
lifetime obligations. These are conservative software restrictions, not new
hardware memory regions.

Core-0 time initialization is checked before any clock read. Core 0 uses its
monotonic SYSTIMER deadline for startup. Core 1 uses a private `mcycle` budget
converted from that timeout and the CPU-frequency readback published at launch;
its budget starts on secondary C entry. This avoids borrowing core-0-owned timer
extension state and still bounds abandonment if core 0 stops. CPU-clock changes
remain forbidden after launch. Ready/fault/deadline arbitration is under a local
core-0 critical section; release/acquire publication still carries all peer
visibility.

### Launch acceptance and cross-core publication

`launch_state` is the sole authoritative aligned atomic u32 phase, initialized
held before core 1 can execute. Core 0 is its only writer: held → starting →
ready or failed, and ready → failed on observing a secondary fault. Every store
is release, every API read on either core is acquire. Core-0 local masking
serializes its foreground/ISR transitions, but never substitutes for publication
to core 1. Failed is terminal; there is no separately published failure boolean.

Validation uses local temporaries with interrupts serviceable. Before changing
any launch metadata, core 0 masks local interrupts, rechecks held, copies the
descriptor and stack bounds, verifies its route, and publishes starting in one
critical section. Thus a foreground caller preempted during validation cannot
overwrite another caller's accepted launch. Hardware release and all startup
waits remain outside this reservation section.

Core 1 executes `fence iorw, iorw` after local MMIO setup/readback, then
release-stores a separate one-shot `secondary_ready` acknowledgement.
Core 0 acquire-loads it and the separate `secondary_fault` flag while deciding
launch: fault wins, otherwise a final ready sample wins over timeout, otherwise
an expired deadline stores failed. Core 0 never accepts an acknowledgement after
storing failed. It release-stores ready only after its own destination route and
mailbox are initialized as well. Thus ready publishes both endpoints transitively.
Core 1 acquire-waits for accepted ready before invoking user code. Failed, a
secondary fault, or exhaustion of the caller's startup budget parks it; local
abandonment publishes a fault, never writes launch_state. A late acknowledgement
cannot authorize user entry or sending after timeout. There is no unbounded
acceptance wait, including if core 0 stops making progress.

Both `notify_peer` and receive dispatch acquire-load launch_state and
secondary_fault. They accept work only for ready with no observed fault; startup
acknowledgement alone never qualifies. Fault publication is immediately visible
through this separate atomic predicate even before core 0 stores failed. A send
already admitted when failure races may complete; it has no delivery guarantee
on failure. No memory is reclaimed, no retry starts, and a failed receiver clears
its latch without invoking application callbacks. These predicates are admission
snapshots, not a promise to stop the peer synchronously.

Memory-order basis: [RISC-V RVWMO v2.0, Memory Model Primitives and Preserved
Program Order](https://docs.riscv.org/reference/isa/v20260120/unpriv/rvwmo.html),
[“A” v2.1, Specifying Ordering of Atomic Instructions and AMOs](https://docs.riscv.org/reference/isa/v20260120/unpriv/a-st-ext.html),
and [RV32I v2.1, Memory Ordering Instructions](https://docs.riscv.org/reference/isa/v20260120/unpriv/rv32.html).
Aligned word atomics provide indivisible state; acquire/release orders memory
publication, while the explicit I/O fence orders memory against MMIO. The A
extension's aq/rl bits alone do not order both address domains. Use compiler
atomic operations and compiler memory clobbers for fences, not plain or volatile
RAM loads. S31's A capability is recorded in the [target features](esp32-s31.md)
(DS §4.1.1.1). All synchronization words use the same internal-SRAM mapping with
phase-2 atomic-capable PMA attributes; no PSRAM or cached/bypass alias mixing.

### Per-core interrupt contract and consumer trace

The CLIC base is a **current-core view**: the other-core threshold is at +0x10000,
not an absolute core-1 base (`soc/esp32s31/include/soc/interrupt_reg.h:15-23`;
`clic_reg.h:13-18`). Therefore do not calculate `base + core_id * 0x10000` for
local operations. Step 1 needs no remote CLIC writes. Each core initializes its
own `MNLBITS`, line bytes and local threshold; independent matrix routing selects
`DR_REG_INTERRUPT_CORE0_BASE` or `CORE1_BASE`
(`hal/include/hal/interrupt_clic_ll.h:35-48`).

| Consumer / API | Step-1 meaning |
| --- | --- |
| Existing core-0 `microzig.interrupt` callers | Same signatures and core-0 behavior; enable/disable, priority, type, pending, map and readback act on caller core |
| Core-1 application | Same local API, separate compile-time handler table; HAL option `core1_interrupts` defaults to unhandled entries; ordinary table stays core 0 |
| CPU vector generator / slot injection | Build both tables explicitly; USJ, RTOS and existing automatic slots injected only into core 0; check reserved conflicts per table |
| Matrix map/readback | Select bank by `core_id`; never change another core's routing implicitly |
| CLIC initialization | Each core initializes its local view, disables lines, sets MNLBITS=3 and verifies it; same line encoding, parked line 22, levels 1–7, level-only trigger and nesting as `esp-clic.md` |
| Threshold / `dispatch_masked` / critical section | Read/write local CSRs only; core-0 semantics unchanged |
| Shared peripheral ISR | One owner core; source remains parked on other core; no generic route-transfer API |
| RTOS / logger / SYSTIMER | Core 0 owner; core 1 cannot borrow their injected vector slots or reconfigure their hardware |

Every external CLIC line 16–47 has local control state; MicroZig uses 17–47
except parked 22. Internal lines 0–15 remain reserved, including CLINT/software
lines; this step does not expose them (`clic_reg.h:13-15,54-69`;
`hal/include/hal/interrupt_clic_ll.h:22-25`). The same interrupt number may name
different handlers on the two cores. Sharing an immutable exception entry is
allowed, but its stack, trap frame, CSRs and fault record are per core.

### Doorbell sequence

Reserve FROM_CPU_0 for delivery to core 0, FROM_CPU_1 for delivery to core 1,
following IDF `esp_system/crosscore_int.c:98-107`; map each only in its destination
matrix. Allocate a distinct line from RTOS dispatch and USJ; reject configuration
collisions at both the source and line level. S31 RTOS dispatch defaults to
FROM_CPU_2 even when multicore is disabled; the existing USJ logger default is
FROM_CPU_3. S31 previously rejected RTOS enablement, so this gives its newly
supported scheduler one stable default without an option-dependent type cycle.
Other chips retain FROM_CPU_0 for RTOS dispatch. Explicit conflicting options
are compile errors when multicore is enabled. No live source is rerouted at
launch. These four sources are exposed by
`hal/system/esp32_s31.zig:CPU_Interrupt`. No source is an SMP reschedule channel.
Set writes assert the source and zero writes clear it
(`hal/esp32s31/include/hal/crosscore_int_ll.h:18-39`), not W1C.

`notify_peer(reason_bits)` accepts only the configured application reason
mask, and only under the accepted-ready/no-fault admission predicate above; repeated bits coalesce. Each destination owns a
pending atomic word. Sender release-ORs bits, executes `fence iorw, iorw` before
the MMIO set, and returns without waiting. Receiver clears the source first,
executes the fence, acquire-exchanges pending with zero, and handles that snapshot.
A concurrent send either enters the snapshot or leaves a new asserted doorbell;
a late set may cause an empty, harmless interrupt. Never clear after taking the
snapshot: that could erase a concurrent wake. IDF similarly clears before taking
reasons, but guards reasons with a spinlock (`esp_system/crosscore_int.c:49-55,112-120`).
This design uses native-word atomics to avoid ISR lock waits. Check emitted AMOs
and fences in implementation review; volatile MMIO alone does not publish data.

Opt in with `hal.multicore.enable`; the default remains false. The options
contain an application `reason_mask` and an optional `on_doorbell(u32)` callback.
Both cores reserve slot 30 (CLIC line 46). The callback executes on the receiving
core and must remain bounded; it may be omitted when polling `receive()` with
local interrupts masked. Zero or out-of-mask reasons are rejected.

An ISR consumes one bounded snapshot and returns; remaining sends retrigger. A
reason denotes “work may exist”, not an event count. Counted data uses an
application-owned bounded queue whose producer publishes before notify and whose
consumer drains all committed entries. Queue capacity/backpressure is outside
this doorbell API. No blocking launch, send-wait or callback into core-1 RTOS.

### Phases

| Phase | Hardware / software | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| held | Phase-1 core-1 hold | reset | validated launch | core 0 |
| starting | ROM/trampoline, MIE clear until acceptance | launch | core-0 acceptance or deadline/fault | core 1 acknowledges; core 0 publishes authoritative result |
| ready | Independent execution, doorbell enabled | core-0 release publication after acquired acknowledgement | secondary fault publication closes admission; core 0 records failed | core 0 owns phase; core 1 owns fault flag |
| failed | No further launch/send accepted; stacks retained | deadline or secondary fault | system reset | core 0 |

### Ownership

| State | Writer | Reader | Cross-core publication / local exclusion |
| --- | --- | --- | --- |
| `launch_state` (includes terminal failure) | core 0 only | both cores, every API admission | release stores; acquire loads; core-0 mask only serializes its own writers, insufficient for peer visibility |
| descriptor, stack bounds, entry/argument, startup budget, initialized shared data and protection policy | core 0 before starting | core 1 | immutable after release starting; secondary acquire starting (or accepted ready) before access; I/O fence before hardware release; mask alone insufficient |
| `secondary_ready` | core 1 once | core 0 | I/O fence after setup/readback, then release-store 1; acquire-load; starts zero; acknowledgement only, never authoritative acceptance |
| secondary fault record / `secondary_fault` | core-1 fault path | both cores | first fault writes payload then release-stores flag; acquire-load flag before payload or admission; no overwrites; core-1 MIE clear prevents local nested writers, atomics publish to core 0 |
| core-0 startup result / deadline bookkeeping | core 0 | core 0 only | local mask sufficient; every peer-visible outcome goes through launch_state, never this private bookkeeping |
| core-1 foreground/interrupt stacks, trap frames, CSRs | core 1 after publication | core 1 only while live | local mask sufficient; core 0 must not inspect live stack contents; diagnostics copied into published fault record |
| local CLIC and matrix bank | owning core only | owner/hardware only | local exclusion and MMIO rules; no remote reads/writes in this step; diagnostics use mailbox snapshots |
| both vector tables, exception entry, handler options and source/line allocation | linker, or core 0 before starting if RAM initialized | both cores | immutable; RAM initialization published by release starting / acquire on secondary; no runtime table replacement; no lock for immutable reads |
| core-0 destination route and mailbox initialization | core 0 before accepted ready | core-1 sender after acceptance | release ready / acquire ready plus I/O fence after route setup before publication; no source cleared again by startup after ready |
| `pending_reasons[2]` | sender OR, destination ISR exchange | destination ISR | zero before starting; native-word atomic release fetch-OR / acquire exchange-zero; fence between OR and MMIO set, and between MMIO clear and exchange; local masking alone insufficient |
| FROM_CPU_n latch | sender asserts, destination ISR clears | destination/hardware | volatile Mmio set/zero with `fence iorw, iorw` as above; clear-before-exchange; no atomic RAM operation on device register |
| application queue payload / indices (when used) | one producer and one consumer per direction | peer | payload written before release-store producer index, acquire-load before consume; release consumer index / acquire before slot reuse; bounded queue and no concurrent payload mutation; notification does not replace this ownership |
| scheduler lists, tasks, RTOS objects and task FP frames | core 0 only | core 0 only | core-ID rejection precedes all accesses on core 1, including initialized/status queries; existing core-0 masks sufficient, no shared RTOS pointers or remote reads |
| selftest snapshots, acknowledgements and counters | owning core, then peer consumes | both cores | publish immutable snapshot through queue protocol above; live counters atomic release-store/acquire-load, no unsynchronized polling of payload or stack canaries |

### Events × phases

| Event | held | starting | ready | failed | Clear / reconcile |
| --- | --- | --- | --- | --- | --- |
| secondary ready | impossible | core 0 acquires ack and fault; accepts under arbitration above | ack remains set; no second publication | ignore late ack; secondary acquires failed and parks | one-shot ack never changes phase itself |
| startup deadline | none | latch failure | none | unchanged | no retry |
| FROM_CPU | stale, masked | clear before enable; no sends accepted | snapshot reasons if admission passes | clear without callbacks; no new sends | receiver clears before exchange |
| send while receiver masked / clearing | rejected | rejected | retained in atomic word; interrupt deferred or reasserted | rejected | no late clear after snapshot |
| secondary fault | impossible | record then park | record then park | preserve first failure | no stack reuse |
| tick / dispatch | core-0 policy | core-0 policy | core 0 only | core-0 diagnostics | existing RTOS source clear |

### Entry points × phases

| Entry | held | starting | ready | failed |
| --- | --- | --- | --- | --- |
| launch_core1 | run if valid core-0 foreground | Busy | AlreadyLaunched | Failed |
| notify_peer | NotReady | NotReady | run, foreground or ISR | Failed |
| local interrupt API | core 0 only | startup owns core-1 setup | run locally | core-0 diagnostics only |
| RTOS API | core 0 only | core 0 only | core 0 only | core 0 only |

### RTOS FP context and switching

Use eager save of **all 32 single-precision registers plus `fcsr`** on every
S31 task switch, including voluntary yield and forced dispatch. Public
`Context` keeps exactly its legacy three fields (`pc`, `sp`, frame pointer).
Private `S31_Context` adds 144 bytes: 132 bytes for FP state (32 registers and
`fcsr`) and 12 bytes for `mstatus`, `mcause` and `mtval`. With the 12-byte legacy
prefix, `S31_Context` and `rtos_fp_s31.Frame` are 156 bytes. Internal
`SwitchContext` selects `S31_Context` on S31 and legacy `Context` elsewhere;
`Task.context` and the switching paths use this internal type. The implementation keeps this frame in the task object rather than
extending the existing 128-byte integer task-stack spill. Forced dispatch rounds
the temporary IRQ-stack allocation up to 160 bytes for 16-byte alignment before
copying it to the outgoing task context. Therefore
the minimum task-stack requirement is unchanged; initial-frame construction
zeros each task object's FP words and `fcsr`. This layout keeps both switch
paths aligned without charging each task stack for a second FP frame. Do not reuse the C
interrupt stub's caller-saved-only frame for a task context. IDF's full register
set is `freertos/FreeRTOS-Kernel/portable/riscv/portasm.S:444-515`.

With MIE clear, capture outgoing integer/trap state and original `mstatus`
(including FS); temporarily enable FS for FP accesses, store the full FP state,
then select the next task. Restore its FP state with FS enabled, then its saved
`mepc`, `mcause`, `mtval`, and `mstatus` last before `mret`, with Interrupt set and MPIL cleared. Preserve trap
MPP; the naked handler must capture its identity before enabling nesting
(`riscv/vectors.S:546-555`; [naked contract](esp-clic.md)). Do not blindly restore
a legacy interrupt cause encoding into the CLIC handler.

A voluntarily saved context was captured outside a trap: its saved MPP
can be User after an earlier `mret`, although the task runs in Machine
mode (S31 DS v0.6 §4.1.1.1 lists User, Supervisor and Machine support).
Forced dispatch returning to that context synthesizes MPP Machine and
MPIE clear before `mret`; its stored status remains unchanged. Returning
to an interrupted context restores that context's original trap MPP and
normalized CLIC return fields instead. This distinction prevents a mixed switch from entering
User mode and keeps interrupts masked until the voluntary guard leaves.

New contexts have zero FP registers and `fcsr`, FS Initial. Normal tasks keep FS
enabled; Off is not a supported application FP ownership mode. If an outgoing
context has FS Off, save with a temporary enabled value and restore Off when it
resumes; it must not execute FP until explicitly enabled. This avoids executing
FP saves while disabled, and preserves even a nonstandard caller's FS bits.
No dirty-bit optimization and no first-use illegal-instruction lazy owner trap:
S31 `SOC_CPU_HAS_FPU_EXT_ILL_BUG` says EXT_ILL does not support FLW/FSW
(`soc/esp32s31/include/soc/soc_caps.h:194`). IDF's lazy coprocessor machinery
(`portasm.S:519-543,550-568,650-652`) is prior art for register layout, not the
ownership policy to copy.

Scheduler C code must not use FP or clobber an unsaved outgoing frame. Keep the
save/restore assembly indivisible with respect to interrupts. A nested C ISR
continues using the existing CLIC FP rule; test an FP ISR interrupting an FP task
as well as preemption between tasks. All existing RTOS ownership, timeout,
priority-inheritance and deferred-dispatch invariants in [esp-rtos.md](esp-rtos.md)
remain in force.

### Timing budget

| Quantity | Budget / policy | Source / verification |
| --- | --- | --- |
| Launch deadline | Caller-supplied nonzero timeout; bounded using core-0 monotonic time, reject unrepresentable deadline | Software policy; no hardware startup bound published |
| ROM/stall wait | Same overall startup deadline; no IDF unbounded poll copied | `cpu_utility_ll.h:41-49`; `cpu_start.c:341-349` |
| Doorbell ISR | One reason snapshot, bounded callbacks, no waits or logging | Software policy; latency measured in selftest, no published cycle guarantee |
| FP switch cost | 32 FP words + fcsr each direction, plus integer context and alignment | `portasm.S:444-515`; measure cycles, do not promise a fixed latency |
| Interrupt latency | Existing CLIC nesting/threshold contract, no extra SMP lock | `esp-clic.md`; measure both cores under simultaneous traffic |

### Spec rules

| Clause / source | Rule | Planned check |
| --- | --- | --- |
| IDF `interrupt_reg.h:15-23` | Current-core view, other-core offset | Local configuration isolation on both cores |
| IDF `interrupt_clic_ll.h:35-48` | Route in destination matrix bank | Same line, different handler/core signatures |
| IDF `crosscore_int_ll.h:18-39` | Set to assert, write zero to clear | Bidirectional pend/clear and masked receive |
| IDF `soc_caps.h:194`, `portasm.S:444-515` | No lazy trap dependency; save full FP context | Distinct task FP patterns across both switch paths |
| CLIC naked contract | Restore saved cause and status for resumed context | FP ISR nesting during dispatch stress |

## Prior art

- RP2xxx `port/raspberrypi/rp2xxx/src/hal/multicore.zig:launch_core1`,
  `launch_core1_with_stack`, `fifo` and `Spinlock`: reuse explicit
  entry/stack ownership and startup handshake, not its ROM FIFO command protocol.
  S31 uses its ROM boot address and FROM_CPU reasons, not an RP FIFO. Local
  masking is insufficient for cross-core data; do not copy a blocking spinlock
  into an ISR. Application locks remain explicit and outside step 1.
- Existing ESP RTOS: reuse scheduler/queue semantics and compatible voluntary /
  forced contexts; extend both paths together. Existing singleton state and local
  guards are why the first step fixes scheduling to core 0.
- Existing CLIC: reuse vectors, level encoding, parked-line rule, nesting and C ISR
  FP preservation. Separate tables and local banks add core 1 without changing
  core-0 callers. Peripheral routing ownership remains explicit.
- IDF `esp_system/port/cpu_start.c:225-349` supplies boot ordering;
  `esp_hw_support/cpu.c:30-43` and `esp_cpu.h:132-140` supply core identity/stall
  wrappers. IDF startup's global runtime initialization is not rerun on core 1.
  IDF cross-core reasons use spinlocks; this design's fixed atomic mailbox has
  no scheduler dependency.

## Shared patterns

[ESP shared registers](esp-shared-registers.md), [CLIC](esp-clic.md),
[interrupt routing](interrupts.md), [RTOS](esp-rtos.md), and
[phase-2 memory protection](esp32-s31.md) define the unchanged contracts.

## Evidence

`selftest_s31` and its `s31_multicore_checks`, `s31_clic_checks`,
`s31_doorbell_queue`, `s31_doorbell_races` and `s31_fp_tasks` helpers provide board checks on
Waveshare ESP32-S31-Zero through SRAM, FROM_CPU and existing timers.
The normal self-test and startup/RTOS-fault scenarios pass on the board
across repeated boots without panic or hang. Board checks cover:

- Launch: capture core ID, SP, gp, mtvec/mtvt, mscratch, FS, PMA/PMP readback and
  stack canaries on each core; show disjoint stacks and unchanged shared BSS.
  Check second launch rejection, invalid descriptor rejection and a withheld
  ready acknowledgement timeout with no reclamation. Timeout is a separate
  reset scenario; late acknowledgement must never reopen launch, enter user code
  or admit notify_peer. Delay core-0 acceptance after secondary acknowledgement
  and prove core 1 cannot send yet; publish fault before core-0 observation and
  prove both admission paths reject it without a plain-RAM state read.
- Protection: core 1 runs recoverable null-load and flash-store probes through its
  own exception handler and reports expected causes from phase 2; check HP TCM
  executable and SRAM writable. No intentional corruption of locked CSRs.
- CLIC: independently set different priorities/thresholds on the same line on
  both cores, read back and pend; prove one core's masking/configuration leaves
  the other unchanged. Verify parked source silence and local nesting/MPIL
  restoration on both cores with their distinct handler signatures.
- Doorbells: simultaneous bidirectional sequence-tagged queue traffic; repeated
  same-bit sends coalesce without losing queued work; hold MIE clear and verify
  deferred service. Inject sends before clear, between clear and exchange, and
  after exchange; require all payloads visible, no stuck source and bounded ISR
  work. Check empty late interrupt is harmless and stale startup latch cleared.
- RTOS: at least two core-0 FP tasks maintain different bit patterns in every FP
  register and distinct rounding/exception flags across voluntary yield, tick
  preemption, blocking/wake and an FP-using nested ISR. Assembly probes avoid
  compiler register allocation hiding corruption; check FS Initial/Clean/Dirty
  and controlled Off-to-resume cases. Confirm core-1 RTOS rejection before any
  scheduler mutation. Keep core 1 exchanging messages during core-0 scheduling.
- Host tests exercise phase/entry rejection, timeout/late-ready arbitration,
  release/acquire acceptance and fault interleavings on both cores, mailbox race
  interleavings, per-core slot conflicts and FP frame offsets /
  alignment. Builds and disassembly prove layout and instructions only; board
  execution is required for interrupt delivery, ordering and FP preservation.

Host qualification runs formatting, image-tool and ESP port tests, and example
host tests. From the repository root:

```sh
zig fmt --check port/espressif/esp examples/espressif/esp
(cd tools/esp-image && zig build test)
(cd port/espressif/esp && zig build test)
(cd examples/espressif/esp && zig build test)
```

From `examples/espressif/esp`, build the normal board scenario with
`zig build -Dexample=selftest_s31 -Doptimize=ReleaseSmall`. Separate images select
deadline, fault and arbitration scenarios without affecting the normal run:

```sh
zig build -Dexample=selftest_s31 -Doptimize=ReleaseSmall -Ds31_startup=withheld_ack
zig build -Dexample=selftest_s31 -Doptimize=ReleaseSmall -Ds31_startup=delayed_acceptance
zig build -Dexample=selftest_s31 -Doptimize=ReleaseSmall -Ds31_startup=fault_before_acceptance
zig build -Dexample=selftest_s31 -Doptimize=ReleaseSmall -Ds31_startup=preempted_launch
zig build -Dexample=selftest_s31 -Doptimize=ReleaseSmall -Ds31_rtos_fault=true
```

These build options require flashing their selected image. Each terminal case
uses reset for recovery; the main image keeps its normal selftest sequence.
Startup and switch cost have no measured latency guarantee.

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

### Reply ledger

`rtos_peer_traffic` passes on the board with a complete reply ledger, no
pending payloads, no send or reply errors, and no elevated-level sends.
Core 1 release-publishes a unique payload bit before notifying. Core 0's
callback acquire-exchanges the mailbox and retains every bit; foreground
never drains it. Reason bits may coalesce, so callback counts need not
match payload counts. After the FP tasks join, a bounded drain waits for
the complete ledger and peer replies before the verdict. The check also
requires matching request, receive and reply totals.

## Open questions

- Startup and eager FP switch cost remain unmeasured; callers supply the
  startup deadline, with no hardware latency promise.
- A later SMP proposal needs scheduler ownership, remote wake/lifetime rules
  and a cache-off rendezvous before broadening the core-0-only contract.

## Public HAL ownership audit

The core-0-only shared entries below reject core 1 before their first statement using the shared
`primary_guard.require_primary` boundary. It delegates to the existing startup
fault-and-park path (`primary_handler_wrong_core`), including a compiler memory
barrier. It compiles away unless S31 multicore is enabled. Core 0 can read the
terminal reason through `multicore.fault_record`. No hardware execution was
available for this change; validation is host-tested and built only.

| Module | Entries | Owner | Reason |
| --- | --- | --- | --- |
| `clocks/esp32_s31.zig` | `apply`, `read_frequencies`, `configure_regulator`, `regulator_ready`, `enable`, `reset`, `open_gate`, `release_gate`, `init_systimer`, `ensure_systimer_unit0`, `ensure_usb_bbpll` | core 0 only | Shared hardware registers or mutable singleton state; local masking cannot serialize two cores. |
| `psram_s31.zig` | `is_mapped`, `init` | core 0 only | Shared hardware registers or mutable singleton state; local masking cannot serialize two cores. |
| `gpio.zig` | `connect_constant_to_peripheral`, `apply`, `connect_peripheral_to_output`, `get_output_routing`, `restore_output_routing`, `connect_input_to_peripheral`, `set_output_enabled`, `set_output_invert`, `set_input_enabled`, `set_input_filter_enabled`, `set_pull`, `set_drive_strength`, `set_open_drain`, `set_interrupt_type`, `set_interrupt_enabled`, `interrupt_status`, `clear_interrupt`, `put`, `read`, `toggle` | core 0 only | Shared hardware registers or mutable singleton state; local masking cannot serialize two cores. |
| `gpio/esp32_s31.zig` | `set_input_invert`, `assert_usb_disabled`, `set_mux`, `set_pull`, `set_drive_strength`, `set_input_enabled`, `get_input_enabled`, `set_input_filter_enabled`, `set_open_drain`, `select_gpio_output`, `set_output_signal`, `get_output_routing`, `set_output_routing`, `set_output_invert`, `set_input_signal`, `set_input_constant`, `input_has_reset_routing`, `uart0_rxd_on_iomux`, `set_output_enabled`, `put`, `read`, `set_interrupt_type`, `set_interrupt_enabled`, `interrupt_status`, `clear_interrupt` | core 0 only | Shared hardware registers or mutable singleton state; local masking cannot serialize two cores. |
| `uart.zig` | `init`, `connect_pins`, `check_rx_errors`, `clear_rx_errors`, `try_write`, `try_read`, `write_blocking`, `write_deadline`, `read_blocking`, `read_deadline`, `is_tx_idle`, `flush_blocking`, `write` | core 0 only | Shared hardware registers or mutable singleton state; local masking cannot serialize two cores. |
| `systimer.zig` | `apply`, `write`, `wait_ticks`, `delay_ticks`, `delay_ticks_resident`, `wait_ticks_resident`, `try_read_resident`, `try_read`, `read_or_fallback`, `read`, `read_extended`, `read_extended_or_fallback`, `refresh_timeline`, `read_resident`, `read_raw_resident`, `read_extended_resident`, `try_read_extended_masked`, `request`, `wait_valid`, `poll_valid`, `snapshot`, `read_op`, `valid`, `low`, `high`, `set_enabled`, `set_unit`, `set_mode`, `set_period`, `set_target`, `set_interrupt_enabled`, `clear_interrupt` | core 0 only | Shared hardware registers or mutable singleton state; local masking cannot serialize two cores. |
| `time.zig` | `is_initialized` (ESP32-S31 only), `init`, `get_time_since_boot`, `get_time_for_paired_timer`, `get_time_since_boot_for_panic`, `sleep_ms`, `sleep_us` | core 0 only | Shared hardware registers or mutable singleton state; local masking cannot serialize two cores. |
| `rng.zig` | `random_u32`, `s31_startup_result`, `s31_recovery_result`, `enable_s31`, `read` | core 0 only | Shared hardware registers or mutable singleton state; local masking cannot serialize two cores. |
| `wdt.zig` | `disable_at_boot` | core 0 only | Shared hardware registers or mutable singleton state; local masking cannot serialize two cores. |

| system | `early_init`, `init`, `require_primary_init` | core 0 only | Global startup policy; existing startup guard. |
| system | `core_id`, `CPU_Interrupt.source`, `reclaimed_ram` | either core | CSR identity or pure address/encoding calculation; returned RAM still needs application ownership. |
| efuse | `revision`, `block_version`, `read_mac` | either core | Read-only latched immutable device identity, no controller commands. |
| gpio | `num`; chip `require_pin`, `drive_strength_value` | either core | Pure validation and encoding, no register access. |
| uart | `UART.num`, `Stream.stream_device` | either core | Constructs a value; device operations still cross guarded UART boundaries. |
| clocks | `Config.from_common` | either core | Pure configuration conversion. |
| systimer | `ticks_per_us`, `unit`, `alarm`, `Counter`, `Alarm.interrupt_source` | either core | Pure constants, enum constructors and type/interrupt encoding; Counter methods are guarded. |
| time | `deadline_from` | either core | Arithmetic on caller values only. |
| usb_serial_jtag | All hardware, writer and logger operations | core 0 only | Existing primary-entry guards protect singleton FIFO/logger state. |
| rtos | All scheduler and object operations | core 0 only | Existing RTOS ownership guards; no second scheduler. |
| system.multicore | `launch_core1` | core 0 launches; core 1 returns `error.WrongCore` | Existing preflight error precedes dispatch-mask inspection, launch state, descriptor publication and hardware access. |
| system.multicore | `state`, `fault_record`, `notify_peer`, `receive`, `io_fence`, `secondary_fault` | either core | Explicit atomic publication/mailbox protocol or local fault-and-park; the exception to ordinary peripheral ownership. |

SYSTIMER snapshot reads are core-0-only too: they issue UPDATE requests and
maintain plain timeline state. Core 1 uses its local cycle CSR, as startup does.
GPIO reads and status queries likewise remain under the peripheral owner rather
than promising a concurrent read contract. PMU/regulator and MSPI/cache/MMU
configuration are reached through guarded clocks and PSRAM entries. Protection
CSRs are CPU-local startup facilities, not public shared HAL configuration.
The unported S31 HAL modules listed in `hal.zig` fail at compile time and expose
no callable S31 entries (including flash, cache, radio, ADC and general timers).
`compatibility` checks and exported type/constant declarations perform only
compile-time validation. `hal.init` and `init_sequence` retain startup guards.

### Secondary caller trace

| Core-1 caller | Reachable entries | Contract |
| --- | --- | --- |
| `snapshot_secondary` | `launch_core1`, `core_id`, local CSRs | WrongCore is recoverable; CSR reads are local. |
| `s31_clic_checks.run`, low/high handlers | CPU interrupt `source`, `set_pending`; CPU interrupt routing, priority, threshold, enable and level operations | Either core: local CLIC/CSRs; caller owns FROM_CPU lines 2/3 before RTOS starts. |
| `s31_multicore_checks` secondary protection and exception probes | local critical section and CSRs; `secondary_fault` | Recover expected exceptions locally; unexpected exceptions fault and park. |
| Startup `before_ready`, `after_ack` | cycle CSR, `notify_peer`, `secondary_fault` | Local delay or explicit mailbox/fault protocol. |
| `s31_doorbell_queue.publish/consume` | `core_id`, `notify_peer` | Atomic publication and bounded mailbox protocol. |
| `s31_doorbell_races` receive hooks and callback | `core_id`, cycle CSR, own doorbell pending read | Atomic probe state; reads its own line 1. |
| `snapshot_secondary` terminal qualification | `rtos.is_initialized` | Deliberate forbidden call: faults and parks after core 0 requests the negative test. |

`CPU_Interrupt.set_pending` is allowed on either core under explicit line
ownership. FROM_CPU registers are shared, unlike the calling core's CLIC
routing and CSRs. Lines 0/1 belong to the mailbox protocol (peer sets,
destination clears); lines 2/3 belong to the CLIC probes until their cleanup,
then RTOS/core 0. This does not authorize concurrent uncoordinated producers.
The private mailbox setter retains the same line-specific protocol.

All other guards added in the shared HAL audit remain: clocks, PSRAM, GPIO,
UART, SYSTIMER, time, RNG, watchdog and USB touch shared peripherals or singleton
state. No normal secondary helper reaches them. The FP task helpers execute
on the primary RTOS only. Hardware evidence for this correction is built only.

The host test `s31_ownership_trace_test.zig` fingerprints all mixed-core
self-test caller files above. Any edit invalidates this reviewed trace and
requires tracing it again before refreshing the fingerprints. This is a
conservative review stamp, not an automatic call-graph or alias analysis.
Port host tests separately pin the preflight error and pending-line admission,
and require each shared HAL guard before its first operation.

## Chip selection with P4 present

Core-1 startup, local secondary vectors, doorbells, FP task frames and their
mret rules, and core-0 ownership guards apply only to ESP32-S31. P4 retains
its existing single-core startup and unsupported RTOS boundary. Shared
CLIC trap save/restore, matrix routing, priorities and thresholds use
has_clic for both chips; chip-specific register access remains in each backend.
