# Interrupt handling and ISR routing

Covers: core/src/interrupt.zig, core/src/microzig.zig, core/src/utilities.zig, core/src/cpus/cortex_m.zig, port/espressif/esp/src/cpus/esp_riscv.zig, port/espressif/esp/src/cpus/esp_riscv/esp32_c6.zig, port/espressif/esp/src/hal/interrupt_encoding.zig, port/espressif/esp/src/hal/rtos.zig, port/espressif/esp/src/hal/radio.zig, port/espressif/esp/src/hal/radio/, port/raspberrypi/rp2xxx/src/cpus/hazard3.zig, port/raspberrypi/rp2xxx/src/cpus/hazard3_irq_array.zig, port/wch/ch32v/src/cpus/main.zig, port/nordic/nrf5x/src/hal/usbd.zig, port/nordic/nrf5x/src/usb_test_microzig.zig, port/stmicro/stm32/src/hals/common/systick.zig, port/nordic/nrf5x/src/hal.zig, port/nordic/nrf5x/src/hal/radio/ble.zig, port/nordic/nrf5x/src/hal/radio/ble/, port/espressif/esp/src/hal/system/esp32_c3.zig, port/espressif/esp/src/hal/system/esp32_c6.zig

## Purpose

How an application installs interrupt handlers, how masking, priority and critical sections work,
and how a HAL driver whose vendor callback or vector has no context argument reaches its handle
(the singleton routing exception in [`ARCHITECTURE.md`](../../ARCHITECTURE.md)). It also lists the
ways drivers hand interrupt-time events to the foreground today, so a new driver picks one on
purpose. It does not cover RTOS scheduling (`hal/rtos.zig`) or the radio blobs' own tasks.

## Code map

- `core/src/microzig.zig:Options.interrupts`: the root file's `microzig_options.interrupts` fixes
  handlers at compile time; `overwrite_hal_interrupts` allows replacing a HAL vector.
- `core/src/utilities.zig:GenerateInterruptOptions`: one optional field per vector, typed by the
  CPU's handler type.
