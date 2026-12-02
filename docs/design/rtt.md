# RTT (SEGGER Real-Time Transfer)

Covers: modules/rtt/, port/raspberrypi/rp2xxx/src/cpus/hazard3.zig, port/espressif/esp/src/cpus/esp_riscv.zig, core/src/cpus/cortex_m.zig

## Purpose

A log and console channel that a debug probe reads straight out of target RAM while the CPU runs:
no UART, no USB stack on the target, and it keeps working while the target's own USB re-enumerates.
The target writes into ring buffers in a control block; the host finds the block, polls the
buffers' offsets over the debug port, and copies the bytes out. This doc covers the target side
(`modules/rtt`) and the contract with the host tools. It does not cover SEGGER SystemView, defmt
framing, or Espressif's `app_trace`, which is a different protocol.

## Code map

- `modules/rtt/src/rtt.zig:RTT(Config)`: one instance per image (and no other RTT implementation,
  such as SEGGER's C sources, in the same image, since both define the symbol), exported as
  `_SEGGER_RTT` (SEGGER's name, which host tools look up) and `RttControlBlock`; `init`, `write`, `writer`, `read`, `reader`, `bytes_available`, `mode`, `set_mode`.
- `modules/rtt/src/rtt.zig:channel.Up` / `channel.Down`: the ring buffers (`write_available`,
  `read_available`, `bytes_available`).
- `modules/rtt/src/rtt.zig:Header.init`: writes the `"SEGGER RTT"` id last, behind a barrier.
- `modules/rtt/src/lock.zig:default`: the per-architecture lock chosen at compile time;
  `GenericLock`/`AnyLock` for a custom one, `empty` for none.
- `modules/rtt/src/memory_barrier.zig:resolve_memory_barrier`: the per-architecture barrier.
- CPU exports: `core/src/cpus/cortex_m.zig:rtt` (every Cortex-M port); this design adds
  `port/raspberrypi/rp2xxx/src/cpus/hazard3.zig:rtt` and
  `port/espressif/esp/src/cpus/esp_riscv.zig:rtt` (ESP32-C3, ESP32-C6 HP core, ESP32-H2), each wired by the
  port's `build.zig`/`build.zig.zon`. Applications use `microzig.cpu.rtt`.

## Invariants

- The id string `"SEGGER RTT"` appears in RAM only inside an initialised control block: it is
  stored reversed and copied in last, behind a barrier. `init` first clears the id's first byte,
  so a host never sees a valid id over descriptors that `init` is rewriting.
- Until `init` sets a target-private `initialised` flag (its last publication step), `write` and
  `read` do nothing and return 0: they test that flag, never the control block, which holds
  whatever RAM held at reset.
- Every target-side change to a ring buffer runs under `Config.exclusive_access`. The default lock
  masks every interrupt on the same core that can call RTT; a synchronous exception taken inside
  it can still re-enter, and when it lands inside another call's claim, the `busy` flag below rejects
  its ring access.
  `bytes_available` checks the phase and reads the down offsets under the lock. Its result is a
  snapshot because the host can publish data at any time.
- At most one operation touches a ring at a time on a core. `init`, `write` (each attempt),
  `read`, `set_mode` and `bytes_available` claim a target-private `busy` flag right after taking
  the lock, before the `initialised` check, and release it just before unlocking. A call that
  finds it set, which under the default lock can only be an exception handler nested inside
  another RTT call (`init` included), changes nothing and returns 0 (or what it wrote before), so
  the interrupted call's payload and published offset stay intact. A call nested before the claim
  or after the release runs normally: the interrupted call holds no cached offset there. `mode`
  does one load and does not claim.
- `busy` guards the rings, not the I/O handles. A `Writer`'s buffer and a `Reader`'s buffer and
  prefetched byte belong to the caller: each handle is used by one context at a time. A handle
  shared with an exception handler can lose bytes (a nested append during a flush is discarded
  when the flush consumes the buffer) or deliver a prefetched byte twice; a handler gets its own
  handle or calls `write`/`read`. A Reader call served from its own buffer never touches the
  ring and is not rejected.
- Outside `init`, the target writes only `up.write_offset`, `down.read_offset`, and the mode
  bits in `flags`.
  It reads each host-owned offset (`up.read_offset`, `down.write_offset`) with one volatile load
  per attempt and uses that one value throughout the attempt. A blocking write retries with a
  fresh snapshot after releasing and reacquiring the lock.
- The control block lives in host-writable RAM, so the target never takes a channel's buffer
  address or size from it: it uses the comptime size and the address of its own buffer storage.
  Any offset loaded from the block (host-owned or its own) at or above that size means "no space"
  (up) or "no data" (down), never an index.
- The producer publishes data before the offset: copy, barrier, then store the new write offset.
  The consumer loads the write offset, barrier, copies, barrier, then stores the read offset.
- One byte always stays free: no write path stores a `write_offset` equal to `read_offset`, so
  equal offsets always mean empty. Up and down rings need at least two bytes in every mode.
- `flags` mode bits the target does not know (3) behave as `no_block_skip`.
- On the Cortex-M BASEPRI path (v7-M, v7E-M, v8-M Mainline) the lock masks only priorities
  numerically at or above `MAX_ISR_PRIORITY` (0x20, an encoded `NVIC_IPR`/`BASEPRI` byte, so a
  `set_priority` value `p` with `p << (8 - priority_bits) >= 0x20`): an interrupt with a higher
  urgency must not call RTT (SEGGER's rule for the same lock).
- A `block_if_full` write that runs with interrupts already masked (from an interrupt handler,
  inside a caller's critical section, or nested inside the RTT lock) spins with them masked until
  the host frees space; `block_if_full` up channels are for foreground callers only.
- The default lock is single-core. A target that calls RTT from two cores (RP2040, RP2350 in
  either architecture) supplies its own `exclusive_access`.
- Cortex-A/R has no default lock (the earlier one had invalid assembly and no target used it).
- On RISC-V the default lock needs `zicsr`; the barrier is base RV32I `fence`. Any other
  architecture is a compile error that names `Config.exclusive_access` /
  `Config.memory_barrier_fn`.

## Design tables

The shared state is the control block. The other party is the debug probe, which reads and writes
target RAM at any instant, between any two target instructions, with no interrupt to the target.

### Phases

| Phase | Host sees | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `unset` | whatever RAM held; a stale block from before a warm reset is possible | reset | `init()` | target |
| `initialising` | id invalid (first byte cleared first) while descriptors are written; the valid id from its last step on | `init()` | the target sets `initialised`, after the id and still under the lock | target, under the lock |
| `live` | valid id, channel descriptors, buffers | `initialised` set | reset, or `init()` again (back to `initialising`) | shared, per the ownership table |

### Ownership (phase `live`)

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `header.*`, channel `name`, `buffer`, `size` | target, in `init` only | host | written while the id is invalid; barrier before the id |
| `up.write_offset` | target | host | target: lock |
| `up.read_offset` | host | target | one volatile load per attempt, inside the lock; range-checked |
| `up` bytes from `read_offset` up to `write_offset` | target, before publishing | host | barrier before the `write_offset` store |
| `down.write_offset` | host | target | one volatile load per call, inside the lock; range-checked; barrier before reading payload |
| `down.read_offset` | target | host | target: lock; stored after the copy |
| `down` bytes from `read_offset` up to `write_offset` | host | target | the host writes data before its offset |
| `flags` | target in `init` (`flags = mode`, whole word) and `set_mode`; a host may write the mode bits | target | target: lock; unknown mode bits behave as `no_block_skip` |
| lock save state (`lock.zig:default`) | the lock, with interrupts masked | the lock | outermost-only, see below |
| `initialised` flag | target, last step of `init` | target operations that access the block | target-private, not in the control block |
| `busy` flag | `init`, `write` (per attempt), `read`, `set_mode`, `bytes_available`, from just after lock to just before unlock | the same operations | target-private; a call that finds it set is rejected |
| `Writer` buffer, `Reader` buffer and prefetched byte | the context using the handle | the same context | caller: one context per handle; not covered by `busy` |

### Events × phases

| Event | `unset` | `initialising` | `live` | Cleared |
| --- | --- | --- | --- | --- |
| host scans RAM for the id | nothing, or a stale block | nothing while the id is invalid; finds the block once `init` writes the id, its last step before `initialised` is set | finds the block | n/a |
| host writes an offset of a stale block | harmless: `init` rewrites every offset | a write before `init` stores that offset is overwritten; one that lands after survives and is range-checked. An in-range stale offset can expose a burst of stale bytes to the host on up or to the application on down. | normal flow | by the next read of that channel |
| host advances `up.read_offset` | n/a | an advance before `init` stores `up.read_offset` is overwritten; one that lands after survives, the same as in `live` | frees space at the target's next load | n/a |
| host writes into `down`, advances `down.write_offset` | n/a | `init` leaves payload bytes in place. It overwrites an offset advance that lands before it stores `down.write_offset`, so that advance no longer publishes the bytes. An advance that lands after survives, the same as in `live`. | data at the target's next `read` | by `read` |
| host writes `flags` | n/a | a write that lands before `init` stores flags is overwritten; one that lands after survives, the same as a write in `live` | mode change at the next call; 3 behaves as skip | n/a |
| host writes an offset at or above `size` | n/a | a write before `init` stores that offset is overwritten; one that lands after is treated as full (up) or empty (down), the same as in `live` | treated as full (up) or empty (down) | when the host writes a valid one |
| interrupt that calls RTT while foreground holds the lock | held off by the lock; when the handler runs, its calls behave per the phase at that moment | held off by the lock | held off by the lock | at `unlock` |
| exception (fault, `ecall`) taken inside the lock whose handler calls RTT | inside any call's claim, as in `initialising`; otherwise the calls behave as in `unset` | nested lock; the handler's calls that claim find `busy`: `write`, `read`, `bytes_available` return 0, `set_mode` and `init` do nothing, a Reader call that reaches the ring fails with `error.ReadFailed`; `mode` returns null | nested lock; inside another call's claim, as in `initialising` (`mode` reads the flags), so the handler's bytes are dropped and the interrupted call completes intact; outside a claim the handler's call runs normally, and a Reader fill there can wait for the host | at the outermost `unlock` |
| debug halt inside the lock | n/a | harmless | harmless: offsets stay consistent | at resume |
| panic while the lock is held, panic handler logs through RTT | as for an exception | nested lock; inside `init`'s claim, the handler's output is dropped | nested lock; inside another call's claim, the handler's output is dropped; elsewhere (inside `mode`, or outside a claim) it is written per the channel's mode (skip may drop it, trim may cut it), and in `block_if_full` the handler may spin forever with no host | n/a |

### Entry points × phases

| Call | `unset` | `initialising` | `live` |
| --- | --- | --- | --- |
| `init` | run; sets the `initialised` flag inside the lock, before unlocking | a nested call finds `busy` and does nothing | re-initialises the control block under the lock, dropping unread ring data. A subsequent flush writes any bytes still buffered by a Writer to the new block. Bytes already prefetched by a Reader stay readable. Nested inside another call's claim, does nothing. |
| `write` | returns 0 | held off by the lock (an exception nested in `init` gets 0) | runs, per channel mode; nested inside another call's claim, returns 0 |
| `writer` (create the adapter) and buffering into it | runs; bytes stay in the caller's buffer | runs; bytes stay in the caller's buffer | runs |
| Writer flush (drain to the ring) | drops the bytes | an exception nested in `init` drops the bytes | runs, per channel mode; nested inside another call's claim, drops the bytes |
| `read` | returns 0 | held off by the lock (an exception nested in `init` gets 0) | never blocks; returns what the ring holds, up to the slice length; nested inside another call's claim, returns 0 |
| `reader` (create the adapter) | runs; no ring access | runs; no ring access | runs; no ring access |
| `Reader.stream` | serves the handle's buffer, then a pending byte, before touching the ring; a zero limit returns 0 without it; then returns 0 bytes | nested in `init`: as in `unset`, but a call that reaches the ring gets `error.ReadFailed` | the same order; from the ring, returns what it holds, 0 bytes when it is empty, which `std.Io.Reader` defines as "not end of stream"; nested inside another call's claim, a call that reaches the ring gets `error.ReadFailed`, because the interrupted call holds the claim until the handler returns |
| `Reader` fill calls (`take*`, `peek*`, `fill`) | served from the handle's buffer and pending byte when they hold enough; otherwise wait until `init` runs and the host sends data, never returning if the waiting context is the one that must call `init` (a handler that interrupted `init` before its claim included); nested inside another call's claim, `error.ReadFailed` | nested in `init`: served from the handle's buffer and pending byte when they hold enough, otherwise `error.ReadFailed` | served from the handle's buffer and pending byte when they hold enough; otherwise wait until the host sends data, indefinitely with no host; nested inside another call's claim, `error.ReadFailed` instead of waiting |
| `bytes_available` | return 0 | return 0 for a nested call | snapshot the down ring, leaving its read offset intact; nested inside another call's claim, return 0 |
| `mode`, `set_mode` | `mode` returns null and `set_mode` has no effect | same for a nested call | read the mode or update only the mode bits for the selected direction and channel; a nested `set_mode` inside another call's claim has no effect |

Any `Reader` call that consumes in several steps (`readVec`, `discard`, `readSliceAll`,
`streamExact`, …) may have consumed some bytes from the handle's buffer or its pending byte when a later ring access
fails with `error.ReadFailed`, as with any `std.Io.Reader` error. A read that must be repeatable
after a failure uses `peek`/`take` within the buffer size.

### Lock and nesting

`AnyLock.lock_fn` returns nothing, so the default lock keeps its save state in a global. Only the
outermost holder on a core saves and restores the interrupt state, counted by a depth field that
is changed only with interrupts already masked: an exception handler that calls RTT inside the
lock (interrupts stay masked across a trap) nests, and its unlock leaves the outer holder's state
alone. If the exception interrupted another call's claim, the `busy` flag refuses the nested
call's ring operation, so nesting never reaches a ring with a cached offset. The depth count wraps
every default lock (PRIMASK, BASEPRI, RISC-V `MIE`); it is correct wherever the lock masks every
context that calls RTT, which on the BASEPRI path holds under the priority rule above.

`busy` is checked after the lock is taken, so it helps only a lock that lets the same core
re-enter. A custom `exclusive_access` that does not (a spinlock that waits for itself) deadlocks
in a handler that logs, before the check runs. With `exclusive_access = null` nothing masks
interrupts: an interrupt that calls RTT while another call holds the claim is refused the same
way (its bytes are dropped), and the flag, a plain load and store, gives no exclusion between
cores.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| interrupts masked per `write` in `no_block_skip` / `no_block_trim` | one copy of at most the write length, bounded by the buffer size | `rtt.zig:RTT.write` | choose buffer and write sizes on targets with interrupt deadlines (radio) |
| interrupts masked per attempt in `block_if_full` | one copy; the lock is released between attempts, so interrupts run while it waits | `rtt.zig:RTT.write` | with no host attached the caller waits forever with interrupts enabled; an interrupt's write may land between two chunks of a foreground write |
| interrupts masked per `read` | one copy of at most the read length | `rtt.zig:channel.Down.read_available` | same as the first row |
| host polling interval | set by the host tool (OpenOCD `rtt polling_interval`, probe-rs) | tool docs | sizing the up buffer for the log rate |

### Spec rules

The implementation adds these host tests in `modules/rtt` (`zig build test`).

| Clause | Rule | Host test |
| --- | --- | --- |
| SEGGER RTT control block | 16-byte id, then pointer-width `MaxNumUpBuffers` and `MaxNumDownBuffers` and descriptors (name, buffer, size, WrOff, RdOff, Flags) | `control block layout` |
| SEGGER RTT ring buffer | `WrOff == RdOff` means empty; the writer leaves one byte free, with `RdOff == 0` included, in every mode | `write never fills the last byte`, one per mode |
| SEGGER RTT ring buffer | only the producer writes `WrOff`, only the consumer writes `RdOff` | by inspection (ownership table) |
| SEGGER RTT flags | `Flags[1:0]` is the mode; `Flags[31:24]` is zero after `init` | `init writes flags` |
| this design | out-of-range offsets neither read nor write outside the buffer | `out-of-range host offset` |
| this design | a host-written `size` or `buffer` is ignored | `corrupted descriptor` |
| this design | mode bits 3 behave as `no_block_skip` | `unknown mode` |
| this design | `write`/`read` before `init` return 0 | `calls before init` |
| this design | nested lock restores at the outermost unlock only | `nested lock` |
| this design | a nested `init`, `write`, `read`, `set_mode` or `bytes_available` is rejected, leaving the outer payload, its published offset and other channels' data intact; a nested Reader stream or fill fails instead of spinning, inside `init` too | `nested operations are rejected` |

## RISC-V lock and barrier

The lock saves and clears `mstatus.MIE` with one `csrrci` and sets `MIE` again at the outermost
unlock only if it was set before (`csrs` of the saved bit). `mstatus.MIE` is the global enable for
machine-mode interrupts while the hart runs in machine mode (The RISC-V Instruction Set Manual,
Volume II: Privileged Architecture, version 20211203, §3.1.6.1). MicroZig runs application code in machine mode on every
RISC-V target here: no startup path in `hazard3.zig` or `esp_riscv.zig` drops to a lower mode. This is what
`microzig.interrupt.enter_critical_section` already does on these CPUs
(`port/espressif/esp/src/cpus/esp_riscv.zig:interrupt.disable_interrupts`,
`modules/riscv32-common`). On the ESP32-C3, C6 and H2 it masks every CPU interrupt slot, RTOS and radio
included, for the copy only; the priority threshold is not touched.

None of these cores documents an interrupt that `MIE` does not gate. Hazard3 takes an
interrupt only when "MSTATUS.MIE is set" and lists only the external, timer and soft interrupts
(RP2350 datasheet §3.8.4.2; the NMI of §3.2.1 is the Cortex-M33's). The ESP32-C3, ESP32-C6
and ESP32-H2 CPU chapters describe only the `MIE`-gated controller (ESP32-C3 TRM v1.4 §1.5;
ESP32-C6 TRM v1.2 §1.6, §1.7; ESP32-H2 TRM v1.2 §1.6, §1.7). All three TRMs keep a GPIO "CPU
non-maskable interrupt" enable bit (`GPIO_PINn_INT_ENA` bit 14); the C3 and C6 revision histories
delete the NMI map registers, and the H2 TRM has none. RTT assumes that bit stays clear.

The barrier is `fence` (all earlier memory and I/O accesses before all later ones). It orders the
buffer stores before the offset store, and the offset load before the buffer loads, for the hart.
That a debug module's system-bus access observes the hart's stores in that order is an inference,
not a sourced claim: none of these cores documents a store buffer that `fence` does not
drain, and the bench run checks the data. As an `asm volatile` with a memory clobber, `fence` is
also a compiler barrier.

## Host side

The control block's address is the ELF symbol `_SEGGER_RTT`, the name SEGGER's sources use and
probe-rs looks up (on the ESP32-C3/C6 probe-rs does not scan RAM for the id, so the symbol is
required there); `RttControlBlock` is the same object. Observed with probe-rs 0.32: on the
ESP32-C3/C6 it reports "this target does not support automatic scanning" without the symbol, and its
attach halts the core briefly to disable the watchdogs, then lets it run. On Arm targets OpenOCD works too: pass the address to
`rtt setup <address> <size> "SEGGER RTT"`, then `rtt start` and `rtt server start <port> 0`, and
read the TCP port.

Any host needs background memory access, "the target memory can be accessed by the debugger while
the target is running" ([OpenOCD manual, General Commands](https://openocd.org/doc/html/General-Commands.html)).
On these RISC-V parts that path is the debug module's System Bus Access, which probe-rs uses:

| Target | Background access | Source |
| --- | --- | --- |
| RP2350 (Hazard3) | SBA, "without halting either core … minimally intrusive debug techniques like Segger RTT" | RP2350 datasheet §3.5.3 |
| RP2350 caveat | an SBA transfer stalls while core 1 is in clock-gated sleep (`MSLEEP.DEEPSLEEP` + `wfi`) | RP2350 datasheet, erratum RP2350-E4 |
| ESP32-C3 | "Debugger direct system bus access (SBA) to memory and peripherals" | ESP32-C3 TRM v1.4, §1.2 |
| ESP32-C6 | "Debugger with a direct system bus access (SBA) to memory and peripherals" | ESP32-C6 TRM v1.2, §1.2 |
| ESP32-H2 | "Debugger with a direct system bus access (SBA) to memory and peripherals" | ESP32-H2 TRM v1.2, §1.2 |

On RISC-V the host is probe-rs. Neither OpenOCD build tried offers `rtt setup`/`rtt start` with a
RISC-V target: `help rtt` lists only `rtt server` with openocd-esp32 v0.12.0-esp32-20260831 on the
ESP32-C3/C6 and with Raspberry Pi's OpenOCD 0.12.0+dev on `rp2350-riscv.cfg` (where the
memory-access command is the older `riscv set_mem_access`). With Raspberry Pi's OpenOCD on the
RP2350's Arm cores (`rp2350.cfg`) `rtt setup`/`rtt start`/`rtt server start` work.
[probe-rs](https://github.com/probe-rs/probe-rs) uses SBA for RISC-V memory reads whenever the
debug module reports it (`probe-rs/src/architecture/riscv/communication_interface.rs`) and does
not halt the core for RTT.

## Prior art

- SEGGER [`RTT/SEGGER_RTT_ConfDefaults.h`](https://github.com/SEGGERMicro/RTT)
  (`SEGGER_RTT_LOCK` for `__riscv`): `csrr` then `csrci mstatus, 8` to save and clear `MIE`, and
  `csrs` of the saved bit to restore, with the state in a local of the calling function. This
  module does the same with one `csrrci`, and keeps the state in a global with a depth count
  because `AnyLock` has no return value. SEGGER's only word on multi-core is to define your own
  lock, which is this module's `Config.exclusive_access`. The reversed-id trick and the
  one-free-byte ring buffer are SEGGER's too; SEGGER also initialises lazily on every call, where
  this module drops calls made before `init`.
- Upstream MicroZig [PR #1143](https://github.com/ZigEmbeddedGroup/microzig/pull/1143): the same
  `csrrci`/`csrs` lock and `fence` barrier for Hazard3; this design ports those hunks and adds the
  ESP CPUs, the nesting depth, the ring-buffer fixes and host tests.
- `core/src/interrupt.zig:enter_critical_section`: the same save-and-restore of the global enable;
  the RTT module does not import MicroZig, so it carries its own copy.
- probe-rs and `rtt-target` (Rust): a host and target pair for the same control block.

## Shared patterns

- [interrupts.md](interrupts.md): critical sections and the ESP interrupt slots.
- [usb_serial_jtag_logger.md](usb_serial_jtag_logger.md): the ESP USB log that RTT complements.

## Evidence

- Ring-buffer, layout, flags, nesting and before-`init` rules: the host tests listed under Spec
  rules, in `modules/rtt` (`zig build test`). The nesting test drives the depth logic with an
  injected lock, since the CSR and PRIMASK code cannot run on the host.
- The id appears once: the example images contain the string `SEGGER RTT` only reversed (a
  strings search of each `rtt_log` ELF, recorded in the PR).
- RISC-V lock, barrier and SBA reads, and the host contract: the `rtt_log` examples read with
  probe-rs on an ESP32-C3 board, an ESP32-C6 Super Mini and an ESP32-H2 board through their
  built-in USB-JTAG, and on a Pico 2 W (RP2350) in RISC-V mode and in Arm mode through an SWD
  probe; in Arm mode also with OpenOCD. Each run showed consecutive tick lines and the down-channel echo, and the ESP runs no
  loss across a re-attach.

## Open questions

- Logging from both RP2350 Hazard3 harts needs a lock built on the RP2xxx hardware spinlocks.
- On the ESP32-C3/C6 the probe and the USB Serial/JTAG console share one USB device; how probe
  attach and RTT polling interact with the console's re-enumeration (#42) is to be measured.
