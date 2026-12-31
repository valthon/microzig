# ESP RAM placement check

Covers: port/espressif/esp/tools/check_ram_placement.zig, port/espressif/esp/tools/ble_ram_layout.zig, port/espressif/esp/build.zig, examples/espressif/esp/build.zig, examples/espressif/esp/src/ble_ram_fixture/, examples/espressif/esp/src/c3_sleep_ram_fixture.zig, examples/espressif/esp/src/rtos_link_only.zig

## Purpose

Some ESP code must not touch flash. Callbacks that the vendor radio libraries call from their own
RAM code, scheduler operations shared by a task and an ISR, and the last steps before deep sleep can
run while the flash cache is off. There, one instruction or constant that the compiler leaves in
flash crashes, and only when the cache happens to be off. Sections with interrupts masked for a
bounded time are in RAM because a cache miss would break the bound.

The check reads the linked ELF on the build host and follows the references it finds from that code.
It fails the build when one leads to flash, apart from the exceptions in invariant 5;
[Limits](#limits) lists what it cannot see. It replaces review by eye; it does not replace the rules
that say *which* code must be in RAM. Those belong to the subsystems listed under Shared patterns.

Every mode first walks the [fatal fault path](esp-fault.md) from `esp_fault_entry`,
`last_resort`, `stopped` and `finish`, with no flash exits, and checks the alignment of the three
of them that are trap vectors. ReleaseSmall HP images without
a subsystem check use `--fault-only`. The stack dump can take the address of the interrupt
stack, a RAM object in the vector section. A branch to that object still fails.

## Code map

- `port/espressif/esp/tools/check_ram_placement.zig:check`: picks the roots for a mode and walks
  them
- `check_ram_placement.zig:walk`, `follow`: the traversal and the rule for each kind of target
- `check_ram_placement.zig:allowed_exit`, `core_heap_panic`, `is_task_branch`,
  `vector_stack_setup`: the exceptions (invariant 5)
- `port/espressif/esp/tools/ble_ram_layout.zig:npl_slots`: the BLE porting-layer slots, by name, and
  which of them must be in RAM
- `examples/espressif/esp/build.zig`, step `test-ram-placement`: which images are checked, and the
  fixtures; `test-ble-ram` is an alias
- `port/espressif/esp/build.zig:with_c3_deep_sleep`: runs the check inside every opted-in C3 image
  build
- `examples/espressif/esp/src/ble_ram_fixture/case.zig:Case`: one entry for each fixture image
- `examples/espressif/esp/src/rtos_link_only.zig`: references a list of scheduler functions, so
  that they are checked even when no example calls them

## Invariants

1. The image is linked with `--emit-relocs` and not stripped. An image without relocations or
   symbols is an error, never a pass.
2. A missing root is a failure where the root is named: a renamed callback, or a vendor table with a
   new version or magic, breaks the build instead of shrinking the check. Scheduler functions are
   found by their `hal.rtos.` prefix, so only an empty set or a name given to `--require` fails.
3. A flash address fails where the code first forms it, whatever is done with it later. The check
   does no data-flow analysis, so there is nothing for a spill, a branch or a tail call to hide.
4. Anything the walk cannot explain fails: an unknown relocation type, an address outside the
   linked sections and the ROM, an unresolved `auipc`, a section that is not on the RAM list. A
   section counts as RAM only if both its name and its address say so.
5. The exceptions are panic functions named one by one, a verified panic pattern in the core heap,
   dispatchers whose flash side runs only in a task, and three exact references: the trap vector's
   load of the interrupt stack's end (`vector_stack_setup`), the ROM's coexistence adapter pointer,
   and data in `.rtc.noinit` under `--c3-sleep`. Adding one is a design change.
6. A new image that carries checked code is added to the condition for `test-ram-placement` in the
   examples' `build.zig`. Images outside that list are not checked.

## How the walk works

From each root the walk follows every relocation in the function or data object, then what the
linker did not record: direct branches and `auipc` pairs that the assembler resolved within a
section, and pointers stored as plain numbers in initialized RAM data. A `lui` that could reach
flash with any 12-bit offset fails too, because it is a flash address written as a number.

| Target | Result |
| --- | --- |
| RAM function | walked |
| RAM data | walked, including the pointers it holds |
| ROM | accepted |
| Flash, by a call to a listed exit | accepted |
| Flash, any other way | failure at the instruction or word that refers to it |
| Unknown address or section | failure |

Exceptions depend on what the code promises:

| Policy | Used for | Accepted flash targets |
| --- | --- | --- |
| general | scheduler, BLE, coexistence tables | calls to the `fail` functions of the scheduler, the BLE layers, the H2 clock and the LP access layer; the snapshot failure in `hal.systimer`; core heap panics |
| budgeted | time-limited masked sections (clock, USB logger) | the snapshot failure only |
| esp154 | the portable 802.15.4 interrupt, the masked sections of its calls beside a live receiver, the masked AES and SHA blocks | none |
| c3_sleep | the C3 deep-sleep handoff | none |

In an image that pairs 802.15.4 with another radio (recognized by its `.ram.ieee802154.coex`
section) the general policy no longer accepts the scheduler, porting-layer and snapshot failures.
The image must have the resident reporter `hal.radio.fatal.panic`, which is walked as a root.
The BLE controller, H2 clock and LP access failures stay accepted, and the budgeted policy does not
change.

The general and budgeted policies also accept the flash side of the dispatchers named in
`is_task_branch`, whose entry and ISR side are in RAM.

A core heap panic is accepted only as a pattern: a known function in `core/src/allocator.zig` or
the critical-section mutex loads its own literal message and calls the panic handler directly after
it. Any other use of that message fails.

The general and esp154 policies do not follow an indirect jump, because its target is a run-time
address (see Limits). The budgeted and C3 policies reject one they cannot resolve.

## Modes

The mode selects the roots. The options are positional; `main` in the checker gives the order.

| Option | Roots |
| --- | --- |
| none | every `hal.rtos.*` function except the lifecycle ones and the named panics, which may stay in flash |
| `--ble` | the above, plus the BLE porting-layer, controller, allocator and memory-pool callbacks |
| `--ble-only` | the BLE roots without the scheduler (fixtures) |
| `--shared-heap` | with either BLE mode: require the shared radio heap's vtable instead of the core allocator's |
| `--clock` | the masked sections of the extended systimer read |
| `--esp154` | `irq_entry` of the portable 802.15.4 driver, and `State.start_tx`, which launches a submitted TX within a time budget ([esp-openthread.md](esp-openthread.md) proposal 5, "Watchdog"). Also every function of the driver that can clear `mstatus.MIE` and is not on an allowlist of sections that run with the receiver off (proposal 17, "No flash under the mask"), and the client's callback, which the driver calls under its mask: `notify` of a struct declared as `WakeCallback`. An image without either fails. For images with `ieee802154_enhanced` and without coexistence (used by the examples' `test` step on probes, and on the OpenThread command-line images when they are installed; not by `test-ram-placement`) |
| `--crypto` | the masked block of `hal.aes` or `hal.sha`, whichever the image has; one of them must be there |
| `--usj`, then optionally `--usj-c3` and `--zero-hold` | the USB logger's sections, the clock sections, and every function in the image that can clear `mstatus.MIE` and is not on an allowlist |
| `--c3-sleep` | the four functions of the deep-sleep handoff, plus the layout of the retained section |