- `core/src/interrupt.zig`: the portable facade: `enable`/`disable` (comptime IRQ),
  `enable_interrupts`/`disable_interrupts`/`globally_enabled`, `enter_critical_section` →
  `CriticalSection.leave()` (restores the previous state, so sections nest), `Mutex`
  (HAL's `hal.mutex.Mutex`, else `CriticalSectionMutex`; `TestMutex` in host tests).
- `core/src/cpus/cortex_m.zig:generate_vector_table`: user handler, else
  `hal.default_interrupts`, else a panicking default; overriding a HAL vector is a compile error
  without `overwrite_hal_interrupts`. With a RAM vector table, `ram_vector_table` can be written at
  run time (`stm32/src/hals/common/systick.zig:init` installs SysTick that way). NVIC
  `set_priority` (`highest = 0`), `executing_isr()`. ARMv6-M accepts only word accesses to the
  priority registers (ARM DDI 0419 B3.4), so on Cortex-M0 and M0+ `set_priority` replaces one byte
  of a word in a critical section (`cortex_m/priority_word.zig`). Other cores store the byte.
- `port/espressif/esp/src/cpus/esp_riscv.zig`: ESP32-C3/C6 vectors are the CPU interrupt slots
  `interrupt1` to `interrupt31`; `map(source, slot)` routes a peripheral through the interrupt
  matrix. On the C6, IDs 3, 4 and 7 are local CLINT interrupts, not peripheral slots: `map` and
  `enable` panic for them (`esp_riscv/esp32_c6.zig:is_peripheral_interrupt`; C6 TRM v1.2 §1.6.2, as
  cited at `esp_riscv.zig:Interrupt`). Slot 29 is hard-coded by the HAL for BLE and for 802.15.4
  (without the coex scheduler, enabling both is a compile error); 30 (Wi-Fi) and 31 (RTOS) are the
  defaults of the `radio` and `rtos` HAL options. `Status.is_set` demuxes a shared slot,
  `set_priority` (`zero` masks, `lowest = 1`, `highest = 15`) plus a threshold; `_handle_interrupt`
  nests by raising the threshold. HAL vectors are not merged: the app installs the HAL's handler,
  and `expect_handler` checks it at compile time where a HAL calls it (`rtos.zig`, `radio.zig`,
  `radio/bluetooth.zig`). One exception: with the LP companion enabled, `_vector_table` installs
  the companion's handler in slot 31 itself and makes an app handler there a compile error.
  The [USB Serial/JTAG logger](usb_serial_jtag_logger.md#modes) installs its service handler
  in the configured HAL slot, shared by the USJ source and a FROM_CPU software interrupt. An
  application handler or the LP companion in the same slot is a compile error. The ESP startup
  tests link the vector table for C3, C6 and H2 with the HAL disabled and with a minimal
  replacement HAL that omits USB Serial/JTAG.
  On CLIC chips (ESP32-S31, later ESP32-P4), `highest` is 7, the hardware nests by level, and
  `mtvt` holds the slot stubs ([ESP CLIC design](esp-clic.md)).
- ESP FROM_CPU software interrupts (`hal/system.zig:CPU_Interrupt`, four per chip) are raised by
  `set_pending(true)` and stay asserted until software clears them (C3 TRM v1.4 §16.3.3, register
  16.13; the C6 and H2 documents describe the register only as R/W). Users: the RTOS dispatch
  (`rtos.Options.cpu_interrupt`, default `.cpu_interrupt_0`), the H2 portable HAL's PHY
  scheduler on that same source, the portable 802.15.4 wake (`esp_ieee802154_portable.wake`, chosen by the image) and the USB
  Serial/JTAG logger's pend (`usb_serial_jtag_log_pend`, default `.cpu_interrupt_3`). A
  collision is a compile error. Public `rtos.init` also checks the logger's reservation when
  automatic RTOS startup is disabled.
- `port/raspberrypi/rp2xxx/src/cpus/hazard3.zig`: peripheral IRQs use core `Handler`; exceptions
  and core interrupts use Hazard3's own `InterruptHandler`. Enable, pending, force and priority
  state live in Hazard3's windowed CSR arrays; `hazard3_irq_array.zig` maps an IRQ number to its
  window and field (one bit per IRQ in `MEIEA`/`MEIPA`/`MEIFA`, a 4-bit priority per IRQ in
  `MEIPRA`; RP2350 datasheet 3.8.6.1). `set_priority` clears the field and then sets it,
  as the pico-sdk's `irq_set_priority` does.
- `port/wch/ch32v/src/cpus/main.zig`: a bare function-pointer handler; merges
  `default_interrupts` like Cortex-M.

In an [nRF52840 coexistence image](nrf-ble-ieee802154-coex.md), MPSL owns the RADIO
vector at priority 0 and forwards events during the IEEE 802.15.4 timeslot. TIMER3
belongs to the driver and runs at priority 1. Driver sections use BASEPRI to mask
priority 1 and below, with the RADIO NVIC line masked only while the driver owns the slot.
Applications use priorities 2–7.

## Invariants

- Handlers are chosen at compile time, with two run-time routes: the Cortex-M RAM vector table,
  and vendor blob callback tables (ESP Wi-Fi `osi.set_isr`, BLE `intr_alloc`). A HAL that writes a
  vector at run time documents it at the write.
- A critical section is `const cs = enter_critical_section(); defer cs.leave();` with nothing
  between ([`NO_SLOP.md`](../../NO_SLOP.md) §2.3).
- ESP C3/C6/H2 critical sections restore the previous interrupt state and can be nested. They
  clear `mstatus.MIE` (`interrupt.zig:enter_critical_section` →
  `esp_riscv.zig:interrupt.disable_interrupts`), masking every interrupt on the HP hart.
  `esp_riscv.zig:_handle_interrupt` re-enables `MIE` with a raised threshold before calling a
  handler below priority 15, so a handler body that must not be preempted takes its own critical
  section. On CLIC chips it re-enables `MIE` at every level and writes no threshold; the hardware
  masks levels up to the running one ([ESP CLIC design](esp-clic.md)).
  The [ESP shared register design](esp-shared-registers.md) lists the register transactions
  and the spans where callers must keep interrupts masked.
- The [USB Serial/JTAG service body](usb_serial_jtag_logger.md#service-mode-contexts) runs at
  the same lowest priority as ESP RTOS dispatch. A higher-priority handler can preempt it
  outside its short global sections. A publisher pends the software source after its stores,
  and the handler acknowledges the source before sampling the published state.
- An image can instrument selected sections through `critical_sections(site)`. Hooks
  can use an enum-indexed site (`record_site`) or the legacy return-address form (`record`).
  For an indexed site the core samples after masking and records the elapsed cycles before
  restoring interrupts, so the reading excludes the mask and restore instructions and the
  recording overhead. The legacy form samples before masking and records after restoring.
- A HAL that owns a vector declares it: `hal.default_interrupts` on Cortex-M and WCH installs the
  HAL's handler (and an app override is a compile error); `expect_handler` on ESP makes a missing
  app handler a compile error. Exceptions today: ESP 802.15.4 checks its ACK handler in
  `validate_config` and returns `error.MissingAckInterrupt` at run time, only with enhanced ACK;
  stm32 `systick.zig:init` writes SysTick at run time and checks the flash-table case only with a
  `std.debug.assert`, which ReleaseFast and ReleaseSmall builds do not check. New HAL code uses a
  compile-time mechanism.
- Singleton routing, for new drivers: one `var owner: ?*Handle = null`, set under a critical
  section at init; a second owner is rejected; a routed ISR or callback drops events when there
  is no owner. Clear `owner` under a critical section and keep old completions from reaching a
  new owner. The caller-owned handle holds operation state.
  nRF BLE holds its owner for the boot and resets if a routed interrupt or callback finds no owner.
  ESP BLE uses an `active` pointer. Wi-Fi also has adapter hooks in `radio/osi.zig`
  (`gpa`, `wifi_interrupt_handler`).
- The application must never assign priority 0 to any interrupt in an nRF BLE image.
  See the [nRF BLE interrupt rules](nrf-ble.md#interrupts).

## Prior art: singleton routing

| Driver | Routing pointer | Second owner | Teardown with work in flight |
| --- | --- | --- | --- |
| [ESP Wi-Fi](esp-wifi-handle.md) `radio/wifi.zig` | `owner: ?*Wifi` | `AlreadyInitialized` | Connect-drain `Timeout` or a cleanup error keeps the current owner. Success clears it before unlocking. A waiter rechecks ownership before cleanup and can return `WifiNotInitialized`. |
| ESP-NOW `radio/espnow_session.zig` | `owner: ?*Session` | `AlreadyInitialized` | `Busy` while a send completion is outstanding. Otherwise clears the pointer before `esp_now_deinit` and restores it on error. |
| ESP 802.15.4 `radio/ieee802154.zig` | `owner: ?*Radio` | `AlreadyInitialized` | no refusal: stops the MAC synchronously (operations are synchronous); `WouldBlock` from a coex callback; silent for a non-owner |
| ESP BLE `radio/bluetooth.zig` | `active: ?*Controller` | `AlreadyStarted` | none: one controller per boot |
| [nRF BLE](nrf-ble.md) `hal/radio/ble.zig` | `owner: ?*Ble` | `AlreadyInitialized` | Held for the boot. `Ble.init` sets the pointer before any BLE interrupt line is enabled. |

ESP-NOW is the reference for a driver with asynchronous completions: read its `deinit` and the
test "delayed completion prevents teardown and reuse until the old send completes" before writing
a new one.

## Prior art: interrupt-time events to the foreground

| Pattern | Where | Use when |
| --- | --- | --- |
| Fixed ring in the handle, foreground polls | ESP-NOW `radio/espnow_state.zig` | bare metal, no RTOS, bounded backlog |
| Mostly polled: the foreground poll services hardware events itself under a critical section; the ISR runs only for enhanced-ACK turnaround and posts to atomics (`pending_events`, `ack_failed`) | ESP 802.15.4 `radio/ieee802154.zig` (`Rx_IO.poll`, `interrupt_handler`); the poll loops in `radio/ieee802154_rx.zig`, `radio/ieee802154_tx.zig` | operations short enough to block on |
| RTOS queue, `put_one_from_isr` + yield | ESP BLE `radio/bluetooth.zig` | RTOS present; consumer blocks |
| IRQ only as a wakeup; all work in foreground `poll` | nrf5x `hal/usbd.zig` | complex state better kept out of the ISR |
| SWI5 coalesces notifications into a pending flag. Foreground `Ble.service` clears the flag and runs MPSL low-priority work. | nRF BLE `hal/radio/ble.zig` | Vendor interrupt signals foreground work. |
| RNG IRQ fills a ring in the handle. At capacity it drops the incoming byte and stops the RNG. Foreground draws drain the ring and restart the RNG. | nRF BLE `hal/radio/ble/entropy.zig` | The controller and pairing provider draw entropy in foreground. |
| Direct callbacks in the posting task | ESP Wi-Fi `radio/wifi.zig` | the Wi-Fi task was observed posting station events. Schedule teardown from an application task after the callback returns. |
| Producers append to a ring and pend a software interrupt; one body, run to completion only in the lowest-priority handler, owns logger latch, enable and FIFO operations while service owns TX; other contexts defer requests to it, and critical sections cover only the state they share | ESP [USB Serial/JTAG logger](usb_serial_jtag_logger.md#service-mode) | foreground producers and an interrupt would otherwise share ownership of the hardware; progress is needed with no foreground call |

The ESP-NOW ring drops the newest frame and counts it. The ESP BLE queue latches an overflow
error. A new queue states its overflow policy too.

## Prior art: host tests that inject interrupts

- ESP-NOW: `radio/espnow_test_backend.zig` replaces the blob and calls the captured callbacks
  directly; the late-completion case is the test in `radio/espnow_session.zig` that calls
  `Driver(mock).send_callback` after `deinit`.
- ESP 802.15.4: `Mock`/`Test_IO` in `radio/ieee802154_rx.zig` and `radio/ieee802154_tx.zig` script
  event sequences and a fake clock; the ISR body `service_events` itself has no host test.
- nrf5x USB: `port/nordic/nrf5x/src/usb_test_microzig.zig` fakes the CPU interrupt API and a USBD
  register block; tests set event registers and call `poll`.
- ESP coex: `radio/test_coex_host.zig` is the fake `microzig` of the `coex-callback-test`
  executable; it makes `mscratch` read non-zero (so `rtos.in_isr()` is true) and makes
  `enter_critical_section` unreachable, so a probed path that takes one traps.

- ESP USB Serial/JTAG: `usb_serial_jtag/test_host.zig` models latches that set while disabled
  and the software pend. It dispatches the handler when an enabled latch or the pend is
  deliverable and can run a synchronous caller between handler entry and its critical section.
  It can also preempt a producer and inject a reset during a FIFO transaction.

## Evidence

- C6 CLINT IDs excluded from the peripheral mask that `map` and `enable` check:
  `esp_riscv/esp32_c6.zig`, test "C6 matrix interrupts exclude all four CLINT IDs". No test covers
  the panic wiring in `map` and `enable` itself.
- ESP-NOW teardown refuses `deinit` while a send completion is outstanding:
  `radio/espnow_session.zig`, test "delayed completion prevents teardown and reuse until the old
  send completes".
- ESP-NOW second owner rejected, and a callback after `deinit` reaches no owner:
  `radio/espnow_session.zig`, test "ownership, start requirement, init rollback, and late callback
  after deinit".
- No test protects the ESP 802.15.4 or BLE owner rules, or the Cortex-M `default_interrupts`
  override error; they rest on reading the code.

## Open questions

- Handler value shapes differ by CPU (core `extern union`; ESP `union(enum)` with a `*TrapFrame`
  argument; Hazard3's own union for core interrupts; WCH a bare function pointer), so
  `.interrupts = .{ .X = h }` is not portable.
- HAL-owned vectors: Cortex-M and WCH merge `default_interrupts`. ESP uses `expect_handler`
  for RTOS and radio, and installs the LP companion and USB Serial/JTAG logger handlers in
  `_vector_table`. Hazard3 consults neither. One convention would let drivers move between ports.
- The core facade has no `set_priority`, and `is_enabled` is a `@compileError` stub although the
  CPUs implement it; drivers call `microzig.cpu.interrupt` directly. Priority enums run in
  opposite directions (Cortex-M `highest = 0`, ESP and Hazard3 `highest = 15`).
- No portable "in ISR" query: `executing_isr()` on Cortex-M, `rtos.in_isr()` on ESP.
- Second-owner errors differ (`AlreadyInitialized`, `AlreadyStarted`).
- `radio/osi.zig:wifi_interrupt_handler` is an optional initialised to `undefined`, then tested
  with `if`.