Four options add a check to a mode other than `--c3-sleep`, which ignores them. `--wifi-table`
requires the Wi-Fi OS adapter table. `--fault-trap` adds a self-test's trap handler.
`--direct-boot-copy`, which needs a mode, compares the C6 direct-boot startup copy with the load
address of every initialized RAM section, and expects the image to have the BLE heap's sections.
`--require` fails when a named function is not in the image; `--ble-only` refuses it.

The check also covers the callback tables that an image hands to the vendor libraries. The first two
items apply in every mode but `--c3-sleep`:

- **Wi-Fi and coexistence tables:** version and magic, a place in RAM data, and a linked function or
  a ROM address in every filled slot. The Wi-Fi table's size is not checked.
- **The same tables in a paired image:** the slots that the libraries use with the cache off must
  also hold linked RAM code, which is walked. `check_ram_placement.zig` names the ones that need a
  particular function or null.
- **The BLE controller's table, in `--ble` and `--ble-only`:** size, magic and the slots that must
  be in RAM. Its other slots are checked only in a paired image, where each filled one must hold a
  linked function or a ROM address.

## What is checked, and when

`test-ram-placement` checks ReleaseSmall images only. Debug and ReleaseSafe add safety panics whose
messages are in flash, so the step fails in those modes instead of reporting success, and it fails
when `-Dexample` selects no checked image. The image checks also run as part of a normal
ReleaseSmall build of the examples, which is how CI runs them. A passing build says nothing about an
image that is not on the list (invariant 6). The cache-off guarantee for shared code therefore holds
for ReleaseSmall images, as [esp-rtos.md](esp-rtos.md) and [esp32-h2-ble.md](esp32-h2-ble.md) state
for their own code.

A function that no image uses is never compiled, so it is never checked. The link-only image narrows
that gap for the scheduler on the C3, C6 and H2: it references a list of functions and the methods
of the listed types, and `--require` names them. Both lists are kept by hand, and a method
missing from both is not checked.

The C3 deep-sleep check is different. It is the target's `patch_elf` step, so it runs for every
application that opts in, in every optimization mode, before MicroZig packages the image. The
checker is in the port for that reason: a target handed to an application cannot run a tool from
outside its own package. A build that takes the raw ELF from the compile step bypasses the check.
The application's build must also call `configure_c3_deep_image` on the executable, which keeps the
relocations and symbols; without them packaging fails.

## Limits

The check assumes code that Zig and LLVM emitted from in-bounds Zig, and the pinned vendor
libraries. It does not see:

- a number in RAM data that points into RAM where no symbol is linked;
- an address supplied at run time, such as a callback the application registers. Radio code that
  takes one checks it itself or documents the requirement. The portable 802.15.4 driver with
  `ieee802154_enhanced` checks its notify callback at registration
  ([esp-openthread.md](esp-openthread.md) proposal 17, "No flash under the mask");
- an address built by shifts or arithmetic other than a `lui` or `auipc` pair;
- a pointer stored unaligned in packed data;
- an access past the end of the object a relocation names, or control falling through past the end
  of a function.

It proves where code is, not how long it runs. Timing budgets are measured on the chip.

## Prior art

- ESP-IDF marks functions `IRAM_ATTR` and moves library objects with linker fragments, and leaves
  the result to the author. The BLE callback placement follows its choices (named in
  `ble_ram_layout.zig`); the scheduler goes further, because here one timed operation serves both
  tasks and ISRs.
- `port/raspberrypi/rp2xxx/` places code that runs with XIP off in RAM sections by hand, with no
  check of the linked result.

## Shared patterns

- [ESP RTOS](esp-rtos.md): which scheduler functions must be in RAM, and how they are written so
  that the compiler puts nothing in flash.
- [ESP32-H2 BLE controller](esp32-h2-ble.md): the callbacks and tables the controller uses.
- [ESP radio stack](esp-radio.md) and [ESP32-C6 IEEE 802.15.4 coexistence](esp-ieee802154-coex.md):
  the vendor tables and the cache-off slots of paired images.
- [ESP USB Serial/JTAG logger](usb_serial_jtag_logger.md) and [ESP shared
  registers](esp-shared-registers.md): the budgeted sections.
- [ESP32-C3 deep sleep](esp32c3-sleep.md): the handoff and the retained section.

## Evidence

- Invariants 2 to 5: one small linked image for each `Case`, run by `test-ram-placement` and by the
  examples' `test` step. Each broken image has to fail with its named diagnostic; the clean ones
  have to pass. An ordinary build of the examples runs the image checks without these fixtures.
  Invariant 1 has no fixture: none is linked without relocations or symbols.
- The C3 policy: broken images from `c3_sleep_ram_fixture.zig`, run by `test-c3-sleep-ram` and by
  the examples' `test` step, which also checks an image that must pass.
- The fixtures for paired images run in `zig build test` of the port as well.

## Open questions

- Nothing reports an image that contains checked code but is not on the list (invariant 6).
- The C6, H2 and C3 address ranges are written in the checker. A port for another chip, such as the
  S31, has to add its own before the check can be used there.
