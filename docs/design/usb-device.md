# USB device stack

Covers: core/build.zig, core/src/microzig.zig, core/src/core/usb.zig, core/src/core/usb/, port/nordic/nrf5x/build.zig, port/nordic/nrf5x/src/hal.zig, port/nordic/nrf5x/src/hal/usbd.zig, port/nordic/nrf5x/src/hal/usbd/, port/nordic/nrf5x/src/usb_tests.zig, port/raspberrypi/rp2xxx/src/hal/usb.zig, port/raspberrypi/rp2xxx/src/hal/clocks/, port/wch/ch32v/build.zig, port/wch/ch32v/src/hals/clocks.zig, port/wch/ch32v/src/hals/time.zig, port/wch/ch32v/src/hals/usbd.zig, port/wch/ch32v/src/hals/irq_share.zig, port/wch/ch32v/src/linker/flash.ld, port/wch/ch32v/src/hals/usbfs.zig, port/wch/ch32v/src/hals/usbhs.zig, port/wch/ch32v/src/usb_tests.zig, port/microchip/samd21/src/hal/usb.zig, port/stmicro/stm32/src/hals/STM32F103/usb.zig, port/stmicro/stm32/src/hals/STM32F103/time.zig, port/stmicro/stm32/src/hals/STM32F103/usb_internals/, examples/stmicro/stm32/src/stm32f1xx/usb_cdc.zig, examples/stmicro/stm32/src/stm32f1xx/usb_hid.zig, port/espressif/esp/src/hal/usb_serial_jtag.zig, examples/nordic/nrf5x/src/cdc_console.zig, examples/nordic/nrf5x/src/usb_hid.zig, examples/raspberrypi/rp2xxx/src/pio_selftest/selftest.zig, examples/raspberrypi/rp2xxx/src/usb_cdc.zig, examples/wch/ch32v/src/usb_cdc.zig, port/nordic/nrf5x/src/hal/radio/ble.zig, port/nordic/nrf5x/src/hal/radio/ble/

## Purpose

Core builds descriptors and handles device requests. Classes receive interface requests and completions.

ESP USB-Serial-JTAG provides fixed-function FIFO I/O outside this stack (`port/espressif/esp/src/hal/usb_serial_jtag.zig:read`).
The logger built on it is described in [usb_serial_jtag_logger.md](usb_serial_jtag_logger.md).

## Code map

- `core/src/core/usb.zig:DeviceController` takes the port's `DeviceCapabilities` and one
  configuration. Ports dispatch `on_setup_req`, `on_buffer` and `on_bus_reset` from poll.
- `core/src/core/usb.zig:DeviceInterface.VTable` supplies packet I/O, endpoint control and address updates.
- `core/src/core/usb/configuration.zig:Configuration` binds descriptors to runtime handlers at compile time.
- `core/src/core/usb/types.zig:SetupPacket` defines the SETUP wire layout.

## Invariants

- **Configuration lifetime.** Zero deselects. Selecting the advertised value recreates its classes,
  even when it is already active. Other values stall without changing the active configuration.
  Use `ep_close_all` to retire endpoints and completions before replacement. For each class in turn,
  core opens OUT, initializes the runtime, then opens IN. Data endpoints open at DATA0.
- **Class lifetime.** Keep the port and controller at fixed addresses while classes borrow their storage.
  After poll, reacquire runtimes through `drivers()` and discard old state even if addresses match.
  The RP2xxx PIO self-test stops in-progress writes when polling retires the configuration.
  The RP2xxx and WCH CDC examples stop their writes when polling retires the configuration.
  WCH watches `ep_close_all` during the write. A SET_CONFIGURATION request that core rejects
  leaves the write running.
- **Nordic lifetime.** A poll that sees absent VBUS or a latched `POWER.EVENTS_USBREMOVED` retires
  the endpoint state and calls core's bus-reset callback. A latched removal wins even when VBUS is
  already present again (nRF52840 PS v1.8 §§5.3.2, 6.35.4). Poll checks the latch at entry and
  again before enabling USBD or connecting the pull-up. Leave the latch for poll to consume.
  If removal interrupts startup after USBD enable, poll requests disable and completes the
  startup errata workarounds, including when READY has latched but is still pending.
  After USBD finishes disabling, foreground polls keep the pull-up off for the USB 2.0
  disconnect interval before reattaching. The next pull-up can report a connection before
  the host selects a new configuration. Wait for `drivers()` to return a runtime before resuming I/O.
  The Nordic HID example clears its controller whenever `is_connected()` is false, VBUS loss
  included. `examples/nordic/nrf5x/src/cdc_console.zig:poll` rebuilds it only when the HAL stopped
  the function on its own while core still holds the configuration; VBUS loss reaches it as a bus
  reset (`on_bus_reset`), not as that stop. Detect replacement across polls with `get_configuration_generation()`.
- **Packet lifetime.** An open, healthy, idle IN endpoint must copy and accept the whole submission
  before returning when it fits within the endpoint's maximum packet size; it never takes only a
  prefix. Class drivers rely on this (`core/src/core/usb.zig:DeviceInterface`). Publish busy before submission. Use nonempty vectors with payload in the first write
  slice or `&.{""}` for a zero-length packet (ZLP). A zero return can mean acceptance or refusal.
- **Control lifetime.** A fresh SETUP replaces pending control data and address changes.
  Retire stale EP0 packets and completions before dispatch. See [EP0 stale arms](#ep0-stale-arms)
  for the hardware design and its open edges. Suspend has no portable class callback.
  Core sends a `runtime_serial` descriptor in place, so its bytes must not change.

To add a class, supply a `driver_info` factory returning `core/src/core/usb.zig:DriverInfo`.
Use the descriptor allocator within port limits, start with an interface or association,
and match `Runtime.handlers` names to endpoint descriptor fields. `Configuration` requires
`Runtime.init`, except from a class with non-void `Alloc` that declares
`Runtime.init_with_alloc`. With non-void `Alloc`, it passes a pointer to the storage to
`Runtime.init_with_alloc` if declared, or to `Runtime.init` otherwise. With void `Alloc`,
it calls `Runtime.init` without the pointer. In either initializer, rely only on your
own OUT endpoints being open. An optional IN-open callback can run before other IN endpoints
open or a later class's runtime exists.

Return null from `class_request` to refuse SETUP, an empty slice to accept, or a nonempty IN reply.
Keep replies stable until copied or abandoned. A class that consumes control-write payloads
declares both `class_data` and its length bound, `class_data_len` (one without the other is a
compile error). A class that ignores accepted payloads omits both; on a port with
`control_out_data`, core then drains the data before the status stage.
If a payload is required, reject invalid announced lengths at SETUP because zero bypasses
`class_data`. Validate the assembled payload before committing changes.

## Design tables

### Phases

| Phase | Core or class action | Port action |
| --- | --- | --- |
| EP0 SETUP | Core drops the previous transfer and dispatches the request. | Replace the old EP0 decision and recover from any STALL. |
| EP0 IN data | Core caps the reply at `wLength` and advances it on IN completions. | Take one packet per write and keep status OUT receivable after the last IN. |
| EP0 OUT data | Core listens, reads each packet, and collects or discards the data. | With `control_out_data` set, withhold each data OUT ACK until `ep_listen(.ep0, len)`. Deliver a capture only after a post-copy check finds no replacement SETUP or reset since the copy began, and retire it otherwise. Nordic's check is the one H15 qualified; the WCH ports contain their residual hardware edge with the [WCH control-write guard](#wch-control-write-guard). |
| EP0 status IN | Core requests status after acceptance and applies a pending address, including zero, in `on_ep0_status_in`, which the port calls once for a status IN completion it can prove belongs to the request. | For software SET_ADDRESS, send status at the old address and apply the new one when core calls `set_address`. |
| EP0 STALL | Core leaves a refused request unanswered. | After SETUP or data OUT, STALL if core neither listened nor replied, subject to hardware-owned SET_ADDRESS. |
| Data IN idle → armed → idle | The class marks busy before submitting and handles completion. | Release the buffer before notifying core. |
| Data OUT idle → listening → reported | The class keeps at most one listen outstanding per endpoint. | Keep the reported packet available until the read. |
| Boot keyboard IN idle or armed | With IN idle, a changed report can be armed immediately. An unchanged report waits for the configured idle interval. With IN armed, the class waits for completion. | Report IN completion after the host takes the packet. |

All portable ports supply `ep_close_all` and set `control_out_data`. Core refuses overruns and requests
status after data acceptance or discard. With the flag clear, the port handles data after SETUP.
Nordic and the WCH ports deliver a data-stage packet only when their post-copy check is clean and
retire it otherwise ([EP0 stale arms](#ep0-stale-arms)). On WCH that check contains the hardware
edge rather than closing it ([WCH control-write guard](#wch-control-write-guard)). SAMD21 delivers
one only if no newer SETUP or reset shows after the copy, and leaves that to the next pass
([SAMD21](samd21-usb.md#ep0)).

Core uses `ep_writev` with `&.{""}` for status and when a reply short of `wLength` ends on a full packet.
Interpret the write by phase and start software EP0 at DATA1 after SETUP (USB 2.0 §5.5.5, as
cited at `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.poll`).

### Ownership

| State | Owner | Handoff |
| --- | --- | --- |
| Class runtime and `driver_alloc` | Core | `Configuration.init` lends stable allocation storage through the configured lifetime. |
| EP0 payload | IN reply provider and core | Core borrows the reply through its last copy or abandonment, and lends assembled OUT data for one callback. |
| Class data and readiness | Class | Readiness authorizes a packet operation and lasts only within the current configuration. |
| Armed IN or OUT storage | Port hardware | Establish completion or withdrawal before reusing storage. See [Open questions](#open-questions) for RP2040 B0/B1. |
| Completed OUT packet | Port | The class copies it with `ep_readv` before rearming. |
| Unread HID output report | HID runtime | Each valid interrupt OUT or control data callback replaces it. The foreground consumes it after polling. |
| Partial HID interrupt OUT report | HID runtime | The foreground OUT callback assembles it in a buffer separate from the published report. Runtime retirement abandons it. |
| Boot protocol, idle rate and report state | HID runtime | The controller's SETUP, data and completion callbacks and the application's calls are serialized by foreground poll. These fields are reset with the runtime. |
| STM32F103 CDC echo bytes | The ISR queues bytes and the foreground dequeues them with interrupts masked. | The reset callback empties the FIFO and advances the reset generation. Foreground checks the generation under interrupt masking while dequeuing and again when arming IN. |

### Events × phases

| Event | Unconfigured | EP0 active or stalled | Data endpoints active |
| --- | --- | --- | --- |
| SETUP | Core can serve device requests. | The port replaces the transfer before dispatch. | Selecting a configuration retires the old endpoints. |
| IN completion | EP0 completions still run. | Advance IN data or commit the pending address. | Report completion against the current endpoint and direction. |
| OUT arrival | Core drops data-endpoint callbacks. | Expose one listened-for packet to `ep_readv` during `on_buffer(.out(.ep0))` or consume status OUT locally. | Report one packet per listen. |
| Bus reset | The port handles the hardware reset and reports it to core. | Core abandons data and pending address. | Core drops the runtime after calling the port's endpoint retirement hook if supplied. |
| Boot keyboard IN completion | Data-endpoint callbacks are dropped. | EP0 continues independently. | A complete input report starts a new idle interval and applies a late SET_IDLE. A partial submission only releases IN. |
| HID output report | No class receives it. | A HAL with `control_out_data` hands a valid SET_REPORT(Output) payload to the class, which publishes the report before status. An abandoned or short data stage publishes nothing. With the flag clear, core requests status at SETUP and the payload is discarded without updating the report. | Interrupt OUT reads and rearms in its callback on either HAL. A short packet or the descriptor-derived length ends the report. Only a complete report replaces any unread output from either pipe. |
| Nordic VBUS loss | Poll consumes the removal event and returns to detached. After complete disable, poll holds the pull-up off for the disconnect interval. Reattachment also requires USBD READY and regulator readiness (nRF52840 PS v1.8 §§6.35.4, 6.35.13.41). | Poll forgets the transfer and calls core's bus-reset callback. | Poll retires endpoints, clears the halt, open and isochronous bits, and advances the generation before notifying core. |

USBFS acknowledges reset and discards co-latched packet events before the controller callback.
A reset latched during the callback takes priority in the next snapshot.

USBHS acknowledges reset and discards co-latched packet events before the controller callback.
A reset latched during the callback takes priority in the next snapshot.

USBFS and USBHS leave EP0 OUT able to ACK a retried control-read status packet and discard the duplicate using the receive-toggle match flag.

### Entry points × phases

| Call | Before an operation | During or after an operation |
| --- | --- | --- |
| `poll` | Initialize the port and follow its timing budget. | Dispatch in one context, serialized with class access. That is the foreground, unless the port's design document offers its USB interrupt instead ([SAMD21](samd21-usb.md#dispatch)). Then every "foreground" in this document that speaks of `poll` or a callback means that handler, and application code keeps the interrupt out while it calls the controller or a class. |
| `ep_writev` | On an open, idle data IN endpoint, keep the total vector length within its advertised maximum packet size. | Wait for completion before submitting another packet. RP2xxx checks buffer ownership before copying into DPRAM. |
| `ep_listen` / `ep_readv` | Listen on an open OUT endpoint with no outstanding listen. | Read once with capacity for the whole packet, before relistening or requesting EP0 status. |
| `ep_close_all` / `ep_open` | Retire the old endpoints before opening replacements. | Drop old completions before an endpoint number and direction can be reused. |
| Boot keyboard `send_report` | Pass the current report on each foreground poll. GET_REPORT reads this input even if it could not be queued. | Return false while IN is busy or an unchanged report is inhibited. A zero idle duration permits only changes after the first report. |
| HID `receive_report` / `receive_report_bytes` | Call from the foreground after polling. | Consume the latest unread valid report from either pipe. The typed call requires a matching wire length and leaves reports of other lengths pending for the byte-reading call. |
| Nordic `DeviceInterface` while detached or before poll processes READY | Calls return without register access, including from the detach notification (nRF52840 PS v1.8 §6.35.12). | Reads and writes return zero. The port rejects stall operations with `error.Unavailable`. |
| STM32F103 `EP_Control` | Match each `Config.endpoints` entry's `endpoint` and `ep_control` numbers so I/O uses the PMA entry assigned during init. | Wait for TX completion before reusing armed PMA because `write_buffer`, `USB_send` and `ZLP` lack busy checks. |
| STM32F103 endpoint buffers | Pass known descriptor maxima in `rx_max_packet_size` and `tx_max_packet_size`. Each active interrupt direction requires a positive declaration. With no declaration, control uses the largest legal maximum that fits both allocations, and bulk uses the largest legal maximum that fits each direction. The PMA layout supports single-buffered endpoints. | Init and runtime I/O require a packet buffer before enabling RX or TX. A zero allocation can represent an unused direction on a non-control endpoint. |
| STM32F103 `USB_read` | Keep the caller-provided `Config.RX_buffer` alive while USB uses it. | The call rearms RX after a successful read or after discarding an oversized packet and returning `RecvBufferOVF`. Consume or copy borrowed bytes before the next read replaces them. |

### Timing budget

| Path | Requirement or bound |
| --- | --- |
| RP2xxx startup and poll | When supplying a custom clock configuration, enable `clk_usb` before `Polled.init` by applying the USB generator settings in `port/raspberrypi/rp2xxx/src/hal/clocks/rp2040.zig:config.Global` or `port/raspberrypi/rp2xxx/src/hal/clocks/rp2350.zig:config.Global`. Keep foreground polls less than 10 ms apart, the interval `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.poll` assumes when servicing reset after packet events. |
| Nordic startup and power | Start HFXO before polling and keep it running (nRF52840 PS v1.1 §6.35.7.1, as cited at `port/nordic/nrf5x/src/hal/usbd.zig:USBD`). Keep the HAL's time RTC running: RTC0, as started by default HAL initialization, or RTC1 in a BLE image, which `Ble.init` starts. Poll requires that RTC to advance before the first enable and after detach to enforce the disconnect interval. In BLE images, initialize MPSL with `Ble.init` before `USBD.init()`. The crystal request depends on MPSL, so it can proceed before `Ble.enable` or after an enable failure that leaves MPSL running. `USBD.init()` requests HFXO through `hal.ble.hfclk_request()` and holds it for the driver's lifetime. The first request polls for the crystal while servicing MPSL. It checks the deadline between service calls and lets the call in progress finish, including any entropy wait in `rand_poll`. `USBD.init()` returns `error.HfclkUnavailable` if MPSL has yet to start, the request fails, a crystal status query fails, or the wait expires. In images without BLE, the application starts HFXO. Poll regularly in foreground even without a USBD IRQ so attachment and detachment can advance. |
| RP2xxx withdrawal | `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.withdraw_buffer` panics if its abort wait expires. See [Open questions](#open-questions) for RP2040 B0/B1. |
| WCH startup | Configure and enable the chosen USB peripheral clock before `Polled.init` using `enable_usbd_clock`, `enable_usbfs_clock` or `enable_usbhs_clock` in `port/wch/ch32v/src/hals/clocks.zig`. Startup must establish usable HAL time before `Polled.init` ([ch32v-startup.md](ch32v-startup.md)): USBD's delays and the controlled-detach hold of USBD, USBFS and USBHS (`port/wch/ch32v/src/hals/usb_detach.zig`) read it. |
| STM32F103 startup | Configure and enable the USB clock and start HAL time before `usb_init` or `usb_runtime_init`, as both examples do with `time.init_timer(.TIM2)`. A positive startup delay cannot expire while `port/stmicro/stm32/src/hals/STM32F103/time.zig:get_time_since_boot` returns zero for an uninitialized source. Provide the external D+ pull-up required by both STM32F103 examples. |
| SAMD21 startup and poll | Build with the clock choice `.dfll48m_usb` and start HAL time through `hal.init` before `Polled.init`. `init`, `stop` and the restart after a fault block for the detach interval. The gap between two polls follows the bounds below with either dispatch ([samd21-usb.md](samd21-usb.md#timing-budget)). |
| Nordic DMA and wake | `port/nordic/nrf5x/src/hal/usbd.zig:USBD` bounds wake and EasyDMA waits in iterations. An EasyDMA timeout quarantines the instance and resets the system where it is detected (`quarantine`). |
| Boot keyboard idle rate | HID 1.11 §7.2.4 uses 4 ms steps up to 1,020 ms and recommends 500 ms at initialization. The driver measures from foreground IN completion dispatch using the HAL monotonic clock or the configured `clock_us` callback. Dispatch latency contributes to the interval observed on the bus. Service the input path each poll. |
| Nordic EP0 tasks and callbacks | Poll owns the control transfer. Read reset, SETUP, then reset again before issuing a task or publishing the result. Check the OUT result again after EasyDMA returns and restores the IRQ, before marking the packet available to core. A superseded action leaves the event for poll. A task already issued retains DMA ownership through END. Each stage task and EP0 IN load is confirmed under PRIMASK for `ep0_confirm_cycles` (EP0 IN: through ENDEPIN[0], masked for at most `ep0_dma_masked_cycles`); see [Nordic EP0 action racing a new SETUP](#nordic-ep0-action-racing-a-new-setup). |

### Spec rules

| Clause and code citation | Rule |
| --- | --- |
| USB 2.0 §5.5.5 in `core/src/core/usb.zig:DeviceController.on_setup_req` | A new SETUP ends the old transfer. |
| RM0008 Rev 21 §§23.4.2 and 23.5.2 in STM32F103 `usb_ll.usb_handler` | Discard a co-latched old EP0 IN completion before dispatching SETUP. |
| [RM0008 Rev 21 §23.5.3, Table 177](https://www.st.com/resource/en/reference_manual/rm0008-stm32f101xx-stm32f102xx-stm32f103xx-stm32f105xx-and-stm32f107xx-advanced-armbased-32bit-mcus-stmicroelectronics.pdf) | Program the RX count to match the PMA allocation. A 64-byte allocation uses `BL_SIZE=1` and `NUM_BLOCK=1`. |
| USB 2.0 §§5.5.3, 5.7.3, 5.8.3 and 9.3 in STM32F103 `usb_ll` | Check declared full-speed packet sizes and allocated capacity before arming an endpoint. Control RX must accommodate an eight-byte SETUP. |
| USB 2.0 §5.5.3 and §8.5.3 in `core/src/core/usb.zig:DeviceController` | End data on a short packet or at the requested length. |
| USB 2.0 §9.2.7 and §8.5.3.4 in the header of `core/src/core/usb/ControlRequest.zig` | Stall an unsupported control request. |
| USB 2.0 §9.4.6 in `core/src/core/usb.zig:DeviceController` | Software SET_ADDRESS requires an OUT request with zero index, zero length, and a seven-bit address. Apply the address on status IN completion. |
| USB 2.0 §9.4.2, §9.4.7 and §9.1.1.5 in `core/src/core/usb.zig:DeviceController` | GET_CONFIGURATION returns the selected descriptor's value or zero. SET_CONFIGURATION accepts zero and the advertised value. The port reopens data endpoints at DATA0 on each selection. |
| USB 2.0 §5.8.3 in `port/wch/ch32v/src/hals/usbhs.zig:Polled.device_capabilities` | Report 64 bytes for bulk endpoints in full-speed mode and 512 bytes when high speed is selected. |
| USB 2.0 §§5.8.3 and 9.6.2 in `core/src/core/usb.zig:DeviceController.get_descriptor` | Return a device qualifier only if the port's `max_packet_size` is above 64 bytes, which means high speed. A full-speed device refuses the request with a stall. |
| USB 2.0 §5.8.3 in `core/src/core/usb/drivers/CDC.zig:Runtime` | CDC uses a ZLP when a full bulk packet completes and no further data has been queued. |
| [HID 1.11](https://www.usb.org/sites/default/files/hid1_11.pdf) §§7.2.1–7.2.6 and Appendices B.1 and F | The built-in boot keyboard starts in report protocol and uses the same input and LED layout in both protocols. It supports protocol and idle readback, unnumbered input/output report reads, and complete one-byte LED writes. |
| HID 1.11 §§6.2.2, 7.2.2, 8.1 and Appendix G in `core/src/core/usb/drivers/HID.zig:Runtime` | A HID interface with an output report accepts SET_REPORT(Output) even when interrupt OUT is present. Setup must name an advertised Output report and give its exact wire length, including the ID byte for numbered reports. A delivered payload must carry the requested ID. |
| USB 2.0 §7.1.7.3 and Table 7-13 in `port/nordic/nrf5x/src/hal/usbd.zig:USBD.poll` | Keep the pull-up off after VBUS-loss retirement long enough for downstream disconnect detection. |
| nRF52840 PS v1.8 §§6.35.6, 6.35.9, 6.35.13.1, 6.35.13.5–7 and 6.35.13.19 | SETUP replaces the control request. The software arms the appropriate stage after reading SETUP. STARTEPIN captures the previously prepared IN buffer address and length. |

### Consumer trace

| Port | Context | Controller-specific handoff |
| --- | --- | --- |
| `port/nordic/nrf5x/src/hal/usbd.zig:USBD.poll` | For IRQ wakeups, configure peripheral interrupt sources and explicitly enable the NVIC USBD line that init masks. Mask the line in the handler and signal foreground to poll before re-enabling it. | Foreground polling works without IRQs and is required for VBUS changes even with wakeups. OUT listen gates notification and can pend the IRQ for a waiting packet. |
| `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.poll` | Follow the foreground polling interval above. | Withdraw both EP0 buffers at SETUP and service reset after packet events. A longer poll gap can let an earlier reset erase a later SETUP's state. |
| `port/wch/ch32v/src/hals/usbd.zig:Polled.handle_out` | Foreground via `poll(false, controller)`; the EP0 gate service, from vector 36 through `irq_share.dispatch`, types EP0 BULK at a listened latch, clears an unlistened EP0 OUT latch with a record for the poll, and moves other CTR bits into pending sets, and calls nothing in core. | Copy an EP0 OUT data packet from PMA into port RAM while its CTR_RX is held and gated, hand it to core only after the intake's watch, and release the hold after core's answer and the pre-release check ([WCH control-write guard](#wch-control-write-guard), [WCH PMA SETUP slot against a merged data stage](#wch-pma-setup-slot-against-a-merged-data-stage)). |
| `port/wch/ch32v/src/hals/usbfs.zig:Polled.ep_writev` | Keep the CPU IRQ disabled and call `poll(false, controller)`. | Arm status OUT at DATA1 when writing control IN and preserve it across each IN completion. |
| `port/wch/ch32v/src/hals/usbhs.zig:Polled.poll` | Keep the CPU IRQ disabled and call `poll(false, controller)`. | Copy the SETUP packet out of DMA before calling core. Acknowledge SETUP_ACT before the callback and keep any co-latched TRANSFER busy through reply publication. |
| `port/microchip/samd21/src/hal/usb.zig:Device.poll` | Foreground, or the USB interrupt handler with `.dispatch = .interrupt`. Then the application calls the controller or a class only with that interrupt disabled ([dispatch](samd21-usb.md#dispatch)). | Copy the SETUP before clearing RXSTP, which keeps the next one out of the buffer. Serve a reset before packets. Open the OUT banks that were listened for during a SETUP dispatch only after it. |
| `port/stmicro/stm32/src/hals/STM32F103/usb_internals/usb_ll.zig:usb_handler` | Install this handler on `USB_LP_CAN1_RX0` before USB init and serialize foreground calls with its callbacks. | With `port/stmicro/stm32/src/hals/STM32F103/usb.zig:usb_ll`, the app owns EP0 sequencing and address timing and must discard the old transfer's state at each SETUP. On reset, clear application configuration and pending control state and release transfer waiters. A custom `Config.reset_callback` must also restore address zero and reset endpoints or call `port/stmicro/stm32/src/hals/STM32F103/usb_internals/usb_ll.zig:default_reset_handler`. |

USBHS shares one EP0 DMA buffer between RX and TX. SETUP_ACT can latch without the TRANSFER busy
interlock (CH32FV2x_V3x RM v2.5 §22.2.1.1 and §22.2.1.8–9). The HAL holds ordinary EP0 OUT at NAK
across the TRANSFER clear write, including through the reset callback when retiring a reset
snapshot. It restores the previous RX response only if SETUP_ACT is clear. A pending SETUP keeps
ordinary OUT at NAK until the request is dispatched and the controller listens for its data.

SETUP_ACT and the EP0 RX response are separate registers (CH32FV2x_V3x RM v2.5 §22.2.1.8 and
§22.2.2.10). Without a held TRANSFER, a SETUP can latch after the pre-arm flag read and before
the RX ACK write. The ACK can be visible to the SIE until the post-write check detects the SETUP
and restores NAK. In that interval an OUT for the replacement request can be accepted before
dispatch and overwrite the shared SETUP buffer.

A replacement SETUP detected during reply preparation leaves the old reply unarmed.
A nonempty reply copy can corrupt the replacement SETUP bytes, so the HAL discards them and the host
can send a fresh SETUP. A zero-length reply leaves the replacement SETUP intact. A new SETUP can still
latch between the final SETUP_ACT check and the separate TX arm write.

When polling SETUP_ACT, USBHS retires a co-latched EP0 transaction and leaves data endpoint
completions pending
for normal TRANSFER handling while their endpoint ownership persists. If the SETUP callback closes
or reopens the completed endpoint direction, USBHS retires that completion after the callback so
it cannot reach the new owner. USBFS dispatches SETUP from TRANSFER to EP0 using the token bits in
R8_USB_INT_ST and holds that interlock through reply publication. Only IN and OUT use the reported
endpoint number (CH32FV2x_V3x RM §23.2.1.6 and §23.2.2, WCH EVT USBFS device handler).

For USBHS bulk and interrupt OUT, `ep_listen` saves the expected DATA PID before arming RX.
With automatic toggling enabled, an accepted packet advances the endpoint toggle. The HAL uses
that advance to identify a completed packet because a follow-up OUT NAKed by INT_BUSY can
replace TOG_OK while the earlier DMA packet is still pending. An unchanged toggle leaves the
listen armed. On completion the HAL preserves the new toggle, sets NAK before handing off the
packet, and releases TRANSFER after the callback. Reopening the endpoint starts at DATA0.
See CH32FV2x_V3x RM §22.2.1.1, §22.2.1.8–10 and §22.2.2.10, and
[TinyUSB's USBHS interrupt handler notes](https://github.com/hathach/tinyusb/blob/master/src/portable/wch/usbhs_v1/dcd_wch_usbhs_v1.c#L403-L411).

Nordic's `port/nordic/nrf5x/src/hal/usbd/ep0.zig:Control` starts read status after the last IN completion.
Hardware handles SET_ADDRESS and its status (nRF52840 PS v1.1 §6.35.9, as cited there). RP2xxx and WCH filter status OUT via `core/src/core/usb/ControlRequest.zig:out_packet`.

| Class | OUT and IN readiness | Interface requests |
| --- | --- | --- |
| `core/src/core/usb/drivers/CDC.zig:Runtime` | Init listens and starts IN ready. A terminating ZLP holds IN busy until completion. | SET_LINE_CODING requires seven bytes at SETUP and validates the delivered length in `class_data`. SET_CONTROL_LINE_STATE records DTR from bit 0 of wValue. |
| `core/src/core/usb/drivers/HID.zig:Runtime` | Init listens and starts IN ready. The driver reads at device packet capacity, rearms OUT after each read and publishes only complete reports of the advertised wire length. | Serves HID and report descriptors and accepts SET_REPORT(Output). Control output reaches `receive_report` on HALs with `control_out_data`. |
| `core/src/core/usb/drivers/HID.zig:Runtime.send_report` | A refused nonempty write leaves IN ready. An accepted packet holds IN busy through completion, and `send_report` succeeds only when all report bytes were queued. | |
| `core/src/core/usb/drivers/EchoExample.zig:Runtime` | Init listens and starts IN ready. The OUT handler reads into the allocated packet buffer and rearms at the advertised packet size. It echoes when IN is ready. | Accepts interface requests without a data hook. |
| `port/raspberrypi/rp2xxx/src/hal/usb.zig:ResetDriver` | Interface only. | Request 0x01 enters BOOTSEL with the selected activity GPIO and interface disable mask (RP2040 datasheet §2.8.3.1.5, RP2350 datasheet §5.4.8.24). A class/interface OUT request 0x02 with no data arms an EP0 IN status packet. The vendor/interface form is also accepted for compatibility. Completing the status packet triggers the normal flash boot path (RP2040 datasheet §2.8.1.1–2.8.1.2 and §4.7 WATCHDOG CTRL, RP2350 datasheet §5.4.8.24). |

CDC starts each configuration with DTR low, in the Initial session phase. `session()` returns
the phase, the DTR level, the session generation and whether transmit is idle (no data packet,
terminating ZLP or class-buffered bytes outstanding); [CDC ACM terminal
sessions](#cdc-acm-terminal-sessions) defines them. Core's
`DeviceController.get_configuration_generation()` tracks configuration replacement. Suspend and
resume preserve the session.

The top-level reset class works with every RP2xxx `Polled(config)` configuration, including
wrapped device interfaces. `Polled.init` registers the single USBCTRL flash-reset hook. Pass
the controller used for polling to `deinit(controller)`. Polling and teardown ignore handles
from retired USBCTRL acquisitions. Teardown first checks for a completed
flash-reset status packet and commits the reboot if completion ownership is clear. Otherwise it cancels any
pending flash reset, clears the hook, and calls the controller's bus-reset path while USBCTRL
is still accessible. It resets USBCTRL after the software configuration is retired. After reinit,
`drivers()` returns null until the host selects a configuration again. After an attached session,
`deinit` holds the pull-up off for 2 ms before returning so an immediate reinit still exposes the
detach (USB 2.0 §7.1.7.3). Initialize, poll, and deinitialize USBCTRL from the same foreground
context. The class accepts a flash reset only during SETUP dispatch by the registered controller.

RP2xxx's `get_configuration_generation()` advances when an active configuration is retired,
including on reselection, bus reset, or teardown. Its value persists across USBCTRL reinit so a
borrow from the old configuration stays invalid after reconnect.

The Pico SDK reset interface uses a watchdog delay to leave time for EP0 status. MicroZig checks
`SIE_STATUS.SETUP_REC` and `BUS_RESET` immediately before and after making the status buffer
AVAILABLE. It commits only when the controller reports EP0 IN completion, releases the buffer,
and neither event is latched. A replacement SETUP or reset before completion is confirmed
cancels the reboot and withdraws any armed flash status packet. When a stale completion
prevents arming and the request is still current, EP0 returns STALL. On RP2040 B0/B1, EP0 stalls
both flash request forms before arming status because the port cannot use EP_ABORT to establish
completion ownership (RP2040 datasheet §4.1.4 and erratum RP2040-E2). The application owns
the watchdog until completion is confirmed. [Pico SDK flash reset](https://github.com/raspberrypi/pico-sdk/blob/2.3.0/src/rp2_common/pico_usb_reset/usb_reset.c#L110-L114)

BOOTSEL interprets `wValue` bit 7 as the polarity of the GPIO override selected by bit 8.
On RP2350 this sets `GPIO_PIN_ACTIVE_LOW` in the ROM BOOTSEL parameter
(RP2350 datasheet §5.4.8.24). [Pico SDK BOOTSEL reset](https://github.com/raspberrypi/pico-sdk/blob/2.3.0/src/rp2_common/pico_usb_reset/usb_reset.c#L95-L106)
RP2350A accepts GPIOs 0–29 and RP2350B accepts GPIOs 0–47 for the activity LED (RP2350 datasheet §3.1.3).
When Arm firmware requests a BOOTSEL activity LED on RP2350A A2, the ROM helper prefers RISC-V
BOOTSEL for the Pico SDK workaround to RP2350-E3. If the OTP critical flags disable RISC-V or
the ROM rejects the switch with `BOOTROM_ERROR_INVALID_STATE`, enter Arm BOOTSEL with no activity
GPIO override and keep the requested interface mask (RP2350 datasheet §§3.9, 5.4.8.17, 5.4.8.24).

The Nordic and RP2xxx `usb_hid.zig` examples both service input from their foreground poll loop
using the HAL clock and consume the LED byte through `receive_report`. Interrupt and control output
reports reach the same application call.
`receive_report` returns the supplied Zig output type when the pending report's wire length matches
its size. `receive_report_bytes` gives the complete wire report, including the ID byte for numbered
reports. Its slice is valid until the next valid output or the end of the configured lifetime.
Interrupt OUT uses the greater of the supplied output type's size and the longest advertised output
wire report, capped at the HAL's reported packet limit. Interrupt IN uses the supplied input type's
size, which must fit within that limit. HID 1.11 §8.4 allows a report to span multiple interrupt OUT
packets. The driver reads the report ID from the first packet for numbered reports and uses the
descriptor to determine the complete wire length. A short packet that ends the report before that
length, or a packet that exceeds the remaining length, drops the partial report. Configuration
replacement also drops any partial report. The controller lends HID an OUT scratch buffer sized
to the device's maximum packet capacity for the configured lifetime. A standalone HID initialized
through `Runtime.init` uses a full interrupt packet buffer on the stack while reading OUT.

Selecting the Boot subclass requires the keyboard interface protocol, the built-in keyboard
descriptor and wire sizes, and a monotonic clock. Unsupported class requests stall.
Both HID initializers take compile-time options and enforce the same Boot keyboard requirements
as descriptor construction. Callers may use their own report storage types with the built-in
descriptor bytes, provided their byte representation follows the descriptor and their input and
output sizes match the built-in keyboard's eight-byte input and one-byte LED report.

## Endpoint halt

USB 2.0 §9.4.5 gives every bulk and interrupt endpoint a Halt feature. The host sets and clears it
with SET_FEATURE and CLEAR_FEATURE(ENDPOINT_HALT) (§9.4.9, §9.4.1) and reads it with GET_STATUS. A
halted endpoint answers its tokens with STALL. A class may halt its own endpoint (a functional
stall, §8.4.5), and the host clears it.

**Halt preserves packet ownership.** Setting halt keeps armed packets and pending completions.
An IN packet submitted before or during halt stays armed and goes out after the clear as DATA0.
Clearing an OUT halt preserves pending completions by default. A class opts in to retiring
them on its OUT endpoints by providing `on_out_endpoint_reset`. For those endpoints the HAL
keeps the outstanding listen armed for the first packet after the clear. Core calls the hook
after successful retirement and before requesting EP0 status. HID uses the hook to abandon
any partial report. Data already delivered to the class remains readable.

Out of scope: a halt that must survive the host's CLEAR_FEATURE (mass-storage Bulk-Only Transport
keeps its pipes halted until Reset Recovery). Core clears the halt before notifying the class.

**Interface.**

- The optional vtable entry `ep_set_stall(ep, StallAction) error{ NotSupported, Timeout, Unavailable }!void` lets
  a port report an unsupported chip revision, a wake timeout, or a controller unavailable for stall operations. An absent entry yields
  `error.NotSupported`.
- `DeviceInterface` gains `halted`, a bit set with one bit per endpoint number and direction. Core
  owns it, and the port clears it where the port drops the configuration on its own (Nordic detach).
- `DeviceInterface` also gains `opened`, the same shape, set by the `DeviceInterface.ep_open` wrapper
  and cleared by core with `halted`, and by the port where it clears `halted`. It lets `ep_halt` and the endpoint requests tell an open data
  endpoint from one that is not. A third set, `isochronous`, kept by the same wrapper, marks open
  isochronous endpoints, which have no Halt feature (USB 2.0 §5.6.5): core refuses halt requests and
  `ep_halt` for them, and GET_STATUS reports them unhalted.
- Classes call `DeviceInterface.ep_halt(ep) error{ NotSupported, NotOpen, Timeout, Unavailable }!void`. For an
  open data endpoint after configuration init, it calls `ep_set_stall(ep, .set)` if the endpoint
  is not already halted and sets the bit after success. Calls during init, for EP0, or for endpoints
  that are not open return `error.NotOpen`. A port error leaves the bit clear and reaches the caller.
  Only the host clears the halt.
- Core uses `set_halt(ep, StallAction)` for host set and clear. A port error leaves the bit unchanged and
  produces a request error.

`ep_set_stall(ep, .set)` makes the port answer the endpoint's tokens with STALL and keep any armed
buffer armed. Both clear actions stop the STALL and put the endpoint's data toggle at DATA0.
`.clear` preserves pending completions. `.clear_and_retire_out` discards pending completions
on the addressed OUT endpoint and restores the listen. USB 2.0 §9.4.5 requires the toggle reset
even when the endpoint was already active: "regardless of whether an endpoint has the Halt feature set, a
ClearFeature(ENDPOINT_HALT) request always results in the data toggle being reinitialized to DATA0".
These actions apply only to a data endpoint open in the active configuration, after
`Configuration.init` has opened all of them.

### Halt phases

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `active` | normal transfers | `ep_open`, successful CLEAR_FEATURE(ENDPOINT_HALT) | successful SET_FEATURE(ENDPOINT_HALT) or `ep_halt` | foreground |
| `halted, nothing armed` | STALL on IN tokens; on OUT, see the rp2xxx row of Halt in the ports | halt with no buffer armed | successful CLEAR_FEATURE (a port refusal is a request error and keeps the halt), `ep_close_all`, bus reset, Nordic detach | foreground |
| `halted, armed` | STALL on every token; the armed buffer is held | halt with a buffer armed, or `ep_writev`/`ep_listen` while halted | as above | foreground |

### Halt ownership

| State | Written by | Read by | Handoff |
| --- | --- | --- | --- |
| `DeviceInterface.halted` | core (host requests, `ep_open`, `process_set_config`, `on_bus_reset`), classes (`ep_halt`), the Nordic port at detach | core for GET_STATUS, Nordic close, rp2xxx completion handling | Core updates the bit after the port call succeeds. Every writer runs from the port's foreground poll or from class code serialized with it. |
| `DeviceInterface.opened` | the `DeviceInterface.ep_open` wrapper, which skips endpoint 0 by number (ports open EP0 through the same wrapper, e.g. `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.init`) | `ep_halt`, core's endpoint requests | Cleared in `process_set_config` before `Configuration.init` (bus reset reaches it through `process_set_config(0)`), and by the Nordic port at detach alongside `halted`. |
| `DeviceInterface.isochronous` | the `DeviceInterface.ep_open` wrapper, set or cleared from the descriptor's transfer type on every open, so a number reopened as bulk or interrupt is haltable again | core's endpoint requests, `ep_halt` | Cleared with `opened`: in `process_set_config` and by the Nordic port at detach. |
| Port stall state (rp2xxx buffer-control STALL, Nordic EPSTALL) | port, from `ep_set_stall`, `ep_open`, `ep_close_all` and reset | hardware | `ep_open` and `ep_close_all` leave the endpoint not stalled. |
| `DeviceInterface.configuring` (new) | core, set around `Configuration.init` in `process_set_config` | `ep_halt` | `ep_halt` returns `error.NotOpen` during init, including the IN-open callback. |
| Armed buffer while halted | port hardware | class, via the completion after the clear | Setting halt preserves the arm. If an opted-in OUT clear retires a pending completion, it restores the arm that completion consumed. |
| OUT completion pending at clear | controller latch or Nordic `out_flow.waiting` | foreground port poll and halt clear | The ordinary clear leaves the completion for poll. An opted-in clear discards it before returning to core and preserves the listen. Both preserve other endpoints' events. |

### Halt events × phases

| Event | `active` | `halted, nothing armed` | `halted, armed` |
| --- | --- | --- | --- |
| SET_FEATURE(ENDPOINT_HALT) for an open bulk or interrupt endpoint | `ep_set_stall(ep, .set)`, then set the bit and ACK on success. Otherwise request error | idempotent, ACK | idempotent, ACK |
| CLEAR_FEATURE(ENDPOINT_HALT) for an open bulk or interrupt endpoint | Reset the toggle to DATA0. For an opted-in OUT class, retire the pending completion as well. On success, clear the bit, call the class hook if opted in, then ACK. On failure return a request error | as `active` | as `active`; the armed packet is the next one, at DATA0 |
| GET_STATUS(endpoint) | two bytes, bit 0 clear | bit 0 set | bit 0 set |
| Completion latched before the halt | Reported when poll services the endpoint, unless an opted-in OUT clear retires it first. During Nordic suspend the next poll follows host activity | Same. After delivery the class may arm again, and that buffer is held | n/a |
| rp2xxx completion on an endpoint whose bit is set | n/a | write STALL again before reporting (existing, on both chips; harmless where the EP_ABORT handshake already rules out an erasing transaction, and kept) | same |
| SET_CONFIGURATION, deconfiguration, bus reset | `ep_close_all` leaves the port not stalled and core clears every bit (§9.4.5: the Halt feature "is reset to zero after either a SetConfiguration() or SetInterface() request"; a bus reset returns the device to the Default state, §9.1.1.3) | same | same; the buffer is withdrawn as in any reconfiguration |
| Nordic detach (VBUS loss, `teardown`) | the port clears `halted`, `opened` and `isochronous` | same | same |

SET_INTERFACE is not handled by core today (it reaches no standard handler), so its halt reset has no
cell here; whoever adds alternate settings adds it.

Endpoint-recipient requests by endpoint:

| Request | EP0 | Open isochronous endpoint, or open data endpoint with halt unsupported (absent entry or RP2040 B0/B1) | Data endpoint in Address state or not in the active configuration |
| --- | --- | --- | --- |
| GET_STATUS | two bytes, zero | two bytes, zero | request error (§9.4.5, Address state; §9.4: a request to an endpoint that does not exist is a Request Error) |
| SET_FEATURE(ENDPOINT_HALT) | request error (§9.4.5: halt "is neither required nor recommended" for the Default Control Pipe) | request error | request error |
| CLEAR_FEATURE(ENDPOINT_HALT) | ACK, no effect | request error | request error |
| any other selector, wValue other than a selector, or wLength out of range | request error | request error | request error |

The feature selector is the whole of wValue (§9.4.1, §9.4.9). This replaces today's decode from
wValue's high byte (issue #70). ENDPOINT_HALT sent to the device recipient is a request error.

### Halt entry points × phases

| Call | `active` | `halted, nothing armed` | `halted, armed` |
| --- | --- | --- | --- |
| `ep_halt(ep)` from a class for an open data endpoint on a supporting port | set halt after the port succeeds. On Nordic wake timeout return `error.Timeout`. A pending Nordic reset or DMA quarantine returns `error.Unavailable`. Both leave the bit clear | return success | return success |
| `ep_halt(ep)` from `Runtime.init` or the IN-open callback | `error.NotOpen` through `configuring`. IN endpoints open after init, and `ep_open` clears the halt. | same | same |
| `ep_halt(ep)` for EP0 or an endpoint not in `opened` | `error.NotOpen`. Classes may halt only their own endpoints. `DeviceInterface` has no caller identity to check ownership. | same | same |
| `ep_halt(ep)` after init for an open isochronous endpoint, or with halt unsupported (absent entry or RP2040 B0/B1) | `error.NotSupported` | n/a | n/a |
| `ep_writev` (IN) | run | accept the whole packet and hold it armed (the Packet lifetime invariant holds) | not allowed, as for any IN endpoint that is not idle (rp2xxx overwrites the armed packet then asserts, #65) |
| `ep_listen` (OUT) | run | arm and hold. Nordic reports a packet already waiting when poll services the endpoint, unless an opted-in clear retires it first | not allowed, as today |
| `ep_readv` | after a reported OUT packet only, as today | same | same |
| `ep_close_all` / `ep_open` | run | run; leaves the endpoint not stalled | run; withdraws the buffer, leaves the endpoint not stalled |

### Halt in the ports

| Port | `ep_set_stall(ep, .set)` | `ep_set_stall` with a clear action |
| --- | --- | --- |
| rp2xxx (`Polled`) | On RP2040 B0/B1 return `error.NotSupported` before touching buffer control (erratum RP2040-E2 rules out EP_ABORT). On RP2040 B2 and RP2350, if AVAILABLE is set, take ownership with the EP_ABORT handshake first: at a transaction's STATUS phase the controller rewrites the buffer-control half, "Everything else is written to zero" (RP2040 datasheet §4.1.2.8.2; RP2350 §12.7.3.8.2), which would erase a STALL written during the transaction. Then write the register back with STALL set and every other bit kept, so an armed buffer stays AVAILABLE and a completed one keeps its BUFF_STATUS bit for the next poll, and release EP_ABORT after that write. H8 showed EP_ABORT_DONE arriving on a suspended bus on the Pico 2 W (RP2350) and on the XIAO RP2040 (RP2040 B2), so the handshake is used on an idle bus too. IN checks STALL before AVAILABLE ("If STALL is set in the buffer control register ... then send a STALL response", §4.1.2.8.2), so a held IN buffer is not sent. OUT checks STALL inside the AVAILABLE branch ("Is the AVAILABLE bit set and the FULL bit unset. If so go to the data phase, unless the STALL bit is set", §4.1.2.8.3), so a held OUT buffer is not filled. An OUT endpoint halted with nothing armed is not covered by that text and may answer NAK; TinyUSB's `dcd_edpt_stall` writes STALL alone and relies on it (unverified here: hardware test H3). EP_STALL_ARM gates EP0 only (§4.1.2.8.1) and is not written. | On RP2040 B0/B1 return `error.NotSupported` before touching buffer control. On RP2040 B2 and RP2350, if the endpoint is active and AVAILABLE is set, take ownership as for a stall. With `.clear`, leave a completed OUT buffer and its BUFF_STATUS bit for poll. With `.clear_and_retire_out`, clear only that endpoint's BUFF_STATUS bit (RP2040 datasheet §4.1.4, RP2350 §12.7.5) and replace the received LENGTH and FULL with the saved listen capacity and an empty buffer. Set DATA0 for an armed or restored buffer and DATA1 for an unarmed buffer so the next arm flips it to DATA0. Let those fields settle before making the restored buffer AVAILABLE and clearing STALL (RP2040 §4.1.2.7.4, RP2350 §12.7.3.7.4). Release EP_ABORT if taken. |
| nrf5x (`USBD`) | If EasyDMA is quarantined (`dma.faulted`) or USBRESET is pending, return `error.Unavailable`. If `low_power`, first call `leave_low_power` as a class write does. Return `error.Timeout` on wake timeout, or `error.Unavailable` if USBRESET is pending after wake. These errors leave EPSTALL untouched. Host activity can wake the peripheral and reach an armed endpoint before `poll`, so the halt must succeed during the call. On success write EPSTALL with IO, STALL and the endpoint number (nRF52840 PS, USBD, "Bulk and interrupt transactions": "It is also possible to stall or resume communication on an endpoint through the EPSTALL register"; register layout from the MDK header). After a successful wake and the write, return to low power if `!bus_active()` (no resume, reset or SETUP observed). Stall needs only a register write, so it can leave the peripheral awake for activity already signaled by the host. `ep_writev` defers `enter_low_power` whenever it woke the peripheral, after its EasyDMA path, and relies on that helper's resume check. The HAL's armed state (`out_flow`, the IN busy state) is left alone. | CLEAR_FEATURE arrives in SETUP after `USBD.poll` leaves low power. If EasyDMA is quarantined or USBRESET is pending, return `error.Unavailable` before writing DTOGGLE or EPSTALL. For `.clear`, preserve pending OUT packets and release a slot through SIZE.EPOUT[n] only if it is stalled and empty. Reset DATA0 before clearing EPSTALL. For `.clear_and_retire_out`, clear the addressed EPOUTEN bit so the endpoint cannot respond to OUT tokens, including when the host clears an active endpoint. Clear its EPDATASTATUS bit, EVENTS_ENDEPOUT[n] and `out_flow.waiting`. Preserve the shared EVENTS_EPDATA and `out_flow.listening`. Reset DATA0, release the local slot through SIZE.EPOUT[n], and clear EPSTALL while the endpoint is disabled. Restore only the addressed EPOUTEN bit last so the next token sees an armed DATA0 slot. Read EPOUTEN afresh for both writes. A pending USBRESET aborts the clear, and if it races an EPOUTEN write the HAL restores the reset value (EP0 OUT only). The next poll handles the reset. [nRF52840 PS, USBD](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/usbd.html) describes USB reset and the EPOUTEN, EPSTALL, DTOGGLE, EPDATASTATUS, EVENTS_ENDEPOUT[n] and SIZE.EPOUT[n] registers. |
| samd21 (`Device`) | Return `error.Unavailable` if the lifetime is revoked or a bus reset is latched. Otherwise write STALLRQ of the direction. The controller tests it before the bank (DS40001882L §§32.6.2.7, 32.6.2.9), so an armed IN packet stays. An armed OUT bank is closed first, with the 100 µs guard, and its listen is kept. A pending completion stays. | Take the bank back if the controller has it, wait the 100 µs guard, then clear STALLRQ and the toggle in one write. Then arm an IN packet that the host did not take again, or open the OUT bank for the listen. `.clear_and_retire_out` also drops a packet that was not reported. One that was reported stays readable. |
| WCH, STM32F103 | No `ep_set_stall`. | — |

What the PS text available here does not settle, and the hardware test must: that an IN packet
already loaded by EasyDMA before EPSTALL is sent after the unstall, that `load_in` works on a
stalled IN endpoint, and that an OUT packet acknowledged before the halt can be read by EasyDMA
(`easydma_out`) while the endpoint is stalled (all H4). nrfx is no prior art for the last: it drops
that packet. The PS PDF was not available to this design; the quotes above come from
Nordic's HTML edition of the USBD chapter, and register fields from `mdk/nrf52840_bitfields.h`.

### Halt timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| rp2xxx EP_ABORT_DONE wait (RP2040 B2 and RP2350) | one full-speed frame, then panic | existing bound, `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.BufferWithdrawal` | `ep_set_stall` on an armed endpoint, inside SETUP handling or from a class; same panic as `withdraw_buffer`, since ownership was not established. On a suspended bus no transaction is in progress, so DONE is expected at once; H8 confirmed it on the Pico 2 W (RP2350) and the XIAO RP2040 (RP2040 B2) |
| Nordic stall during suspend | bounded by `WAKE_WAIT_TURNS` reads of EVENTCAUSE plus the wake and register writes. On timeout return `error.Timeout` to the class | `USBD.leave_low_power` | `ep_set_stall` |

### Halt spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| USB 2.0 §9.4.9, §9.4.1 | Set/clear ENDPOINT_HALT on an open data endpoint updates the bit after the port succeeds. | `endpoint halt requests change only the addressed endpoint and always clear its toggle` |
| USB 2.0 §9.4.5 | A successful CLEAR_FEATURE(ENDPOINT_HALT) resets the toggle even when the endpoint was not halted. | `endpoint halt requests change only the addressed endpoint and always clear its toggle`, Nordic OUT register and halt-clear tests |
| USB 2.0 §9.4.5 | GET_STATUS(endpoint) returns two bytes, bit 0 = halted. | `endpoint halt requests change only the addressed endpoint and always clear its toggle` |
| USB 2.0 §9.4, §9.4.5 | Endpoint requests to an endpoint not in the active configuration, or in Address state, are a request error. | `endpoint requests reject unopened addresses and validate EP0 and legacy port requests` |
| USB 2.0 §5.6.5 | Isochronous endpoints have no Halt: SET_FEATURE and CLEAR_FEATURE(ENDPOINT_HALT) are request errors, GET_STATUS reports zero, and `ep_halt` returns NotSupported. | `isochronous endpoints have no halt feature` |
| USB 2.0 §9.4.5, §9.1.1.3 | SET_CONFIGURATION and bus reset clear every halt. | `configuration selection and bus reset retire endpoint halts` |
| USB 2.0 §9.4.1, §9.4.9 | The selector is wValue; ENDPOINT_HALT to the device is a request error. | `device feature requests use all of wValue and report the remote wakeup enable bit` |
| — (contract) | Setting halt and ordinary clear preserve completions. An opted-in OUT clear discards the pending completion and restores the listen. | `clearing an unhalted CDC OUT endpoint preserves its pending packet`, `Nordic CDC delivers an ACKed OUT packet after clear on an unhalted endpoint`, `HID OUT halt clear does not splice a latched packet into the next report`, `Nordic HID OUT clear retires a packet pending when SETUP is dispatched`. Hardware H2/H4 cover packet lifetime. |
| — (contract) | A failed port set or clear is a request error and preserves the bit. | `endpoint halt requests report a port failure as a request error` |
| — (port) | RP2040 B0/B1 reject data-endpoint set and clear with `error.NotSupported`. | Core tests the error path. The RP2xxx clear-halt register model exercises buffer retirement after the chip revision check. |
| — (port) | Nordic wake timeout fails a class halt with the bit clear and no EPSTALL write. | `Nordic halt wake timeout leaves the Halt bit clear and does not write EPSTALL` |
| — (port) | RP2040 B2 and RP2350 preserve armed buffers, restore the listen after an opted-in retirement, and reset the PID on clear. | `RP2xxx OUT halt clear preserves a completion or retires it and rearms DATA0` exercises both paths and the first fresh packet. Hardware H1–H3 cover stall, loopback and idle responses. |
| — (port) | For an opted-in clear, Nordic disables the addressed OUT endpoint until retirement, toggle reset and rearm are complete. | `Nordic OUT halt clear retires a completion at disable and blocks one during reset` models an OUT completing at disable and an attempt after the retirement point. |
| — (port) | Nordic gives USBRESET precedence over both OUT enable writes. | `Nordic bus reset keeps only EP0 OUT enabled during halt clear` injects reset at both writes and during completion retirement. |
| — (port) | Nordic DMA quarantine and pending USBRESET reject set and clear, including a reset detected after wake. | `Nordic reset, close and detach retire endpoint halts` |
| — (port) | Nordic clears a held IN endpoint's halt after setting DATA0. | `clearing a Nordic IN halt resets DATA0 before clearing EPSTALL` |

### Halt consumer trace

| Consumer | Uses | Notes |
| --- | --- | --- |
| `core/src/core/usb/drivers/CDC.zig:Runtime` | ordinary clear | A pending OUT packet is dispatched as usual. A delivered OUT packet remains readable. |
| `core/src/core/usb/drivers/HID.zig:Runtime` | `on_out_endpoint_reset` | Opt in to retiring an undelivered OUT packet and abandon a partial interrupt OUT report after a successful clear. |
| `core/src/core/usb/drivers/EchoExample.zig:Runtime` | ordinary clear | A pending OUT packet is dispatched as usual. |
| Host test (bench) | SET_FEATURE, GET_STATUS, CLEAR_FEATURE on a CDC bulk endpoint, then loopback | Checks that the first packet after the clear arrives (#43's toggle risk). |

### Halt hardware tests

| Id | Board | Check |
| --- | --- | --- |
| H1 | Pico 2 W, XIAO nRF52840 | Host SET_FEATURE(ENDPOINT_HALT) on CDC bulk IN and OUT, GET_STATUS reads 1, transfers STALL. |
| H2 | same | CLEAR_FEATURE, GET_STATUS reads 0, CDC loopback passes, the first packet after the clear arrives. |
| H3 | Pico 2 W | OUT halted with no listen outstanding answers STALL, not NAK. If it answers NAK, that is recorded under Open questions as a deviation (the host sees NAK until the class listens); no workaround is designed. |
| H4 | XIAO nRF52840 | An IN packet queued before and one queued during a halt both arrive after the clear, with the right toggle. For CDC, an OUT packet acknowledged before the halt arrives intact whether read during or after halt, and the next packet after the clear arrives. For HID, a packet still pending at clear is discarded and the outstanding listen receives the next packet. |
| H8 | Pico 2 W (RP2350), XIAO RP2040 (RP2040 B2) | A class halts an armed IN endpoint while the bus is suspended: EP_ABORT_DONE comes, no panic. A failure returns the rp2xxx stall cell to design. Result: passed on both boards. Halting an armed CDC IN endpoint while suspended returns without a panic; on the XIAO RP2040, clearing the halt at resume also works. |

## Suspend, resume and remote wakeup

A device suspends after 3 ms with no bus activity (USB 2.0 §7.1.7.6, §9.1.1.6) and leaves suspend on
resume signalling or a bus reset (§7.1.7.7, §7.1.7.5). It may signal resume itself only if the host
enabled DEVICE_REMOTE_WAKEUP (§9.4.9), which requires the configuration to advertise it, and only
after the bus has been idle for at least 5 ms (§7.1.7.7, T_WTRSM).

This follows upstream PR #1138 where that is sound, so that a later sync conflicts less: the
`Options.on_suspend`/`on_resume` application callbacks, `DeviceController.on_suspend`, `on_resume`,
`suspended()` and `remote_wakeup()`, the `DeviceInterface.signal_resume` vtable entry and
`DeviceCapabilities.supports_remote_wakeup`. It departs from #1138 in these places:

- each port reports suspend and resume from one reconcile step per poll (below), so that a port
  never reports the same transition twice or loses one between two samples;
- remote-wakeup enable survives SET_CONFIGURATION (#1138 clears it there);
- after `remote_wakeup`, the port waits for the host's SOFs or traffic before reporting the resume
  (#1138 reports at once), and decides itself when an ignored wakeup has ended;
- `remote_wakeup` checks its conditions in a different order (below; #1138 checks NotEnabledByHost,
  NotConfigured, NotSuspended);
- `RemoteWakeupError` gains `Timeout` for the Nordic wake path;
- rp2xxx enforces T_WTRSM in software (its `hal.time` timer already runs before `Polled.init`, which
  sleeps on it);
- rp2xxx decides from the SUSPENDED level it reads right after the interrupt snapshot, on every
  poll, not only when DEV_SUSPEND is pending (#1138 reads SUSPENDED for DEV_SUSPEND only).

Issue #44 asked for a per-class hook so classes can pause IN traffic. This design leaves it out
by maintainer decision, because no class would use it. CDC and HID need none: on rp2xxx
an armed IN buffer waits for the host's next token, and on Nordic a write during suspend already goes
through `leave_low_power` (`port/nordic/nrf5x/src/hal/usbd.zig`). Nordic endpoint halt also wakes the
peripheral first, as described in Halt in the ports. A class that needs a suspend hook adds it with
its first user.

### Why one reconcile step

An earlier draft of this design let each place that saw evidence report it: the rp2xxx suspend
handler, the Nordic EVENTCAUSE dispatch, the Nordic DMA fault exit, the quarantined poll and core's
SETUP handling. Review found three classes of defect in it, each in more than one place: a
transition lost because two samples of the same hardware were taken at different times (rp2xxx
packet snapshot against a later live SUSPENDED read; a Nordic RESUME latched between a sample and a
DMA fault), a transition reported twice (an EP0 OUT callback faulting DMA during a resume), and a
callback delivered against a newer fact (a resume on a link that VBUS loss had already ended).

The same problem has the same answer elsewhere in this tree. DRIVER_DESIGN.md §3 asks a driver to
reconcile latched events before any transition reports. The 802.15.4 design gives the radio one
resolver that both foreground settlement and the ISR use (`docs/design/ieee802154.md`,
`R:Radio.resolve`), so that no path publishes a result the resolver did not decide. Here each port
gets the same shape:

- **One sample per fact.** Each poll reads each piece of suspend evidence once, in a stated order
  (below), and decides from those reads only. VBUS and the removal latch are read once per poll, at
  the top (Nordic; rp2xxx forces VBUS detect). Nordic reads them again before enabling USBD and the
  pull-up (Nordic lifetime), in states where `bus_state` is always `awake`. Evidence latched after
  its read is left for the next poll.
- **One published state.** The port keeps `bus_state: {awake, suspended, waking}`, the state it last
  reported to the controller. Only `reconcile` writes it, except the three silent writes named in
  the ownership table (detach, `signal_resume` entering `waking`, the ignored-wakeup rule).
- **One writer of callbacks.** `reconcile(target)` is the only code that calls the controller's
  `on_suspend` and `on_resume`. It calls `on_suspend` only on `awake` → `suspended`, and `on_resume`
  only on `suspended` or `waking` → `awake`. Every other change of `bus_state` (`waking` →
  `suspended` after an ignored wakeup, detach) sends neither. A path that sees evidence computes a target
  and goes through it; nothing else dispatches. Within one attachment a controller, core or custom,
  sees `on_suspend` and `on_resume` strictly alternate, without keeping state.
- **Every exit reconciles.** Each return from a foreground `poll`, including the bus-reset return,
  the low-power return and the DMA quarantine return, passes through one final `reconcile`. The
  early return of a `poll` called from an ISR does not: it does no work at all (existing), and
  callbacks run in foreground only. Nor do two rp2xxx returns: a handle that no longer owns USBCTRL
  returns before touching a register, and a poll that commits a flash reset
  (`finish_latched_flash_reset`) reboots the chip. Nordic returns made before `connected` (the
  detach hold, enabling, the regulator wait) have nothing to reconcile: `bus_state` leaves `awake`
  only while connected, and detach sets it back. A foreground entry point (`signal_resume`, endpoint I/O) never
  calls `reconcile` and sends no callback. It acknowledges only the evidence its own entry-point row
  names: rp2xxx `signal_resume` acknowledges a lone DEV_SUSPEND that latched after the suspend the
  poll already published, which a poll would only have used to refresh `suspended_at`, and restarts
  its guard from it; Nordic `signal_resume` clears a stale EVENTS_SOF before its guard (the row
  states the resume/suspend pair this can leave unreported), SUSPEND right before its drive and its
  own RESUME after it. Every other piece of evidence stays latched and the next poll finds it.
- **Detach first.** A detach found by the top-of-poll VBUS and removal-latch read sets `bus_state = awake` without
  `on_resume`, and that poll reconciles nothing else: detach is not a resume. Nordic then retires the
  runtime through the controller's `on_bus_reset` (Nordic lifetime), so a core in `suspended` or
  `waking` reports the resume through its reset rule, as rp2xxx `deinit` does. `bus_state` is
  `awake` before that call, so a `remote_wakeup` from inside it is refused. The detach ends the
  attachment the alternation above is counted in. A VBUS drop after the read is the next poll's
  detach, so every report a poll makes agrees with that poll's one VBUS and removal-latch sample.
- **Teardown.** rp2xxx `deinit` calls the controller's `on_bus_reset`, so a core in `suspended` or
  `waking` reports the resume through its reset rule. The port's `bus_state` is retired with the
  handle, and the next `init` starts `awake`.

### Suspend phases

Core keeps its own phase; the port's `bus_state` has the same three values, seen from the port.

| Phase | Bus | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `awake` | SOFs every 1 ms | init, attach, a reconciled resume, bus reset | a reconciled suspend | port reconciles, core records |
| `suspended` | idle | a reconciled suspend; `waking` after an ignored wakeup (silent) | a reconciled resume; `signal_resume` (to `waking`); detach (silent, to `awake`) | port reconciles, core records |
| `waking` | device drives K, then the host drives K for at least 20 ms and resumes SOFs (§7.1.7.7) | `signal_resume` succeeded | host activity (below), to `awake` with `on_resume`; idle evidence after the drive ended with no host activity, to `suspended` silently; detach (silent, to `awake`) | port decides; core records `waking` from `remote_wakeup` and `awake` from `on_resume` |

`suspended()` returns true in `suspended` and `waking`. `on_resume` is called on leaving either for
`awake`, so the application sees one `on_resume` per `on_suspend`.

**Leaving `waking`.** The device's own K drive is non-idle signalling, and nothing in either
datasheet says the controller tells it apart from the host's: RP2350's DEV_LS_WAKE_FIX makes the
controller "exit suspend on any non-idle signalling" (RP2350 datasheet §12.7.5), and Nordic's RESUME
cause is "K state or activity restart ... detected on USB lines" (`mdk/nrf52840_bitfields.h`,
EVENTCAUSE). So in `waking` the port ignores the SUSPENDED level's 0, DEV_RESUME_FROM_HOST and
EVENTCAUSE RESUME (it still acknowledges them, so they are not carried out of `waking`), and decides
from evidence the device's own drive cannot produce:

- **Host activity:** a new host SOF or packet evidence (below). rp2xxx: the SOF frame number
  differs from `wake_frame`, recorded when the drive started (SOF_RD is "the last SOF received from
  the host", RP2040 datasheet §4.1.4, RP2350 §12.7.5). Nordic clears EVENTS_SOF when `reconcile`
  publishes suspend. In normal mode, `signal_resume` clears EVENTS_SOF again before enabling
  INTEN.SOF and starting the idle guard. A SOF that re-latches during the guard refuses the drive
  and stays pending for `poll`. Any SOF seen in `waking` arrived after that clear, and
  `signal_resume` preserves it for `poll`. A K drive
  produces no SOF packet ("a SOF (start of frame) condition has been detected on USB lines",
  `mdk/nrf52840_bitfields.h`, EVENTS_SOF). H7 on the XIAO nRF52840 found none after the device's own drive. The host ends its resume with SOFs, since without them
  the bus would suspend again after 3 ms (§7.1.7.6, §7.1.7.7). Then `reconcile(awake)`. While
  `waking`, Nordic enables the SOF interrupt (INTENSET.SOF) and disables it on leaving, so that an
  application sleeping on the USBD IRQ polls at the host's first SOF.
- **Ignored wakeup:** idle evidence that can only come from at least 3 ms of idle bus after the drive
  started, with no host activity since. Elapsed time alone is never enough, because T_DRSMDN has a
  minimum (20 ms) and no maximum: a host waking from system sleep can drive K for much longer, and
  the device must not go to low power under it. Nor can the K drive itself be followed by idle while
  the host takes over, since the host's K continues it. rp2xxx: at a poll at or after `wake_started` +
  18 ms (15 ms T_DRSMUP maximum, plus 3 ms idle), SUSPENDED reads 1 and the frame equals
  `wake_frame`, and a second poll at least 3 ms after the first sees the same (`wake_idle_seen_at`
  records the first; any sample that is not idle, or a frame change, clears it). The host's K is qualified resume signalling, which leaves suspend on both chips,
  so it reads 0 (H6 on the XIAO RP2040 and the Pico 2 W (RP2350) read 0 throughout the host's K that follows the device's drive, so the rule stands on both chips). Nordic: `signal_resume` waits out its own drive (the
  hardware preset, 5 ms on a suspended bus, plus margin: 6 ms of counted cycles after DPDMDRIVE) and
  then clears RESUME (W1C), the device's own; it clears SUSPEND right before DPDMDRIVE, so any SUSPEND
  present afterwards latched after the drive started. A host that takes over the resume continues the K without a
  gap, so it latches no new edge and no SUSPEND, and its SOFs follow. A host that ignores the wakeup
  leaves the bus idle, and SUSPEND latches 3 ms after the drive ends, after that clear. So in
  `waking`: SUSPEND alone, with no EVENTS_SOF and no packet evidence, takes the ignored-wakeup exit;
  a RESUME is the host's (an independent resume after an ignored one), and the port stays `waking` in
  normal mode until the SOFs, whether or not a SUSPEND came with it.
  Then `bus_state = suspended` silently; rp2xxx sets `suspended_at` from that
  poll; Nordic calls `enter_low_power`.
- **Neither:** stay `waking`. If the controller raises no SUSPEND after its own drive on Nordic, the
  port stays `waking` until the host's next activity, `remote_wakeup` keeps answering
  `error.NotSuspended`, and the peripheral stays in normal mode (suspend current). That fallback is
  accepted, not worked around. H7 on the XIAO nRF52840 did not reach it: SUSPEND latched again after
  the drive and the port returned to `suspended`.

Core's phase stays `waking` after an ignored wakeup, because it gets no callback. Core therefore
passes a `remote_wakeup` in `waking` to the port instead of refusing it: the port answers
`error.NotSuspended` while its own `bus_state` is `waking`, and tries again once it is `suspended`.

A Nordic poll in `waking` that reads both a host SOF (or packet evidence) and a SUSPEND cannot tell
whether the host resumed and the bus went idle again, or the bus went idle after an ignored drive
and the host resumed later. It takes the safe side, `awake`, as for the co-latched pair below. The
residual, `awake` on a suspended bus until the next SUSPEND, needs the host to stop SOFs within a
poll gap of starting them; with the SOF interrupt enabled in `waking`, an IRQ-driven application
polls within a frame of the first SOF, and a polled one needs a gap under 3 ms in `waking`.

### Reconcile order within one poll

Within one sample, latched packet events happened before the suspend state the sample shows: a
suspended bus carries no traffic, so a SETUP or completion seen together with a suspended level came
first, and anything after the level read belongs to the next poll. The poll therefore:

1. reads VBUS and the removal latch (Nordic) and handles a detach, which ends the poll (above);
2. reads its suspend evidence in the port's order (below);
3. dispatches packet events and bus reset as today, but before the **first** dispatch of packet
   evidence, if `bus_state` is not `awake`, calls `reconcile(awake)`. On rp2xxx whether a completion
   is dispatched is only known per endpoint after the live BUFF_STATUS and buffer-control reads
   (existing, `Polled.poll`), so this check is made lazily at dispatch. Nordic also reports resume
   evidence already known from the low-power gate or from the pre-completion RESUME/SOF reads
   before any completion callback. A Nordic EP0SETUP counts when the poll finds it, before its
   registers are read: a newer SETUP or reset that supersedes the snapshot (Nordic EP0 tasks and
   callbacks) leaves the event for the next poll, but the host was active either way;
4. calls `reconcile(target)` with the target the step-2 evidence gives, judged from `bus_state` as it
   stands after step 3 (so after a step-3 resume, the rp2xxx hysteresis applies from `awake`).

When the evidence resolves a resume, traffic and a new suspend inside one poll gap, the port
reports `on_resume`, the packets, then `on_suspend`. Nordic treats a co-latched SUSPEND and early
resume as ambiguous (below). Packet evidence is rp2xxx SETUP_REQ, BUS_RESET and any
BUFF_STATUS completion the poll dispatches; Nordic EP0SETUP and USBRESET. A Nordic data completion is
not evidence: Nordic reports an OUT packet when the class listens, which can be long after it
arrived (`port/nordic/nrf5x/src/hal/usbd/out_flow.zig`). An rp2xxx completion is: one whose bit is
still deferred by an AVAILABLE that reads 1 is dispatched only once the armed buffer completes on the
bus. A deferred bit that is not dispatched is no evidence of anything.

**rp2xxx read order and target.** INTS, then SIE_STATUS (the level), then, right after, one write of
SIE_STATUS.SUSPENDED/RESUME acknowledging exactly the DEV_SUSPEND and DEV_RESUME_FROM_HOST bits that
INTS showed, then SOF_RD, every poll. That write is the only acknowledgment of DEV_RESUME_FROM_HOST.
DEV_SUSPEND has one more acknowledger: in `suspended`, `signal_resume` acknowledges a lone
DEV_SUSPEND that latched after the level the poll published suspend from (entry points), which a
poll would only have used to refresh `suspended_at`. Outside `waking` the target has hysteresis: from `awake` it is
`suspended` when the level reads 1; from `suspended` it is `awake` when the level reads 0 **or** the
frame differs from the previous poll's. Entering suspend uses the level alone, so the report comes
within one poll gap of the controller's detection (timing budget). The frame catches a resume and
re-suspend inside one poll gap, which the level alone would miss: it gives `on_resume`, then
`on_suspend` at the next poll, one extra alternating pair in bus order. SOF_RD wraps every 2048
frames, so a resume and re-suspend across a gap of exactly a multiple of 2.048 s goes unseen; the
device ends suspended either way.

The rule needs the level to be live on every leave path, including a bus reset from suspend and a
SOF-only resume. RP2040 may leave its suspend state only on qualified resume signalling (RP2350
§12.7.2.2.3 describes DEV_LS_WAKE_FIX as the fix that makes "any bus activity (defined as K or SE0)"
wake it, which implies RP2040 does not). Entering suspend on the level alone also needs the level to stay 0 through a bus reset's SE0: both
datasheets define suspend by SOF absence ("The device goes into suspend when it does not see any
start of frame packets", RP2040 datasheet §4.1.2.8.4, RP2350 §12.7.3.8.4), and a reset is at least
10 ms of SE0 with no SOFs. H5 observed level 0 throughout a reset's SE0 from `awake` on both chips,
so the suspend entry condition uses SIE_STATUS.SUSPENDED alone.
BUFF_STATUS and buffer control are read later,
during dispatch, as today; a completion they show after the level read is newer than the level, and
step 3 reports a resume for it if `bus_state` is not `awake`. The step-4 target is then the step-2
level, which can be older than that completion: the poll ends `suspended` on a bus that a completion
proves active. The next poll's level read corrects it, and the application saw one extra
`on_resume`/`on_suspend`/`on_resume` sequence, still alternating.

**Nordic read order.** Read VBUS and the removal latch, then in low power run the gate (clear USBEVENT, then
`bus_active()` reads EVENTCAUSE RESUME, USBRESET and EP0SETUP). A gate that finds activity leaves
low power and reports `on_resume` before dispatch. Check reset and SETUP in their existing order.
Before processing completions, sample EVENTS_SOF if still suspended or waking, and EVENTCAUSE
RESUME if still suspended. Reconcile a resume before dispatch and clear any SOF used as evidence.
A completion alone can belong to earlier traffic.

After dispatch in normal mode, clear EVENTS_USBEVENT, read EVENTCAUSE and W1C exactly the bits read.
If still suspended or waking, also read EVENTS_SOF for late evidence. Clearing USBEVENT first lets
a later cause raise it again. A SUSPEND in a poll that already reported a resume from the gate,
packet evidence, RESUME or SOF leaves the peripheral `awake` in normal mode, because the SUSPEND
may predate the resume. `enter_low_power` reads EVENTCAUSE again to abort on a racing RESUME. It
leaves that RESUME latched and ends the poll suspended in normal mode for the next poll.

Core still treats a SETUP or bus reset that reaches it in `suspended` or `waking` as a resume. With
step 3 that never happens from a port in this tree, because the port's `reconcile(awake)` runs first
and dispatch only follows a VBUS and removal-latch sample that showed the device attached. The rule stays so that a
port without suspend support, or a custom port that gets step 3 wrong, cannot strand the application
in `suspended`. It is idempotent with the port's report.

Nordic's bus-reset branch returns early in `poll`. It clears the USBEVENT latch and the SUSPEND and
RESUME bits of EVENTCAUSE before calling `on_bus_reset`, so that a suspend from before the reset is
not reported after it, and its return passes through the final `reconcile` with target `awake`.
Other EVENTCAUSE bits remain latched. A USBRESET that latches after the reset check (the SETUP
branch returns early for one raised during dispatch) makes the final step reconcile without reading
EVENTCAUSE: the SUSPEND and RESUME bits and USBEVENT stay latched for the next poll's reset branch,
which drops them under the same rule, and the poll does not enter low power. Attach (the `.enabling` path) clears the same bits, so that a
SUSPEND latched as the cable was pulled is not reported at the next attach.

### Suspend ownership

| State | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `DeviceController` suspend phase | core, from the port's `on_suspend`/`on_resume`, its own SETUP/reset fallback and `remote_wakeup` | the application through `suspended()` | foreground only (ports dispatch from poll) |
| `DeviceController.remote_wakeup_enabled` | core, from SET/CLEAR_FEATURE(DEVICE_REMOTE_WAKEUP); cleared by `on_bus_reset` | GET_STATUS(device), `remote_wakeup` | foreground only |
| port `bus_state` (both ports) | `reconcile`; silently: `awake` on detach, `waking` by a successful `signal_resume`, `suspended` on the ignored-wakeup rule | `reconcile`, `signal_resume` | foreground only |
| rp2xxx `wake_started`, `wake_frame`, `wake_idle_seen_at` | `signal_resume` on success sets the first two (the time and SOF frame when the drive started) and clears the third; poll in `waking` sets the third at the first idle sample and clears it on any sample that is not idle or shows a frame change | the `waking` decision in poll | foreground only |
| rp2xxx `last_frame` | poll, every SOF_RD read | poll (frame-change test), `signal_resume` | foreground only |
| rp2xxx `suspended_at: ?Instant` | `reconcile` sets it whenever the poll ends with `bus_state = suspended` and either `bus_state` changed or the poll saw any suspend or packet evidence; the ignored-wakeup exit sets it; `signal_resume` sets it when it acknowledges a lone DEV_SUSPEND (entry points); cleared when `bus_state` leaves `suspended` | `signal_resume` | foreground only |
| Nordic `low_power` | port (existing): set by `enter_low_power`, which `reconcile` calls when it publishes `suspended` from `awake` and the ignored-wakeup exit calls; cleared when `bus_active()` ends it and by `leave_low_power` | port | foreground only (existing) |
| Nordic INTEN.SOF | the port alone: set by `signal_resume` only after normal mode is established (including calls that started in normal mode and refusals on live activity there), so that an application sleeping on the USBD IRQ is woken by the host's SOFs in `waking` and in `suspended` normal mode; cleared when the peripheral enters low power, when `bus_state` becomes `awake`, and on detach (in quarantine too: INTENCLR is an interrupt mask, not a USB task or event) | hardware | foreground only. An application must not use the SOF interrupt itself. |
| Nordic DWT CYCCNT | `signal_resume` sets DEMCR.TRCENA and DWT_CTRL.CYCCNTENA if clear and never clears them; it checks DWT_CTRL.NOCYCCNT and uses bounded reads of CYCCNT differences | `signal_resume` | assumes nothing writes CYCCNT during the wait (a debugger may enable the same counter). Unavailable or stalled counters return `error.Timeout` |
| Nordic DMA quarantine (`dma.faulted`) | port (existing) | `poll`, `reconcile`, `signal_resume` | foreground only. On the target the fault resets the system as soon as it is set, so only the host tests read it set ("Nordic quarantine" below). |

The CMSIS_DWT and CMSIS_DCB groups describe DWT and DEMCR, respectively.
[Arm CMSIS-Core(M) 6.4, CMSIS/Core/Include/core_cm4.h](https://github.com/ARM-software/CMSIS_6/blob/v6.4.0/CMSIS/Core/Include/core_cm4.h)

H8 passed on the Pico 2 W (RP2350) and on the XIAO RP2040 (RP2040 B2): EP_ABORT_DONE arrives on a
suspended bus, so rp2xxx `ep_set_stall` needs no idle flag from this design (halt section).

The rp2xxx timestamp rule makes T_WTRSM count from the latest evidence the port saw, never from an
older suspend: a resume and a new suspend inside one poll gap leave a fresh `suspended_at`, because
the poll saw evidence. It can be later than the true start of idle, which only delays a wakeup. The
poll can publish suspend from the level before DEV_SUSPEND latches, so `signal_resume` takes a
DEV_SUSPEND it finds as the latest evidence too, and restarts the guard from it. H6's wakeup at the
suspend event is the case that can reach this path; on the XIAO RP2040 it passed with the
acknowledgment in place.

`remote_wakeup_enabled` survives SET_CONFIGURATION. §9.4.5 says the Remote Wakeup field of the
device status "is reset to zero when the device is reset"; nothing ties it to configuration.

### Suspend events × phases

Rows are the evidence one poll can hold; columns are the port's `bus_state` when the poll starts.
"target awake" and "target suspend" are what is passed to `reconcile`; the callback, if any, follows
from the One writer rule.

| Evidence | `awake` | `suspended` | `waking` | Cleared |
| --- | --- | --- | --- | --- |
| rp2xxx level 1, frame unchanged since the previous poll | target suspend (`on_suspend`) | target suspend (no callback; `suspended_at` refreshed if the poll saw any evidence) | the `waking` rows decide | the DEV_SUSPEND and DEV_RESUME_FROM_HOST bits INTS showed, by the poll's one write right after the level read, in every column; in `suspended`, `signal_resume` also acknowledges a lone DEV_SUSPEND that latched after the published suspend (entry points) |
| rp2xxx level 0 | target awake (no callback) | target awake (`on_resume`) | ignored (the device's own drive may cause it) | same |
| rp2xxx level 1 and the frame changed since the previous poll | target suspend (`on_suspend`): entering suspend uses the level alone | target awake (`on_resume`); the next poll's level gives the suspend again | frame change since `wake_frame`: target awake (`on_resume`) | same |
| packet evidence (either port) | dispatched | `reconcile(awake)` (`on_resume`) before the first dispatch, then dispatched; the final target follows step 2 | `reconcile(awake)` (`on_resume`) before the first dispatch; the poll then continues from `awake`, so its step-4 target follows step 2, except that Nordic ignores a SUSPEND in that read (Leaving `waking`) | as today |
| Nordic EVENTCAUSE SUSPEND alone | `enter_low_power` (existing), target suspend (`on_suspend`) | target suspend (no callback); `enter_low_power` if `low_power` is false | ignored-wakeup evidence when there is no host SOF or packet evidence (Leaving `waking`); otherwise the SOF-and-SUSPEND row | W1C of exactly the bits read, in every column |
| Nordic EVENTCAUSE RESUME alone | target awake (no callback) | target awake (`on_resume` before completions if seen at the early read) | the host's resume (the device's own was cleared by `signal_resume`): stay `waking` in normal mode until its SOFs | same |
| Nordic SUSPEND and RESUME together | `force_normal` (existing); target awake (no callback): from `awake` the order was suspend, resume | `force_normal`; target awake (`on_resume`). A SUSPEND can latch while the port is in low power without being read (the gate returns before EVENTCAUSE), so the pair's order is not known; awake is the safe side (below) | idle, then the host's resume: stay `waking` in normal mode, no exit this poll | same |
| Nordic low-power gate finds `bus_active()` | n/a | target awake (`on_resume`) before dispatch, including when the final EVENTCAUSE read finds a SUSPEND of uncertain age | n/a (normal mode in `waking`) | existing |
| `waking`: host SOF since the drive (rp2xxx frame changed; Nordic EVENTS_SOF) | n/a | n/a | target awake (`on_resume`); the poll ends `awake`. Nordic reports it before completions when the early read finds it | Nordic: EVENTS_SOF cleared by the poll that reads it |
| `waking`: ignored-wakeup evidence (Leaving `waking`), no host activity | n/a | n/a | `bus_state = suspended`, no callback; rp2xxx `suspended_at` set; Nordic `enter_low_power` | Nordic SUSPEND: W1C as always |
| Nordic `waking`: host SOF or packet evidence and SUSPEND in the same poll | n/a | n/a | target awake (`on_resume`), `force_normal`; residual in Leaving `waking` | as above |
| Nordic `suspended`, normal mode: EVENTS_SOF set (cleared when `reconcile` published `suspended`) | n/a | resume evidence: target awake (`on_resume` before completions when the early read finds it); covers a host that resumed with SOFs alone while the peripheral was in normal mode, including after `signal_resume` refused on it. With a SUSPEND in the same poll the order is unknown; the safe side is `awake` (`on_resume`, `force_normal`), residual as for the co-latched pair | n/a | EVENTS_SOF cleared by the poll that reads it |
| `waking`: neither | n/a | n/a | stay `waking` | — |
| Nordic DMA quarantine, any of RESUME, EP0SETUP, USBRESET latched, `bus_active()` true, or EVENTS_SOF in normal mode | nothing | target awake (`on_resume`) | EP0SETUP, USBRESET or EVENTS_SOF: target awake (`on_resume`). A RESUME alone is not enough here: the healthy `waking` rows wait for the host's SOFs too, and EVENTS_SOF is readable in quarantine | nothing: no USB task, packet callback or event write runs in quarantine; only INTENCLR.SOF (ownership) |
| Nordic DMA quarantine, SUSPEND latched alone, or idle evidence in `waking` | nothing: quarantine never reports a suspend | nothing | stay `waking` | as above |
| Nordic detach (VBUS absent or USBREMOVED latched at the top of a poll), healthy | `bus_state = awake` without `on_resume`, plus INTENCLR.SOF; then the existing VBUS-loss retirement (teardown clears LOWPOWER or USBPULLUP and ENABLE; endpoint state, `halted`, `opened` and `isochronous` are retired) and `on_bus_reset` (Nordic lifetime) | same: detach is not a resume. Core's reset rule reports the resume to the application from `on_bus_reset`; a custom controller sees only `on_bus_reset` | same | — |
| Nordic detach, in quarantine | `bus_state = awake` and `power = .detached` without `on_resume`; no USBD register write but INTENCLR.SOF; the retirement and `on_bus_reset` as when healthy. The application sees `is_connected()` false. Host tests only: on the target the fault has already reset the system | same | same | — |
| Suspend at first attach with an idle bus, or at detach on a board without VBUS sensing (RP2040 datasheet §4.1.2.8.4 note; RP2350 §12.7.3.8.4; rp2xxx forces VBUS detect). Nordic: a SUSPEND at attach before the host's first reset | `on_suspend` is reported; the application must tolerate it | idempotent (no callback) | n/a: `waking` needs a configured device | — |

**rp2xxx level.** The rp2xxx rows rest on SIE_STATUS.SUSPENDED being a live level that reads 1 while
the bus is suspended and 0 otherwise (with the short lag on a host-initiated resume described below),
including right after the acknowledgment write. The
datasheets do not say so outright: RP2040 lists the bit as WC ("Bus in suspended state", §4.1.4
SIE_STATUS) and RP2350 as RO, and both say DEV_SUSPEND is "Set when the device suspend state changes.
Cleared by writing to SIE_STATUS.SUSPENDED". The same RP2040 register marks SPEED, which is plainly a
level, as WC too. H5 confirmed that acknowledging DEV_SUSPEND leaves the live level intact on both
chips. Reading the level after INTS makes it the newest fact in the sample. Since
the level is read on every poll, a cause cleared by the acknowledgment write in the instructions
after the read costs nothing: the next poll reads the level again.

On the XIAO RP2040 the level lags in one case. On a host-initiated resume from `suspended`, the
level stays 1 for a short time after the host's K starts and drops to 0 when DEV_RESUME_FROM_HOST
latches. A poll in that interval sees level 1, no cause and an unchanged frame, so from `suspended`
its target is `suspended` with no callback, and the next poll's level 0 (or a frame change) reports
the resume: the report is delayed by at most a poll gap, not lost. The ignored-wakeup rule reads the
level only in `waking`, and there it read 0 throughout the host's K that follows the device's own
drive, so the rule is unaffected. A `signal_resume` called in that interval also passes its level,
cause and frame checks and can drive K over the host's K; the host's SOFs then end `waking` through
the SOF rule, the same outcome as the residual window at the end of the rp2xxx `signal_resume` cell.

If a future test shows that SUSPENDED is not a live level on a chip, that chip's suspend reporting
returns to design. TinyUSB's reading (`dcd_rp2040.c`: every DEV_SUSPEND is a
suspend, DEV_RESUME_FROM_HOST a resume, no level) is the candidate, but it cannot recover a cause the
acknowledgment clears, so it would need its own review rather than a fallback row here.

**Nordic, both bits together.** From `awake` the pair is ambiguous: suspend then resume leaves the
bus active, and the other order needs suspend, resume, suspend (at least 3 ms idle, activity and 3 ms
idle) inside one poll gap. nrfx resolves the pair as suspend then resume (`nrfx_usbd.c` v4.7.1,
`ev_usbevent_handler` tests SUSPEND before RESUME). A poll gap under 6 ms while awake rules the other
order out; that is inside the 7 ms gap the suspend current already needs (timing budget). From
`suspended` the order is unknown too, because a SUSPEND can latch unread during low power (the gate returns before EVENTCAUSE is read; whether a foreground ForceNormal also raises one is unknown: H9 could not exercise it, because the class writes it issued during suspend were refused with the IN endpoint busy); the port
takes the same safe side, `awake`, so that a resume is never lost and low power is never entered on
an active bus. The cost, if the bus really went idle again, is the suspend current until the next
SUSPEND. An application that sleeps on the USBD IRQ (`docs/design/interrupts.md`, Nordic's
IRQ-to-foreground handoff) polls when USBEVENT wakes it; a poll within 3 ms of that wake rules the
idle-again case out, and nothing else constrains the poll gap while suspended.

**Nordic RESUME coverage.** "If the host resumes bus activity with or without a RESUME condition
... the USBD peripheral will generate a USBEVENT event, with RESUME bit set in register EVENTCAUSE"
(nRF52840 PS v1.1 §6.35.7.2). Anomaly 211 is the exception: a host that resumes with SOFs alone can
leave the device in suspend too long; the port does not work around it (existing,
`port/nordic/nrf5x/src/hal/usbd.zig:USBD.bus_active`), so the resume is reported late, on the host's
next traffic. EP0SETUP and USBRESET are counted as resume evidence anyway, because in quarantine and
in step 3 they can be seen before the EVENTCAUSE read that would carry RESUME.

**Nordic quarantine.** A DMA fault resets the system. Where `run_easydma` detects the timeout,
`quarantine` revokes the lifetime (`detached`) and requests a system reset (AIRCR.SYSRESETREQ),
which does not return, so on the target no USB code runs after the fault. In the host tests the
reset only counts the call and returns, and the instance stays quarantined (`dma.faulted`) for the
rest of the test. The quarantine rules in this document (the quarantine rows above, `signal_resume`'s
`error.Timeout`, `ep_halt`'s `error.Unavailable`) describe that state. In it no USB task,
packet callback or event write runs. The quarantined poll still reads VBUS and the removal latch and still reconciles, but
only toward `awake`: wake evidence (in `waking`, host evidence only: EP0SETUP, USBRESET or EVENTS_SOF, not RESUME alone) while `bus_state` is not `awake` reports one resume, and
nothing reports a suspend or ends `waking` silently. Evidence that stays latched can then only push
toward the state already published, so re-reading it on every later poll is harmless. This covers a
fault inside `poll` (its exit passes through `reconcile`) and a DMA timeout in foreground endpoint
I/O (the next poll's quarantine return passes through `reconcile`).

### Suspend entry points × phases

The columns are the port's `bus_state`; core's own checks come first where noted.

| Call | `awake` | `suspended` | `waking` |
| --- | --- | --- | --- |
| `remote_wakeup` (core) | `error.NotSuspended` | checked in this order: `error.NotSupported` without `signal_resume`; `error.NotConfigured`; `error.NotEnabledByHost`; then the port; success enters `waking` | core in `waking` passes the call to the port after the same three checks; the port decides (next rows) |
| port `signal_resume`, rp2xxx | `error.NotSuspended` | A handle that no longer owns USBCTRL (retired by `deinit` or a later `init`) returns `error.NotSuspended` before touching a register: its `bus_state` is not the bus the next owner drives. Otherwise wait until 5 ms have passed since `suspended_at` (the full T_WTRSM counted from the latest evidence, because the datasheets give no detection time; `hal.time` counts microseconds). Then read INTS: if DEV_RESUME_FROM_HOST, SETUP_REQ or BUS_RESET is set, return `error.NotSuspended` and leave the flags (and any DEV_SUSPEND) for the next poll, which refreshes `suspended_at` (RP2350 can leave suspend on K or SE0 without a qualified resume, RP2350 datasheet §12.7.5, DEV_LS_WAKE_FIX). BUFF_STATUS is not checked: a deferred bit can stay set with no new bus activity, and a new completion needs host traffic, which the SOF check below catches. Then read SOF_RD: a frame number other than `last_frame` (the last poll's) returns `error.NotSuspended` and leaves the change for the next poll, which reports it as activity. Then read SIE_STATUS.SUSPENDED: 0 returns `error.NotSuspended`. A DEV_SUSPEND that passes these checks is the suspend already published, latched after the level the poll read (before the call or during the wait): acknowledge it alone (SIE_STATUS.SUSPENDED, as the poll does), set `suspended_at` to the time after that write, wait the 5 ms again and repeat the reads. The next poll then sees no cause, `bus_state` is unchanged and core gets no second `on_suspend`. A DEV_SUSPEND pending at the repeated read means the suspend state changed inside the restarted guard: return `error.NotSuspended` and leave it for the next poll, so a call waits at most two guards. Otherwise record `wake_frame` and `wake_started`, set `bus_state = waking`, clear `suspended_at` and set the self-clearing SIE_CTRL.RESUME (RP2040 datasheet §4.1.4 SIE_CTRL; RP2350 §12.7.3.8.4). A few instructions remain between the last read and the RESUME write during which host activity can arrive; no register lets the check and the drive be one access, so this window is a documented residual, and the host's own resume then ends `waking` through the SOF rule. | `error.NotSuspended`: a wakeup is in progress |
| port `signal_resume`, nrf5x | `error.NotSuspended` (or `error.Timeout` in quarantine, checked first) | If `dma.faulted`, return `error.Timeout` before touching the peripheral. Check live VBUS before attempting to wake the peripheral. Enable CYCCNT and check that it advances. If it is unavailable or already stalled, return `error.Timeout` with the port and core still suspended and LOWPOWER, INTEN.SOF, EVENTS_SOF and USB notifications untouched. If `low_power`, call `leave_low_power` (ForceNormal and USBWUALLOWED, inside `errata.pre_wakeup`/`post_wakeup`). Once in normal mode, clear EVENTS_SOF before enabling INTEN.SOF, then wait 352,000 DWT cycles (5.5 ms at the assumed clock, timing budget). Recheck live VBUS, `bus_active()` and EVENTS_SOF. Continued host SOFs re-latch during the wait and return `error.NotSuspended`, with the SOF left pending for poll. A SOF-only episode (anomaly 211) that ended before the call and stays idle loses one unreported resume/suspend pair, and the wakeup can proceed after the idle guard. Every exit after the counter check succeeds runs the notification tail. Between the last recheck and DPDMDRIVE a few instructions remain during which host activity can arrive, as on rp2xxx; this window is a documented residual, and the host's own resume then ends `waking` through its SOFs. Absent VBUS on either check, or pending RESUME, SETUP or USBRESET, returns `error.NotSuspended` before DPDMDRIVE; the next poll handles the detach or bus event. Both checks read live VBUSDETECT only, not POWER.EVENTS_USBREMOVED, which is left for poll to consume (Nordic lifetime). Residual: if VBUS dips and returns with no poll in between, both checks can pass and the call can drive K on an attachment that the next poll retires; that poll finds the removal latch and detaches as usual. A wake timeout without live VBUS loss or RESUME, SETUP or USBRESET returns `error.Timeout` and leaves INTEN.SOF disabled in low power. If CYCCNT stalls during the idle guard, the call returns `error.Timeout` in normal mode with INTEN.SOF enabled and any newly latched SOF preserved. Errors before the drive leave the port and core suspended. To start the drive, set `bus_state = waking`, clear the SUSPEND cause (W1C), set DPDMVALUE = Resume, issue TASKS_DPDMDRIVE (nRF52840 PS §6.35.7.3; nrfx v4.7.1 `nrfx_usbd_wakeup_req` and `ev_usbevent_handler` on WUREQ), wait 384,000 DWT cycles for the drive to end, then clear RESUME (W1C), preserve any SOF for poll and run the notification tail. Each wait is bounded by one register read per requested cycle. If the post-drive counter stalls, the read bound still takes at least 384,000 CPU cycles before the RESUME clear, then the call returns `error.Timeout` with the port in `waking` and core still suspended. The next polls resolve host activity or an ignored wakeup as usual. SUSPEND is not cleared after the drive: by the model above none can latch between the pre-drive clear and the end of the drive, and a later one is the ignored wakeup's evidence, so a preempted wait loses no SUSPEND. Residual: if the wait is preempted past the ignored wakeup's SUSPEND and the host then starts its own resume K before the RESUME clear, that clear removes the host's RESUME, and the resume is reported late (on its SETUP, a reset or a re-latched RESUME), the same outcome class as anomaly 211 below. **Notification tail** (every exit after the counter check succeeds): clear EVENTS_USBEVENT, then read EVENTCAUSE (SUSPEND, RESUME and USBWUALLOWED, the bits `poll` consumes); if any is set, pend the USBD IRQ (`cpu.interrupt.set_pending(.USBD)`) whether or not it is enabled now. Clearing first means a cause that latches after the read raises USBEVENT again; the pend covers one that latched before. The pend is set while the IRQ may be masked: in the IRQ-driven handoff the handler masks the IRQ and foreground polls before re-enabling it (`usbd.zig:USBD.poll`), and `remote_wakeup` can run between that poll and the re-enable, so the tail must cover a call made there. That a pend set on a disabled IRQ is taken when it is enabled is the Cortex-M NVIC set-pending behaviour; no Arm document is cited here yet. H9 on the XIAO nRF52840 saw a USBD IRQ that became pending while masked taken on unmask; a call that finds a cause at the tail's read, so that the tail itself pends the IRQ, did not occur on hardware and rests on host tests. A pended IRQ that is not taken on re-enable returns this tail to design. A polled application never enables the IRQ, and an unneeded pend only costs one empty poll. `signal_resume` does not mask the USBD IRQ itself. `remote_wakeup` therefore blocks on Nordic for the idle guard and the drive wait after normal mode is reached (736,000 DWT cycles, 11.5 ms at the assumed clock), plus the time to leave low power when the call starts there. The software T_WTRSM guard above does not rely on Nordic's HTML-edition wording that the Resume value handles the idle wait. The drive length is the hardware's preset ("50 us or 5 ms, depending on bus state", `mdk/nrf52840_bitfields.h`, DPDMVALUE); a 50 us drive (below T_DRSMUP's 1 ms minimum) or one longer than 6 ms would return this cell to design. It is not measured on the bus (no scope measurement, by the maintainer's decision). H7 on the XIAO nRF52840 saw SUSPEND latch again about the spec's 3 ms idle after the end of an assumed 5 ms drive, which is consistent with the 5 ms preset and not the 50 us one; that is an inference, not a measurement. | `error.NotSuspended` (or `error.Timeout` in quarantine, checked first) |
| class I/O (`ep_writev`, `ep_readv`, `ep_listen`) | as today | as today (port-specific, existing: rp2xxx arms the buffer, Nordic wakes the peripheral first). A Nordic DMA timeout here resets the system; in the host tests it leaves its evidence for the next poll. | as today |
| `ep_halt` (`ep_set_stall`) | as in Halt in the ports | same (H8 passed on the Pico 2 W (RP2350) and the XIAO RP2040 (RP2040 B2); Nordic wakes the peripheral first) | same |
| any controller call from inside `on_suspend` or `on_resume` | not allowed: the callbacks run inside `poll` (consumer trace). A debug build asserts it; a release build's result is unspecified | same | same |
| SET/CLEAR_FEATURE(DEVICE_REMOTE_WAKEUP) | set/clear the bit if the configuration advertises `can_remote_wakeup`, else request error | (arrives as a SETUP, which the port reconciles to `awake` first) | same |
| GET_STATUS(device) | self-powered and remote-wakeup bits | same | same |

`DeviceCapabilities.supports_remote_wakeup` is set by a port that supplies `signal_resume`, and a
configuration that advertises `can_remote_wakeup` on a port without it is a compile error.
rp2xxx enables DEV_SUSPEND and DEV_RESUME_FROM_HOST in INTE so that `poll` sees them in INTS.

On Nordic, an application that stops HFXO in `on_suspend` must restart it before `remote_wakeup`,
class I/O or host-initiated resume (nRF52840 PS v1.1 §6.35.7.1). Packet handling follows `on_resume`
within a poll (step 3), but the controller may already be taking packets in hardware. Keep HFXO
running if the application cannot restore it before host activity.

### Suspend timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Idle time before the device suspends | 3 ms (spec); the controllers' detection time is not given | USB 2.0 §7.1.7.6; RP2040 datasheet §4.1.2.8.4 gives no figure | port detection (hardware) |
| Suspend current reached within | 10 ms after bus idle, so 7 ms after a 3 ms detection | USB 2.0 §7.1.7.6 | the application's `on_suspend`; entering suspend uses the controller's detection alone (rp2xxx level, Nordic SUSPEND), so meeting it needs a poll at most every 7 ms while awake, tighter than the existing 10 ms poll gap. The 7 ms assumes a 3 ms detection; H5 found about 3 ms on RP2350 and on RP2040, and H9 found about 3 ms on the XIAO nRF52840 (from the last SOF to the poll that found SUSPEND, so poll latency included), as assumed. A longer one tightens this bound by the difference |
| Nordic poll gap while awake | under 6 ms for the co-latched SUSPEND+RESUME rule from `awake`; beyond it the device can stay `awake` on a suspended bus until the next SUSPEND | this design | Nordic applications using suspend |
| Nordic poll gap in `waking` | under 3 ms for a polled application (the SOF-and-SUSPEND rule); an IRQ-driven one is woken by the SOF interrupt | this design | Nordic remote wakeup |
| Nordic poll after a USBEVENT wake while suspended | within 3 ms, for the co-latched rule from `suspended`; beyond it the same residual | this design | Nordic applications that sleep on the USBD IRQ |
| Nordic poll gap for the reset rule | under 3 ms: then a SUSPEND found with a USBRESET cannot have come after the reset, whenever in the reset USBRESET is raised (the MDK says only that a reset condition "has been detected"); beyond it a real suspend after the reset can be lost and the device stays `awake` in normal mode until the next SUSPEND | this design | Nordic reset handling |
| rp2xxx poll gap | none for correctness: level and frame are read on every poll, so a longer gap only delays a report; a resume and re-suspend inside one gap gives one extra alternating pair | this design | rp2xxx applications using suspend |
| Idle before remote wakeup (T_WTRSM) | 5 ms | USB 2.0 §7.1.7.7, Table 7-14 | rp2xxx: 5 ms after `suspended_at` on `hal.time`, counted again from a DEV_SUSPEND that `signal_resume` acknowledges. Nordic: 352,000 DWT cycles in normal mode, including after the last pre-call SOF. H6 on the XIAO RP2040 and the Pico 2 W (RP2350) saw the drive start after at least the 5 ms guard on the device's clock; on the XIAO nRF52840 the drive start, estimated from the cycle counter at the call's return, also came after the guard for a wakeup at the suspend event; the physical bus idle before the drive is not measured (no scope), and is covered by host tests only |
| Device resume drive (T_DRSMUP) | 1 ms to 15 ms | USB 2.0 §7.1.7.7, Table 7-14 | rp2xxx: the hardware times SIE_CTRL.RESUME (no duration in the datasheet). Not measured on the bus (no scope); the device's own K, read from LINE_STATE on the device, lasts well inside 1–15 ms. Nordic: DPDMVALUE Resume drives K "for a timing preset in hardware (50 us or 5 ms, depending on bus state)" (`mdk/nrf52840_bitfields.h`, DPDMVALUE); the 5 ms case is the suspended bus, unverified against the PS and not measured on the bus; H7's SUSPEND timing is consistent with it (inferred, `signal_resume` cell) |
| Host resume drive after a remote wakeup | at least 20 ms (T_DRSMDN), no maximum, then SOFs | USB 2.0 §7.1.7.7, Table 7-14 | why the ignored-wakeup rule waits for idle evidence, not a timeout |
| Drive certainly ended, then idle | `wake_started` + 15 ms (T_DRSMUP maximum) + 3 ms (idle before suspend), and a second idle sample 3 ms later | USB 2.0 §7.1.7.6, §7.1.7.7, Table 7-14 | the rp2xxx ignored-wakeup rule; no upper bound is placed on the host's K (T_DRSMDN has only a minimum). Nordic needs no clock for this: its SUSPEND is the 3 ms idle |
| Nordic waits in `signal_resume` | 352,000 cycles before the drive and 384,000 after it. At 64 MHz these are 5.5 ms and 6 ms. At 10% above 64 MHz these are 5 ms and about 5.45 ms | 64 MHz with a 10% fast-clock allowance is a design assumption. On the XIAO nRF52840 the DWT counter ran close to 64 MHz against the 32 kHz RTC, awake and in suspend, inside that allowance | Clear stale EVENTS_SOF before the pre-drive wait. Preserve live SOF on refusal and preserve SOF and SUSPEND through the post-drive wait. H7 saw SUSPEND latch again after an ignored drive and survive to the next poll |

### Suspend spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| USB 2.0 §9.4.9 | SET/CLEAR_FEATURE(DEVICE_REMOTE_WAKEUP) is accepted only when the configuration advertises it. | `core/src/core/usb.zig` "remote wakeup feature requests require an advertised capability" |
| USB 2.0 §9.4.5 | GET_STATUS(device) reports the remote-wakeup bit as the host last set it; reset clears it, SET_CONFIGURATION does not. | `core/src/core/usb.zig` "remote wakeup status survives configuration selection and clears on reset" |
| USB 2.0 §7.1.7.5 | A bus reset ends a suspend, reporting the resume. | port tests "rp2xxx bus reset reports resume from suspend and from a wakeup in progress" and "Nordic bus reset reports resume from suspend and from a wakeup in progress" |
| USB 2.0 §7.1.7.7 | `remote_wakeup` is refused unless suspended, configured and enabled, in the stated order; rp2xxx drives K no sooner than 5 ms after the latest suspend evidence; the resume is reported only on host SOFs or traffic. | `core/src/core/usb.zig` "remote wakeup checks phase, support, configuration and host permission in order"; port tests "rp2xxx remote wakeup waits T_WTRSM and reports resume only on host activity" and "Nordic remote wakeup waits T_WTRSM and reports resume only on host activity" |
| — (contract) | Within one attachment, `on_suspend` and `on_resume` alternate, for core and for a custom controller; an ignored wakeup reports nothing, and a Nordic detach reports only `on_bus_reset`. | port tests "rp2xxx a counting controller sees suspend and resume alternate" and "Nordic a counting controller sees suspend and resume alternate" |

### Suspend regression tests

Host tests run the port poll entry points with fake registers that can change between operations.
The Evidence list identifies physical behavior that requires hardware. All host rows must pass
before the hardware run.

| Port | Interleaving | Expect |
| --- | --- | --- |
| rp2xxx | SETUP latched after the INTS read, then 3 ms idle before the level read (level 1; needs the poll preempted between two adjacent reads) | this poll reports the suspend; the next poll reports a resume, dispatches the SETUP and ends suspended again. Final state suspended, callbacks alternate, nothing lost |
| rp2xxx | completion latched after the level read (dispatched in the same poll), level 1 | `on_resume` before the completion; this poll ends suspended (`on_suspend`); the next poll's level 0 gives `on_resume` |
| rp2xxx | level flips between the level read and the acknowledgment write, both directions | the next poll reports the new state from the level; no transition lost |
| rp2xxx | resume, SOFs only (no packets), new suspend within one poll gap, from `suspended` | frame changed: `on_resume`, then `on_suspend` at the next poll; `suspended_at` refreshed |
| rp2xxx | a deferred BUFF_STATUS bit stays set across a suspend | `signal_resume` is not refused for it |
| rp2xxx | DEV_SUSPEND latches after the poll published suspend from the level, before `signal_resume` or during its guard; no other cause, frame unchanged, level 1 | only that cause acknowledged, the drive starts a full guard after the acknowledgment; the next poll reports no second `on_suspend` |
| rp2xxx | a second DEV_SUSPEND latches inside the restarted guard | `error.NotSuspended`, the cause left for the next poll, which refreshes `suspended_at` without a callback |
| rp2xxx | DEV_SUSPEND beside DEV_RESUME_FROM_HOST, SETUP_REQ or BUS_RESET, or with level 0 or a changed frame | `error.NotSuspended`, nothing acknowledged |
| both | after `signal_resume`, SUSPENDED level 0 / RESUME cause from the device's own drive, frame unchanged | stay `waking`, no callback |
| both | after `signal_resume`, a host SOF (rp2xxx frame change, Nordic EVENTS_SOF) | one `on_resume`; core `awake` |
| both | after `signal_resume`, ignored-wakeup evidence (rp2xxx: two idle samples from 18 ms; Nordic: a SUSPEND latched after the drive) and no SOF | `bus_state = suspended`, no callback; a second `remote_wakeup` then reaches the port and succeeds; core never reports a second `on_suspend` |
| both | after `signal_resume`, the host drives K for 100 ms (rp2xxx level 0, Nordic no SUSPEND), then SOFs | stays `waking` through the K, no low power; one `on_resume` at the first SOF |
| Nordic | a SUSPEND latched before DPDMDRIVE, read in `waking` | not taken (cleared before the drive): stays `waking` |
| Nordic | in `waking`, SUSPEND and RESUME in one read, no SOF | stays `waking`, normal mode, no low power |
| Nordic | SOFs continue through the pre-drive wait | live SOFs re-latch, `error.NotSuspended`, no DPDMDRIVE and the next poll reports `on_resume` |
| Nordic | SOFs stop before the call and stay stopped, with a stale EVENTS_SOF and SUSPEND pending in normal mode or behind the low-power gate | clear stale EVENTS_SOF before enabling INTEN.SOF so the stale latch does not pend the IRQ, drive K after the idle guard and stay `waking` without a callback |
| Nordic | ForceNormal times out with a stale EVENTS_SOF latched | `error.Timeout`, low-power state and stale latch retained, INTEN.SOF disabled and no DPDMDRIVE |
| Nordic | CYCCNT unavailable or stalls before or after DPDMDRIVE | bounded `error.Timeout`. A failed initial counter check preserves the USB registers and sends no drive. A stall during the idle guard sends no drive and runs the notification tail. A post-drive stall runs the notification tail and stays `waking` until poll finds host activity or ignored-wakeup evidence |
| Nordic | quarantine while `waking`, then leaving `waking`, by a SOF and by detach | INTEN.SOF cleared; no IRQ storm |
| Nordic | `signal_resume` post-drive wait preempted, host ignores | the SUSPEND that latches 3 ms after the drive ends is kept. The next poll takes the ignored-wakeup exit |
| Nordic | host SOF arrives before the post-drive wait returns | EVENTS_SOF stays latched for the next poll, which reports one `on_resume` |
| Nordic | after `signal_resume` (success and refusal), IRQ-driven loop with the IRQ masked during the call | with no cause, EVENTS_USBEVENT clear and the IRQ not re-entered repeatedly (at most one empty poll: the device's own RESUME can already have pended it in the NVIC); with a cause latched before the tail's read (a pending RESUME, a SUSPEND), the IRQ is pended and fires on re-enable; a cause latching after the read raises USBEVENT again |
| Nordic | `signal_resume` called with the USBD IRQ enabled (handler fires mid-call on USBWUALLOWED or the own RESUME and masks it) | the tail still runs; the result is one poll, no lost cause, no repeated entry |
| Nordic | stale SUSPEND before the drive, host takes over (K, no SOF yet) | SUSPEND cleared before DPDMDRIVE, so none is kept; stays `waking`, no low power |
| Nordic | `suspended` normal mode, EVENTS_SOF and SUSPEND in one poll | `on_resume`, normal mode |
| rp2xxx | bus reset from `awake`, with level 0 through SE0 as observed in H5 on both chips | reset callback only |
| Nordic | after `signal_resume`, host SOF and SUSPEND in one poll | one `on_resume`, normal mode |
| Nordic | SUSPEND alone with an EP0SETUP (no RESUME) from `suspended` in normal mode | `on_resume`, SETUP dispatched, no `on_suspend`, no low power |
| rp2xxx | SOF-only resume and re-suspend within one gap, no causes | `awake` then `suspended`; `signal_resume` not refused afterwards |
| both | after `signal_resume`, a SETUP arrives | `on_resume` before the SETUP is dispatched |
| Nordic | RESUME latched during DMA, fault in each packet path (pending IN load, EP0 IN, EP0 OUT, data IN callback, data OUT DMA and callback) | one `on_resume`, from the exit `reconcile` |
| Nordic | from `suspended`, foreground IN write after a successful wake, DMA times out with RESUME latched | the next poll's quarantine return reports one `on_resume` |
| Nordic | RESUME known from the low-power gate or sampled in normal mode, with EP0DATADONE and EPDATA pending | `on_resume` before either completion |
| Nordic | EP0 OUT callback submits IN and faults DMA during a resume from low power | one `on_resume` before the OUT callback, with no second resume on the quarantine return |
| Nordic | SETUP or USBRESET latched after their checks, RESUME absent, then a DMA fault | one `on_resume` |
| Nordic | VBUS absent at the top of a poll with RESUME, SETUP or USBRESET pending, healthy and quarantined | no `on_resume` from the port, only `on_bus_reset`; nothing dispatched, `bus_state` `awake` before `on_bus_reset`; quarantined: no USBD register write but INTENCLR.SOF, `is_connected()` false |
| Nordic | USBREMOVED latched while suspended in low power, VBUS already back | the detach as above: LOWPOWER and INTEN.SOF cleared, `bus_state` `awake` before `on_bus_reset` |
| Nordic | while suspended, a SETUP superseded by a newer SETUP or a reset before dispatch, with a SUSPEND latched | `on_resume` at the first SETUP; no `on_suspend`, no low power; the next poll dispatches the newer SETUP or the reset |
| Nordic | VBUS absent at the exit of a low-power poll whose top read saw it present | nothing different from VBUS present: the next poll's top read handles the detach |
| Nordic | VBUS lost between the two checks of `signal_resume` | `error.NotSuspended`, no DPDMDRIVE |
| Nordic | SUSPEND latched at unplug, then re-attach | no `on_suspend` from the stale cause |
| Nordic | SUSPEND latched unread during low power (a class write's ForceNormal), then host RESUME | one `on_resume`, normal mode, no `enter_low_power` |
| Nordic (hardware timing in H6) | `remote_wakeup` immediately after the poll that reports `on_suspend` | the drive starts after the 352,000-cycle guard and after at least 5 ms of physical bus idle |
| both | custom controller without `on_suspend`/`on_resume`, and one counting them across suspend, resume, ignored wakeup and detach | compiles and runs; counts alternate within an attachment |

### Suspend consumer trace

| Consumer | Uses | Notes |
| --- | --- | --- |
| Custom port controller | `on_setup_req`, `on_buffer`, `on_bus_reset` | Both ports detect optional `on_suspend` and `on_resume` with `@hasDecl`. The port's `reconcile` alternates them within an attachment, so a custom controller needs no state of its own and no `suspended()` query. |
| Application (`Options.on_suspend`, `on_resume`) | cut and restore power | Called from poll in foreground; must not call back into the controller. |
| Application (`remote_wakeup`) | wake a sleeping host (HID key, sensor event) | Returns an error naming why it was refused; `error.NotSuspended` while the port's wakeup is in progress, and it may be retried once the port has seen the bus idle again. |
| `examples/raspberrypi/rp2xxx/src/usb_suspend.zig` (from #1138, annotated) | both | hardware test target |

### Suspend hardware tests

Two hosts ran these tests. A Windows host (usbser selective suspend) suspends and resumes the device
but never enables remote wakeup, so a `remote_wakeup` there is refused with `error.NotEnabledByHost`,
as core's rule requires. A Linux host (runtime autosuspend with the cdc_acm tty open, which arms
remote wakeup) sits behind an onboard hub. No scope measurements of D+/D- are taken, by the
maintainer's decision.

| Id | Board | Check |
| --- | --- | --- |
| H5 | Pico or XIAO RP2040 (RP2040), Pico 2 W (RP2350), each separately | Record which of DEV_SUSPEND and DEV_RESUME_FROM_HOST latch on entering and on leaving suspend, and SIE_STATUS.SUSPENDED read before and immediately after the acknowledgment each time. Pass if it remains a live level after the write, 1 while suspended and 0 while awake. Also record the time from the last SOF to level 1, the level and LINE_STATE during a bus reset from `awake`, the level during the host's resume K, after a bus reset from suspend, and whether SOFs alone leave suspend. Return to design for a chip if the level reads 1 on an active bus after any leave path, or during the host's resume K (the rp2xxx ignored-wakeup rule needs 0 there); if it reads 1 during a reset's SE0 from `awake`, add the LINE_STATE entry condition (rp2xxx read order) and review it. The rp2xxx rows depend on this test. Result on the Pico 2 W (RP2350): passed for entry (DEV_SUSPEND latches, the level reads 1 in the same sample that first finds 3 ms without a SOF, so detection takes about the spec's 3 ms, and the level stays 1 after the acknowledgment clears DEV_SUSPEND), for a bus reset from suspend (the level reads 0 at the reset; neither DEV_SUSPEND nor DEV_RESUME_FROM_HOST latches on that exit) and for a reset from `awake` (the level stays 0 through the SE0); LINE_STATE reads 1 for J and 0 for SE0. H5 did not exercise the host's resume K or a SOF-only resume (that host resumed by reset); no available host produces a SOF-only resume. Result on the XIAO RP2040: passed; suspend entry, the acknowledgment and reset from suspend matched the RP2350, and the level stayed 0 through the reset's SE0. H6 on the XIAO RP2040 and the Pico 2 W (RP2350) read the level during the host's K that follows the device's own drive: 0 throughout on both. That is the K the ignored-wakeup rule reads, so the criterion holds. On a host-initiated resume from `suspended` on the XIAO RP2040 the level lags the start of the host's K, which is outside the K the criterion reads. |
| H6 | Pico 2 W (RP2350), XIAO RP2040, XIAO nRF52840 | Remote wakeup from a host suspend wakes the host: one `on_resume` arrives and `suspended()` is false, including for a host that resumes with SOFs alone. Separately verify resume with IN-only HID traffic. On each RP chip record SIE_STATUS.SUSPENDED during the host's resume K; a 1 there returns the rp2xxx ignored-wakeup rule to design (H5's criterion). On Nordic, an idle suspended bus in normal mode (after ForceNormal) must leave EVENTS_SOF clear after the guard clears it. A SOF recurring on the idle bus returns the SOF rule to design. Measure the resume drive with a scope. On Nordic measure the DWT-based guard and drive-wait duration against the assumed clock and fast-clock allowance, including the clock configuration used in suspend. A wakeup issued at the suspend event must start no earlier than 5 ms after bus idle. Repeat with SOFs continuing through the guard and with a SOF-only episode that stopped before the call (including from low power). Record EVENTS_SOF around the clear and check that only the stopped stream permits the drive. Confirm that SOFs received before the post-drive wait ends still reach poll. With a controllable host, hold resume K for 100 ms and verify Nordic stays waking until the first host SOF. Result on the XIAO RP2040 and the Pico 2 W (RP2350) with the Linux host: passed. A remote wakeup requested well after suspend and one requested at the suspend event itself both wake the host, with one `on_resume` each, and the drive starts after at least the 5 ms idle guard. SIE_STATUS.SUSPENDED reads 0 throughout the host's resume K that follows the device's drive, so the rp2xxx ignored-wakeup rule stands on both chips. The wakeup at the suspend event is the case that can reach the path where DEV_SUSPEND latches after the poll that reported the suspend, which the `signal_resume` acknowledgment handles (Suspend ownership); it passed with the acknowledgment in place. Result on the XIAO nRF52840 with the Linux host: passed. A remote wakeup requested well after suspend and one requested at the suspend event itself both return success with remote wakeup armed by the host and wake it, with one `on_resume` each; the drive start, estimated from the cycle counter, comes after the idle guard. The guard on the idle suspended bus in normal mode leaves EVENTS_SOF clear (no SOF re-latches to refuse the drive), and the port stays `waking` until the host's SOFs, then reports the resume. The delayed wakeup also passes in the IRQ-driven loop. Not run: resume with IN-only HID traffic. Not run on any board, because no available host produces it: a SOF-only resume, a resume K held for 100 ms, and SOFs timed inside the guard or the post-drive wait (the Linux host's hub times resume signalling). Drive length and physical idle are not scope-measured. These cases rest on host tests only. Device-side evidence stands in partly (Suspend timing budget): the rp2xxx K read from LINE_STATE, the Nordic SUSPEND timing after a drive and the Nordic DWT rate. |
| H7 | Pico 2 W (RP2350), XIAO RP2040, XIAO nRF52840 | Remote wakeup the host ignores (remote wakeup not armed on the host side): no `on_resume` (on Nordic: no EVENTS_SOF from the device's own drive; a SOF here returns the Nordic `waking` rule to design); record what the controller latches during and after its own drive (level, causes, and on Nordic when SUSPEND latches relative to the drive's end) and whether the port returns to `suspended`. On Nordic check the stale SUSPEND is cleared before the drive, then delay poll past the post-drive wait to verify a newly latched SUSPEND survives that wait. If the port returns to `suspended`, a later `remote_wakeup` reaches the hardware again. Result with the Windows host: passed on all three boards. The host never armed remote wakeup and the device drove resume anyway (core alone would refuse with `error.NotEnabledByHost`). Each forced drive returns success, the port goes from `waking` back to `suspended`, and no `on_resume` arrives until the host itself resumes the device. rp2xxx: SUSPENDED reads 0 during the device's own K and reads 1 again about the spec's 3 ms after the K ends, the port returns to `suspended`, and a second call drives again. Nordic: no EVENTS_SOF after the device's own drive, SUSPEND latches again after the drive, the port returns to `suspended`, and a second call reaches the hardware. INTEN.SOF reads 1 while `waking`, 0 after the return to `suspended` and 0 after the host's later resume. The stale-SUSPEND and delayed-poll cases rest on host tests. Host difference: on the Linux host a drive on a suspend the host had not armed is not ignored; the host resumes the device (presumably the hub reflects the resume; every board got one `on_resume` per forced drive there), so this test needs a host like the Windows one. |
| H9 | Pico 2 W (RP2350), XIAO RP2040, XIAO nRF52840 | Repeated host suspend/resume cycles, with and without CDC traffic: one `on_suspend` and one `on_resume` per cycle, counted on the device. On Nordic also record the time from the last SOF to SUSPEND, and whether a class write's ForceNormal during suspend latches a SUSPEND. Observe VBUS detach and re-attach with pending events and confirm the next attachment starts clean. In an IRQ-driven loop, exercise success and refusal with the USBD IRQ masked and enabled on entry. Check pending causes before and after the tail read, delivery on unmask, and at most one empty poll when no cause remains. Check actual INTEN.SOF while waking, after resume or detach, after injecting DMA quarantine, and when a ForceNormal timeout retains low power. Result: one `on_suspend` and one `on_resume` per cycle, with and without CDC traffic, on all three boards with the Windows host, and without CDC traffic on all three with the Linux host (with traffic on, the Linux host did not suspend the device). On the XIAO nRF52840 the cycles also give one pair per cycle on both hosts with the USBD NVIC line unmasked; no USBD interrupt fired in those runs, because neither the HAL nor the test firmware sets an INTEN bit outside `waking`, so they are polled cycles. Nordic DMA quarantine injected while suspended: INTEN.SOF stays clear, `signal_resume` returns `error.Timeout`, and recovery works. Nordic time from the last SOF to SUSPEND: about the spec's 3 ms, as the Suspend timing budget assumes. Nordic INTEN.SOF: 1 while `waking`, 0 after the resume and 0 after an ignored wakeup returns to `suspended`. Nordic notification tail in the IRQ-driven loop, for successful wakeups with the USBD IRQ masked and with it enabled on entry: no cause is pending after the tail's read, so the tail pends nothing; a USBD IRQ that becomes pending while masked is taken on unmask; and each wakeup is followed by at most one empty poll. The only other empty poll comes when the loop first unmasks the line, before any wakeup, for a USBD interrupt already pending at that point. Refusal under the IRQ-driven loop was exercised only as core's `error.NotEnabledByHost`, which returns before the port, and no hardware run found a cause pending at the tail's read; those cases rest on host tests. A cable replug with VBUS held up by the board's supply reads as a suspend, then a resume and a bus reset on re-plug, and the re-enumeration after it is clean: one `on_suspend`, one `on_resume`, then the host's resets and enumeration on the same attachment (VBUS never dropped). Not exercised: whether a class write's ForceNormal during suspend latches a SUSPEND, because the class writes issued during suspend were refused with the IN endpoint busy. Nordic VBUS detach and re-attach, with the chip powered separately and a RESUME cause latched across the detach: the port reports the detach, the stale cause is cleared before the new attachment connects, and the host enumerates the device again. Clearing INTEN.SOF on a detach while `waking` rests on host tests. The ForceNormal timeout case rests on host tests only. |

## Nordic EP0 action racing a new SETUP

The nRF5x port answers each stage of a control transfer by writing a task: TASKS_EP0RCVOUT,
TASKS_EP0STATUS or TASKS_EP0STALL, or TASKS_STARTEPIN[0] / TASKS_STARTEPOUT[0] for EP0 data. Before
each write it reads USBRESET, EP0SETUP and USBRESET again (`ep0_superseded`) and drops the action
if either is set. A SETUP that the host sends after abandoning transfer A can still meet a task
chosen for A. The nRF52840 PS v1.11 gives separate event and task registers and no atomic
check-and-trigger (§§6.35.9, 6.35.13), and the bench measurements below show a second gap: a new
SETUP takes over a task written shortly before EVENTS_EP0SETUP reads set, so no read before the
write can see it. This section designs what the port does instead.

### What the hardware does

The PS's statements, and what the bench measured where the PS is silent. The bench is the probe
under [EP0 race bench](#ep0-race-bench): a XIAO nRF52840 on one Linux host's full-speed hub,
answering EP0 on raw registers. Each bench row ran a few dozen times.

| Question | PS v1.11 | Bench |
| --- | --- | --- |
| Does a task written before a SETUP carry over to it? | Not stated. After a SETUP the controller NAKs IN and OUT "until the software has finished decoding the command [...] and prepared for the next stage" (§6.35.9). | No, for EP0STATUS and for STARTEPIN[0] with its ENDEPIN[0] done, written either with EP0 idle or for a transfer the host had abandoned (K2, SA): B gets no answer. |
| Can a SETUP take over a task written before EVENTS_EP0SETUP reads set? | Not stated. | Yes. EP0STATUS written in a loop until the event reads set completes a no-data B every time (K1). With writes spaced further apart, B completes in a fraction of runs that falls as 1/period; fraction times period puts the width of that interval at roughly one microsecond (K1 sweep, EP0STATUS only). |
| Does a SETUP that takes over a task become visible soon after the write? | Not stated. | Yes for the confirm sequence below: one EP0STATUS per period, then EP0SETUP polled for 256 cycles and EP0STALL written at first sight. B never completed; every SETUP that was not seen within the poll was seen at the next guard, and then B got no answer (CF). |
| What do the tasks do to the request that owns them? | EP0STATUS "Allows status stage" (§6.35.13.20), EP0RCVOUT "Allows OUT data stage" (§6.35.13.19), EP0STALL "Stalls data and status stage" (§6.35.13.21); for IN, "a transaction over USB gets automatically triggered when the EasyDMA transfer is complete" (§6.35.8). | Controls confirm each (C0a–C0e). |
| What happens to IN data whose EasyDMA is running when the SETUP arrives? | Not stated. | The host reads it as B's data (DMAa). |
| Can a STALL written after a stale task still win? | The §6.35.8 Note ("the effect of the stalling control endpoint 0 may be overridden by hardware, in particular when a new SETUP token is received") concerns the next SETUP. | Yes on this host, up to the longest delay tried: EP0STATUS then EP0STALL up to 32 us later (D), STARTEPIN[0] then EP0STALL up to 32 us after ENDEPIN[0] (DI), or EP0STALL written during the EasyDMA (DMAb): the host sees STALL and no EP0DATADONE latches. With the STALL 1 ms later the stale task reaches B: D1000 completes it, and in DI1000 its data stage passes (EP0DATADONE latches) before the late STALL ends it. |
| Does the device recover? | A new SETUP overrides an EP0 stall (§6.35.8, Note). | Yes: after every case the next GET_DESCRIPTOR(device) is answered correctly (K4). |

The capture interval was measured for EP0STATUS only, and the STALL result holds for this host:
its first data transaction after a SETUP ended (EP0DATADONE) no sooner than about 44 us after the
SETUP was seen, and the token that starts it comes earlier, so D32's delay is near this host's
edge, not a margin. A host that sends its token before the STALL can take the stale answer. Both
are open questions.

### Decision

Software cannot prevent the race or see it before the write, but it can see it soon after. So
every EP0 stage task and every EP0 IN load is **guarded, written and confirmed, and overridden
with a STALL if a SETUP appears**:

1. With PRIMASK set (through `microzig.interrupt.critical_sections` with a new site,
   `usbd_ep0`, added to `hal/radio/ble.zig:CriticalSectionSite`, so a BLE image's self-test
   reports the section's length beside the BLE glue's sites), **guard** as today: drop the action if USBRESET or EP0SETUP is
   set.
2. **Write** the task.
3. **Confirm**: poll EP0SETUP and USBRESET for `ep0_confirm_cycles` after the point where the
   action takes effect; on the first EP0SETUP, write TASKS_EP0STALL at once and set `refused`. On
   USBRESET alone, stop polling: poll's reset path runs next, and the request after a reset is a
   new SETUP, which does not inherit the task (first row). **One exception,** read from the
   latched SETUP's registers (valid once EP0SETUP is set, §6.35.8), in which the confirm writes
   no STALL and does not set `refused`, and poll dispatches the request as today: after any
   task, SET_ADDRESS. "The USBD peripheral handles the SetAddress transfer by itself. As a
   consequence, the software shall not process this command other than updating its state
   machine [...], nor initiate a status stage" (§6.35.9, Note), so the port writes no task for
   it, whatever its wLength (`ep0.Control.setup` gives it no data stage), and core updates its
   state. Only BMREQUESTTYPE and BREQUEST are read for this check, so any other STALL is still
   written at once; bRequest 5 with any other bmRequestType is not SET_ADDRESS. A no-data
   request seen during an EP0STATUS confirm is refused like any other: it may have taken the
   status task (K1), and then the host saw it succeed before core decided it, which
   [EP0 stale arms](#ep0-stale-arms) forbids. For EP0STATUS,
   EP0RCVOUT and EP0STALL the action takes effect at the write. For STARTEPIN[0] it takes
   effect at ENDEPIN[0] (§6.35.8), and the IN data is exposed from the start of the EasyDMA (DMAa), so the poll runs from the
   write, through ENDEPIN[0], to `ep0_confirm_cycles` after it. A STALL during the EasyDMA is
   written with the anomaly 199 workaround still applied (nRF52840 Revision 3 Errata, anomaly
   199, as `errata.dma_begin` applies it); DMAb wrote it the same way. `errata.dma_end` follows
   ENDEPIN[0] as today. After a SETUP or a USBRESET sighting during the EasyDMA, the port stops
   watching for SETUP but still waits for ENDEPIN[0] (masked up to the bound below, then
   unmasked), then calls `errata.dma_end`, and quarantines on timeout as today: a task already
   issued keeps EasyDMA through END (§6.35.8, one transfer at a time).
4. Leave the critical section.

The EasyDMA wait can run to the quarantine timeout, which must not happen with PRIMASK set. So the
masked poll for STARTEPIN[0] lasts at most `ep0_dma_masked_cycles`; if ENDEPIN[0] has not come by
then, the section ends and the same wait (`usbd.zig:USBD.wait_ep0_in`) goes on unmasked to
`wait_easydma`'s quarantine bound, checking EP0SETUP on each turn. When EP0SETUP reads set there,
the port enters the section again (the same `usbd_ep0` site), reads the latched request for the
SET_ADDRESS exception and writes the STALL inside it, then leaves it: no interrupt can come
between that check and the write, in which a SET_ADDRESS could replace the request and be stalled.
Turns that see no SETUP stay unmasked. Preemption in that unmasked part only delays the STALL,
and the bench shows a STALL 32 us late still winning on this host.

STARTEPOUT[0] keeps today's handling: the copy only moves a received packet to RAM, and for OUT
"it is up to software to allow the next transaction over USB" (§6.35.8). A SETUP during it is
dropped by the post-DMA check and dispatched normally.

The waits count DWT cycles and also stop after that many loop turns, as `signal_resume`'s waits
do, so a counter that does not run still waits at least that many CPU cycles and at most that many
turns, never hanging with PRIMASK set; with the counter stopped the masked time is that many turns
of a few register reads each, longer than the cycle bound. `USBD.init` enables the counter and
ignores a failure to do so: the turn bounds then govern.

**A refused request.** `refused` is set only by a confirm that saw EP0SETUP for a request other
than SET_ADDRESS, and that SETUP stays latched until poll's SETUP branch clears it, so every EP0
action in between is already dropped by the guard. Poll's SETUP branch, finding `refused`, clears
EP0SETUP and EP0DATADONE as today, clears `refused`, sets `Control` to an inert state (no request,
`stalled`, so every method returns `.none`), and does not dispatch the request to core. It
then writes EP0STALL through steps 1 to 4, so a later request C that replaced the one that took
over the task is not left NAKing until the host times out; only that confirm can set `refused`
again. The exception is a SET_ADDRESS that replaced the refused request before poll read the SETUP
registers: poll clears `refused` and dispatches it as today, and nothing is written for it. The
peripheral answers it by itself whatever the port refused before it, and updating its state
machine is all software does for it (§6.35.9, Note); in this HAL that state is core's.

The request is not dispatched because the host saw it fail, so its side effects (a
SET_CONFIGURATION, or a CLEAR_FEATURE(ENDPOINT_HALT) that resets the device's data toggle and not
the host's) would leave the device in a state the host does not know of. If a host takes a stale
EP0STATUS before the STALL, the request is a no-data one: SET_ADDRESS is served by the exception
in step 3, and any other no-data request has succeeded at the host without being applied on the
device. For a request with a data stage the stale status permits no data, so there is nothing for
such a host to take but the STALL. For STARTEPIN[0] and EP0RCVOUT, a host faster than the STALL
can take the stale data or have its first OUT packet accepted; that request then fails at the host
without being applied on the device, and the host sees the failure. That host timing, and so
whether a no-data request can succeed unapplied, is an open question (H15).

What this gives the issue's "Expected", as the maintainer accepted it (a refused request fails
with STALL and the device answers the next one correctly): a request that takes over an old data,
OUT-stage, status or STALL task fails with STALL instead of taking the old answer; and SET_ADDRESS, which the peripheral
answers by itself, is served after any task. The port cannot tell a takeover from a SETUP
that merely arrived during the confirm, so some refused requests were never taken over (in CF,
roughly half of the SETUPs seen in the poll came later than the takeover interval); each of those
fails once and the next is answered.

**Rejected alternatives.**

- *Re-read once right after the write* (the first draft): a SETUP that took over the task can
  become visible after that read.
- *Dispatch the refused request and suppress only the port's answer*: side effects the host
  believes did not happen, above.
- *Dispatch every request a stale task could not have answered wrongly*: a status task and a
  no-data request were once served this way, but a status the host took before dispatch is a
  success core never decided ([EP0 stale arms](#ep0-stale-arms)). For the other tasks the stale
  task can have given a wrong data stage or an early stall, and the port cannot tell whether the
  host has seen it. SET_ADDRESS is dispatched after any task for another reason: software may not
  answer it.
- *A PPI gate* (a channel group that EVENTS_EP0SETUP disables, gating an EGU-to-task channel): it
  would close on the same event and miss the same interval (an inference, not measured), and it
  takes PPI channels that MPSL images also need.
- *Do nothing more* (TinyUSB, nrfx): a stale answer reaches the host.

### EP0 action phases

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `idle` | NAKing, or finishing the current stage | SETUP dispatch, the end of a confirm | an action is chosen | foreground |
| `guarded` | as `idle` | the critical section is entered | a set event (action dropped, section left) or the write | foreground, PRIMASK set |
| `confirming` | acting on the task for whichever request owns it; for STARTEPIN[0], copying then arming IN | the write | EP0SETUP seen (STALL, `refused`; or nothing for SET_ADDRESS), USBRESET seen, the poll ending, or (STARTEPIN[0]) `ep0_dma_masked_cycles` passing without ENDEPIN[0]. For STARTEPIN[0], a SETUP or a USBRESET sighting before ENDEPIN[0] ends only the SETUP watch: the END wait goes on, masked to the bound, then in `dma_unmasked` | foreground, PRIMASK set |
| `dma_unmasked` | EasyDMA still running | the masked poll ending without ENDEPIN[0] | ENDEPIN[0] (then `errata.dma_end`, and a masked confirm unless the SETUP watch already ended), EP0SETUP seen (STALL and `refused`, or nothing for SET_ADDRESS, decided and written in a critical section entered for it; then the END wait goes on without the SETUP watch), or the quarantine timeout as today | foreground; PRIMASK set from a SETUP sighting through its STALL write |
| `refused` | stalled, unless a newer SETUP overrode the stall | a confirm saw EP0SETUP for a request other than SET_ADDRESS | poll's SETUP branch, or any path that reinitializes the port (reset, detach, enable) | foreground |

### EP0 action ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `refused` (port state, beside `control`) | a confirm (set, never for SET_ADDRESS); poll's SETUP branch, reset branch, detach and the enabling path (clear) | poll's SETUP branch | foreground only; no ISR touches it |
| `control` (`ep0.Control`) | as today; poll's SETUP branch reinitializes it with no request when it refuses | as today | foreground only |
| EVENTS_EP0SETUP, EVENTS_USBRESET | hardware (set); poll (clear) | the guard, the confirm, poll | the confirm never clears them: poll owns both, as today |
| DWT CYCCNT | `USBD.init` (enable); free-running | the confirm wait, `signal_resume` | none needed |

### EP0 action events × phases

| Event | `idle` | `guarded` | `confirming` | `dma_unmasked` | `refused` | Cleared |
| --- | --- | --- | --- | --- | --- | --- |
| EP0SETUP visible | poll dispatches | action dropped | STALL, `refused` (SET_ADDRESS: nothing, poll dispatches); STARTEPIN[0]: the END wait goes on | STALL, `refused` (SET_ADDRESS: nothing, poll dispatches); the END wait goes on | poll consumes it, STALLs, no dispatch; a SET_ADDRESS that replaced the refused request: dispatched, nothing written | by poll, as today |
| SETUP takes over the task before it is visible | n/a | n/a: no write yet | becomes visible during the poll (CF): as above | the data goes to it unless the STALL comes first: as above | n/a: the guard drops actions while EP0SETUP is latched | n/a |
| USBRESET | poll's reset path, which clears a latched EP0SETUP first, undispatched, and keeps one latched after that clear | action dropped | poll stops (STARTEPIN[0]: the END wait goes on); reset path next | the post-DMA check drops the result; reset path next | reset path clears `refused` | by poll, as today |
| EP0DATADONE (a stage the stale task let through) | poll handles it for the current request | n/a | left latched | left latched | the EP0DATADONE branch is skipped while EP0SETUP is latched (`usbd.zig:USBD.poll`); poll's SETUP branch clears it | by poll's SETUP branch, as today |
| ENDEPIN[0] | n/a | n/a | the confirm poll goes on for `ep0_confirm_cycles` | a masked confirm follows | n/a | by `wait_ep0_in`, as `wait_easydma` does for the other endpoints |

### EP0 action entry points × phases

`guarded`, `confirming` and `dma_unmasked` happen inside one foreground call, so no entry point can
start in them: every cell there is "unreachable (inside a foreground call)". In `refused`,
EP0SETUP is latched, so every EP0 action is dropped by its guard.

| Call | `idle` | `refused` |
| --- | --- | --- |
| `ep0_trigger` (rcvout, status, stall) | guard, write, confirm | dropped by the guard |
| `ep_writev(.ep0)` / `load_in` | guard, STARTEPIN[0], confirm through ENDEPIN[0] | dropped by the guard; returns 0 |
| `ep_listen(.ep0)` | as today | dropped by the guard |
| `ep_readv(.ep0)` / `ep0_take` | as today | as today: no packet is reported while EP0SETUP is latched |
| `easydma_out(0)` | as today | not reached: the EP0DATADONE branch is skipped |
| `poll`, SETUP branch | dispatch | consume, clear `refused`, STALL, no dispatch; SET_ADDRESS: dispatch, nothing written |
| `poll`, EP0DATADONE branch | as today | skipped while EP0SETUP is latched |
| `poll`, reset branch; detach; enable | as today | as today, and `refused` cleared |
| `ep_set_stall`, `ep_open`, `ep_close_all` | as today (data endpoints) | as today; `control.configured()` is not affected by `refused`, so a SET_CONFIGURATION whose status task a later SETUP took over still closes the old endpoints after core opened the new ones |
| `signal_resume` | as today | as today: EP0 is not involved |

### EP0 action timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| CPU clock | 64 MHz | nRF52840 PS v1.11 §4.1.3.1 | cycles to time |
| Width of the interval in which a SETUP takes over a task before EVENTS_EP0SETUP reads set | roughly one microsecond | bench (K1 sweep), EP0STATUS only | why a confirm is needed |
| `ep0_confirm_cycles` | 256 cycles: 4 us | design; CF ran a poll of EP0SETUP alone over this window (the port's poll also reads USBRESET, the turn bound and, for IN, ENDEPIN[0]) and no request completed | the confirm |
| `ep0_dma_masked_cycles` | 1,024 cycles: 16 us | design; an 8-byte EP0 IN EasyDMA took 214 cycles on the bench, a 64-byte one is not measured | the masked part of the STARTEPIN[0] confirm |
| Longest PRIMASK section added | `ep0_dma_masked_cycles` plus `ep0_confirm_cycles` plus a few register accesses (20 us), for an EP0 IN load; `ep0_confirm_cycles` plus a few accesses for a stage task | design | MPSL latency: reported by the BLE self-test through `critical_sections`; `docs/design/nrf-ble.md` (Critical sections) |
| Host's first data transaction after SETUP | ended no sooner than about 44 us after the SETUP was seen on the bench host; its token starts earlier (not measured) | bench (C0b, C0e EP0DATADONE) | why the STALL wins there; D32 is near that edge; not guaranteed for other hosts |

### EP0 action spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| USB 2.0 §5.5.5 | A new SETUP ends the old transfer: no task chosen for A may answer B. | "EP0 stage task stalls a SETUP that appears during its confirm", "EP0 IN load stalls a SETUP that appears during its EasyDMA or confirm" |
| USB 2.0 §5.5.5 | The request after a refused one is served. | "poll refuses the request that took over a task and dispatches the next" |
| USB 2.0 §8.5.3.4; nRF52840 PS v1.11 §6.35.8 Note | An EP0 STALL lasts until the next SETUP; a SETUP that replaced the refused one is stalled, not left NAKing. | "poll stalls the latched request when it refuses" |
| nRF52840 PS v1.11 §6.35.9 Note | Software writes no EP0 task for SET_ADDRESS, whatever its wLength, and only updates core's state: a SET_ADDRESS seen during a confirm, or one that replaced a refused request, is neither stalled nor refused, and poll dispatches it; an EP0DATADONE after it gets no STARTEPOUT[0], EP0RCVOUT or EP0STATUS. Only bmRequestType 0x00 with bRequest 5 is SET_ADDRESS: any other request is stalled and refused as above. | "EP0STATUS confirm leaves a SET_ADDRESS to the peripheral, and poll dispatches it", "EP0RCVOUT confirm leaves a SET_ADDRESS to the peripheral, and poll dispatches it", "EP0STALL confirm leaves a SET_ADDRESS to the peripheral, and poll dispatches it", "EP0 IN load leaves a SET_ADDRESS to the peripheral during its EasyDMA", "EP0 IN load leaves a SET_ADDRESS to the peripheral after END", "every EP0 confirm checks a latched request and writes its STALL with PRIMASK set", "poll dispatches a SET_ADDRESS that replaced a refused request", "a SET_ADDRESS with wLength 1 gets no EP0 task for an EP0DATADONE", "a confirm stalls and refuses request 5 of a class or vendor", "poll refuses a latched request that is not SET_ADDRESS" |
| nRF52840 PS v1.11 §6.35.8 | An IN transaction is armed when the EasyDMA ends; OUT needs a further task. | "EP0 OUT copy keeps dropping a superseded result without a STALL" |
| nRF52840 PS v1.11 §6.35.9 (status stage); [EP0 stale arms](#ep0-stale-arms) | A request that may have taken a stale status task is refused, with or without a data stage; only SET_ADDRESS is served. | "poll withholds the EP0 IN callback if SETUP arrives after the status task" and "EP0 status confirm stalls a request with a data stage that appears during it" (a no-data SET_CONFIGURATION among its cases) |
| USB 2.0 §9.4.7 | A SET_CONFIGURATION whose status task a later SETUP took over still closes the old endpoints. | "a refused request after SET_CONFIGURATION leaves configured() and the endpoint switch intact" |

### EP0 race bench

`examples/nordic/nrf5x/src/usbd_ep0_probe.zig` is a test-only example that, after the CDC console
command `raw`, answers EP0 on raw registers; `scripts/usb/usbd_ep0_probe.py` drives it from a Linux
host and prints each case's outcomes.

| Id | Device does | Host sees |
| --- | --- | --- |
| C0a–C0e | answers B with status, with marker bytes, with STALL, not at all, or receives 8 OUT bytes and answers | ok, the marker, STALL, timeout, ok with the bytes matched: each outcome reachable |
| K1 | EP0STATUS in a tight loop until EP0SETUP reads set; no answer | B completes |
| K1 sweep | as K1, writes 2 to 100 us apart | B completes in a fraction that falls as 1/period |
| K2, SA | one EP0STATUS or STARTEPIN[0] long before B, with EP0 idle or for an abandoned request A | B times out |
| K3 | on seeing B: EP0STATUS, STARTEPIN[0] or EP0RCVOUT, then EP0STALL | STALL, no EP0DATADONE |
| CF | the confirm sequence of this design, one write per 2 to 10 us period | STALL or timeout, never ok |
| D, DI | EP0STATUS, or STARTEPIN[0] to ENDEPIN[0], then EP0STALL after 0.5 to 32 us; controls with the STALL much later | STALL, no EP0DATADONE; in the controls the stale task reaches B (D1000 completes; DI1000 passes its data stage, then STALL) |
| DMAa, DMAb | STARTEPIN[0] back to back until EP0SETUP reads set; DMAb writes EP0STALL on sight | DMAa: the marker; DMAb: STALL |
| K4 | after every case, GET_DESCRIPTOR(device) | the correct descriptor |
| H10 (after implementation) | the `usb_cdc` example on the patched driver: enumeration, CDC echo, `uf2` reboot | as before |

## EP0 stale arms

An EP0 arm authorizes exactly one SETUP, identified by its reception, even if two SETUPs
have identical bytes. Once the controller receives B, no data or status packet armed for A
may be sent and accepted by the host, ACKed on OUT, or delivered to core as part of B.
SETUP itself is acknowledged by the peripheral. For a software-owned request, dispatch
and acceptance of that specific SETUP precede any data acceptance or successful status.
This includes A superseded before dispatch, both status directions, and a terminating IN
ZLP. The Nordic peripheral's own SET_ADDRESS is the hardware-owned exception
(nRF52840 PS v1.11 §6.35.9, Note). Nordic's recovery in
[the EP0 action design](#nordic-ep0-action-racing-a-new-setup) contains the race after the
write rather than preventing it, so it is weaker than this rule.

### Decision

Use one core rule. An EP0 callback may advance the transfer only while the port says its
SETUP is current. Use a single read-only EP0 query on the device interface with the same
meaning in SETUP dispatch and completion dispatch: the port still owns this request and
sees no replacement SETUP, reset or detach. Port poll is the sole consumer of these
events. Build on its existing control state and callback serialization. Keep association
with the captured SETUP in the port through packet retirement, including deferred port
actions. There is no need for a request ID in the class interface or a queue of old SETUPs.

`DeviceController.on_setup_req` clears `tx_slice`, `tx_zlp`, `new_address` and `rx_setup`
as today. Poll discards a superseded or unstable snapshot before dispatch. After any
resume notification and before invoking a handler, check currentness again. Check again
after the handler before using its answer. Acceptance authorizes the first packet or
listen, or status for an accepted no-data request. For a control write, the last OUT
must also be accepted or deliberately discarded by core before status is authorized.
`on_buffer` checks before advancing `tx_slice`, choosing the terminating ZLP, or
reading OUT. After `ep_readv` returns, check again before interpreting the length,
updating the assembled payload, or delivering it. A cancelled read must never look
like a successful zero-length packet. Recheck again after a class callback before
rearming or requesting status.

Move the pending-address commit out of ordinary `on_buffer(.in(.ep0))` into a
completion-only core entry point, `on_ep0_status_in`. Poll calls it once, with
A's core state still installed, after consuming a status IN completion whose owner
and successful handshake the port can prove. A port may call it with B visible
only if it can prove that A's status completed before B arrived. The entry point
only consumes A's pending address, including zero, and writes it. It cannot invoke
a class handler or publish any EP0 response. Then poll retires A and dispatches B.
If reset or detach intervenes, discard the pending address and let the reset/detach
path own the address. A status arm, a ZLP length or two co-latched flags alone do
not prove ordering. With ambiguous ownership, retire the completion and pending
address without calling either entry point. The currentness query remains false
once B is visible. RP flash reboot keeps its separate completion and supersession
guard, so a replacement or ambiguous status never triggers a reboot.

Core's test is a veto. Each port still checks currentness at the actual handoff, including
port-generated status OUT, retry arms, STALL, and actions after a callback. A cancelled
arm ends the current EP0 action and leaves the replacement event for poll. A zero
`ep_writev` return is ambiguous, so use the port's cancellation state and the currentness
query to discard the obsolete core state, including after an attempted ZLP. Leave
ordinary endpoint operations alone. A class callback already running may have changed
class state. This rule prevents its subsequent EP0 I/O from reaching a replacement
request. Core has no class-side rollback API.

A hardware proof needs both edges. Acceptance of SETUP must mask or invalidate arms
already visible to the SIE, and software must publish new arms and release any mask
without a newer SETUP inheriting them. A publish/recheck/withdraw sequence proves the
second edge only if the hardware withholds the handshake throughout that sequence.
Interrupt masking, a volatile read, and a fast polling loop leave the SIE running. A
late NAK or STALL cannot revoke an ACK. The port rules below distinguish enforcement
from containment. A port with an open hardware edge cannot claim the strict invariant.

Where a hardware question below is open, the port takes the conservative rule: it retires
the transfer and never delivers a capture it cannot prove belongs to the current request.
The one exception is the WCH control-write data stage, which is served and contained as the
[WCH control-write guard](#wch-control-write-guard) describes: there a capture that the guard
cannot see superseded can be delivered, and that section names each such residual edge.
The vtable is `DeviceInterface.VTable.ep0_current`, a read-only veto that core asks before
dispatch, after a handler and around every EP0 completion; without it every request is
current. Nordic delivers a capture only when no SETUP or reset is latched from its
SIZE.EPOUT[0] read through its post-copy check, the rule the H15 capture sweep qualified,
and retires it otherwise. The WCH ports serve control writes with a data stage under the
same rule, applied with what each controller exposes: the
[WCH control-write guard](#wch-control-write-guard) copies the capture into port RAM
under the controller's hold, delivers it only if no new SETUP or bus reset is seen
between that copy and the dispatch, and retires it otherwise. On WCH the guard contains
the hardware edge instead of enforcing the strict invariant; that section says what
"contained" means and what is left. RP2xxx copies OUT from its own buffer under the
generation check below and delivers it.

### WCH control-write guard

The WCH ports (USBD with packet memory, USBFS and USBHS) serve control writes with a data
stage, by the maintainer's decision. Each data-stage packet is copied out of the controller
into port RAM while the controller holds the packet's completion, and the port checks again
after the copy: the packet reaches core only if no new SETUP or bus reset is seen between
that copy and the dispatch, the post-copy check Nordic uses. A capture that fails the check
is retired.

The guard contains the hardware edge; it does not enforce the strict invariant above. No
WCH manual documents an interlock that binds an ordinary EP0 OUT capture to its SETUP, and
on each controller a SETUP can, in at least one ordering, replace or overwrite a capture
without changing anything the guard reads (the residual edge in the table below).
Contained means all of the following:

- Every replacement or reset that the controller exposes between the start of the copy and
  the dispatch retires the capture: no delivery, rearm or status for it.
- A capture delivered through the residual edge belongs to a request the host had already
  abandoned by sending the replacement SETUP, so the host never completes that request's
  status stage. What happens to the replacement differs per controller, and is not always
  that it is served: the residual-edge row of the table below gives each case. On PMA the
  replacement is never dispatched, and the status IN published for the abandoned request can
  answer a no-data replacement's status stage, so a SET_CONFIGURATION or SET_ADDRESS can
  succeed at the host without reaching core. On USBFS a SETUP overwritten by a reply is
  dropped by the reply-copy rule below, at the cost of an
  [acknowledged SETUP that is dropped](#ep0-stale-arm-timing-budget): the request fails
  at the host's software timeout. On USBHS the
  SETUP_ACT branch dispatches it, after the status published for the abandoned request if
  SETUP_ACT latches later than the status check.
- Nothing armed for the old request is published once the replacement is visible. A status
  arm or a control read's first reply published before the replacement became visible (under
  the hold on USBFS and USBHS, just after the release on PMA) is taken by whichever request the
  host runs next on EP0, the replacement included.
- The class callback that a residual-edge delivery reaches is not rolled back, since core has
  no class-side rollback API: a line coding or output report the host abandoned can take
  effect.
- The WCH ports do not claim the strict invariant for control writes. H14 and its probes
  qualify the guard; they do not decide whether control writes are served.

Common to the three controllers:

| Step | Rule |
| --- | --- |
| Listen | `ep_listen(.ep0, len)` arms one packet, and every EP0 RX arm (data packets and a control read's status OUT) writes the expected DATA PID explicitly in the same register write that opens RX: DATA1 for the first data packet, then alternating per packet, and DATA1 for status OUT (USB 2.0 §§8.5.3, 8.6.1–2). The status IN of a control write or of a no-data request writes DATA1 explicitly in its TX arm in the same way (USB 2.0 §8.5.3, which gives every status stage DATA1): PMA DTOG_TX from a fresh EPR read, USBFS and USBHS T_TOG; a no-data request's status IN never relies on the DATA1 that SETUP reception or the SETUP branch left in the register. The port keeps the expected PID in its control state and never relies on the toggle the register holds. The port checks `ep0_current` before the write; what follows a SETUP seen after it is per controller below. |
| First reads | At the completion, before copying: the controller's completion evidence, the packet length, and its SETUP and reset observations. A length above the listen or above 64 bytes is a failure of the current request: STALL under the hold, as for an overrun. |
| Copy | Volatile reads of the controller's packet memory or DMA buffer into a port-RAM snapshot of one EP0 packet. Every read of storage the SIE writes is volatile, the SETUP copy included: a plain read lets the compiler merge or reorder the two samples the guard compares. |
| Post-copy guard | After the last byte is copied and before `on_buffer(.out(.ep0))`: the controller's observations below, a second length read equal to the first, and a second sample of the buffer equal to the snapshot. |
| Pass | The port records the snapshot as a one-shot read and calls `on_buffer(.out(.ep0))` while it still holds the completion. `ep_readv(.ep0)` returns the snapshot once and zero after it; core's own currentness checks run around the read. Core's answer (the next listen, status IN through `ep_ack`, or a refusal the port answers with STALL) is gated on `ep0_current`. A listen or a refusal is published under the same hold where the controller has one. A status IN is published under the hold on USBFS and USBHS; PMA releases the hold first and arms the status IN just after the release (its Answer row). |
| Fail | Retire: the request gives up EP0, nothing is delivered, and no listen, status or STALL is written for it (Nordic requests a STALL that its guard withholds for the same reason; the WCH ports write none), because the replacement the failure saw, or that caused it, owns EP0 next. The next poll serves that replacement. A failure with no replacement visible yet leaves EP0 at NAK; if no SETUP follows, the host's request times out. PMA adds the re-enumeration below. |
| Packets | A multi-packet write (an output report longer than 64 bytes) runs packet by packet, each with its own guard. A retirement at any packet ends the request: `ep0_current` vetoes the rest, and core drops the partly assembled payload at the next SETUP. |

The `control_out_data` comment in `core/src/core/usb.zig` changes with this rule: a capture
that fails the port's check is retired, with STALL only for a failure of the current request.

| | USBD (PMA) | USBFS | USBHS |
| --- | --- | --- | --- |
| Hold during the copy | The packet's CTR_RX, not yet cleared, with STAT_RX at the NAK the hardware set on completion (RM v2.5 §21.2.2). The manual documents that a SETUP arriving while CTR_RX is set is discarded without handshake only for a SETUP's own CTR_RX (§21.2.2), and that hardware changes the SETUP bit only while CTR_RX is clear (§21.3.6). Observed on CH32V203 in H14, with a Linux host through a hub: a SETUP sent while an ordinary OUT's CTR_RX was held got no handshake, and the same SETUP sent again after the clear was served. Whether the slot bytes and COUNT0_RX stayed unchanged is not in H14's record (unverified). Under long holds of a gated (BULK-typed) latch, a SETUP left both unchanged (G6). A SETUP written over a held listened latch is a known edge ([a SETUP over a held EP0 latch](#a-setup-over-a-held-ep0-latch)). The hold does not keep out a data OUT: an OUT sent while a SETUP's CTR_RX was held was acknowledged at STAT_RX NAK and written into the slot, against §21.2.2 (3). The port keeps such an OUT out by typing EP0 BULK while an EP0 latch is held, until the release, and refuses one that lands before the gate ([WCH PMA SETUP slot against a merged data stage](#wch-pma-setup-slot-against-a-merged-data-stage)). | The unacknowledged TRANSFER with INT_BUSY, which busy-NAKs data tokens until the W1C (§23.2.1.1). A SETUP is still accepted under it. Observed on CH32V307: a SETUP sent during a held bulk TRANSFER wrote the EP0 buffer during the hold and was reported by its own TRANSFER with SETUP token after the release. A SETUP sent during a held SETUP TRANSFER also wrote the EP0 buffer during the hold, but no TRANSFER of its own followed the release (the USBFS SETUP copy below). USBFS has no SETUP flag (§23.2.1.5). | The held TRANSFER busy-NAKs the transfers that follow it (§22.2.1.1). SETUP_ACT is a flag of its own, separate from TRANSFER (§22.2.1.8); the manual does not say whether the hold covers SETUP. Observed on CH32V307: SETUP_ACT latched and the EP0 buffer was written while a bulk TRANSFER was held, so neither is kept out by the hold. |
| First reads | The data intake of [WCH PMA SETUP slot against a merged data stage](#wch-pma-setup-slot-against-a-merged-data-stage): the latch snapshot `ep0_latch` (EPR0 and COUNT0_RX, read before the gate was written) with CTR_RX set, SETUP clear and DTOG_RX one toggle past `ep0_rx_pid`, then EPR0 read fresh with the same bits, and ISTR RESET, PMAOVR and ERR clear. The packet length is the snapshot's COUNT0_RX. | INT_ST token OUT on endpoint 0 with TOG_OK, and RX_LEN (§§23.2.1.6–7), read first in the TRANSFER branch; INT_FG BUS_RST and FIFO_OV clear. TOG_OK clear marks a packet whose PID differs from the armed toggle, a retransmission of a packet already delivered (USB 2.0 §8.6.4): it is not delivered and the listen stays armed at the same PID. | INT_ST and RX_LEN as on USBFS (§§22.2.1.9–10), with SETUP_ACT and BUS_RST clear. With either set the capture is retired undelivered and the SETUP_ACT branch or reset path takes over. |
| Post-copy observations | The intake's watch: EPR0 re-read with CTR_RX still set, SETUP clear and DTOG_RX unchanged, ISTR RESET, PMAOVR and ERR clear, and the slot equal to the snapshot, until `pma_ep0_watch_us` has passed. COUNT0_RX is not read again: a NAKed OUT can rewrite it under the gate (hypothesis G1), so the common row's second length read does not apply on PMA. | INT_FG BUS_RST and FIFO_OV clear and TRANSFER still set. INT_ST is not used: it describes the current transaction (§23.2.1.6), and on CH32V307 its value at the end of a held TRANSFER differed from the value read when the TRANSFER was taken. | INT_FG SETUP_ACT, BUS_RST and FIFO_OV clear, read once after the copy and again after the settle interval below has passed since the copy ended. |
| Answer | Under the hold: the refusal publishes STALL, and a next-packet listen is recorded and published after the release. The pre-release check runs before every release. The release is one write that clears CTR_RX alone and writes EP_TYPE CONTROL, followed by the existing after-release checks: a latched SETUP retires the request, and a SETUP bit set without CTR_RX re-enumerates. No IN is published under the hold, neither a status IN through `ep_ack` nor a control read's reply: `ep_writev` makes the pre-release check first, copies a read's reply into the slot, and releases, and only a request that those checks keep gets its IN, armed outside the hold from a fresh read, after the reply check for a non-empty reply, with the arm's post-write SETUP check; a status IN is TX VALID with count 0 at DTOG_TX DATA1 (**Release before an IN** in the [merged-stage decision](#merged-stage-decision)). | Under the TRANSFER hold: the listen (RX ACK at the expected PID), status IN (TX ACK, DATA1, length 0) or STALL, then the W1C. | Listen and status (TX ACK, T_TOG DATA1, length 0) are published only while current, as for control reads. After the status TX write the port samples SETUP_ACT and reset again; a SETUP seen there returns both directions to NAK and retires the request, and since a zero-length status copies no bytes into the shared buffer, that SETUP is dispatched. |
| Failed guard | A DTOG_RX that changed, ERR, PMAOVR or a changed slot is a data OUT or a failed packet merged under the hold (hypotheses G4, S5), and the request is refused with STALL under the hold ([WCH PMA SETUP slot against a merged data stage](#wch-pma-setup-slot-against-a-merged-data-stage)). A changed slot with DTOG_RX unchanged is refused in the same way under a data latch as under a SETUP latch: it is a data packet still arriving, whose bytes reach the slot before its completion toggles DTOG_RX (G4). It is not read as a SETUP: the gate's bulk type ignores a SETUP (§21.3.6), and on CH32V203 a SETUP sent while an ordinary OUT's CTR_RX was held got no handshake (H14, Linux host through a hub; whether it left the slot unchanged is unverified), and under a gated latch it left the slot and count unchanged (G6). The swallowed-SETUP re-enumeration stays with the after-release checks (a SETUP bit set without CTR_RX). A reset or overrun takes its own path. | Retire with both directions at NAK and no STALL. Whether the SETUP whose DMA write changed the buffer is reported by its own TRANSFER after the W1C is open for a held EP0 OUT data TRANSFER: one followed a held bulk TRANSFER, and none followed a held SETUP TRANSFER ([open questions](#open-questions)). If none follows, that SETUP is an [acknowledged SETUP that is dropped](#ep0-stale-arm-timing-budget). | Retire with both directions at NAK and no STALL. The SETUP_ACT branch serves the replacement; a changed sample with SETUP_ACT clear is a DMA write whose latch has yet to appear. |
| RX arm | One EPR write from a fresh read sets STAT_RX to VALID and DTOG_RX to the expected PID, writing the DTOG_RX toggle bit as 1 only when the read value differs (RW1T; the application can initialize the bit, §21.3.6), and writes 1 to both CTR bits so that neither is cleared. After the write, a SETUP latched since the check returns RX to NAK, retires the request and STALLs that SETUP rather than dispatching it: the write was computed from a read before the SETUP, so it can have reopened VALID and changed DTOG_RX after the SETUP set them, and an OUT accepted through that VALID shares the slot with the SETUP's bytes. The reply-chunk write and the control-read status OUT arm follow the same rule. The arm is made only from a read with CTR_RX clear, writes EP_TYPE CONTROL, and a packet that completes across it is left latched for `handle_data0` ([WCH PMA SETUP slot against a merged data stage](#wch-pma-setup-slot-against-a-merged-data-stage)). | The RX_CTRL write sets R_TOG to the expected PID with ACK, only under an owned TRANSFER hold, as every EP0 ACK write already is. | The RX_CTRL write in `publish_ep0_out_ack` sets R_TOG to the expected PID with ACK, gated on `ep0_current` and followed by the existing SETUP_ACT check. |
| Residual edge | A SETUP B accepted into the slot during the hold, contrary to what was observed on CH32V203 under gated holds (G6), and before the gate was written (a bulk-typed endpoint ignores SETUP, §21.3.6) and the latch snapshot taken, the known edge of [a SETUP over a held EP0 latch](#a-setup-over-a-held-ep0-latch): the capture is then B's eight bytes with a matching count, and B's latch has merged into the held CTR_RX (the SETUP bit changes only while CTR_RX is clear, §21.3.6), so nothing the guard reads changes. B's bytes reach the class as the abandoned request's data, and B is never dispatched: its only latch is the CTR_RX the release clears. Nothing the release and its checks read shows B either, so the status IN is armed after the release and stays VALID, and a no-data B's status IN takes it: B (a SET_CONFIGURATION or SET_ADDRESS, say) succeeds at the host without reaching core, and the host and device disagree about its effect until the host resets the device. A B that reads takes the same zero-length packet as its first data packet, so the host sees an empty reply; a B that writes gets NAK for its data and times out at the host. | The weakest of the three. A SETUP whose DMA write lands between A's ACK and the first sample changes nothing the guard reads: the SETUP observed on CH32V307 left the held packet's RX_LEN unchanged and set no flag, so the first sample already holds the SETUP's bytes over A's first eight and the second sample matches. The guard catches only a write that lands between the two samples. With no SETUP flag, nothing on USBFS shows a SETUP before its TRANSFER, if one follows the release. The window runs from A's ACK to the first sample, so the port takes the first sample before any other work in the EP0 OUT branch. A second residual concerns SETUPs, not captures: the EP0 buffer is shared by both directions (`in_st.buf = out_st.buf`), so a control-read reply that `ep_writev` copies into it under a hold can overwrite a SETUP accepted during that hold, and that SETUP's own TRANSFER would then dispatch reply bytes as a request. The reply-copy rule below drops that SETUP. | A SETUP whose DMA write lands before the copy while SETUP_ACT latches only after the delayed re-read. The order of SETUP_ACT and the SETUP's DMA write is open in both directions: the sampler that observed them on CH32V307 reads about every 5 µs, and in its traces the buffer change was sometimes recorded before SETUP_ACT and otherwise within one sampler period after it, so the traces cannot order the two events (hypothesis either way). The guard therefore assumes the write can come first and reads SETUP_ACT again after the settle interval; a write whose latch comes later than that is this residual. Its delivery reaches the class as the abandoned request's data; the status IN published for it is withdrawn if SETUP_ACT is seen at the check after the TX write, and otherwise can answer a no-data replacement's status stage before the SETUP_ACT branch dispatches that replacement. |

The DTOG_RX rule answers an observation on CH32V203: an OUT sent while a SETUP's CTR_RX was
held is acknowledged at STAT_RX NAK, written into the slot, and flips DTOG_RX from DATA1 to
DATA0 (hypothesis S3). The manual says that data at NAK is not written (§21.2.2 (3)), and USB
2.0 §8.6.2 leaves the receiver's sequence bit unchanged for a packet it NAKs. Under the rule in
[WCH PMA SETUP slot against a merged data stage](#wch-pma-setup-slot-against-a-merged-data-stage),
EP0 is typed BULK while an EP0 latch is held, so such an OUT is NAKed, and one that merges
before the gate is refused before any arm is reached. The explicit write stays as a defensive
measure, so an arm never depends on the DATA1 that a SETUP forces (§21.2.2).

The USBFS SETUP copy follows the same pattern: the TOKEN_SETUP branch copies the eight
bytes with volatile reads, takes a second sample, and drops the copy undispatched on a
mismatch. Observed on CH32V307: a SETUP B that the host sent while an earlier SETUP A's
TRANSFER was held had its bytes DMA-written into the EP0 buffer during the hold. A's late
TOKEN_SETUP copy read B's bytes, no second TRANSFER for B followed the W1C, and the host saw B
answered. So B written before the first sample is dispatched once, under A's TRANSFER, and A,
which the host abandoned, is not dispatched. When B lands between the two samples, the copy is
dropped, and B has no TRANSFER of its own to be served from: it is an
[acknowledged SETUP that is dropped](#ep0-stale-arm-timing-budget). The comments in
`usbfs.zig` that say a SETUP's own TRANSFER follows the W1C change with this text: that holds
after a held bulk TRANSFER, not after a held SETUP TRANSFER. A held EP0 OUT data TRANSFER and
a held EP0 IN TRANSFER are open ([open questions](#open-questions)).

**USBFS reply-copy rule.** The EP0 buffer serves both directions, and a SETUP can be
accepted, its bytes DMA-written, while a TRANSFER is held (the hold row above). A reply
chunk that `ep_writev(.ep0)` copies into the buffer under a hold can therefore land over
such a SETUP's bytes, and that SETUP's own TRANSFER, reported after the W1C, would copy
the reply as a request. USBFS has no SETUP flag that could show the SETUP during the
copy, so the port records the copy instead, as PMA's `discard_setup` and USBHS's
`discard_ep0_setup` record a SETUP seen across one: `ep_writev(.ep0)` sets a
`discard_ep0_setup` flag whenever it copies at least one byte into the buffer. Two events
clear it: the first EP0 IN completion after the copy, before core's callback runs (a next
chunk copied by that callback sets it again), and the control read's status OUT. Those
clear conditions are this design's reasoning, not a statement of USB 2.0 or the manual:
the host sends IN tokens for a request's reply, and then its status OUT, only while it
still runs that request, and a SETUP it sends to abandon the request comes after them, so
an IN completion for the copied reply, or the status OUT that ends the data stage, is
taken to show that no SETUP lay under the copy. The status OUT clears the flag when the
last chunk's IN completion was never seen, as when the host's acknowledgement of that
chunk is lost on the bus. An EP0 OUT is taken as that status OUT only while the read owns
EP0 and has answered, and it is acknowledged only under the DATA1 arm the read's own
`ep_writev` published: every SETUP returns EP0 OUT to NAK before its dispatch, so no arm of
an earlier request survives into the read. A TOKEN_SETUP TRANSFER that finds the flag set clears it, returns both
directions to NAK and drops that SETUP undispatched. Reset, retirement and init clear the
flag. A zero-length status copies nothing and sets no flag. The cost is one dropped SETUP
when the host abandons a control read before taking its reply, which is when the
overwrite can happen. The controller acknowledged
the dropped SETUP, so this is the cost of an
[acknowledged SETUP that is dropped](#ep0-stale-arm-timing-budget): the host controller
does not send it again, and the request fails at the host's software timeout and is
reported to the caller, which may or may not send it again.

The rule assumes that the overwritten SETUP is reported by a TRANSFER of its own after the
W1C, as one was after a held bulk TRANSFER. A control read's first reply chunk is copied
under the SETUP TRANSFER's own hold, and after a held SETUP TRANSFER no such TRANSFER was seen
(the USBFS SETUP copy above). If none comes, the overwritten SETUP is lost at the same cost,
the flag stays set, and the next SETUP, which a TRANSFER does report, is dropped as well:
two acknowledged SETUPs dropped instead of one. Whether a SETUP that lands after the
TOKEN_SETUP copy, within the same hold, gets a TRANSFER of its own is open
([open questions](#open-questions)), and so is the flag's clear condition with it.

**USBHS settle rule.** The order of SETUP_ACT and the SETUP's DMA write into the shared EP0
buffer is not known (the USBHS residual-edge row: an open hypothesis either way). Both
orders are designed for. If SETUP_ACT can come first, the SETUP_ACT branch's copy can read
the buffer's previous contents (the previous SETUP, an OUT capture or a reply chunk) and
dispatch them as the new request; if the write can come first, an EP0 OUT capture's
post-copy check can pass before the replacement's latch appears. So, with both directions
already at NAK, the SETUP_ACT branch waits the settle interval, on HAL time as the
[timing budget](#ep0-stale-arm-timing-budget) row says, from seeing SETUP_ACT,
copies, copies again, and dispatches only if the two copies are equal and neither
SETUP_ACT nor reset has latched again; otherwise it drops the copy undispatched as before.
The EP0 OUT capture's post-copy check reads SETUP_ACT and reset once after the copy and
again once the settle interval has passed since the copy ended, and delivers only if both
reads are clear. The interval is a named constant, provisional and unmeasured until the
USBHS SETUP_ACT-to-bytes probe below gives the longest delay between the two events in
either order; its bounds are in the [timing budget](#ep0-stale-arm-timing-budget), and
the implementation is not done until the probe's value replaces the provisional one. The
branch does not compare the copy with the previous request: an identical retry of a
request is legal and cannot be told apart from stale bytes. A DMA write later than the
settle interval belongs to the residual edge, and the stale bytes it leaves are usually a
malformed request that core refuses.

The CTR_RX hold on PMA and the TRANSFER holds on USBFS and USBHS also span the class's
control-data callback, and on USBFS and USBHS the status publication; PMA ends its hold just
before it arms the status IN. The callbacks do no bus waits, and the
[timing budget](#ep0-stale-arm-timing-budget) limits apply unchanged. While a PMA hold
lasts, a replacement SETUP goes unacknowledged. To the host that is a transaction error (a
timeout after its SETUP), which the host controller retries; at the third error it retires
the transfer (USB 2.0 §§4.5.2, 10.2.6), and a full-speed device behind a high-speed hub's
transaction translator sees the three errors reported to the host as a STALL (USB 2.0
§11.17.1). Whether the host's software then resends the request is up to it. So a hold
that outlasts the host's three attempts fails the replacement at the host; the PMA hold
row of the [timing budget](#ep0-stale-arm-timing-budget) bounds the hold for that reason,
and H14 records the attempt spacing of the hosts it runs.

Consumers of control-write data on WCH:

| Consumer | Request | Before the guard | With the guard |
| --- | --- | --- | --- |
| `core/src/core/usb/drivers/CDC.zig:Runtime` | SET_LINE_CODING, class OUT, `wLength` 7, one packet. | Data stage answered with STALL, so the host's line-coding request failed. | One guarded packet. `class_data` copies the seven bytes and core sends status IN. A retired capture leaves the line coding unchanged and sends no status. |
| `core/src/core/usb/drivers/CDC.zig:Runtime` | SET_CONTROL_LINE_STATE, no data stage. | Served. | Unchanged; the guard has no packet to check. |
| `core/src/core/usb/drivers/HID.zig:Runtime` | SET_REPORT(Output) at the report's exact wire length. `class_data_len` is the largest output report, which can exceed 64 bytes. | Data stage answered with STALL. | Each packet guarded; core assembles them and `class_data` publishes only a complete report with the requested ID. A retirement at any packet publishes nothing. |
| `core/src/core/usb/drivers/EchoExample.zig:Runtime` | Interface OUT requests with data, accepted without `class_data`. | Data stage answered with STALL. | Core reads each guarded packet and discards it, then sends status after the last. |
| Core standard requests | Of the standard requests only SET_DESCRIPTOR (USB 2.0 §9.4.8) has an OUT data stage, and core refuses it. | Refused at SETUP. | Unchanged. |
| `core/src/core/usb.zig` test controller | `class_data_len` 20, host tests only. | Not run against WCH. | Not run against WCH. |

### WCH PMA endpoint status writes

STAT_TX and STAT_RX in USBD_EPRx are toggle-on-write: a written 1 flips a bit and a written 0
leaves it (CH32FV2x_V3x RM v2.5 §21.3.6, access RW1T). No write sets a field to a value, so
the port reads EPR, computes the toggles from the value read to the target, and writes them.
The SIE writes the same fields. If it moves a field between the port's read and its write,
the write applies the read-to-target difference to the SIE's new value. This section is the
rule for every PMA STAT write. It covers data endpoints as well as EP0. USBFS and USBHS write
their response fields by value (RM v2.5 §§22.2.2.9–10, 23.2.2.8–9), so this toggle algebra does
not apply to them.

What the SIE does to STAT, per the manual:

| Event | Field change | Condition | Source |
| --- | --- | --- | --- |
| IN completion (the host's ACK) | STAT_TX VALID→NAK, DTOG_TX toggled, CTR_TX set | Single-buffered, not isochronous | RM v2.5 §21.2.2 (2), §21.3.6 STAT_TX |
| OUT completion (the port's ACK) | STAT_RX VALID→NAK, DTOG_RX toggled, CTR_RX set | Same | §21.2.2 (3), §21.3.6 STAT_RX |
| SETUP reception | STAT_RX and STAT_TX→NAK from whatever they held, both DTOG→DATA1, CTR_RX and SETUP set | Control endpoint with CTR_RX clear: a SETUP while CTR_RX is set is discarded without handshake (§21.2.2 (4)). STAT_RX DISABLED ignores every reception (§21.3.6). §21.3.6 EPTYPE also says a control endpoint at NAK does not answer a SETUP, against §21.2.2 (4); STAT ends at NAK on either reading. | §21.2.2 (4), §21.3.6 |
| Isochronous completion | None: an isochronous endpoint is only VALID or DISABLED | — | §21.3.6 STAT_TX, STAT_RX |
| Buffer overrun (PMAOVR), transfer error (ERR) | None documented: the SIE answers STALL or gives no handshake | Hypothesis S2: STAT is unchanged | §21.2.2 (3), §21.3.2 |
| USB reset | The endpoint registers are reset; both fields DISABLED | — | §21.3.2 RESET |

Two consequences follow. A field at NAK, STALL or DISABLED is software's alone, with one
exception: on EP0, while CTR_RX is clear, a SETUP can move either field to NAK. A field at
VALID is shared with the SIE until software moves it away. The manual says as much ("Once the
endpoint is enabled, the application can no longer modify the value of the USBD_EPRx
register", §21.2.2 (1)) but gives no sequence for withdrawing an enabled endpoint. A HAL
needs one at a reset of a request, a refusal and a reconfiguration.

Isochronous endpoints are outside the outcome table, the decision and the call-site table
below. Their fields are only VALID or DISABLED and the SIE never moves them (§21.3.6 STAT_TX,
STAT_RX), so no read-to-write window exists for them. The arm's not-VALID assertion does not
apply to them, and a write to DISABLED from VALID is exact.

When the field reads R and the SIE moves it to A before the write lands, the write's toggles
R⊕T make the field A⊕R⊕T, not T. The SIE's only moves end at NAK, so the outcomes are these:

| Target T | Read R | SIE moved it to | Field after today's single write |
| --- | --- | --- | --- |
| NAK | VALID | NAK (completion, or SETUP on EP0) | VALID: re-armed with the old buffer and the toggle the completion advanced. |
| STALL | VALID | NAK | DISABLED. The endpoint answers nothing. On EP0, RX DISABLED also ignores every SETUP (§21.3.6), so EP0 is dead until a bus reset. |
| DISABLED | VALID | NAK | STALL. |
| NAK | STALL | NAK (SETUP, EP0) | STALL. |
| STALL | NAK | NAK (SETUP, EP0) | STALL: correct STAT, but written over the SETUP's NAK. |
| VALID (an arm) | NAK | NAK (SETUP, EP0) | VALID: correct STAT. The SETUP is the case of the RX arm row's post-write check. |
| Any | NAK, STALL or DISABLED on a data endpoint | — | Correct: nothing moves these fields. |

#### Status-write decision

There are two kinds of write.

**Arm** (target VALID). One write from a fresh read, as `Epr.arm` and the VALID writes do
now. It is made only while the HAL's own state says the field is not VALID: `rx_armed` clear
for `ep_listen`, `tx_busy` clear for `ep_writev`, and for the EP0 arms an owned request,
whose SETUP left both directions at NAK. On a data endpoint nothing moves a field that is not
VALID. On EP0 a SETUP takes NAK to NAK, which leaves the toggles exact. Test builds assert
that the field reads something other than VALID, on every endpoint that is not isochronous. An arm from VALID writes no STAT toggle, and
a completion in its window would leave the field at NAK with the new packet never offered.
The existing post-write check still handles a SETUP across an EP0 arm (the RX arm row of the
[WCH control-write guard](#wch-control-write-guard)).

**Settle** (target NAK, STALL or DISABLED, one field or both). `Epr.settle` runs inside one
critical section (`microzig.interrupt.enter_critical_section`):

1. Read R0. A field already at its target gets no toggle. If no field differs, return.
2. Write the toggles from R0 to the targets, with both CTR bits written as 1 and both DTOG
   bits as 0.
3. Read R1. A field that differs from its target was moved by the SIE between R0 and the
   write, and holds an outcome from the table above.
4. If any field differs, write the toggles from R1 to the targets.
5. Return R1 and the fields that moved. The caller accounts for the completion or SETUP that
   each move stands for (the site table below).

The correction converges. Between R0 and the first write, a field can move once at most:
a second move needs a second transaction on the same endpoint and direction. A SETUP cannot
follow a SETUP, because the first one's CTR_RX discards the second (§21.2.2 (4)). The step 4
write is computed from the moved value, so it is exact unless the SIE moves the field again
between R1 and that write. STALL and DISABLED outcomes cannot move again: on EP0 a STALL
can return to NAK only through a SETUP, and the SETUP that put it there still holds CTR_RX.
A VALID outcome could move again only if a transaction were decided and completed inside the
window. The transient is the field's value between the first write and the correction:

- The target is NAK, and an IN or OUT completed in the window: the field is VALID for the
  transient. If a token were decided on in it, the SIE would send the completed buffer again
  with the advanced toggle, which the host takes as new data, or would ACK an OUT over a
  buffer the port has not read.
- The target is STALL: DISABLED for the transient. A token gets no handshake. The host counts
  one transaction error and retries (USB 2.0 §10.2.6).
- The target is DISABLED: STALL for the transient. A STALL handshake would halt the host's
  pipe.

None of these is observable if the SIE decides on no token during the transient. The SIE
looks at STAT when "the received address matches a configured endpoint address"
(§21.2.2 (2), (3)), so it can choose an EPR only after it has received the token's endpoint
field. The completion that moved the field ended before the first write. The next token's
SYNC, PID, ADDR and ENDP fields then take 27 bit times (2.25 µs at full speed; USB 2.0
§§7.1.10, 7.1.11, 8.4.1) before the SIE can decide on it. A settle from R0 to its last write
that is shorter than that, with interrupts masked, closes the transient before any token can
see it. That reading of the SIE is hypothesis S1, and the time is a requirement in the
[status-write timing budget](#status-write-timing-budget). H16 measures both.

`publish_rx` and `ep_writev` already read EPR after an EP0 arm to find a SETUP latched across
it. They run the arm, that check and the settle that withdraws the arm in one critical
section. The bound then also covers a re-arm that a SETUP made stale: the replacement's first
data or status token cannot be decided before the withdrawal. `stall_control` outside a hold
does the same for its STALL: the settle, the check for a SETUP latched in its window and the
settle back to NAK run in one critical section, so that the last write of the sequence is
the NAK and no write that corrects it runs after interrupts are unmasked.

Rejected alternatives:

- *Go through NAK first, or toggle only from a state the SIE cannot leave.* The first step
  away from VALID is itself the racy write: every toggle mask from VALID has a race outcome
  (VALID, DISABLED or STALL, by the table above). Going through DISABLED first (mask 11)
  turns the common case into a DISABLED transient and the raced case into a STALL transient,
  which is worse than a VALID transient that cannot be observed.
- *Accept the window and only detect it.* Detection without correction leaves EP0 DISABLED,
  or a stale buffer armed. Both are defects whenever they happen.
- *Make the raced re-arm harmless by also toggling DTOG.* The unraced case would then perturb
  a toggle that later writes rely on, the EP0 data-stage chunks included.

#### Status-write call sites

"Window" is the time between the helper's read and its write. "Hold" is a held EP0 CTR_RX
(`hold != .none`), under which the manual discards a SETUP (§21.2.2 (4)), for an ordinary
OUT's CTR_RX only by what H14 observed on CH32V203. Rows are for endpoints that are not
isochronous (above). Every site that reads CTR_TX, or a data endpoint's CTR_RX, reads the
register or the pending set that the EP0 gate service moves the bit into (rule 8 of the
[merged-stage decision](#merged-stage-decision)), and every write computed from a read runs
masked (its rule 7).

| Site | Write | Field at the read | SIE moves in the window | Today, when one lands | Rule | A packet in the window |
| --- | --- | --- | --- | --- | --- | --- |
| `Epr.configure`, `Epr.disable` (bus reset in `on_bus_reset_local`; EP0's first open in `start`; a data endpoint's first configuration in `ep_open`) | Both fields to the given state (NAK, NAK), or to DISABLED | DISABLED: the reset value after a USB reset or FRES (§21.3.2). Before EP0's first open the pull-up is off. A data endpoint is configured only while its EA or type differs, which holds only at the reset value. | None. During reset signalling and recovery no token crosses the bus (USB 2.0 §§7.1.7.5, 9.2.6.2), within the [poll-gap bound](#ep0-stale-arm-timing-budget). With the pull-up off there is no host. A DISABLED data field is not acted on. | — | Settle (one read and one write when nothing moves) | None |
| `retire_ep0` | Both to NAK | TX VALID with a reply chunk, ZLP or status IN; RX VALID with a data listen or status OUT; or NAK | An IN or OUT completion. Outside a hold, also a SETUP. | The moved field is re-armed VALID. After a SETUP B, TX is VALID at the DATA1 that B forced, holding A's chunk, which B's first IN data packet takes. RX is VALID at DATA1, so B's first data OUT is ACKed into the slot over B's SETUP bytes before poll copies them. | Settle | IN: A's chunk reached the host for a request being retired, and nothing more is sent. OUT: the latch is unlistened, so the service moves it, and `handle_out0` drops the record because EP0 is no longer owned ([EP0 OUT latches that no stage follows](#ep0-out-latches-that-no-stage-follows)). SETUP: CTR_RX and SETUP stay set, and the next poll serves B with both directions at NAK. |
| `handle_setup` (the repeated NAK under the SETUP's hold) | Both to NAK | NAK, forced by the SETUP (§21.2.2 (4)). VALID only if a write computed before the SETUP landed after it and was not settled, which cannot happen once every withdrawal settles. | An IN completion, if TX is VALID. No SETUP: the hold discards it. | TX re-armed VALID | Settle | As for `retire_ep0`. None is expected. |
| `publish_rx`, withdrawal after a SETUP latched across the arm | RX to NAK | VALID: the arm landed after the SETUP | An OUT completion: the replacement's first data packet. CTR_RX is already set, and the manual documents a discard under it only for a SETUP. | RX stays VALID after the retirement, and B's next data packet is ACKed into the slot as well. | Arm, check and settle in one critical section | An OUT in the window lands in the slot that holds B's SETUP bytes. `discard_setup` already answers B with STALL, so neither the OUT nor B is served. That is the existing cost of this path. |
| `handle_out0`, TX withdrawal at the end of a control read | TX to NAK | VALID when a chunk or ZLP is still armed because the host ended the data stage early; otherwise NAK | A SETUP: CTR_RX has just been cleared. An IN completion only if the host sends IN after its status OUT, which USB 2.0 §8.5.3 does not provide for. | After a SETUP B, TX is VALID at DATA1 holding A's chunk, and B's first IN takes it. | Settle | SETUP: served by the next poll. IN: A's chunk, for a request that has already ended. |
| `handle_out` (data endpoint, after its OUT completion) | RX to NAK | NAK, set by the completion (§21.2.2 (3)). Isochronous: VALID, which the SIE never changes (§21.3.6). | None | — | Settle (no write in the common case) | None |
| `handle_in` (after an IN completion, found in the register or in `ctr_tx_pending`) | TX to NAK | NAK, set by the completion (§21.2.2 (2)). On EP0 a SETUP takes NAK to NAK. | None | — | Settle | None |
| `stall_control` under a hold (`handle_setup`, `handle_data0`) | Both to STALL | NAK in both: no IN is armed under a hold, a control read's reply included ([release before an IN](#merged-stage-decision)). | None. No SETUP: the hold discards it. | — | Settle | None |
| `stall_control` outside a hold (the PMAOVR branch of `poll`, `handle_out0`) | Both to STALL | TX VALID with a chunk; RX VALID with status OUT or a listen; or NAK | An IN or OUT completion, or a SETUP | A completion leaves that field DISABLED. With RX DISABLED, EP0 ignores every SETUP until a bus reset. A SETUP B from VALID leaves DISABLED too. From NAK it leaves STALL written over B's forced NAK, so B's data or status stage gets STALL before poll serves B. | Settle to STALL. Then, if R1 or a fresh read shows a latched SETUP, settle both fields to NAK and retire. The STALL was A's, and B is left to the next poll, as for a stale arm. The settle, the check and the NAK settle run in one critical section, so that a USB interrupt raised by B's CTR is not taken with A's STALL still written over B's NAK. | IN: as under a hold. OUT: the service moves the unlistened latch, and `handle_out0` drops the record, because EP0 is not owned. SETUP: served by the next poll. |
| `ep_close_all` | Each data endpoint's TX and RX to DISABLED | VALID (an IN submitted, or an OUT listen, of the old configuration), NAK or DISABLED | An IN or OUT completion | The field is left at STALL. Until `ep_open` rewrites it, the host's tokens to that endpoint get STALL, which halts its pipe. | Settle | The completion is cleared by the CTR clears that follow, as one just before the close would be. The old configuration's IN reached the host. An OUT that the port ACKed is dropped with the old configuration, under `ep_open`'s contract ("A completion reported while no configuration is selected is harmless", `core/src/core/usb.zig`). |
| `ep_open`, data endpoint | The opened field to NAK | DISABLED (closed, or after a reset) or NAK. STALL only where today's close race left it. | None | — | Settle | None |
| `ep_listen` | RX to VALID | NAK (`rx_armed` clear; an isochronous endpoint is outside this table) | None | — | Arm, asserting that the field is not VALID | — |
| `ep_writev` (data endpoint, and an EP0 control-read chunk); `Epr.arm` (EP0 listen, status OUT, status IN) | TX or RX to VALID | NAK (`tx_busy` clear, or an owned EP0 request) | On EP0, a SETUP (NAK to NAK) | Correct STAT. The SETUP is the post-write check's case. | Arm | — |
| `ep_writev`, withdrawal after a SETUP latched across the arm | TX to NAK | VALID: the arm landed after the SETUP | An IN completion: B's first IN data token | TX is re-armed with A's chunk for B's next IN. | Arm, check and settle in one critical section | Excluded by S1 and the timing budget. If it happened with a non-empty chunk, `discard_setup` answers B with STALL, so B fails at the host rather than completing with A's bytes. A zero-length chunk or status IN sets no discard, so B's first IN would take an empty packet: for a no-data B its status stage, which would complete at the host before the next poll dispatches B. H16 looks for both. |

`Epr.clear_dtog_tx` and `Epr.clear_dtog_rx` in `ep_open` toggle DTOG from a read. They run on
a field at NAK or DISABLED, where no completion can toggle DTOG, so they are outside this
race. The CTR clears write 0 to every toggle bit and so change no STAT.

#### Status-write phases, ownership and events

| Phase of a settle | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| Before R0 | Any transaction | Caller | R0 | SIE and caller |
| R0 to first write | SIE may complete one transaction or accept one SETUP | R0 | First write | SIE |
| First write to R1 | Field holds the target, or a race outcome | First write | R1 | Software. S1 says no token is decided here. |
| R1 to correction | As above | R1 | Correction write, or none | Software |
| Settled | Field at the target. On EP0 a later SETUP may legitimately move STALL to NAK (recovery, §21.2.2 (4)). | Last write | Next write | Software for NAK, STALL and DISABLED; shared again after an arm |

| Field state | Written by | Read by | Guard |
| --- | --- | --- | --- |
| STAT at VALID | SIE (completion, SETUP) and port (settle) | Port, SIE | Settle with the correction, in a critical section |
| STAT at NAK, STALL or DISABLED, data endpoint | Port | Port, SIE | None needed |
| STAT on EP0 with CTR_RX clear | Port, and the SIE on a SETUP | Port, SIE | Settle, plus the post-write SETUP check |
| CTR_TX, CTR_RX | SIE sets, port clears | Port | Written as 1 by every STAT write; the EP0 gate service moves a data endpoint's CTR bits and EP0's CTR_TX into the pending sets the poll reads ([WCH PMA SETUP slot against a merged data stage](#wch-pma-setup-slot-against-a-merged-data-stage)) |

| Event | R0 to first write | First write to R1 | R1 to correction | Cleared |
| --- | --- | --- | --- | --- |
| IN completion | Moves TX VALID to NAK: seen at R1, corrected, reported moved | Only on a VALID outcome, excluded by S1 | Same | `handle_in`, or the caller's CTR clear |
| OUT completion | Moves RX VALID to NAK: as above | As above | As above | `handle_out`/`handle_ep0`, or the caller's CTR clear |
| SETUP (EP0, CTR_RX clear) | Both fields to NAK: corrected to the target and reported. The caller checks for the latch. | A second SETUP is discarded (§21.2.2 (4)) | Same | The next poll's `handle_setup` |
| Bus reset | Settle finishes. The reset branch of the next poll reconfigures. | Same | Same | Reset branch |

#### Status-write timing budget

| Quantity | Bound or requirement | Source | Used in |
| --- | --- | --- | --- |
| Settle window (R0 to the last write), arm through check to settle in `publish_rx` and `ep_writev`, and settle through check to settle in `stall_control` | Under 27 full-speed bit times (2.25 µs) from the first read, with interrupts masked: the earliest that the SIE can decide on a token after the completion that moved the field. The requirement is half that, at the slowest HCLK the port runs USB at, as measured by H16. Unmeasured. | USB 2.0 §§7.1.10, 7.1.11, 8.4.1; RM v2.5 §21.2.2 (2), (3); hypothesis S1 | The transient argument in the [status-write decision](#status-write-decision) |
| Interrupt latency added by the critical section | The masked sequence is a few EPR accesses, with no wait inside it. | — | Other ISRs |

#### Status-write spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| RM v2.5 §21.3.6 (STAT RW1T), §21.2.2 (2)–(4) | A write to NAK, STALL or DISABLED reaches its target whatever the SIE did between the read and the write, and reports the move. | "USBD settle reaches its target whatever the SIE moved in the window" |
| USB 2.0 §§8.5.3.4, 9.2.7; RM v2.5 §21.3.6 | A refused EP0 request is answered with STALL, and the next SETUP is received. EP0 RX never ends at DISABLED. | "USBD stall_control outside a hold keeps EP0 open to the next SETUP", "USBD stall_control under a hold keeps TX at STALL when a TX left VALID completes" |
| USB 2.0 §§5.5.5, 8.5.3 | No data or status armed for A is offered once B is visible, including through a withdrawal that races B. A STALL meant for A is not left for B. | "USBD retire_ep0 does not re-arm A's reply for a SETUP in its window", "USBD handle_out0 does not re-arm a leftover chunk for the next SETUP", "USBD stall_control outside a hold leaves a SETUP in its window to the next poll", "USBD stall_control outside a hold withdraws its STALL before unmasking over a SETUP", "USBD ep_writev withdrawal stays at NAK when an IN completes in its window", "USBD publish_rx withdrawal stays at NAK when an OUT completes in its window" |
| USB 2.0 §9.1.1.5; `ep_open` contract in `core/src/core/usb.zig` | Closing a configuration disables its endpoints and leaves none at STALL. | "USBD ep_close_all leaves a racing endpoint DISABLED, not STALL" |

#### Status-write host tests

The PMA fake (`test_usb` in `usbd.zig`) gains:

- `before_stat_write: ?struct { ep: u4, event: TestEvent }`: delivered just before the next
  write to that EPR whose STAT toggle bits are not zero. That is the point between a helper's
  read and its write.
- `after_stat_write`, the same, delivered just after that write: the window between the first
  write and R1, so that a test can show that nothing the fake models moves a field that is not
  VALID.
- `in_done` and `out_done` that take an endpoint. Today they act on EPR0 only.
- SETUP reception that honours STAT_RX DISABLED: the fake accepts nothing, as §21.3.6 says.
  Today `deliver(.setup)` ignores STAT_RX.
- A log of each field's value after every EPR write, so that a test can assert the transient
  and the final value.
- A critical-section depth that the HAL's test build raises and lowers, so that a test can
  assert that a settle's accesses ran masked, and a count of the unmasks that leave EP0 at
  STALL in both directions over a latched SETUP: where a pending USB interrupt is taken.
- An arm over a VALID field panics, failing the test that makes it, unless the test sets
  `expect_arm_over_valid` to trip the assertion on purpose.

| Test | Setup, hook and assertion | Fails today because |
| --- | --- | --- |
| "USBD settle reaches its target whatever the SIE moved in the window" | For each target (NAK, STALL, DISABLED), each direction, and EP0 and a data endpoint: the field reads VALID, and `before_stat_write` delivers that direction's completion (and, on EP0, a SETUP). The field ends at the target, at most two writes and two reads run, both run masked, CTR stays set, and the move is reported. A control with no event makes one write. | No settle exists. `set_stat_*` leave VALID, DISABLED or STALL (the outcome table). |
| "USBD stall_control outside a hold keeps EP0 open to the next SETUP" | An owned control read with TX VALID (a chunk armed after the release) and PMAOVR latched. `before_stat_write` on EP0 delivers `in_done`. Both fields end at STALL, and a SETUP delivered next is accepted and dispatched by the next poll. A second case has status OUT armed (RX VALID) and delivers `out_done` instead. | TX ends at DISABLED. In the RX case, RX ends at DISABLED and the fake refuses the SETUP. |
| "USBD stall_control under a hold keeps TX at STALL when a TX left VALID completes" | Under a SETUP's hold the fake sets TX VALID, a state no port path leaves there (no IN is armed under a hold, [release before an IN](#merged-stage-decision)), and the HAL's `stall_control` runs; `before_stat_write` delivers `in_done`. TX ends at STALL: the settle stays correct there although no path needs it. | TX ends at DISABLED. |
| "USBD stall_control outside a hold leaves a SETUP in its window to the next poll" | As the first stall case, but `before_stat_write` delivers SETUP B. B's first IN gets NAK, not STALL, until the next poll dispatches B, and the request is retired. | TX ends at DISABLED, or at STALL over B's NAK. |
| "USBD stall_control outside a hold withdraws its STALL before unmasking over a SETUP" | As the previous case. No unmask leaves EP0 at STALL in both directions with B's SETUP latched, the depth ends at zero, and both fields end at NAK with B latched. | The settle's correction writes A's STALL over B's NAK and its critical section ends before the settle back to NAK. |
| "USBD retire_ep0 does not re-arm A's reply for a SETUP in its window" | TX VALID with A's marker chunk, CTR_RX clear, and `retire_ep0` reached outside a hold. `before_stat_write` delivers SETUP B. TX reads NAK afterwards, and B's first IN data packet carries B's reply, never A's marker. A second case delivers `in_done` and asserts NAK with no second IN completion. | TX is re-armed VALID at DATA1, and B's first IN takes A's chunk. |
| "USBD handle_out0 does not re-arm a leftover chunk for the next SETUP" | A control read's status OUT with a chunk still armed. `before_stat_write` delivers SETUP B during the TX withdrawal. TX reads NAK and B is dispatched with its own reply. | TX is re-armed VALID with A's chunk. |
| "USBD publish_rx withdrawal stays at NAK when an OUT completes in its window" | The existing `before_valid` RX hook latches SETUP B across the arm. `before_stat_write` delivers `out_done` during the withdrawal. RX reads NAK, B is answered with STALL, and no further OUT is accepted. | RX is re-armed VALID and the fake accepts a further OUT. |
| "USBD ep_writev withdrawal stays at NAK when an IN completes in its window" | The existing `before_valid` TX hook latches SETUP B across a chunk's arm. `before_stat_write` delivers `in_done` during the withdrawal. TX reads NAK, and the fake records no second IN of A's chunk. | TX is re-armed VALID with A's chunk. |
| "USBD handle_setup repeated NAK settles a stale TX" | The fake leaves TX VALID at a SETUP's dispatch, and `before_stat_write` delivers `in_done`. TX reads NAK before the handler runs. | TX is re-armed VALID. |
| "USBD ep_close_all leaves a racing endpoint DISABLED, not STALL" | Two data endpoints, one with IN armed and one with an OUT listen. `before_stat_write` delivers that endpoint's completion during `ep_close_all`. Both fields end at DISABLED with CTR clear. After `ep_open`, each reads NAK at DATA0. | The raced field ends at STALL. The reopen case is a control: `ep_open` already rewrites STALL to NAK. |
| "USBD arms and completion-time NAKs are not raced by the SIE" | Controls, passing today. `before_stat_write` and `after_stat_write` deliver every event the fake models during `ep_listen`, `ep_writev` on a data endpoint, `handle_out`, `handle_in`, `ep_open` and `Epr.configure`. Each field ends where the call puts it, because no event moves a field that is not VALID. Test builds trip the arm's not-VALID assertion when a test arms over VALID. | Passes today, apart from the assertion, which does not exist yet. |

#### Status-write hardware test

| ID | Boards | Procedure and criterion |
| --- | --- | --- |
| H16 | CH32V203 board for USBD (PMA) | (1) Time `Epr.settle`, and the arm-check-settle sequence, with the cycle counter at the slowest HCLK the port runs USB at. Pass below half the 2.25 µs bound. (2) With a host that polls a bulk IN without pause, firmware repeatedly arms sequence-numbered packets and withdraws them with settle, counting the moves it reports. The host log must hold no duplicate and no gap beyond the withdrawn packets. Repeat for bulk OUT with the host sending sequence-numbered packets: no accepted packet may be overwritten unread. A run that reports no moves has not tested the race: sweep the withdrawal delay until moves are reported. (3) Force `stall_control` with EP0 TX VALID while the host sends IN tokens, sweeping the delay. Every run must answer the next SETUP. (4) Run (2) with the PMAOVR and ERR paths provoked, and record whether STAT changes on them (S2). (5) Send EP0 OUTs with STAT_RX at NAK and record whether CTR_RX or DTOG_RX changes (S3), alongside the DTOG_RX probe of H14. (5) is answered by S3, observed on CH32V203; H17 carries what remains of it. |

Hypotheses:

- **S1.** The SIE reads STAT for a token only after it has matched the token's endpoint
  address. This is an inference from §21.2.2's wording and the token format; no manual
  states the sampling point. H16 (2) and (3) test it.
- **S2.** PMAOVR and ERR leave STAT unchanged. The manual describes the handshake, not the
  register.
- **S3.** Observed on CH32V203: a CONTROL-typed EP0 acknowledges an OUT whose PID matches
  DTOG_RX while STAT_RX is NAK, writes it into
  the slot and toggles DTOG_RX. With CTR_RX clear it also sets CTR_RX and clears SETUP. With
  CTR_RX held it changes neither, so the slot is overwritten with no latch. An IN at STAT_TX
  NAK changes nothing. An OUT whose PID differs from DTOG_RX is ACKed and writes nothing
  (G5). STAT stays at NAK in every case, so settle is unaffected. The manual
  says the opposite (RM v2.5 §21.2.2 (3)), and TinyUSB's FSDEV driver works around the same
  behaviour on CH32. The H14 DTOG_RX observation had this cause.
  [WCH PMA SETUP slot against a merged data stage](#wch-pma-setup-slot-against-a-merged-data-stage)
  is the rule that answers it.

#### Status-write prior art

- ST's HAL for the same block (stm32f1xx-hal-driver v1.1.10): `PCD_SET_EP_TX_STATUS` and
  `PCD_SET_EP_RX_STATUS` in `stm32f1xx_hal_pcd.h` read EPnR, XOR the requested state into the
  STAT bits, and write it with both CTR bits as 1. That is the same single read and write.
  `USB_EPStopXfer` (to NAK), `USB_DeactivateEndpoint` (to DISABLED) and `USB_EPSetStall` in
  `stm32f1xx_ll_usb.c` use the macros on endpoints that may be VALID, with no re-read and no
  masking. The race is present there and not mitigated.
  [HAL PCD header](https://github.com/STMicroelectronics/stm32f1xx-hal-driver/blob/v1.1.10/Inc/stm32f1xx_hal_pcd.h)
  · [LL USB](https://github.com/STMicroelectronics/stm32f1xx-hal-driver/blob/v1.1.10/Src/stm32f1xx_ll_usb.c)
- ST's RM0008 Rev 21 §23.5.2 (USB_EPnR), prior art for the same block, warns that
  "Read-modify-write cycles on these registers should be avoided because between the read and
  the write operations some bits could be set by the hardware". It prescribes an "invariant"
  value for every bit not being changed: 1 for CTR, 0 for the toggles. The port already
  writes those. The invariant values protect the bits a write leaves alone, not the STAT field
  it changes, and the RM gives no sequence for that. The CH32FV2x_V3x RM v2.5 has no
  counterpart to the note. It has only §21.2.2 (1)'s statement that an enabled endpoint's
  EPRx is modified "in real time by the hardware".
- TinyUSB 0.21.0, `src/portable/st/stm32_fsdev`: `ep_change_status` (in `fsdev_common.h`)
  XORs the state into a value read once. `ep_write(..., need_exclusive)` masks the USB
  interrupt around the write only, against TinyUSB's own ISR, not the SIE. `dcd_edpt_stall`
  writes VALID to STALL from one read, the write of the outcome table. `dcd_edpt_close_all` writes 0,
  which leaves STAT unchanged and clears EA and type. The race is present and not mitigated.
  Its CH32 EP0 path switches EP0's type to BULK to block what it calls unsolicited OUT ACKs
  (S3). That gate answers a different problem, and the SETUP-slot rule adopts it
  ([WCH PMA SETUP slot against a merged data stage](#wch-pma-setup-slot-against-a-merged-data-stage)).
  [dcd_stm32_fsdev.c](https://github.com/hathach/tinyusb/blob/0.21.0/src/portable/st/stm32_fsdev/dcd_stm32_fsdev.c)
  · [fsdev_common.h](https://github.com/hathach/tinyusb/blob/0.21.0/src/portable/st/stm32_fsdev/fsdev_common.h)
- In this tree, the STM32F103 port's `change_rx_status` and `change_tx_status`
  (`port/stmicro/stm32/src/hals/STM32F103/usb_internals/usb_ll.zig`) compute the toggles from
  one read and write them through `modify`, which reads the register again. The race is the
  same, and the window is wider. That port is outside this design. The WCH `Epr.arm` and the
  post-write SETUP check are this tree's only existing handling of an SIE move across an EPR
  write, and settle extends that handling to withdrawals.

### WCH PMA SETUP slot against a merged data stage

EP0 on USBD has one packet buffer. `on_bus_reset_local` points ADDR0_TX and ADDR0_RX at the
same 64 bytes, so a SETUP, a data OUT and a reply chunk all pass through one slot. The port
copies a SETUP from that slot while the SETUP's CTR_RX is held, and the
[WCH control-write guard](#wch-control-write-guard) and the USBD paragraph of
[enforcement in the ports](#enforcement-in-the-ports) take the hold to keep the slot stable.
It keeps out another SETUP. It does not keep out the host's data stage. This section is the
rule that keeps a data OUT out of the slot while an EP0 latch is held (the gate), the interrupt
that installs it, and the detection that refuses a request when a packet gets in anyway (the
backstop).

#### Merged-stage hardware behaviour

The manual says that for an OUT or SETUP to an endpoint that is ready to receive, the SIE
"judges whether the PID of the received data matches according to the DTOG_RX bit. If it
matches", it saves the packet; it does not say what happens when the PID does not match. An OUT
to an endpoint whose STAT_RX is NAK is NAKed, "except for the SETUP request", and "the data will
not be written into the receive buffer" (RM v2.5 §21.2.2 (3)). A SETUP forces both DTOG bits to
DATA1 and both STAT fields to NAK, and a SETUP that arrives while CTR_RX is set is discarded with
no handshake (§21.2.2 (4)). A completed OUT toggles DTOG_RX, sets STAT_RX to NAK, sets CTR_RX
and writes the received length into COUNTx_RX. A packet with a CRC or other error is still
written into the buffer "at least until the data point where the error occurred", with no ACK
and with ISTR ERR set (§21.2.2 (3)).

Observed on CH32V203 at full speed, with probe firmware that reads EPR0, COUNT0_RX and the slot,
and writes EPR0 only where the row says so. "ACKed" is read from the host's next stage: the host
went on to the stage after this packet, which it does only once the packet is acknowledged.

| Stimulus | EP0 when it arrives | What changed |
| --- | --- | --- |
| A data OUT whose PID matches DTOG_RX | A SETUP's CTR_RX held, EP_TYPE CONTROL, STAT_RX NAK | ACKed. The slot holds the OUT's bytes, DTOG_RX toggled, and COUNT0_RX is rewritten (a zero-length status OUT left 0). CTR_RX, SETUP and STAT_RX are unchanged, so no latch records the packet. |
| A data OUT whose PID matches DTOG_RX | CTR_RX clear, EP_TYPE CONTROL, STAT_RX NAK | ACKed as an ordinary completion: CTR_RX set, SETUP clear, DTOG_RX toggled, STAT_RX NAK. |
| A data OUT whose PID differs from DTOG_RX | EP_TYPE CONTROL, STAT_RX NAK, with CTR_RX held or clear | ACKed. Nothing is written to the slot, DTOG_RX is unchanged, and no latch is set. |
| A data OUT, either PID | A SETUP's CTR_RX held, EP_TYPE BULK (the gate written), STAT_RX NAK | Not ACKed: the host sent it again until the release, and it then completed once with its own latch. The slot, DTOG_RX, CTR_RX and SETUP are unchanged. COUNT0_RX can still be rewritten: a zero-length OUT NAKed this way left a value larger than the slot. |
| A data OUT whose token came just before the gate write | A SETUP's CTR_RX held; the gate written while the packet was on the bus | Completed as an ungated merge: written, ACKed, DTOG_RX toggled. The bytes reached the slot before the toggle, which came at the packet's completion; no completed packet left the slot changed without the toggle. |
| The gate write (`0x8080`) | A SETUP's CTR_RX held | Only EP_TYPE changed. |
| An IN | A SETUP's CTR_RX held, STAT_TX NAK | Nothing changed: the IN is NAKed, as the manual says. |
| An IN | A SETUP's CTR_RX held, STAT_TX VALID, EP_TYPE BULK | Answered as on a control endpoint: the chunk was sent at DTOG_TX, then STAT_TX went to NAK, DTOG_TX toggled and CTR_TX was set. |
| The data stage of a control write | A SETUP latched, PC xHCI host on a root port | The data's bytes reached the slot as early as about 20 µs after the SETUP latch (observed on CH32V203). |

Below, an OUT that lands while CTR_RX is held is called *merged*: it is acknowledged, it writes
the slot and COUNT0_RX, and it toggles DTOG_RX, and nothing else records it. The first row
contradicts §21.2.2 (3), and is hypothesis S3 of the
[status-write hardware test](#status-write-hardware-test). With a HAL that has no gate, the same
board dispatched as a request the bytes `00 c2 01 00 00 00 08`, which are a SET_LINE_CODING data
stage, and answered it with STALL. A data packet merged over the SETUP before `handle_setup`
copied it is the explanation that fits; no device trace recorded that dispatch.

The endpoint type is the lever. "Only control endpoints will have SETUP transfers, other types
of endpoints ignore such transfers", and "the OUT packet of the control endpoint is handled in
the same way as a normal endpoint" (§21.3.6, EPTYPE). EP_KIND means STATUS_OUT on a control
endpoint and DBL_BUF on a bulk one (§21.3.6, EP_KIND). The manual does not describe the CH32's
acknowledgement at NAK, so it says nothing of whether the type governs it. TinyUSB's FSDEV
driver relies on it: on CH32 it types EP0 as BULK from a SETUP until the next stage is armed,
"to block unsolicited EP0 OUT ACK" ([prior art](#merged-stage-prior-art)). The fourth row is
that behaviour observed (hypothesis G1), and the gate below rests on it.

The instances of the defect, by when the OUT lands:

| Instance | When the OUT lands | What the slot and EPR0 hold, ungated | Current HAL | Rule below |
| --- | --- | --- | --- | --- |
| 1 | Before the SETUP copy | The OUT's bytes over the SETUP's. DTOG_RX DATA0. | The data is dispatched as a request. | NAKed once the gate is written. A packet decided before the gate is refused at the first reads (DTOG_RX). |
| 2 | During the copy, or completing after it | A mix of SETUP and OUT bytes. DTOG_RX flips during or after the copy. | The mixed bytes are dispatched as a request. | As 1. A packet decided before the gate that completes after the first reads is refused by the watch. |
| 3 | After a clean copy, while a control write's SETUP is held | The OUT's bytes. DTOG_RX DATA0. | Not delivered. After the release, `publish_rx` writes DTOG_RX back to DATA1 and opens RX VALID. The host has had its ACK and sends status IN, which gets NAK until the host's software timeout. | NAKed until the release. Refused by the pre-release check if one is merged anyway. |
| 4 | Between the last read before the release and the CTR_RX clear | The clear takes the hold. CTR_RX clear, DTOG_RX toggled. | As for 3 | NAKed: the gate holds until the clear itself. Refused after the release if one is merged anyway. |
| 5 | After the CTR_RX clear | An ordinary completion with its own latch | `publish_rx` arms over it: DTOG_RX is rewritten and STAT_RX goes VALID, so a further OUT can overwrite the packet before `handle_data0` copies it. | The normal path for a data stage the host sent during the hold. The service gates the packet's latch, and the next poll's `handle_data0` takes it. |
| 6 | A control read's hold, after the host took a reply published under it | The status OUT, merged: DTOG_RX toggled, COUNT0_RX 0, the slot's first bytes overwritten | Not seen. The status OUT armed after the release waits for a packet the host has already sent, and the read stays open until the next SETUP. | No reply is published under the hold: the reply is copied under it and armed after the release (**Release before an IN**), so the host has nothing to take before the release and sends no status OUT into the hold. The gate holds for the whole hold, as for 7. The status OUT comes after the release with its own latch and is moved ([the class](#ep0-out-latches-that-no-stage-follows)). |
| 7 | A no-data request's hold | An OUT that the request does not have | Not seen | NAKed until the release: the status IN is armed only after it, so the gate holds for the whole hold. STALL if one merges, from the pre-release check or `after_release`. One that comes after the release, before or after the status IN, is unlistened: moved, and the request refused from the record ([the class](#ep0-out-latches-that-no-stage-follows)). |
| 8 | A control write's data-packet hold | The next data packet, or a retransmission of the held one | Before the copy nothing sees it. The post-copy guard re-enumerates if the slot or count changes during the copy. | The gate covers data latches as it covers SETUP latches, and the data intake runs the same first reads, watch and pre-release check as a SETUP's. Under the gate the next packet and a retransmission are NAKed. After the release, which comes before the status IN, a retransmission of the last packet differs from DTOG_RX and is ACKed without being written (G5). A packet decided before the gate is refused by the first reads or the watch, and one merged after it by the pre-release check. Two packets merged before the first reads are S5. No IN is published under this hold, so the gate holds until the release. |

#### Merged-stage decision

**Gate.** EP0 is typed BULK from the first moment software sees a listened EP0 CTR_RX latch (a
SETUP, or a data packet the request listens for; an unlistened latch is moved instead, as
[EP0 OUT latches that no stage follows](#ep0-out-latches-that-no-stage-follows) says) until the
write that clears that CTR_RX. No TX arm is made under a hold (rule 4), so nothing lifts the
gate before that write. It is CONTROL at every other time. Under the gate an OUT to EP0 is NAKed and the host sends it
again (G1; USB 2.0 §8.4.5), and a SETUP gets no handshake, because the held CTR_RX discards it
(§21.2.2 (4)) and a bulk endpoint ignores it (§21.3.6, EPTYPE). The slot and DTOG_RX then
change only through a packet that the SIE decided on before the gate landed (G4). COUNT0_RX is
not covered: a NAKed OUT can rewrite it (G1), so no rule reads COUNT0_RX after the gate is
written. The length of the held packet comes from the latch snapshot that the gate's writer
takes before it writes the gate.

The software state of the gate is `ep0_gate`, `open` (no hold, or a latch not yet seen) or
`gated`. It changes only in the service and inside the port's critical sections, so the two
never interleave.

1. **Service.** The USBD gate service runs from PFIC vector 36 (USB_LP, RM v2.5 §§9.3, 21.2.1)
   through the shared dispatcher, with the rules of
   [gate installation](#merged-stage-gate-installation). Each pass reads EPR0 once. If CTR_RX is
   set and `ep0_gate` is `open`, the service checks whether the latch is listened (SETUP set, or
   `ep0_expect_data` set). For a listened latch it reads COUNT0_RX, stores the EPR0 and COUNT0_RX
   values in the latch snapshot `ep0_latch`, writes the gate, sets `ep0_gate` to `gated`, and
   clears CTRM. An unlistened latch it moves, with CTRM left set, reading COUNT0_RX for the
   move's lost-SETUP checks
   ([EP0 OUT latches that no stage follows](#ep0-out-latches-that-no-stage-follows)). It then
   moves the other latches (rule 6). A pass ends by reading EPR0 and every EPR it moved a
   bit of again, and repeats if a new latch has appeared there, up to a named bound of passes; a
   latch that comes later is left to the next interrupt or to the late gate.
2. **Service EPR0 writes are constants.** The service never writes an EPR0 field that it took
   from a read. Its EPR0 write is one of:

   | Service action | EPR0 write | Fields |
   | --- | --- | --- |
   | Gate | `0x8080` | CTR_RX and CTR_TX written as 1 (both kept), every toggle bit 0 (STAT and DTOG kept), EP_TYPE BULK, EP_KIND 0, EA 0 |
   | Gate, and move CTR_TX latched with it | `0x8000` | As the gate, with CTR_TX written as 0 (cleared) |
   | Move CTR_TX while `ep0_gate` is `gated` | `0x8000` | EP_TYPE BULK kept |
   | Move CTR_TX while `ep0_gate` is `open` | `0x8200` | EP_TYPE CONTROL |
   | Move an unlistened EP0 OUT while `ep0_gate` is `open` | `0x0280` | CTR_RX written as 0 (cleared), CTR_TX as 1, EP_TYPE CONTROL |
   | Move an unlistened EP0 OUT, and CTR_TX latched with it | `0x0200` | As the row above, with CTR_TX written as 0 (cleared) |

   EP0's EA is 0, and the port never sets EP_KIND on EP0, so these constants are EP0's software
   fields exactly. CTR_RX and CTR_TX latched together on entry take the second row, so the gate
   and the move are one write and neither undoes the other. The service clears CTRM by writing
   CNTR from the port's software copy of CNTR with CTRM clear; the port writes CNTR only through
   that copy, in a critical section.
3. **Late gate.** `handle_setup` and `handle_data0` begin in one critical section that reads
   `ep0_gate`. If it is `open`, the service has not run for this latch (vector 36 was held off by
   a critical section or another handler, or the application owns the vector). The port then
   does what the service would: reads EPR0 and COUNT0_RX into `ep0_latch`, writes `0x8080`, sets
   `gated` and clears CTRM, all in that critical section, before its first reads. A packet that
   the late gate did not stop is caught by the backstop. The poll's late move of an
   unlistened latch (the opening section of `handle_ep0`) is counted with the late gates. Its
   late release of a gated latch whose listen has ended is not: that latch was gated before the
   poll.
4. **No IN under a hold.** No TX arm on EP0 is made while `hold` is not none. Every IN that
   `ep_writev(.ep0)` or `ep_ack(.ep0)` is asked for under a hold is armed after the hold's
   release (**Release before an IN**, below): a control write's or a no-data request's status
   IN, and a control read's reply, its first chunk or the zero-length reply of a device-to-host
   request with nothing to send. The reply's bytes are copied into the slot under the hold,
   before the release; only the arm waits. So every EP0 TX arm meets EP0 outside a hold, and
   no TX arm writes the gate. The arms outside a hold are those, and a later reply chunk or
   terminating ZLP that `handle_in` asks core for. With `ep0_gate` `gated` at an arm, the gated
   latch is a SETUP B that latched after `ep0_current`'s unmasked read and that the service
   gated before the arm's masked section began (the `ep_writev(.ep0)` row of
   [port EPR0 accesses against the move](#ep0-out-latches-that-no-stage-follows)); inside that
   section the service does not run (rule 7).
   The arm takes EP_TYPE from `ep0_gate` (rule 7), so EP0 stays BULK and B stays gated. The
   arm's post-write check, in the same masked section, sees B and withdraws TX with settle.
   For a non-empty chunk it sets `discard_setup` and retires the request: a later chunk's copy
   ran outside the hold and may have overwritten B's bytes, and a TX left VALID across B's
   reception would offer A's bytes to B's first IN (the `ep_writev` withdrawal row of the
   [status-write call sites](#status-write-call-sites)). The next poll's `handle_setup` then
   drops B with STALL under its hold, and the release lifts the gate. For a zero-length chunk
   it only retires the request, and B is served. A first reply's or a status IN's arm that
   reads B before its write arms nothing (below). The other arms on EP0 are RX arms
   (`publish_rx`'s arm). Data endpoint arms do not touch `ep0_gate`.
5. **Lift at the release.** Every write that clears EP0's CTR_RX writes EP_TYPE CONTROL in the
   same write: the release of a SETUP or data hold, the release after a refusal, a retirement,
   the poll's late release of a gated latch whose listen has ended, `reenumerate`'s clear at the
   end of the detach interval (**Re-enumeration**), and `Epr.configure` at a bus reset and in
   `start`. In the same critical section the port sets
   `ep0_gate` to `open`, sets CTRM, and then reads EPR0 once more: a CTR_RX latched since the
   clear is gated there if it is listened, as the late gate does, or moved if it is not, as the
   service does. A latch that came while CTRM was clear is therefore handled whether or not
   setting CTRM raises the interrupt. At every moment that a SETUP can be
   received, EP0 is therefore a control endpoint. The manual is not consistent about what a
   control endpoint does with a SETUP at NAK. §21.2.2 (3) and (4) say that a SETUP is
   acknowledged and received "ignoring the content of STAT_RX and DTOG_RX". §21.3.6 (EPTYPE)
   agrees for STALL ("the SETUP packet will be received correctly") but says that a control
   endpoint "in NAK state when receiving the SETUP packet ... will not respond to the request,
   and a reception error will occur". The design relies on §21.2.2: EP0 waits for every SETUP
   at NAK (idle is TX and RX NAK, and a cleared latch leaves RX at the NAK its completion set),
   and on CH32V203 a SETUP was received there (H14: a SETUP sent again after an ordinary OUT's
   clear was served, with RX at that NAK). One reading that reconciles the two is that the
   EPTYPE sentence describes the discard under a held CTR_RX of §21.2.2 (4), whose endpoint is
   at the NAK the completion set (an inference). The gate does not change this: if a part
   followed the EPTYPE sentence, no SETUP would be received at idle with or without it, the
   open item at the end of the USBD paragraph of
   [enforcement in the ports](#enforcement-in-the-ports).
6. **Other latches.** The service clears every CTR bit it does not gate and records it in
   software: a data endpoint's CTR_RX or CTR_TX, and EP0's CTR_TX. For EP0 it writes the
   constants of rule 2. For a data endpoint it writes that EPR once with the CTR bit to clear as
   0, the other CTR bit as 1, every toggle bit as 0, and EA, EP_TYPE and EP_KIND as read in the
   same pass. Those three fields are written only by the port, whose EPR writes all run masked
   (rule 7), so the value read is the value the port last wrote. It sets the endpoint's bit in
   `ctr_rx_pending` or `ctr_tx_pending` with an atomic OR. After a completion the endpoint's
   STAT is NAK (§21.2.2 (2), (3)), and only the port moves it from there, so the count and the
   buffer stay as the completion left them. A listened EP0 CTR_RX is never moved: it is the
   hold. An unlistened one is moved to bit 0 of `ctr_rx_pending` with the record of
   [EP0 OUT latches that no stage follows](#ep0-out-latches-that-no-stage-follows).
   Without the moves, a data endpoint's latch would keep ISTR CTR set, and the service could
   only clear CTRM and leave the next SETUP ungated until the next poll.
7. **Port EPR writes from a read.** Every EPR write in the port that is computed from a read
   runs with interrupts masked from the read to the write, on data endpoints as on EP0, as
   settle already does. Every EP0 write takes EP_TYPE from `ep0_gate` (BULK while `gated`,
   CONTROL otherwise), never from the read, and EP_KIND as 0. The `Epr` helpers (`arm`,
   `settle`, `clear_ctr_rx`, `clear_ctr_tx`, `clear_dtog_*` and the STAT setters) follow this
   for EP0 and keep EA, EP_TYPE and EP_KIND as read for a data endpoint, which rule 6 makes
   exact.
8. **Reading a latch.** The poll reads a latch as the register's CTR bit, then the pending bit,
   and takes their OR. A bit moves only from the register to the pending set, so the register
   read first cannot miss it. Every reader of CTR_TX or of a data endpoint's CTR_RX uses the OR:
   the CTR loop, which runs while ISTR CTR or either pending set is non-zero and visits the
   endpoints in their union, not ISTR EP_ID alone; `handle_in` and `handle_out`; and the
   post-write checks of `ep_writev`. The order guarantees only that the OR sees a latch; it
   does not make the register read and the pending read one sample. A decision that pairs the
   OR with another field of the same EPR (a toggle, a STAT, SETUP) makes both reads in one
   masked section, with nothing between them: unmasked, the service can move a completion that
   came after the register read, and the OR then pairs that completion with fields read from
   before it. A decision that needs only the latch, such as which handler runs, needs no such
   section. EP0's CTR_RX moves only when it is unlistened, and its
   record is bit 0 of `ctr_rx_pending`. Two readers take the record with the register, in the
   same masked section: `handle_ep0`, whose opening section moves an unlistened latch it finds,
   releases a gated latch whose listen has ended, and takes the record before any other EP0
   decision, and `publish_rx`'s arm, which treats a
   set record as a latch and arms nothing ([EP0 OUT latches that no stage follows](#ep0-out-latches-that-no-stage-follows)).
   The intake, the watch and the pre-release check read EP0's CTR_RX from the register: they
   run under a hold, when `ep0_gate` is not `open` and nothing moves. The readers of a latched
   SETUP (`ep0_current`, `after_release`, `handle_out0`, the post-write checks of `ep_writev`
   and `publish_rx`, `stall_control`) read the register as well: a move clears only a latch
   with SETUP clear and never sets CTR_RX, so a latched SETUP reads the same on either side of
   a move. A handler clears the pending bit (atomic AND) where it clears the register bit. A
   bus reset, `start` and `stop` clear the pending bits of every endpoint, EP0's record
   included, and `ep_close_all` those of the data endpoints it closes (it does not touch EP0),
   each in the critical section of its EPR writes. `reenumerate` clears EP0's latch, its record
   and its gate in one masked section (**Re-enumeration**, below), so a lost SETUP that
   `after_release` and a move both saw re-enumerates once. It leaves the data endpoints'
   registers and pending bits to the bus reset that the host sends to the reattached device.
9. **Interrupt enables.** CNTR enables CTRM only while `ep0_gate` is `open`. A RESET flag would
   keep ISTR set with nothing in the service to clear it, so RESETM stays clear and the poll reads
   ISTR RESET. The manual does not say whether the request a set ISTR CTR raises in the PFIC
   follows the flag or is latched once (§§9.1.2, 9.5.2.5 describe a pending bit per interrupt,
   and §21.3.2 only the flags), so the design holds on both readings: CTRM is cleared while EP0's
   latch is held, which stops a request that follows the flag, the service tolerates being run
   again on a pending bit with nothing to do, and rule 5 gates a latch that came while CTRM was
   clear. The poll runs in the foreground or below vector 36's priority (`poll(true, …)` stays
   unsupported), so the service never runs inside one of the poll's critical sections.

The service writes no slot, no COUNT, no STAT and no DTOG, and calls nothing in core. Its only
CTR_RX clear on EP0 is the move of an unlistened latch. Every other step of a control transfer
stays in the poll.

**Intake, the backstop.** `handle_setup` for a SETUP latch and `handle_data0` for a data latch
run the same steps. The snapshot they deliver is sample 1.

1. **First reads.** The latch snapshot `ep0_latch`, then EPR0 and ISTR read fresh. A SETUP is
   taken only if the snapshot shows CTR_RX and SETUP set, DTOG_RX at DATA1 (the DATA1 the SETUP
   forced, §21.2.2 (4)) and COUNT0_RX 8. A data packet is taken only if the snapshot shows CTR_RX
   set, SETUP clear, DTOG_RX equal to `ep0_rx_pid` flipped (the toggle one completion leaves),
   and a count within the listen and 64 bytes. In both, the fresh EPR0 must show CTR_RX set and
   the snapshot's SETUP and DTOG_RX, and ISTR must show RESET, PMAOVR and ERR clear. A DTOG_RX
   other than expected is a merged OUT (instance 1, or S5 under a data hold). ERR is a packet
   that failed over the slot. A count outside the bound in the snapshot is today's overrun
   rule.
2. **Copy.** Sample 1 copies the packet with volatile reads: eight bytes for a SETUP, the
   snapshot's count for a data packet.
3. **Watch.** With HAL time running, the port repeats one iteration until `pma_ep0_watch_us`
   has passed since sample 1 ended. Each iteration runs with interrupts masked and reads EPR0 and
   ISTR, then the bytes sample 1 copied. Anything that differs from the first reads (DTOG_RX,
   CTR_RX, SETUP, ERR, PMAOVR or RESET), or a byte that differs from sample 1, refuses the
   packet, under a SETUP latch and under a data latch alike. A byte change with DTOG_RX
   unchanged is a data packet still arriving: its bytes reach the slot before its completion
   toggles DTOG_RX (G4), so the watch refuses it at the byte change, without waiting for the
   toggle. COUNT0_RX is not read. An interval with no change ends the watch, and the snapshot
   stands.
4. **No HAL time.** If `hal.time.is_running()` is false, the packet is refused. Without the
   wait, a packet in flight could be delivered. This is the precondition the USBHS settle wait
   has.

Why a snapshot that passes was not written by a data OUT:

- An OUT that the SIE decides on after the gate writes neither the slot nor DTOG_RX (G1).
- An OUT decided before the gate that completed before the latch snapshot or the first reads
  leaves DTOG_RX toggled, and step 1 refuses it. A packet that writes the slot also toggles
  DTOG_RX (G4). Two such OUTs return DTOG_RX to its value: the residual of S5.
- An OUT decided before the gate that completes later does so within the longest time from an
  OUT token to its ACK, which `pma_ep0_watch_us` exceeds. The token came before the gate, and
  the gate came before the first reads, so the completion falls before the watch ends, and the
  watch sees its DTOG_RX toggle. A byte it wrote after sample 1 is a sample change.
- The length delivered is the snapshot's, taken before the gate, so a NAKed OUT that rewrites
  COUNT0_RX under the gate changes nothing delivered.
- Every outcome the watch can see is refused. With the gate in place a data stage writes
  nothing during the watch, so the watch refuses only a packet that beat the gate.

**Refusal.** STALL in both directions under the hold, through the settle of `stall_control`
under a hold, then the release, which lifts the gate. Nothing is delivered. The latch was
acknowledged, and the host has sent, or is about to send, the next stage of the same request:
that request is the current one. STALL ends it at its next transaction (USB 2.0 §8.5.3.4). The
host reports a request error at once, not at its software timeout, and the next SETUP is
received whatever STAT holds (§21.2.2 (4); §21.3.6 EPTYPE for STALL, and rule 5 for its
sentence on NAK). A refused SETUP is never retried by the host
controller, which saw its SETUP stage complete. The class driver or the application sees one
failed request.

**Pre-release check.** Before the release clears the CTR_RX of any EP0 hold, the port reads EPR0
and ISTR, and compares the slot with sample 1. It runs before anything is copied into the slot:
a control read's reply is copied after it, and the reply check before the arm covers the copy
(**Release before an IN**). If DTOG_RX, ERR, PMAOVR
and the slot match the first reads, it releases. ISTR RESET takes the reset path. No hold has an
IN published under it (rule 4), so under every hold the host owes the device nothing it can
answer with an OUT: a toggled DTOG_RX or a slot change is a packet that passed the gate, and the
request is refused. ERR and PMAOVR refuse the request as well. A slot change with DTOG_RX
unchanged is a packet still arriving (G4), refused as the watch refuses it.

**After the release.** `after_release` reads EPR0 after the clear. It reads no TX field: no IN
was armed under the hold (rule 4), so TX holds nothing that the hold's request published. It
adds these cases to today's checks, for every hold:

- CTR_RX clear and DTOG_RX different from the first reads: an OUT merged between the
  pre-release read and the clear, and the clear took its only latch (instance 4 if G1 fails).
  The request is refused with `stall_control` outside a hold: settle to STALL, then that row's
  SETUP check.
- CTR_RX set and SETUP clear: an OUT completed after the clear with its own latch (instance 5).
  The service or the release's own read gates it if it is listened, and moves it if it is not
  ([EP0 OUT latches that no stage follows](#ep0-out-latches-that-no-stage-follows)). This case
  is seen only if the service has not yet run for that latch. The port writes no EPR. It records
  the listen as armed (`ep0_listen`), and leaves the packet to the next poll: `handle_data0` for
  a listened one, the poll's late move and `handle_out0` on its record for an unlistened one. A
  move after this read changes nothing here: the next poll takes the record instead. When the
  release came from `ep_writev(.ep0)`, `release` returns false and the call returns 0 before its
  arm, so the arm is never reached and nothing is armed, for a status IN and a read's reply
  alike (**Release before an IN**, step 4).
- SETUP set with CTR_RX clear after a data hold re-enumerates, as today. If a move made the
  clear that lost that SETUP, its record carries the same observation; `reenumerate` clears the
  record (rule 8), so the poll does not re-enumerate a second time.
- A read that passes every check leaves the release to `publish_rx`. An unlistened OUT that
  completes after this read is moved by the service before the arm can see it in the register;
  the arm reads the record (below).

**Release before an IN.** `ep_writev(.ep0)` called under a hold ends the hold before it arms
anything. The calls it covers are a control write's status IN after its last packet, a no-data
request's status IN (core's `ep_ack`, always zero-length), and a control read's reply under its
SETUP hold: the first chunk, or the zero-length reply of a device-to-host request with nothing
to send. The order is:

1. `ep0_current`, as for every EP0 arm.
2. The pre-release check above, in its ordinary form, the slot compared with sample 1. No IN has
   been published under this hold, so a DTOG_RX toggle, a slot change, ERR or PMAOVR is a packet
   that passed the gate: the request is refused with STALL under the hold and released, and
   nothing is copied or armed.
3. For a read's reply, the copy: the chunk into the slot and its length into COUNT0_TX, under the
   hold. The gate is still in place, so no OUT writes the slot (G1) and no SETUP is received
   (§21.2.2 (4), §21.3.6) while the copy runs. A packet decided before the gate has completed
   within the watch, which ended before the dispatch. The SETUP's own bytes are not read again:
   sample 1 holds them. A status IN copies nothing; it sets the count to 0. The gate does not
   keep out a failed packet, which can write slot bytes and set ERR at NAK (the Failed packet row
   of the [merged-stage events](#merged-stage-phases-ownership-and-events)); one during the copy lands
   after the pre-release check, so the reply check of step 5 catches it.
4. The release: the CTR_RX-only clear with EP_TYPE CONTROL, rule 5's `open`, CTRM and read, then
   `after_release`. A latched SETUP retires the request and is served by the next poll; SETUP set
   with CTR_RX clear after a data hold re-enumerates; CTR_RX clear with DTOG_RX toggled is an OUT
   merged between the pre-release read and the clear, refused with `stall_control` outside a
   hold; CTR_RX set with SETUP clear is an OUT that completed after the clear with its own latch,
   which the service has not run for, and is left to the poll. In each of these nothing is armed,
   and the call returns 0 without reaching step 5. In the last, the poll's late move or the
   service's record ends at `handle_out0`, which refuses the request with `stall_control` outside
   a hold, for a status IN and a read's reply alike; a listened data latch goes to `handle_data0`
   instead. This differs from step 5, where an OUT latch or record seen by a status IN's arm
   still arms, and the poll then refuses the request from the record. Both are a refusal, and
   either is reached only from a host that sends an OUT where it owes an IN token, so the
   difference in what TX holds when the refusal comes changes nothing a compliant host sees.
5. The arm. For a non-empty reply the **reply check** comes first: the port compares the slot
   with the chunk it copied, unmasked, so that the masked section stays a few register accesses
   long (the gate latency counts it). Then one masked section reads EPR0, bit 0 of
   `ctr_rx_pending` and ISTR, and decides in this order:
   - A read that shows a SETUP latched since the release (CTR_RX and SETUP both set; SETUP alone
     stays set from the request's own SETUP) writes nothing and retires the request, and B is
     served. B's bytes came after the copy, which ended before the release, so they are B's own,
     and no `discard_setup` is set. A slot that differs because B wrote it is this case, not a
     failed reply check.
   - ISTR RESET takes the reset path, and nothing is armed.
   - A read that shows CTR_RX set with SETUP clear, or a move record, comes only from a host that
     sends an OUT where it owes IN tokens; the CH32 acknowledges such an OUT at NAK and writes it
     into the slot (S3). For a status IN the arm proceeds, and the poll refuses the request from
     the record, so the host can see its status complete while the device refuses the request.
     For a read's reply, zero-length or not, the arm writes nothing and leaves the latch or the
     record to the poll, which refuses the request with `stall_control` outside a hold
     (`handle_out0`: an owned read whose reply is not `answered`, below).
   - A failed reply check refuses the read: a slot that differs from the copied chunk, or ERR or
     PMAOVR different from the first reads, is a packet that wrote the slot after the
     pre-release check, during the copy or since the release, with no latch to show for it (a
     failed packet). Nothing is armed: the port refuses the request with `stall_control(.unheld)`
     inside the masked section, settle to STALL, then that row's SETUP check, which retires the
     request if a SETUP latched meanwhile.
   - Otherwise TX VALID, DTOG_TX DATA1 and EP_TYPE CONTROL (`ep0_gate` is `open`). A read's
     reply is sent at the DATA1 that its SETUP forced (§21.2.2 (4)); a status IN is DATA1 by USB
     2.0 §8.5.3. Then the post-write check, in the same masked section, which reads EPR0, the
     record and, for a non-empty reply, ISTR. A SETUP latched across the write (CTR_RX and SETUP
     both set) withdraws TX with settle and retires the request. For a non-empty reply it also
     sets `discard_setup`, as for a later chunk (rule 4): B's bytes are whole, but TX was VALID
     across B's reception, the case of the `ep_writev` withdrawal row of the
     [status-write call sites](#status-write-call-sites). A zero-length reply or status IN sets
     none: it writes no slot byte. CTR_RX set with SETUP clear, or a record, after the write of
     any reply, zero-length included, withdraws TX with settle and leaves the packet to the
     poll, as `publish_rx`'s post-write check does; after a status IN's write it is left to the
     poll as before the write. ERR or PMAOVR after a non-empty reply's write withdraws TX with
     settle and refuses the request with `stall_control(.unheld)`, both in the same masked
     section. A failed packet after the post-write check is the residual of every IN chunk armed
     outside a hold, and a host sends one there only as a failed SETUP or as an OUT it does not
     owe.
6. For a read, the status OUT is then armed by `publish_rx`, as after any read's release; a status
   OUT that completed before that arm is moved and read from the record
   ([EP0 OUT latches that no stage follows](#ep0-out-latches-that-no-stage-follows)).

`control.answered` is set by the arm alone, once its post-write check keeps TX VALID: not when
`ep_writev` is entered, and on no path that withdraws or arms nothing. `handle_out0` treats an OUT
to an owned read as its status OUT only when `answered` is set, so an OUT after a reply that no
host could take is refused, never taken for the reply's status. `ep_writev` returns the chunk's
length when, and only when, it sets `answered`, and 0 on every other path; `ep_ack` asserts 0
for a status IN and for a zero-length reply. A zero return can mean acceptance or refusal (the
packet-lifetime invariant), and core does not tell them apart: after a refused or withdrawn
first chunk it keeps the whole reply as its remainder, and no IN completion follows to send it.

| Path | Written | `ep_writev` returns | `answered` | The request |
| --- | --- | --- | --- | --- |
| `ep0_current` false | nothing | 0 | clear | retired; the hold is left to `handle_setup`'s or `handle_data0`'s release |
| Pre-release check refuses | STALL under the hold, then the release | 0 | clear | refused |
| ISTR RESET, at the pre-release check or the arm | nothing more | 0 | clear | the reset path |
| `after_release`: a SETUP latched | the release | 0 | clear | retired; B served by the next poll |
| `after_release`: DTOG_RX toggled with CTR_RX clear | the release, then `stall_control` outside a hold | 0 | clear | refused |
| `after_release`: SETUP set with CTR_RX clear after a data hold | the release, then `reenumerate` | 0 | clear | ended by the re-enumeration |
| `after_release`: CTR_RX set with SETUP clear (the service has not run for it) | the release | 0 | clear | nothing armed; left to the poll: the late move or the record, then `handle_out0` refuses with `stall_control` outside a hold, for a status IN and a read's reply alike. A listened data latch goes to `handle_data0` instead. |
| Arm: a SETUP latched since the release | the release | 0 | clear | retired; B served, no `discard_setup` |
| Arm: an OUT latch or record, a read's reply | the release | 0 | clear | refused by the poll's `handle_out0` with `stall_control` outside a hold |
| Arm: an OUT latch or record, a status IN | the release, then TX VALID | 0 | set | refused by the poll from the record |
| Arm: reply check fails | the release, then `stall_control` outside a hold | 0 | clear | refused |
| Post-write: a SETUP latched across the write | TX VALID, withdrawn with settle | 0 | clear | retired; `discard_setup` for a non-empty reply |
| Post-write: an OUT latch or record after a reply's write | TX VALID, withdrawn with settle | 0 | clear | refused by the poll's `handle_out0` |
| Post-write: ERR or PMAOVR after a non-empty reply's write | TX VALID, withdrawn with settle, then `stall_control` outside a hold | 0 | clear | refused |
| Post-write check clean | TX VALID | the chunk's length (0 for a zero-length reply or status IN) | set | answered |

When core returns after a call that released the hold (every row but the first),
`handle_setup` and `handle_data0` find the hold ended and make no release of their own, the
revoked-request exits' clear included: a second CTR_RX clear would take a latch that came after
the first. Their refusal of a request that core neither listened for nor answered
(`needs_stall`) is made only while the hold is still held: core made no `ep_writev` or `ep_ack`
call, or the call ended at `ep0_current`, where the handler's own `ep0_current` check retires
the request first. Once a call has released the hold, its path in the table has
already refused, retired or answered the request, or left it to the poll, and a STALL written
then would land on a request the host may have moved past, B included. A later reply
chunk, a terminating ZLP and every arm that `handle_in` asks for are outside a hold already and
keep their own path (rule 4).

Publishing an IN under the hold would give the following, and each is kept or answered with the
release first:

| What publishing under the hold gives | With the release first |
| --- | --- |
| The slot is copied while nothing can write it (the PMA Answer row of the [WCH control-write guard](#wch-control-write-guard)) | Kept: the copy still runs under the hold and the gate. Only the arm moves after the release. A zero-length status IN copies nothing on either side of it. |
| The IN, and the stage after it, meet a control endpoint | The release's clear writes EP_TYPE CONTROL and opens the gate (rule 5) before the arm. No write lifts the gate under a hold, so every hold stays gated until its release. |
| Containment: the IN is gated on `ep0_current` and published while the hold keeps a replacement out (the Pass row of the guard) | The arm is gated on `ep0_current` and reads EPR0 in its masked section; a SETUP that latched since the release is seen there, and one that latches across the write is withdrawn by the post-write check, as for a later reply chunk outside a hold. |
| The second edge of the [stale-arm proof](#decision): publish, recheck and withdraw prove it only while the hardware withholds the handshake | The hold withheld it only until the release, after which an IN published under it stayed VALID for whichever request came next. Outside the hold the withdrawal's window is the `ep_writev` withdrawal row of the [status-write call sites](#status-write-call-sites): under S1 the settle ends before B's first token can be decided, which H16 measures. |
| The release and the arm are separate writes: no combined write clears CTR_RX and opens a direction (H14) | Kept: the release is its own write, and the arm a later one. |
| The moved status-OUT record | Unchanged: after a write's or a no-data request's release, an OUT before or after the status IN is unlistened, moved, and refused from the record as an OUT to an owned request with no listen. After a read's release, the status OUT comes only after the host has taken the reply, with its own latch, and is moved and ends the read from the record ([the class](#ep0-out-latches-that-no-stage-follows)). |
| The residual edge, a SETUP B written into the slot before the gate (the PMA Residual-edge row of the guard) | The same outcome for a status IN: B left no latch, so the release's checks pass, the status IN is armed, and a no-data B's status stage can take it. For a read, the edge lies in the intake, before the copy, so the order of the copy, the release and the arm does not change it. |

What publishing an IN under the hold costs: once the host has taken the IN, the hold is the only
thing between the host's next transaction and the clear. After a status IN the host sends its next
SETUP at once, which merges into the held CTR_RX, whose clear then erases its only latch, the
failed open of H18's slow-foreground case ([a SETUP after the hold's IN](#a-setup-after-the-holds-in)).
After a read's reply the host sends its status OUT and then its next SETUP, and both can merge
into the held CTR_RX the same way. With the release first, the host has nothing to take before
the release, so nothing it sends after an IN can reach a hold: its status OUT and its next SETUP
meet CTR_RX clear, latch, and are moved or gated. The pre-release check and `after_release` need
no exception for a read either: with no IN published, every DTOG_RX toggle or slot change under a
hold is a packet that passed the gate, and TX holds nothing they have to read.

**Arm.** `publish_rx` arms only from a read with CTR_RX clear and with bit 0 of
`ctr_rx_pending` clear, the two read in the arm's masked section. A read with CTR_RX set and
SETUP clear writes nothing and leaves the packet, as above. A set record writes nothing as
well: it is an unlistened OUT, a control read's status OUT among them, that completed after
`after_release`'s read and that the service moved before the arm. The CH32 acknowledges an OUT
at NAK (S3), so the host's status OUT can complete before the arm opens RX. RX then stays at the
NAK the completion set, with DTOG_RX one toggle past DATA1, and the poll's `handle_out0` ends
the read from the record. Read from the register alone, the arm would see CTR_RX clear and write
RX VALID, toggling DTOG_RX back to DATA1, for a stage the host has finished: the record's
`end_read` withdraws only TX, so RX would stay VALID on an unowned EP0 until the next SETUP
forced NAK, a retransmitted status OUT would be written and latched, and a SETUP landing across
the arm would take the `discard_setup` STALL path. Its post-write check also looks
for CTR_RX set without SETUP: a packet that completed across the arm. The port withdraws RX
with settle in the same critical section as the arm and leaves the packet. The arm wrote no
DTOG_RX toggle, because the register read already matched, and the completion toggled DTOG_RX,
so the register holds the value that `handle_data0` expects. The explicit DTOG_RX write in
`Epr.arm` stays as a defensive measure.

**Re-enumeration.** `reenumerate` is the detach that a lost SETUP or an unreachable gate state
takes. It is not `stop`, the [controlled
detach](#controlled-detach-when-in-place-retirement-does-not-qualify) that `ep_retire` and
`submission_fault` take: the function stays out of forced reset, `irq_share` keeps its slot
and line 36, and only EP0 is cleared. In this section "the detach interval" is
`reenumerate`'s; `stop`'s is the detach hold. `reenumerate` is taken from `after_release`'s
SETUP check after a data hold and from `handle_out0` on a lost-SETUP record. It retires the request, removes
the pull-up for the detach interval, and then, before it enables the pull-up again, makes a
rule-5 clear of EP0 in one masked section:

- both STAT fields settled to NAK;
- CTR_RX cleared with EP_TYPE CONTROL in the same write (`0x0280`). CTR_TX is kept, and
  `handle_in` drops it, since the retirement cleared `tx_busy`;
- the record (bit 0 of `ctr_rx_pending`), `ep0_moved_lost_setup` and `ep0_expect_data`
  cleared;
- `ep0_gate` set `open` and CTRM set, then the read of rule 5.

The clear comes at the end of the interval, not at its start: a latch that the service gates or
moves while the pull-up is off would otherwise leave a gated SETUP or a record for the next
poll. By the end of the interval the host has seen the disconnect, which it detects within
microseconds of the pull-up's removal (T_DDIS, USB 2.0 §7.1.7.3), and it sends the device
nothing more, so the read of rule 5 finds no latch. After the clear, EP0 holds nothing from
before the reattach. The host resets the bus
before its first SETUP to the reattached device (USB 2.0 §9.1.2), and the reset branch
configures EP0 again. So `reenumerate` detaches exactly once, whether or not a host reset
comes between polls, and nothing latched on EP0 before its detach is dispatched after it: a
SETUP retry that latched before or during the detach interval is cleared with the rest. The data
endpoints' registers and pending bits are left as they are, and the host's reset of the
reattached bus clears them (rule 8). RM v2.5 does not say what the SIE does with a packet while
the pull-up is off. §21.2.2 (1) and §33.2.1 (USBDPU) describe only the pull-up, and §21.2.2 (3)
disables endpoint communication only at a USB reset. Whether a SETUP sent before the host sees
the disconnect latches during the detach interval is unverified, and the clear takes it either way.

During the interval the device drives SE0 itself (`usb_port_set(false)` sets D+ and D- as
push-pull outputs at 0). Whether the SIE reads its own SE0 as the start of a bus reset and sets
ISTR RESET is unverified: the RM ties ISTR RESET to "the start of the USB bus reset signal"
(RM v2.5 §21.2.2 (3), note) and does not say whether the device's own drive counts. If it
does, the next poll's reset branch runs with no host reset. That is harmless: the branch
configures EP0 as a host's reset would (`Epr.configure`, the pending bits cleared, `ep0_gate`
`open`), nothing is dispatched, and the host's own reset follows before its first SETUP. The
fake models both readings (knob `detach_sets_reset`).

**The RX count word.** EP0's RX count word in the buffer description table (COUNT0_RX with its
BLSIZE and NUM_BLOCK fields, RM v2.5 §21.3.10) is never written over a latch that is later
delivered. It has three writers. `usbd_hw_init` zeroes the whole BTABLE area in `start`, after it
has released the forced reset and before EP0 is configured, when EP0 cannot latch: the EPRs
read 0 after the forced reset (RM v2.5 §§21.2.2 (3) note, 21.3.1), so EP0 is DISABLED in both
directions and BULK-typed. The pull-up is also off then (`try_init` attaches after `start`,
and `stop` holds it off until the fresh `start`; unverified at the first `try_init`). The bus reset
(`on_bus_reset_local`) and EP0's first open (`ep_open`) write it, each followed by
`Epr.configure`, whose first write clears both CTR bits, so a latch pending at the count write
is discarded with it and never delivered with that count. No other path writes it, so from a
SETUP's latch to the intake of the last packet of its request nothing does. The block fields
stay at the 64-byte allocation, and the listen's length is enforced in software:
the intake's bound on the snapshot's count and `ep0_listen`'s limit. `ep_listen(.ep0)` never
rewrites the word: under a hold it records the listen, and `publish_rx`'s arm writes EPR0
alone. A data packet that completed before the listen is published, which the CH32 accepts
at NAK (S3), keeps the count its completion wrote, and the intake delivers it with that
length. §21.3.10 marks COUNTx_RX as read-only, but the field shares a halfword in packet
memory with the block fields, so a write of the whole word can rewrite it. On CH32V203, a
driver whose `ep_listen(.ep0)` rewrote the word after the host's SET_LINE_CODING data had
latched read that packet as zero bytes, and the host got STALL (bench observation).

**Retransmissions.** A data packet sent again after its ACK was lost carries the PID that the
port has already moved past (USB 2.0 §8.6.4). On a CONTROL-typed EP0 such a packet is ACKed and
not written, and DTOG_RX and the latch stay as they were (G5); under the gate it is NAKed until
the release and then meets the next listen, armed at the next PID. It is delivered neither
twice nor refused, and no rule needs to see it.

**ERR.** `poll` clears ISTR ERR at the end of every pass. It stops doing so while EPR0 shows an
untaken EP0 latch (CTR_RX set, `hold` none), SETUP or data, so that the next pass's first reads
see an ERR that a failed packet left over the slot. The cost is a refusal when an unrelated bus
error falls between an EP0 latch and its first reads.

**What BULK typing costs on EP0, and what moves to software.**

- *SETUP reception.* A bulk-typed EP0 ignores SETUP. The gate exists only while a CTR_RX is
  held, and a held CTR_RX discards a SETUP already, so the gate adds no time in which a SETUP
  goes unanswered.
- *SETUP forcing DTOG and STAT, and a SETUP clearing STALL.* Both are control-endpoint
  behaviours. The SETUP that latched has already forced both toggles to DATA1 and both fields to
  NAK when the gate is written, and the lift comes before any SETUP that can be received, so
  the recovery SETUP after a refusal meets a control endpoint.
- *EP_KIND.* Under the gate it would mean DBL_BUF, so the gate writes it as 0. The port never
  sets STATUS_OUT, so no hardware status-length check is lost.
- *IN.* Under a hold, no IN is published (rule 4): a read's reply and a status IN are armed
  after the release, on a control endpoint. Outside a hold, an arm that a gated SETUP latched across leaves
  TX VALID on the bulk-typed EP0 only until its post-write check withdraws it in the same
  masked section, the window of the `ep_writev` withdrawal row of the
  [status-write call sites](#status-write-call-sites).
- *Host-visible.* A data stage that the host sends during a control write's hold is NAKed until
  the release, one poll gap. A control read's IN tokens are NAKed until its reply is armed,
  which follows the release by a few register accesses in the same call, so the gate adds
  no poll gap there. The port bounds the poll gap only across a bus reset (20 ms on PMA,
  the "Poll gap across a bus reset" row of the
  [EP0 stale-arm timing budget](#ep0-stale-arm-timing-budget)); elsewhere it is the
  application's. The host retries a NAKed OUT
  with no error (USB 2.0 §8.4.5), and a request with a data stage to the device has 5 s to
  complete (§9.2.6.4). The data packet then completes with its own latch and is delivered by the
  next poll. A control read's status stage is not delayed by the gate, and neither is the SETUP
  after it: the status OUT's latch is moved, not gated, so the next SETUP finds a control
  endpoint with CTR_RX clear
  ([EP0 OUT latches that no stage follows](#ep0-out-latches-that-no-stage-follows)).
- *Software.* The interrupt service, the CTR moves and the pending sets, the union read in the
  CTR loop, the masked EPR read-modify-writes, the CNTR copy, and one watch interval per EP0
  packet in the poll.

**Gate latency.** The gate stops a data packet only if it lands before the SIE decides on that
packet's OUT token. USB 2.0 lets a host send the token two bit times after the SETUP's ACK
(§7.1.18.1), and its ENDP field ends 27 bit times later (§8.4.1): 2.4 µs. No interrupt entry is
bounded against that. With a PC xHCI host, the data stage reached the slot as early as about
20 µs after the latch (observed on CH32V203); the requirement stays the 2.4 µs bound. The
[timing budget](#merged-stage-timing-budget) states the
requirement, and H17 measures the latency. On CH32V20x the path that writes the gate runs from
zero-wait flash ([Merged-stage code placement](#merged-stage-code-placement)). A data packet that
beats the gate is refused by the backstop, never misread. The rate of refusals depends on the interrupt latency against the
host's gap, not on the poll rate: a control write is refused only when the image holds vector 36
off for longer than the host's gap, or the host sends sooner than the latency allows.

##### A SETUP after the hold's IN

The class: a SETUP that the SIE would write into EP0's slot while a hold's CTR_RX is still set,
after an IN published under that hold had completed. A design that armed such an IN would have
made EP0 CONTROL-typed for it, so the gate would not keep that SETUP out, and the SETUP bit would
not be raised, because "Hardware will only modify this bit when CTR_RX=0" (RM v2.5 §21.3.6,
SETUP). The release's clear would then erase the only latch: the clear of the spec rule "a write-zero CTR clear that may have consumed a
SETUP's only latch re-enumerates rather than guess the request"
([EP0 stale-arm spec rules](#ep0-stale-arm-spec-rules)), which `after_release`'s SETUP check,
looking for SETUP set, would not see. Every instance has one shape: once the host has taken an IN,
its next transaction (the status stage, then the next request's SETUP, USB 2.0 §8.5.3) can reach
the slot before the poll clears the hold.

The instances, and the rule that removes each:

| IN published under the hold | What the host sends next | Rule |
| --- | --- | --- |
| A control write's or a no-data request's status IN | Its next SETUP, at once | Removed: the status IN is armed after the release (**Release before an IN**) |
| A control read's reply, first chunk or zero-length | Its status OUT, then its next SETUP | Removed: the reply is copied under the hold and armed after the release (**Release before an IN**) |
| A later reply chunk, a terminating ZLP | — | Not an instance: armed outside a hold, from `handle_in` (rule 4) |

With rule 4 no IN is published under any hold, so under every hold the host is still waiting for
the device: in a control write for the status IN, in a no-data request for the status IN, in a
control read for the reply. The only SETUP it can send then is one that abandons the request,
and under the gate that SETUP gets no handshake (§21.2.2 (4); §21.3.6, EPTYPE) and is retried
after the release (G6). What a SETUP can still do to a hold is the known edge of
[a SETUP over a held EP0 latch](#a-setup-over-a-held-ep0-latch), before the gate.

**Observed.** On CH32V203, in H18's slow-foreground case, on a driver that published
SET_LINE_CODING's status IN under its data hold, the host's GET_LINE_CODING SETUP landed between
the pre-release read and the release's clear. The latch snapshot read EPR0 `0xa260` (CTR_RX set,
DTOG_RX DATA0, SETUP clear, DTOG_TX DATA1, both STAT NAK) with COUNT0_RX 7. After the clear EPR0
read `0x6260` (CTR_RX clear, DTOG_RX DATA1, SETUP clear, DTOG_TX DATA1, CTR_TX clear, both STAT
NAK) and COUNT0_RX 8. `after_release`'s DTOG_RX check read the toggle as a merged OUT and
refused, with `stall_control` outside a hold, what was by then GET_LINE_CODING, and the terminal
open failed.

**Why the read's reply is not published under the hold and traced instead.** A SETUP that the SIE
receives forces "DTOG_RX and DTOG_TX to be set to DATA1 state, and set STAT_RX and STAT_TX to '10'
(NAK)" (§21.2.2 (4)), and an IN's completion toggles DTOG_TX, sets STAT_TX to NAK and sets CTR_TX
(§21.2.2 (2)), so a reply published under the hold at DATA1 leaves a trace of a SETUP after it in
TX: DTOG_TX back at DATA1 with the reply completed, or STAT_TX changed with it not completed. A
rule that reads that trace after the clear and re-enumerates is not taken:

- It reads the trace from a sample that is not one. The reply's completion is CTR_TX in the
  register or in `ctr_tx_pending` (rule 8), and the release's clear sets CTRM (rule 5), so the
  service can run between `after_release`'s EPR0 read and its pending read. A reply that
  completes between the two, and whose CTR_TX the service moves, reads as completed with the
  DTOG_TX of before the completion, DATA1: a SETUP after the reply, where none came. The
  register read comes first, so the OR does not miss the completion (rule 8), but nothing makes
  the two reads one sample; rule 8 asks for one masked section wherever a decision pairs
  them.
- It rests on an order the manual does not give: the order in which the SIE makes a completion's
  three changes (STAT_TX to NAK, DTOG_TX toggled, CTR_TX set, §21.2.2 (2)). A read between them
  on a reply that no SETUP followed shows CTR_TX clear with STAT_TX changed, or CTR_TX set with
  DTOG_TX still DATA1; both read as a SETUP.
- It fires where no SETUP came. Observed on CH32V203 under a Windows host, on a driver that
  published a read's reply under its SETUP hold and re-enumerated on that trace: re-enumerations
  at GET_DESCRIPTOR reads of string descriptors, which the host makes after each enumeration and
  at times inside an open session, and at an open's GET_LINE_CODING, where the open failed. For
  each, EPR0 read after the decision showed the reply completed (DTOG_TX DATA0, STAT_TX NAK) with
  SETUP clear and DTOG_RX at its SETUP's DATA1 or toggled once by a completed status OUT, and the
  slot held the request's own reply over the tail of its SETUP: no SETUP after the reply. Which of
  the two readings above fired is not in that record (the first fits it; hypothesis).
- It does not save the request when it is right. The SETUP's latch is gone, so the port can only
  detach, and the host's transfer fails at that SETUP through the detach instead of a STALL.
- The reply is published at the end of the SETUP's dispatch, a few register accesses before the
  release, and the host's IN tokens are already arriving, NAKed, while the dispatch runs. So the
  reply's completion falls close to the release's reads whenever the host's next IN token comes
  soon after the arm, and every such placement pays a needless re-enumeration on one of the
  two readings above.

**Prior art.**

| Implementation | A SETUP during a control transfer's data stage | Reused here | Why this differs |
| --- | --- | --- | --- |
| [Release before an IN](#merged-stage-decision) for a status IN | — | The order: pre-release check, release, then the arm from a fresh read with its post-write SETUP check | Extended to a read's reply, whose bytes go into the slot before the release rather than after it, because the slot is shared with RX; the reply check before the arm catches a packet that wrote the slot after the copy |
| The [moved status OUT](#ep0-out-latches-that-no-stage-follows) | — | A read's status OUT, which always completes after the release, is moved and ends the read from its record | No status OUT merges into a hold, so the pre-release check and `after_release` have no status-stage case |
| The gate (rules 1 to 7) | A SETUP under a gated hold gets no handshake | Every hold stays gated until its release, a read's included | Nothing lifts the gate before the clear, so `ep0_gate` has no `lifted` state |
| The `ep_writev` withdrawal row of the [status-write call sites](#status-write-call-sites), S1, H16 | A SETUP latched across an arm outside a hold: withdrawn with settle in the same masked section | The first reply's arm is outside a hold and uses that check and that window | `discard_setup` is set only for a SETUP that latched across the write of a non-empty reply; one seen before the write was written after the copy, and is served |
| TinyUSB 0.21.0 FSDEV ([merged-stage prior art](#merged-stage-prior-art)) | CTR_RX cleared at once in the interrupt; "Safe to restore CONTROL before arming IN" in `dcd_edpt_xfer` | The order: the latch is cleared before any IN is armed | TinyUSB holds no latch, so it has no hold to end; it copies the SETUP in the interrupt |
| This tree's STM32F103 port (`port/stmicro/stm32/src/hals/STM32F103/usb_internals/usb_ll.zig`) | Clears CTR_RX and CTR_TX at the interrupt's entry, before the SETUP callback; its buffer table gives each endpoint a TX buffer and an RX buffer of its own | The clear before the IN arm | No hold and no shared slot, so a reply copy cannot meet a SETUP's bytes there |
| This tree's RP2xxx port (`port/raspberrypi/rp2xxx/src/hal/usb.zig`) | The SETUP has its own SETUP_PACKET registers and a sticky SETUP_REC flag; `ep0_superseded` vetoes an EP0 action once SETUP_REC is set, before and after the action | A fresh check of "a SETUP has come" around each arm | The hardware keeps a SETUP visible however it lands; on PMA a SETUP over a held CTR_RX leaves no flag, so the port must not hold a latch across an IN |
| This tree's Nordic port ([Nordic EP0 action racing a new SETUP](#nordic-ep0-action-racing-a-new-setup)) | A task written for A can be taken by B within roughly one microsecond before EVENTS_EP0SETUP reads set; guard, write, confirm, STALL override | The pattern guard, write, confirm: the arm's fresh read, the write, the post-write check | The PMA residual is the arm's window under S1, not a measured takeover interval; the PMA has no STALL that overrides a stale IN, so the withdrawal settles TX to NAK |

**Not taken: a separate EP0 TX buffer.** Giving EP0 a TX buffer of its own in packet memory, as the
STM32F103 port's table does, would let a reply chunk be copied outside a hold without meeting a
SETUP's bytes, and would remove `discard_setup` for later chunks. It costs another 64 bytes of
packet memory against the port's budget (`resources.pma_limit()`), and it does not remove this
class: the merge is of the latch, not of the slot, and only the order of the release and the arm
keeps the host's next transaction off a held CTR_RX.

#### EP0 OUT latches that no stage follows

The gate protects the slot for a stage that comes after the latch: a SETUP's data stage, or the
next packet of a control write. Some EP0 OUT latches have no such stage, and holding them only
blocks the host's next SETUP. On CH32V203 a SETUP sent while an ordinary OUT's CTR_RX was held
got no handshake (the hold row of the [WCH control-write guard](#wch-control-write-guard)), and a
bulk-typed endpoint ignores SETUP (RM v2.5 §21.3.6, EPTYPE). Either one is enough to block it.

The common case is a control read's status OUT. The host treats the read as complete once its
status OUT is acknowledged (USB 2.0 §8.5.3), and it sends its next SETUP without waiting for the
device's software. If that status OUT's latch is gated and held until the poll, and the
foreground is away from `poll` when the next SETUP comes, the SETUP gets no handshake. The host
controller tries it three times and then fails the transfer (USB 2.0 §§4.5.2, 10.2.6). A CDC ACM
terminal open that answers GET_LINE_CODING and then sends its next request fails this way, and
the host reports that the port could not be opened.

**Listened and unlistened latches.** An EP0 CTR_RX latch is *listened* when its SETUP bit is set,
or when `ep0_expect_data` is set. `ep0_expect_data` means that the current request has a
control-write data listen, recorded under a hold or published, whose packet the intake has not
yet taken. A listened latch is gated, as rule 1 says. Every other EP0 CTR_RX latch is
*unlistened*. A latch is classed once, by the writer that first sees it with `ep0_gate` `open`.
A gated data latch can lose its listen before the poll takes it, when a retirement or a refusal
ends its request; the poll's late release frees it (**Poll**, below).

**Move.** An unlistened latch is not gated. The first of the service, the poll's late move and
the release's own read (rule 5) to see it with `ep0_gate` `open` clears it at once, with a
constant write:

| Action | EPR0 write | Fields |
| --- | --- | --- |
| Move an unlistened EP0 OUT | `0x0280` | CTR_RX written as 0 (cleared), CTR_TX as 1 (kept), every toggle bit 0 (STAT and DTOG kept), EP_TYPE CONTROL, EP_KIND 0, EA 0 |
| Move it, and CTR_TX latched with it | `0x0200` | As above, with CTR_TX written as 0; CTR_TX goes to `ctr_tx_pending` as in rule 6 |

In the same masked section the mover reads COUNT0_RX with the read that shows the latch, and
after the write it reads EPR0 and COUNT0_RX again and records the move: it sets bit 0 of
`ctr_rx_pending`, and it also sets `ep0_moved_lost_setup` if a SETUP may have been lost to the
clear:

- the read after the write shows SETUP set with CTR_RX clear; or
- the count read with the latch is not 0; or
- the read after the write shows CTR_RX clear and a count that is not 0.

An unlistened latch from a host that follows USB 2.0 is a status OUT, which is zero-length
(§8.5.3); the data stage has ended or never began. A count that is not 0 is the mark that a
SETUP's eight bytes reached the slot under the held latch without raising SETUP, as a CH32V203
bench image recorded under a held status OUT (G6). Whether the SIE acknowledged that SETUP is
not known, so the port counts it as lost and re-enumerates once. A host that sends a non-empty
EP0 OUT to a request with no listen, which USB 2.0 does not allow, re-enumerates the device
rather than having the packet dropped or refused. `ep0_moved_lost_setup` stays set until the
poll takes the record or `reenumerate` clears it, whatever a second move reads. CTRM stays set,
`ep0_gate` stays `open`, and EP_TYPE stays CONTROL. EP0 is then in the released state: a control endpoint with CTR_RX clear and
RX at the NAK that the completion set (§21.2.2 (3)). The next SETUP is received there.

The move writes no slot, COUNT, STAT or DTOG, and it calls nothing in core. A reply chunk still
armed when the host ended the read early stays armed until the poll withdraws it. A SETUP
received before that forces both STAT fields to NAK (§21.2.2 (4)), as it does for a chunk
published outside a hold.

**Poll.** `handle_ep0` opens with one masked section that reads EPR0 once, with COUNT0_RX
where a move needs it, and acts from that read in this order:

1. *Late move.* If the read shows an unlistened latch with `ep0_gate` `open` (the service has not
   run for it, and no release read came after it), the poll moves it there, with the service's
   constant write, its count checks and its record. The late move is counted with the late
   gates (rule 3).
2. *Late release.* The read can show CTR_RX set, SETUP clear, `ep0_gate` `gated` and
   `ep0_expect_data` clear. That is a data latch gated as listened whose request a retirement or
   a refusal ended before the poll took it ([paths that end a listen](#paths-that-end-a-listen-while-its-latch-is-gated)).
   No stage takes the packet, and the held latch keeps out every SETUP. The poll releases it with
   a rule-5 clear written from this read: the move's constant, `0x0280`, or `0x0200` with a
   CTR_TX latched in the same read, which goes to `ctr_tx_pending` as in rule 6. In the same
   section it sets `ep0_gate` `open` and CTRM, and reads EPR0 once more, as rule 5 does. A SETUP
   latched since the clear is gated there, and an OUT latched since is moved, since no listen is
   left. It records the release as a move does: bit 0 of `ctr_rx_pending`, and
   `ep0_moved_lost_setup` if that read shows SETUP set with CTR_RX clear (a SETUP written over
   the held latch, case 3 below). The move's count checks do not apply: a data latch's count is
   its packet's, and a NAKed OUT under the gate can rewrite it (G1). The late release is not
   counted with the late gates: the latch was gated before the poll.
3. *Record.* It reads and clears bit 0 of `ctr_rx_pending` and `ep0_moved_lost_setup`. If it
   took a record, it runs `handle_out0` on that record and returns. A latch still in the register
   waits for the next poll.
4. *Dispatch.* Otherwise it decides from the same read: a latched SETUP goes to `handle_setup`, a
   listened data latch (CTR_RX set, SETUP clear, `ep0_expect_data` set) to `handle_data0`, and
   CTR_TX, read through rule 8, to `handle_in`.

A move or a release in steps 1 and 2 clears the latch it read and leaves a record, so step 3
always takes it and step 4 never sees it. The latches step 4 dispatches are never moved, so a
service run after the section cannot change the decision. Outside a hold, `ep0_expect_data` set
implies `ep0_owned` set and `ep0_listen` non-null. `ep_listen(.ep0)` sets the flag only with
`ep0_listen` or `ep0_listen_pending`, inside a request that `ep0_current` admits. `release` and
`after_release` move `ep0_listen_pending` to `ep0_listen` on every path that keeps the request,
and `reset_ep0_data` clears all three on every path that does not. The two that clear
`ep0_owned` without it, `end_read` and `handle_in`'s status-IN completion, end a request with
no listen left: a control read, which has none, or a request whose status IN core published
after its last data packet was taken. `handle_data0` clears
`ep0_listen` and its intake clears the flag before either can be read again. So `handle_data0`'s
unwrap of `ep0_listen` holds whenever step 4 dispatches on the flag. Every combination of the
opening read is in the [opening-read decision table](#opening-read-decision-table).
`handle_out0` writes no EPR0 clear of its own: it takes the lost-SETUP observation from the
record, and reads the register only for a SETUP latched now, which a move does not change. The
outcomes are those of today's `handle_out0`:

- a lost SETUP re-enumerates;
- a SETUP latched now retires the request with no STALL and is left for the next poll;
- a control read whose reply was published ends, and a chunk still armed is withdrawn with settle;
- any other owned request is refused with `stall_control` outside a hold;
- with EP0 unowned, the record is dropped.

The record comes first because a SETUP does not latch while the moved OUT's CTR_RX is held: the
SETUP bit changes only while CTR_RX is clear (§21.3.6), and a SETUP written over the held latch
leaves only its bytes and its count, which the move's checks read (case 3 below). A SETUP now latched therefore
came after the moved OUT. No EP0 decision of the poll rests on an unmasked
read that an unlistened latch is in the register, and no EP0 CTR_RX clear outside a hold is
written except from a read, in the same masked section, that shows the latch it clears. A
`handle_out0` that decided from an unmasked read of `handle_ep0` and then cleared CTR_RX
unconditionally would race the move: the service could move the OUT between the two and gate a
SETUP B that latched after it, and the clear would wipe B's latch, lift its gate, and
re-enumerate on SETUP set with CTR_RX clear although nothing was lost.

**`ep0_expect_data`.** `ep_listen(.ep0)` sets it, in a masked section, when it records a data
listen under a hold or publishes one (inside `publish_rx`'s masked section). The intake of
`handle_data0` clears it in its first critical section, after the late gate. `reset_ep0_data`
clears it, masked, so a SETUP, a retirement, a refusal, a bus reset and `start` all clear it.
A clear by anything but the intake can leave a gated data latch with no listen; the late
release in `handle_ep0`'s opening section frees it. Each path that clears the flag is in
[paths that end a listen](#paths-that-end-a-listen-while-its-latch-is-gated). Core listens on EP0 only from `on_setup_req` and `control_out_packet` (`core/src/core/usb.zig`).
On PMA both run under a hold, so the flag is set before the release lifts the gate for any data
packet that the request accepts. The flag cannot be read from STAT_RX instead. The listen is
published only after the release, so a data packet that completes between the release and the
arm (instance 5) would read as unlistened. On CH32 an OUT at NAK is also acknowledged (S3), so
STAT_RX does not show what was listened for.

**The class.** Each EP0 latch, and whether the gate holds it:

| Latch | Listened | Rule | Reason |
| --- | --- | --- | --- |
| A control read's status OUT that completes after the release with its own latch. This includes the zero-length status after a short reply, the status after a terminating ZLP, the status after a multi-chunk reply whose later chunks `ep_writev` published outside a hold, and the case where the last chunk's CTR_TX has not been handled yet. | No | Moved. The poll ends the read from the record. A CTR_TX still pending is taken by a later poll, and `handle_in` finds `tx_busy` clear. | The host has completed the read and can send its next SETUP at once. |
| A control read's status OUT under its hold, or taken by the release clear | — | Not reachable: no reply is published under the hold (rule 4), so the host has taken nothing it could acknowledge with a status OUT before the release | — |
| A control read's status OUT that completes between the release clear and `after_release`'s read | — | Not reachable: the reply is armed only after `after_release` (**Release before an IN**). An OUT there to a control write or a no-data request is the stray of the "OUT to an owned request with no listen" row: moved by the release's read or by the service, refused by `after_release` on DTOG_RX toggled with CTR_RX clear, and its record then finds EP0 unowned and is dropped. A lost SETUP in it re-enumerates once: from the record, or from `after_release` after a data hold, which clears the record. | — |
| A status OUT that completes between the reply's arm and `publish_rx`'s arm (the CH32 acknowledges it at NAK, S3) | No | Moved by the service. The arm reads the record in its masked section, as a latch, and arms nothing: RX stays at NAK with DTOG_RX one toggle past DATA1. The poll ends the read from the record. | As the first row |
| An OUT with no request on EP0 (Await SETUP), which the CH32 acknowledges at NAK on a control endpoint (S3, second row of the observations) | No | Moved; the poll drops it | No request can take it |
| An OUT to an owned request with no listen: a no-data request, or a control write after its last packet | No | Moved; the poll refuses the request with `stall_control` outside a hold, as `handle_out0` does today | The packet was acknowledged and no one takes it. STALL ends the request at its next stage (USB 2.0 §8.5.3.4), and a SETUP before that is received. |
| An OUT for a read that has already ended or been retired (ended at its status OUT, or retired by `retire_ep0`) | No | Moved; the poll drops it | EP0 is not owned. A read refused with STALL sets no latch (the STALL row below). |
| A retransmitted status OUT | — | No latch: it carries the PID that DTOG_RX has passed, and a control endpoint at NAK ACKs it without writing it (G5) | — |
| An OUT after a STALL | — | No latch: STAT_RX STALL answers an OUT with STALL (RM v2.5 §21.3.6, STAT_RX). Whether a part merges an OUT at STALL as it does at NAK has not been probed. If one latches, it is unlistened: moved, and dropped because `stall_control` left EP0 unowned. A SETUP at STALL is received (§21.2.2 (4)) and gated as a SETUP. | — |
| EP0 IN completions: a reply chunk, a terminating ZLP, a status IN | — | Moved to `ctr_tx_pending` as before (rule 6), never held | §21.2.2 (4) discards a SETUP only while CTR_RX is set, so a set CTR_TX does not keep out a SETUP. There is no IN-direction instance. |
| An unlistened OUT whose slot a SETUP's bytes overwrote while its latch was held, leaving COUNT0_RX 8 and SETUP clear (recorded on CH32V203 at a held status OUT and not reproduced, G6) | No | Moved; the count check sets `ep0_moved_lost_setup`, and the poll re-enumerates once from the record | Nothing else shows that SETUP, which the host may count as delivered |
| A SETUP latch; a data latch with `ep0_expect_data` set | Yes | Gated, as before | A stage follows that the gate protects |
| A data latch gated as listened whose request a retirement or a refusal ended before the poll took it ([paths that end a listen](#paths-that-end-a-listen-while-its-latch-is-gated)) | Yes when gated, none left | Released by the poll's late release; the record finds EP0 unowned and is dropped, or re-enumerates on a SETUP written over the latch | No stage takes the packet, and the held latch keeps out every SETUP until it is cleared. The request was already ended, with STALL where a refusal ended it. |

**The move against a SETUP in the same window.**

1. *A SETUP before the move's write.* The OUT's CTR_RX is still held. In H14 such a SETUP got no
   handshake (G6), and the host retried it; the retry meets a control endpoint with CTR_RX clear
   and is received. Each SETUP attempt that lands before the write costs one transaction error,
   and the [timing budget](#merged-stage-timing-budget) bounds the move's latency for that
   reason. A SETUP can also write its eight bytes into the slot under the held latch without
   raising SETUP (case 3).
2. *A SETUP after the write.* This is an ordinary SETUP latch. The service's next pass, its next
   interrupt, the late gate or the release's read gates it.
3. *The hardware writes a SETUP over the held latch.* A CH32V203 bench image recorded this at a
   held status OUT, not reproduced since: the count read 0 and then 8 and the slot had changed, with CTR_RX still
   set and SETUP still clear (G6). Under long holds of a gated latch no SETUP was written, so the
   write, if it recurs, falls in a window not yet probed, possibly the one between the latch and
   the gate, in which an unlistened latch stays until its move. The SETUP's latch merges
   into the held CTR_RX, because the SETUP bit changes only while CTR_RX is clear (§21.3.6), and
   the move's clear then takes the only trace of it but the count. The mover's count checks see
   it: a count that is not 0 in the read that shows the latch, or in the read after the clear with
   CTR_RX clear. The record then carries a lost SETUP and the poll re-enumerates once, whether or
   not the SIE acknowledged the SETUP (G6). A read after the clear that shows SETUP set with
   CTR_RX clear is recorded the same way. The checks rest on nothing rewriting COUNT0_RX after the
   clear without a new latch, which the bench observed (H18 records the count after each move). The edge left is a merge that
   wrote no count, which was not observed; it would become an
   [acknowledged SETUP that is dropped](#ep0-stale-arm-timing-budget), failing at the host's
   software timeout.
4. *Whose OUT was moved.* A SETUP does not latch while the OUT's CTR_RX is held (§21.3.6; case 3), so the record
   belongs to the request that owned EP0 before any SETUP that latched after it. The poll handles
   the record before it handles that SETUP. A second record of the same request (an OUT at
   DATA0 after the status OUT toggled DTOG_RX, which a host does not send) sets the record bit
   again and leaves `ep0_moved_lost_setup` as it was. The poll then finds one record and the same
   outcome.
5. *Interleaving with the port.* The service's read and write run in its own masked section, and
   every EPR0 read-modify-write in the port runs masked (rule 7), so a move never lands between
   the read and the write of one of them. A move can still land between two of the port's
   sections, or between an unmasked read and the decision taken from it. The table below gives
   each port-side EPR0 access its rule.

**Port EPR0 accesses against the move.** The class: a foreground read-then-write of EPR0, or a
decision from an unmasked EPR0 read, that a move can fall between. A move needs `ep0_gate`
`open` and an unlistened latch, and it changes only CTR_RX (cleared), CTR_TX (cleared, into
`ctr_tx_pending`) and the record. It never clears a SETUP latch or a listened data latch, and
it never sets CTR_RX, so a latched SETUP reads the same on either side of it.

| Access (`usbd.zig`) | Masked from read to use | What a move in between would change | Rule |
| --- | --- | --- | --- |
| `handle_ep0`'s first EPR0 read and the choice of handler | Yes, with this rule | Unmasked, an unlistened latch read there could be moved, and a SETUP gated after it, before `handle_out0` cleared CTR_RX unconditionally: B's latch wiped and its gate opened, a false re-enumeration, the record handled twice. | One masked section: move an unlistened latch found there (the late move), release a gated latch with no listen left (the late release), take the record, decide from the same read. The choices left (SETUP, listened data, CTR_TX through rule 8) read latches a move does not clear. |
| `handle_ep0`'s late release: the opening read, the clear, the read after it | Yes, in the opening section | Nothing: with `ep0_gate` `gated` the service makes no move, and the section is masked from the read to the read after the clear. | The clear is written from the read that shows the latch, with EP_TYPE CONTROL (rule 5); the gate opens and CTRM is set in the same section; the read after it gates a new SETUP, moves a new OUT, and records a lost SETUP. |
| `handle_out0`'s clear and its read after it | No clear is left | The clear was the late path's unconditional write. | `handle_out0` runs only on a record. Lost SETUP from the record; SETUP latched now from the register, which a move does not change. |
| `publish_rx`: `arm_rx_unlatched`'s read and write, the post-write read | Yes | A move after `after_release`'s read: an arm that read the register alone would see CTR_RX clear and open RX VALID at DATA1 over a finished status stage. | The arm reads bit 0 of `ctr_rx_pending` in its masked section and treats it as a latch. |
| `after_release`'s read and its decisions | No | A latched SETUP: unchanged by a move. SETUP set after a data hold: the record may hold the same lost SETUP. CTR_RX clear with DTOG_RX toggled: the move came first, and the record left behind finds EP0 unowned. CTR_RX set: a move after the read leaves a record that the next poll takes, with the same outcome. It reads no TX field (rule 4). | `reenumerate` clears the record. The other cases are unchanged; the arm after it reads the record. |
| `ep0_current` | No | Nothing: it reads only whether a SETUP is latched. | Unchanged. |
| `ep_writev(.ep0)`: `Epr.arm(0, .tx)` and its SETUP check | Yes | A record already set (the host ended the read early) leaves a chunk armed. Outside a hold, for a later reply chunk from `handle_in`, a SETUP B can latch after `ep0_current`'s unmasked read and be gated by the service before the arm. | `handle_out0` on the record withdraws the chunk with settle, and a SETUP before that forces TX to NAK (§21.2.2 (4)). No arm writes the gate (rule 4): EP0 stays BULK and B gated, the post-write check withdraws TX, sets `discard_setup` for a non-empty chunk and retires, and the next poll's `handle_setup` drops B with STALL. A first reply's or a status IN's arm comes after the release's own masked sections and reads EPR0 and the record fresh in its own: a SETUP gated since the release's read is seen there, and nothing is armed; B's bytes came after the reply's copy, so no `discard_setup` is set. |
| EP0's RX count word in the buffer description table (COUNT0_RX, BLSIZE, NUM_BLOCK) | — | A write of the word after a latch rewrites the count the completion wrote, and the intake delivers the wrong length (zero bytes, for a control write's data that latched before the listen). | Never written over a latch that is later delivered (**The RX count word**): only `usbd_hw_init`'s BTABLE zeroing in `start`, while EP0 cannot latch (DISABLED and BULK-typed after the forced reset, the pull-up off), and `on_bus_reset_local` and EP0's first `ep_open`, each before `Epr.configure` clears both CTR bits. `ep_listen(.ep0)` and `publish_rx` never write it. |
| `reenumerate`: `retire_ep0`, the detach interval, and its EP0 clear | Yes, the clear | During the interval the service can gate a SETUP or move an OUT that the host sent before it saw the disconnect, leaving a gated latch or a record. | One masked section at the end of the interval, before the pull-up returns (**Re-enumeration**): both STAT at NAK, CTR_RX cleared with EP_TYPE CONTROL, the record and `ep0_expect_data` cleared, `ep0_gate` `open`, CTRM set. `reenumerate` detaches once, and no EP0 latch from before it is dispatched; the data endpoints are left to the host's reset of the reattached bus. |
| `Epr.settle(0, …)` in `retire_ep0`, `end_read`, `handle_in`, `handle_setup` | Yes | Nothing: no caller uses its result outside its section. | Unchanged. |
| `stall_control`'s settle and SETUP check | Yes | Nothing. | Unchanged. |
| `Epr.clear_ctr_tx(0)` after `handle_ep0`'s or `handle_setup`'s CTR_TX read | Yes, the clear | CTR_TX moved into `ctr_tx_pending` between the read and the clear. | Rule 8: the read is the OR of register and pending set, and the clear clears both. |
| `Epr.clear_ctr_rx(0)` in `release` (the release before an IN included) and the revoked-request exits of `handle_setup` and `handle_data0` | Yes | Nothing: these run under a hold, when `ep0_gate` is not `open`, and the CTR_RX they clear is the hold. | Unchanged; rule 5's read after the clear moves or gates what came since. |
| `pre_release_check`; the intake's reads; `watch_unchanged`; `handle_setup`'s CTR_TX read | Under a hold | Nothing: no move while a hold is held. | Unchanged. |
| `gate_if_latched` through `reopen_gate` (rule 5) and the intake's late gate | Yes | It is a mover itself. | Gates a listened latch, moves an unlistened one, with the move's count checks; the intake meets only a listened latch. |
| `Epr.configure(0)` at a bus reset and in `start`; `stop` | Yes | Nothing: they clear both CTR bits by design. | They clear the record in the same section. |
| `poll`'s ERR keep: EPR0 read, then the ISTR ERR clear | No | A moved latch reads as no latch, and ERR is cleared. | Unchanged: a moved latch's record never reads the slot, so no first reads need its ERR; a listened latch is never moved. |

**The guarantees the gate exists for still hold.**

- *Merged data stage.* Every SETUP latch and every listened data latch is gated as before, so
  instances 1 to 8 keep their rules. An unlistened latch has no data stage after it. Core takes no
  data for the current request, so an OUT that follows is moved again or answered with STALL. The
  next data stage belongs to a SETUP that has not been received yet, and that SETUP's latch is
  gated.
- *Lift and release.* Rules 4 and 5 are unchanged. The move is a CTR_RX clear that writes EP_TYPE
  CONTROL, as rule 5's writes do, and it happens only while `ep0_gate` is `open`. The poll's late
  release is one of rule 5's clears, made only for a gated latch with no listen left, which no
  intake will take.
- *Control-write guard (deliver a capture only if no new SETUP latched between the copy and the
  dispatch, STALL otherwise).* A moved latch is never a capture. It sets no `ep0_rx_len`, so
  `ep_readv(.ep0)` returns zero for it, and core never sees it as data. Every capture is still of
  a listened latch: gated, copied under the hold, watched, and delivered or refused by the intake
  and the pre-release check.
- *Stale arms.* The poll ends or retires the moved OUT's request before it dispatches a SETUP that
  came after it. `ep0_current`, `on_ep0_status_in` and the reply-copy rule (`discard_setup`) are
  unchanged. After the move, RX stays at the NAK that the completion set, with DTOG_RX one toggle
  past the status OUT's DATA1, so a retransmission is ACKed without being written (G5). No arm
  reopens it: `publish_rx` reads the record as a latch (rule 8 and "Arm"), and the record is
  taken before any later SETUP is dispatched. A chunk left armed is covered by the SETUP's
  forced NAK, as above.
- *Lost-latch re-enumeration.* This is kept through `ep0_moved_lost_setup`.

**Rejected alternatives.**

- *Lift the gate on the latch and keep CTR_RX held.* A held ordinary OUT's CTR_RX already kept out
  a SETUP on CH32V203, so the endpoint type alone does not let the SETUP in.
- *Clear every EP0 OUT latch in the interrupt, as TinyUSB does.* That removes the hold that the
  control-write guard rests on for listened data (the last bullet of
  [merged-stage rejected alternatives](#merged-stage-rejected-alternatives)).
- *Decide from STAT_RX VALID in the service's read.* See `ep0_expect_data` above.
- *Withdraw a leftover chunk in the service.* The service writes only constants (rule 2), and the
  SETUP's forced NAK already covers the chunk. The withdrawal stays in the poll.
- *Bound the poll gap after every control read.* The SETUP can follow the status OUT within one
  transaction, and no application can promise a poll gap that short.
- *Release a gated latch in each path that ends its listen.* Those paths run in different
  places, some under a hold and some outside it, and a path added later would have to know the
  rule. The opening section sees every outstanding latch before any handler, so one release
  there covers every path, and the [decision table](#opening-read-decision-table) shows that no
  state is left without an action.
- *Drop an unlistened latch whose count is not 0 without re-enumerating.* The count is the only
  trace of a SETUP written over the held latch, and the host may have counted that SETUP as
  delivered.

**In the other ports.** This defect needs a latch that keeps out a SETUP and that only the poll
clears.

| Port | Applies | Why |
| --- | --- | --- |
| WCH USBFS (`port/wch/ch32v/src/hals/usbfs.zig:Polled`, EP0 OUT branch of the TRANSFER handler) | Not this defect. The same window is open, with a different failure. | The read's status OUT TRANSFER stays held until the poll. A held TRANSFER busy-NAKs data tokens, but a SETUP is still accepted under it (RM v2.5 §23.2.1.1; observed on CH32V307 for a held bulk TRANSFER), so the next SETUP gets its handshake. It is open whether that SETUP gets a TRANSFER of its own after the W1C of a held EP0 OUT TRANSFER ([open questions](#open-questions)). If none comes, the SETUP is an [acknowledged SETUP that is dropped](#ep0-stale-arm-timing-budget) and fails at the host's software timeout. A CDC open on USBFS would fail in the same window that way. |
| WCH USBHS (`port/wch/ch32v/src/hals/usbhs.zig:Polled`, EP0 OUT branch) | Not this defect | SETUP_ACT is a flag of its own (RM v2.5 §22.2.1.8). On CH32V307 it latched, and the EP0 buffer was written, while a bulk TRANSFER was held, and the SETUP_ACT branch dispatches it. Not observed under a held EP0 status OUT TRANSFER (unverified). |
| RP2xxx (`port/raspberrypi/rp2xxx/src/hal/usb.zig:polled_for_chip`) | No | A SETUP is written to its own eight bytes of DPRAM and flagged by SIE_STATUS.SETUP_REC, apart from the EP0 OUT buffer and its BUFF_STATUS bit: "The device controller MUST always accept a setup packet from the host" (RP2040 datasheet §§4.1.2.7.2, 4.1.2.8.1; RP2350 datasheet §§12.7.3.7.2, 12.7.3.8.1). The test "RP a stale status ZLP co-latched with the next SETUP does not fail it" covers the status OUT followed by a SETUP before the poll. |
| Nordic (`port/nordic/nrf5x/src/hal/usbd.zig:USBD.poll`) | No | The SETUP arrives through EVENTS_EP0SETUP and its own registers, and the status stage is the EP0STATUS task. No EP0 OUT event keeps out a SETUP (nRF52840 PS v1.11 §6.35.9; unverified). |

##### Opening-read decision table

`handle_ep0`'s opening section decides from one masked read of EPR0 and the software state. The
inputs are CTR_RX and SETUP in EPR0, `ep0_gate`, the record (bit 0 of `ctr_rx_pending`, with
`ep0_moved_lost_setup`), `ep0_expect_data`, and CTR_TX read through rule 8. The poll runs with
no hold: `handle_ep0` is called only from `poll`, which is never run inside a handler
(`poll(true, …)` is unsupported). Every handler ends its hold before it returns, by the release
(rule 5), or on a reset path that the next poll's reset branch completes before `handle_ctr`
runs, or by `stop`, after which `poll` returns before `handle_ctr` until `start` has run.
`ep0_owned` and `ep0_listen` are not read here. `ep0_expect_data` set implies both (the
invariant under **Poll**), and `ep0_owned` changes only the outcome inside `handle_out0`.

| CTR_RX | SETUP | `ep0_gate` | `ep0_expect_data` | Action in the opening section, then |
| --- | --- | --- | --- | --- |
| clear | any | `open` | any | No latch. A SETUP bit with CTR_RX clear is the state a released SETUP or a moved latch leaves (§21.3.6); the writer that made the clear checked it. With a record: `handle_out0` on it. Without one: CTR_TX to `handle_in`, or nothing. |
| clear | any | `gated` | any | No write of the port's leaves it: every write that clears EP0's CTR_RX sets `ep0_gate` `open` in the same section (rule 5), a move needs `open`, and `stop` sets `open`. A bus reset can: whether a USB reset clears the endpoint registers is ambiguous in RM v2.2 §21.3.2 (the reset branch's `Epr.configure` does not rely on either reading), so a reset that lands after the poll's ISTR read, once the service has gated a latch, can show CTR_RX clear with the gate `gated`; the intake's and the release's `.reset` paths also leave the gate as it was for the reset branch. Action: none. The section takes no record, dispatches nothing, writes no EPR0 and leaves `ep0_gate` as it is; the next poll's reset branch runs `Epr.configure`, clears the record and sets `ep0_gate` `open` before `handle_ctr`. |
| set | set | `open` | any | A SETUP the service has not run for. With a record: `handle_out0` on it, and the SETUP waits for the next poll. Without one: `handle_setup`, whose late gate writes the gate (rule 3). |
| set | set | `gated` | any | A gated SETUP. With a record: `handle_out0` on it, and the SETUP waits. Without one: `handle_setup`. This includes a SETUP B gated across an arm outside a hold, which writes no gate (rule 4): `handle_setup` finds `discard_setup` set when a non-empty chunk was armed across B and drops B with STALL under its hold, then the release lifts the gate; otherwise B is served. |
| set | clear | `open` | set | A listened data latch the service has not run for. With a record: not reachable, from software state alone, whatever the hardware does. A move needs `ep0_expect_data` clear, so no record is made while the flag is set, and the flag is set only under a hold, which starts only from an opening section that found no record and during which nothing is moved. Without one: `handle_data0`, whose late gate writes the gate. |
| set | clear | `open` | clear | An unlistened latch the service has not run for: the late move, with its count checks and its record, then `handle_out0` on the record. |
| set | clear | `gated` | set | A gated, listened data latch. With a record: not reachable, as for the `open` row. Without one: `handle_data0`. |
| set | clear | `gated` | clear | A gated data latch whose listen a retirement or a refusal ended: the late release and its record, then `handle_out0` on the record, which finds EP0 unowned and drops it, or re-enumerates on a lost SETUP. |

A CTR_TX in EPR0 with CTR_RX set waits for the next poll, as before, unless a move's or a
release's write takes it to `ctr_tx_pending` (`0x0200`). A record taken in this section always
returns after `handle_out0`, whatever the register holds. A latch left in the register keeps
its own row at the next poll's read. The section clears the latch it moves or releases, so the
latch is not seen twice.

##### Paths that end a listen while its latch is gated

The class: a write of `ep0_expect_data`, `ep0_listen` or `ep0_owned` by anything but the intake
that takes the latch, made while a data latch that the service gated as listened is waiting for
the poll. Each path, and its rule:

| Path (`usbd.zig`) | What it clears | Can a gated, untaken data latch be waiting | Rule |
| --- | --- | --- | --- |
| `poll`'s PMAOVR branch: `stall_control(.unheld)` when EP0 is owned | `ep0_owned`, and `ep0_expect_data` and `ep0_listen` through `reset_ep0_data` | Yes: the service gated the packet after the last poll, and the branch runs before `handle_ctr` in the same poll | The late release in the same poll's `handle_ep0`. The request already ended with STALL, and the host's next stage gets it. |
| `after_release`'s refusal on CTR_RX clear with DTOG_RX toggled (`stall_control(.unheld)`) | As above | Yes: the host's next data packet can complete after `after_release`'s read and be gated as listened before the refusal clears the flag | The late release at the next poll |
| `reenumerate`, from `after_release` after a data hold or from a record in `handle_out0` | As above, through `retire_ep0`, and `ep0_expect_data` again in its clear | Yes, from `after_release`, as for the refusal, and any latch that the service gates or moves during the detach interval | `reenumerate`'s own clear at the end of the detach interval (**Re-enumeration**): CTR_RX cleared with EP_TYPE CONTROL, both STAT at NAK, the record cleared, `ep0_gate` `open`, in one masked section. No late release is left for the next poll, and the reset branch's `Epr.configure` runs once the host resets the reattached bus. |
| `after_release`'s `retire_ep0` on a latched SETUP, the release before an IN included, and that release's arm on a SETUP latched since it; `publish_rx`'s and `ep_writev(.ep0)`'s retirements on a SETUP latched across their writes; `handle_out0`'s retirement on a SETUP latched now | As above | No: the CTR_RX in the register is that SETUP's, and EP0 has one CTR_RX | The SETUP is gated and served by `handle_setup` |
| `handle_out0`'s `stall_control(.unheld)` and `end_read` on a record | `ep0_owned`; the flags through `reset_ep0_data` for the refusal | No: the record's latch was moved with `ep0_expect_data` clear, and the flag is set again only under a hold, which a record pending excludes | — |
| `handle_in`'s status-IN completion | `ep0_owned` | No: core listens for no data after it has published the status IN | — |
| `stall_control(.held)` and `retire_ep0` inside `handle_setup`, `handle_data0` and `release`, under a hold | As above | No other latch: the gated latch is the hold's own, and EP0 has one CTR_RX | `release` clears it (rule 5) in the same call, or the reset branch does after a reset |
| The intake of `handle_data0` | `ep0_expect_data`, after `handle_data0` cleared `ep0_listen` | It takes that latch | The latch becomes the hold |
| `reset_ep0_data` in `handle_setup` | The flags | No: it runs for a SETUP latch | — |
| Bus reset: `on_bus_reset_local` and the reset branch's `Epr.configure` | The flags and `ep0_owned` | Yes, and the same reset branch clears it | `Epr.configure`'s clear, which opens the gate (rule 5), runs before `handle_ctr` in the same poll |
| `start` | As for a bus reset | Not after `stop`'s forced reset | `Epr.configure` |
| `stop`, the controlled detach that `ep_retire` and `submission_fault` take | `ep0_owned`; `ep0_gate` set `open`, pending sets cleared | The forced reset disables EP0 (RM v2.5 §§21.2.2, 21.3.1, as `stop` cites them) | `poll` returns before `handle_ctr` while detached, and `start` rebuilds EP0 |
| The revoked-request exits of `handle_setup` and `handle_data0` | The hold | The hold's own latch | `Epr.clear_ctr_rx(0)` after a reset revocation, or `stop`'s forced reset when the callback's `ep_retire` ran `stop` |
| `ep_close_all` | Data-endpoint state only | — | Writes no EP0 field |
| Core's `cancel_control_transfer`, `revoke_configuration` and `on_bus_reset` (`core/src/core/usb.zig`) | Core's own control state | — | Write no port field. Core reaches the port's EP0 state only through `ep_listen`, `ep_writev`, `ep_ack` and `ep0_current`, which run under the rules above. |
| `poll`'s ERR keep | Nothing | — | Clears no listen; the latch keeps ERR until it is taken or released |

#### A SETUP over a held EP0 latch

Known edge: a SETUP may be written over the slot of a purpose-held (listened) EP0 latch, a SETUP
latch or a data latch with `ep0_expect_data` set, and no check sees it before the request is
served. A write that lands before sample 1 changes nothing the port reads: the intake copies the
SETUP's bytes as the held packet (the Residual edge row of the
[WCH control-write guard](#wch-control-write-guard)). The watch and the pre-release check, which
compare the slot with sample 1 for a packet still arriving (G4), refuse one that lands between
sample 1 and the pre-release check. A control read's hold is still gated after that check
(rule 4), so a write there needs the gate to fail as well. For a non-empty reply, one that lands
after the copy has passed its bytes, before the arm, leaves the slot different from the copied
chunk, and the reply check refuses the read with STALL ([release before an IN](#merged-stage-decision),
step 5). The release has cleared the SETUP's merged latch, so that SETUP is lost: the host, which
saw it acknowledged, meets the STALL at its next stage and reports a request error, and no
request is served from the wrong bytes. Two cases stay in this known edge: a SETUP whose bytes
land before the copy has written them is overwritten by the copy, and a zero-length reply copies
nothing and has no reply check. In both no check sees the SETUP, the release clears its merged
latch, and the read's reply is armed as though it had not come.

What was tested, on CH32V203 (G6):

- With holds of a few hundred milliseconds of a gated (BULK-typed) latch, a held SETUP latch, a
  held control-write data latch and a held status OUT never had the slot or the count
  overwritten. With rare exceptions the host's transfer failed, and the host retried it or gave
  up; the rare one whose transfer completed was served once the hold ended. Which SETUPs were
  acknowledged is inferred from those outcomes, since the host reports no handshakes.
- Runs with holds of a few milliseconds were inconclusive: no request landed inside the hold.
- One bench trace recorded a stray status OUT overwritten under a hold. That is an unlistened
  latch, which the move releases at once and whose count it checks
  ([the move against a SETUP](#ep0-out-latches-that-no-stage-follows), case 3).

Abandon-and-retry does bring SETUPs over listened latches. A host gives up a control transfer and
its software retries it with a new SETUP, and the host controller tries each SETUP three times
(USB 2.0 §§8.5.3, 10.2.6). Under a listened hold the host's next data or status token is NAKed
until the poll, so whenever a poll gap outlasts the host's software timeout, the host abandons the
request and sends a new SETUP over the still-held latch. The edge rests on G6's result that, under
BULK typing held for a few hundred milliseconds, no such SETUP was written. One window, short
while the gate service runs, in which EP0 is CONTROL-typed with CTR_RX held was not probed:

- *From the latch to the gate*, which lasts microseconds while the gate service runs, and one
  poll gap when only the late gate runs (an application that owns the vector without calling
  `dispatch`, [gate installation](#merged-stage-gate-installation)); the late-gate-only case is
  not probed, and its late-gate counter shows the configuration. With the service running, the
  host's sequence keeps a new SETUP out. After a SETUP's ACK, the only SETUP the host repeats at once is a retry with
  identical bytes. After a data packet's ACK, the host's next token is the next data OUT or the
  status IN, never a SETUP within microseconds. If a write did land here over a data latch, the
  intake would copy the SETUP's bytes as the request's data.

No window follows the gate write: a control read's hold stays gated from the gate write to its
release, its reply copy included, because the reply is armed only after the release
([a SETUP after the hold's IN](#a-setup-after-the-holds-in)).

A host or bench sequence that does write a SETUP over a listened latch reopens this edge. H18's
trace marks a held latch whose slot changed under the hold.

#### Merged-stage gate installation

*Why an interrupt.* A gate written by the poll lands at the poll's first read of the latch. The
host's data stage reached the slot as early as about 20 µs after the latch (observed on
CH32V203, above), and the
application's poll gap is milliseconds where the port bounds it at all (20 ms on PMA across a bus
reset, the "Poll gap across a bus reset" row of the
[EP0 stale-arm timing budget](#ep0-stale-arm-timing-budget)). A poll-only gate would therefore
lose to the host's data stage whenever the poll comes later than the host's gap, and the backstop
would refuse that control write: under a slow poll nearly every control write with a data stage
would fail. Bounding the poll latency instead would make the application poll at least every
few microseconds, less than one watch interval, which no application with other work can
promise. The poll's gate stays as the late gate (rule 3). A control write served under a slow
poll needs the interrupt.

*Owning vector 36 beside CAN1.* USB_LP shares PFIC vector 36 with CAN1_RX0, and USB_HP shares
vector 35 with CAN1_TX (RM v2.5 §9.3). USB_LP is raised by every USBD event, USB_HP only by
isochronous and double-buffered bulk completions (§21.2.1). USBD and CAN can run at the same time
(§21.1: the two share the packet SRAM, which is allocated between them). The rules:

| Concern | Rule |
| --- | --- |
| Who installs the handler | On parts with USBD (V20x and V30x), `hal.default_interrupts` installs `irq_share.handler`, an interrupt handler that runs `irq_share.dispatch`, on vectors 35 and 36 in an image that uses USBD or CAN1, and only there. An image uses USBD when its root declares `pub const ch32v_usbd` with the value `true`, as CAN firmware declares `ch32v_can` ([ch32v-peripherals.md](ch32v-peripherals.md)). As CAN checks its declaration in a `comptime` block in `Instance.init` (`can.zig`), USBD checks this one in a `comptime` block in `try_init`, which `init` calls: outside a test build, starting USBD in an image without it is a compile error, so no image runs USBD without the dispatcher. The type functions `usbd.Polled` and `usbd.PolledConfigured` carry no check, because the port's host tests instantiate them under a test runner root that cannot declare it; the check also exempts `builtin.is_test`, because those tests call `init` against the register model (`usbd.zig:pma_test_device`). The examples that reach USBD declare it in their firmware root: `usb_cdc.zig` declares `ch32v_usbd` as whether `hal.usb` is `usbd.zig` (the board's `usb_driver` is `.usbd`), so its USBD images (`lana_tny_usb_cdc`, `qtpy_ch32v203_usb_cdc`) get the dispatcher and its USBFS and USBHS images on V20x and V30x boards declare it false and get neither the dispatcher nor the vector 36 rule; `selftest_console.zig` declares it true for the QT Py CH32V203 self-tests; the roots that import one of the two as a library re-export its declaration (`selftest_adc.zig` and `selftest_timer.zig` from `usb_cdc.zig`, `selftest_flash.zig`, `selftest_wdg.zig`, `selftest_rtc.zig` and `uf2_selftest.zig` from `selftest_console.zig`); `selftest_can.zig` declares it true beside `ch32v_can`. `net/usb_console.zig` uses USBHS on the YD CH32V307VCT6 and declares nothing. An image with neither keeps today's rule: no HAL default on 35 and 36, and an application handler there needs no `overwrite_hal_interrupts`. An image with CAN1 and no USBD has the dispatcher as default today and keeps it, and an application handler on 35 or 36 still needs `overwrite_hal_interrupts`. What changes for it is CAN1's side of the rows below: `irq_share.attach` enables lines 35 and 36 for CAN1's slot, CAN1 masks its source on those vectors instead of the PFIC lines, it no longer clears their pending bits, and `dispatch` finds the USBD slot empty. |
| Who enables PFIC line 36 | `irq_share` alone. It holds a service slot for USBD and one for CAN1. `irq_share.attach` sets a slot's service pointer and enables lines 35 and 36 that the slot uses (USBD: 36; CAN1: 35 and 36), and `irq_share.detach` clears it and disables a line only when no attached slot uses it. USBD attaches in `start` and calls `irq_share.detach` only in `stop` (from `ep_retire` or `submission_fault`); `reenumerate` keeps its slot and line 36. In a USB-only image USBD is therefore what enables line 36. |
| Dispatch order | `dispatch` calls the USBD service first, then CAN1's unless CAN1's slot is masked, then the application hook below. The USBD service is cheap and is the one with a deadline. |
| CAN1 masking | CAN1's `mask_vectors` and `unmask_vectors` keep PFIC masking for its own vectors 37 and 38. For 35 and 36 they mask CAN1 at its source instead: `mask_vectors` saves CAN1's INTENR, writes it 0 and sets CAN1's slot masked, and `unmask_vectors` restores INTENR and clears the flag. Each transition runs whole inside the global critical section (`ServiceCriticalSection`, which `dispatch` and `receive` already take), so `dispatch` never sees the register, the saved copy and the flag disagree: a vector-36 request raised during a transition is taken after it. INTENR is then the mask itself, so every CAN1 write to it goes through one accessor, under the same critical section, that writes the saved copy, and also the register only while the slot is unmasked; a read-modify-write reads the saved copy. The writes made inside a masked interval are init's whole-register write and the reconcile's `FMPIEx` clear when the ring is full (`drain_fifo`, reached from `recover`, `sleep`, `wake` and `deinit` through `service_events` and `tx_ready`). They take effect at `unmask_vectors` and are not lost to the restore, and a detach or fault that ends masked leaves the register 0 whatever the saved copy holds. A CAN1 event that was already pending in the PFIC when CAN1 masked reaches `dispatch`, which skips the masked CAN1 service; the CAN1 source is off, so nothing re-raises the line. Init, `recover`, `sleep`, `wake` and `deinit` use these, so a CAN1 that ends detached or faulted leaves INTENR 0 and its slot empty, and line 36 stays enabled for USBD. |
| CAN1 pending clears | CAN1 no longer clears the PFIC pending bits of 35 and 36 in init or detach: that could drop a pending USBD request. It clears its own status flags (STATR, the FIFO and mailbox flags), which removes a stale CAN1 request at its source; a remaining pending bit runs `dispatch` once with nothing for CAN1 to do. It keeps clearing 37 and 38. |
| CAN1's critical sections | CAN1's service runs `service_events` in a global critical section, and its foreground calls enter one too. While one runs, vector 36 waits, so the longest of them adds to the gate latency. Each is bounded by the controller's fixed resources (three transmit mailboxes and two receive FIFOs of three, RM v2.5 §24.1) and has no bus wait. H17 measures the gate latency in an image with CAN1 traffic. |
| An application's handler on vector 36 | Today a USB-only image may define its own USB_LP handler to schedule foreground polling (`usbd.zig:configure_poll_interrupts`). That pattern moves to a HAL option, `usbd_interrupt_hook`, a function that `dispatch` calls after the services. Defining a USB_LP_CAN1_RX0 handler in an image that declares `ch32v_usbd` true is a compile error, with `overwrite_hal_interrupts` set or not, unless the image also sets the HAL option `usbd_vector_from_application`, which states that its handler calls `irq_share.dispatch()`; `dispatch` is an ordinary function, so the application's handler can call it. A handler that does not call it breaks that contract. It leaves only the late gate, which the late-gate counter shows (`late_gate_count()` in `usbd.zig`; `hal.usb.late_gate_count()` on the QT Py CH32V203, whose `usb_driver` is `.usbd`). If the PFIC request follows ISTR CTR (rule 9 leaves this open), a handler that returns without touching USBD or line 36 is also entered again at once while CTR and CTRM stay set, and the image hangs. H17's held-off run relaxes the contract for its bench image alone, with a handler that cannot re-enter that way. |

The cost of owning the vector: the dispatcher in every image that uses USBD, the `ch32v_usbd`
declaration, the source masking in CAN1, and a compile error for USBD applications that put their
own handler on vector 36 without the option.
[ch32v-peripherals.md](ch32v-peripherals.md) carries the CAN side of these rules.

#### Merged-stage rejected alternatives

- *Gate from the poll only, with a bound on poll latency.* See
  [gate installation](#merged-stage-gate-installation): the bound would be a few microseconds.
- *Keep EP0 typed BULK while idle,* so that no interrupt is needed. A bulk endpoint ignores
  SETUP (§21.3.6, EPTYPE), and EP0 would answer no request.
- *Keep the gate until the RX arm,* as TinyUSB does. The gate would outlive the hold, and a
  SETUP that comes then would be ignored. A request whose listen core does not make leaves EP0
  deaf to SETUP until it does. Lifting the gate with the clear costs only an ordinary latched
  completion (instance 5), which the poll already serves.
- *Arm a control read's reply under its hold.* Under the gate, an IN from a bulk-typed EP0 is
  answered (G3), but the gated hold then NAKs the read's status OUT until the release, and the
  NAKed OUT rewrites COUNT0_RX. With the gate lifted for that arm, as TinyUSB lifts it before
  every IN arm, the host's status OUT and its next SETUP can merge into the held CTR_RX once it
  has taken the reply ([a SETUP after the hold's IN](#a-setup-after-the-holds-in)). So the reply
  is copied under the gated hold and armed after the release (**Release before an IN**).
- *Copy the SETUP in the interrupt instead,* as TinyUSB's `handle_ctr_setup` does. That shortens
  instance 1's window to the interrupt latency, which the gate does as well. It leaves the slot
  open after the copy, so instances 3 to 8 still need detection and refusal, and it moves the
  SETUP's bytes and the transfer state into the interrupt. The gate closes every window after it
  lands with one constant write.
- *Clear CTRM at every interrupt and set it again in the poll.* A data endpoint's completion
  would then turn the gate off until the next poll, and a SETUP that follows it would merge.
- *Mask vector 36 in the PFIC for USBD.* It is shared with CAN1 (RM v2.5 §9.3); CTRM masks
  USBD alone.
- *Leave CAN1's PFIC masking of 35 and 36 as it is.* A CAN1 that faults or is deinitialised
  leaves line 36 disabled, and USBD loses the gate for good.
- *Retire without STALL* when the backstop fires. The host has finished the stage, so it sends
  nothing again. Its request waits for its software timeout (the
  [acknowledged SETUP that is dropped](#ep0-stale-arm-timing-budget) row), where STALL ends it
  at once.
- *Deliver a packet that merged after a clean copy,* instead of refusing it. Under the gate a
  merge means that G1 or the gate latency failed, and a delivery path for that case would add
  states that only a failed gate reaches. The backstop refuses, so a failure is caught and never
  misread. No IN is armed under a hold, so no expected packet can merge into one.
- *Re-enumerate,* as for a swallowed SETUP latch. The request is known and current, and a STALL
  ends it. `reenumerate`'s 20 ms detach also ends the CDC session the host has open.
- *A separate RX buffer for SETUP.* Control endpoints are single-buffered: double buffering is
  for bulk and isochronous endpoints only (RM v2.5 §21.2.3), and on a control endpoint EP_KIND
  is STATUS_OUT (§21.3.6). A SETUP and its data stage share ADDR0_RX and COUNT0_RX. A second
  64-byte EP0 buffer would also not fit: the two-CDC plus interrupt-IN layout uses 464 of the
  512 bytes of packet memory (384 bytes with CAN, RM §21.2.2; the test "USBD fits two CDC functions and an interrupt IN in
  the packet memory").
- *A canary in the slot beyond the SETUP's CRC bytes.* It shows only a merge longer than eight
  bytes; a seven-byte data stage leaves it.
- *Release the hold right after the copy, so that the data gets its own latch* (TinyUSB clears
  CTR_RX at once). That removes the hold that keeps out a replacement SETUP during the dispatch
  and the reply publication, on which the [WCH control-write guard](#wch-control-write-guard)
  rests.

#### Merged-stage phases, ownership and events

| Phase | Hardware doing | Entered by | Left by (event or call) | Owner of the transition |
| --- | --- | --- | --- | --- |
| Latched, ungated | An EP0 CTR_RX is set, EP_TYPE CONTROL, `ep0_gate` `open`. A SETUP is discarded. A matching OUT is merged (S3). | SETUP reception, or an EP0 OUT completion | The gate write for a listened latch, or the move for an unlistened one (to Released) | SIE |
| Gated, untaken | EP_TYPE BULK, CTRM clear, `gated`. An OUT is NAKed (G1), a SETUP gets no handshake. | The service's gate write, or the late gate | The first reads; for a data latch whose listen a retirement or a refusal ended, the poll's late release (to Released); `reenumerate`'s clear, for a latch gated before or during its detach (to Released) | Service, or port for the late gate and the late release |
| Copy and watch | As above | First reads that pass | A refusal, or the interval's end | Port |
| Dispatched under the hold | As above. No IN is armed (rule 4); a read's reply is copied into the slot. | The delivery | `ep_writev(.ep0)` or `ep_ack(.ep0)` for a status IN or a read's reply, which runs the pre-release check and the release before its arm (**Release before an IN**), or core's return | Port and core |
| Pre-release check | Gated, as the hold was | Core's return, or `ep_writev(.ep0)` under the hold | The release, or a STALL | Port |
| Released | CTR_RX clear, EP_TYPE CONTROL, CTRM set, `open`. A SETUP is received at RX NAK, by §21.2.2 (3)–(4) and H14 against the NAK sentence of §21.3.6 (EPTYPE), as rule 5 says. An OUT at NAK completes with its own latch (S3), which the service or the release's own read gates if it is listened, or moves if not. A move record (bit 0 of `ctr_rx_pending`) can be pending. | The CTR_RX clear, the move of an unlistened latch, the poll's late release, or `reenumerate`'s clear at the end of the detach interval | `after_release`, then the arm of the IN asked for under the hold and `publish_rx`; a new latch; the poll takes a move record | Port; service, release read or the poll's late move for the move |

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| EPR0 EP_TYPE (new use) | Service (constant writes); port (late gate, CONTROL in every CTR_RX clear, `reenumerate`'s clear included, `Epr.configure`) | SIE, port | Taken from `ep0_gate` in every write, never from a read. Port writes from a read run masked. |
| `ep0_gate` (new) | Service (`open` to `gated`); port (late gate, release, `reenumerate`'s clear, reset, `start`) | Service, port | The port changes it only in a critical section, in the same section as the EPR0 write it describes. No TX arm writes it (rule 4). |
| `ep0_latch` (new) | Service or late gate, before the gate write | First reads | Written once per latch, before the gate; read only after the gate |
| CNTR CTRM, and the CNTR copy | Service (clears CTRM with the gate); port (late gate, release, `configure_poll_interrupts`) | Interrupt controller | The port's CNTR writes run masked, through the copy |
| EP0 CTR_RX | SIE sets; port clears (the hold, the poll's late release of a gated latch whose listen has ended, and `reenumerate`'s clear at the end of the detach interval); service, release read or the poll's late move clears an unlistened one (the move) | Service, port | The service never clears a listened latch. A move is one constant write from a read in the same masked section, only with `ep0_gate` `open`. The late release is a rule-5 clear from the read in `handle_ep0`'s opening section that shows the latch gated with no listen. |
| `ep0_expect_data` (new) | Port: `ep_listen(.ep0)` sets it; the intake of `handle_data0` and `reset_ep0_data` clear it | Service, release read, the poll's late move, `handle_ep0`'s opening section | Written only masked. Outside a hold, set implies `ep0_owned` and `ep0_listen` non-null. |
| `ep0_moved_lost_setup`, bit 0 of `ctr_rx_pending` (new) | Service, release read, the poll's late move (the move) or the poll's late release; the lost flag from SETUP set with CTR_RX clear, and for a move from a COUNT0_RX that is not 0; `handle_ep0` clears them when it takes the record; a bus reset, `start` and `stop` clear them with the other pending bits; `reenumerate` clears them in its EP0 clear. `ep_close_all` does not: it closes only data endpoints. | `handle_ep0`, which hands the record to `handle_out0`; `publish_rx`'s arm | Written by the mover in its masked section; read and cleared by the poll in one masked section; read by the arm in its masked section. `ep0_moved_lost_setup` is set only by a move and cleared only with the record. |
| CTR of a data endpoint, EP0 CTR_TX | SIE sets; service clears and records it; port clears | Port | The register is read before the pending set (rule 8). A decision that pairs the latch with another field of the same EPR makes both reads in one masked section. |
| `ctr_rx_pending`, `ctr_tx_pending` (new) | Service sets (atomic OR); port clears (atomic AND), and at a reset, `start` and `stop` (every endpoint) and in `ep_close_all` (the data endpoints it closes) | Port | Atomic read-modify-write |
| EP0 slot | SIE (SETUP, a packet decided before the gate, a failed packet, an OUT at NAK outside a hold, S3), port (reply chunk) | Port | The gate, the intake, the pre-release check; a read's first reply chunk is copied under the gated hold, after the pre-release check and before the release, and the reply check compares the slot with it before the arm (**Release before an IN**); later chunks follow the reply-chunk rule of the USBD paragraph |
| COUNT0_RX | SIE (completion, merge, a NAKed OUT under the gate, a SETUP written over a held latch) | Service and late gate (into `ep0_latch`); every mover, for the lost-SETUP checks | Read for a gated latch only before the gate write; read by a mover only from a latch that was never gated |
| Sample 1 | `handle_setup`, `handle_data0` | Core, through the delivery | Delivered only when the watch passes |
| `ep0_rx_pid` | `handle_setup` (DATA1), `handle_data0` (flipped) | Arms, the first reads, `after_release` | Changed only by the port, never read back from DTOG_RX |
| `ep0_listen_pending` | `ep_listen(.ep0)` under the hold | `release` | Published after the release |
| ISTR ERR | SIE sets it, `poll` clears it | The first reads, the watch, the pre-release check, the reply check and the post-write check of a read's first reply | Not cleared while an untaken EP0 latch shows |
| `irq_share` slots and their masked flags (new) | USBD `start` and `stop`; CAN1 init, mask, unmask and detach | `dispatch` | Written with the slot's own source masked |

| Event | Latched, ungated | Gated, untaken | Copy and watch | Dispatched | Pre-release | Released | Cleared |
| --- | --- | --- | --- | --- | --- | --- | --- |
| EP0 CTR_RX latch, listened (a SETUP, or data with `ep0_expect_data` set) | The service gates it and clears CTRM | — (CTR_RX is held) | — | — | — | A new latch: the service or the release's read gates it | The release |
| EP0 CTR_RX latch, unlistened (a read's status OUT, an OUT with no listen) | The service moves it (or the poll's late move, if the service has not run): CTR_RX cleared, EP_TYPE CONTROL and CTRM kept, the record set. EP0 is Released. | — (CTR_RX is held) | — | — | — | A new latch: the service or the release's read moves it. A SETUP after it is received. | The move; the record by `handle_ep0` |
| Matching data OUT to EP0 | Merged: refused at the first reads or by the watch | NAKed, the host retries (G1); refused at the first reads if G1 fails | NAKed; refused by the watch if G1 fails | NAKed; refused by the pre-release check if G1 fails | NAKed; refused by the pre-release check, or by `after_release` if the clear took it, if G1 fails | Completes with its own latch; gated | With that latch's hold |
| Data OUT with the other PID (retransmission) | ACKed unwritten (G5) | NAKed | NAKed | NAKed | NAKed | ACKed unwritten at NAK (G5); at the next listen, the RM saves only a matching PID (§21.2.2 (3)) | — |
| Failed packet (slot bytes, ERR) | Refused at the first reads (ERR kept) | As ungated, for a packet decided before the gate | Refused (ERR) | Refused at the pre-release check; during a read's reply copy, after that check, refused at the reply check | STALL | Before a read's first reply is armed, refused at the reply check, or by its post-write check across the arm; after that, today's path | `poll`'s ERR clear, after the latch is taken |
| Data endpoint latch, EP0 CTR_TX | Moved to the pending set by the service | Stays in the register (CTRM clear); the poll reads it there, or the service moves it when another vector runs `dispatch` | As gated | As gated | As gated | Moved by the service | The handler, in the register or the pending set |
| SETUP | Discarded by the SIE (§21.2.2 (4)) | Discarded, and ignored by the bulk type | As gated | As gated | As gated | Received; gated. Between the release and the arm of the IN asked for under the hold, the arm reads it and arms nothing, and it is served (the slot it wrote is not taken for a failed reply check); across the arm's write, the post-write check withdraws TX ([release before an IN](#merged-stage-decision)) | `reenumerate`'s clear, for one written over the latch |
| Bus reset | The first reads see RESET: the reset path | As ungated | Refused, then the reset path | Today's reset path | Today's reset path | Today's reset path | The reset branch, which also clears the pending sets, writes EP0 CONTROL and sets `ep0_gate` `open` |
| PMAOVR | Refused | Refused at the first reads if they see it. If the poll's PMAOVR branch sees it first, it refuses an owned request with `stall_control` outside a hold: a gated SETUP stays for `handle_setup`, and a gated data latch, its listen gone, is freed by the late release in the same poll. | Refused | STALL | STALL | Today's PMAOVR branch | The PMAOVR branch |
| IN completion of a read's first reply chunk, armed after the release | — | — | — | — | — | CTR_TX set; moved by the service; today's `handle_in` | `handle_in` |
| CAN1 interrupt on vector 36 | `dispatch` runs the USBD service: it gates the latch | The service runs: no EP0 write but moves | As gated | As gated | As gated | As released | — |

#### Merged-stage entry points

| Call | Latched, ungated | Gated, untaken | Copy and watch | Dispatched under the hold | Pre-release check | Released |
| --- | --- | --- | --- | --- | --- | --- |
| Gate service (`dispatch` on vector 36, or 35, from a USBD or CAN1 request) | run: gate a listened latch and clear CTRM, or move an unlistened one; move other latches | run (through CAN1's request, or a pending bit): writes no gate and moves no EP0 CTR_RX; moves other latches with the `gated` constants | as gated | as gated | as gated | run: moves latches; gates a new listened EP0 latch, or moves a new unlistened one |
| `handle_setup`, `handle_data0` | run: the late gate, then the first reads | run (first reads) | run (it is this phase) | defer until the release (the next latch is taken by a later poll) | defer until the release | run on the next latch |
| `handle_out0` on a move record (from `handle_ep0`, before the register's latch) | run on the record; a SETUP latched since it stays latched for the next poll | run on the record, before the intake: the moved OUT's request ends, is retired or is refused, and the gated SETUP waits for the next poll | not reachable: the record is taken before the intake, and no move is made while a hold is held (`ep0_gate` is not `open`) | not reachable, as for copy and watch | not reachable | run |
| `handle_ep0`'s late move of an unlistened latch still in the register (the service has not run) | run: moved in `handle_ep0`'s opening masked section, then `handle_out0` on the record it leaves | not reachable: an unlistened latch is never gated | not reachable | not reachable | not reachable | run on the next latch |
| `handle_ep0`'s late release of a gated data latch whose listen has ended (a retirement or a refusal outside a hold, after the gate) | not reachable: the latch is not gated | run: a rule-5 clear in the opening masked section, `ep0_gate` `open` and CTRM set, the read after it, then `handle_out0` on the record it leaves | not reachable: the intake took the listen | not reachable | not reachable | run on the next latch |
| `ep_listen(.ep0)` | run for the previous request, under today's rules: a latch seen across the arm retires it | not reachable: core is not called | not reachable: core is not called | run: recorded, not written | not reachable: the listen is already recorded | run (arm, under the rule above) |
| `ep_writev(.ep0)`, `ep_ack(.ep0)` | run for the previous request, under today's rules | run outside a hold only, for a later reply chunk from `handle_in` with a SETUP B gated since `ep0_current`'s read: no gate write (rule 4); the post-write check withdraws TX, sets `discard_setup` for a non-empty chunk and retires, and `handle_setup` drops B with STALL | not reachable: core is not called | run: a read's reply is copied under the hold; for it and for a status IN the pre-release check and the release run first, and the IN is armed in the Released phase, a non-empty reply after the reply check (**Release before an IN**) | not reachable | run (today's rules, EP_TYPE CONTROL) |
| `reenumerate` (from `after_release` after a data hold, `handle_out0` on a lost-SETUP record) | run: the clear at the end of the detach interval takes a latch that came since | run from `handle_out0`, with a SETUP gated after the record: the clear takes its latch and opens the gate | not reachable: called only outside a hold | not reachable | not reachable: `after_release` runs after the release | run: the clear at the end of the detach interval, so `reenumerate` detaches once |
| `stall_control` | run for the previous request, outside a hold: its SETUP check leaves the latch to the intake | run (a refusal at the first reads) | run (the refusal) | run | run | run (outside a hold) |
| `publish_rx` | defer | defer | defer | defer | defer | run; a record in bit 0 of `ctr_rx_pending` is read as a latch, and nothing is armed |
| `poll`'s ERR clear | defer until taken | defer until taken | defer | run | run | run |
| CAN1 `mask_vectors`, `unmask_vectors`, init, detach | run: CAN1 source only; line 36 and the USBD service untouched | run, as ungated | run | run | run | run |

#### Merged-stage timing budget

| Quantity | Value | Source (document, section) | Used in |
| --- | --- | --- | --- |
| Gate latency: from an EP0 CTR_RX latch to the gate write | Requirement: under the shortest gap from a SETUP's ACK to its data stage's OUT token on the hosts served, at the slowest HCLK the port runs USB at. USB 2.0 bounds that gap only by packet spacing: 2 bit times of inter-packet delay and 27 bit times to the token's ENDP field, 2.4 µs. With a PC xHCI host the data stage reached the slot as early as about 20 µs after the latch (observed on CH32V203); the requirement stays the 2.4 µs bound. The latency is the interrupt entry, the longest global critical section or higher-priority handler running at the latch (the HAL's own, CAN1's, and the application's), and the service's EPR0 read and write, run from R0WAIT ([Merged-stage code placement](#merged-stage-code-placement)). Unmeasured: H17 measures it. | USB 2.0 §§7.1.18.1, 8.4.1; observed on CH32V203 | Whether the gate or the backstop meets a data stage |
| Critical sections that delay the gate | The HAL's: settle and the masked EPR read-modify-writes (the arm of a status IN or a read's first reply among them, with its ISTR reads; the reply check's slot compare runs before that section, unmasked), a few EPR accesses each; the late gate and the release's gate check, one EPR0 read and a few writes. CAN1's service and foreground critical sections, bounded by three mailboxes and two FIFOs of three (RM v2.5 §24.1), with no bus wait. An image that holds interrupts off longer than the requirement above gets refusals, not misreads. | Status-write timing budget; RM v2.5 §24.1 | Gate latency |
| Move latency: from an unlistened EP0 OUT latch to its clear | Requirement: under the span of the host controller's attempts at the SETUP that follows, counted from the latch. The host can send that SETUP as soon as its status OUT is acknowledged, and it retires the transfer at the third transaction error. The path is the gate latency's: interrupt entry, the longest global critical section or higher-priority handler, and the service's EPR0 read and write, plus the read after the clear. With the service held off (late path only) it is one poll gap, the defect this rule removes. No latency makes a SETUP in this window impossible: a SETUP written over the held latch is caught by the move's count checks and re-enumerates. Unmeasured: H17 measures the gate latency on the same path, and H18 the outcome. | USB 2.0 §§4.5.2, 8.5.3, 10.2.6 | Whether the SETUP after a control read is answered |
| Service time | One EPR0 read and at most one EPR0 write (with a COUNT0_RX read for a gate or a move, and for a move the EPR0 and COUNT0_RX reads after its write), one read and at most one write per other endpoint with a latch, one CNTR write, and a bounded number of passes. Unmeasured: H17 measures it. | — | Interrupt latency of CAN1 and other handlers |
| Longest NAK wait under the gate | One poll gap, the application's. A request with a data stage to the device has 5 s (USB 2.0 §9.2.6.4), and a NAKed OUT is retried with no error (§8.4.5); an application whose poll gap reaches that limit fails the request at the host, with or without the gate. H17 sweeps the gap to 20 ms, the PMA bound across a bus reset. A control read's hold stays gated through its reply copy, and its IN tokens are NAKed until the arm, which follows the release in the same call, so the gate adds no poll gap to a read. | The "Poll gap across a bus reset" row of the [EP0 stale-arm timing budget](#ep0-stale-arm-timing-budget); USB 2.0 §§8.4.5, 9.2.6.4 | The cost of the gate to the host |
| From the release to the arm of a read's reply | No bound needed for correctness: the host's IN tokens are NAKed until the arm and retried with no error (USB 2.0 §8.4.5). The path is the pre-release check, the CTR_RX clear with rule 5's read, `after_release`'s read, the reply check's compare of at most 64 slot bytes, and the arm's masked reads and write, all in the call that copied the reply, so it adds a few register accesses and one slot compare to the reply's first data packet, against the 500 ms a device has for it (§9.2.6.4). | USB 2.0 §§8.4.5, 9.2.6.4 | Release before an IN |
| Longest EP0 OUT, from its OUT token's ENDP field to its ACK (`pma_ep0_watch_us`) | The token's CRC5 and EOP (8 bit times); the gap before the DATA packet, which the device abandons past 18 bit times; the DATA packet's SYNC and PID, 64 data bytes and CRC16 with worst-case bit stuffing, and EOP (about 635 bit times); the device's turnaround (at most 7.5 bit times) and the ACK (19 bit times): under 700 bit times, 58 µs at 12 Mb/s. The watch waits 64 µs from the end of sample 1, on HAL time as the USBHS settle interval does (`hal.time.tick_deadline_after`, which rounds up), with `hal.time.is_running()` as its precondition. Provisional until H17 confirms that no completion comes later than this after the token. | USB 2.0 §§7.1.9, 7.1.18.1, 7.1.19.1, 8.3, 8.4 | The watch |
| Gap between watch iterations | No bound needed for correctness: a change that a watch iteration sees persists until the next one, and every change refuses. Interrupts are unmasked between iterations. | — | — |
| Cost to `poll` | One watch interval per EP0 packet, SETUP or data. | — | The application's poll loop |

#### Merged-stage spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| RM v2.5 §21.3.6 (EPTYPE); USB 2.0 §§8.4.5, 8.5.3 | A data OUT that arrives while an EP0 CTR_RX is held and gated is NAKed until the port releases the hold, and is then received once with its own latch. | "USBD gate holds a control write's data stage until the release", "USBD gate serves a multi-packet control write across slow polls", "USBD gate service moves data-endpoint latches and gates the next SETUP", "USBD poll writes the gate when the service did not", "USBD release gates a latch that came while CTRM was clear" |
| RM v2.5 §§21.2.2 (4), 21.3.6 (EPTYPE) | EP0 is typed BULK only while one of its CTR_RX latches is held, and no IN is armed under a hold, so it is a control endpoint whenever a SETUP can be received or an IN is answered. Only a CTR_RX clear lifts the gate; a status IN and a read's reply are armed after the release; an arm outside a hold leaves a SETUP gated across it gated, and that SETUP is dropped through `discard_setup` when a non-empty chunk was armed across it. No EPR0 write takes EP_TYPE from a read. | "USBD lifts the gate in every write that clears EP0 CTR_RX", "USBD keeps a read's hold gated through its reply copy and arms the reply after the release", "USBD releases a control write's hold before its status IN", "USBD drops a SETUP that a later reply chunk may have overwritten", "USBD service writes EPR0 only as constants", "USBD port EPR writes from a read run masked" |
| RM v2.5 §§9.3, 21.1, 21.2.1, 24.1 | The USBD service shares vector 36 with CAN1; CAN1 masks only its own source on vectors 35 and 36, never the PFIC line or its pending bit; CNTR enables only the transfer interrupt; no latch is lost by its move to software. | "USBD enables only the transfer interrupt and attaches its service to vector 36", "CAN1 masking leaves the USBD service running", "CAN1 detach keeps a pending USBD request", "USBD poll reads a latch from the register and the pending set" |
| USB 2.0 §§5.5.5, 8.5.3, 9.3; RM v2.5 §21.2.2 (3)–(4) | A request is dispatched only with its own eight SETUP bytes, and a data packet is delivered only with its own bytes and the length its completion wrote. A data packet, a mix of packets or a failed packet is never delivered as another. | "USBD refuses a SETUP whose slot a data OUT overwrote before the gate", "USBD refuses an EP0 packet when a packet in flight completes during the watch", "USBD refuses an EP0 packet when a failed packet wrote the slot", "USBD refuses a read whose reply copy changed before its arm or that sees ERR after it", "USBD refuses an EP0 packet when HAL time is not running", "USBD EP0 watch waits on HAL time", "USBD delivers the latch snapshot's length when a NAKed OUT rewrites COUNT0_RX" |
| USB 2.0 §§8.5.3, 8.6.4 | A control write's data stage reaches core once, with its own bytes; a retransmission is not delivered again and does not refuse the request. | "USBD gate holds a control write's data stage until the release", "USBD leaves a packet completed after the release for the next poll", "USBD publish_rx withdraws an arm that a packet completes across", "USBD ignores a retransmission of the last data packet after the release" |
| USB 2.0 §8.5.3.4 | A request whose SETUP or data a merge may have overwritten is ended with STALL, not left to the host's timeout, and the next SETUP is received. | "USBD refuses a request when a data OUT merges through a failed gate", "USBD refuses a control write whose data the release clear consumed", "USBD STALLs a no-data request when an OUT merges under its hold", "USBD refuses a data packet whose DTOG_RX shows a second merged packet", "USBD refuses a data packet when a packet merges after its copy" |
| USB 2.0 §8.5.3 | A control read ends at its status OUT, which completes after the release with its own latch: the reply is armed only after the release, so no status OUT reaches the hold. | "USBD keeps a read's hold gated through its reply copy and arms the reply after the release", "USBD control read ends at a status OUT after the release" |
| RM v2.5 §§21.2.2 (3), 21.3.2 | A failed packet's ERR is not lost before the EP0 packet it may have overwritten is taken. | "USBD poll keeps ERR latched while an EP0 latch is untaken" |
| USB 2.0 §§8.4.6.4, 8.5.3; RM v2.5 §§21.2.2 (4), 21.3.6 (EPTYPE) | No EP0 CTR_RX latch that is neither a SETUP nor a listened data packet is held beyond the service, so the next SETUP finds a control endpoint with CTR_RX clear. The moved OUT's request is ended, retired or refused before a SETUP that came after it is dispatched. | "USBD answers the host's next SETUP that comes before the poll after a control read's status OUT", "USBD service moves a control read's status OUT and leaves EP0 a control endpoint", "USBD service moves an EP0 OUT that comes with no listen", "USBD service moves the status OUT of a read that has ended", "USBD service gates an EP0 OUT while a data listen is recorded", "USBD release moves an unlistened latch that came while CTRM was clear", "USBD poll takes a move record before the SETUP gated after it", "USBD retries a SETUP sent while a status OUT is held, then serves it", "USBD receives a SETUP after a STALL with no EP0 OUT latch held", "USBD publish_rx arms nothing over a status OUT moved after the release check", "USBD poll moves an unlistened latch in its own masked section and keeps a SETUP gated after it" |
| RM v2.5 §21.3.6 (SETUP) | A SETUP whose latch a CTR_RX clear consumed, seen as SETUP set with CTR_RX clear after the clear, re-enumerates once, whether the service, the release read, the poll's late move or its late release made the clear, and whether the record, `after_release` or both see it. Once means one `reenumerate` with or without a host reset after it: `reenumerate`'s clear takes the latch and the record. | "USBD re-enumerates when a status OUT clear swallows a SETUP", "USBD re-enumerates once when a move and the release check both see a lost SETUP", "USBD re-enumerates once with no host reset after the reattach" |
| RM v2.5 §21.2.2 (2), (4), §21.3.6 (SETUP); USB 2.0 §8.5.3 | No IN is armed under a hold. A control write's or a no-data request's status IN, and a control read's reply (copied under the hold), are armed only after the hold's release and the after-release checks, so the host's next transaction after any IN (a status OUT, the next SETUP) meets CTR_RX clear, latches, and is moved or served. A SETUP latched between the release and the arm is served and the request retired with no STALL; nothing re-enumerates on a completed IN. | "USBD releases a control write's hold before its status IN", "USBD serves a SETUP that latches between the release and the status IN", "USBD keeps a read's hold gated through its reply copy and arms the reply after the release", "USBD serves or drops a SETUP, and refuses an OUT, that comes between a read's release and its reply", "USBD arms nothing when an OUT latches before after_release's read, and the poll refuses the request", "USBD does not re-enumerate when a read's reply completes after its arm" |
| USB 2.0 §8.5.3; RM v2.5 §21.3.6 (SETUP); G6 | An unlistened EP0 latch whose COUNT0_RX is not 0, in the read that shows it or after the move's clear with CTR_RX clear, is a SETUP written over the held latch: the move records a lost SETUP and the poll re-enumerates once. A retry of that SETUP latched before or during `reenumerate`'s detach is not dispatched after it. | "USBD re-enumerates once when a SETUP overwrites a held status OUT", "USBD does not dispatch a SETUP retry latched across a re-enumeration" |
| RM v2.2 §21.3.2 (USB reset, both readings) | A bus reset that clears EPR0 between the poll's ISTR read and `handle_ep0`'s opening read is left to the next poll's reset branch, with no action, no panic and no dispatch. | "USBD leaves a latch a bus reset cleared under the gate to the reset branch" |
| RM v2.5 §§21.2.2 (3), 21.3.10; USB 2.0 §8.5.3 | EP0's RX count word (COUNT0_RX, BLSIZE, NUM_BLOCK) is never written over a latch that is later delivered: nothing writes it from a SETUP's latch to the intake of the last packet of its request, and its writers (`start`'s BTABLE zeroing, the bus reset, EP0's first open) run before EP0 can latch or before `Epr.configure` discards the latch. A control write's data packet that completed before its listen was published is delivered with the length its completion wrote. | "USBD keeps a control write's data packet that completed before the listen" |
| USB 2.0 §§7.1.7.3, 9.1.2; RM v2.5 §21.2.2 (1), (3) | `reenumerate` makes a rule-5 clear of EP0 in one masked section at the end of the detach interval: CTR_RX cleared with EP_TYPE CONTROL, both STAT at NAK, the record and `ep0_expect_data` cleared, `ep0_gate` `open`. It detaches exactly once, and nothing latched on EP0 before its detach is dispatched after it, whether or not the device's own SE0 sets ISTR RESET; the data endpoints are left to the host's reset of the reattached bus, which the next SETUP served follows. | "USBD re-enumerates once with no host reset after the reattach", "USBD does not dispatch a SETUP retry latched across a re-enumeration" |
| RM v2.5 §§21.2.2 (4), 21.3.6 (EPTYPE); USB 2.0 §8.5.3.4 | No EP0 latch is left held with no handler to take it. A gated data latch whose listen a retirement or a refusal ended before the poll took it is released by the poll's opening section, and the next SETUP is received and served. | "USBD releases a gated control-write data latch that a PMA overrun refused in the same poll", "USBD releases a gated data latch whose request after_release refused" |

#### Merged-stage host tests

The PMA fake (`test_usb` in `usbd.zig`) changes:

- EP_TYPE and the PID take effect. `out_done` carries a DATA PID. A PID equal to DTOG_RX at
  STAT_RX VALID is accepted. At STAT_RX NAK on a CONTROL-typed EP0, a matching PID is accepted
  while the knob `nak_acks_out` is set, the default (S3), and a PID that differs from DTOG_RX is
  ACKed and changes nothing (G5). On a BULK-typed EP0 at NAK, every OUT is NAKed and recorded as
  a NAK, unless the knob `bulk_gate_fails` is set (G1 false); while the knob
  `bulk_nak_writes_count` is set, the default, a NAKed OUT writes COUNT0_RX with a value the test
  chooses. An accepted OUT writes the payload and two CRC filler bytes into the slot, writes
  COUNT0_RX and toggles DTOG_RX. With CTR_RX clear it sets CTR_RX, clears SETUP and leaves
  STAT_RX at NAK. With CTR_RX held it merges: CTR_RX, SETUP and STAT are unchanged. A SETUP to a
  BULK-typed EP0 is ignored (§21.3.6).
- An interrupt line: CTRM and ISTR CTR. After each SIE event, while the line is high and the
  critical-section depth is zero, the fake runs `irq_share.dispatch`. The knob `irq_held` defers
  it until a test releases it, which models a late service and lets a test put an OUT between
  the latch and the gate. The knob `irq_edge` raises the request once per new latch instead of
  while the line is high, for the second reading of rule 9.
- A CAN1 stand-in on the dispatcher: a service slot, an INTENR, a source that raises vector 36,
  and calls that run the CAN1 `mask_vectors`, `unmask_vectors` and detach logic against the
  fake PFIC enable and pending bits.
- A knob for S5, `merges_per_hold`, bounds how many OUTs merge under one held CTR_RX. A further
  OUT is NAKed. The default is unbounded.
- A new event `out_partial: struct { bytes: []const u8, err: bool }` writes bytes into the slot
  with no completion. With `err` it sets ISTR ERR, as a failed packet does.
- An access hook delivers an event at the Nth read of EPR0, of COUNT0_RX or of a slot byte, or at
  the Nth EPR0 write. A test uses it to place a write, a completion or the service between two of
  the HAL's accesses.
- A knob `setup_over_held_out` makes a SETUP delivered while a non-SETUP EP0 CTR_RX is held
  write its eight bytes into the slot and COUNT0_RX 8, leaving CTR_RX, SETUP, DTOG and STAT as
  they were; the form a CH32V203 bench image recorded (G6). Whether the host model sees an ACK
  for it is a second knob, because the bench did not record the handshake, and the tests run
  both. A SETUP form of the knob also does what §21.2.2 (4) gives a received SETUP: DTOG_RX and
  DTOG_TX to DATA1 and both STAT to NAK, with CTR_RX left set and SETUP clear (§21.3.6), the form
  H18's slow-foreground case recorded ([a SETUP after the hold's IN](#a-setup-after-the-holds-in)).
- A fake HAL timer that advances only when read, and that can be stopped
  (`hal.time.is_running()` false), as for the USBHS settle tests.
- A hook in the detach interval of `reenumerate` delivers an event while the pull-up is off,
  so that a test puts a packet and a service run inside that interval. The fake sends no bus
  reset after a reattach unless a test delivers one. The knob `detach_sets_reset` sets ISTR
  RESET when the device drives SE0 for `reenumerate`'s detach, the reading of
  **Re-enumeration** in which the SIE takes its own SE0 for a bus reset. The re-enumeration
  tests run with it clear and set, and with it set both without and with the fake's reading
  that a reset clears the endpoint registers, extended to DADDR, so that `reenumerate`'s
  clear also meets an EPR0 and a DADDR that the SIE's own reset has already cleared.
- A recorder of writes to EP0's RX count word. Today `Pma.write16` only counts accesses. The
  recorder logs each write at EP0's RX count offset with the value written, so that a test
  asserts that no write falls between two events it names.

The backstop tests run with `irq_held` or `bulk_gate_fails`, so that a packet reaches the slot.

| Test | Setup, hook and assertion | Fails today because |
| --- | --- | --- |
| "USBD gate holds a control write's data stage until the release" | A SET_LINE_CODING SETUP; the service runs. The host's seven data bytes are offered repeatedly across a fake poll gap of 20 ms and NAKed each time, with COUNT0_RX rewritten by each NAK. DTOG_RX and the slot are unchanged when the poll copies the SETUP. The request is dispatched with its own bytes, and the release writes EP_TYPE CONTROL, sets `ep0_gate` `open` and CTRM. The next offer completes with its own latch, the service gates it, and the next poll delivers the seven bytes once and publishes status IN. | There is no gate service: the first offer merges, and `handle_setup` dispatches the data bytes as a request. |
| "USBD gate serves a multi-packet control write across slow polls" | A 72-byte write. Each packet is offered across a 20 ms poll gap. Each data latch is gated, the next packet is NAKed until that latch is released, and the 72 bytes reach core once, in order, each packet with the length its completion wrote. | The first packet merges into the SETUP's hold. |
| "USBD delivers the latch snapshot's length when a NAKed OUT rewrites COUNT0_RX" | The 72-byte write's first packet is gated; the second packet is offered and NAKed before the poll, and the NAK writes COUNT0_RX 8. The first packet is delivered with 64 bytes. A second case does the same for a SETUP: the SETUP is taken, not refused on its count. | There is no snapshot: the HAL reads COUNT0_RX at the copy. |
| "USBD keeps a read's hold gated through its reply copy and arms the reply after the release" | A GET_DESCRIPTOR, and a device-to-host request with an empty reply through `ep_ack`. Under the SETUP hold `ep_writev` copies the reply into the slot and its length into COUNT0_TX with EP0 gated and STAT_TX at NAK. The EPR0 writes then come in this order: the CTR_RX-only clear with EP_TYPE CONTROL (`ep0_gate` from `gated` to `open`, CTRM set), then, in a later masked section, the TX arm from a fresh read at DTOG_TX DATA1, then `publish_rx`'s status OUT arm. No EPR0 write under the hold sets STAT_TX VALID or writes EP_TYPE CONTROL. `in_done` takes the reply, and the status OUT, completing before or after `publish_rx`'s arm, ends the read, with no STALL and no `reenumerate`. | The reply is published under the hold, which lifts the gate, and the status OUT can merge into the hold. |
| "USBD serves or drops a SETUP, and refuses an OUT, that comes between a read's release and its reply" | As above; the access hook delivers SETUP B after the release's rule-5 read and before the arm's masked section, and in a second case between the arm's read and its write. In the first the arm writes nothing and sets no `discard_setup`; in the second the post-write check withdraws TX with settle and, for the non-empty reply, sets `discard_setup`. In both the request is retired, nothing re-enumerates, and the next poll serves B once in the first case and drops it with STALL in the second; the empty reply's second case sets no `discard_setup`, and B is served. A third case delivers an OUT with SETUP clear after `after_release`'s read and before the arm: the arm writes nothing, and the poll refuses the request from the latch or the record. A fourth case delivers that OUT between the arm's write and its post-write read: TX is withdrawn with settle; for both replies `ep_writev` returns 0 and `control.answered` stays clear, and the poll's `handle_out0` refuses the request with `stall_control` outside a hold instead of ending the read at the OUT. | The reply is VALID before the release, and B merges into the held CTR_RX. |
| "USBD arms nothing when an OUT latches before after_release's read, and the poll refuses the request" | A SET_CONFIGURATION's status IN through `ep_ack`, a GET_DESCRIPTOR with a non-empty reply, and a device-to-host request with an empty reply through `ep_ack`. The access hook holds the service off (`irq_share.testing.held`) and delivers a zero-length OUT just after the release's rule-5 read, so that `after_release` sees CTR_RX set with SETUP clear. After `ep_writev`: it returned 0, no TX VALID was written, the request is owned with `control.answered` clear, CTR_RX is set with no record, and TX and RX are at NAK. After the next poll: EP0 is unowned with no record, TX and RX are at STALL, and nothing re-enumerates or sends an IN. | A release that went on to the arm here would arm a status IN over a refused request. |
| "USBD control read ends at a status OUT after the release" | The status OUT arrives after the release with its own latch. The service moves it (CTR_RX clear, EP_TYPE CONTROL, `ep0_gate` `open`, CTRM set, bit 0 of `ctr_rx_pending` set), and `handle_out0` ends the read from the record with no STALL. | The service gates the status OUT, and the latch stays held until the poll. |
| "USBD does not re-enumerate when a read's reply completes after its arm" | A GET_DESCRIPTOR. The access hook completes the reply at each EP0 access from the arm's write to `publish_rx`'s arm, with its CTR_TX left in the register while the service is held off (`irq_share.testing.held`) and, in a second case, moved by the service, which the fake's line runs at the first point the HAL is unmasked: at once after an unmasked access, and at the end of the masked section after one inside it, as on hardware; then the status OUT completes. In every placement no `reenumerate` runs, `after_release` has read no TX field, and the read ends at the status OUT. | `after_release` reads the reply's completion from a register read and a pending read that the service can split, and re-enumerates on a completed reply read at DATA1. |
| "USBD refuses a read whose reply copy changed before its arm or that sees ERR after it" | A GET_DESCRIPTOR whose reply is non-empty. Cases: `out_partial` with `err` during `ep_writev`'s copy, after the pre-release check (the access hook at a slot write); `out_partial` without `err` after the release and before the arm, changing slot bytes; `out_partial` with `err` writing bytes equal to the copied chunk after the release; and a SETUP B written over the held SETUP latch after the copy, just before the release clear (`accept_setup_over = .anything`, the hook before the release clear), whose latch the release clear takes, and the same after the previous read's reply completed with its CTR_TX moved to the pending set. A last case sets `err` from the access hook between the arm's write and its post-write read. In every case before the arm no TX VALID is written; in every case no TX VALID remains, both directions end at STALL, `ep_writev` returns 0, `control.answered` stays clear, and neither `reenumerate` nor `stop` runs; a SETUP delivered next is dispatched once. | `ep_writev` sets `answered` before the arm and publishes the reply under the hold, and nothing compares the slot with the copy; the fourth case re-enumerates instead. |
| "USBD releases a control write's hold before its status IN" | Under a SET_CONFIGURATION's SETUP hold and under a SET_LINE_CODING's data hold, `ep_ack` runs. The EPR0 writes come in this order: the CTR_RX-only clear with EP_TYPE CONTROL (`ep0_gate` goes from `gated` to `open`, and CTRM is set), then, in a later masked section, the TX arm at DTOG_TX DATA1 with count 0. No EPR0 write under the hold sets STAT_TX VALID, and the handler makes no second CTR_RX clear when core returns. A SETUP delivered after the status IN completes latches with SETUP set and is dispatched once by the next poll, with no `reenumerate` and no STALL. | The status IN is published under the hold, lifting the gate, and the release follows core's return. |
| "USBD serves a SETUP that latches between the release and the status IN" | As above; the access hook delivers SETUP B after the release's rule-5 read and before the arm's masked section, and in a second case between the arm's read and its write. In the first the arm writes nothing; in the second the post-write check withdraws TX with settle and sets no `discard_setup`. In both the request is retired with no STALL, and B is dispatched once by the next poll. | The status IN is VALID before the release, and B merges into the held CTR_RX. |
| "USBD ignores a retransmission of the last data packet after the release" | A control write's last packet is delivered, and the release before its status IN lifts the gate; the host sends the same packet again with its old PID, before the status IN is armed and after. It is ACKed unwritten, nothing is delivered again, the request is not refused, and status IN completes. A second case sends it while the hold is gated: it is NAKed, and after the release it is not delivered at the next listen's PID. | The fake ignores the PID. |
| "USBD gate service moves data-endpoint latches and gates the next SETUP" | A bulk OUT completes on EP1, then a SET_LINE_CODING SETUP and its data arrive before any poll. EP1's CTR_RX is cleared and pending, the SETUP's latch is gated, and the data is NAKed. The next poll delivers EP1's packet once, then serves the request as in the first test. | There is no gate service: EP0's data merges. |
| "USBD service writes EPR0 only as constants" | For each `ep0_gate` value and each latch combination on entry (CTR_RX alone, CTR_TX alone, both), with the CTR_RX latch listened (SETUP; data with `ep0_expect_data`) and unlistened, the service's EPR0 writes are the constants of rule 2. With both latched, one write gates and moves CTR_TX, and EP_TYPE reads BULK afterwards; for an unlistened latch, one write (`0x0200`) moves both, and EP_TYPE reads CONTROL. | There is no service, and then no move. |
| "USBD poll reads a latch from the register and the pending set" | The access hook runs the service between the poll's EPR read and its pending read, and again after both. Each latch is handled once, and its pending bit is clear afterwards. A bus reset with a pending bit set clears it. | There is no pending set. |
| "USBD lifts the gate in every write that clears EP0 CTR_RX" | The release after a served request, the release after a refusal, `retire_ep0` and `Epr.configure` at a reset, each reached with EP0 gated. Each leaves EP_TYPE CONTROL, `ep0_gate` `open` and CTRM set, and a SETUP delivered next is received. | There is no gate: EP_TYPE is never BULK. The test passes today apart from its gated precondition, which cannot be set up yet. |
| "USBD release gates a latch that came while CTRM was clear" | With `irq_edge` set, a data OUT completes between the release write and the setting of CTRM. The release's own read gates it, and the next packet is NAKed. | There is no gate. |
| "USBD port EPR writes from a read run masked" | Every EPR write that follows a read in the HAL, on EP0 and on a data endpoint, runs at a critical-section depth above zero from the read to the write, and every EP0 write's EP_TYPE matches `ep0_gate`. A second case runs the service from the access hook between the read and the write of `Epr.arm`, and a third at `handle_ep0`'s opening read: the hook cannot fire, because the fake holds it while masked. | `Epr.arm` and `Epr.clear_ctr_rx` read and write EPR0 with interrupts enabled, and take EP_TYPE from the read. |
| "USBD poll writes the gate when the service did not" | `irq_held` set. A SETUP latches; the data is offered after the first reads. The first reads' critical section writes the gate and clears CTRM, and the data is NAKed. | There is no late gate: the data merges. |
| "USBD enables only the transfer interrupt and attaches its service to vector 36" | In a USB-only image and in one that enables CAN1, CNTR has CTRM set and RESETM clear after `start`, PFIC line 36 is enabled by `irq_share`, and `dispatch` calls the USBD service, CAN1's where present, then the hook. `stop` disables line 36 in the USB-only image and leaves it to CAN1 in the other; `reenumerate` leaves it enabled in both. | RESETM is set in a USB-only image, CTRM is clear in a CAN1 image, and the dispatcher has no USBD service. |
| "CAN1 masking leaves the USBD service running" | With USBD started, CAN1 runs init, `recover`, `sleep`, `wake` and `deinit`, and a faulted init. During each masked interval and after each, a USB latch still runs the USBD service; line 36 stays enabled; CAN1's INTENR is 0 while masked; after `init`, `recover`, `sleep` and `wake` it holds the saved copy, and after `deinit` or a fault it is 0; init's whole-register write reaches the register only at the unmask; a full ring during `sleep`'s and `recover`'s reconcile leaves `FMPIEx` 0 in the register after the unmask; a vector-36 request raised during `mask_vectors` or `unmask_vectors` is taken only after the transition completes; a CAN1 request pending at the mask runs `dispatch`, which skips CAN1's service. | CAN1 disables lines 35 and 36 in the PFIC, and leaves them disabled after `deinit` or a fault. |
| "USBD vector 36 owner rule" | A unit test in `irq_share.zig` of the comptime predicates that `default_interrupts` and the vector table generation use (`supplies_default` and `handler_verdict`), for the four combinations of `ch32v_usbd` and `ch32v_can`. With `ch32v_usbd`, with or without CAN1: `irq_share.handler` is the default on 35 and 36, and an application USB_LP_CAN1_RX0 handler is rejected with and without `overwrite_hal_interrupts` and accepted with `usbd_vector_from_application`. CAN1 without `ch32v_usbd`: the dispatcher is the default, and an application handler is rejected without `overwrite_hal_interrupts` and accepted with it, as today. Neither: no default on 35 and 36, and an application handler is accepted without `overwrite_hal_interrupts`, as today. The port's host tests, which instantiate `usbd.Polled` and `usbd.PolledConfigured` and call `init` without the declaration, compile. No unit test can observe a compile failure, so the rest is a build-level check in the `test` step of `examples/wch/ch32v`, as the compile-error fixtures of the ESP and nRF examples are: firmware builds whose `Compile.expect_errors` (`std.Build.Step.Compile` in Zig 0.17.1) names the diagnostic, for a QT Py CH32V203 root that calls `init` without `ch32v_usbd` true, and for one that declares it true and defines a USB_LP_CAN1_RX0 handler with `overwrite_hal_interrupts` set and without `usbd_vector_from_application`. The accepted path is a firmware build in the same step that must link: a root that sets `usbd_vector_from_application` and whose USB_LP_CAN1_RX0 handler calls `irq_share.dispatch()`, through the `pub` `hal.irq_share`, and reads `hal.usb.late_gate_count()`. | The predicates do not exist: the dispatcher is the default only with CAN1, and `overwrite_hal_interrupts` lets the handler replace it. |
| "CAN1 detach keeps a pending USBD request" | A USB latch is pending in the fake PFIC (`irq_held`) when CAN1 inits and when it detaches. The USBD service runs once the hold ends. | CAN1 clears the pending bits of 35 and 36. |
| "USBD refuses a SETUP whose slot a data OUT overwrote before the gate" | `irq_held` set. A SET_LINE_CODING SETUP, then a merged `out_done` before the gate, in three cases: seven bytes, eight bytes and zero bytes. Nothing reaches `on_setup_req`, both directions end at STALL, the release lifts the gate, and a SETUP delivered next is dispatched. | `handle_setup` dispatches the slot: the data bytes, or the CRC filler over the SETUP's first two bytes, as a request. |
| "USBD refuses an EP0 packet when a packet in flight completes during the watch" | `irq_held` set. `out_partial` writes the first three bytes before sample 1, and the completion comes at a watch iteration's EPR0 read. A second case writes the bytes during the watch. A third writes all the bytes before sample 1 and completes during the watch. Each for a SETUP latch and for a data latch of a 72-byte write. Nothing is delivered, both directions end at STALL, and neither `reenumerate` nor `stop` runs: under the data latch the first two cases show the bytes before the toggle, and the watch refuses them at the byte change. | There is no watch, so the mixed bytes are delivered. |
| "USBD refuses a request when a data OUT merges through a failed gate" | `bulk_gate_fails` set. A merged `out_done` during the dispatch of a SET_LINE_CODING and of a 72-byte write's SETUP. Each request ends at STALL, nothing reaches core as data, and a SETUP delivered next is dispatched. | The merge is not seen: after the release `publish_rx` arms RX at DATA1 for a packet that never comes again, and the status stage hangs. |
| "USBD refuses a data packet when a packet merges after its copy" | `bulk_gate_fails` set. A 72-byte write's first packet passes its watch, and the second packet merges before the release while the listen is recorded. Both directions end at STALL, and the first packet's delivery is the only one. | The merge is not seen, and the second listen waits for a packet already ACKed. |
| "USBD leaves a packet completed after the release for the next poll" | An `out_done` with CTR_RX clear just after the release clear. `publish_rx` writes no STAT or DTOG bits. The next poll's `handle_data0` delivers the packet once and publishes status IN. | `publish_rx` arms over the packet: DTOG_RX is rewritten and STAT_RX goes VALID. |
| "USBD publish_rx withdraws an arm that a packet completes across" | The existing `before_valid` RX hook delivers `out_done` between the arm's read and write. RX ends at NAK, and the packet is delivered once by the next poll. | RX is left VALID over the latched packet. |
| "USBD refuses a control write whose data the release clear consumed" | `bulk_gate_fails` set. The hook merges `out_done` between the pre-release read and the clear. After the release DTOG_RX differs with CTR_RX clear, and both directions end at STALL. A SETUP delivered next is dispatched. | The arm after the release opens RX at DATA1, and the request hangs with no status and no STALL. |
| "USBD STALLs a no-data request when an OUT merges under its hold" | A SET_CONFIGURATION with `bulk_gate_fails` set. A matching `out_done` merges under the SETUP hold before `ep_ack`, and in a second case, through the access hook, between the pre-release read and the clear. The first is refused by the pre-release check (STALL under the hold, then the release), the second by `after_release` with `stall_control` outside a hold; in both no status IN is armed and nothing re-enumerates. A third case delivers the OUT after the release and before the arm: it is moved, the status IN is armed, and the poll refuses the request from the record. | The OUT is not seen, and status IN is served. |
| "USBD refuses an EP0 packet when a failed packet wrote the slot" | `irq_held` set. `out_partial` with `err` over a latched SETUP's slot, before the poll, and over a latched data packet. Nothing is delivered. | The slot is delivered. |
| "USBD poll keeps ERR latched while an EP0 latch is untaken" | ERR set and a SETUP latched during a pass, after its CTR loop; the same with a data latch. ERR still reads set at the next pass's first reads, and the packet is refused. A control with no latch: ERR is cleared. | `poll` clears ERR at the end of every pass. |
| "USBD refuses an EP0 packet when HAL time is not running" | The fake's counter is stopped. Nothing is delivered, and both directions end at STALL. | The SETUP is dispatched with no watch. |
| "USBD EP0 watch waits on HAL time" | A completion delivered just before the interval has passed refuses the packet. One delivered just after it, with the gate failing, is refused by the pre-release check. The timer advances only when read, however fast the loop turns. | There is no watch. |
| "USBD refuses a data packet whose DTOG_RX shows a second merged packet" | `bulk_gate_fails` set. A 72-byte write. The first packet completes normally, and a second matching OUT merges under its hold before the latch snapshot (`merges_per_hold` unbounded). Both directions end at STALL, and nothing is delivered. A second case merges it during the copy. | The first packet is delivered, or the guard re-enumerates. |
| "USBD Epr.arm writes the DTOG_RX toggle only when the read differs" | A unit test of `Epr.arm` from each DTOG_RX value to each target. A control, passing today. | Passes today. |
| "USBD answers the host's next SETUP that comes before the poll after a control read's status OUT" | The replay of a failed terminal open, through the host model: enumeration, an open and a close that re-enumerates, the fresh enumeration and string reads, an idle bus (quiet, and with a suspend and resume), then GET_LINE_CODING with no poll between the host's ACK of its status OUT and its next SETUP. That SETUP is handshaken at its first attempt and served, and the next open is served whole. The sibling "USBD serves the open after a re-enumeration when the foreground polls between its requests" stays as the control. The replay comes into the port's tests with this rule, together with the scaffolding it runs on: the host model (`host_setup`, `host_control`, `host_enumerate`, `host_read_unpolled`, `host_read_stages`), the bench device `TestBenchDevice` with its vendor interface, the terminal's open and close sequences `usbser_open` and `usbser_close`, and the register model's counts of discarded and ignored SETUPs. No probe events or bench hooks come with it: no host test reads them, and the bench images' instrumentation stays outside the driver (H18). The model's discard of a SETUP under an ordinary OUT's held CTR_RX rests on H14's observation (G6). | The status OUT's latch is gated and held until the poll, so all three attempts at the SETUP are discarded and the transfer fails at the host. |
| "USBD service moves a control read's status OUT and leaves EP0 a control endpoint" | A control read; its status OUT completes after the release, and the service runs. EPR0 shows CTR_RX clear, EP_TYPE CONTROL and STAT_RX NAK, `ep0_gate` is `open`, CTRM is set, and the record is set. A SETUP B delivered before any poll is latched, not discarded, and gated. The next poll ends the read with no STALL, and the one after dispatches B once. Cases: the zero-length status after a short reply; after a full reply with a terminating ZLP; after a multi-chunk reply whose last chunk was published outside the hold; the last chunk's CTR_TX still pending when the status OUT comes; a chunk still armed when the host ends the data stage early (withdrawn by the poll; B's first IN is not answered with it). | The latch is gated and B is discarded. |
| "USBD service moves an EP0 OUT that comes with no listen" | A matching OUT at NAK with EP0 unowned: moved, and dropped by the poll with no STALL. A SET_CONFIGURATION whose status IN is armed after the release, then a matching OUT before the status IN completes: moved, and refused by the poll with `stall_control` outside a hold. A control write after its last packet's status IN was published: the same. In each, a SETUP delivered before the poll is received. | The latch is gated and the SETUP is discarded. |
| "USBD service moves the status OUT of a read that has ended" | A read that ended at its status OUT, and a read retired because `ep0_current` turned false. A further OUT at the PID that DTOG_RX holds is moved and dropped by the poll, with no STALL and no re-enumeration. | The latch is gated until the poll. |
| "USBD service gates an EP0 OUT while a data listen is recorded" | A SET_LINE_CODING. The listen is recorded under the SETUP hold, and the data packet completes between the release clear and `publish_rx` (instance 5): the service or the release's read gates it (`ep0_expect_data` set), and the next poll delivers it once. The same for the second packet of a 72-byte write, recorded under the first packet's hold. After the last packet is taken, `ep0_expect_data` is clear, and a stray OUT is moved. Every write of `ep0_expect_data` runs masked. | Passes today for the gate. The flag does not exist. |
| "USBD release moves an unlistened latch that came while CTRM was clear" | With `irq_edge` set, a stray matching OUT completes between the release write and the setting of CTRM: at a SET_CONFIGURATION's release before its status IN, and at a control read's release before its reply. The release's own read moves it, `after_release` sees DTOG_RX toggled with CTR_RX clear and refuses the request with `stall_control` outside a hold, nothing is armed, and the record that is left finds EP0 unowned and is dropped by the next poll. | The release's read gates it. |
| "USBD poll takes a move record before the SETUP gated after it" | A read's status OUT is moved, then SETUP B latches and is gated, both before any poll. The first poll ends the read from the record and leaves B gated. The second dispatches B once. `ep0_current` stays false for the read once B is visible. | There is no record: the status OUT is gated and B is discarded. |
| "USBD retries a SETUP sent while a status OUT is held, then serves it" | `irq_held` set. A read's status OUT latches, and SETUP B is delivered: it is discarded (counted, no handshake). The service is released and moves the OUT. B's retry is received and served after the read has ended. A second case delivers B between the service's read and its write, through the access hook. | The OUT is gated, and the retry is discarded as well. |
| "USBD receives a SETUP after a STALL with no EP0 OUT latch held" | A refused request ends at STALL in both directions. An OUT is answered STALL and sets no latch. A SETUP is received and gated. With a fake knob that latches an OUT at STALL, the latch is moved and dropped. | Passes today apart from the knob case. |
| "USBD publish_rx arms nothing over a status OUT moved after the release check" | A control read whose reply is armed after the release. The access hook delivers the zero-length status OUT just after the reply's arm, and the service runs before `publish_rx`'s masked section and moves it. The arm writes no STAT or DTOG bits: RX stays at NAK with DTOG_RX DATA0. The next poll ends the read from the record with no STALL. A retransmitted status OUT (DATA1) is then ACKed unwritten and sets no latch, and a SETUP B delivered next is dispatched once, not discarded with STALL. A second case delivers the status OUT just before `publish_rx`'s `ep0_current` check. | There is no move. With the move and an arm that reads only the register, the arm writes RX VALID at DATA1 over the ended read. |
| "USBD poll moves an unlistened latch in its own masked section and keeps a SETUP gated after it" | `irq_held` set, so that a control read's status OUT stays latched in the register. The access hook at `handle_ep0`'s opening EPR0 read releases the service and delivers SETUP B once the move is written. The service runs only after the section: the poll's write is the move, the late-gate count rises by one, and the service gates B. `handle_out0` runs once, on the record, ends the read and makes no EPR0 clear. B stays latched and gated, nothing re-enumerates, and the next poll dispatches B once. A second case releases the service before the poll, so the service makes the move, and the outcome is the same. | There is no move. With the move and today's `handle_out0`, its unconditional clear wipes B's latch and lifts B's gate, and the poll re-enumerates on SETUP set with CTR_RX clear. |
| "USBD releases a gated control-write data latch that a PMA overrun refused in the same poll" | A SET_LINE_CODING; its data packet completes after the release and the service gates it with `ep0_expect_data` set. Before the next poll, ISTR PMAOVR is set. That poll's PMAOVR branch refuses the request with `stall_control` outside a hold, and its `handle_ep0` makes the late release in the opening section: the clear writes EP_TYPE CONTROL, `ep0_gate` is `open`, CTRM is set, and the record is dropped with EP0 unowned; nothing reaches core as data, and the late-gate count does not rise. A SETUP delivered next is received, gated and dispatched once by the following poll. A second case delivers that SETUP before the poll: it gets no handshake while the latch is held, and its retry after the release is served. | Passes today, where `handle_out0` clears the latch. With the move and without the late release, `handle_out0` makes no clear: the poll finds CTR_RX set, SETUP clear, the gate `gated` and no listen, no handler runs, EP0 stays BULK with CTR_RX held, and every SETUP is discarded. |
| "USBD releases a gated data latch whose request after_release refused" | A 72-byte write. The hook merges the first packet between the pre-release read and the clear with `bulk_gate_fails` set, so that `after_release` sees CTR_RX clear with DTOG_RX toggled; the second packet completes after that read and the service gates it as listened, before the refusal clears `ep0_expect_data`. The next poll makes the late release and drops the record, both directions stay at STALL, and a SETUP delivered next is dispatched once. | As for the PMA overrun. |
| "USBD re-enumerates once when a SETUP overwrites a held status OUT" | A control read; `irq_held` set, so that its zero-length status OUT stays latched. A SETUP is then written over the held latch: the slot takes its eight bytes and COUNT0_RX reads 8, with CTR_RX set and SETUP clear, the form the CH32V203 bench image recorded (a fake knob, `setup_over_held_out`). The service, released, moves the latch, and its count check sets `ep0_moved_lost_setup`; the next poll re-enumerates once. Cases: the move made by the service; by the poll's late move; by the release's read; and the SETUP written between the mover's read and its clear, through the access hook, which the read after the clear sees. Each case runs with the ACK knob set and clear; with it clear, a retry of the SETUP that latches after the move and before the poll is not dispatched: the record comes first, `reenumerate` follows, and its clear takes the retry's latch. A control: a zero-length status OUT moved with no SETUP over it is dropped with no re-enumeration, and a retransmission of it after the move, ACKed unwritten (G5), leaves COUNT0_RX 0 and no lost SETUP (H18 records the count after each move). | There is no move. With the move and no count check, the record finds EP0 unowned and is dropped, and the SETUP is lost. |
| "USBD re-enumerates once when a move and the release check both see a lost SETUP" | A control write's last data hold is released, and an unlistened OUT completes after the release clear with `accept_setup_over = .out`, so that the move's clear swallows a SETUP. `after_release` sees SETUP set with CTR_RX clear and re-enumerates; the record's lost SETUP is cleared with it, and the next poll does not re-enumerate again: one `reenumerate`. | There is no move, so no record. |
| "USBD leaves a latch a bus reset cleared under the gate to the reset branch" | The fake clears the endpoint registers on a reset (the reading of RM v2.2 §21.3.2 that "USBD discards a SETUP whose CTR_RX the bus reset cleared" uses). The service gates SETUP A; the access hook delivers the bus reset after the poll's ISTR read and before `handle_ep0`'s opening read. A second case sets a move record before A's latch. The opening section writes no EPR0, takes no record and dispatches nothing, and nothing panics. The next poll's reset branch runs `Epr.configure`, clears the record and sets `ep0_gate` `open`, and a SETUP after the reset is dispatched once. | There is no gate state or opening section. A rule that treated this read as unreachable would panic at a host's bus reset. |
| "USBD keeps a control write's data packet that completed before the listen" | A SET_LINE_CODING. `ep_listen(.ep0)` runs under the SETUP hold, and its seven data bytes latch after the hold's release clear and before the listen is published: the access hook delivers them at NAK (S3) before `after_release`'s EPR0 read, which sees CTR_RX set with SETUP clear and leaves the packet; between that read and `publish_rx`'s arm (`arm_rx_unlatched`), whose read sees the latch and writes nothing; and across the arm, whose post-write check withdraws RX. In every case the count-word recorder shows no write to EP0's RX count word from the SETUP's latch to the intake of the data latch, COUNT0_RX reads 7 when the intake takes the latch, and the next poll delivers the seven bytes once and publishes status IN, with no STALL. | Passes today (control), on today's driver with the fake changes above: `ep_listen(.ep0)` records the listen under the hold and `publish_rx` writes EPR0 alone. It catches a regression that writes the count word anywhere from the SETUP's latch to the intake, such as at the listen's publication after the release, which would reset the count of a packet already latched, so that a zero-byte packet is read and core refuses it with STALL. |
| "USBD re-enumerates once with no host reset after the reattach" | Each path to `reenumerate`: a lost-SETUP record, and `after_release`'s SETUP check after a data hold. The fake sends no bus reset after the reattach, and the test polls several times. `reenumerate` runs once. After it, EPR0 shows CTR_RX clear, EP_TYPE CONTROL and both STAT at NAK; the record, `ep0_moved_lost_setup` and `ep0_expect_data` are clear, `ep0_gate` is `open` and CTRM set; nothing is dispatched. A bus reset then lets a SETUP be served once. Each path runs with `detach_sets_reset` clear and set, and set both without and with the fake's reset clearing EPR0 and DADDR; with it set, the poll after the reattach takes the reset branch with no host reset, which restores DADDR (EF set, address 0), still with one `reenumerate` and nothing dispatched. | There is no gate state. With the gate and a `reenumerate` that clears only the record, the latch and the gate stay as they were, and the next poll re-enumerates again. |
| "USBD does not dispatch a SETUP retry latched across a re-enumeration" | A lost-SETUP record (`setup_over_held_out`, ACK knob clear), and the SETUP's retry latched and gated by the service before the poll. A second case delivers the retry through the detach-interval hook, where the service gates it, and a third delivers there an unlistened OUT of seven bytes, which the service moves into a record whose count check sets `ep0_moved_lost_setup`. The poll re-enumerates once. Right after `reenumerate`, in every case, EP0's CTR_RX, the record and `ep0_moved_lost_setup` read clear. With no bus reset, the following polls dispatch nothing and do not re-enumerate again. After a bus reset, a SETUP is dispatched once. Each case runs with `detach_sets_reset` clear and set, and set both without and with the fake's reset clearing EPR0 and DADDR; with it set, the next poll's reset branch runs once and the outcome is the same. | There is no move. With the move and a `reenumerate` that clears only the record, `handle_out0` re-enumerates before its SETUP check and leaves the retry latched, so the next poll dispatches it with no bus reset between. |

Existing tests that this rule changes:

| Test | Change |
| --- | --- |
| "USBD keeps reset and transfer IRQs in USB-only images" | Removed: CNTR enables CTRM alone in every image that uses USBD, with CAN1 or without it. "USBD enables only the transfer interrupt and attaches its service to vector 36" states the rule. |
| "USBD data-stage arm sets DTOG_RX to DATA1 when the register reads DATA0", "USBD control-read status OUT arm sets DTOG_RX to DATA1" | Removed with the fake's `held_out_flip`, which flipped DTOG_RX alone under a held SETUP. A DATA0 register at that point is a merged OUT, refused before any arm. "USBD Epr.arm writes the DTOG_RX toggle only when the read differs" covers the arm. |
| "USBD re-enumerates when a status OUT clear swallows a SETUP" | The clear that swallows the SETUP (`accept_setup_over = .out`, the hook at the CTR_RX clear) is now the service's move, made when the status OUT is delivered. The record carries the lost SETUP, and the next poll re-enumerates. A second case runs with `irq_held` set, where the poll's late move makes the clear, and its record carries the lost SETUP in the same way. |
| "USBD drops a SETUP that a later reply chunk may have overwritten" | Its outcome is unchanged: the SETUP B that latches during a later reply chunk, outside a hold, is dropped through `discard_setup` with STALL, and nothing is written for it. With the gate, the service gates B across the chunk's arm, and the test also asserts that the arm writes EP_TYPE BULK and leaves `ep0_gate` `gated` (rule 4), that neither `reenumerate` nor `stop` runs, and that the poll after it reaches `handle_setup` from the `gated` SETUP row of the [opening-read decision table](#opening-read-decision-table). A second case with a terminating ZLP sets no discard, and B is served once. |
| "USBD re-enumerates when a SETUP's release clear swallows the next SETUP" | Becomes the fourth case of "USBD refuses a read whose reply copy changed before its arm or that sees ERR after it": the SETUP written over the held latch changes the slot after the reply copy, and the reply check refuses the read with STALL; nothing re-enumerates. |
| "USBD re-enumerates on a swallowed SETUP after a pending CTR_TX of the previous request" | Becomes a case of "USBD refuses a read whose reply copy changed before its arm or that sees ERR after it": the fourth case's SETUP over the held latch, after the previous read's reply completed and the service moved its CTR_TX to the pending set. `after_release` reads no TX field, so the stale completion no longer matters; the reply check refuses the read with STALL, and nothing re-enumerates. |
| "USBD handle_out0 does not re-arm a leftover chunk for the next SETUP" | The status OUT is moved by the service when it is delivered, and the poll's `handle_out0` runs on the record. B, delivered during the TX withdrawal, is latched on a control endpoint and dispatched by the next poll, as before. |
| "USBD re-enumerates when the slot or count changes during a held data capture" | Renamed "USBD refuses a data packet when the slot changes during a held data capture". The count case goes: the post-copy guard no longer reads COUNT0_RX, which a NAKed OUT can rewrite under the gate. The slot case asserts STALL in both directions and that neither `reenumerate` nor `stop` runs: a slot change with DTOG_RX unchanged is a packet still arriving (G4). |

The USBFS tests that assume a later TRANSFER change with
[the USBFS correction](#wch-control-write-guard); see
[WCH control-write guard tests](#wch-control-write-guard-tests).

#### Merged-stage hardware test

The gate probes run with probe firmware that writes EPR0 itself, each with a control variant
that writes no gate.

| Probe | Stimulus | Pass criterion | Status |
| --- | --- | --- | --- |
| Gate, SETUP hold with its data stage | A control write's SETUP latch held for a set time while the host sends the data stage, with `0x8080` written as soon as the probe sees the latch. After the hold, one write clears CTR_RX and writes EP_TYPE CONTROL, then RX is armed at DATA1. | From the gate write to the release, DTOG_RX stays DATA1, CTR_RX and SETUP stay set, and the slot keeps its value at the gate (G1, G2); the gate write changes only EP_TYPE; the data then arrives once with its marker and status IN completes. The control reproduces the merge (S3). | Passed on CH32V203, the control reproducing the merge. |
| Gate, abandoned request then a new control write | A held, the host abandons A and sends C, a control write with marker data; the gate written at C's latch. | As above, for C. | Passed on CH32V203, the control reproducing the merge. |
| Gate, IN data stage | A control read's SETUP gated, its reply armed under the gated hold. | The host receives the reply (G3); RX as above. | G3 observed on CH32V203. The RX criterion failed: the NAKed status OUT rewrote COUNT0_RX, and the host's read completed only at the release. The rule answers with the release before an IN and with no count reads under the gate. The control showed the status OUT merging into a hold whose reply was armed under it, which the release before an IN removes. |
| Gate written at a swept delay | As the first probe, with the gate written at delays swept across the data packet's arrival. | Descriptive: where the bytes landed, whether DTOG_RX toggled, the count. | No delay produced a completed packet that changed the slot without toggling DTOG_RX (G4). A packet still arriving showed its bytes in the slot before its toggle. |
| Mismatched PID | As the first probe; right after the latch DTOG_RX is set to DATA0 so that the host's DATA1 mismatches, with CTR_RX kept or cleared and EP_TYPE CONTROL or BULK; a matching-PID control. | Descriptive. | Observed (G5): CONTROL ACKs the mismatch unwritten with DTOG_RX kept; BULK does not ACK it; a match on CONTROL with CTR_RX clear writes, toggles and latches. |
| SETUP over a held latch | A SETUP latch, a control-write data latch and a status OUT latch, each held gated (EP0 BULK, CTR_RX set) while the host abandons the request and sends new SETUPs, for long holds and for short ones; then a status OUT's clear with EP0 CONTROL at NAK and no latch. | Descriptive: the slot, COUNT0_RX and the SETUP bit under the hold, whether the host's transfer failed, and COUNT0_RX after the clear. | Observed on CH32V203 with a Windows host (G6): under long holds the slot and count were never written and SETUP never raised, and the host's transfer failed rather than succeeding silently. Short holds inconclusive: the host script cannot place a SETUP inside them. COUNT0_RX was not rewritten after the clear, nor under a latched SETUP whose data OUT was NAKed; H18 records the count after each move. |

| ID | Boards | Procedure and criterion |
| --- | --- | --- |
| H18 | QT Py CH32V203 for USBD (PMA), on a Windows PC xHCI root port with no hub; a Linux host is an extra run | (1) A CDC ACM bench image on the QT Py CH32V203, built from the HAL with the move. Cycle a terminal session repeatedly: open, write a line and read it back, close (the close re-enumerates, by the session rules). The bench image holds the foreground away from `poll` for a delay swept from 0 to 20 ms after each poll. Pass: every open succeeds (no open failure at the host), every GET_LINE_CODING, SET_LINE_CODING and SET_CONTROL_LINE_STATE succeeds, and the late-gate count stays zero. These runs use the unmodified driver: the delay and the reporting of the current delay are in the bench image's main loop, and the late-gate count is read through `hal.usb.late_gate_count()`, which counts the poll's late moves with its late gates. The driver carries no build option, probe event or hook for H18. Two parts need code inside the driver and run only on a copy of the HAL that the bench image modifies, the trace copy. Its extra work changes the poll and service timing that H18 stresses, so a trace-copy run counts for no criterion of the unmodified runs. The control is the trace copy with the move disabled (every EP0 latch gated), which must reproduce a failed open within the sweep. The EP0 trace is the trace copy with the move, run over the same cycling and sweep, because it records the mover's reads after its clear and the record takes, which only code inside the driver sees. It marks each held EP0 latch whose slot changed under the hold as overwritten; a count change alone is not marked, since a NAKed OUT under the gate makes one (G1). It records each lost-SETUP record, and COUNT0_RX after each move, from the mover's read after its clear and from a fresh read when the poll takes the record. No overwrite and no lost-SETUP record may appear in a trace run with the move. A re-enumeration from a lost-SETUP record, in any run with the move, fails that run and returns G6 to review, and an overwrite of a listened latch reopens the known edge of [a SETUP over a held EP0 latch](#a-setup-over-a-held-ep0-latch). A count other than 0 after a move with no new latch fails the trace run and returns the move's count checks to review. Those checks rest on nothing rewriting COUNT0_RX after the clear without a latch, which the CH32V203 bench observed after a status OUT's clear (EP0 CONTROL at NAK, no latch) and under a latched SETUP whose data OUT was NAKed. A slow-foreground case runs the same cycling on the unmodified driver, with a bench image whose main loop spends roughly 420 instructions between polls, with no added delay, and counts failed opens at the host. Pass: no failed open. On a driver whose `ep_listen(.ep0)` rewrote the RX count word, this loop failed opens at SET_LINE_CODING with STALL (bench observation, [the RX count word](#merged-stage-decision)). It has also failed an open at GET_LINE_CODING with STALL, on a driver that published SET_LINE_CODING's status IN under its data hold: the host's next SETUP merged into that hold after the status IN. With the [release before an IN](#merged-stage-decision) no SETUP can merge into any hold after an IN, a read's included, and no re-enumeration reads a TX field, so this case expects no failed open and no re-enumeration at any request, the string-descriptor reads the host makes after each enumeration included; one returns [a SETUP after the hold's IN](#a-setup-after-the-holds-in) to review. The bench image counts the driver's re-enumerations by reason, apart from failed opens at the host, since one that falls between sessions fails no open. (2) The H16 and H17 runs of the bench image, in its USB-only and CAN1 variants, built from the HAL with the move, on the unmodified driver except where H17 names its probe copy. Each must still pass, and H17 adds a criterion: a vendor request that the host sends at once after a control read's status stage, while the poll delay is running, is answered without a transaction error reaching the host's software. The criterion applies to every H17 run but the one with the service held off (late gate only): there no service moves the status OUT, it stays latched until the poll's late move or a release read, and a SETUP sent during the poll delay meets the held latch. |
| H17 | QT Py CH32V203 for USBD (PMA) on a PC xHCI root port with no hub; a Linux host is an extra run, not a substitute | Firmware built from the HAL with this rule, and a vendor test interface that logs each dispatched SETUP and each delivered data payload with a sequence number. The poll loop has a delay swept from 0 to 20 ms, with jitter. The host sends vendor control writes of 1, 7, 8, 64 and 72 bytes with sequence markers in the SETUP and the data, vendor control reads of 1, 8, 64 and 72 bytes, and CDC SET_LINE_CODING with a GET_LINE_CODING read back, with and without bulk traffic on the CDC data endpoints. Every transfer runs under a host timeout well below the host's own (USB 2.0 §9.2.6.4). Pass, in every run: no request is dispatched that the host did not send; every write that succeeds at the host is delivered once, with its bytes and length; a write that gets STALL is delivered zero times; every read returns its marker; the GET_LINE_CODING read back matches the last SET_LINE_CODING that succeeded; and no transfer hangs or times out at the host, whatever its result. Pass with the gate service running: no control transfer is refused across the sweep. A refusal returns the gate to design with its latency record. Repeat in an image that enables CAN1 with CAN traffic on a loopback bus: the same criteria. Run again with the service held off (late gate only): the backstop's control, which must still meet every criterion but the zero-refusal one, and whose refusals are recorded against the poll delay. Every run named so far, its pass criteria, its refusals and the late-gate count (`hal.usb.late_gate_count()`) use the unmodified driver: the delay, the jitter and the vendor interface are in the firmware's own code, and the service is held off, in the USB-only image only, by a vector-36 handler of the firmware's own that cannot storm: it disables PFIC line 36 and returns, and the foreground enables line 36 again after each poll, so the handler runs at most once per poll and the poll's late gate takes every latch. The image sets `usbd_vector_from_application`, whose contract is that its handler calls `irq_share.dispatch()` and that `irq_share` alone enables line 36 ([Merged-stage gate installation](#merged-stage-gate-installation)); this run relies on that contract being relaxed for this bench image. A handler that kept the contract by calling `dispatch()` only when a bench flag allowed it would, with the flag clear, return with CTR and CTRM still set, and if the PFIC request follows ISTR CTR (rule 9 leaves this open) it would be entered again at once and the image would hang. The CAN1 image has no held-off run: disabling line 36 there would hold off CAN1's service on that vector too. The rest needs code inside the driver and is recorded only on a probe copy of the HAL that the firmware modifies, whose extra work changes the poll and service timing, so a probe-copy run counts for no pass criterion: the gate latency and the service time at the slowest HCLK, in both images; for the 72-byte write with the service held off, whether a second packet merges under a data hold (S5); and the watch log, which records the longest time from an OUT token to its completion (`pma_ep0_watch_us`). |

#### Merged-stage prior art

- TinyUSB 0.21.0, the latest release, `src/portable/st/stm32_fsdev/dcd_stm32_fsdev.c`.
  `ep0_set_type` (lines 161–176) rewrites EP0's type field, with the USB interrupt masked
  around the read-modify-write when called from task context. The CH32 gate is set at a
  control-write SETUP in `handle_ctr_setup` ("For control write, block unsolicited EP0 OUT ACK
  until transfer is armed in edpt_xfer()", lines 313–322), after the last IN of a control read
  in `handle_ctr_tx` (lines 291–296) and after each control-write data packet in
  `handle_ctr_rx` (lines 339–345). `dcd_edpt_xfer` lifts it before an IN arm ("Safe to restore
  CONTROL before arming IN", lines 758–761) and in the same write as STAT_RX VALID for an OUT arm
  ("a separate earlier write would re-enable the blind OUT ACK while still NAK'd with a stale
  buffer", lines 783–792), and `dcd_edpt_stall` lifts it with the STALL (lines 836–841). EP_KIND
  is not set on EP0. The gate came with PR #3648 ("workaround CH32 EP0 premature OUT ACK"). Its
  stated evidence is a DFU download that hung on a CH32V203 and worked with the change, and the
  author's report that "all out data packets are acked even before the transfer is launched",
  with a bus capture of the ZLP case in issue #3573. The DFU reporter confirmed the fix in that
  issue, and the PR's hardware-in-the-loop table passes a CH32V203 FSDEV board on control-heavy
  examples (DFU, CDC, MSC, HID). TinyUSB clears CTR_RX at once, so the held-latch case this design
  gates is untested by it. PR #3712 followed: the read-modify-write made atomic against the
  interrupt, the CONTROL restore folded into the RX arm, and a restore on STALL, because "SETUP
  recognition is tied to CONTROL-typed endpoints". The design takes from it the gate, the masked
  form of its race fix, the CONTROL restore before an IN arm (here the release before an IN, which also ends the hold), and the lift before any SETUP can be received. It
  differs in installing the gate at every EP0 latch, in lifting it with the CTR_RX clear rather
  than the RX arm, in writing the service's EPR0 values as constants, in serving the transfer from
  the poll, and in a backstop that refuses what the gate lets through. `handle_ctr_setup` itself
  copies the SETUP in the interrupt, clears CTR_RX at once and takes the packet only if
  `rx_count == 8`; the design checks the count from the snapshot taken before the gate.
  [dcd_stm32_fsdev.c](https://github.com/hathach/tinyusb/blob/0.21.0/src/portable/st/stm32_fsdev/dcd_stm32_fsdev.c)
  · [PR #3648](https://github.com/hathach/tinyusb/pull/3648)
  · [issue #3573](https://github.com/hathach/tinyusb/issues/3573)
  · [PR #3712](https://github.com/hathach/tinyusb/pull/3712)
- The same TinyUSB file, for an EP0 OUT that is not a SETUP: `dcd_int_handler` clears its CTR_RX
  in the interrupt before it calls `handle_ctr_rx` (lines 446–456). `handle_ctr_rx` types EP0
  BULK again only during a control write ("Control write: re-lock EP0 OUT after each DATA OUT
  packet", lines 339–345, conditioned on `!ep0_ctrl_dir_in && ep0_ctrl_has_data`). After a
  control read the gate set in `handle_ctr_tx` (lines 291–296) is lifted by the status OUT's arm
  in `edpt_xfer`, in the same write as STAT_RX VALID (lines 783–792). A control read's status OUT therefore leaves EP0
  CONTROL-typed with CTR_RX clear for the next SETUP. TinyUSB holds no EP0 latch, so it never
  has the case that [the move](#ep0-out-latches-that-no-stage-follows) answers. The design
  matches its outcome for unlistened latches and keeps the hold for listened ones. A control
  write's status IN is armed there with CTR_RX already clear, the order that the
  [release before an IN](#merged-stage-decision) takes for every IN asked for under a hold. Its comment
  "ch32 seems to unconditionally accept ZLP on EP0 OUT" (lines 377–378) agrees with the
  acknowledgement at NAK (S3) that makes the stray-OUT rows of the class table reachable.
- In this design, `handle_out0` already ends a read at a status OUT, retires the request when a
  SETUP is latched after its clear, and re-enumerates on SETUP set with CTR_RX clear. The move
  keeps those outcomes and only brings the clear forward from the poll to the service.
- ST's HAL for the same block (stm32f1xx-hal-driver v1.1.10), `PCD_EP_ISR_Handler` in
  `stm32f1xx_hal_pcd.c`, copies the SETUP in the interrupt (`USB_ReadPMA`), clears CTR_RX and
  then calls the SETUP stage callback. After a control-write data OUT it re-arms RX VALID. On
  ST silicon an OUT at NAK is NAKed and nothing is written to the buffer (RM0008 Rev 21 §23.4.2),
  so this race does not exist there at any latency.
  [HAL PCD](https://github.com/STMicroelectronics/stm32f1xx-hal-driver/blob/v1.1.10/Src/stm32f1xx_hal_pcd.c)
- In this tree, the shared-vector dispatcher (`port/wch/ch32v/src/hals/irq_share.zig`)
  serves CAN1 on these vectors; the gate service is a second slot on it, and the dispatcher takes
  over the PFIC enable that CAN1 writes today. CAN1's `mask_vectors` and `unmask_vectors`
  (`port/wch/ch32v/src/hals/can.zig`) are the code the source-masking rule changes. The USBHS
  settle rule of the [WCH control-write guard](#wch-control-write-guard) supplies the form of the
  watch: a named interval waited on HAL time, with `hal.time.is_running()` as its precondition
  and a failed guard without it. The masked EPR read-modify-write extends the critical section
  that settle already runs in.

#### Merged-stage hypotheses

- **G1.** With EP0 typed BULK and STAT_RX at NAK, an OUT is NAKed and writes neither the slot nor
  DTOG_RX, and sets no latch, also while a SETUP's CTR_RX is held; it can rewrite COUNT0_RX.
  Observed on CH32V203 for SETUP holds, by the gate probes. Not probed under a data packet's
  hold; H17 covers it with the 72-byte writes. The gate rests on it. If it failed on a part,
  every data stage that arrived inside a hold would merge, the host's data arrives well inside
  the watch interval, and the backstop would refuse nearly every control write with a data
  stage, whatever the poll rate: H17's zero-refusal criterion shows it, and the design would
  return to review.
- **G2.** The gate write leaves the held latch as it was: CTR_RX, SETUP, DTOG_RX and STAT read
  the same before and after it. It writes every toggle bit as 0 and both CTR bits as 1, which by
  §21.3.6 changes none of them. Observed on CH32V203.
- **G3.** An IN on a bulk-typed EP0 is answered as on a control endpoint. Observed on CH32V203.
  The design does not rely on it under a hold: no IN is armed there (rule 4), and every IN asked
  for under a hold is armed after the release, on a control endpoint. Outside a hold an arm
  writes no gate, and the post-write check withdraws the one TX VALID a gated SETUP can see
  (rule 4).
- **G4.** A packet whose OUT token the SIE accepted before the gate write completes as an ungated
  merge: it is written, ACKed, and toggles DTOG_RX, and no packet completes having written the
  slot without toggling DTOG_RX. The slot can show the packet's bytes before the completion's
  toggle: the bytes are written as the packet arrives, and DTOG_RX toggles only when it
  completes. The manual does not describe the merge at all. Observed on CH32V203 with the gate
  written across the packet's arrival and with no gate; the backstop's first reads and watch rest
  on it, and refuse a slot change seen before the toggle as they refuse the toggle. A packet that
  wrote the slot and completed without the toggle before sample 1 would be delivered.
- **G5.** On a CONTROL-typed EP0 at STAT_RX NAK, an OUT whose PID differs from DTOG_RX is ACKed
  and changes nothing, with CTR_RX held or clear; on a BULK-typed EP0 it is not ACKed. Observed
  on CH32V203. At STAT_RX VALID the manual saves a packet only if its PID matches
  (§21.2.2 (3)); what it answers then is not probed, and H17's retransmission-free runs do not
  reach it.
- **G6.** A SETUP sent while an EP0 OUT's CTR_RX is held does not latch, and the same SETUP sent
  after the clear is received. The CH32V203 observations of what else it does:
  - On a CONTROL-typed EP0, under an ordinary OUT's held CTR_RX, it got no handshake. Observed in
    H14, with a Linux host through a hub (the hold row of the
    [WCH control-write guard](#wch-control-write-guard)). H14's record does not say whether the
    slot or COUNT0_RX changed.
  - Under long holds of a gated (BULK-typed) latch, with a Windows host and a probe image: a
    held SETUP latch, a held control-write data latch and a held status OUT latch. The host's new
    SETUPs never changed the slot or COUNT0_RX, and never raised SETUP. With rare exceptions the
    host's transfer failed, so the host saw an error rather than a silent acceptance; that they
    got no handshake is inferred from those failures, since the host reports no handshakes. Holds as short as the window between a latch and its gate were not reached: the
    host script cannot place a SETUP inside them.
  - It has also written the slot. A bench image's EP0 trace at a failed terminal open, during
    Windows usbser's back-to-back requests, recorded a GET_LINE_CODING answered, then its status
    OUT latched and held for a short hold. The count read 0 and then 8 and the slot changed, with
    CTR_RX set and SETUP clear; when the poll read the latch, EP0 was BULK-typed with both STAT
    fields at NAK. The SETUP's eight bytes had reached the held buffer and the SETUP bit was not
    raised. Whether the host saw an ACK was not recorded. It has not been reproduced, and its
    window within the hold is not known: it may be the moment between the latch and the
    service's gate, while EP0 was still CONTROL-typed.
  - It has merged into a hold after an IN published under it. In H18's slow-foreground case, SET_LINE_CODING's
    status IN was published under its data hold, and the host's next SETUP landed before the
    release's clear: after the clear the count read 8, DTOG_RX and DTOG_TX read DATA1 and SETUP
    was clear. EP0 was CONTROL-typed (the status IN's arm under the hold had restored it), so this is a SETUP the
    SIE received, not one a gated latch kept out
    ([a SETUP after the hold's IN](#a-setup-after-the-holds-in)). Arming every IN only after
    the release keeps that merge out of every hold.

  The manual documents the discard only for a SETUP's own CTR_RX (§21.2.2 (4)). The move rests on
  G6 for liveness: a SETUP that gets no handshake is retried by the host and received after the
  move's clear or the release. A SETUP written over an unlistened latch is seen by the move's count
  checks, which record a lost SETUP and re-enumerate once
  ([the move against a SETUP](#ep0-out-latches-that-no-stage-follows), case 3); if the SIE did not
  acknowledge it, the host retries it, and the cost is a needless re-enumeration. A SETUP written
  over a listened latch before sample 1 is a known edge that no check sees; one written after a
  non-empty reply's copy has passed its bytes is refused by the reply check, and one written
  before then, or under a zero-length reply, is part of the same edge. The edge rests on the long gated holds above,
  under which none was written; the one CONTROL-typed window of a listened hold, from the latch
  to the gate, is not probed ([a SETUP over a held EP0 latch](#a-setup-over-a-held-ep0-latch)).
- **S5.** Under a held CTR_RX, a second matching OUT is merged as the first was. Under the gate
  this needs two packets of the host's sequence decided before the gate, so it is a residual of
  the backstop only: two OUTs before the latch snapshot leave DTOG_RX at its value and the slot
  holding the second packet over the first, whatever their lengths (a second packet shorter than
  the first leaves the first's bytes beyond it), and nothing the port reads differs. A
  retransmission, which carries the other PID, is not merged (G5). H17 tests S5 with the service
  held off. If it occurs with the service running, the design returns to review.

#### Merged-stage code placement

The gate meets a data stage only if the service writes it before the SIE decides on the data
packet's OUT token ([gate latency](#merged-stage-timing-budget)). On CH32V20x the speed of that
write depends on where the code runs. The datasheet splits flash into a zero-wait run area,
R0WAIT, and the rest: "Flash bytes represent zero-wait run area R0WAIT. For the V203 series,
non-zero-wait area is (224K-R0WAIT)" (CH32V203 datasheet V2.7, Table 2-1, note 1). R0WAIT is
32 KiB on the F6, G6, K6 and C6 parts, 64 KiB on the 64 KiB parts, and 128 KiB on the RB
(Table 2-1). The manual names one rule for that area, "FLASH erase related functions can only
be placed in the zero-wait area FLASH" (RM v2.5 §32.2.1), and gives no wait-state count for the
rest: how much slower an instruction fetch from outside R0WAIT is, is unverified. Observed on
CH32V203 behind a loader that moves the image start into R0WAIT, so that part of the image lies
past it: with the USB path past R0WAIT, the gate came many times later than the 2.4 µs bound, the
data stage merged into the SETUP slot and terminal opens failed; with the whole path inside
R0WAIT, the time from handler entry to the gate write was inside the bound and the opens passed,
except for a rare merge inside the window that remains (below).

**The rule.** In every image that starts USBD, on every board and part of the CH32V20x and
CH32V30x families and in every optimize mode, the USBD path below runs from the placed group in
R0WAIT or from RAM. The build fails otherwise. The rule covers what the path calls, not only the
interrupt service: on the same bench, placing the interrupt path alone, or the interrupt path
with the EP0 functions, left callees in the slow area and the control writes still failed.

##### What is placed

The path is the call graph closed over these roots:

| Root | Why it is on the path | How the check finds it |
| --- | --- | --- |
| The handlers on vectors 35 and 36: `irq_share.handler`, or the application's handler when the image sets `usbd_vector_from_application` | Entry to the gate service | The vector table entries 35 and 36, read from the image |
| Every service attached to `irq_share`: the USBD gate service, and CAN1's service in an image that uses CAN1 | `dispatch` runs them in the handler; a service that runs after the gate still holds off the next latch's gate until `dispatch` returns | `irq_share.attach` exports each service it is given into the roots section (below), so no service can be attached without being a root |
| `usbd_interrupt_hook` | `dispatch` calls it in the handler | A direct call from `dispatch` |
| The HAL time base's interrupt handler, in an image that starts USBD | Its run time adds to the gate latency, and the foreground's watch and timeouts read the time it keeps | The USBD roots array |
| The body of `poll`, one root per controller type the image polls with | The foreground windows: the first reads, the watch, the release, `after_release` and `publish_rx` run between a latch and the next gate, and they ran too slowly from outside R0WAIT | The poll root that each `poll` instance exports (below) |
| Every `DeviceInterface` vtable entry of the USBD HAL (`ep_writev`, `ep_readv`, `ep_listen`, `ep_open`, `ep_close_all`, `ep_retire`, `set_address`, `ep0_current`, and the rest of the table) | Core calls them from the control path inside `poll`, through `DeviceInterface`'s methods | The USBD roots array, which is also the target set of those methods' calls (*Indirect calls*, below) |

The closure follows every call the roots make, through usbd (`Epr`, `Pma`, `Btable`, the
service and the poll), core's `DeviceController` and the class drivers the configuration binds,
`irq_share`, the HAL time base and the clock queries it makes, CAN1's service where it is
attached, `memcpy`, `memset` and `memmove`, and the compiler_rt helpers the compiler calls for
division and multiplication. A new callee joins the path by being called; no list names it.

*Roots section.* Every root that is not a vector table entry is a word in the section
`.ch32v_r0wait_roots`, each written from a `comptime` block as `flash.zig` exports
`ch32v_flash_driver_linked`, and each a constant in that `linksection`:

- `usbd.try_init` exports `ch32v_usbd_roots`, the array of the vtable entries and the time
  base's handler.
- `irq_share.attach` takes its slot and its service as `comptime` parameters and exports the
  service's address as `ch32v_irq_share_root_<slot>` (`_usbd`, `_can1`). A second, different
  service attached to the same slot in one image is a duplicate symbol, and the link fails.
  `attach` is the only writer of `irq_share`'s service table but `detach`, which writes null, so
  every value the handler can call through is in the section. The export is left out of host
  tests, which attach several test services to one slot.
- `poll` stays generic (`controller: anytype`, which `PolledConfigured` constrains with a
  `comptime` type check and `Polled` leaves to the application). Its body is one call to `run`, a
  `noinline` function of a type built from `@TypeOf(controller)`, and a `comptime` block that
  exports `run`'s address under a name made from that type. A generic instance is analysed once
  per controller type, so each type the image polls with exports one root, and `try_init`, which
  cannot name the controller, does not need to.

The rejected answer for `poll` is to restrict USBD to `PolledConfigured`: `Polled` is the API
that USB-only images keep (its doc comment), and the restriction would not root anything, since
`PolledConfigured`'s `poll` takes `controller: anytype` as well.

The section costs one word per root in flash. `flash.ld` keeps it with
`KEEP(*(.ch32v_r0wait_roots))` in the `.text` output section, after `*(.rodata*)`. Without that
rule `--gc-sections` would drop the words, which nothing references, and an orphan section could
land among the RAM sections and change the order that objcopy writes the binary in. The symbol
`ch32v_usbd_roots` is the marker that turns the rule on: an image without it has no
requirement, as an image without `ch32v_flash_driver_linked` has none for the flash driver. A
lost marker must not turn the rule off: an image that links the gate service
(`usbd.gate_service` in its symbol table) without `ch32v_usbd_roots` fails the check.

*Indirect calls.* The closure follows an indirect call through the function addresses it can
see: an address formed in a reached function's code (a `lui` and `addi` pair, or `auipc` and
`addi`), and a word of a constant object whose address a reached function forms, transitively
over those objects. That covers core's calls into the class drivers through tables bound at
compile time and a vtable whose address the path forms. A target stored at run time is
invisible to that scan. The scan resolves each indirect call and jump (`jalr`, `jr`, `c.jalr`,
`c.jr`; not a return) on its own, from the value in the register that feeds it. The decode
tracks, per register, an address the function forms, a word it loads from a known place in a
constant object, and a word it loads from a table or constant object at an index it does not
know, taken to stay inside that table or object as the compiler's bounds check keeps it. It
keeps only what holds on every path to the instruction: every register is dropped at each
join point inside the function (the target of a branch or jump, an entry of a switch's table,
and the instruction after an unconditional jump), and a call drops the registers the calling
convention lets its callee change. A site is resolved when that value is a function's address,
a word of a constant object holding function addresses, all of which the check walks, or a word
of a switch's table. A site resolved in a function says nothing about its other sites. Every
function on the path that makes an indirect call the scan does not resolve is on a named list in
the check, and each entry names the target set the check walks from it; an unresolved site in a
function that is not on the list fails the check. Each listed function is declared `noinline`,
which keeps its calls in one standalone function the list names. A listed function's call moved
by inlining into a caller is an unresolved site there, and fails. The check does not require a
listed name to be present: Zig emits no symbol for a function the image never calls,
`noinline` or not. The list:

- `irq_share.dispatch`, whose targets are every word of `.ch32v_r0wait_roots`: the services it
  calls through its table are all there, because `attach` put them there. `noinline` keeps its
  calls out of `irq_share.handler` and an application's vector-36 handler; the call costs one
  `jal` and one return in the gate latency.
- The methods of core's `DeviceInterface` that call through its `vtable` field: `ep_writev`,
  `ep_readv`, `ep_listen`, `ep_open`, `ep_close_all`, `set_halt`, `set_address`, `ep0_current`,
  `ep_retire` and `signal_resume`, each matched by its full name
  (`core.usb.DeviceInterface.ep_open`). A name matched in full depends on the symbol names Zig
  emits, and a build mode that clones or specialises a function changes them; the renamed
  function is then off the list, and its vtable call fails as an unlisted one. Their targets
  are the function entries of the
  USBD HAL's `vtable` constant. `try_init` exports every function field of that same constant
  into `ch32v_usbd_roots`, so every target is a root the check walks anyway: a vtable call the
  list does not see costs the placement nothing. The scan cannot see the pointer: `start`, an
  exit, stores `&vtable` into the interface at run time, and USBD's poll passes only its own
  interface. Without `noinline` the compiler inlines most of these methods into their callers in
  `DeviceController` and usbd's poll, where the load of the field and the `jalr` through it look
  like any other call through a pointer. Core calls the HAL only through
  these methods: `DeviceController` closes the endpoints through an `ep_close_all` method, not
  through the field. Each costs one call and one return per HAL call in the foreground
  windows, and on every port, since the methods are core's; there each method is also no longer
  inlined into its caller.

| Alternative for the vtable calls | Why not |
| --- | --- |
| Match the call's load pattern: the vtable pointer loaded from the interface, an entry loaded at one of `VTable`'s field offsets, then the `jalr` | Not stable. In the stock images the pointer is loaded once and kept in a register across several calls and branches, and some calls are tail calls (`jr`) far from their load, so the pattern depends on register allocation. A load at a small offset from a loaded pointer matches any call through a pointer in a struct, so a match does not show that the target is a vtable entry |
| Accept an unresolved indirect call in any function of the `core.usb.*` and `usbd.*` patterns, with the vtable's words as its targets | It accepts every function of core's USB code and of usbd, the class drivers included, so a later call through a run-time pointer anywhere there passes unseen. An application's own class driver that inlines a `DeviceInterface` method gets the vtable call in its own function, which fails, with no remedy short of a change to this design |

*What the list leaves unseen.* One transfer would pass the check without it walking its
targets: a call through a function pointer other than `vtable` made inside one of the listed
methods. The rule forbids it: the listed methods call only through `vtable`, and on the path
core's USB code, usbd and `irq_share` call or jump through no function pointer stored at run
time except in the listed functions. A new such call or jump on the path is a change to this
design.

An indirect jump through a word of a table whose words all lie inside its function (a switch's
jump table), loaded at an index the decode does not know, needs no entry.

*Exits.* The closure does not descend into a named exit, and an exit may sit anywhere. An exit is
code that runs only when no EP0 transfer can be in flight, or that ends in a panic. Each is a
function the check finds by name, declared `noinline` where the compiler could inline it; an
exit that is inlined anyway makes its callees reached, which fails the check rather than passing
it.

| Exit | Why it is off the path |
| --- | --- |
| The panic handler and what it calls | The image stops |
| The log functions and the formatting they call (`log.*`, `Io.Writer.*`, `fmt.*`, the tag-name helpers `__zig_tag_name_*`) and the image's log function | The level of a call cannot be read from the image once its formatting is inlined into the caller, so this exit holds by the log-level rule below, not by the check |
| `start` and `stop` | They run with the device detached from the bus or not yet attached, so no SETUP is in flight |
| `usb_port_set`, and through it the pin, clock and pull-up writes of `hw_port_set` | It runs only while the device is detached or attaching: in `try_init` before the first attach, in `reenumerate`'s detach interval, and in `poll` when `stop`'s detach hold expires, just after `start` |

*The log-level rule.* On the path, usbd and core's USB code log at `warn` and `err` only on
refusal and fault branches (`reenumerate`, a PMA overrun, a busy `ep_writev`, a request core
refuses), each of which ends the request in flight. Their calls at `debug`, and the example
class driver's at `info`, sit on the normal path (`set_address`, `ep_open`, `ep_listen` and
`ep_writev` log at `debug` on every call), so those calls must compile out. `std.log` decides
that at compile time: a call is kept when `std.log.logEnabled` holds for its level and scope,
which reads the scope's entry in `log_scope_levels` and otherwise the global `log_level`, and a
kept call then calls `std.options.logFn` (Zig 0.17.1 `std/log.zig`, `log` and `logEnabled`). A
scope that `log_scope_levels` does not name therefore follows the global level, which is
`.info` in the release modes and `debug` in `usb_cdc`. The rule:

1. It is skipped when `std.options.logFn` is MicroZig's `no_op_log`, the default that
   `microzig.std_options` gives: every kept call reaches an empty function. The test is a
   `comptime` compare of function values, as `panic_logs` in `core/src/microzig.zig` compares
   `logFn` with `std.log.defaultLog`; `no_op_log` becomes `pub` for it.
2. Otherwise it fails the build when `logEnabled` holds for any pair in a list of scopes, each
   with the least verbose level it logs at on the normal path, so that every more verbose level
   is off as well: `usb_dev` at `debug` (usbd), and
   the controller's `log_paths`. `DeviceController` builds `log_paths` at compile time: `usb_ctrl`
   at `debug` (its own control code), then the `log_path` of each class driver the configuration
   binds, found by walking the bound drivers as `control_out_max` walks them
   (`@typeInfo(configurations[0].RuntimeData).@"struct".field_types`) and taking each driver's
   `pub const log_path: std.log.ScopeLevel` where it declares one. Core's drivers declare
   theirs: `usb_cdc` and `usb_hid_int_driver` at `debug`, `usb_echo` at `info`. Each driver's
   `log` is made from its `log_path`'s scope, so the two cannot name different scopes.
3. It lives in the `comptime` block of `poll`'s per-type `run` (above), which knows the
   controller type under both `Polled` and `PolledConfigured`; `try_init` cannot name the
   controller under `Polled`. A controller type without `log_paths` fails the build.

The rule follows the configuration, so a scope the image does not bind is not graded. On the
stock images: `usb_cdc` sets `log_level` to `debug`, puts `usb_dev`, `usb_ctrl` and `usb_cdc` at
`info`, and binds CDC alone, so it passes; an example that sets its own `logFn` with the USB
scopes at `err` or quieter passes the same way; the other USBD examples keep `no_op_log`
through `microzig.std_options(.{})` and skip the rule. A log call on the gate service's path is a
defect whatever the levels.

Adding an exit, or a scope or level to the rule's own list, is a change to this design. An
application's own class driver joins the rule by declaring `log_path`. One that does not is not
graded: its log calls are exits the check does not see, and keeping them off its normal path, or
compiled out, is the application's part.

Not on the path: read-only data (`.rodata`, `.srodata`), the startup code, and the application's
handlers on other vectors. Read-only data is open (below); an application's handler on another
vector adds its run time to the gate latency as a critical section does, and the
[timing budget](#merged-stage-timing-budget) leaves its length to the application. The
application's code that the path does reach (its vector-36 handler under
`usbd_vector_from_application`, its `usbd_interrupt_hook`, what either calls, and a class driver
of its own that core binds) goes in the input section `.ch32v_usbd_path`, which the placed group
takes, with `linksection(".ch32v_usbd_path")` on each function, or in `.ram_text`.

##### Where it is placed: R0WAIT, not RAM

The path goes into R0WAIT flash, at the start of `.text`: after the vector table
(`microzig_flash_start`), the flash driver's marker (`.ch32v_flash_requirement`) and the flash
bench's `.ch32v_flash_near_probe`, before the catch-all. `.ram_text` stays available, and the
check accepts a function on the path that an image places there.

| Option | RAM cost | Flash cost | Fits every board | Verdict |
| --- | --- | --- | --- | --- |
| R0WAIT flash, ordered first in `.text` | None | The roots section; otherwise the same code in another order, with the alignment padding between input sections changed by the new order. It takes R0WAIT space that other code then leaves, which slows that code | Yes. On the stock layouts of the QT Py CH32V203 (CH32V203G6) and the LANA TNY (a CH32V203 x6 part), the flash region is R0WAIT, so the group is inside it wherever it links. Behind a loader the window is R0WAIT less the loader's offset | Chosen |
| `.ram_text`, copied at startup | The whole path, plus its copy in flash | The copy in `.data`'s load image | No: the path, core's control code included, is larger than a 10 KiB SRAM of the x6 parts beside the stack, the buffers and `.data` | Rejected for the whole path; allowed per function |
| `.ram_text` for the interrupt path only | The handler, `dispatch` and the gate service | Their copy | Yes | Rejected: the foreground windows need the same speed (above), and whether RAM fetches are faster than R0WAIT is unmeasured |

The placement is ordering by input-section name in `src/linker/flash.ld`, which needs one section
per function: MicroZig's `strip_unused_symbols` (on by default) sets `link_function_sections`, so
each function is in `.text.<qualified name>`. The qualified name begins with the namespace the
image's symbol table gives the function's file (`hal.irq_share` links as `irq_share.*`, core's
USB code as `core.usb.*`), so the patterns are per file, not per function. The group lists,
bracketed by `ch32v_usbd_placed_start` and `ch32v_usbd_placed_end`:

| Patterns | What the path reaches there |
| --- | --- |
| `.text.irq_share.*` | The handler, `dispatch`, `attach` and `detach` |
| `.text.usbd.*` | The service, the poll, the vtable entries, `Epr`, `Pma`, `Btable` |
| `.text.usb_detach.*`, `.text.extend.*`, `.text.gpio.*` | The detach hold's queries in `poll`; the files `hw_port_set` uses, should a call on the path reach them |
| `.text.clocks.*` | `clocks.is_ready`, which `time.get_ticks` and `time.tick_hz` call |
| `.text.time.*`, `.text.systick_deadline.*` | The time base, in either `timebase` setting |
| `.text.can.*`, `.text.can_protocol.*` | CAN1's service and what it calls (`service_events`, the `intenr` helpers, `Frame.unpack`), in an image that attaches it |
| `.text.core.usb.*` | `DeviceController` and core's class drivers |
| `.text.interrupt.*` | The critical-section helpers, where they are not inlined |
| `.text.compiler_rt.*` | `memcpy`, `memset`, `memmove` and the 64-bit arithmetic of the time base: compiler_rt's functions, the helpers the compiler calls by name (`__udivdi3` and the rest) among them, link in sections named for their file |
| `.ch32v_usbd_path`, `.ch32v_usbd_path.*` | The application's code on the path (above) |

The list is the closure of the stock USBD images (`usb_cdc`, `selftest_can`, and the
application-vector fixture with the SysTick time base) read by file, plus the files whose code
those images inline. It matches more than the path (every linked function of those files),
which costs R0WAIT space and nothing else. In an image without USBD the patterns only move the
same files' code earlier in `.text`; nothing is required of that image. The check, not this
list, decides: a function the patterns miss lies outside the group in every image, stock
layouts included, and fails there; the fix is a pattern, reviewed against this section. A USBD
image with `strip_unused_symbols` off fails the check, because its path is one `.text` section
that the patterns cannot order.

The rejected placements:

| Alternative | Why not |
| --- | --- |
| The whole image inside R0WAIT, as the flash driver requires | Behind a loader it caps every USBD image at the window, though only the path needs the speed |
| A placement list generated from the call graph of a first link, then a second link | Two links of every USBD image; the second can move the code the list was made from |
| `linksection` on each function of the path | Not possible for `std` and compiler_rt functions, and core's USB code would carry a port's section names |
| Name patterns with no check | A callee the patterns miss lands in the slow area silently: the failure this section exists to prevent |
| A check that bounds the path by `ch32v_r0wait_end` | On the stock V203 layouts R0WAIT is the whole flash region, so every image would pass whatever the patterns were, and a missed callee would show only behind a loader |

##### How the build fails

Two checks, both keyed on `ch32v_usbd_roots`:

1. **Link-time ASSERT in `flash.ld`.** In an image that defines `ch32v_usbd_roots`, the link
   fails unless the placed group ends at or before `ch32v_r0wait_end`. The comparison is in the
   controller's physical address space: `ch32v_usbd_placed_end + ch32v_flash_alias_bias <=
   ch32v_r0wait_end`, as the flash driver's ASSERT converts `ch32v_executable_end`. R0WAIT starts
   at the physical flash start, `ch32v_flash_base` (0x08000000), whatever the image's origin, so
   a loader's bytes before the image count against it. This catches a window too small for the
   group: a loader offset, a Debug image, or a group that grew.
   `ch32v_flash_bench_allow_past_r0wait` does not exempt it.
2. **Post-link call-graph check.** A host tool in the port, modelled on the ESP RAM-placement
   checker (`port/espressif/esp/tools/check_ram_placement.zig`), reads the linked ELF's symbol
   table, its code and the roots section: it decodes the direct calls (`jal`, the `auipc` and
   `jalr` pair, and their compressed forms) and the address references above, walks the closure
   from the roots, and fails naming each reached function that lies outside
   `[ch32v_usbd_placed_start, ch32v_usbd_placed_end)` and outside the `.data` output section
   (where `flash.ld` puts `.ram_text`), with the call chain that reached it. The bound is the
   group, not R0WAIT, so every stock image tests the patterns. The comparison needs no
   conversion: a function's symbol and the brackets are link addresses in the same space, the
   zero-based boot alias on the stock targets (a function at 0x5cf4 there, against a
   `ch32v_r0wait_end` of 0x08008000 on a 32 KiB part) and the physical one behind a loader. It
   also fails if a root is not the start of a function, if an indirect call is unexplained
   (above), if the image links `usbd.gate_service` without `ch32v_usbd_roots`, or if the image
   has no symbol table. It needs no relocations, so no example has to opt in to
   `link_emit_relocs`. MicroZig's default `strip = false` keeps the symbol table.

*Wiring.* The port's V20x and V30x chip targets set `patch_elf`, MicroZig's per-target hook that
`get_emitted_elf` applies to every firmware ELF, to a function that adds a Run step of the check
with the ELF as a file argument and returns the step's output file argument. The check writes a
copy of the ELF there only when it passes, so everything MicroZig builds from the ELF (the
installed ELF, the binary, the UF2) depends on the check having passed. The LPC port's
`patch_elf` (`port/nxp/lpc/build.zig`) is the prior art for the output argument; a hook that
returned the input ELF would leave nothing depending on the Run step. An image without
`ch32v_usbd_roots` and without the gate service is copied unchecked. The port exposes the check
as an artifact, so that a fixture can run it on the unpatched ELF (`fw.exe.getEmittedBin()`)
and expect a nonzero exit, as the ESP fixtures run their checker.

The ASSERT is the cheap bound in the linker's own words; the check is what keeps a new callee
out of the slow area. Neither has a bypass symbol.

##### Placement ownership

| Item | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `ch32v_usbd_roots` (new) | `usbd.try_init`'s `comptime` block | The ASSERT (defined or not), the check (its entries, which are also the targets of `DeviceInterface`'s vtable calls) | Emitted whenever USBD can start; kept by `flash.ld`'s `KEEP` rule; made from every function field of the `vtable` constant that `start` stores |
| The USBD interface's `DeviceInterface.vtable` | `usbd.start`, which stores `&vtable`; USBD's poll passes only its own interface | `DeviceInterface`'s methods, each `noinline` (the calls); the check (those methods on the indirect-call list) | Every target is a root in `ch32v_usbd_roots`, so a vtable call the check does not see costs the placement nothing; the methods call through no other function pointer (the spec rules) |
| `ch32v_irq_share_root_<slot>` (new) | `irq_share.attach`'s `comptime` block, one per slot | The check (roots, and the targets of `dispatch`'s indirect calls) | `attach` takes `comptime` arguments; a second service on one slot is a duplicate symbol |
| The poll roots (new) | `poll`'s `comptime` block, one per controller type | The check | One per generic instance |
| The `.ch32v_r0wait_roots` rule (new) | `src/linker/flash.ld`: `KEEP(*(.ch32v_r0wait_roots))` in `.text` | The linker | A missing rule drops the section, and the check then fails an image that links the gate service |
| The placement patterns, `.ch32v_usbd_path` and `ch32v_usbd_placed_start`/`_end` (new) | `src/linker/flash.ld` | The linker, the ASSERT, the check | A change is reviewed against this section |
| `.ch32v_usbd_path` contents | The application, by `linksection` | The linker | The check fails any of the application's functions on the path that is outside the group and RAM |
| `ch32v_r0wait_size` | The port's `build.zig` (the chip's R0WAIT, or a conservative bound) | `flash.ld`, the ASSERT | One value per chip, shared with the flash driver's rule |
| The indirect-call list and the exit list (new) | The check's source | The check | Adding an entry is a change to this design |
| The log-level rule (new) | The `comptime` block of `poll`'s per-type `run`; `log_paths` by `DeviceController`, `log_path` by each class driver | The compiler | Adding a scope or a level to the rule's own list is a change to this design; a core class driver without `log_path` fails core's host test |

##### Placement timing budget

| Quantity | Value | Source (document, section) | Used in |
| --- | --- | --- | --- |
| Gate latency requirement | 2.4 µs from the SETUP's ACK to the data stage's OUT token ENDP field, at the slowest HCLK USB runs at | USB 2.0 §§7.1.18.1, 8.4.1 | The rule |
| Gate latency with the path placed | Unmeasured from the latch: H17 measures it. Observed on CH32V203 from handler entry to the gate write: inside the bound with the whole path in R0WAIT, outside it with the path past R0WAIT | Observed on CH32V203 | The margin below |
| Margin | The bound less the worst latch-to-gate latency H17 records, at the slowest HCLK. The bound starts at the SETUP's ACK and the latency at the CTR_RX latch; the manual does not give the delay between the two (RM v2.5 §21.2.2 (4) says only that the SETUP is answered with an ACK and then latched), so the margin treats them as the same instant, which is unverified. It must be positive; a run with a non-positive margin fails H17 and this design returns to review | H17; unverified reference | The rule |
| R0WAIT size | 32 KiB (F6, G6, K6, C6), 64 KiB (the 64 KiB parts), 128 KiB (RB); the port uses a conservative 32 KiB on CH32V208 and CH32V30x, whose R0WAIT is unverified | CH32V203 datasheet V2.7 Table 2-1 note 1; port `build.zig` | The ASSERT |
| Fetch cost outside R0WAIT | Not stated by the manual or datasheet | Unverified | Why the rule exists |

*What is out of scope.* A data packet whose OUT token the SIE decides inside the gate latency
still merges, however fast the path is (G4); the backstop refuses that request. Placement
shortens the latency; it does not close that window. The window is an
[open question](#open-questions) of its own.

##### Placement spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| USB 2.0 §§7.1.18.1, 8.4.1; CH32V203 datasheet V2.7 Table 2-1 note 1 | In an image that starts USBD, every function reachable from the roots, outside the named exits, lies in the placed group or in `.data`'s `.ram_text`, on every layout. | "CH32V USBD placement check fails on a callee outside the placed group", "CH32V USBD placement check fails on a callee inside R0WAIT but outside the group", "CH32V USBD placement check passes the placed image" |
| CH32V203 datasheet V2.7 Table 2-1 note 1 | The placed group ends at or before `ch32v_r0wait_end`, compared in the physical address space; the link fails otherwise, with or without the flash bench opt-out. | "CH32V USBD link fails when the placed group passes R0WAIT" |
| The rule's own | Each indirect call and jump on the path is either resolved through the value that feeds it on every path to it, or made in a listed `noinline` function, walked through the target set the entry names; an unresolved one in an unlisted function fails, whatever its function's other sites resolve. `dispatch`'s targets are every word of the roots section, and only `attach` fills its table. `DeviceInterface`'s methods that call through `vtable` are the listed ones; their targets are the function entries of the `vtable` constant that `try_init` exports into `ch32v_usbd_roots` and `start` stores, and USBD's poll passes only its own interface. Core's USB code, usbd and `irq_share` call or jump through no other function pointer stored at run time on the path, and the listed methods through none but `vtable`; a new one is a change to this design. | "CH32V USBD placement check fails on an unlisted indirect call", "CH32V USBD placement check fails on an unrelated indirect call beside a resolved one", "CH32V USBD placement check fails on an unrelated indirect jump beside a switch table", "CH32V USBD placement check fails on an indirect call whose value one path does not form", "CH32V USBD placement check drops a register a call may change", "CH32V USBD placement check follows a table bound at compile time", "CH32V USBD placement check walks the roots section from dispatch", "CH32V USBD placement check accepts a vtable call in a DeviceInterface method", "CH32V USBD placement check fails on a vtable call outside the DeviceInterface methods"; the stock-image fixtures below |
| The rule's own | An image that links the gate service has the roots array; one without it fails. An image with neither carries no requirement and links as before. | "CH32V USBD placement check fails an image with the gate service and no roots", "CH32V placement check passes an image without USBD" |
| The rule's own | A USBD image whose `logFn` is not `no_op_log` compiles out the normal-path log calls of usbd, core's control code and each class driver it binds; one whose `logFn` is `no_op_log` is not graded. | The log-level fixtures (below); core's "USB DeviceController lists the log path of each bound driver" |

##### Placement host tests

The check's unit tests run under `zig build test` in `port/wch/ch32v` against synthetic ELF
fixtures: a direct call to a function outside the group, inside R0WAIT and past it; a call
through an `auipc` and `jalr` pair; a compressed call; an address formed and called indirectly;
a constant table of function addresses; a switch jump table; an unlisted indirect call; in a
function that resolves another site, an unrelated call through a run-time pointer beside a
vtable call and an unrelated jump beside a switch table (each fails); a call whose value one
path to it does not form, and one through a register a call before it may change (each fails);
`dispatch`'s indirect call with its targets in the roots section, and one with a target missing
from it; a `DeviceInterface` method's call through a pointer it loads (passes), and the same
call in a `DeviceController` function and in a usbd function, neither forming a function's
address (each fails); an exit that calls
outside the group (passes); a function in `.data` (passes); a missing symbol table; the gate
service with no roots array (fails); and an image with neither (passes). The firmware fixtures
run in `examples/wch/ch32v` beside the existing USBD declaration fixtures. A check failure is a
Run step's exit, which `Compile.expect_errors` does not see: those fixtures run the check's
artifact on the unpatched ELF with `Run.expectExitCode(1)` and `Run.expectStdErrMatch`, as the
ESP fixtures do. The link and compile failures use `Compile.expect_errors`, as the ESP layout
fixtures do:

| Fixture | Target | Expected |
| --- | --- | --- |
| A USBD image whose `usbd_interrupt_hook` is an ordinary function, in no named section | Stock QT Py CH32V203 | The check exits nonzero naming the hook: on a stock layout, where R0WAIT is the whole flash region, a function outside the group still fails |
| A USBD image whose `usbd_interrupt_hook` is placed in `.ch32v_flash_probe` past R0WAIT | The flash bench target, which sets `ch32v_flash_bench_allow_past_r0wait` | The check exits nonzero naming the hook: the bench opt-out does not bypass it |
| A USBD image on a target whose R0WAIT bound is below the placed group | A QT Py CH32V203 target with a lowered `ch32v_r0wait_size` | The link fails with the ASSERT's message |
| A USBD image with a `logFn` of its own whose `log_scope_levels` leave `usb_ctrl` at `debug` | Stock QT Py CH32V203 | The compile fails with the log-level rule's message |
| A USBD image binding CDC, with a `logFn` of its own, `log_level` at `info` and `usb_cdc` at `debug` in `log_scope_levels` | Stock QT Py CH32V203 | The compile fails with the log-level rule's message naming `usb_cdc`: a bound driver's scope is graded |
| A USBD image with `no_op_log` and `log_level` at `debug` | Stock QT Py CH32V203 | Links: the rule is skipped |
| `usb_cdc` on the QT Py CH32V203 and the LANA TNY | Stock | Links; the patched ELF exists, so the check passed. Its global `debug` level with the three bound scopes at `info` passes the log-level rule |
| `selftest_can` (USBD and CAN1) | Stock | As above, with CAN1's service a root through `attach` |
| The application-vector fixture (`usbd_gate_from_application`), with its vector-36 handler in `.ch32v_usbd_path` | Stock | As above, with the SysTick time base on the path |

##### Placement hardware test

| ID | Boards | Procedure and criterion |
| --- | --- | --- |
| H19 | QT Py CH32V203, behind a loader that moves the image start inside R0WAIT, on a PC xHCI root port with no hub | A placement ladder of one CDC ACM bench image, each rung a linker script over the same objects: nothing placed (the normal order); the interrupt path; plus usbd; plus `mem*` and compiler_rt; the whole path as this section places it. Each rung runs H18's open, write, read and close cycle on H17's probe copy, which records the latency from each EP0 latch to its gate write. A rung is graded by its gate writes past the 2.4 µs bound, not by failed opens: a data stage decided inside the gate latency merges on every rung (the residual window), so a failed open alone grades nothing. Pass: the whole-path rung records no gate write past the bound, and each rung's script fails the check of this section except the last. A partial rung with no gate write past the bound while the check rejects it means the closure is wider than the timing needs, and goes back to review. Failed opens are recorded per rung, with the latency of the latch that preceded each. |

H17's gate-latency runs use the placed image on the same loader layout, and record the margin
above.

##### What placement changes elsewhere

| Where | Change |
| --- | --- |
| `irq_share` | `attach` takes `comptime` slot and service and exports the service into the roots section; `dispatch` is `noinline`. Its callers: `usbd.start`, which attaches `gate_service`, a constant already; CAN's `set_service`, which today takes a run-time `?Service` and becomes an attach of `dispatch` for CAN1 in `init` and a detach in `detach`, while CAN2 keeps its run-time `can2_service`, since CAN2 is not on vectors 35 and 36; and the host tests, whose services are constants. |
| `irq_share` sharers | A new sharer is a root by attaching; no list names it. |
| CAN1 images | An image with USBD and CAN1 (`selftest_can`) places CAN1's service and what it calls (the `can.*` and `can_protocol.*` patterns); CAN1's foreground lands in the group too, which costs R0WAIT space, and its critical sections stay in the gate latency as the [timing budget](#merged-stage-timing-budget) says. A CAN1 image without USBD carries no requirement. |
| `usbd.zig` | `poll` forwards to a per-type `run` and exports its root; `usb_port_set`, `start` and `stop` are `noinline`; `try_init` exports the roots array; `run`'s `comptime` block holds the log-level rule. |
| `core/src/microzig.zig` | `no_op_log` is `pub`, for the log-level rule's compare. |
| Core's USB code | `DeviceInterface`'s methods that call through `vtable` are `noinline`, and a new `ep_close_all` method takes `DeviceController`'s call through the field, so every call into the HAL is a call of one of those methods; on every port each HAL call gains one call and return, and each method is no longer inlined into its caller. `DeviceController` exposes `log_paths`; `CDC`, `HID` and `EchoExample` declare `log_path` and make their `log` from it; a host test, "USB DeviceController lists the log path of each bound driver", checks that each of the three declares it and that a controller binding CDC lists `usb_ctrl` and `usb_cdc`. |
| `flash.ld` | The placed group and its brackets in `.text` after `.ch32v_flash_near_probe`; the `.ch32v_r0wait_roots` `KEEP` rule after `*(.rodata*)`; the ASSERT. |
| The port's `build.zig` | The check as a host executable and an exposed artifact; `patch_elf` on the V20x and V30x targets. |
| Examples | `usbd_gate_from_application` puts its vector-36 handler in `.ch32v_usbd_path`. A USBD example built in Debug with a `logFn` of its own sets `usb_dev`, `usb_ctrl` and its bound drivers' scopes below their `log_path` levels. A Debug build of `usb_cdc` does not fit the QT Py CH32V203's flash, so a Debug USBD image exists only on a larger part or the flash bench target. |
| Images near their flash limit | No byte is added beyond the roots section and the alignment padding that the new order changes. On a layout where R0WAIT is smaller than the flash region (a loader layout, the flash bench target, CH32V208 and CH32V30x under the conservative bound), code that followed the path before now lands later and may run from the slow area. |
| Loader layouts | The window is R0WAIT less the loader's offset; a USBD image whose placed group does not fit fails to link. No loader target is in the tree yet; the rule applies to one when it lands. |
| The flash driver's rule | Unchanged. An image that links the flash driver already has the whole image inside R0WAIT, so the ASSERT holds there; the check still runs, since it bounds the group. The flash bench target's opt-out exempts that rule and not this one. |
| CH32V208 and CH32V30x | `hal.usbd` is available there and no board selects it; the conservative 32 KiB bound applies until the port records each part's R0WAIT. |
| Other USB drivers | USBFS and USBHS images carry no requirement; the patterns only reorder core's USB code in them. |

##### Placement prior art

- The bench placement scripts for H19's ladder: linker scripts that order the same patterns
  first in `.text` and push the rest past R0WAIT, and a call-graph walk over the linked image's
  direct calls from `irq_share.handler`. The patterns and the walk are reused; the push past
  R0WAIT is bench-only, and the walk gains the address references, the roots section, the exits
  and the indirect-call list.
- The flash driver's whole-image rule in the same `flash.ld`
  ([ch32v-peripherals.md](ch32v-peripherals.md), Flash): a marker symbol from a `comptime` block,
  kept by a `KEEP` rule, and a link-time ASSERT on `ch32v_r0wait_end`. Reused: the marker
  pattern, the `KEEP` rule, the bound and the alias bias. Different: this rule bounds a group,
  not the image, and neither of its checks honors the bench opt-out.
- The ESP RAM-placement checker ([esp-ram-placement.md](esp-ram-placement.md)): a post-link walk
  of the call graph from named roots, where a missing root fails, anything unexplained fails, and
  an exception is a named exit whose addition is a design change. Reused: those rules, and its
  fixtures' Run-step form. Different: it reads relocations, which each image opts in to with
  `link_emit_relocs`, and runs for the images on a list; this check decodes the code so that it
  needs no opt-in, and runs through `patch_elf` for every image on the parts.
- The LPC port's `patch_elf` (`port/nxp/lpc/build.zig`): a Run step that takes the ELF as a file
  argument and returns its output file argument. Reused as the wiring.
- TinyUSB 0.21.0 `dcd_stm32_fsdev.c` gates EP0 in the interrupt handler as this design does,
  places nothing, and has the same residual window; its PR #3648 confirms S3 ("all out data
  packets are acked even before the transfer is launched"). WCH's EVT USBD examples (V2.5) do not
  gate.

##### Placement hypotheses

- **P1.** The foreground windows between a latch and the next gate (the first reads, the watch,
  the release, `after_release`, `publish_rx`) shrink with the foreground's fetch speed, so the
  foreground half of the path needs R0WAIT as the interrupt half does. Observed on CH32V203: the
  ladder's partial rungs failed. Not separated from the residual window: the rung with everything
  but core's USB code and the time base failed on a merge inside that window. Those two groups
  stay placed, since ordering them costs no bytes; H19's grading by gate writes past the bound
  separates the two causes.
- **P2.** Read-only data in the slow area (the path's switch tables and constants) does not
  break the gate. Observed on CH32V203: the whole-path rung passed with `.rodata` past R0WAIT.
  Untested at other HCLKs. Read-only data cannot be attributed to the path by name: Zig names the
  constants it emits (`__anon_*`), not the functions that use them, so if P2 fails the remedy is
  all of `.rodata` early in R0WAIT, measured first.

### EP0 stale-arm phases

| Phase | Core action | Port action | Transition |
| --- | --- | --- | --- |
| Await SETUP | No request or pending address. | Keep the SETUP path receptive and withhold data and status. | Poll enters after init, reset or retirement and leaves on capture. |
| SETUP pending or dispatching | Abandon the previous transfer. Dispatch one intact, current snapshot and decide whether to accept it. | Invalidate both old directions and their completions. Hold data/status closed through capture and dispatch. | SIE reception enters or replaces this phase. Core's decision selects data, status or refusal. Poll binds that decision to the capture. |
| IN data | Cap by `wLength`, advance only on this request's completion, and request a terminating ZLP when needed. | Publish only this request's IN packet. Track control-read status separately from an OUT data listen. | Core enters on accepting a read. Matching completions advance the data stage to status, and an accepted status OUT ends the read. |
| OUT data | Listen for one packet at a time, assemble or discard it, and validate before authorizing status. | Accept only for a current listen. Present a matching completion once. | Core enters on accepting a write. Matching OUT completions advance it. Core selects status or refusal after the data stage. |
| Status or status retry | Approve the status of the accepted request. Apply a pending address only on matching status IN completion. | Serve the agreed status direction. A control-read status retry belongs to this request only and delivers no second completion. | Core authorizes status. Port retires on completion, keeping only any applicable same-request retry until replacement or reset. |
| Refused or retiring | Drop packet state and uncommitted address. | Withhold data/status, or STALL the current refused request. Drain obsolete completions. | Core refusal, port failure, or SIE reset/detach enters. Poll leaves after retirement or on the next SETUP. |

A replacement SETUP can interrupt every phase. Reset and detach invalidate the entire
control state, including permission to accept a status retry.

### EP0 stale-arm ownership

| State | Owner | Handoff |
| --- | --- | --- |
| SETUP latch and capture storage | SIE produces, poll consumes | Copy an intact eight-byte snapshot under a documented hold where available. Otherwise check for replacement and discard a snapshot whose provenance is uncertain. Acknowledge only the consumed event. |
| Current request, acceptance, and phase | Port poll owns the captured request and its hardware arm; core owns the accept decision and protocol progress | Bind the callback and any arm to the capture. Poll rechecks before dispatch and reconciles replacement before another request can use EP0. |
| IN bytes, OUT capacity, and response registers | Port until publication, SIE until completion or confirmed withdrawal | Prepare bytes, capacity and PID before exposing the response. A superseded DMA copy retains storage until END or documented abort. A shared SETUP/data buffer needs protection during CPU copies even when the response is NAK. |
| OUT data and completion | SIE owns capture storage until the port establishes a stable snapshot; the port owns that snapshot through the core read | Capture the length and all bytes from the same completion before giving core a one-shot read. Recheck before and after the read and discard it on replacement even if the snapshot is stable. On WCH the snapshot is port RAM copied under the controller's hold and handed over only after the [post-copy guard](#wch-control-write-guard); the hold lasts through core's answer. |
| Address and flash-reboot decision | Core owns pending address; RP port owns its flash-reboot decision | Poll consumes proven status IN once. The completion-only entry point can apply A's address before B dispatch. RP cancels reboot on a visible replacement. Ambiguous or reset/detach-invalidated decisions are discarded. |

### EP0 events × phases

| Event | Await SETUP | Pending or dispatching | IN data | OUT data | Status or retry | Refused or retiring | Cleared |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SETUP | Capture. | Replace the snapshot or invalidate the in-progress decision. | Withdraw IN and any status OUT. | Withdraw the listen and discard unread bytes. | Apply a status IN address commit only if proven to precede SETUP. Retire both arms, retry permission and ambiguous effects. | Start a new capture and recover from STALL. | Poll consumes the captured event using the port sequence below. A later reception stays pending. |
| EP0 IN completion | Drop. | Before dispatch, apply only a proven earlier status IN address commit. | Advance matching data or terminating ZLP only while current. | Drop. | Use the completion-only entry point for proven status IN. | Drop. | Before either callback or rearm. If ownership has yet to return, defer until it does. |
| EP0 OUT completion | Drop stray data. | Retire older completion. | Only an authorized control-read status may end the read. | Deliver the matching listen once after a clean post-copy check, filtering retries by PID. A failed check retires the request with no STALL reaching the host: WCH writes none, and Nordic's requested STALL is withheld by the latched replacement or reset. | Consume status OUT or acknowledge its same-request retry without another callback. | Drop. | After protecting the bytes and before rearm. Poll owns the completion latch. |
| DMA END or abort done | Reclaim retired storage. | Reclaim storage before reuse. | Load completion can expose IN only for its owner. | A copy END alone authorizes no OUT response. | Reclaim storage for the matching action. | Reclaim storage and drop packet state. | Clear stale END/done before starting the next operation and consume its own completion. |
| Replacement latched during snapshot, callback or publication | Capture on resample. | Cancel old dispatch if it has yet to run, otherwise cancel its answer. | Veto continuation or withdraw under the port's hold. | Veto delivery or rearm and protect the new capture. A replacement seen by the post-copy check retires the capture; one the check cannot see is the WCH residual edge. | Veto new arms, ambiguous address commits and reboot. Permit only the proven earlier address commit. | Leave replacement pending. | Next poll reconciliation owns the latch. |
| Reset or detach | Reset restores address zero. Detach releases the controller. | Invalidate the capture. | Abort and discard. | Abort and discard. | Cancel status, retry and pending address/reboot. | Finish retirement. | Reset/detach retires EP0 before any packet callback can run. A SETUP latched when poll handles the reset is cleared undispatched with it; one that latches after that clear is kept for the next pass ([a SETUP latched together with a bus reset](#enforcement-in-the-ports)). Explicit RP teardown has the separate flash-status rule in the entry points. |
| Buffer overrun (PMA PMAOVR, USBFS/USBHS FIFO_OV) | No effect. | Retire the capture; STALL if the request is owned. | Retire with STALL. | Retire with STALL. | Retire with STALL. | No effect. | Handled before any co-latched completion in the same poll, so that completion finds EP0 retired. PMA ERR keeps its existing handling. |
| Suspend, resume or SOF | No EP0 authorization. | Preserve the capture subject to replacement. | Preserve ownership. | Preserve ownership. | Preserve ownership. | Continue retirement when hardware is accessible. | Existing bus-event path. Resume callbacks can run before an EP0 callback, so recheck currentness after them. |

### EP0 entry points × phases

| Call | Await SETUP | Pending or dispatching | IN data | OUT data | Status or retry | Refused or retiring |
| --- | --- | --- | --- | --- | --- | --- |
| Port `poll` / core `on_setup_req` | Poll captures. | Dispatch the current snapshot once, then act on acceptance. | Poll reconciles replacement before advancing. | Same check before delivery. | Poll checks ownership before committing. | Poll retires, or captures the next SETUP. |
| `ep_writev(.ep0)` / `ep_ack(.ep0)` | Refuse. | Run only as an accepted dispatch decision. | Send the next packet or terminating ZLP. | Status IN only after core accepts final data. | Run only for authorized status IN, a control write's or a no-data request's, at DATA1 written in the arm (WCH); do not queue a second status. PMA arms it only after releasing the request's hold. | Refuse. |
| `ep_listen(.ep0)` / local OUT arm | Refuse ordinary OUT. | Run only for accepted OUT data or authorized read status. | Arm only the current read's status OUT as permitted by phase. | Run for the next authorized packet, writing its expected DATA PID in the arm (WCH). PMA records a listen made under the hold and publishes it after the release. | Run only for authorized status OUT or its retry, at DATA1 written in the arm (WCH). | Refuse. |
| `ep_readv(.ep0)` / core `on_buffer` | No packet. | Drop older data completions and return no packet. | Advance current IN data, or retire on valid status OUT. No OUT data is returned. | Read and deliver the matching OUT once if current after the copy. WCH returns the guarded snapshot once and zero after it. | Consume matching status OUT locally. Status IN uses the separate entry point. | Drop completions and return no packet. |
| `on_ep0_status_in` | No request effect. | Before B dispatch, commit A's address only on proven earlier status IN. | No request effect. | No request effect. | Commit on proven matching status IN. No follow-on EP0 arm. | Drop ambiguous or reset/detach-invalidated effects. |
| RP flash reset | No request effect. | Record a decision for the current request. | No request effect. | No request effect. | Reboot only on matching status IN with no observed replacement. | Cancel pending reboot. |
| Port bus reset | Restore address zero and clear control state. | Restore address zero and drop the capture. | Restore address zero and withdraw IN. | Restore address zero and drop the packet. | Restore address zero and cancel even a pending status decision. | Restore address zero and finish retirement. |
| Port teardown / detach | Retire and release the controller. | Drop the capture and cancel dispatch or its answer. | Withdraw IN and retire. | Withdraw OUT and retire. | RP `deinit` first consumes a proven still-current flash status completion, otherwise cancels it. Retire all remaining transfer state. | Finish retirement. |
| EP0 STALL/recovery | No STALL. | STALL only a current refusal. | STALL only a current failure. | STALL only a current failure. | STALL only a current failure. | Recover on the next SETUP or reset. |
| Init / bus reset | Leave both directions NAK (RP: OUT unarmed), SETUP receptive. | Retire the capture; both directions NAK. | Retire; both directions NAK. | Retire; both directions NAK. | Retire, including a saved or retry response. | Finish retirement; both directions NAK. |
| `ep_open(.ep0)` | Configure EP0 at NAK, DATA0; no ordinary OUT arm. | Refused while a request owns EP0: it would rewrite that request's responses (PMA configures EP0 only on its first open, which precedes any request). | Refused. | Refused. | Refused. | Configure at NAK once the request is retired. |
| Data-endpoint I/O, halt and configuration endpoint changes | Existing endpoint rules. | Configuration may retire data endpoints; it must preserve EP0's interlock and pending SETUP. | Existing endpoint rules. | Existing endpoint rules. | Existing endpoint rules. | Existing endpoint rules. |

### Enforcement in the ports

Idle means no ordinary OUT arm in init, EP0 open, bus reset, or after status IN.
Use NAK or the controller's unarmed response, with the SETUP path enabled. Reset
retires the old capture, both arms and any saved response before releasing any
hardware hold. Open is endpoint configuration, not permission to receive ordinary
OUT. Where the documented behavior is incomplete, the per-port hardware cases below
check SETUP reception with ordinary OUT closed.

The port's raw `set_address` write serves two transitions. Bus reset
unconditionally restores zero before the core reset callback, independent of
status or any pending request. A normal address change uses the completion-only
entry point. RP `Polled.poll`, PMA `Polled.poll`/`on_bus_reset_local`, and
USBFS/USBHS `Polled.poll` already write zero on reset. Retire the old EP0 state
before processing co-latched packet events. Nordic handles SET_ADDRESS in
hardware and resets core's state on bus reset (nRF52840 PS v1.11 §§6.35.6, 6.35.9).

**A SETUP latched together with a bus reset.** Every port follows one rule: once poll has
seen a bus reset event, it clears the SETUP latch it finds, undispatched, before any
dispatch (in the reset branch, or on RP in the SETUP branch that finds the reset latched),
and a SETUP that latches after that clear is kept and served by the next pass. No port
relies on the hardware's reset to clear the latch. No SETUP crosses the
bus while the host drives reset (USB 2.0 §7.1.7.5), so a SETUP that latches after poll has
seen the reset event was sent after the reset. One latched before poll looked can have
been sent on either side of the reset when poll runs late, and no port can tell which:

- Nordic: the PS records no order between EVENTS_USBRESET and EVENTS_EP0SETUP (the event
  registers are separate flags, "Registers"); the SETUP registers hold the last SETUP's
  bytes with nothing that dates them ("Control transfers"); EVENTCAUSE reports ISOOUTCRC,
  SUSPEND, RESUME, USBWUALLOWED and READY, none of them about a reset or a SETUP
  ("Registers", EVENTCAUSE; the same fields in the MDK's `nrf52840.svd`). USBADDR does not
  date the latch either: the reset sets it to 0 ("USB reset") and the peripheral's own
  SET_ADDRESS sets it, but no source orders that clearing against EVENTS_USBRESET (the SVD
  gives USBADDR only as read-only with reset value 0), so a non-zero USBADDR read with the
  reset latched can be a pre-reset address not yet cleared. These are the USBD chapter of
  the nRF52840 PS read on Nordic's web page
  ([nRF52840 PS, USBD](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/usbd.html)),
  cited by section title: the web page shows no section numbers, Nordic states that its
  HTML rendition corresponds to the latest version only, and the bundle's
  [revision history](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/rev_history.html)
  lists that as v1.11 (October 2024). Its "USB reset" and "Control transfers" sections are
  §§6.35.6 and 6.35.9 of the v1.11 PDF cited elsewhere in this document.
- The others likewise latch the two in separate flags with no order: RP SIE_STATUS
  BUS_RESET and SETUP_REC, PMA ISTR RESET and EPR0 CTR_RX, USBFS/USBHS INT_FG BUS_RST beside
  TRANSFER or SETUP_ACT, SAMD21 INTFLAG.EORST and EPINTFLAG0.RXSTP.

Dispatching a SETUP sent before the reset after it would be harmful: the host abandoned
that request with the reset, and its effects would put the device in a state the host does
not know of. A SET_CONFIGURATION would leave the device configured, with its endpoints
open, while the host holds it in the Default state the reset entered (USB 2.0 §9.1.1.3);
on Nordic a SET_ADDRESS would move core's state to Address while the peripheral's USBADDR
is 0 again. It also breaks the stale-arm rule above: reset invalidates the whole control
state, and the old request's answer would be published after it. Discarding it costs
nothing. Discarding a SETUP sent after the reset costs that request the host's software
timeout, the cost of an [acknowledged SETUP that is dropped](#ep0-stale-arm-timing-budget),
and it can happen only when poll's gap across the reset exceeds that controller's bound in
the [poll-gap row of the timing budget](#ep0-stale-arm-timing-budget): TDRST plus TRSTRCY,
20 ms, less the longest delay allowed between the start of reset signalling and the
controller's reset event (by its manual, or by USB 2.0 where the manual is silent), which gives 20 ms on PMA and 10 ms on every other port. A poll that
keeps within its controller's bound sees the reset event before any post-reset SETUP can
arrive, so within it the discard drops only SETUPs sent before the reset, and the rule
chooses it; past it the port cannot tell the two cases apart, and the loss that costs a
timeout is preferred to the dispatch that leaves the device in a state the host does not
know of.

How each port applies it:

| Port | Reset acknowledgement and the SETUP latched before it | A SETUP latched after it |
| --- | --- | --- |
| Nordic | The reset branch clears EVENTS_EP0SETUP and EVENTS_EP0DATADONE, then EVENTS_USBRESET, then runs `reset()`, which no longer clears EVENTS_EP0SETUP when called from the reset branch. Today the branch clears EVENTS_USBRESET first and `reset()` clears EVENTS_EP0SETUP after it (`usbd.zig:USBD.reset`), which also drops a SETUP that latches between the two writes. | Stays latched through `reset()` and `on_bus_reset`, and the next poll's SETUP branch dispatches it. |
| RP2xxx | The SETUP branch acknowledges SETUP_REC, copies, and finds BUS_RESET latched (`ep0_superseded`), so it leaves the SETUP undispatched; the reset branch runs last in the same poll (as today). A second SETUP that latches onto the sampled SETUP_REC before its acknowledgement is erased with it, as on USBHS. Within RP's poll-gap bound that SETUP can only be one sent before the reset, which the rule discards anyway; past the bound it can be the host's first SETUP after the reset, and since the controller acknowledged it, that request fails at the host's software timeout ([an acknowledged SETUP that is dropped](#ep0-stale-arm-timing-budget)). | SETUP_REC latches again after its acknowledgement and the next poll dispatches it. |
| WCH PMA | The reset branch clears EP0's CTR_RX and CTR_TX itself: the first write of `Epr.configure(0, …)` in `on_bus_reset_local` writes both CTR bits as 0, where today it writes them as 1, which leaves them as they are (`usbd.zig:Epr.configure`). Each data endpoint's EPR gets one write from a fresh read that clears both CTR bits and sets STAT_TX and STAT_RX to DISABLED, where today `on_bus_reset_local` leaves them to the hardware reset. The CTR loop that runs after the reset branch in the same poll reads ISTR and EPR afresh (`handle_ctr`), so it finds no latch from before the clear, although the ISTR snapshot it was entered from had CTR set. The design does not rely on the RESET description in RM v2.2 §21.3.2, which says both that "all configuration registers are not reset unless they are cleared by the application" and that "the device's address and endpoint registers are reset by a USB reset", nor on the statement in §21.2.2 ("USB reset") that the module answers no packet until EF is set again. Within PMA's poll-gap bound no post-reset SETUP latches before the clear. | Received after the clear and served by the CTR branch. |
| WCH USBFS | The reset branch acknowledges BUS_RST and releases only the TRANSFER sampled with it, undispatched (as today). | Reported by its own TRANSFER, which latches after the release. |
| WCH USBHS | The reset branch clears BUS_RST and the SETUP_ACT sampled with it (as today). A second SETUP that latches between the sample and that clear, onto a SETUP_ACT already sampled, is erased with it (one sticky bit holds both). As on RP, within USBHS's poll-gap bound that SETUP can only be one sent before the reset; past the bound it can be the host's first SETUP after the reset, and that request fails at the host's software timeout ([an acknowledged SETUP that is dropped](#ep0-stale-arm-timing-budget)). | Kept: a SETUP accepted during the reset callback is dispatched by the next pass (as today). |
| SAMD21 | The reset branch clears EORST first, then every endpoint flag, RXSTP included, and then withdraws EP0's arms. EORST comes at the end of the reset (DS40001882L §32.6.2.4), so within the 10 ms bound no SETUP sent after it is among them. | Stays latched through `on_bus_reset`, and the next pass dispatches it. The controller takes no other SETUP while RXSTP is set. |

RP `Polled.deinit` runs after polling stops and before detaching. Only the
current USBCTRL owner calls `finish_latched_flash_reset`. Consume the flash
decision only if it is armed, BUFF_STATUS identifies the matching completion,
AVAILABLE has cleared, and no competing SETUP or bus reset is visible. Otherwise
cancel it and continue detaching. Teardown never dispatches a packet callback or
commits a pending software address. RP's checks use the buffer and event
ownership described below. The WCH polled adapters have no corresponding
flash-completion action on reset or retirement.

Use the normal status completion when it is still current and the port observed
its matching handshake. Once replacement is visible, require a recorded ordering
proof, such as a USBFS status IN completion reported by its TRANSFER before the
replacement's own TRANSFER is reported. This depends on the USBFS qualification
below. The RP SETUP_REC/BUFF_STATUS pair, PMA SETUP/CTR_TX pair, USBHS
SETUP_ACT/TRANSFER pair and Nordic EP0SETUP/EP0DATADONE pair give no such proof
by themselves (see the register references below). In particular, none
authorizes interpreting an old terminating data ZLP as status IN.

The six consumers are RP2xxx, WCH USBD, WCH USBFS, WCH USBHS, Nordic USBD and SAMD21.
STM32F103 uses its own `EP_Control`/ISR stack and ESP USB-Serial-JTAG supplies fixed
FIFO I/O. Neither calls core's `DeviceController`.

**RP2xxx.** `ep_writev` publishes IN AVAILABLE for data, status and the completion-driven
terminating ZLP. On reads it also calls `ep_listen` for status OUT, which publishes OUT
AVAILABLE. EP0 OUT stays unarmed whenever no transfer needs it: init, EP0 open, bus reset
and the end of a transfer leave OUT AVAILABLE clear, and only a current request's
`ep_listen` arms it. `ep_open(.ep0)` is refused while a request owns EP0. Every SETUP and
bus reset advances an EP0 generation (`Polled.ep0_generation`). An EP0 arm records the
generation it was published for. Every EP0 OUT completion of an arm published for an older
transfer than the current SETUP goes through one decision (`stale_ep0_out_harmless`),
wherever it is seen: co-latched with SETUP_REC and found by the SETUP branch, landing after
that branch and found by `ep_listen` before it arms, or reaching the `BUFF_STATUS` loop.
Such a completion is never delivered and never produces status. It is harmless only when
it cannot be the current transfer's data: no current request is a control write
(host-to-device with wLength > 0), or it is a zero-length packet on an arm that was a
control read's status arm. Then it is dropped and the current request goes on; a
zero-length status completion of A co-latched with SETUP B is this normal case. In every
other case the current control write fails with STALL (before dispatch when the SETUP
branch finds it), and the next SETUP recovers. The first OUT arm of a transfer is
published as DATA1 whatever an older arm left in the register. A completion found by the
reset branch has no transfer to fail. `BUFF_STATUS` is set before AVAILABLE clears, so a
completion bit alone does not prove buffer ownership, and the poll-entry snapshot is
rechecked against the live register; read after a clear AVAILABLE, `BUFF_STATUS` shows
every completion of that buffer (RP2040 Datasheet §§4.1.2.8.2–3, 4.1.4 and RP2350
Datasheet §§12.7.3.8.2–3, 12.7.5).

EP_ABORT is used only for EP0 IN. On RP2040 B2 and RP2350, the SETUP branch and the reset
branch withdraw EP0 IN under `EP_ABORT`/`EP_ABORT_DONE`, and `ep_writev` stages bytes and
metadata, publishes AVAILABLE under the abort hold, and rechecks SETUP and reset before
and after release, withdrawing on a veto. EP_ABORT is never held on an armed EP0 OUT: an
ACK from an arm published before the SETUP cannot be revoked on this peripheral, and
EP_ABORT on an armed OUT buffer ACKs the host's packet and discards it with DATA_SEQ_ERROR
(observed on RP2040 B2; not described in RP2040 Datasheet Table 429). An idle OUT buffer
is taken back and its completion dropped; an armed one is left to the hardware, and its
completion is decided as above. If a new control write listens while the old arm still
holds the buffer, that write fails with STALL rather than arming over it. Every EP0 STALL,
a refusal after `on_setup_req` or after a data packet included, takes one path
(`fail_ep0`): EP0 IN is stalled at once through EP_STALL_ARM, and EP0 OUT only once no OUT
buffer is AVAILABLE; behind an arm still AVAILABLE the OUT stall waits until that arm's
completion is retired, and is dropped if a SETUP or reset has ended the request by then.
No code writes STALL or EP_ABORT to an AVAILABLE EP0 OUT buffer. An EP0 STALL needs both the buffer-control STALL bit and its
EP_STALL_ARM bit, which SETUP clears (RP2040 Datasheet §4.1.2.8.1 and Table 431; RP2350
Datasheet §12.7.3.8.1 and Table 1319), so the next SETUP recovers. B0/B1 lack reliable
buffer withdrawal by EP_ABORT (RP2040-E2), so they publish IN with the rechecks only and
follow the same generation rule for OUT. SETUP_REC is acknowledged before the two-word
snapshot is read, and a SETUP or reset that latches during the copy leaves the request
undispatched for the next poll. For OUT, the matching completion must have FULL set and a
length within the listen, or the transfer fails with STALL in both directions; the port
copies the packet from EP0 DPRAM into RAM, rechecks currentness after the copy, and gives
core that RAM snapshot for one `ep_readv`. A replacement during the copy invalidates
delivery. A status IN completion still current calls `on_ep0_status_in`, which commits a
pending address once. The flash-status completion guard is kept and applied before any
reboot. (RP2040 Datasheet §§4.1.2.7.4, 4.1.2.8.1–3, 4.1.4 and Appendix B.5.1 RP2040-E2;
RP2350 Datasheet §§12.7.3.7.4, 12.7.3.8.1–3, 12.7.5.)

This contains a detected race rather than enforcing the rule. SETUP has dedicated DPRAM
and clears EP0 stall arming, but the documented SETUP sequence does not clear AVAILABLE
or assert EP_ABORT. An already visible arm can outlive SETUP until software acquires the
hold, and for OUT there is no hold at all: an arm published before the SETUP can ACK
B's first OUT packet, and software can only refuse to deliver it. A SETUP can also occur
across release, after the final clear sample, or before SETUP_REC becomes visible. No
documented EP0 gate couples receipt and buffer validity, or gives a bounded withdrawal
before the next token. There is no sound strict mechanism for this peripheral in the
cited sections. H13 checks that SETUP still reaches the dedicated buffer with OUT
unarmed. ([RP2040 Datasheet](https://datasheets.raspberrypi.com/rp2040/rp2040-datasheet.pdf),
[RP2350 Datasheet](https://datasheets.raspberrypi.com/rp2350/rp2350-datasheet.pdf))

**SAMD21.** A SETUP clears BK1RDY and STALLRQ and sets BK0RDY (DS40001882L §32.6.2.6), which withdraws every arm
that is in place when it arrives. An arm written just after it is taken back in time: with interrupts masked, the
driver looks for a newer SETUP, arms, waits until the flag of a SETUP that came before the arm must show, looks again
and withdraws the arm if there is one. The host's next token ends later than that, so this enforces the rule
([Arms of EP0](samd21-usb.md#arms-of-ep0)).

**WCH USBD (PMA).** SETUP automatically makes both directions NAK and forces DATA1.
That retires an arm already visible before SETUP. Idle is TX/RX NAK: init, bus reset
and the first EP0 open no longer set RX VALID, and `handle_in` no longer rearms RX
VALID after the callback. The port copies SETUP from PMA while its CTR_RX is held, which
keeps another SETUP out of the shared slot: the manual says another SETUP while that SETUP's
CTR_RX remains set is discarded without a handshake, for the host to send again (§21.2.2). The
hold does not keep out a data OUT. On the CH32V203 an OUT at STAT_RX NAK under the hold is
acknowledged and written into the slot, so the copy follows
[WCH PMA SETUP slot against a merged data stage](#wch-pma-setup-slot-against-a-merged-data-stage),
and the comment in `handle_setup` that calls the slot stable changes with it. The
host controller sends it at most three times before it retires the transfer (USB 2.0
§10.2.6; the PMA retry paragraph in [WCH control-write guard](#wch-control-write-guard)).
Under the hold the port
clears a CTR_TX left from the previous request, repeats NAK in both directions,
dispatches, and either publishes STALL or copies a read's first IN packet into the slot. It
then releases the hold with a CTR_RX-only write-zero clear, preserving CTR_TX; a read's first
IN packet and a status IN are armed only after that release. No combined write releases CTR_RX
and makes RX VALID: the manual defines the EPR write bits but gives no priority rule
for a SETUP arriving on such a write. A control read's status OUT is armed after the
release by a separate RX VALID write at DTOG_RX DATA1, checked before and after; a SETUP
latched across it returns RX to NAK, retires the read and is answered with STALL, not
dispatched (the RX arm row of the [WCH control-write guard](#wch-control-write-guard)).
Every EPR write computes its toggle-on-write
STAT/DTOG mask from a fresh read and writes one to the CTR bit it does not mean to
clear; a SETUP that changes EPR between that read and a publishing write is caught by
the check after the write. A write that moves a field away from VALID follows the settle
rule of [WCH PMA endpoint status writes](#wch-pma-endpoint-status-writes), because an IN
or OUT completion can also change STAT between the read and the write.

The release clear can itself consume a SETUP that arrived just before it: the
write-zero takes B's only latch, and B cannot be reconstructed from the slot. The port
detects that after a data packet's clear when the SETUP bit reads set without CTR_RX
(the SETUP bit follows the last reception, §21.3.6), retires the transfer and detaches
for 20 ms (`reenumerate`) so the host enumerates afresh; its bus reset reconfigures EP0. No
IN is published under a hold (**Release before an IN** in the
[merged-stage decision](#merged-stage-decision)), so no SETUP that follows an IN can reach a
held CTR_RX, and no TX field is read for one. A lost latch after a hold that published NAK
changes nothing the port can see, and that request times out at the host. A control
write's data stage is served under the [WCH control-write guard](#wch-control-write-guard):
`ep_listen(.ep0)` arms RX VALID at the expected DTOG_RX after the hold is released, each
data packet is copied from the slot while its CTR_RX is held and delivered only after the
post-copy check, and core's answer is published before the release, but for an IN,
which is armed just after it (**Release before an IN** in the
[merged-stage decision](#merged-stage-decision)). The manual documents
no hold for an ordinary OUT's CTR_RX, so this hold rests on the bench observation and the
guard contains what it leaves. A reply chunk written outside the hold, from an IN completion,
shares the PMA slot with SETUP: if a SETUP latches across that write, the port returns
TX to NAK, retires the read and STALLs that SETUP instead of dispatching bytes the
chunk may have overwritten. A PMA overrun (PMAOVR) is handled before the CTR loop and
retires an owned transfer with STALL. A SETUP bit on a data endpoint is ignored. There
is no PMA allocation increase: the 64-byte BTABLE reservation, single 64-byte EP0 slot
and 512-byte allocator ceiling are retained, so the 464-byte two-CDC plus 64-byte
interrupt IN layout still fits. (CH32FV2x_V3x RM v2.2 and v2.5 §§21.2.2, 21.3.6–10;
`usbd.zig:Pma`, `Btable`, `pma_alloc`.)

The CTR_RX hold protects the snapshot and the copy of the initial IN packet while held. No
general hold is documented for rearming from an IN completion after CTR_RX has been
released. A recheck and return to NAK cannot undo a transaction that took VALID. No
sound strict mechanism is established for the full transfer. The EPTYPE paragraph in
§21.3.6 also describes no response for SETUP while NAK, whereas the control-transfer
sequence in §21.2.2 describes SETUP reception independent of STAT_RX except for the
held CTR_RX case. H14 establishes SETUP reception with RX NAK and the ordering of the
CTR_RX clear against a new SETUP, and qualifies the control-write guard; the
re-enumeration on a possibly swallowed latch stays. If SETUP reception with RX NAK fails,
a SETUP-receptive setting that keeps ordinary OUT closed is still open. ([WCH reference manual](https://www.wch-ic.com/downloads/CH32FV2x_V3xRM_PDF.html))

**WCH USBFS.** Use `INT_BUSY` and the unacknowledged `TRANSFER` as the interlock for
data and status tokens. A SETUP is reported as a TRANSFER with SETUP token. The busy
response masks the transfers that follow until W1C, regardless of the stored TX/RX
responses (§23.2.1.1). It does not keep a new SETUP out: on the CH32V307 bench a SETUP
sent during a held bulk TRANSFER was accepted and DMA-wrote the shared EP0 buffer during the
hold, and was reported by its own TRANSFER after the W1C. One sent during a held SETUP
TRANSFER DMA-wrote the buffer too, and no TRANSFER of its own followed (the USBFS SETUP copy
in [WCH control-write guard](#wch-control-write-guard)). Keep the hold through copying
the SETUP out of the shared EP0 DMA area (with the second sample of the
[WCH control-write guard](#wch-control-write-guard)), retiring old TX/RX state, core
dispatch, and installing just the response authorized by this request; a reply chunk
copied into the buffer under the hold follows the USBFS reply-copy rule there. The port
marks the TRANSFER it serves (`serving`) and the request that owns EP0 (`ep0_owned`);
`ep0_current` is both, with no bus reset latched; a SETUP accepted under the hold is not
visible to it, which is the USBFS residual edge. The `ep0_current` comment in `usbfs.zig`,
which says INT_BUSY keeps the next SETUP out, changes with this. `ep_writev(.ep0)` and
`ep_listen(.ep0)` publish only when current, which confines every EP0 ACK write to an
owned TRANSFER hold; after release and outside it they return without writing. A bus
reset latched during a SETUP callback vetoes its reply. Idle TX/RX is NAK with SETUP
enabled: init, EP0 open and bus reset no longer arm ordinary OUT, and the
post-status-IN `arm_ep0_out_always` path is gone. `ep_open(.ep0)` is refused while a
request owns EP0. A status IN completion of a no-data request or control write,
reported by the held TRANSFER, completed before any SETUP still to be reported: a SETUP
accepted during that hold is taken to be reported by its own TRANSFER after the W1C, as one
was after a held bulk TRANSFER (for a held EP0 IN TRANSFER this is open: none followed a held
SETUP TRANSFER, [open questions](#open-questions)), and one
accepted before the status IN would have held TRANSFER itself and busy-NAKed that IN
(§23.2.1.1). Such a completion calls `on_ep0_status_in`; EP0 OUT stays closed after it. A control read's status OUT stays
armed by `ep_writev` and its retry is answered only for that request, using toggle
evidence only when it belongs to the relevant transaction. A FIFO overflow
(`RB_UIF_FIFO_OV`) retires an owned EP0 transfer with STALL before a co-latched
completion is handled.
(CH32FV2x_V3x RM v2.2 and v2.5 §§23.2.1.1, 23.2.1.5–6, 23.2.2.8–9 and
§23.2.2.6, EP0 DMA.)

The manual describes TOG_OK and RX length as current transaction registers. It does
not guarantee they stay paired with the held completion across a follow-up busy NAK,
and a SETUP can overwrite the shared EP0 buffer under the hold. The port serves EP0 OUT
data under the [WCH control-write guard](#wch-control-write-guard): it reads TOG_OK and
RX_LEN first, copies the bytes with volatile reads, and delivers them only if a second
length read and a second sample match and no reset or overflow is latched. USBFS has no
SETUP flag, so this guard is the weakest of the three: a SETUP written before the first
sample is not detected. A new SETUP accepted at or after release produces
a fresh TRANSFER and masks both directions again before its first data/status token.
Acknowledge just the serviced TRANSFER and resample reset and transfer causes on the
next pass.

A strict proof would need SETUP to participate in the ordered TRANSFER path, so that
no accepted SETUP could replace the active token or DMA snapshot while the hold is
owned. The manual describes one transfer flag and its busy response and does not
spell out the SETUP-under-busy or SETUP-with-RX-NAK cases separately, and the bench
showed a SETUP accepted under the hold writing the buffer. So the strict rule is not
established for USBFS; the guard and the reply-copy rule contain it. H14 still checks
SETUP reception with ordinary OUT at NAK.

**WCH USBHS.** `SETUP_ACT` and bus reset are flags of their own beside TRANSFER
(§22.2.1.8), and the manual's busy response covers the transfers that follow a held
TRANSFER (§22.2.1.1). That SETUP_ACT latches and the SETUP's DMA write lands during a held
TRANSFER is the bench observation in the hold row of the
[WCH control-write guard](#wch-control-write-guard), so `ep0_current` is the port's `ep0_owned` with neither
latched. Every SETUP_ACT, standalone or co-latched with TRANSFER, is handled the same
way: NAK both directions, acknowledge the sampled SETUP_ACT, wait the settle interval of
the [WCH control-write guard](#wch-control-write-guard), copy the eight bytes from the
shared EP0 DMA area twice with volatile reads, then resample. Two copies that differ, or
a SETUP_ACT or reset that latched again during the copy, drop the copy undispatched,
acknowledge an EP0 TRANSFER that came with it, and leave the new SETUP for the next pass; a single sticky bit cannot distinguish two
coalesced receptions, and a repeated eight-byte value cannot identify a reception. A
SETUP reported only through TRANSFER follows the held-token path, but if a SETUP_ACT
latches after its copy the port retires it and defers to that SETUP_ACT. A SETUP
erased by the clear that acknowledges a bus reset cannot be recovered: no response is
published for it, and since the controller acknowledged it, the host controller does not
send it again (the reset row above gives when that can happen). Unrelated completions co-latched with the
SETUP are preserved unless the callback retires their endpoint. Idle TX/RX is NAK with
SETUP enabled: `ep_open` and `on_bus_reset_local` no longer call `arm_ep0_out`, reset
holds both directions at NAK and never restores an old RX response on release, and
`ep_open(.ep0)` is refused while a request owns EP0. H14 verifies SETUP reception with
RX NAK. If SETUP requires ordinary RX ACK, a compatible idle policy is open.

Both TX ACK in `ep_writev` and RX ACK in `publish_ep0_out_ack`, including the release
after a TRANSFER clear (`resume_ep0_out`) and listen, are gated on `ep0_current`; the
release also restores a completed read's status retry arm while no SETUP_ACT or reset is
latched. After the TX write `ep_writev` samples the flags again; on a SETUP_ACT
or reset it returns both directions to NAK, drops the transfer, and returns 0. A SETUP_ACT
seen at any check after the copy (before the TX write, at the recheck after a control
read's status OUT ACK, or after the TX write) can belong to a SETUP whose DMA write came
before the copy: if reply bytes were copied into the shared DMA area, that SETUP is dropped
undispatched, since those bytes may have overwritten it; the controller acknowledged that
SETUP, so its request fails at the host's software timeout
([an acknowledged SETUP that is dropped](#ep0-stale-arm-timing-budget)). The release restores an ACK
only for the request still current or that retry arm, and restores a STALL unless a SETUP
is pending. These checks reduce exposure; they cannot close a standalone SETUP window. A
control read's status OUT completion ends the transfer; its retry arm stays, across later
TRANSFER releases, until the next SETUP_ACT branch or a reset returns RX to NAK, so a
first OUT of the next request that reaches it before poll is ACKed, never delivered. A status IN completion still current calls
`on_ep0_status_in`. A FIFO overflow (`RB_UIF_FIFO_OV`) retires an owned EP0 transfer
with STALL before a co-latched completion is handled.
(CH32FV2x_V3x RM v2.2 and v2.5 §§22.2.1.1, 22.2.1.8–10, 22.2.2.9–10.)

For OUT, a follow-up OUT can already replace TOG_OK under INT_BUSY according to the
bulk OUT workaround in `usbhs.zig:handle_out`. EP0 uses a manual toggle and cannot
infer a completed packet using the bulk path's automatically advanced toggle. The
manual gives TOG_OK and USB_RX_LEN for the current transaction but does not tie them
to the held completion, and a standalone SETUP_ACT may overwrite the DMA contents or
length despite TRANSFER, possibly with the latch visible only after the overwrite. The
port serves EP0 OUT data under the [WCH control-write guard](#wch-control-write-guard):
SETUP_ACT and reset are checked before the copy, after it, and again once the settle
interval has passed since the copy, with a second length read and a second sample, and
the SETUP_ACT branch dispatches only a copy that is stable after the settle interval. There is no documented way to acquire
the TRANSFER hold for standalone SETUP_ACT or to bind DMA contents, TX ACK and RX ACK
to a SETUP atomically. The strict guarantee remains open for USBHS, including the
transition out of a held transfer.
(CH32FV2x_V3x RM v2.2 and v2.5 §§22.2.1.1, 22.2.1.8–10, 22.2.2.4, 22.2.2.9–10.)

**Nordic.** Build on [the existing EP0 action design](#nordic-ep0-action-racing-a-new-setup)
and [#132](https://github.com/valthon/microzig/issues/132). Apply the common dispatch
and completion veto to `ep0_trigger` callers, keep `ep0_stage`/`ep0_confirm` as
containment, and keep EP0DATADONE→EP0STATUS and other EP0 action shortcuts disabled.
`ep0_current` is the port's `ep0_owned` (set when poll dispatches a SETUP, cleared on
refusal, retirement, reset and detach) while EP0 is not stalled, no EasyDMA timeout has
quarantined the instance, the endpoints are ready, and neither EP0SETUP nor USBRESET is
latched; a refused SETUP never owns EP0. A stale EP0RCVOUT may admit B's first OUT, and a stale or
shortcut EP0STATUS may complete B before dispatch, including for `wLength=0`. The
confirm therefore refuses a no-data B seen after a status task like any other request;
only the peripheral's own SET_ADDRESS is dispatched after any task. An EP0 IN EasyDMA
completion can expose A's data to B. For OUT, the port binds EP0DATADONE to the
outstanding listen, samples SIZE.EPOUT[0], checks reset/SETUP before STARTEPOUT[0], and
preserves the destination through ENDEPOUT[0], which also withholds another ordinary
OUT during the copy (nRF52840 PS v1.11 §§6.35.8–9). The manual gives no ordering
guarantee between SETUP visibility and a replacement affecting an in-flight OUT capture;
the port's proof is the post-copy check that the H15 capture sweep qualified. Poll clears
EP0SETUP when it dispatches the request, and both events stay latched until poll takes
them, so a capture is this request's when neither EP0SETUP nor USBRESET reads set at the
guard before STARTEPOUT[0], after ENDEPOUT[0], or once more after the USBD IRQ is
restored. Such a capture is reported to the controller once, as a one-shot read of its
length and bytes, and the controller's answer (the next EP0RCVOUT, status, or a STALL if
it gives none) goes through the guarded, confirmed stage task. A capture that fails the
check is retired: the request gives up EP0, nothing is delivered, no EP0RCVOUT or status
is written for it, and the STALL it requests is withheld by the guard, which finds the replacement or reset latched, so the next poll
serves the replacement. A copy that times out is retired the same way, with the instance
quarantined. The veto cannot retract the earlier bus ACK. The reset branch clears EVENTS_EP0SETUP before EVENTS_USBRESET and `reset()` leaves
EVENTS_EP0SETUP alone there, so a SETUP latched with the reset is discarded and one latched
after the clear is served
(the rule for [a SETUP latched together with a bus reset](#enforcement-in-the-ports)).
Idle and reset leave EP0RCVOUT and
the shortcuts untriggered. H15 checks SETUP reception in that state. Keep the
peripheral's SET_ADDRESS exemption and the existing cautions about classifying a
snapshot across separate register reads. There is no documented request-qualified
task, hardware mask that spans the SETUP-to-task interval, or guaranteed
STALL-before-token bound. Strict enforcement remains open for software stages even with
the shortcut disabled. (nRF52840 PS v1.11 §§6.35.8–9, 6.35.13.19–21 and SHORTS. The
nRF52833 PS USBD sections “EasyDMA”, “Control transfers” and “Registers” likewise
expose separate actions. The takeover and recovery timings in the Nordic bench are for
nRF52840.
[nRF52833 USBD](https://docs.nordicsemi.com/r/bundle/ps_nrf52833/page/usbd.html)
· [nRF52840 product specification](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/keyfeatures_html5.html?contentId=lQyrwMZHlFE5yAQpDbfoWQ))

### EP0 stale-arm timing budget

| Quantity | Bound or requirement | Source | Used in |
| --- | --- | --- | --- |
| Time to the first data or status token after SETUP | Assume the earliest legal token. No foreground scheduling interval may stand in for a bus hold. | USB 2.0 §§5.5.4–5, 7.1.18, 8.5.3 | Race tests and the publication proof. |
| RP poll, metadata publication and abort | Inherit the foreground poll assumption of less than 10 ms between calls and the default three `sync_noops` for split publication. Abort waits at most 1,000 µs per withdrawal under the existing timer policy. A timeout cannot authorize buffer reuse. None bounds withdrawal before B's first token. | [RP2xxx startup and withdrawal rows](#timing-budget), `Polled.BufferWithdrawal.wait_abort`; RP2040 Datasheet §§4.1.2.7.4, 4.1.4 and RP2040-E2; RP2350 Datasheet §§12.7.3.7.4, 12.7.5 | Safe DPRAM access and the limit of withdrawal. |
| WCH PMA CTR_RX and USBFS/USBHS TRANSFER service | The hold starts at the hardware latch and ends at its serviced clear. Allow no wait for bus progress inside callbacks. A worst-case local service allocation remains open, including the poll interval, callback time and time left for the host retry. H14 measures these separately at the slowest supported clock and longest tested callback. For standard no-data requests other than SET_ADDRESS, require receipt to successful status within 50 ms. For standard reads require each data packet within its 500 ms window and status within 50 ms of the last data packet. Return to design on a missed limit. USBHS standalone SETUP_ACT has no documented hold. | CH32FV2x_V3x RM v2.2 §§21.2.2, 21.3.6, 22.2.1.1, 22.2.1.8–9, 23.2.1.1, 23.2.1.5–6; [USB 2.0 §9.2.6.4](https://www.alsa-project.org/files/pub/datasheets/usb/usb_20.pdf#page=274) | Snapshot, response writes and release. These are end-to-end limits, with no implied guaranteed margin for a software recheck. |
| WCH PMA hold against a replacement SETUP | A SETUP sent during a PMA hold gets no handshake, and the host controller retires the transfer at its third transaction error (behind a transaction translator, reported as STALL), so the hold, which spans the class callback (PMA arms every IN after the release), must end within the host's three SETUP attempts or the replacement fails at the host. The attempt spacing is host-controller timing that the specification does not fix; H14 records it for each host run, and a hold longer than the shortest recorded window returns the PMA hold to design. | USB 2.0 §§4.5.2, 10.2.6, 11.17.1; CH32FV2x_V3x RM v2.5 §21.2.2 | The PMA control-write hold. |
| USBHS settle interval (`usbhs_ep0_settle_us`) | One named constant, used twice: the SETUP_ACT branch waits it from seeing SETUP_ACT before its first copy, and the EP0 OUT capture's post-copy check re-reads SETUP_ACT and reset once it has passed since the copy ended. Provisional value 20 µs, labelled unmeasured in the code and here. At least 10 µs, above the bench sampler's period of about 5 µs, which could not order SETUP_ACT and the buffer write; at most 100 µs, far below the 50 ms status limit. Waited on HAL time, never a loop count (the NOP loop in `usbhs_hw_init`, "TODO: replace with timer delay", is no precedent): a `systick_deadline.TickDeadline` made by `hal.time.tick_deadline_after(.from_us(usbhs_ep0_settle_us))`, which rounds the interval up to whole ticks of the selected counter and adds one (`time.zig`, `ticks_for_us`), and checked against `hal.time.get_ticks()`. Its precondition is `hal.time.is_running()`: clocks ready and the selected counter running, SysTick in its free-running HCLK mode (`systick_deadline.is_running`, RM v2.2 §9.5.5.1) or TIM2 counting. CAN makes the same check before its waits and returns `error.ClockUnavailable` (`can.zig`, `Wait.sample`). USBHS `init` panics when it is false, since `init` returns no error and the controlled detach already requires HAL time before USB init (the Controlled detach row of the [timing budget](#timing-budget)). A settle wait that finds it false later, after a clock change, is a failed guard: the SETUP_ACT branch drops its copy undispatched and the EP0 OUT capture is retired; neither is served without the wait. The USBHS SETUP_ACT-to-bytes probe replaces the provisional value with its longest measured delay between the two events, in either order, plus margin; the implementation is not done before it does. | [USB 2.0 §9.2.6.4](https://www.alsa-project.org/files/pub/datasheets/usb/usb_20.pdf#page=274) for the upper bound; the bench sampler for the lower; the probe for the value | The USBHS settle rule in [WCH control-write guard](#wch-control-write-guard). |
| Poll gap across a bus reset | A SETUP that poll finds latched together with an unacknowledged bus reset is discarded. That discard drops only SETUPs sent before the reset as long as the time between the last poll that read no reset and the clear of the SETUP latch stays within the controller's bound: 20 ms less the longest delay its documentation allows from the start of reset signalling to the reset event. The 20 ms: a hub drives reset for at least 10 ms (TDRST) and the host gives at least 10 ms of reset recovery (TRSTRCY) before it sends a SETUP, and no SETUP crosses the bus during the reset. USB 2.0 lets the event come as late as the end of reset signalling ("The reset must have taken effect before the reset signaling ends", §7.1.7.5; TDETRST up to 10 ms for a device that is not high-speed capable, Table 7-14), so a controller whose manual gives no earlier time gets only TRSTRCY. **PMA: 20 ms**, since the RM ties ISTR RESET to "the start of the USB bus reset signal" (RM v2.5 §21.2.2 (3), USB reset note). **USBFS and USBHS: 10 ms**: BUS_RST is described only as a bus reset event (RM v2.2 §§23.2.1.5, 22.2.1.8). At high speed USB 2.0 has a high-speed capable device tell reset from suspend within TWTREV plus TWTRSTHS, at most 4.0 ms of SE0 (§7.1.7.5, Table 7-14), which would give 16 ms, but the RM does not tie BUS_RST to that detection, so USBHS keeps 10 ms at both speeds. **SAMD21: 10 ms**, since EORST marks the end of the reset (DS40001882L §32.6.2.4). **RP2xxx and Nordic: 10 ms**: no documented time for BUS_RESET or EVENTS_USBRESET is used (the PS's "USB reset" section gives none); RP's existing poll assumption of less than 10 ms between calls (the RP row above) already meets it. These bounds are requirements on the application's poll loop, not measurements: firmware that keeps poll away for longer across a reset (a flash erase or SD write, say) can drop the host's first SETUP after it, at the cost of [an acknowledged SETUP that is dropped](#ep0-stale-arm-timing-budget), during enumeration. | USB 2.0 §§7.1.7.5 (TDRST, TDETRST, TWTREV, TWTRSTHS), 9.2.6.2 (TRSTRCY), Tables 7-13 and 7-14; CH32FV2x_V3x RM v2.5 §21.2.2, RM v2.2 §§22.2.1.8, 23.2.1.5; nRF52840 PS v1.11, USBD "USB reset" ([web page](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/usbd.html)) | The rule for a SETUP latched together with a bus reset, all ports. |
| Acknowledged SETUP that is dropped | A SETUP the controller acknowledged and the port then drops undispatched (one erased with a reset's clear, a USBFS SETUP under a reply copy, a USBHS SETUP after a reply copy) is not sent again by the host controller, which retries only a transaction that ends in error; it saw the SETUP stage complete and then gets NAK. The request fails at the host's software timeout (5 s for each control message on Linux, `USB_CTRL_GET_TIMEOUT` in `include/linux/usb.h`; other hosts not checked) and is reported to the caller, which may or may not send it again. A design that drops one names when that can happen. | USB 2.0 §4.5.2 | The reset rule, the USBFS reply-copy rule, the USBHS reply and reset paths. |
| Nordic confirm, masking and DMA | Confirm for 256 cycles (4 µs at 64 MHz), with a 256-turn cap. The initial masked IN DMA wait is capped at 1,024 cycles (16 µs) or 1,024 turns, followed by the separate confirm. The full END wait is capped at 2^20 turns and timeout quarantines the instance. Cycle conversions depend on the running counter. No bound proves that the confirm beats B's first token. | [EP0 action timing budget](#ep0-action-timing-budget), [Nordic DMA and wake row](#timing-budget), `USBD.EASYDMA_WAIT_TURNS`; nRF52840 PS v1.11 §§4.1.3.1, 6.35.8–9, 6.35.13.19–21 | Fault containment and DMA ownership only. |

### EP0 stale-arm spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| USB 2.0 §§5.5.5, 8.5.3.1 | Every received SETUP supersedes older control state, including a capture superseded before dispatch and a replacement with identical bytes. | "EP0 vetoes a SETUP superseded before dispatch", "RP replacement during the SETUP snapshot prevents obsolete dispatch", "USBD holds a SETUP's CTR_RX through its dispatch", "USBHS dispatches the latest SETUP when a replacement lands before SETUP_ACT is cleared", "USBHS discards a SETUP copy when a replacement latches after it", "USBHS defers a TRANSFER-only SETUP to a SETUP_ACT latched after its copy" |
| USB 2.0 §§5.5.3, 8.5.3.2–4 | Data and status belong to the accepted SETUP. Distinguish a terminating data ZLP from status IN and retain the correct status direction. | "EP0 discards a superseded continuation, ZLP, listen and status", "EP0 replacement during a handler withholds its answer", "EP0 cancelled OUT read is not a zero-length success", "RP stale EP0 OUT completion cannot advance a newer SETUP", "RP a stale status ZLP co-latched with the next SETUP does not fail it", "RP EP0 IN publication is withdrawn when a SETUP latches across AVAILABLE", "USBD STALLs a SETUP latched across an EP0 RX arm" (its control-read status OUT case expects that SETUP to be answered with STALL, not dispatched by the next poll), "USBHS withdraws an EP0 IN arm when SETUP latches after the TX write", "USBD refuses EP0 publication outside an owned transfer", "USBFS refuses EP0 publication outside an owned transfer", "USBHS refuses EP0 publication outside an owned transfer" |
| USB 2.0 §§8.5.3, 8.6.4 | Restart at DATA1 after SETUP and treat a status retry only as part of the owning request. | "USBHS acknowledges a retried control read status OUT", "USBHS keeps the control read status retry arm through later transfer releases", "USBHS reset ends the control read status retry arm", "USBFS control read keeps DATA1 status OUT armed through IN completion", "USBHS reset release never restores a saved EP0 OUT ACK" |
| USB 2.0 §§8.5.3.4, 9.2.7 | A refused request never completes successfully, and the next valid SETUP can recover. | "Nordic refused SETUP does not own EP0", "USBD drops a SETUP that a later reply chunk may have overwritten", "USBFS drops the SETUP that follows a reply copied under the hold", "USBFS serves the SETUP after a reply the host took", "RP2040 B0/B1 retires a stale EP0 OUT by generation without abort", "RP control write after an unfinished control read's status arm fails with STALL", "RP stale EP0 OUT completion stalls nothing once a reset ends the newer transfer", "RP a refused SETUP never writes STALL over a stale AVAILABLE OUT arm" |
| USB 2.0 §§8.5.3, 8.5.3.1; nRF52840 PS v1.11 §6.35.8, H15 capture sweep; CH32FV2x_V3x RM v2.2 §§21.2.2, 21.3.6, 22.2.1.8–10, 23.2.1.1, 23.2.1.5–7 | An EP0 OUT capture whose post-copy check sees a replacement SETUP or reset is never delivered; the request is retired without delivery, rearm or status, and with no STALL reaching the host (WCH writes none; Nordic's requested STALL is withheld by the latched replacement or reset). A capture with a clean check is delivered once, packet by packet. On WCH the check contains a residual edge ([WCH control-write guard](#wch-control-write-guard)). | "Nordic EP0 OUT capture with a clean post-copy check is delivered once", "Nordic EP0 OUT capture whose post-copy check sees a replacement is retired without delivery, rearm or status", "a control write the controller listens for runs packet by packet", "a control write the controller listens for is answered after its data", the WCH tests in [WCH control-write guard tests](#wch-control-write-guard-tests), "RP rejects an EP0 OUT completion without FULL or beyond its listen", "RP never aborts an armed EP0 OUT but still aborts EP0 IN", "RP a stale arm's data completion co-latched with a control write SETUP fails the write", "RP a stale arm's completion between SETUP retirement and the next listen is decided" |
| USB 2.0 §§8.5.3, 8.6.1–2, 8.6.4; CH32FV2x_V3x RM v2.2 §§21.2.2, 21.3.6 | A control write's data packets alternate from DATA1, and every status stage is DATA1: a control read's status OUT, and the status IN of a control write or of a no-data request. Every WCH EP0 RX arm writes that expected PID itself (PMA DTOG_RX from a fresh EPR read, USBFS and USBHS R_TOG), and so does every status IN arm (PMA DTOG_TX, USBFS and USBHS T_TOG); a packet whose PID does not match is a retransmission that is not delivered again. | "USBD Epr.arm writes the DTOG_RX toggle only when the read differs", "USBD control-write status IN sets DTOG_TX to DATA1" (with its no-data case), "USBFS control-write status IN sets T_TOG to DATA1", "USBHS control-write status IN sets T_TOG to DATA1" (each with its no-data case), "USBD delivers a multi-packet control write packet by packet", "USBFS delivers a multi-packet control write packet by packet", "USBHS delivers a multi-packet control write packet by packet", "USBFS keeps a listen armed after a packet without TOG_OK", "USBHS keeps a listen armed after a packet without TOG_OK" |
| USB 2.0 §§9.3.5, 9.4, 9.4.8 | `wLength` is the exact OUT data length; the data stage ends at `wLength` or a short packet. Only SET_DESCRIPTOR among the standard requests has OUT data, and core refuses it, so every WCH control write with data is a class or vendor request (the consumer table in [WCH control-write guard](#wch-control-write-guard)). | "SET_LINE_CODING reaches the CDC driver on a device that hands over the data stage", "control write without class_data drains multiple packets before status", "USBD STALLs a data packet longer than its listen", "USBFS STALLs a data packet longer than its listen", "USBHS STALLs a data packet longer than its listen" |
| CH32FV2x_V3x RM v2.5 §§21.2.2, 21.3.6 | A write-zero CTR clear that may have consumed a SETUP's only latch re-enumerates rather than guess the request; clearing one CTR flag keeps the other. | "USBD re-enumerates when a status OUT clear swallows a SETUP", "USBD re-enumerates when a data packet's release clear swallows a SETUP", "USBD re-enumerates when a STALLed data packet's release clear swallows a SETUP", "USBD clearing one CTR flag keeps the other" |
| USB 2.0 §9.4.6; nRF52840 PS v1.11 §6.35.9 | Only proven software status IN commits a pending address. Leave Nordic hardware SET_ADDRESS to the peripheral. | "EP0 proven earlier status commits address without arming", "EP0 ambiguous status cannot set address", "RP status IN commits SET_ADDRESS only while its request is current", "USBD status IN commits the address once and leaves EP0 OUT closed", "USBFS status IN commits the address once and leaves EP0 OUT closed", "USBHS status IN commits the address once and leaves EP0 OUT closed", and the Nordic SET_ADDRESS cases in [EP0 action spec rules](#ep0-action-spec-rules) |
| USB 2.0 §§9.1.1.3, 9.4.6 | Reset returns the device to the default address and retires pending request effects; idle, open and reset leave ordinary OUT closed; a buffer overrun retires an owned transfer; EP0 is not reopened under a request. | "RP EP0 idle, open and reset leave ordinary OUT unarmed", "USBD init and bus reset leave both EP0 directions at NAK", "USBFS open and reset leave EP0 OUT at NAK", "USBHS open and reset leave EP0 OUT at NAK", "USBFS bus reset latched during a SETUP callback vetoes its reply", "Nordic EP0 current query follows ownership, replacement and reset", "USBD PMA overrun retires the owned EP0 transfer before a co-latched completion", "USBFS FIFO overflow retires the owned EP0 transfer before a co-latched completion", "USBHS FIFO overflow retires the owned EP0 transfer before a co-latched completion", "USBFS refuses to reopen EP0 during an owned transfer", "USBHS refuses to reopen EP0 during an owned transfer" |
| USB 2.0 §§4.5.2, 7.1.7.5, 9.1.1.3, 9.2.6.2; nRF52840 PS v1.11, USBD "USB reset" and "Registers" ([web page](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/usbd.html)); CH32FV2x_V3x RM v2.2 §21.2.2 | A SETUP latched when poll handles a bus reset is discarded undispatched with the reset, on every port, by the port's own clear and never by relying on a hardware reset of the latch; a SETUP that latches after that clear is kept and dispatched by the next pass. Within the controller's poll-gap bound only SETUPs sent before the reset are discarded. | "Nordic poll discards a SETUP latched together with a bus reset", "Nordic poll keeps a SETUP latched after it clears the reset's SETUP latch", "Nordic poll discards a SETUP latched with a reset whatever USBADDR reads", "RP discards a SETUP latched together with a bus reset", "USBD reset branch clears a SETUP's CTR_RX that the bus reset left latched", "USBD reset branch clears a data endpoint's CTR_RX that the bus reset left latched", "USBD discards a SETUP whose CTR_RX the bus reset cleared", "USBFS reset discards co-latched SETUP and standalone SETUP ignores endpoint bits", "USBHS bus reset discards pending SETUP", "USBHS preserves a SETUP accepted during a reset callback" |

### EP0 stale-arm prior art

- In this tree, `finish_latched_flash_reset` on RP and `ep0_superseded` on Nordic
  already separate a latch veto from the action that uses it. WCH USBHS's
  `pause_ep0_out` shows where release needs its own reconciliation. Use those
  paths to extend the rule to every EP0 action.
- TinyUSB 0.21.0 and the Pico SDK's TinyUSB submodule both give EP0 independent
  transfer retirement in `reset_ep0`. Their RP DCD orders buffer notifications
  before SETUP and cancels active buffers in software. For the SDK comparison,
  the local 2.2.0 checkout (`86ad6e5`) makes the revision check explicit beside
  the abort write. The comparison uses the current standalone TinyUSB release
  for the DCD behavior and this installed SDK snapshot for the abort sequence.
  This is a withdrawal pattern, with no automatic SETUP-to-NAK contract.
  [TinyUSB RP DCD](https://github.com/hathach/tinyusb/blob/0.21.0/src/portable/raspberrypi/rp2040/dcd_rp2040.c)
  · [Pico SDK TinyUSB revision](https://github.com/raspberrypi/pico-sdk/tree/2.2.0/lib/tinyusb)
- TinyUSB's WCH USBFS DCD holds INT_BUSY until the SETUP token branch invalidates
  both software transfers and acknowledges TRANSFER. Its no-data RX policy is
  tied to the captured length. The USBHS DCD instead handles SETUP_ACT separately
  and uses a shared EP0 DMA buffer. TinyUSB's FSDEV DCD is the WCH PMA comparison:
  it separates SETUP from ordinary CTR_RX work and computes its status toggles from a
  fresh read, which protects the other fields but not a STAT change by the SIE between
  the read and the write ([status-write prior art](#status-write-prior-art)).
  These are examples of event handling and retirement; the bus protection comes
  from the controller manuals.
  [USBFS](https://github.com/hathach/tinyusb/blob/0.21.0/src/portable/wch/dcd_ch32_usbfs.c)
  · [USBHS](https://github.com/hathach/tinyusb/blob/0.21.0/src/portable/wch/dcd_ch32_usbhs.c)
  · [FSDEV](https://github.com/hathach/tinyusb/blob/0.21.0/src/portable/st/stm32_fsdev/dcd_stm32_fsdev.c)
- TinyUSB's master branch has separate WCH DCDs. The USBFS DCD invalidates both EP0
  transfers when a SETUP arrives, and its OUT completion returns unless the transfer is
  still valid. The USBHS v2 DCD tags each SETUP (`setup_rcv_tagid`), refuses an EP0 arm
  older than the latest SETUP (`ep0_superseded`) and checks for a pending SETUP before
  delivering OUT data. The USBHS v1 DCD only NAKs and resets the toggles on SETUP. None
  checks again after copying the packet, so none sees a SETUP that lands during the copy;
  the WCH control-write guard adds that check, as the Nordic port does with
  `ep0_superseded` after ENDEPOUT[0].
  [USBFS](https://github.com/hathach/tinyusb/blob/master/src/portable/wch/usbfs/dcd_wch_usbfs.c)
  · [USBHS v2](https://github.com/hathach/tinyusb/blob/master/src/portable/wch/usbhs_v2/dcd_wch_usbhs_v2.c)
  · [USBHS v1](https://github.com/hathach/tinyusb/blob/master/src/portable/wch/usbhs_v1/dcd_wch_usbhs_v1.c)
- TinyUSB's Nordic DCD supplies the pending-SETUP veto described in the
  [Nordic prior art](#prior-art). Zephyr's Nordic UDC uses an explicit SETUP
  handler and separately triggers EP0RCVOUT and EP0STATUS. Its RP UDC orders
  BUFF_STATUS before SETUP and hands events to its UDC layer. Its STM32 UDC is
  a PMA analogue at the API boundary and delegates register sequencing to HAL PCD.
  These examples inform the callback and ownership rules. They supply no
  additional interlock for MicroZig.
  [TinyUSB Nordic](https://github.com/hathach/tinyusb/blob/0.21.0/src/portable/nordic/nrf5x/dcd_nrf5x.c)
  · [Zephyr Nordic](https://github.com/zephyrproject-rtos/zephyr/blob/main/drivers/usb/udc/udc_nrf.c)
  · [Zephyr RP](https://github.com/zephyrproject-rtos/zephyr/blob/v4.5.1/drivers/usb/udc/udc_rpi_pico.c)
  · [Zephyr STM32](https://github.com/zephyrproject-rtos/zephyr/blob/main/drivers/usb/udc/udc_stm32.c)

### EP0 stale-arm host tests

Start with failing tests against today's code. Use a real `DeviceController` with
distinct A/B/C reply bytes or a counting controller where the test is about HAL
dispatch. The fake records the first bus-visible response and payload, each dispatch,
packet delivery, and the address/reboot effect. A test that checks only the register
after withdrawal can miss an intervening ACK. Sweep SETUP/reset before, during and
after capture, callback, arm and release. Include A/B/C coalescing with identical
SETUP bytes, stale completions on both sides of dispatch, a refused request and
recovery, a full final IN packet with and without a terminating ZLP, and both status
directions. For every OUT path, inject replacement after length capture and before the final
hardware read or DMA write, then again during the software read from the snapshot.
Record whether the latch or hold makes the replacement observable. Require either the complete original packet with its original length while current,
or no delivery. Never accept mixed bytes, a changed length or a cancelled read
interpreted as a ZLP. Require all idle/reset/open arms to be absent. Keep a
counterexample on each unproved hardware path. A host model
cannot prove a silicon ordering absent from the manual.

| Suite | First failing cases and controls |
| --- | --- |
| Core `core/src/core/usb.zig` | Hold B pending while reporting a proven earlier A status IN. Assert A's address, including zero, applies once before B dispatch with zero A arms and no class callback. Repeat with ambiguous ordering and a terminating data ZLP. Assert no request-driven address write. Inject reset before commit and assert only reset's unconditional address-zero transition runs. Mark the callback obsolete before a completion, after `ep_readv` returns zero and inside a handler. Assert no payload delivery, follow-on IN, OUT listen or status. |
| RP2xxx `hal/rom/test_microzig.zig` and `hal/usb.zig` | Extend the flash-status arm injection to ordinary AVAILABLE publication in both directions, including the OUT arm before the first read packet. Model a token between AVAILABLE and the postcheck, and a pre-existing arm at SETUP. Separate BUFF_STATUS from ownership return, overwrite between the two SETUP words and run B0/B1 without usable abort. Test teardown with proven flash status, missing ownership return, replacement and reset. Only the proven current case reboots. Inject a follow-up ordinary OUT during the snapshot and require an intact original count/bytes or retirement before core delivery. |
| WCH PMA `port/wch/ch32v/src/hals/usbd.zig` (registered from `usb_tests.zig`) | Add a fake behind the HAL's EPR/ISTR/BTABLE/PMA accesses. Model EPR STAT and DTOG XOR, CTR write-zero clear, SETUP type, ISTR CTR/DIR/EP_ID arbitration, PMA halfwords and RX counts. The SIE changes STAT, DTOG and CTR autonomously. Inject SETUP, CTR_TX or CTR_RX between any two accesses, including the read and write of an EPR update. Start with clear-before-copy, late TX/RX VALID and unconditional post-IN rearm. Inject a SETUP overwrite between an ordinary OUT count read and the last halfword, including on CTR_RX clear, and check that the two-CDC plus interrupt layout still uses 464 bytes. Model B refused and retried, B accepted with CTR_RX still pending, and B accepted but swallowed by the same-bit write-zero clear. For the last case assert no delivery of A or dispatch from stale PMA, both directions closed, and fresh enumeration on recovery. Separately verify that clearing one CTR preserves the other. |
| WCH USBFS `usbfs.zig` poll/register fake and `usb_tests.zig` | Model a busy SETUP/IN/OUT token, TRANSFER W1C and immediate B on release. First fail the unconditional post-status-IN RX ACK and unowned publication outside the hold. Keep the current under-hold callback path as a passing control. Inject B after an OUT length read and at the final DMA load while TRANSFER is held. Assert the modeled hold protects storage and B data/status sees busy until B's decision. Inject a bypass in a qualification case and require cancellation when it is visible. Inject a differently sized busy-NAKed ordinary OUT that mutates TOG_OK, length or both without SETUP. Deliver A only if its ACK, length and bytes are independently proven. Test opposite-direction ACKs, status retry, reset co-latched with SETUP and reset during the callback. |
| WCH USBHS `usbhs.zig` poll/register fake and `usb_tests.zig` | Add the same differently sized busy-NAKed ordinary OUT to EP0, extending the bulk test for overwritten TOG_OK. Exercise both a recoverable capture and retirement when proof is missing. Extend the RX tests to TX data and status ACK, a host token before the postcheck, replacement at TRANSFER W1C and standalone/co-latched/TRANSFER-only SETUP. Inject SETUP midway through both shared-DMA copy directions, after the OUT length read and before the final DMA load, and during snapshot and SETUP_ACT clear. Check that known suspect bytes reach neither SETUP dispatch nor OUT delivery. Assert init/open/reset leave RX NAK and reset release never restores a saved ACK. Verify unrelated data-endpoint completions still run unless the callback retired their endpoints. |
| Nordic `port/nordic/nrf5x/src/usb_tests.zig` and USBD register-access hooks | Inject replacement before the latch is visible, after EP0RCVOUT/EP0STATUS, during and after EP0 IN DMA, and during OUT copy/IRQ restore. Inject a second ordinary OUT before the next EP0RCVOUT, and verify no change to the captured count or RAM packet. Model a no-data B status token before dispatch and an OUT token before the confirm stalls B. Assert the shortcut is off, the software veto works, and a no-data request seen after a status task is refused. Preserve SET_ADDRESS handling and test replacement between its individual SETUP-register reads. |

### WCH control-write guard tests

Each test below must fail against the current WCH HALs and pass with the guard. The current
HALs answer every control write's data stage with STALL, so an assertion that only says
"nothing is delivered" or "STALL" would already pass; each such test first reaches a point
the current HALs cannot reach (a first packet delivered, or an RX or TX arm at an explicit
PID) and asserts that before its own case. The tests marked as controls are the exception:
they pin behaviour that already holds and that the guard must keep. They use the register fakes of
the rows above: the PMA fake behind EPR, ISTR, BTABLE and packet-memory accesses, and the
USBFS and USBHS fakes behind INT_FG, INT_ST, RX_LEN, the endpoint control registers and the
EP0 DMA buffer. Each fake gains a hook between any two of the HAL's accesses, so a test can
place a SIE event (a SETUP's buffer write, its latch, a reset, a busy-NAKed OUT) at a chosen
point of the copy and the guard. The retirement tests here replace "USBD refuses a control write's
data stage", "USBFS retires an EP0 OUT data capture without delivery, rearm or status" and
"USBHS retires an EP0 OUT data capture without delivery, rearm or status".

| Suite | Test and assertion |
| --- | --- |
| WCH PMA `usbd.zig` | "USBD delivers a control write's data packet once after a clean post-copy check": a SET_LINE_CODING-shaped write reaches core once with its length and bytes, the release clears only CTR_RX, and the status IN is armed after it. |
| | "USBD refuses a data packet when the slot changes during a held data capture": the hook rewrites the slot, with DTOG_RX unchanged, between the copy and a watch read; no delivery, no status, both directions end at STALL, and neither `reenumerate` nor `stop` runs. COUNT0_RX is not part of the check: a NAKed OUT can rewrite it under the gate. |
| | "USBD retires a data capture when a reset latches during the copy": a 72-byte write's first packet is delivered once; the reset latches during the second packet's copy; that packet is not delivered, no status is published, and the reset path runs. |
| | "USBD delivers a multi-packet control write packet by packet": a 72-byte write arrives as 64 and 8 bytes; each packet is delivered once, the second listen is published only after the first release, and each arm sets the expected DTOG_RX. |
| | "USBD Epr.arm writes the DTOG_RX toggle only when the read differs": a unit test of the arm from each DTOG_RX value to each target. A DATA0 register under a held SETUP is a merged OUT, refused before any arm ([WCH PMA SETUP slot against a merged data stage](#wch-pma-setup-slot-against-a-merged-data-stage), with that section's other tests). |
| | "USBD STALLs a SETUP latched across an EP0 RX arm": the hook latches a SETUP between the arm's EPR read and write, for a data listen and for status OUT; RX returns to NAK, the request retires, and that SETUP is answered with STALL, not dispatched. |
| | "USBD STALLs a data packet longer than its listen": a 72-byte write's first packet is delivered once and the second listen (8 bytes) is armed; COUNT0_RX of 9 for the second packet gives STALL under the hold and no delivery. |
| | "USBD re-enumerates when a data packet's release clear swallows a SETUP": a 192-byte write's first packet is delivered once; the hook accepts SETUP B over the second packet's held CTR_RX just before the release clear, so TX stays at NAK (no IN is armed under a hold) and B's latch is erased. The SETUP bit set without CTR_RX re-enumerates: both directions NAK, `reenumerate` runs, and B's DATA1 data packet is not delivered as the write's third packet. |
| | "USBD re-enumerates when a STALLed data packet's release clear swallows a SETUP": as the test above, but the second packet is longer than its listen and the hook accepts B between the STALL's EPR read and write, so the STALL overwrites B's forced NAK, and no check reads TX after a hold. The SETUP bit check re-enumerates. |
| | "USBD control-write status IN sets DTOG_TX to DATA1": the fake leaves DTOG_TX at DATA0 before a single-packet write's status; the status arm writes the toggle bit, and the TX VALID it publishes has DTOG_TX DATA1. A control where DTOG_TX already reads DATA1 writes no toggle. A no-data case (SET_CONFIGURATION) does the same with a fake that leaves DTOG_TX at DATA0 after the SETUP, contrary to the forced DATA1 of §21.2.2: its status IN is published at DATA1 by the arm's own write. |
| | "USBD reset branch clears a SETUP's CTR_RX that the bus reset left latched": the fake keeps EPR0 across the reset (CTR_RX and SETUP set, the slot holding a request); ISTR RESET and CTR are set at poll entry. The controller sees `on_bus_reset` and no dispatch of that request, EPR0 reads CTR_RX and CTR_TX clear after the reset branch, and a SETUP latched after the reset branch is dispatched by the next poll. Fails today: `Epr.configure` writes both CTR bits as 1, and the CTR loop then dispatches the pre-reset SETUP after `on_bus_reset`. |
| | "USBD reset branch clears a data endpoint's CTR_RX that the bus reset left latched": the fake keeps a data endpoint's EPR across the reset with CTR_RX set and STAT_RX VALID; no `on_buffer` reaches the controller for it after `on_bus_reset` (today's `rx_armed` check already drops it), and the reset branch leaves that EPR with both CTR bits clear and STAT_TX and STAT_RX DISABLED, which fails today, where `on_bus_reset_local` leaves data endpoints to the hardware reset. |
| | "USBD discards a SETUP whose CTR_RX the bus reset cleared": the fake clears the endpoint registers on the reset, one reading of RM v2.2 §21.3.2; a SETUP latched before the reset is not dispatched, and one received after the reset branch is. A control, passing today; with the test above it covers both readings. |
| WCH USBFS `usbfs.zig` | "USBFS delivers an EP0 OUT capture once after a clean second sample": delivered once under the held TRANSFER, status IN published before the W1C. |
| | "USBFS retires an EP0 OUT capture when the EP0 buffer changes between samples": the hook writes SETUP bytes between the copy and the second sample; no delivery, no STALL, both directions NAK. Two cases, while the held EP0 OUT data TRANSFER is open: the fake reports the SETUP by a TRANSFER after the W1C, which is dispatched with its own bytes, or reports none, and nothing is dispatched. |
| | "USBFS delivers a capture a SETUP overwrote before the first sample": the residual edge, kept as a counterexample. The hook writes SETUP bytes before the first read; the capture is delivered with those bytes. The same two cases: the SETUP's own TRANSFER is then dispatched, or none comes. The test pins what the guard cannot see. |
| | "USBFS drops a SETUP copy whose second sample differs": the hook writes SETUP B's bytes between the samples of A's TOKEN_SETUP copy, and the fake reports no TRANSFER for B after the W1C, as on the bench. Neither A nor B is dispatched, and both directions are NAK. |
| | "USBFS dispatches once a SETUP written before an earlier SETUP's first sample": the hook writes B's bytes before A's first sample, with no TRANSFER for B after the W1C. B is dispatched once, under A's TRANSFER, and A is not dispatched. A control: it pins the behaviour seen on the bench. |
| | "USBFS delivers a multi-packet control write packet by packet": each listen writes R_TOG to the expected PID. |
| | "USBFS keeps a listen armed after a packet without TOG_OK": a 72-byte write's first packet (DATA1) is delivered once and the second listen is armed with R_TOG at DATA0; a retransmission of the first packet without TOG_OK is neither delivered nor counted, R_TOG stays at DATA0, and the second packet is then delivered. |
| | "USBFS retires a data capture when a reset latches during the copy" and "USBFS STALLs a data packet longer than its listen": each after a first packet delivered once, as for USBD. |
| | "USBFS control-write status IN sets T_TOG to DATA1": the fake sets T_TOG to DATA0 after the SETUP branch's write; the status arm writes DATA1. Fails today before the status arm: today's HAL answers the data stage with STALL, so the packet the case first asserts is never delivered. A no-data case (SET_CONFIGURATION) does the same: the fake sets T_TOG to DATA0 after the SETUP branch's write, the status arm writes DATA1, and it fails today because the arm uses `current_tx_tog(0)`. |
| | "USBFS drops the SETUP that follows a reply copied under the hold": during a control read A's held TRANSFER the hook DMA-writes SETUP B's bytes into the EP0 buffer before `ep_writev` copies A's reply, then latches B's TOKEN_SETUP TRANSFER after the W1C; B is not dispatched, both directions are NAK, and a B that the host's software sends again later is dispatched with B's bytes. Today B's TRANSFER dispatches A's reply bytes. A second case reports no TRANSFER for B, as after the bench's held SETUP TRANSFER: nothing dispatches A's reply bytes, and the next SETUP is dropped by the flag, which pins the cost the reply-copy rule names for that case. |
| | "USBFS serves the SETUP after a reply the host took": the reply's IN completion comes before the next SETUP's TRANSFER; that SETUP is dispatched. A zero-length reply sets no flag. A control for the rule above. |
| | "USBFS serves the SETUP after a control read's status OUT whose last IN went unseen": no IN completion follows the reply copied under the SETUP's hold, as when the host's acknowledgement is lost; the DATA1 status OUT ends the read, and the next SETUP is dispatched with its own bytes. Without the status OUT clear, the flag drops that SETUP. |
| WCH USBHS `usbhs.zig` | "USBHS delivers an EP0 OUT capture once after a clean post-copy check". |
| | "USBHS retires an EP0 OUT capture when SETUP_ACT latches after its copy": no delivery, no STALL, both directions NAK; the SETUP_ACT branch dispatches the replacement's bytes. |
| | "USBHS retires an EP0 OUT capture whose second sample differs with SETUP_ACT clear". |
| | "USBHS SETUP_ACT branch never dispatches the previous EP0 bytes": the fake latches SETUP_ACT and delays the SETUP's buffer write by less than the settle interval; the branch dispatches the new bytes. A copy pair that differs is dropped undispatched. A second case delays the write past the interval and pins the residual edge. |
| | "USBHS control-write status IN keeps a SETUP latched after the ZLP arm": the hook latches SETUP_ACT after the status TX write; both directions return to NAK and that SETUP is dispatched. |
| | "USBHS retires an EP0 OUT capture when SETUP_ACT latches after the settle interval re-read starts": the hook latches SETUP_ACT after the first post-copy read but before the delayed one; no delivery, no STALL, both directions NAK. A case latching after the delayed read pins the residual edge. |
| | "USBHS delivers a multi-packet control write packet by packet" and "USBHS STALLs a data packet longer than its listen" (the latter after a first packet delivered once, as for USBD). |
| | "USBHS keeps a listen armed after a packet without TOG_OK": as for USBFS; today `handle_out` returns on TOG_OK clear, so the test first needs the delivered first packet the current HAL cannot reach. |
| | "USBHS control-write status IN sets T_TOG to DATA1": the fake sets T_TOG to DATA0 after the SETUP_ACT branch's write; the status arm writes DATA1. Fails today before the status arm: today's HAL answers the data stage with STALL, so the packet the case first asserts is never delivered. A no-data case (SET_CONFIGURATION) does the same: the fake sets T_TOG to DATA0 after the SETUP_ACT branch's write, the status arm writes DATA1, and it fails today because the arm uses `current_tx_tog(0)`. |
| | "USBHS waits the settle interval on a timer": the fake's timer advances only when read; the SETUP_ACT branch's first copy and the capture's delayed re-read come only after the timer has advanced by the interval, however fast the loop turns. A second case stops the fake's counter (`hal.time.is_running()` false) before the wait: the SETUP_ACT branch dispatches nothing and the capture is retired undelivered. |

### SETUP latched with a bus reset: tests

These test the rule for [a SETUP latched together with a bus reset](#enforcement-in-the-ports).
A test that dispatches a SETUP found latched beside an unacknowledged reset would assert the
behaviour the rule rejects, so the Nordic cases are tests of the discard, plus one that fails
against today's reset branch: it clears EVENTS_USBRESET before `reset()` clears
EVENTS_EP0SETUP, and so drops a SETUP that latches after the reset has been seen. The RP
case and the existing USBFS and USBHS tests are controls: they pin what those ports already
do. The PMA tests fail today where the fake keeps a latch across the reset. No board has shown
either case; these are host tests.

| Suite | Test and assertion |
| --- | --- |
| Nordic `port/nordic/nrf5x/src/hal/usbd.zig` (the `Ep0Race` fixture and `testing.Ep0Recorder`) | "Nordic poll discards a SETUP latched together with a bus reset": EVENTS_USBRESET and EVENTS_EP0SETUP both set at poll entry, request 0x44; polls run; the controller sees `on_bus_reset` and no dispatch of 0x44, and EVENTS_EP0SETUP reads clear. A control. |
| | "Nordic poll keeps a SETUP latched after it clears the reset's SETUP latch": EVENTS_USBRESET set at poll entry; a register-access hook latches EVENTS_EP0SETUP with request 0x44 once the reset branch has cleared EVENTS_EP0SETUP; the controller sees `on_bus_reset`, then the next poll dispatches 0x44 once. Fails today, where `reset()` clears the later latch. |
| | "Nordic poll discards a SETUP latched with a reset whatever USBADDR reads": as the first test, with USBADDR 5 and a GET_DESCRIPTOR in the SETUP registers; the controller sees `on_bus_reset` and no dispatch. No source orders USBADDR's reset clearing against EVENTS_USBRESET, so USBADDR does not date the latch. A control. |
| RP2xxx `port/raspberrypi/rp2xxx/src/hal/usb.zig` | "RP discards a SETUP latched together with a bus reset": SETUP_REC and BUS_RESET latched at poll entry; no dispatch, the reset branch runs, and a SETUP latched after the SETUP_REC acknowledgement is dispatched by the next poll. A control. |
| WCH | "USBD reset branch clears a SETUP's CTR_RX that the bus reset left latched", "USBD reset branch clears a data endpoint's CTR_RX that the bus reset left latched" and "USBD discards a SETUP whose CTR_RX the bus reset cleared" (guard tests above), and the existing "USBFS reset discards co-latched SETUP and standalone SETUP ignores endpoint bits", "USBHS bus reset discards pending SETUP" and "USBHS preserves a SETUP accepted during a reset callback", which are controls. |

### EP0 stale-arm hardware tests

The controller runs these after implementation. Use a programmable token-level host
and a bus trace correlated with device markers for SETUP dispatch, accept/reject and
arm. Ordinary host API cancellation is a smoke test only. Sweep the delay on each
side of the register write or release and include the earliest legal next token.
Capture PIDs, payload, ACK/NAK/STALL, callbacks and successful recovery. On every
port, send SETUP with ordinary OUT closed after init, reset/release and EP0 open.
Verify the SETUP handshake, no early ordinary OUT ACK, and normal progress after
acceptance. For each RX-capable port sweep replacement between its OUT length
capture and last hardware read or DMA write, including different B length and
marker bytes. Record when storage changes relative to the latch and confirm that
core receives no mixed or superseded packet. A stale
ACK or data packet fails the strict rule even if the full host request times out.
Run both directions at full speed and USBHS also at high speed where the board
supports it. Record exact silicon revisions and the timing range achieved. Use a
CH32V203 with the board's USBD pins routed (for example LANA TNY, whose CDC board
target uses that HAL) and a CH32V307 evaluation board for the DMA controllers
(CH32V203DS0 §1, CH32V303/305/307 Datasheet §1).

| ID | Boards | Procedure and criterion |
| --- | --- | --- |
| H11 | Pico 2 W, XIAO RP2040, XIAO nRF52840, WCH boards from H14 | Abort a control read before its first IN, after a full packet with a terminating ZLP pending, and before status OUT. Send B with different marker bytes, then repeat with B superseded by C before dispatch and with identical SETUP bytes. No old data/ZLP or status response counts for B/C. B or C which is dispatched and accepted returns its own marker and status. |
| H12 | Same boards | Abort a multi-packet control write after its first OUT and again while status IN is pending. Send B with distinct OUT bytes, then a no-data B and a refused B. Attempt B's data and status before and after core accepts B. No early ACK or stale status. One complete payload for the accepted request only. Verify a clean subsequent GET_DESCRIPTOR and exercise pending software SET_ADDRESS cancellation, a provably earlier status IN where supported, and the RP flash-status path. |
| H13 | Pico 2 W and XIAO RP2040 | Sweep B before an existing AVAILABLE is taken and across IN/OUT publication and abort release. Correlate SETUP_REC, AVAILABLE, BUFF_STATUS and ABORT_DONE with the trace. Record whether a token reaches the old buffer. XIAO RP2040 covers its fitted stepping; earlier B0/B1 require separate silicon for evidence. |
| H14 | CH32V203 board for USBD (PMA), CH32V307 evaluation board for USBFS and USBHS | PMA: verify CTR_RX hold and SETUP reception with idle RX NAK, then sweep later TX/RX VALID and PMA capture. USBFS: send SETUP while TRANSFER is held and on W1C release, measure whether its capture and next token are interlocked, and verify SETUP works with ordinary OUT NAK. USBHS: sweep standalone SETUP_ACT and co-latched TRANSFER around TX/RX ACK and shared DMA, and include a release with an unrelated endpoint completion. Send SETUP with USBHS RX NAK across open and reset/release. Every run checks B's exact bytes and the first data/status handshake. Instrument latch, callback entry/exit and clear. Record worst observed latch-to-clear and the spacing of the host controller's own SETUP attempts (USB 2.0 §10.2.6, three at most), which bounds the PMA hold in the timing table, and apply the 50/500 ms standard-request limits in the timing table. H14 qualifies the [WCH control-write guard](#wch-control-write-guard); it does not decide whether control writes are served. A run passes the guard when no capture the trace shows superseded, mixed or carrying another request's bytes reaches core other than through the residual edge named for that controller, and every replacement the guard can observe retires the capture. A delivery the guard should have seen fails it and returns the guard to design; a residual-edge delivery is recorded with its timing. The capture probes below stay informative: they bound the residual edges for the boards and hosts run. PMA still re-enumerates on a possibly swallowed SETUP latch, and USBHS treats a SETUP_ACT relatched over a copy as replacing it. Observed, with a Linux host through a hub: on CH32V203 (PMA), a SETUP sent while an ordinary OUT's CTR_RX was held got no handshake, and the same SETUP sent again after the clear was served; on CH32V307, a SETUP during a held bulk TRANSFER wrote the EP0 buffer within the hold on USBFS, and latched SETUP_ACT within it on USBHS at full and high speed. On PMA, releasing a SETUP's hold and arming RX VALID in one write fails, because a data OUT during the hold is acknowledged, overwrites the slot and flips DTOG_RX, while an IN changes nothing (hypothesis S3; [WCH PMA SETUP slot against a merged data stage](#wch-pma-setup-slot-against-a-merged-data-stage)). On USBFS, a SETUP sent while an earlier SETUP's TRANSFER was held wrote the EP0 buffer within the hold, was read by the earlier SETUP's copy, and got no TRANSFER of its own after the W1C. |
| H15 | XIAO nRF52840 | Extend the Nordic EP0 probe to bracket EP0RCVOUT, EP0STATUS and IN DMA END with new SETUPs. Sweep the first OUT/IN/status token, including no-data B and replacement from SIZE.EPOUT[0] to the final OUT DMA write. Record its response relative to dispatch/accept and the confirm STALL. Repeat with hardware SET_ADDRESS as B and verify normal address progression. Status: the OUT-capture part (probe case `e_outcap`) passed on a XIAO nRF52840 with a Raspberry Pi 3 B Linux host (dwc_otg) through its LAN9514 hub: an 8- or 64-byte control write A, a replacement B with and without data, swept before, during and after the SIZE.EPOUT[0], STARTEPOUT[0], ENDEPOUT[0] copy, with and without a gap at SIZE→START and at END→check. Every copy with a clean post-copy check held A's whole packet with its length, and replacements were seen in each phase. The port delivers such captures and retires the rest; the STALL it requests for them is withheld by the latched replacement or reset. The hub path limits that timing evidence: a host on a root port or a token-level host may reach other token timings. The confirm bracket with the 256-cycle confirm (`e_bracket`) and hardware SET_ADDRESS as B (`e_addr`) passed. Open: the carry-over race (`e_carry`, a stale action written with EP0 idle or after an abandoned A, reaching B) was not reached in the sweep, and neither was the bracket's control without the confirm. |

H14 capture qualification probes:

| Controller | Stimulus | Observation and pass criterion |
| --- | --- | --- |
| PMA | Accept A's ordinary OUT and hold CTR_RX. Send B after the last EPR check and before or on the write-zero clear. Sweep the boundary using instrumented firmware and a token-level host. | Correlate B's handshake, the SETUP bit, CTR_RX, count and PMA words on both sides of clear. Pass only if B is unacknowledged and retries, or is acknowledged with an intact, independently pending capture after the old clear. An ACKed B whose only latch disappears fails. A may be delivered only if its bytes, count and ownership remain proven. |
| USBFS and USBHS, each separately | While A's ACKed ordinary OUT still owns TRANSFER, send another ordinary OUT with different length and marker bytes. Sweep before the first status/length read and through the last DMA load. Vary the follow-up PID to exercise both TOG_OK values. Keep a run with no follow-up as a control. | Confirm the follow-up gets busy NAK. Record token, TOG_OK, RX length and DMA bytes, correlating them with A's bus ACK and the follow-up. Pass only if the HAL can identify A by a completion-specific observation and recover A's exact length and bytes despite the follow-up. Unchanged TRANSFER or a stable second sample of a live field alone is insufficient. A change in TOG_OK is allowed only if the chosen proof is independent of that bit. |
| PMA DTOG_RX | Hold a SETUP's CTR_RX while the host sends data OUTs, and separately while it sends an IN control; arm RX VALID after the release with and without the explicit DTOG_RX write. | Record DTOG_RX before and after the hold and the first data packet's handshake. Settles whether the flip comes from the bus or the probe's writes. The explicit arm must accept the host's DATA1 in both. Observed on CH32V203: the flip comes from the bus; the OUT is acknowledged at NAK and merged into the slot (S3). H17 tests the rule that answers it. |
| USBHS SETUP_ACT to bytes | While a bulk OUT holds TRANSFER, send a SETUP with distinct bytes. From SETUP_ACT seen, record every change of INT_FG and the EP0 buffer's first word, and run the port's SETUP_ACT copy before and after that record. | Gives the delay between SETUP_ACT and the buffer write in either order, sampled finer than the settle interval's lower bound (the earlier probe's sampler, at about 5 µs, could not order them), and so the value that replaces the provisional settle interval. Pass when, with that interval, the port's SETUP_ACT branch dispatches only the new bytes and the EP0 OUT capture's delayed re-read retires every capture the SETUP overwrote. The delayed re-read is required whatever this probe shows; the probe sets its interval. |
| USBFS SETUP over a held capture | While A's EP0 OUT data packet holds TRANSFER, the host abandons A and sends B, swept from A's ACK through the port's two samples; repeat for B's SETUP copy against a later C. | Record A's delivered bytes and length, B's marker and dispatch count. Bounds the residual edge: a delivery of B's bytes as A's data is counted with its delay from A's ACK, and every write between the samples must retire A. Observed on CH32V307 for the SETUP-over-SETUP part: B's bytes were written into the buffer during A's held SETUP TRANSFER, A's copy read them, no TRANSFER for B followed the W1C, and B was answered once. The EP0 OUT data part, and an EP0 IN TRANSFER held the same way, are open ([open questions](#open-questions)). |

Passing a sweep bounds observed behavior for those boards and host timings; it does not
close an edge. Close an unproved hardware edge only with a documented interlock or a
hardware design that enforces equivalent ordering. A path served before that, as WCH
control writes are, is contained: its design names the guard, the residual edge and what a
residual event does, the probes stay informative, and the port does not claim the strict
invariant.

## CDC ACM terminal sessions

This section specifies `core/src/core/usb/drivers/CDC.zig:Runtime` for the bulk pair on
each CDC ACM function. Configuration retirement still owns reset, detach and reconfiguration.
DTR retirement is narrower. It discards a terminal's unread and unsent data while keeping the
configuration, endpoint addresses, halt and USB data sequence. Other functions and CDC's
notification endpoint keep their existing lifetimes.

### Boundary and host contract

Retire the bulk pair at both handled DTR edges. A fall (1→0) closes the session and
withdraws the old IN packet, whether it is armed, queued in the HAL or already acknowledged
by the host as the fence takes ownership. While Closed, drain and discard OUT and rearm.
A rise (0→1) retires the pair again, including any old OUT acknowledged after the fall.
On the in-place path, complete this work before accepting the rise's SETUP. The first
rise also starts a new generation. On RP2350, RP2040 B2, Nordic and SAMD21 it also retires
any pre-DTR stream payload; on WCH, and on every `retire_by_detach` port, the first rise from
Initial calls no hook and keeps the pre-DTR stream.
The controlled-detach path uses the fresh attachment as its isolation boundary. On WCH a fall takes that path when
output is in flight, and an edge on USBHS, a rise from Closed included, takes it at the OUT
tripwire. Every other WCH edge that calls the hook retires in place on a controller whose
in-place path H21 and H22 have selected, and detaches at every fall on any other
([WCH retirement](#wch-retirement-without-a-fence)). Until that edge, initial low DTR retains
stream I/O, including when the host sends only RTS changes. A host that never sends an
edge stays in the same generation until configuration retirement. After a real fall, a host
must raise DTR again to reopen. A repeated DTR level is inert. Validate class/interface OUT,
the communication interface, and zero `wLength` before changing DTR bit 0.

A qualifying reopen requires a **device-observed fall followed by a device-observed rise**.
A clear that times out or fails before the device handles it leaves the old session live.
A later DTR-high request can succeed at the same level without retiring anything. A host
must establish the fall, then wait for the genuine rise status before issuing new-session
bulk I/O. A failed clear followed only by DTR high gives no isolation guarantee. Old OUT
may complete after the fall, and an old read may take IN up to withdrawal. The host must
finish or cancel and join old-session requests before sending the rise SETUP. Otherwise
a late old write can masquerade as new data and an old read can take a new reply.
This requires no bulk drain before the fall.
Bytes already copied to a host or application buffer stay with that consumer. CDC PSTN
1.2 §6.3.12 defines a line-state request. It supplies neither a bulk ordering guarantee
nor an identifier for bulk packets. [CDC PSTN 1.2 §6.3.12](https://www.usb.org/document-library/class-definitions-communication-devices-12)
and [USB 2.0 §§5.5, 5.8, 8.5.3, 8.6](https://www.usb.org/document-library/usb-20-specification).

**Link-fault limit.** If the final packet is received but its ACK is lost, the receiver
advances its data toggle while the transmitter retains its previous toggle. USB duplicate
detection assumes the transmitter retries the same payload. If retirement abandons that
retry, the receiver can ACK and discard the first new packet as a duplicate. For IN the host can receive the final packet, complete its request
normally and join it even though the device missed the ACK. For OUT the device can
accept the final packet while the host misses its ACK and cancels the write. DTR and
request completion do not reveal the peer's toggle state. Session
isolation still applies, but delivery after reopen assumes a synchronized link sequence.
[USB 2.0 §8.6](https://www.usb.org/document-library/usb-20-specification).

| Host | Evidence | Consequence |
| --- | --- | --- |
| Linux cdc-acm | In v7.3, `acm_tty_close` calls `tty_port_close`. `tty_port_close_start` waits only up to `closing_wait` (or skips the wait). `acm_tty_chars_in_buffer` accounts for outstanding write buffers. `tty_port_shutdown_locked` lowers DTR/RTS under HUPCL via `acm_port_dtr_rts`, then invokes `acm_port_shutdown`. `acm_poison_urbs` poisons both write and read URBs in shutdown. [tty_port.c](https://github.com/torvalds/linux/blob/v7.3/drivers/tty/tty_port.c) and [cdc-acm.c](https://github.com/torvalds/linux/blob/v7.3/drivers/usb/class/cdc-acm.c) | A successful drain settles the write side only. With a timed-out drain, an old OUT can still retry after the fall. Old read URBs can take IN until poisoned. A serialized last close followed by reopen with HUPCL can meet the narrower ordering if the device observed the fall, the rise status succeeds and I/O is from the reopened handle. `acm_port_dtr_rts` returns void, so the open result alone is not proof of that status. Explicit DTR toggles on a live handle require the caller to settle the old requests before new I/O. Without a DTR edge, the device keeps the same session. |
| Windows usbser.sys | Microsoft documents the CDC driver and explicit SETDTR/CLRDTR. The public driver page and serial control API give no ordering between close, outstanding bulk I/O and DTR status. [USB Serial Driver](https://learn.microsoft.com/en-us/windows-hardware/drivers/usbcon/usb-driver-installation-based-on-compatible-ids) and [EscapeCommFunction, dwFunc](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-escapecommfunction#parameters) | Qualify an actual close/reopen trace. An application that controls DTR explicitly must join old asynchronous I/O and verify a device-observed fall and a successful raise before new I/O. |
| macOS AppleUSBCDCACMData | Apple's public USB Device Interface Guide, “USB Device Overview,” describes CDC support. The public AppleUSBCDCDriver archive is historical (AppleUSBCDCDriver-4122.4.1, 2012) and does not establish close order for current macOS. [Guide](https://developer.apple.com/library/archive/documentation/DeviceDrivers/Conceptual/USBBook/USBOverview/USBOverview.html) and [Apple driver tags](https://github.com/apple-oss-distributions/AppleUSBCDCDriver/tags) | Verify the observed DTR fall, completed rise status and I/O order for the actual terminal and macOS version. |

CDC relies on the [EP0 stale-arm prerequisite](#ep0-stale-arm-prerequisite). A rise cannot
admit new-session traffic until the host takes status for that specific, accepted SETUP.
CDC does not wait for status completion. An abandoned status does not defer data handling
or IN termination.

### Session phases

| Phase | Hardware doing | Entered by | Left by | Transition owner |
| --- | --- | --- | --- | --- |
| Absent | Configuration owns teardown or scheduled reattach | Init before configuration, reset, detach, unconfigure | Successful configuration init to Initial | Core/HAL |
| Initial | Normal stream I/O, DTR low | Configuration init | First rise or teardown | CDC callback/core |
| Retiring | Both bulk directions being retired | Valid DTR edge that needs retirement | Success, controller reset or controlled detach | CDC callback and HAL |
| Closed | OUT receives and discards, IN idle or halted | Successful fall | Rise or teardown | CDC callback/core |
| Open | Normal bulk service | Successful rise | Fall or teardown | CDC callback/core |
| Fault | Controller stopped, no live data endpoint | Withdrawal or submission fault | Reset/detach and fresh configuration | HAL recovery owner |

### Session ownership

| State | Writer and serialization | Reader and lifetime |
| --- | --- | --- |
| DTR, phase, generation | CDC SETUP dispatch, configuration init/teardown by core | Foreground `session()` snapshot while the configuration is valid |
| RX payload and cursors | Foreground `read` in Initial/Open, boundary callback clears. Closed RX handler reads to scratch and discards | Foreground in Initial/Open. Bytes already copied belong to the caller |
| OUT completion and listen | HAL owns the armed/completed packet. CDC consumes one completion per listen | Foreground in Initial/Open, CDC completion callback in Closed |
| TX payload, readiness and ZLP | Foreground writes/flushes. CDC IN handler manages completion/termination. HAL owns each accepted packet until completion or retirement | Initial/Open only. A retired packet or ZLP has no later completion |
| Line coding and notification | Existing control/data handlers | Existing consumers for the configuration lifetime |
| Close record: wrapping counts of all closes and of closes at the touch rate | CDC SETUP dispatch at a valid DTR fall, before retirement starts ([Close record](#close-record)) | Foreground `closes()` while a runtime is configured. The storage is the function's driver allocation in `DeviceController.driver_alloc`. It is zero at image start and outlives every configuration, bus reset, controlled detach and controller re-init after it |

`session()` returns a `Session` snapshot: phase, DTR, an opaque wrapping generation and a
transmit-idle observation for that identity, with `eligible()` true in Initial and Open.
While the device interface is not live (a revoked configuration, below) the snapshot reports
Fault. Transmit idle requires no staged bytes, HAL-owned IN
packet (including a deferred packet), or owed or armed ZLP. A completion observer
must also verify eligibility and identity. Idle alone does not acknowledge delivery. Every foreground caller
pairs it with core's `DeviceController.get_configuration_generation()`. The
core counter advances at accepted configuration selection or retirement, including
same-value SET_CONFIGURATION, reset and detach. Rejected SET_CONFIGURATION preserves
it. Preserve the counter across the current `on_bus_reset` controller initialization
and advance it once for that event. All HALs notify core of attachment loss or retirement,
even if poll processes detach and reconfigure together. The core accessor supersedes the
RP2xxx/Nordic port counters as the identity source for CDC. No Runtime pointer comparison
or temporary `ep_close_all` observer is needed. If an application destroys the controller
object itself, discard all borrowed state before reuse.

Reacquire the runtime after poll and discard application state on either change. WCH's
CDC echo writer and `usb_console` compare this core snapshot directly, including when WCH
reuses the Runtime address. `sd_card` and `ethernet_echo` bind their queued log bytes to the
same snapshot (`usb_console.QueueOwner`) and clear them when it ends. Unread CDC data and submitted CDC writes
cannot cross a successful boundary. `discard_rx()` remains for an application that abandons
input within one session (the OpenThread RCP's pseudo-reset), and has no role at a boundary.
Poll dispatch and foreground are serialized as in the Entry points table. For ISR ports
defer dispatch/retirement to foreground if a fence can wait. Otherwise serialize the entire
transition, snapshots, staging and publication, including completion reentrancy. Atomic
ready flags alone cannot protect a multi-field transition.

### Session events × phases

| Event | Absent | Initial | Retiring | Closed | Open | Fault |
| --- | --- | --- | --- | --- | --- | --- |
| Valid DTR fall | No runtime | Already low, ACK | No nested dispatch | Already low, ACK | Record the close, then retire both, then Closed, or detach | Device off bus |
| Valid DTR rise | No runtime | Retire both, then Open in-place. On a `retire_by_detach` port enter Open in the same stream generation, with no hook call | No nested dispatch | Retire both, then Open | Already high, ACK | Device off bus |
| Same-level line state, other class request/data | No runtime | Existing handling | Serialize after transition | Existing handling | Existing handling | Device off bus |
| OUT completion | Ignore old lifetime | Set ready | HAL consumes old latch without callback | Consume packet, discard, rearm immediately | Set ready | Suppress |
| IN completion | Ignore old lifetime | Complete or submit owed ZLP | HAL accounts for ACK without callback | No data IN owned | Complete or submit owed ZLP | Suppress |
| Notification completion | Ignore old lifetime | Mark ready | Preserve for normal dispatch | Mark ready | Mark ready | Suppress until new lifetime |
| Halt set or clear | No open endpoint | Existing rules | Serialized after retirement | Existing rules, Closed drain still consumes a pending packet | Existing rules | Device off bus |
| Suspend/resume | Core/HAL event | Preserve state | Reset wins, no nested callback | Preserve state | Preserve state | Recovery owns controller |
| Reset, detach, reselect | Prepare fresh lifetime | Retire lifetime | Exit without acceptance. Next poll consumes reset and retires the runtime | Retire lifetime | Retire lifetime | Recover through fresh configuration |
| EP0 status or supersession | Core/HAL control lifetime | No session action | No status yet accepted | No session action | No session action | Device off bus |

For in-place retirement, on either edge enter Retiring and abandon CDC RX/TX staging,
old OUT readiness and any deferred flush or ZLP obligation. Retire OUT with a new max-packet listen and retire
IN without a replacement packet. On success reset CDC's cursors and IN readiness, advance
generation once, record DTR and publish Closed or Open before replying. A fresh OUT accepted
after the first arm at a fall belongs to Closed and will be drained or caught by the rise.
If the HAL encounters a controller fault, it stops the whole device before the callback can
report success. There is no rollback and no success response after hardware teardown.

### Session entry points × phases

| Entry point | Absent | Initial | Retiring | Closed | Open | Fault |
| --- | --- | --- | --- | --- | --- | --- |
| `session()` | No runtime | Current generation and Initial | Foreground cannot interleave | Current generation and Closed | Current generation and Open | Fault if still visible before configuration is invalidated |
| `closes()` | No runtime; the record waits in the driver allocation for the next runtime ([Close record](#close-record), Reading) | The record since image start, closes from earlier configurations and attachments included | Foreground cannot interleave | The record, this session's close included | The record | The record, including a close whose retirement revoked the configuration, if still visible |
| `available`, `read` | No valid pointer | Existing behavior | Foreground cannot interleave | Zero | Current-generation data only | Zero if still visible |
| `write` | No valid pointer | Existing accepted prefix | Foreground cannot interleave | Consume and discard entire slice | Existing accepted prefix | Consume and discard if still visible |
| `flush` | No valid pointer | Existing buffered-data result | Foreground cannot interleave | True, nothing queued | Existing buffered-data result | True if still visible |
| `init`, teardown | Init fresh generation and listen, bind the close record kept in the driver allocation | Teardown invalidates pointer | Reset can invalidate, no nested init | Teardown invalidates pointer | Teardown invalidates pointer | Init only after recovery |
| `class_request`, `class_data` | No dispatch | Validate and apply session event | No nested dispatch | Validate and apply session event | Validate and apply session event | No successful control response |
| Endpoint handlers | No dispatch | Existing handlers | Old events reconciled in HAL | Drain OUT, no data IN completion, notification normal | Existing handlers | Suppress |

`write` counts local consumption, including discard while Closed. Empty slices consume zero.
`flush` reports whether class staging is empty. Neither is proof of delivery. Callers that
track delivery or hold output across polls must check eligibility (Initial or Open)
before counting progress, and compare configuration and generation again after each poll.
Delivery checks also require all accepted IN packets and their ZLP complete in that same
generation. A newer generation's idle flag cannot acknowledge an earlier report. A blocking
helper exits promptly on Closed, Fault or identity change. A nonblocking producer can discard
and continue. Neither waits for `write` to make progress while Closed.

### Close record

A consumer that acts on how the host closed the port, such as the return to a bootloader when
the port is closed at 1200 baud, reads an event the driver recorded at the close, not the
session state it samples later. The session snapshot cannot carry that event:

- When the fall retires by detach (at every fall on RP2040 B0/B1; on WCH at a fall with
  output in flight, at the USBHS OUT tripwire, and at every fall on a controller whose
  in-place path is not yet selected), it stops the function before the runtime publishes Closed. The device re-enumerates, and the next runtime starts Initial in a new
  configuration, with generation 0 and the default line coding. A sampler sees DTR high in
  one configuration, then no runtime, then DTR low at the default rate in another
  configuration, which no rule over the snapshot can tell from a plain reattachment.
- When the fall retires in place, a close and a reopen, or a close and a new SET_LINE_CODING,
  between two samples leave a snapshot with DTR high or another rate. A consumer that is
  not called after every poll misses them: a blocking write helper polls USB itself.

**What is recorded.** `CDC.Closes` holds two wrapping `u32` counts. `count` advances once at
every valid DTR fall. `touches` advances at a valid fall dispatched while the `dwDTERate` of the
runtime's line coding (CDC PSTN 1.2 §6.3.11, Table 17, as the host set it with SetLineCoding,
§6.3.10) equals `CDC.touch_bit_rate`, 1200 bit/s ([The 1200-baud touch](#the-1200-baud-touch)).
A valid fall is a SetControlLineState (§6.3.12, Table 18, D0) that passes the checks in
[Boundary and host contract](#boundary-and-host-contract) and clears DTR while it is high, the
same edge that ends an Open session. RTS changes, a repeated low level and a rejected request
change neither count.

The record states what its consumers act on, so that no later close can hide a touch. A form
that keeps no rate in CDC, such as the rate of the latest close, loses a touch that another
close follows before the consumer reads; a bounded history of rates loses one when it
overflows. A rate set per function in the driver configuration would give the same count with
an option that no consumer needs. `count` serves a consumer that acts on any close.

**When.** `set_control_line_state` advances the counts first, before `retire(.closed)` calls
`ep_retire`. A fall whose retirement returns `Detached` or `Unavailable`, or whose status the
host never sees, is still a close the device observed; the record keeps it whatever happens to
the attachment afterwards.

**Ownership and lifetime.** The record lives in the CDC function's driver allocation, beside
its packet buffers: `driver_info` declares `Alloc` as a struct of the record and the buffers,
`initial_alloc` gives zero counts, and core's `init_with_alloc` route passes the allocation to
each new runtime, which keeps a pointer to the record and never resets it. The allocation is a
field of `DeviceController` (`driver_alloc`), not of the configuration: `process_set_config`,
`on_bus_reset` and the software retirement after `Detached` drop the runtime and leave the
allocation. The HAL's fresh init after a controlled detach rebuilds its own state and not the
controller's. So a close recorded under one configuration is read under the next, on every
port.

The record starts from zero once, at image start, with the controller's `.init` value. An
image that keeps RAM across a reset applies `.init` again itself before its first poll, as the
RP2040 low-power self-test does after a watchdog reset; that is the same start. An example that
rebuilds a controller from `.init` after image start carries `driver_alloc` across, as it
carries `configuration_generation` so that the old configuration never comes back. In the
nRF5x examples that is `cdc_console.poll`, which rebuilds the controller when the HAL stopped
the function on its own (a fault stop; an EasyDMA quarantine takes the same path only in host
tests, because on target it resets the system) and core still holds the configuration. VBUS loss does not take that path: the HAL's poll calls `on_bus_reset`
(Nordic lifetime in [Invariants](#invariants)), which leaves the allocation as any bus reset does.
The nRF5x `usb_hid` example rebuilds a controller that has no CDC function, so it holds no
record.

**Reading.** `Runtime.closes()` returns a copy of the record. With more than one CDC function,
each has its own record. The record is written only inside SETUP dispatch, which the
[Session entry points](#session-entry-points--phases) serialize with foreground, so a
foreground copy is never torn. A port that dispatches SETUP from an interrupt reads it under
the same serialization as `session()`.

A consumer reads the record only through a runtime, as it reads `session()`, so after a fall that
retires by detach a touch is acted on at the first poll of the next configuration. The
design keeps that wait rather than a second read path into the allocation during the hold: the
allocation is core's per-driver storage, which consumers do not reach without a runtime (the
`cdc_console.poll` carry moves the allocation whole and reads no field of it), and a
second path would need its own rules for naming a function's field and for the Absent phase.
The wait loses nothing, because the record outlives the hold. A device that no host configures
again does not act on the touch; the QT Py's `Guard` limit still returns it to the loader.

**Consumer rule.** A consumer keeps the `touches` it last acted on, starting from zero. The
record starts at zero with the image, so every touch in it belongs to this image, one from
before the consumer's first read included. A read whose `touches` differs from the kept one is a
request, whatever came after the touch: another close at another rate, a reopen, a new
SetLineCoding or a re-enumeration. Compare for equality only; a wrap hides a touch only after
2³² of them, each a control transfer, and after a fall that retires by detach also a re-enumeration. The rule
needs no configuration or session identity.

#### The 1200-baud touch

Host tools ask a board with a USB bootloader to enter it by opening the port at 1200 bit/s and
closing it. The Arduino tools' `Touch1200bps` opens the port at 1200, clears DTR (not on
Windows, where the close clears it) and closes it, "used on many Arduino (and compatible)
boards as a signal to put the MCU in bootloader mode". The rate is a de facto convention of
those tools and the bootloaders that answer them, in no USB class specification, so CDC names
it as `touch_bit_rate` and cites it ([Prior art](#prior-art)). The touch reaches the device as
a valid fall only if opening the port raised DTR first; H20 checks that on Linux and Windows.
The examples that honour the touch are the two rows of the
[Consumer trace](#consumer-trace-1) that cite this section.

The prior art acts on DTR low as a level, at each request; this design counts only a fall from
Open. Adafruit's TinyUSB core acts on any SetControlLineState with DTR clear. Arduino's SAMD core
tests the rate and DTR at each SetLineCoding and SetControlLineState: it starts a delayed reset
when the rate is 1200 and DTR is clear, and cancels a pending one at any request of either kind
that fails the test. The fall is the session machine's one close event, and a repeated low
level is inert in it (the §6.3.12 row of [Spec rules](#spec-rules-1)); a level test
would also take a SetLineCoding to 1200, or a repeated clear, sent while the port is closed,
as a touch although the port was never opened at 1200. The driver keeps no timer, so nothing
can cancel a touch; the consumer acts after the poll in which it came.

### Endpoint retirement hook

Add `DeviceInterface.VTable.ep_retire(interface, endpoint, replacement_out_len)` for
an open non-control bulk endpoint. Return `error{Unavailable,Detached}!void`.
`Unavailable` means a bus reset has latched and revoked the old configuration. The
hook returns `Detached` after stopping the whole USB function. On RP2040 B0/B1 it does so
on the first retirement call at the fall, without a direction-local mutation. On WCH it does
so on the IN call when output is in flight, after the OUT call has retired in place, and on
USBHS also on the OUT call at its tripwire
([WCH retirement](#wch-retirement-without-a-fence)). A recoverable whole-controller stop after partial retirement returns the
same result. If ownership cannot be established and hardware remains live, first
use the whole-device stop path below. The RP2xxx abort fault remains fatal after
the stop. The CDC pair must expose either in-place retirement or the controlled detach result
below. In-place retirement that takes a fence on an endpoint the SIE can still serve must be
qualified ([Retirement qualification probes](#retirement-qualification-probes)); WCH's in-place
path takes no fence and is selected by the hardware tests its section names instead. The VTable slot can be absent for a controller used solely for non-CDC
configurations. `CDC.init` asserts that the slot is present. An invalid endpoint,
direction or capacity violates the caller contract.

Classes call the hook through `DeviceInterface.ep_retire`, which records a failure in the
interface's `lifetime` (`live`, `unavailable` or `detached`) before returning it. A port that
finds the configuration revoked outside the hook (a submission that finds a latched reset,
below, or a stop the port makes on its own) records it with `DeviceInterface.revoke`. That
changes only the lifetime: core's `drivers()` still returns the runtime (CDC reports Fault
through `live()`), and `get_configuration_generation()` changes when the port's next reset
branch calls `on_bus_reset`. `live()` is the one check every HAL poll makes
after each core callback, and the check CDC and core make before touching a data endpoint.
`detached` is never downgraded to `unavailable`. The port's reset branch, and its fresh start
after a controlled detach, set `lifetime` back to `live`. The port sets `retire_by_detach`
before attachment when `ep_retire` can end a session by controlled detach: at every fall on
RP2040 B0/B1, and on WCH at a fall with output in flight, at the USBHS OUT tripwire at either
edge, and at every fall on a controller whose in-place path is not yet selected.

The OUT call supplies a max-packet replacement length. Retire old payload, old reported
readiness, old unreported completion and any additional hardware slot, then arm one empty
listen in hardware. Closed uses ordinary consume/rearm for every reported OUT. An OUT
slot filled after retirement belongs to the generation being installed. On Nordic, the
HAL can ACK a second packet after copying the first, before foreground reads and rearms.
The second stays in the HAL until the next listen, which reports it once. In Closed the
discard callback supplies that listen immediately. The IN call
supplies null. Retire every arm or HAL-deferred packet accepted by `ep_writev`, including
an armed or deferred zero-length packet. Reconcile any host ACK before discarding the old
completion to preserve the controller's USB sequence. When hardware reports the host took
the packet, retire ownership and suppress its callback. An unused arm consumes no PID.
Retirement cannot retract bytes already delivered.

Call from serialized SETUP dispatch in poll. Preserve halt and the data sequence, including
on a halted endpoint. Reuse the same fenced discard primitive for `clear_and_retire_out`
where available, with DATA0 and clearing STALL done before releasing ownership. An ordinary
halt or clear has the existing [Endpoint halt](#endpoint-halt) contract. On a halted OUT
during retirement rewrite the real listen empty with the same halt and correct next PID.
There is no synthetic response buffer or software-parked listen. If SET_FEATURE finds a
completed OUT, preserve its payload, length and event until the ordinary read path (including
the Closed callback) consumes it. That read rearms an empty real buffer, preserving STALL
and the next PID. The interval when an OUT is halted and no buffer is AVAILABLE retains the
existing unverified H3 response. Once the real empty listen is published, test actual STALL
on wire and DATA0 following clear. On IN, preserve STALL while retiring the payload and
completion, leaving a healthy endpoint idle even though a halt can defer bus delivery.

**IN acceptance.** For a healthy open idle data IN endpoint within its advertised packet
size, Packet lifetime requires transfer of ownership before the submission returns.
This includes ZLP, and HAL-deferred ownership counts as acceptance. CDC marks the operation
busy before calling `ep_writev`; the port owes a completion unless retirement or configuration
loss intervenes. CDC never interprets a zero count as a ZLP acceptance bit. In this path
an unexpected busy/refusal or ambiguous DMA result is a HAL fault. It must synchronously
stop the device before returning a refusal to CDC's idle submission path. Use the port stop action and fatal/reset path for a live contract violation, regardless
of whether submission is from a foreground write or a completion callback. If hardware
has already reset, it has revoked the old endpoint lifetime. The port calls
`revoke(.unavailable)` and returns zero without arming. Revocation, not the count, carries the
outcome, so a zero from a refused ZLP needs no other encoding: CDC ignores the count of a ZLP
submission, and its full-length check on a data submission holds only while the interface is
live. Leave the class submission busy and emit no synthetic completion. A foreground caller
sees Fault from `session()` at once, and `available`, `read`, `write` and `flush` treat the
runtime as ineligible. A submission made from a completion callback returns into the HAL
poll, which finds the interface not live after that callback and exits without walking the
rest of its saved event snapshot. The next poll's reset branch runs first and invalidates the
runtime before any further USB data submission. Do not infer delivery during that gap.
The new generation owes only its own termination. A data write on an interface that is not
live returns zero without touching the endpoint, on every port. On Nordic a data write while
the port is not attached revokes `detached`.

### Controlled detach when in-place retirement does not qualify

Select the mechanism for the controller and silicon revision before attachment. A failed
fence qualification, or on WCH an in-place path that H21 and H22 have not selected, selects
whole-device retirement, never a software attempt to reclaim the ambiguous arm. On a fall the shared callback receives `error.Detached`. The HAL inhibits
the entire function immediately by its controller stop action below, withdraws the
pull-up, and schedules fresh initialization from foreground. It does not publish a
successful fall status on the old attachment. This device-observed fall retires the
session by ending the attachment. The host sees device removal and must open the newly
enumerated device, join old requests, and raise DTR before new I/O. The detach supersedes
the old handle's control request and may be reported to that handle as a failed request,
even though the device handled the fall. After the close the port is absent from the host
until the device has re-enumerated, so a terminal that reopens at once must wait for the
port to return.

Hold the pull-up off for the port's host-visible disconnect interval, with a minimum of
2 ms from actual detach (adopting RP2xxx's existing interval and retaining WCH PMA's
20 ms). USB 2.0 §7.1.7.3/Table 7-13 specifies TDDIS. The firmware deadline is a minimum
hold, not a guarantee of how quickly the OS makes the new terminal available. Each port
counts it so that it cannot end early on its own time base ([Timing budget](#timing-budget)).
RP2xxx holds USBCTRL reset then uses its normal init. Nordic uses the healthy
`USBD.teardown` disable, a hold counted from the poll that sees the disable complete, and
its existing reattach sequencing. WCH applies the SIE
or PMA reset and pull-up controls in the controller table before normal init. An
unexpected live fault in an in-place path still stops the function via the
fault path, including Nordic system reset if EasyDMA is quarantined.

Re-enumeration is an ordinary fresh attachment. Every CDC function starts Initial,
including across later SET_CONFIGURATION requests. On a `retire_by_detach` controller, the
first rise from Initial records DTR and enters Open in the same stream generation.
There is no retirement at that rise because the old terminal's attachment and endpoint
data have already been destroyed. On WCH, Initial also follows a SET_CONFIGURATION without a
detach, and configuration retirement has emptied the endpoints there ([WCH retirement](#wch-retirement-without-a-fence)). Transfers within the fresh pre-DTR stream belong to
the same initial session. A later observed fall ends that attachment. An unrelated CDC
function that never raises DTR can resume its pre-DTR stream after re-enumeration.

A composite host loses every interface on the attachment, not just the closing CDC
function. Core retires all configurations and runtimes after stopping hardware, drops
old completions, and advances its configuration generation without trying to withdraw
ambiguous buffers through normal endpoint cleanup. On re-enumeration the device exposes
the same descriptors with fresh endpoint state and DATA0. Host applications must
reacquire all interface handles. The mechanism is observable and must be qualified for
the composite as well as for CDC-only images. Ordinary close/reopen on a stale handle
is not the fallback contract.

### Reacquiring the controller after detach

The HAL releases the old software owner only after the controller is stopped. Core
invalidation and the detach timer do not run normal hardware teardown on that owner.
The foreground owner serializes the timed restart and runs fresh initialization once.

- RP2xxx: poll does no MMIO while the lifetime is detached. After the hold, with
  RESETS.RESET.USBCTRL held, verify the old `owner_generation` still
  owns USBCTRL, set its `flash_reset_status` to idle and clear the entire global
  `flash_reset` record, including its temporary SETUP target and reboot callback.
  These are RAM-only changes. Do not call `finish_latched_flash_reset`, ordinary
  `Polled.deinit` or `on_bus_reset`. Keep `usbctrl_generation` monotonic. After
  the hold, normal `Polled.init` sees `flash_reset == null`, acquires a new
  generation, and clears/rebuilds DPRAM under the new owner. An old handle no
  longer passes `owns_usbctrl`.
- Nordic: keep the existing driver object and its single MPSL HFXO request. Do not
  call public `USBD.init` again and acquire another request. Invalidate old control,
  DMA bookkeeping and endpoint state using the software reset path after the healthy
  stop, including `in_pending`, OUT flow and open masks. Use the existing disable
  and detach-hold sequence, entering fresh hardware initialization before touching
  endpoint registers. Clear stale events in the new startup before enabling dispatch.
  A quarantined DMA engine still uses system reset rather than reuse of that instance.
- WCH PMA USBD, USBFS and USBHS have per-instance control, endpoint and allocator
  state. Fresh init rebinds the interface and resets the PMA cursor or DMA pool,
  endpoint readiness and the control request tracker. Explicitly reset `control`
  at the start of the new instance. USBHS also initializes `setup_data_transfer`
  and `discard_ep0_setup`, without an old poll tail restoring RX ACK. Consume
  hardware latches under the fresh reset/init path before enabling pull-up and
  dispatch. No old buffer or endpoint pointer survives the rebind. Foreground poll runs
  that fresh init or start once the hold has expired, the pull-up last. A stop the port
  makes on its own, a refused submission on an open idle data IN endpoint
  (`submission_fault`), tells core through `on_bus_reset` right after that fresh init or
  start, before any dispatch (on USBD, before the pull-up).

### Exiting a revoked SETUP

Both `error.Detached` and `error.Unavailable` from `ep_retire` propagate through
CDC's `class_request` and `DeviceController.process_interface_setup` as outcomes distinct
from ordinary ACK/NAK. `on_setup_req` catches them, cancels the control transfer and returns
without a reply. The HAL learns the outcome from the interface's `lifetime`, which
`ep_retire` recorded, so `on_setup_req` keeps its signature and every HAL takes the same
exit: after each core callback, a poll that finds `live()` false returns at once. Do not
reply, stall, run an EP0 or MMIO tail, load deferred IN, or call back on any old endpoint.
This also excludes register access from deferred cleanup.

For `Detached`, core invalidates configuration identity and old runtimes in software
only, with no `on_bus_reset`, `ep_close_all` or class callback. The HAL has stopped
USB and masked old event dispatch. The detach timer and fresh init own the next
hardware access. A fatal reset path that never returns has the same bus-off requirement.

For `Unavailable`, leave the reset latched for the **next poll's reset branch**.
Expose the configuration as unavailable immediately so foreground cannot use
partially retired data: core's `drivers()` returns null and CDC reports Fault. Both
outcomes act at once only because `on_setup_req` receives them from the class request;
a revocation recorded through `DeviceInterface.revoke` alone waits for the reset branch. The reset
branch runs before any pending SETUP or completion dispatch, consumes reset, and retires
the runtime and identity once through normal configuration loss. It never resumes the
interrupted edge. On every port check for reset when acquiring each direction, between
the two retirement calls, and before and immediately after publishing each replacement
state. Reset wins even when it latches during a publication. In that case discard the
publication as part of reset handling and never dispatch its completion.

**Reset at reply publication.** Only the hook reports `Unavailable`. A reset that latches
after the last hook returned finds the edge complete: the runtime already holds the new
phase and generation. Core guards the reply: immediately before publishing status it checks
`control_current()`, the port's `ep0_current()`, which reports a latched reset as well as a
superseding SETUP. A request that fails that check gets no reply, and nothing reports
`Unavailable`, because the reset branch retires the completed edge as ordinary
configuration loss. A reset that latches after that check and before the arm is the EP0
stale-arm prerequisite's case: the port's EP0 arm is owned by the request and the reset
branch withdraws it, so its completion is never dispatched.

**Next-poll recovery.** A poll that begins with `lifetime == .unavailable` (the previous
poll exited after a revocation) runs the reset branch before anything else, and retires
every event that latched with the revoked configuration as part of it. On RP2xxx that is
SETUP_REC and every BUFF_STATUS bit, cleared (W1C) in the reset branch so neither the
SETUP pass nor the buffer-status pass of this or a later poll dispatches them. Polls that
start live keep RP2xxx's ordinary order (SETUP, then buffer status, then reset). A
completion callback that revokes the lifetime on a co-latched reset ends that poll early;
the next poll clears the completions still latched. Nordic's reset branch also runs when the
lifetime is `unavailable` and sets it `live`. Every fresh attachment starts `live`.

| HAL dispatch | Tail skipped on Detached or Unavailable |
| --- | --- |
| RP2xxx `Polled.poll` | EP0 supersession/STALL handling, buffer-status pass and reset/completion callbacks |
| WCH PMA `handle_setup` → `handle_ctr` → `poll` | EP0 STALL, further CTR processing and interrupt flag writes. When the revocation is a reset (lifetime `unavailable`), the held SETUP's CTR_RX is still released so that the next poll's reset branch does not dispatch it again; on a detach (`stop`) nothing is touched |
| WCH USBFS `handle_transfer` → `poll` | EP0 STALL and TRANSFER W1C, including the TRANSFER/TOKEN_SETUP route |
| WCH USBHS `handle_setup` / `handle_transfer` → `poll` | EP0 STALL, TRANSFER W1C and OUT restore on SETUP_ACT alone, SETUP_ACT with bulk TRANSFER, and TRANSFER/TOKEN_SETUP alone |
| Nordic `USBD.poll` | Post-SETUP EP0 task, endpoint-mask writes, `in_pending` loads, later event processing and any deferred restoration that touches the stopped USB peripheral |
| SAMD21 `serve_setup` → `poll` | EP0 STALL, the OUT banks that wait for the end of the dispatch, all endpoint events and the suspend flags. On a detach the restart follows in the same pass |

### Retirement phases and ownership

| Phase | Hardware doing | Entered by | Left by | Transition owner |
| --- | --- | --- | --- | --- |
| Service | Armed, completed, idle, or halted under ordinary rules | Open or successful retirement | Retirement acquires ownership, reset | HAL/SIE |
| Acquiring | A sampled arm can still finish | `ep_retire` | Fence grants ownership, reset or deadline | HAL/SIE handshake |
| Owned | Endpoint cannot take a further data token until publication | Fence or already software-owned endpoint | Consume latch, set response/PID and publish | HAL |
| Failed | Isolated or reset required | Reset takes priority, ambiguous hardware ownership | Hardware reset/recovery | HAL |

| State | Owner during service | Owner during retirement |
| --- | --- | --- |
| Payload memory, length, readiness | SIE while armed, HAL after completion | HAL after fence, no writes before ownership |
| PID and halt | SIE or HAL by controller, core mirrors halt | HAL accounts for success once, preserves halt and next PID |
| Completion flags and cached dispatch | HAL consumes and dispatches | HAL suppresses addressed old completion only, leaves unrelated flags alone |
| Replacement listen capacity | Class requests, HAL records | HAL publishes one empty hardware listen before returning. SAMD21 notes it, and opens the bank when the SETUP dispatch has returned |
| Deadline and fence | No retirement wait | HAL bounds the wait and owns reset-required failure |

### Retirement events × phases

| Event | Service | Acquiring | Owned | Failed |
| --- | --- | --- | --- | --- |
| OUT/IN transaction completes | Normal completion | Account for its PID and suppress its callback | No token can consume the retired arm | No class dispatch |
| Duplicate, NAK, or STALL | Existing response | No PID consumption for an uncompleted arm | Fence response, no retired payload | Reset path owns response |
| Fence granted | No action | Take stable endpoint snapshot | Reconcile and discard old payload | No reuse |
| Deadline | No wait | Leave fence in place and enter failure path | No wait | Reset owner handles |
| Replacement publication | Ordinary submission | Deferred until ownership | OUT hardware arm (SAMD21: at the end of the dispatch), IN idle, return to Service | Reject |
| Bus reset/detach | Retire configuration | Reset wins | No stale arm may survive reset | Recover through new configuration |
| Unrelated token/SETUP | Ordinary dispatch | Preserve latch, no nested dispatch | Preserve latch, no nested dispatch | Existing controller reset/error policy |

### Retirement entry points × phases

| Entry point | Service | Acquiring | Owned | Failed |
| --- | --- | --- | --- | --- |
| `ep_retire` | Take the qualified fence, retire in place with no fence where nothing the SIE can serve is written (WCH), or stop the function and return Detached | Same call waits within bound | Reconcile and publish | Unavailable until recovery |
| `ep_listen`, `ep_readv`, `ep_writev` | Ordinary ownership and halt rules | Serialized outside operation | Serialized outside operation | Data pair inaccessible |
| `ep_set_stall` | Existing contract, share internal fence for retiring clear | No nested call | Internal clear may reset PID before releasing | Recovery owns endpoint |
| Poll completion dispatch | Normal handlers | No nested dispatch | Revalidate or invalidate cached addressed events | Exit old poll on Detached or Unavailable, suppress all old callbacks and accesses |
| `ep_open`, `ep_close_all`, reset | Existing configuration contract. On Nordic, `ep_close_all` waits the IN guard once, after its disarms and before its status clear, and `ep_open` adds no wait ([Nordic guard on reconfiguration](#nordic-guard-on-reconfiguration)) | Reset may latch, local operation stops safely | Reset invalidates the publication | Reset first establishes ownership |

### Controller retirement and fault actions

Nordic nRF5x, RP2350, RP2040 B2 and SAMD21 retire in place. RP2040 B0/B1 use
[controlled detach](#controlled-detach-when-in-place-retirement-does-not-qualify) at every
fall. A WCH controller whose in-place path H21 and H22 have selected retires in place unless
the function's bulk IN has output in flight at a fall, or USBHS meets its OUT tripwire at
either edge, and uses controlled detach then; until that selection it detaches at every fall,
as RP2040 B0/B1 do ([WCH retirement](#wch-retirement-without-a-fence)).
A local timeout detects a broken or unproven ownership transfer. It never authorizes
packet-memory access. A fallback that merely stops foreground polling would leave a
live SIE able to serve an old packet. Shut off the entire USB function first, before
logging, panicking or waiting for app recovery. Recovery reinitializes hardware and
creates a fresh configuration. Do not use normal teardown if it touches endpoints
that still lack an ownership grant.

| Controller | Withdrawal and deferred IN audit | Whole-device stop and remaining proof |
| --- | --- | --- |
| RP2350 and RP2040 B2, `port/raspberrypi/rp2xxx/src/hal/usb.zig` | In place. **IN** is retired under EP_ABORT, set while AVAILABLE is set and held until EP_ABORT_DONE within the deadline. DONE is the grant: a transaction in progress, with its STATUS writeback, has ended, and further accesses NAK. Resample the buffer control after the grant. The host took the packet if AVAILABLE reads 0 or its BUFF_STATUS bit is set, which can precede the writeback. W1C that bit alone and write the control with the PID kept if the packet was taken and flipped back if not, so the next write flips it once, and with STALL as the halt says; then release EP_ABORT. **OUT is never aborted**: EP_ABORT held on an armed, un-halted bulk OUT listen ACKs the host's packet and discards it with DATA_SEQ_ERROR (observed on RP2040 B2; not described in RP2040 datasheet Table 429). An empty listen holds nothing of the old session and is kept as the replacement. A completed buffer is scrubbed: wait within the deadline for a STATUS writeback that its BUFF_STATUS bit preceded, W1C that bit alone, then arm an empty listen at the saved capacity with the next PID and the halt, its fields settled before AVAILABLE. **Kept-listen attribution**: an empty OUT listen kept across the boundary whose completion is written back before the boundary's SETUP dispatch ends belongs to the old session and is scrubbed when the dispatch returns; one written back later belongs to the new session. The host sends the new session's OUT only after it has seen the request's status, which is published inside the dispatch. Check for a latched bus reset when acquiring each direction, after the grant and after each publication. `ep_writev` copies to DPRAM and directly arms it. The flash-reset status owner is EP0-only, with no deferred bulk IN queue. [RP2040 datasheet §§4.1.2.7.4, 4.1.2.8.2–3, 4.1.4, E2](https://datasheets.raspberrypi.com/rp2040/rp2040-datasheet.pdf) and [RP2350 datasheet §§12.7.2.1, 12.7.3.7.4, 12.7.3.8.2–3, 12.7.5](https://datasheets.raspberrypi.com/rp2350/rp2350-datasheet.pdf). | Every abort or writeback fence that times out holds USBCTRL in reset before the panic, so the host sees a detach and nothing touches DPRAM after the failed fence. The manuals tie DONE to idle without a numeric DONE bound; the deadline is one frame (1,000 µs). The reset is `resets.reset_block(.only(.usbctrl))`, the controller reset used by `Polled.deinit`, applied without first calling `on_bus_reset`, `ep_close_all` or reading/rewriting DPRAM. It stops the SIE and resets PULLUP_EN. A panic handler that breaks and loops is then safe for the bus. [RP2040 §§2.14, 4.1.4 MAIN_CTRL/SIE_CTRL](https://datasheets.raspberrypi.com/rp2040/rp2040-datasheet.pdf), [RP2350 §§7.5.3 RESETS.RESET, 12.7.5 MAIN_CTRL/SIE_CTRL](https://datasheets.raspberrypi.com/rp2350/rp2350-datasheet.pdf). |
| RP2040 B0/B1, same HAL | Controlled detach. RP2040-E2 says not to use EP_ABORT on these revisions, and an endpoint disable cannot qualify IN withdrawal: an armed buffer can still be rewritten by STATUS. The port reads CHIP_ID.REVISION and sets `retire_by_detach` before attachment. [RP2040 datasheet §§4.1.2.8.2–3, 4.1.4, RP2040-E2](https://datasheets.raspberrypi.com/rp2040/rp2040-datasheet.pdf). | The retire asserts and holds RESETS.RESET.USBCTRL, which stops the SIE and clears PULLUP_EN, and returns `Detached`. A whole-controller stop passed its check on the bench (observed on RP2040). Poll does no MMIO while the lifetime is detached, and after the detach hold it drops the old flash-reset owner in RAM and runs `init` again ([Reacquiring the controller after detach](#reacquiring-the-controller-after-detach)). An unexpected fence failure elsewhere uses the same reset before panic. |
| Nordic nRF5x, `port/nordic/nrf5x/src/hal/usbd.zig` | In place. **IN** ([Nordic IN retirement guard](#nordic-in-retirement-guard)): drop a deferred `in_pending[i]` packet, a zero-length one included, which poll would otherwise load after the SETUP. Disarm the endpoint with nrfx's abort sequence: write 0x7B6 + 2·(n − 1) to USBD+0x800, then OR bit 1 into USBD+0x804 ([nrfx v4.7.1 `drivers/src/nrfx_usbd.c` `usbd_ep_abort`](https://github.com/NordicSemiconductor/nrfx/blob/v4.7.1/drivers/src/nrfx_usbd.c); the PS does not document these registers), leaving EPINEN on. Wait a 100 µs guard: the disarm stops later IN tokens from taking the packet, but a transaction already on the wire still completes, and its ACK latched up to 47.2 µs after the disarm (observed on nRF52840). Then W1C the endpoint's EPDATASTATUS IN bit if set (the host took the packet before the disarm or during the guard: its toggle has moved once, only its completion is dropped), clear ENDEPIN, and read the bit again: set, it is an ACK later than the guard, which stops the function and returns `Detached` (a tripwire; the guard's bound is what excludes a late ACK). Otherwise clear `in_busy` and write STALL again if halted. Never write DTOGGLE or EPINEN: EPINEN off and on alone left a loaded packet to be sent in most trials, and a pending read on a disabled endpoint can fail as stalled ([Disabled endpoints can answer as stalled](#disabled-endpoints-can-answer-as-stalled)) (both observed on nRF52840). **Reconfiguration** ([Nordic guard on reconfiguration](#nordic-guard-on-reconfiguration)): `ep_close_all` turns every data endpoint's EPINEN and EPOUTEN bit off, disarms every IN endpoint, waits the same 100 µs guard once, and only then W1Cs the data endpoints' EPDATASTATUS bits; `ep_open` then disarms, W1Cs and enables an endpoint with no wait of its own. **OUT**: note whether the status bit was already latched and read the toggle (DTOGGLE selected with Nop, then read, as nrfx's `nrf_usbd_dtoggle_get` does). Turn EPOUTEN off and wait a 100 µs guard: a packet on the wire when EPOUTEN goes off latched up to 47.2 µs later, and read before it lands it would be copied twice (observed on nRF52840). A host OUT that arrives inside the guard can fail as stalled (observed on nRF52840), and what the host does next is untested ([Disabled endpoints can answer as stalled](#disabled-endpoints-can-answer-as-stalled)). Then W1C and count a packet that landed, clear ENDEPOUT, release the slot through SIZE.EPOUT, and read the status again for a later one. Each released packet moves the OUT toggle once. A toggle that moved with no late packet seen, or two packets latched through the disabled endpoint, leaves ownership unknown: stop the function (`teardown`) and return `Detached`. Otherwise forget the HAL's copied packet, write STALL again if halted, restore EPOUTEN and publish one empty listen; the toggle is never reset. The endpoint takes a whole packet whatever replacement length is asked for, as `ep_listen` does. Whether a STALL survives EPxEN off and on is not documented, so the port writes it again. A USBRESET or USBREMOVED event at entry, after each step or around publication returns `Unavailable`. [nRF52840 PS v1.11 §§6.35.6, 6.35.8, 6.35.10, 6.35.12–13](https://www.mouser.com/datasheet/3/926/1/nRF52840_PS_v1.11.pdf). | The healthy stop is the whole function: `USBD.teardown` (USBPULLUP off, ENABLE off), the detach hold, then a fresh startup. A stop the port makes on its own, such as a refused submission on an open idle endpoint, tells core through `on_bus_reset` on the next poll, as after VBUS loss. A stop inside `ep_retire` returns `Detached`, and core retires the configuration itself. A missing EasyDMA END resets the system where `run_easydma` detects it, with Cortex-M AIRCR.SYSRESETREQ and barriers as in `hal/radio/ble.zig:nvic_system_reset`, so quarantine never relies on a future poll or VBUS loss. |
| WCH USBFS, `port/wch/ch32v/src/hals/usbfs.zig` | `retire_by_detach` set at init. No bench evidence qualifies an in-place fence on this controller, so `ep_retire` never withdraws an armed packet: with the bulk IN's `tx_busy` set at the IN call it stops the function and returns `Detached`; otherwise both calls retire in place, writing only an endpoint at NAK, and return `Unavailable` at a latched BUS_RST. H21 and H22 select that path on CH32V30x; CH32V20x keeps the stop at every fall until they pass there; with `Config.retire_in_place` false, `ep_retire` stops the function at every fall ([WCH retirement](#wch-retirement-without-a-fence)). | R8_USB_CTRL = RST_SIE \| CLR_ALL with DEV_PU_EN clear, INT_EN = 0 and every INT_FG bit cleared ([CH32FV2x_V3x RM v2.5 §23.2.1.1 and Table 23-2, §§23.2.1.2, 23.2.1.5](https://www.wch-ic.com/downloads/CH32FV2x_V3xRM_PDF.html)). The reset stays held until fresh init; no endpoint DMA buffer is rewritten. |
| WCH USBHS, `port/wch/ch32v/src/hals/usbhs.zig` | As USBFS, selected in place by H21 and H22 at both speeds. In place, it adds the OUT scrub under a held TRANSFER that the hook's own INT_FG and INT_ST read attributes to the bulk OUT, and the OUT tripwire, which stops the function, whenever the toggle has moved and that read does not attribute it. A stop also exits every SETUP route (standalone SETUP_ACT, SETUP_ACT co-latched with a bulk TRANSFER, and TRANSFER with TOKEN_SETUP) without a TRANSFER release or OUT restore. | USB_CTRL = RST_SIE \| CLR_ALL for the 10 µs reset interval, then USB_CTRL = 0: the SIE released with DMA off and DEV_PU_EN clear. INT_EN = 0 and every INT_FG bit cleared, SETUP_ACT included ([CH32FV2x_V3x RM v2.5 §§22.2.1.1, 22.2.1.2, 22.2.1.8](https://www.wch-ic.com/downloads/CH32FV2x_V3xRM_PDF.html)). The SIE is not held in reset through the hold: PB6/PB7 switch to USBIO mode only after RB_UC_RESET_SIE is cleared ([CH32F/V20x_V30x_V31x RM V2.2 §22.2.1.1](https://www.wch-ic.com/downloads/CH32FV2x_V3xRM_PDF.html)), and with the reset held at full speed D+ and D− stayed high (J) through the hold, never SE0, so the host kept the device and the next open failed (observed on CH32V307). Released, the lines read SE0 through the hold and every detach was followed by a bus reset and a configuration (observed on CH32V307). The sequence is WCH's own disable, `USBHS_Device_Init(DISABLE)` in the [SimulateCDC example](https://github.com/openwch/ch32v307/blob/8b3699d9e4eafc3102e382b74266a1165a2bb584/EVT/EXAM/USB/USBHS/DEVICE/SimulateCDC/User/USB_Device/ch32v30x_usbhs_device.c#L194-L196). With DMA off the SIE writes no endpoint buffer during the hold; fresh init resets the SIE again. |
| WCH PMA USBD, `port/wch/ch32v/src/hals/usbd.zig` | As USBFS, selected in place by H21 and H22: the stop with the bulk IN's `tx_busy` set (an armed STAT_TX VALID, or a CTR_TX not yet served), otherwise in place, writing only an endpoint whose STAT is NAK, under `Masked`, with `Unavailable` at ISTR RESET. | CNTR.FRES set with every interrupt mask clear, ISTR cleared, then `usb_port_set(false)` to remove the pull-up ([CH32FV2x_V3x RM v2.5 §21.2.2 item 3, §§21.3.1, 21.3.2](https://www.wch-ic.com/downloads/CH32FV2x_V3xRM_PDF.html)). FRES stays set until fresh init; no PMA payload is touched. |
| SAMD21, `port/microchip/samd21/src/hal/usb.zig` | In place. Take the bank back, IN by clearing BK1RDY and OUT by setting BK0RDY, and wait a 100 µs guard for a transaction already on the wire. Then the CPU owns the bank. **IN**: TRCPT1 set means the host took the packet and the hardware moved the toggle. Clear means it did not, and the toggle stays. **OUT**: drop a received packet and TRCPT0. The replacement listen is noted, and its bank opens when the SETUP dispatch has returned, so it gets no packet of the old session ([samd21-usb.md](samd21-usb.md#withdrawal)). The global NAK of this controller does not hold data endpoints and takes no part in this. | `CTRLB.DETACH` at once, then `CTRLA.SWRST` and the start sequence at the end of the pass, with the pull-up off for more than 2 ms. Only a fault does this, for example a submission on an armed bank. |
| STM32F103 | The example uses its own `usb_internals` and `usb_ll`, outside core's DeviceController. | Its separate PMA EP0 and CDC lifetimes are outside this design. |

**Nordic source and timing scope.** The nRF52840 references above are for PS 4413_417
v1.11. For nRF52833 use PS 4452_021 v1.7 §§6.33.5–10 and 6.33.12–13 (pull-up and
reset, EasyDMA, control/data transactions and register access). Match the silicon revision
to nRF52833 Revision 1 Errata v1.6 or Revision 2 Errata v1.4 (Nordic document
`err_833` for the corresponding revision), including anomalies 187 (USBD enable),
223 (USBD after reset) and 268 (USB wire timing). The existing software poll budgets
are limits on waiting, not measured hardware cutoffs. On each part, measure the
EPOUTEN-disable to last old ACK/latch/slot-fill interval, the disarm's loaded-IN withdrawal
and ACK/completion cutoff, and the stop to physical detach interval for the fallback.
For the separate EP0 prerequisite, measure SETUP takeover and event visibility, task
or DMA publication and the margin to the earliest succeeding host token on each part.
The nRF52840 EP0STATUS bench result does not qualify those other paths or nRF52833.
[nRF52833 PS 4452_021 v1.7](https://comp.anu.edu.au/courses/comp2300/assets/manuals/nRF52833_PS_v1.7.pdf),
[Revision 1 Errata v1.6](https://docs.nordicsemi.com/r/bundle/errata_nrf52833_rev1/page/err/nrf52833/rev1/latest/err_833.html),
[Revision 2 Errata v1.4](https://docs.nordicsemi.com/r/bundle/errata_nrf52833_rev2/page/err/nrf52833/rev2/latest/err_833.html).

### Nordic IN retirement guard

**Hazard.** The disarm stops later IN tokens from taking the loaded packet A, but an IN
transaction already on the wire at the disarm completes after it: its ACK and its EPDATASTATUS
IN bit latch later (observed on nRF52840). A retirement that W1Cs and reads the bit before a
bound on that transaction can miss the ACK, with two effects:

- The racing ACK is accounted for zero times by the retirement, where H12 requires once.
- A bit that lands after the class loads the next packet B1 is taken as B1's completion. The
  bit carries no packet identity: `ep_writev` W1Cs the IN bit and sets `in_busy` before it
  starts the load, so a bit that lands after that is reported by `USBD.poll`'s EPDATA pass,
  which reports any set bit of a busy endpoint, as B1 sent. CDC's IN handler
  (`on_tx_ready`) then marks the endpoint writable and the next write's EasyDMA load, B2,
  overwrites B1 while B1 is still in the endpoint. This needs a submission within tens of
  microseconds of the retirement: a first rise from Initial with a pre-DTR packet loaded and a
  host read pending, followed by a write in the poll that dispatched the rise.

**Bench method** (XIAO nRF52840 Sense, Linux host, `usbmon` recording). A session probe
loads a 64-byte A by EasyDMA with a host read pending, then retires the IN endpoint at a swept
gap after the load, 900 to 1,100 µs in 10 µs steps, to move the retirement across the host's
IN transaction for A; then it sends B1 and B2. The r_in criterion is no old payload after the
retirement, the racing ACK accounted once, then B1 and B2 exactly once in order. Each variant
below, the chosen one and the rejected alternatives, is one retirement sequence the probe runs
in place of the HAL's, with the same disarm as `errata.disarm_in`.

**Decision.** Keep EPINEN on, and wait out a transaction already on the wire before reading
the status:

| Step | Action | Why |
| --- | --- | --- |
| 1 | `retire_check`; drop `in_pending[i]` | Reset wins; poll would load the deferred packet after this SETUP |
| 2 | `errata.disarm_in(i)`; EPINEN is not written | Later IN tokens get NAK. The PS describes that answer for an endpoint EasyDMA has not loaded ("Until new data has been transferred by EasyDMA … the hardware will automatically respond with NAK to all incoming IN tokens", [nRF52840 PS v1.11, USBD](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/usbd.html), Bulk and interrupt transactions); the disarm is observed to bring a loaded endpoint to that state (nRF52840), and its registers are undocumented |
| 3 | Guard: `wait_cycles(6400) catch {}`, the count and helper of `retire_out`'s guard | A transaction on the wire at step 2 completes within it |
| 4 | `retire_check` | A reset latched during the guard returns `Unavailable` before any clear |
| 5 | EPDATASTATUS IN bit set: W1C it | A was ACKed before the disarm or during the guard: accounted here, once |
| 6 | Clear EVENTS_ENDEPIN[i] | An old end event cannot end a later load's wait |
| 7 | Read the IN bit again. Set: `retire_check`, then `retire_fault` (teardown, `Detached`) | A tripwire, not the safety argument: the re-read comes a few cycles after step 5, so it sees only an ACK that lands in that gap. The guard's bound (step 3) is what excludes a later one; a bit seen here means the bound failed |
| 8 | `in_busy[i] = false` | Ownership returns to the class only after the bound has held |
| 9 | Halted: write STALL again | Whether the disarm keeps a STALL is not documented |
| 10 | `retire_check` | Reset at publication wins |

DTOGGLE is never written. The guard runs whether or not a packet is loaded and whether or not
the endpoint is halted; it is one code path, and its cost is 100 µs of SETUP dispatch.

**Guard length.** USB 2.0 §5.11.3 gives the full-speed non-isochronous Input bus time as
9107 + 83.54 × Floor(3.167 + BitStuffTime(Data_bc)) ns + Host_Delay, with worst-case bit
stuffing of 7/6 of the raw bits. The 9107 ns covers the token, the data and handshake
overhead and the turnarounds (device response within 6.5 or 7.5 bit times, host within 7.5,
§7.1.18.1); 83.54 ns is the bit time at 12.000 Mb/s with its ±0.25 % tolerance (TFDRATE,
§7.1.11). For a 64-byte packet that is 9107 + 83.54 × 600 ns = 59.2 µs. Host_Delay is spent
before the token, so it does not extend a transaction that has already started. A
transaction on the wire when the disarm lands therefore ends within 59.2 µs of it, and 100 µs
covers that with 40 µs to spare for the latch to become visible. It is also about 2.1 times
the longest late ACK seen on the bench, 47.2 µs (IN sweep, the chosen variant, gap 990 µs).

**Accounting.** Step 5 is the one place A's ACK is consumed, whether it latched before the
disarm or during the guard. No `on_buffer` callback runs, the hardware has moved the toggle
once, and since DTOGGLE is not written B1 goes out with the next PID. The packet belongs to
the old session: an old host read received it, which the host contract already allows ("an
old read may take IN up to withdrawal", [Boundary and host contract](#boundary-and-host-contract)).
It is never B1's completion. A bit present before B1's load is cleared by `ep_writev`'s W1C,
and an old bit after the load is excluded by the guard's bound. A host that received A while
the device missed the ACK leaves neither bit nor toggle change; that is the link-fault limit
above, not a retirement case.

**Poll.** Poll does not change. Its EPDATA pass still reports a set bit only for a busy
endpoint, and the retirement leaves the endpoint not busy with its bit clear. The fault path
is step 7, in the retirement, not in poll: once B1 is loaded, A's ACK and B1's are the same
bit, so no later check can tell them apart. A bit seen at step 7 means the bound failed, and
the next ACK might land after a load; ownership is unknown and the function stops, as
`retire_out` does for a toggle it cannot account for. Step 7 cannot see an ACK that lands
after it: one between step 7 and B1's load is W1C'd by `ep_writev` and lost to the accounting,
and one after B1's load is taken as B1's completion. Either needs an ACK more than 100 µs after
the disarm, which the guard's bound excludes; that bound, not step 7, is the safety argument.

**Clock.** The guard uses `USBD.wait_cycles`, the wait used by `retire_out`'s guard
(`retire_guard_cycles`, 6400 DWT cycles, 100 µs at 64 MHz). Its loop is bounded by the count in
reads as well as in cycles, and each read takes at least one cycle, so a counter that does
not run still waits at least the count. One constant serves both guards. `ep_retire` masks
the USBD interrupt for the whole call, and runs in SETUP dispatch in foreground poll. With
both directions retired, an edge spends at most 200 µs in guards before its status, far
below the 50 ms that USB 2.0 §9.2.6.4 allows a standard request with no data stage.

**Rejected alternatives.**

| Variant | Bench result (IN sweep) | Why not |
| --- | --- | --- |
| Disarm, EPINEN off with no wait, clear, EPINEN on | Fails at most gaps: about 12 µs from disarm to re-enable, and a late ACK latched up to 34.8 µs after the re-enable | It reads the bit before the bound: the hazard above |
| Disarm, EPINEN off for 100 µs, clear, EPINEN on (the disarm-then-EPINEN-off order of nrfx's `nrfx_usbd_ep_disable`) | Passes at every gap; the host read failed with EPIPE in a minority of repetitions, at nearly every gap, and `usbmon` shows a matching `-32` IN completion for each | A pending old read fails as stalled ([Disabled endpoints can answer as stalled](#disabled-endpoints-can-answer-as-stalled)), and the probe's host had to clear the halt, so toggle continuity after it was not tested |
| Disarm, EPINEN kept, 50 µs guard | Passes at every gap; longest late ACK 45.3 µs | 4.7 µs of margin over the bench, and shorter than the 59.2 µs transaction bound |
| Cross-check the IN toggle against the bit, as `retire_out` does | In both EPINEN-kept variants the toggle moved exactly when the device saw an ACK, in every repetition | Only one packet is loaded, so the bit alone accounts for it. A toggle read can race the ACK and fault a good retirement |
| Filter in poll | — | A bit carries no packet identity |

The chosen variant, disarm with EPINEN kept on and a 100 µs guard, passes at every gap, with no
host error and late ACKs up to 47.2 µs.

**Prior art.** nrfx v4.7.1 `nrfx_usbd_ep_abort` (`usbd_ep_abort` in `drivers/src/nrfx_usbd.c`)
runs the same disarm on a bulk IN endpoint and leaves EPINEN on, as step 2 does; it then reports
the transfer `NRFX_USBD_EP_ABORTED` at once, with no wait and no EPDATASTATUS read. Only
`nrfx_usbd_ep_disable` turns EPINEN off, right after that abort. The guard differs because
nrfx's abort only abandons the transfer and reports it aborted, so whether the host took the
packet is not its caller's question. Here a retirement must
account a racing ACK once and hand the endpoint to a new session whose first load cannot be
completed by an old bit, which needs the wait and the read. [nrfx v4.7.1
`drivers/src/nrfx_usbd.c`](https://github.com/NordicSemiconductor/nrfx/blob/v4.7.1/drivers/src/nrfx_usbd.c).

#### Nordic guard on reconfiguration

**Hazard.** `ep_close_all` and `ep_open` take the disarm-then-clear step of `retire_in` for
every IN endpoint of the old configuration. An IN transaction on the wire at the disarm
completes after it, and its EPDATASTATUS bit latches later, as above. A clear that comes before
the transaction's bound can miss that bit; if it latches after `ep_open`'s clear, the new
configuration's first load B1 is reported sent while it is still in the endpoint, as in the
second effect of the [hazard](#nordic-in-retirement-guard). The OUT bits are cleared by the
same write, and an old OUT packet that lands after `ep_open`'s clear would be reported to the
new configuration's first listen.

**Realism.** The window needs an IN token to an endpoint of the old configuration after the
host has sent SET_CONFIGURATION's SETUP and before the device's dispatch disarms the endpoint.
The host initiates every transaction, and a transaction is a token, then data, then a
handshake (USB 2.0 §4.4, Bus Protocol), so a transaction that the host started before the
SETUP token has ended by the time the device receives the SETUP.

- Linux v6.18's own configuration and interface paths flush the old endpoints before the
  request; a raw usbfs control transfer does not. `usb_set_configuration`
  (`drivers/usb/core/message.c`, line 1996) calls `usb_disable_device(dev, 1)` for a
  configured device (line 2066) before it sends SET_CONFIGURATION (line 2151).
  `usb_disable_device` (line 1392) reaches `usb_disable_device_endpoints` (line 1359, called at
  line 1441), which runs `usb_disable_endpoint` (line 1282) on every IN and OUT endpoint but
  EP0, and that calls `usb_hcd_flush_endpoint` (`drivers/usb/core/hcd.c`, line 1774), which
  unlinks every URB queued on the endpoint and waits until the endpoint's queue is empty
  (lines 1812–1829). `usb_reset_configuration` (line 1692) calls
  `usb_disable_device_endpoints` at line 1706 before its SET_CONFIGURATION at line 1727, and
  `usb_set_interface` (line 1527) calls `usb_disable_interface` at line 1559 before its
  SET_INTERFACE at line 1590.
  [Linux v6.18 `drivers/usb/core/message.c`](https://github.com/torvalds/linux/blob/v6.18/drivers/usb/core/message.c),
  [`drivers/usb/core/hcd.c`](https://github.com/torvalds/linux/blob/v6.18/drivers/usb/core/hcd.c).
  The usbfs `USBDEVFS_SETCONFIGURATION` ioctl takes the same paths: `proc_setconfig` calls
  `usb_reset_configuration` for the selected value and `usb_set_configuration` otherwise
  (`drivers/usb/core/devio.c`, lines 1585–1588).
- Linux v6.18 does reach the window from userspace. A raw usbfs control transfer
  (`USBDEVFS_CONTROL`, or a control URB through `USBDEVFS_SUBMITURB`) is checked only by
  `check_ctrlrecip` (`devio.c`, line 881, called at lines 1180 and 1684), which refuses nothing
  for a standard request to the device recipient. A userspace `ctrl_transfer(0x00,
  SET_CONFIGURATION, …)` therefore reaches the device while the read URBs of an open
  cdc-acm port stay queued on the bulk IN endpoint, with no flush (`acm_port_activate`
  submits them, `drivers/usb/class/cdc-acm.c` line 728, and `acm_read_bulk_callback`, line
  516, resubmits each one that completes without error while the port is not throttled).
  The guard covers that host; H12's reconfiguration case runs it.
  [Linux v6.18 `drivers/usb/core/devio.c`](https://github.com/torvalds/linux/blob/v6.18/drivers/usb/core/devio.c),
  [`drivers/usb/class/cdc-acm.c`](https://github.com/torvalds/linux/blob/v6.18/drivers/usb/class/cdc-acm.c).
- Hypothesis, unchecked: that a host controller issues no further token for a URB once the
  HCD has given it back. The xHCI, EHCI companion and OHCI drivers' unlink paths have not been
  read.
- Unchecked: usbser.sys, WinUSB and macOS. A host that keeps an old read running across
  SET_CONFIGURATION reaches the window.
- In this firmware, `ep_close_all` and `ep_open` run back to back only in
  `process_set_config` (`core/src/core/usb.zig`) for a SET_CONFIGURATION that arrives while a
  configuration is selected, the same value included: `ep_close_all` and `Configuration.deinit`
  for the old runtime, then `Configuration.init`, which opens the new endpoints in the same
  dispatch. That is the only window. `Configuration.init` is the only caller of `ep_open`; no
  class handles SET_INTERFACE by reopening endpoints.

The guard costs 100 µs once per reconfiguration, so it is taken whether or not a host reaches
the window: the same bound then covers a host that does, without a rule about host behaviour.

**Decision.** `ep_close_all`, on a peripheral whose endpoints are accessible:

| Step | Action | Why |
| --- | --- | --- |
| 1 | EPINEN and EPOUTEN written with only EP0 enabled | The data endpoints take no further token |
| 2 | `errata.disarm_in(i)` for every IN endpoint; a halted endpoint's STALL written off | Later IN tokens get NAK, as `retire_in` step 2 |
| 3 | Guard: `wait_cycles(retire_guard_cycles) catch {}`, once for all endpoints | An IN or OUT transaction on the wire at step 1 or 2 completes and latches within it, as `retire_in` and `retire_out` bound it |
| 4 | W1C EPDATASTATUS 0xFFFEFFFE | Every old completion, IN and OUT, is cleared after the bound |
| 5 | `in_busy`, `in_pending` and the HAL's OUT state cleared | Nothing of the old configuration is reported or loaded |

Unlike `retire_in`, `ep_close_all` turns EPINEN off. A disabled endpoint can answer a pending
read as stalled ([Disabled endpoints can answer as stalled](#disabled-endpoints-can-answer-as-stalled)),
and only a read kept pending across SET_CONFIGURATION meets it. Linux's own set-configuration
paths give such a read back before the request, but a raw usbfs control SET_CONFIGURATION keeps
it pending (above), so that host can meet the disabled endpoint for the guard and the rest of
the dispatch until `ep_open` enables it again, and its read can fail as stalled, as it did
in the IN sweep's EPINEN-off variant. The port keeps EPINEN off here and accepts that failure
for this host: Linux v6.18 cdc-acm recovers from it, since `acm_read_bulk_callback` schedules
`EVENT_RX_STALL` on `-EPIPE` and its work handler kills the read URBs, calls `usb_clear_halt`
on the IN endpoint and submits them again (drivers/usb/class/cdc-acm.c). The CLEAR_FEATURE
resets both ends to DATA0 (USB 2.0 §9.4.5), and the device side is the existing clear of a
halt, so no toggle is left out of step. Keeping EPINEN on would move the disable after the
guard on every path that deselects, for a host that bypasses the kernel's own
set-configuration paths. On the device side, the
new configuration sets every endpoint's status and data toggle to its default, DATA0 (USB 2.0
§9.1.1.5).

`ep_close_all` returns at once, with no wait, while the endpoints are not accessible (VBUS loss
or teardown has stopped the function) or after a DMA fault; no endpoint can complete then. It
has no tripwire re-read: it cannot fail, and as for `retire_in`, the bound is the safety
argument. `ep_open` keeps its disarm and its W1C, which consume a bit that latched after
`ep_close_all`'s clear but before the open, and needs no wait of its own: every path that
reaches it with an old IN endpoint has passed the bound first.

| Path to `ep_open` | What precedes it | Why no old bit can latch after its W1C |
| --- | --- | --- |
| SET_CONFIGURATION while configured | `ep_close_all` in the same dispatch | Its guard has run before its own W1C, which precedes `ep_open`'s |
| SET_CONFIGURATION after SET_CONFIGURATION(0) | `ep_close_all` at the deselect, whose dispatch included the guard | The endpoints have stayed disabled and disarmed since |
| First SET_CONFIGURATION after a bus reset | Poll's reset branch: `on_bus_reset`, `process_set_config(0)`, `ep_close_all` with its guard if a configuration was live; the reset itself disables every data endpoint (nRF52840 PS v1.11 §6.35.6, USB reset) | The guard ran in the reset branch, and the host waits the 10 ms reset recovery (USB 2.0 §9.2.6.2) and runs SET_ADDRESS before the request |
| First SET_CONFIGURATION after detach | `teardown`, the detach hold and fresh startup, then a bus reset | As after a bus reset |

**Prior art.** nrfx v4.7.1 `nrfx_usbd_ep_disable` disarms and turns the endpoint off with no
wait, as `ep_close_all` does without the guard; the reason the guard differs is the one given
for `retire_in` above.

#### Disabled endpoints can answer as stalled

The PS says "A disabled data endpoint will not respond to any traffic from the host"
([nRF52840 PS v1.11, USBD](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/usbd.html), Bulk and interrupt transactions). The bench host saw something else: a
token to a data endpoint whose EPINEN or EPOUTEN bit was off completed with EPIPE, which Linux
reports for a stalled endpoint; a missing response is reported as EPROTO
([Linux USB error codes](https://www.kernel.org/doc/html/v6.12/driver-api/usb/error-codes.html)).
In the IN sweep, reads failed this way in a minority of the repetitions of the variant that
turns EPINEN off for 100 µs. In the OUT sweep (EPOUTEN off, 100 µs to the status read, recheck
after release, at fence offsets from 520 to 580 µs), the racing OUT failed this way in a few
repetitions. `usbmon` has the matching `-32` completions on both endpoints. It is not a rule
that a token reaching a disabled endpoint fails: in about half of the OUT sweep's repetitions
the racing packet latched only after re-enable, which may be a packet NAKed through the fence
and retried ([Retirement qualification probes](#retirement-qualification-probes)). `usbmon`
shows the host's completion status, not the handshake on the wire; whether a disabled
endpoint NAKs or stalls, on what endpoint or slot state, and whether the device sent STALL or
something the host controller reports as STALL, needs a bus capture. Where the transfer fails,
the host treats the pipe as halted.

For OUT this means a host OUT that arrives inside `retire_out`'s 100 µs guard can fail as
stalled (observed): the device neither ACKs nor stores it and the host's write fails. What the
host does next is untested:

- USB 2.0 §§5.8.5 and 9.4.5 have the host remove the halt with CLEAR_FEATURE(ENDPOINT_HALT),
  which resets the toggle to DATA0 at both ends. The device sets no halt, so it would ACK the
  next OUT. A host that never clears it may keep the pipe halted and fail later writes on that
  handle.
- Hypothesis, untested: an xHCI host recovers its own side of a stall with a Reset Endpoint
  command, which resets the host's sequence to DATA0, and no CLEAR_FEATURE reaches the device.
  The device keeps its toggle. When the two disagree, the device takes the host's next OUT for a
  retransmission, ACKs it and discards it (USB 2.0 §8.6.4), so one packet of a later write,
  possibly in the next session, is lost silently, and H12's "B once" breaks. Neither the xHCI
  specification nor the Linux xHCI or cdc-acm source has been checked for this path.

Whether Linux cdc-acm, usbser.sys or macOS clears the halt, or desyncs the toggle, is not
checked; H14 carries the case.

Realism. The host contract keeps old OUT out of a rise: old writes are joined before the rise
SETUP, and new writes wait for its status. The window is reachable at a fall, or from a host
that breaks the contract. At a fall Linux's close drains writes up to `closing_wait` before
lowering DTR, so an ordinary close has no write in flight. A write is in flight when that
drain times out, or when an application lowers DTR on a live handle with a write outstanding
(the explicit DTR case in the host table). That write would have been discarded in Closed
anyway; what the guard can add is the failed write, a halted pipe and, under the hypothesis
above, a toggle desync that drops a packet of a later write. The bench result comes from a probe
that races a write against the fence on purpose and is not a rate for real hosts.

**Recommendation: keep the OUT guard as it is for this change, and qualify an EPOUTEN-kept
OUT next.** Evidence classes:

- EPOUTEN off with a 100 µs guard: bench, inconclusive at token level (above and
  [Retirement qualification probes](#retirement-qualification-probes)). Latches seen during the
  guard were accounted, the longest 47.2 µs after the disable in the OUT sweep and 44.6 µs in
  a single-offset run (fence at 600 µs, release, then 1,000 µs to re-enable); in about half of
  the OUT sweep's repetitions the racing packet latched only after re-enable with the toggle
  unchanged through the fence.
- EPOUTEN kept on: unmeasured. The bench probe has no OUT retirement mode that keeps EPOUTEN
  on. The PS gives no NAK fence for an empty armed listen: an OUT is
  NAKed only "until the software writes any value to register SIZE.EPOUT[n]" (nRF52840 PS v1.11, USBD,
  Bulk and interrupt transactions), so an armed listen ACKs at any time. An EPOUTEN-kept OUT
  retirement would need RP2xxx-style kept-listen attribution instead of a fence, which is a
  design change of its own, with a new probe mode and a bus capture.

Changing OUT to an unmeasured sequence would trade a documented, bounded hazard at a fall for
an unqualified one; [Open questions](#open-questions) carries the follow-up.

#### Nordic IN guard tests

Host tests in `port/nordic/nrf5x/src/hal/usbd.zig`, on the Nordic register and cycle fakes,
observe the retirement through the `testing.after_register_access` hooks. The IN steps' hooks
are `.retire_in_entered` (before step 1's check), `.retire_in_disarmed` (after step 2),
`.retire_in_guarded` (after the guard's wait returns, before step 4), `.retire_in_cleared`
(after step 6, before step 7's re-read) and `.retire_in_published` (after step 9, before step
10). `ep_close_all` has `.close_all_disarmed`, after step 2 of its table, before the guard, and
`.close_all_cleared`, after its W1C. The cycle fake (`hal/usbd/suspend_test_io.zig:cycles`)
advances `cycle_step` cycles per read, 32,000 by default, which ends a guard at its first read;
the guard cases set 64 cycles (1 µs) per read. Each case is run on the code without the guard
first, and the "Fails today because" column records how it fails there. Every case that
injects an event also asserts that the injection fired, so a hook or cycle threshold that the
code never reaches fails the case instead of passing it vacuously.

| Case | Stimulus | Fails today because | Required |
| --- | --- | --- | --- |
| Late ACK during the guard | A loaded and busy, step 64 cycles; from `on_cycle`, the fake sets the IN bit and moves the IN toggle on the first read at or past the disarm (the cycle value at `.retire_in_disarmed`) plus 1, 45 and 99 µs (one run each); only reads before the retirement returns count | Today's retirement reads no cycles, so the bit is never set inside it and A's ACK is not accounted | The retirement consumes the bit before returning, with no callback, no fault and `in_busy` false |
| Stale bit cannot complete B1 | As above with 45 µs, then load B1 and poll before B1's own ACK. Where the retirement returns without reaching that read (today's code), the fake sets the bit from the `on_dma_start` hook of B1's load instead, as the late ACK that lands after the load | The bit set after B1's load is reported as B1 sent; CDC loads B2 over it | No IN completion until B1's ACK is injected; then B1 and B2 each complete once, in order |
| EPINEN never cleared | Write trace on EPINEN across every `retire_in` hook | Two EPINEN writes, the first clearing bit i | No EPINEN write during IN retirement |
| ACK after the guard | The fake sets the IN bit at `.retire_in_cleared` | No `.retire_in_cleared` hook or re-read today: the retirement returns success | `retire_fault`: teardown, `Detached`, no further load |
| ACK before the disarm | Bit latched at entry | Passes today | Consumed once, no callback, no fault |
| Reset during the guard | USBRESET latched at `.retire_in_guarded` | No guard hook today | `Unavailable`, the IN bit and `in_busy` untouched, next poll's reset branch retires the runtime |
| Halted endpoint | Halt set, A loaded | Fails on the EPINEN writes | STALL written again, EPINEN not written, guard still waited |
| Stopped counter | The cycle fake returns a constant | No guard today | The wait ends after its read bound, at least the guard count of reads |
| Late ACK during the reconfiguration guard | Configured, A loaded and busy, step 64 cycles; SET_CONFIGURATION with the selected value dispatched again; the fake sets the IN bit and moves the IN toggle on the first read at or past `.close_all_disarmed` plus 1, 45 and 99 µs (one run each), and only reads inside `ep_close_all` count; then the new configuration loads B1 and poll runs before B1's own ACK. Where `ep_close_all` returns without reaching that read (today's code), the fake sets the bit from the `on_dma_start` hook of B1's load instead, as the late ACK that lands after `ep_open`'s clear | `ep_close_all` reads no cycles and clears right after its disarms, so the late bit is reported as B1 sent | No IN completion until B1's ACK is injected; then B1 completes once |
| ACK after `ep_close_all`'s clear | As above; the fake sets the IN bit at `.close_all_cleared` | No `.close_all_cleared` hook today, so the injection never fires and its assertion fails | The injection fired; `ep_open`'s W1C consumes the bit; no IN completion until B1's ACK |
| Late OUT packet during the reconfiguration guard | Configured, an OUT listen armed; on reconfiguration the fake latches the OUT bit and fills the slot on the first read at or past `.close_all_disarmed` plus 45 µs, and only reads inside `ep_close_all` count; then poll runs before the host's first new OUT. Today's code: injected after `ep_open` returns, as above | The old packet is delivered to the new configuration's first listen | No OUT delivery until the first new packet is injected; then it is delivered once |
| One guard per reconfiguration | Cycle and register trace over SET_CONFIGURATION with the selected value, every data endpoint open in both directions | No wait today | At least `retire_guard_cycles` between `.close_all_disarmed` and the EPDATASTATUS W1C, one wait per `ep_close_all` call whatever the number of endpoints, EPINEN and EPOUTEN off before the wait, and no cycle read in `ep_open` |
| Reconfiguration guard on a stopped counter | The cycle fake returns a constant during `ep_close_all` | No guard today | The wait ends after its read bound, at least the guard count of reads |
| Deselect, then select | SET_CONFIGURATION(0) with A loaded, the IN bit set on the first read at or past `.close_all_disarmed` plus 45 µs, and only reads inside `ep_close_all` count (where `ep_close_all` returns without reaching that read, after it returns); then SET_CONFIGURATION(1) and B1 | No guard: today's `ep_close_all` has no wait (the IN bit itself is cleared by `ep_open`'s W1C) | The guard runs in the deselect's `ep_close_all`; no IN completion until B1's ACK |
| Bus reset with a live configuration | A loaded; USBRESET latched; the fake sets the IN bit after the reset branch's `ep_close_all` returns; then SET_CONFIGURATION(1) and B1 | No guard: today's `ep_close_all` has no wait (the IN bit itself is cleared by `ep_open`'s W1C) | The reset branch waits one guard; no IN completion until B1's ACK |
| Endpoints not accessible | VBUS removed, then core drops the runtime through `ep_close_all` | Passes today | Returns before any register access or cycle read |

**Bench re-run (H12, IN part).** Run the IN sweep's chosen variant (disarm, EPINEN kept on,
100 µs guard) over the same gaps, 900 to 1,100 µs in 10 µs steps with repetitions at each,
against an image whose IN
retirement is the HAL's `retire_in` rather than the probe's own register sequence, with
`usbmon` recording. Pass: the r_in criterion at every gap (no old payload after the
retirement, the racing ACK accounted once, then B1 and B2 exactly once in order), no EPIPE in
the host results and no `-32` completion in `usbmon`, and every late ACK below 100 µs, the
longest recorded. Then run H12's close/reopen with a host read pending across the first rise
from Initial and a write in the poll that dispatches it.

### WCH retirement without a fence

The three WCH controllers have no handshake that ends an IN transaction in progress and
reports whether the host took the packet: nothing like RP2xxx's EP_ABORT and EP_ABORT_DONE, or
Nordic's disarm with its guard ([Controller retirement and fault actions](#controller-retirement-and-fault-actions)).
Their candidate fences ([Retirement qualification probes](#retirement-qualification-probes)) are
not qualified, so no WCH HAL withdraws an armed IN packet in place. A withdrawal is needed only
when an IN packet is armed. Once its in-place path is selected, `ep_retire` on these controllers stops the function and
returns `Detached` in two cases: the IN call finds the CDC function's bulk IN with **output in
flight**, or on USBHS the OUT call meets its tripwire (a moved toggle that it cannot attribute
to a held TRANSFER, [In-place retirement](#in-place-retirement)). Otherwise it retires both
directions in place and returns success, or `Unavailable` at a latched bus reset.

The fence-qualification rule of [Retirement qualification probes](#retirement-qualification-probes)
governs a fence: a write that takes away from the SIE an endpoint it can still serve. An
in-place path that never writes such an endpoint has no fence to qualify and is not subject to
that rule. This one rests instead on hypotheses O1 and O2 ([Open questions](#open-questions)),
which H21 and H22 test on each controller. The selection is per controller, as the open
question's fallbacks are:

| Controller | Until H21 and H22 pass on it | Once both pass | Selected |
| --- | --- | --- | --- |
| USBFS | The stop at every fall. O2 rests here on the poll's INT_ST attribution, which the manual does not give, and a failed O2 keeps this selection until the SETUP route can see the OUT | In place, as below | In place on CH32V30x: H21 and H22 pass on the CH32V307. The stop at every fall on CH32V20x, where the same HAL drives the USBFS block and these runs have not been made, until both pass there |
| USBHS | The stop at every fall. The runs must pass at both speeds | In place, as below | In place: H21 and H22 pass on the CH32V307 at both speeds |
| USBD (PMA) | The stop at every fall. O1 has the S3 question to settle on a bulk endpoint | In place, as below | In place: H21 and H22 pass on the CH32V203 |

A failed O1 on any controller keeps its stop at every fall. Each HAL selects through its
`in_place_retirement` constant, the default of `Config.retire_in_place`, which is true once its
runs pass; USBFS chooses it at compile time from the chip family. H21 and H22 run with
`Config.retire_in_place` set, and the host tests cover both values. The rest of this section describes the in-place selection.

#### Output in flight

The IN call has output in flight when the HAL's `tx_busy` is set for the endpoint passed in:
a packet that `ep_writev` armed, a zero-length one included, whose IN completion the HAL has not
served. No other state takes part. CDC's staged bytes and an owed ZLP that is not yet submitted
are software; `retire` drops them. The WCH HALs keep no deferred data IN: `ep_writev` arms a
data endpoint before it returns. USBD defers only an EP0 IN across a hold (`release_then_in`).
Only this function's bulk IN counts. The CDC notification IN and other functions' endpoints are
not looked at, although a detach still ends them all ([Controlled detach](#controlled-detach-when-in-place-retirement-does-not-qualify)).

| Controller | Arm (the only write that lets the endpoint send) | Completion | Idle at the check |
| --- | --- | --- | --- |
| USBFS, `hals/usbfs.zig` | `ep_writev` writes UEP_T_LEN, sets `tx_busy`, then writes UEP_TX_CTRL with RES ACK at the current T_TOG (CH32FV2x_V3x RM v2.5 §§23.2.2.7–8) | `handle_in`, from the IN TRANSFER, clears `tx_busy` and writes RES NAK with the next T_TOG | RES NAK written by firmware: `handle_in`, `ep_open`, `ep_close_all` or the reset branch |
| USBHS, `hals/usbhs.zig` | As USBFS (RM v2.5 §§22.2.2.8–9) | As USBFS. `handle_in` also writes NAK to a data endpoint whose `tx_busy` is clear | As USBFS |
| USBD (PMA), `hals/usbd.zig` | `ep_writev` writes the PMA and COUNT_TX, sets `tx_busy`, then `Epr.arm` sets STAT_TX VALID (RM v2.5 §21.3.6) | The SIE sets STAT_TX NAK and CTR_TX at a successful IN (§21.2.2); `handle_in` clears `tx_busy` and settles NAK | STAT_TX NAK |

**Why the check is race-free.** `tx_busy` is written only in foreground: by `ep_writev`, the IN
completion handler, `ep_open`, `ep_close_all` and the reset branch. The check runs inside SETUP
dispatch in the same poll, so none of them can run between the check and its outcome. The USBD
gate service (vector 36 and 35, through `irq_share.dispatch`) writes no STAT, COUNT, DTOG or
endpoint state; it only moves CTR bits into the pending sets ([Code map](#code-map)). `tx_busy`
is set before the arm write and cleared only after the completion has been served. The SIE moves
a data IN endpoint only from armed to completed: on USBFS and USBHS RES is a firmware field
(RM v2.5 §§22.2.2.9, 23.2.2.8), and on USBD the SIE writes STAT_TX only from VALID to NAK
(§21.2.2). It never moves one from idle to armed (hypothesis O1 in
[Open questions](#open-questions)). So:

- **`tx_busy` clear.** The endpoint answers every IN token with NAK and holds no packet. It stays
  that way until the next firmware arm, which belongs to the phase being installed. Every packet
  armed before it has completed, and its completion handler accounted for it once, so the data
  toggle agrees with the host's (USB 2.0 §8.6).
- **`tx_busy` set.** Either the packet is armed and not taken, or the host took it and the HAL
  has not served the completion yet. The second case happens when the poll serves the SETUP
  first: USBD's `handle_ctr` serves the lowest endpoint first, so EP0's SETUP comes before a bulk
  CTR_TX latched with it, and USBHS's SETUP_ACT branch runs before a bulk TRANSFER latched with
  it. Both cases detach, so the check never reads an endpoint register, and it does not matter
  whether the SIE completes the packet just before or just after the check.

The check can err only towards a detach. A packet the host took whose completion is still
latched costs a re-enumeration that an in-place path could have avoided. The session is still
retired correctly.

#### The packet the host is reading at the fall

Bus transactions are serial (USB 2.0 §§5.3, 8.5), so when the fall's SETUP is dispatched, every
IN transaction before it has ended, with or without the host's ACK.

| Bulk IN at the dispatch | Outcome |
| --- | --- |
| Idle, host read pending | In place. The host's IN tokens get NAK (USB 2.0 §8.4.5), before the fall and after it. Closed arms no data IN (Session entry points: `write` discards and `flush` queues nothing), so the old read sees no further byte. The first packet armed after the rise is new-session data. An old read still pending at the rise could take it, which the host contract already forbids: the host joins old requests before the rise ([Boundary and host contract](#boundary-and-host-contract)) |
| Armed, not taken | Detach. The SIE reset or forced reset discards the packet, and the host never receives it. The old handle sees the device removed |
| Taken, completion not yet served | Detach. The bytes are with the host's consumer, as for any byte already copied to a host buffer |
| Sent, host's ACK lost on the wire | `tx_busy` stays set: detach. The fresh attachment starts both toggles at DATA0, so the [link-fault limit](#boundary-and-host-contract) does not apply to this IN |

#### In-place retirement

The OUT call runs first ([`retire`](#session-events--phases): OUT, then IN), and every OUT case
below is in place, so a WCH OUT call returns success or `Unavailable`, except for the USBHS
tripwire. The IN call then decides. When it stops the function, the OUT's replacement listen is
destroyed with everything else. This is the hook's "whole-controller stop after partial
retirement" ([Endpoint retirement hook](#endpoint-retirement-hook)).

**IN, nothing in flight.** No register write. The endpoint is already idle at NAK, at the
toggle its last completion left. Return success; CDC marks the endpoint writable.

**OUT.** The listen is kept: the hook never writes the response of an armed listen. It acts
only where the endpoint is software-owned. On USBFS that is at NAK by firmware. On USBHS it is
at NAK by firmware, or under a held TRANSFER that the hook's own read of INT_FG and INT_ST
attributes to this endpoint, whose INT_BUSY busy-NAKs every following transaction (RM v2.5
§22.2.1.1). On USBD it is at the STAT_RX NAK the SIE set at completion (§21.2.2).

| OUT state at the call | USBFS | USBHS | USBD (PMA) |
| --- | --- | --- | --- |
| Reported, not consumed (`rx_armed` clear; in an open CDC endpoint every unarmed state is a reported packet, and `rx_last_len` holds its length, zero for a ZLP) | The endpoint is at NAK, written by `handle_out`. Clear `rx_last_len` and arm one listen as `ep_listen` does, at the current R_TOG | As USBFS. The arm records `rx_armed_toggle` | At NAK, settled by `handle_out`. Clear `rx_last_len` and arm as `ep_listen` does (`Btable.set_rx_count`, `Epr.arm`) |
| Armed, nothing accepted | Keep; no write | Keep; no write (R_TOG equals `rx_armed_toggle`) | Keep; no write (CTR_RX clear in EPR and in the pending set, read masked) |
| Armed, a packet accepted and not reported | Not seen at the check: under INT_BUSY a TRANSFER latched before the SETUP is served before the SETUP's own TRANSFER, and data tokens are busy-NAKed while the SETUP's TRANSFER is held (§23.2.1.1; observed on CH32V307 in [WCH control-write guard](#wch-control-write-guard)). This assumes that the poll's INT_ST read for the held bulk TRANSFER names the bulk OUT and not the SETUP accepted under it. INT_ST describes the current transaction (§23.2.1.6), so that is hypothesis O2 | R_TOG differs from `rx_armed_toggle` (AUTO toggle, §22.2.2.10; the test `handle_out` uses). The hook then reads INT_FG and INT_ST and makes the test `retire_setup_data_transfer` makes: `setup_data_transfer` is `.watching`, INT_FG TRANSFER is set, and INT_ST names this endpoint with an OUT token. Only then does it take the held TRANSFER as this packet's and scrub under that hold: write RX_CTRL ACK at R_TOG with AUTO, set `rx_armed_toggle` to R_TOG, and set `setup_data_transfer` to `.retire`, so the dispatch's tail releases the TRANSFER without dispatching it. In every other case it writes nothing, stops the function and returns `Detached` (the tripwire). A moved toggle without that attribution is an expected case, not a fault: INT_ST is overwritten by later transactions (§22.2.1.9), and when a SETUP_ACT is co-latched with the packet's TRANSFER while INT_ST names EP0, the poll releases that TRANSFER as EP0's without serving it. No TRANSFER of this endpoint is then held, so an RX_CTRL read-modify-write could race a live ACK, and `.retire` could clear another endpoint's completion. A SETUP reported through TRANSFER/TOKEN_SETUP leaves `setup_data_transfer` `.inactive` and takes the tripwire too. That INT_ST still names the held transaction at the hook's read is part of hypothesis O2 | CTR_RX set, in EPR or in the pending set (read masked). STAT_RX is NAK. `Epr.clear_ctr_rx`, which also clears the pending bit, then `Epr.arm` RX VALID. DTOG_RX keeps the SIE's toggle |

In every case the data sequence is preserved: a scrubbed packet's toggle stays advanced, as the
host's is, and an arm uses the current toggle. WCH HALs provide no `ep_set_stall`, so core
answers halt requests on their endpoints with a request error (`DeviceInterface.set_halt`
returns `NotSupported` without `ep_set_stall`). No data endpoint is ever halted, and the hook's halt rules have no
case here.

**Attribution.** An OUT completion that the HAL reports after the hook returns belongs to the
phase being installed. At a fall that phase is Closed, which drains and discards every packet,
old or not. At a rise every old OUT transaction comes before the rise's SETUP transaction on the
bus, because the host joins old requests before it sends the rise. Its completion has therefore
latched before the dispatch began. The check finds it in register state (USBHS R_TOG, USBD
CTR_RX or the pending set; on USBHS one the hook cannot attribute to a held TRANSFER trips the
tripwire) or already reported (USBFS, and any controller whose poll served it
before the SETUP). A packet accepted between the check and the end of the dispatch is a host
that broke the contract. A new-session OUT follows the rise's status. This is the RP2xxx
kept-listen rule ([Controller retirement and fault actions](#controller-retirement-and-fault-actions)),
with the boundary at the check instead of at the dispatch's return: on USBD the status IN is
armed outside any hold ([WCH control-write guard](#wch-control-write-guard), Answer), so a
check at the dispatch's return could scrub a new OUT.

**Reset.** Each call reads the reset latch (USBFS and USBHS INT_FG BUS_RST, USBD
`istr_is_reset`) at entry and after its last register write. A latched reset returns
`Unavailable`, and the call writes nothing more. The existing tails then exit the poll
([Exiting a revoked SETUP](#exiting-a-revoked-setup), dispatch table). A reset that latches after
the IN call's last read is the reply-publication case there.

**Which edges can detach.** Output in flight is possible only at a fall. A rise from Closed
finds IN idle, because the fall left it idle and Closed arms nothing. The USBHS OUT tripwire
can stop the function at either edge, a rise from Closed included: an old OUT whose TRANSFER
an earlier poll released unserved leaves the same moved toggle with no TRANSFER held. It marks
a completion the hook cannot attribute, not a session state, and detaching is the conservative
answer. A rise from Initial calls no hook: CDC keeps the pre-DTR stream
at that rise on a `retire_by_detach` port. On WCH, Initial begins at a configuration's start,
after configuration retirement has set every data endpoint to NAK at DATA0 and dropped its HAL
state (`ep_open`, `ep_close_all`), so the stream holds no earlier session's data. A retirement
there could find the stream's IN armed, and the open would then re-enumerate the device.

#### WCH in-flight phases

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| Service | Ordinary bulk service; an armed IN or OUT can complete | Init, a successful edge, fresh attachment | `ep_retire` from SETUP dispatch | Foreground poll and the SIE |
| Deciding | The SIE can complete an armed packet; firmware writes nothing on the endpoint until the case is known | Entry to each `ep_retire` call | Reset latched: `Unavailable`. In-place path not selected, at a fall: Stopped at the first call. IN with `tx_busy`: Stopped. USBHS OUT tripwire (a moved toggle that the hook's INT_FG and INT_ST read does not attribute to a held TRANSFER of this endpoint): Stopped. Otherwise In place | HAL, inside SETUP dispatch |
| In place | OUT: an optional arm of a software-owned endpoint, or on USBHS a scrub under a held TRANSFER that the hook's read attributes to this endpoint. IN: nothing | Deciding with nothing in flight and no tripwire | Return success, or `Unavailable` at the post-write reset read | HAL |
| Stopped | SIE held in reset (USBFS), SIE reset and released with DMA off (USBHS), or FRES (USBD); pull-up off, interrupts masked | `stop` from the IN call, from the USBHS OUT tripwire at either edge, or from the first call at a fall while the in-place path is not selected | Hold expiry, then fresh init in poll ([Reacquiring the controller after detach](#reacquiring-the-controller-after-detach)) | HAL poll |

#### WCH in-flight ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `tx_busy` (bulk IN) | `ep_writev`, `handle_in`, `ep_open`, `ep_close_all`, reset branch, fresh init | `ep_retire`'s decision, `ep_writev` | Foreground only; the decision runs in SETUP dispatch, serialized with them |
| `rx_armed`, `rx_last_len` | `ep_listen`, `handle_out`, `ep_readv`, `ep_retire` (OUT), configuration and reset paths | Same | Foreground only |
| `rx_armed_toggle` (USBHS) | `ep_listen`, `ep_retire` scrub | `handle_out`, `ep_retire` | Foreground only |
| R_TOG, RES (USBFS, USBHS) | Firmware; the SIE advances R_TOG under AUTO at an accepted OUT | HAL | Written by the hook only at NAK, or on USBHS under a held TRANSFER that INT_FG and INT_ST attribute to this endpoint |
| EPR CTR_RX, STAT_RX, DTOG_RX (USBD) | SIE at completion; HAL; the gate service moves CTR_RX into `rx_pending` | HAL, masked | `Masked` around the read of EPR and the pending set, and around each write (`Epr.clear_ctr_rx`, `Epr.arm`) |
| `setup_data_transfer` (USBHS) | Poll's SETUP_ACT branch; `ep_open`, `ep_close_all`, `ep_retire` scrub set `.retire` | Poll after `handle_setup`; `ep_retire`'s attribution test (`.watching`) | Foreground only |
| INT_FG TRANSFER, INT_ST (USBHS) | SIE; the poll W1Cs TRANSFER | Poll; `ep_retire`'s attribution test | The hook only reads them. A later transaction overwrites INT_ST (RM v2.5 §22.2.1.9), so a moved toggle that the read does not attribute is the tripwire |
| `detached` hold, `core_stale` | `stop`, fresh init | Poll | Foreground only |

#### WCH in-flight events × phases

| Event | Service | Deciding | In place | Stopped | Cleared |
| --- | --- | --- | --- | --- | --- |
| Bulk IN ACK | Completion served by `handle_in` | `tx_busy` still set: detach whether the ACK lands before or after the read | Impossible: IN is at NAK with no packet | Discarded by the reset | Its TRANSFER or CTR_TX is cleared by the stop, or by the next poll's ordinary pass if no stop follows |
| Bulk OUT accepted, before the SETUP | Ordinary completion | Found by the OUT case table (USBHS toggle, USBD CTR_RX), or already reported (USBFS). USBHS without an attributable held TRANSFER: the tripwire | Scrubbed or consumed before publication | Discarded | USBHS: the dispatch tail's TRANSFER release, or the stop at the tripwire; USBD: `Epr.clear_ctr_rx` before the arm |
| USBHS: an accepted OUT's TRANSFER released as EP0's | The poll W1Cs it unserved when SETUP_ACT is co-latched with it and INT_ST names EP0 (`retire_ep0_transfer`) | The toggle has moved with no attributable TRANSFER: the tripwire | Not reached | Entered by the tripwire | Already cleared by the poll |
| Bulk OUT accepted during the dispatch | Ordinary | USBFS: busy-NAKed. USBHS: under a held TRANSFER busy-NAKed, otherwise seen as above. USBD: seen if before the read | Reported after the dispatch to the new phase (Attribution) | Discarded | By the ordinary completion path |
| Bus reset | Reset branch | `Unavailable`, nothing written | `Unavailable` at the post-write read | Not visible: the pull-up is off and interrupts are masked until fresh init | Next poll's reset branch |
| New SETUP during the dispatch | Ordinary EP0 rules | Left latched; no nested dispatch | Left latched | Discarded | Next poll, under the EP0 rules |
| USBD gate service | Moves CTR bits to the pending sets | The masked read sees EPR and the pending set together | Each write is masked | Detached by `stop` (`irq_share.detach`) | By the HAL, never by the service |

#### WCH in-flight entry points × phases

| Entry point | Service | Deciding | In place | Stopped |
| --- | --- | --- | --- | --- |
| `ep_retire` (IN) | Decide | Same call | Same call | Returns `Detached` (`detached` already set) |
| `ep_retire` (OUT) | Decide | Same call | Same call | Returns `Detached` |
| `ep_writev`, `ep_listen`, `ep_readv` | Ordinary | Not reachable: SETUP dispatch is inside the poll and CDC calls none of them between its two hook calls | Not reachable | `ep_writev` returns 0 on a revoked interface. CDC calls `ep_listen` and `ep_readv` only in an eligible session, and a revoked lifetime makes `session()` report Fault |
| `poll` | Ordinary | Not reentered | Not reentered | Holds, then fresh init |
| `ep_open`, `ep_close_all` | Configuration contract | Not reachable | Not reachable | Not called; core retires in software |

#### WCH in-flight timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Decision and in-place work | No wait; a fixed number of register accesses per call, inside SETUP dispatch before its status | USB 2.0 §9.2.6.4 allows 50 ms for a request with no data stage | `ep_retire` |
| Detach hold | Unchanged: more than 2 ms on USBFS and USBHS, 20 ms on USBD | [Timing budget](#timing-budget) | `usb_detach.Hold` |
| OUT latch before the next SETUP | The SIE sets CTR_RX (USBD) or advances R_TOG (USBHS) at the end of the accepted transaction, before the host's next transaction | RM v2.5 §§21.2.2, 22.2.2.10; hypothesis O2 | Attribution |

#### WCH in-flight spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| USB 2.0 §8.4.5 | An idle IN answers NAK, and the edge arms nothing for the old session | Idle fall in place, IN registers unchanged |
| USB 2.0 §8.6 | Toggles are preserved in place; a detach restarts both at DATA0 | In-place toggle checks, scrub keeps the advanced toggle |
| USB 2.0 §5.8.3 | A full packet's ZLP is software until armed, and an armed ZLP is output in flight | Armed ZLP detaches, owed ZLP retires in place |

#### WCH in-flight host tests

On the HAL fakes in `port/wch/ch32v/src/hals/usbfs.zig`, `usbhs.zig` and `usbd.zig`, driving the
real poll with `usb_detach.testing.Probe`, as the existing controlled-detach tests do. Every
case but "Selection not set" runs with the HAL's in-place selection set.

| Case | Stimulus | Today's code | Required |
| --- | --- | --- | --- |
| Idle fall | Open, IN idle, OUT armed empty; fall | Detaches | Success; Closed; no endpoint register write; no pull-up change; generation advanced |
| Fall with IN armed | Open, data or ZLP armed; fall | Detaches | `Detached`; stop register state as today; no old completion |
| Fall with IN taken, completion unserved | USBD: CTR_TX of the bulk IN co-latched with the SETUP. USBHS: bulk IN TRANSFER co-latched with SETUP_ACT | Detaches | `Detached` |
| Fall with a reported OUT unread | `on_rx` reported, CDC not read: once a data packet, once a ZLP | Detaches | Success; one listen armed at the same toggle in both cases; the old bytes never read; a later OUT in Closed is drained |
| Rise from Closed with an old OUT latched | USBFS: the old OUT's TRANSFER latched before the SETUP's own TRANSFER, so the poll serves it first and the Closed drain consumes it. USBHS: R_TOG moved, with SETUP_ACT co-latched with the bulk OUT's held TRANSFER and INT_ST naming it. USBD: CTR_RX set or moved into the pending set by the gate service. Then the first new OUT after status | Rise from Closed never reached (the fall detached) | No delivery of the old packet; the toggle stays advanced; the new OUT is delivered once |
| USBHS tripwire, TRANSFER/TOKEN_SETUP route | Toggle moved, with the SETUP reported through TRANSFER/TOKEN_SETUP (`setup_data_transfer` `.inactive`); at a fall and at a rise from Closed | Detaches | `Detached`; no RX_CTRL write before the stop |
| USBHS tripwire, INT_ST names another endpoint | Toggle moved, with SETUP_ACT co-latched with a held TRANSFER while INT_ST names EP0; again with INT_ST naming the CDC notification IN, and a second function's OUT | Detaches | `Detached`; no RX_CTRL write and no `.retire` before the stop |
| USBHS toggle moved, no TRANSFER held | An earlier poll released the bulk OUT's TRANSFER as EP0's (SETUP_ACT co-latched, INT_ST naming EP0, that SETUP dropped as unstable); then a standalone SETUP_ACT carries the edge with INT_FG TRANSFER clear; at a fall and at a rise from Closed | Detaches | `Detached`; no RX_CTRL write and no `.retire` before the stop |
| Reset at either call | BUS_RST or ISTR RESET at entry, and after the OUT arm | `Detached` | `Unavailable`; nothing written after the read; the next poll's reset branch retires the runtime |
| Rise from Closed does not detach | Sequence of a fall, writes while Closed, then a rise, with no USBHS tripwire condition | Fall detaches | Rise succeeds with no stop |
| Selection not set | Each HAL with the selection cleared: idle fall | Detaches | `Detached` at the first call, as today |
| Two CDC functions | A's IN idle and B's IN armed; A falls | Detaches | Success; B untouched |
| Close record | 1200-baud fall in place, then one with output in flight | Counted, detached | Both counted, the first with the runtime still configured |

#### WCH in-flight hardware tests

Both run with the in-place selection set. A controller whose runs pass gets its selection set
in the HAL ([WCH retirement](#wch-retirement-without-a-fence)).

| Test | Target and stimulus | Expected result |
| --- | --- | --- |
| H21 | USBD on a CH32V203 board, USBFS and USBHS (both speeds) on the YD-CH32V307VCT6; Linux with `usbmon`, then Windows. (a) Close and reopen an idle terminal with a host read pending. (b) Close while the image writes without pause and the host does not read. (c) Close at swept delays after the device arms one tagged packet with a read pending | (a) No disconnect; the first new packet B arrives once and no old byte follows the fall. (b) Re-enumeration, and no byte of the old stream on the new handle before its open. (c) Each run either stays attached with the tagged packet delivered before the fall's SETUP in `usbmon`, or detaches; never stays attached with the tag after the fall |
| H22 | Same boards. With DTR low (Closed), the host writes a tagged OUT A and raises DTR at swept delays after A's ACK, from back-to-back, then writes B after the rise status | A never reaches the application in Open; B arrives once; the next OUT is accepted at the right toggle (no silent drop as a duplicate). On USBHS a variant holds the TRANSFER interrupt that names the data IN endpoint while the host sends OUT to the CDC endpoint, and checks INT_ST and the OUT toggle: the attribution test must not pass on that OUT. Settles O2 on each controller |

#### WCH in-flight prior art

| Port | What it does at a DTR edge | Reused here | Why WCH differs |
| --- | --- | --- | --- |
| RP2040 B2, RP2350 | IN: EP_ABORT, then EP_ABORT_DONE, then the BUFF_STATUS reconciliation decides whether the host took the packet. OUT: never aborted; the listen is kept, and completions written back before the dispatch returns are scrubbed (kept-listen attribution) | The kept OUT listen and its attribution rule, with the boundary moved to the check (Attribution) | No WCH controller has an abort handshake; WCH needs no withdrawal for an idle IN, and detaches instead of withdrawing an armed one |
| Nordic nRF5x | IN: disarm with EPINEN kept on, a 100 µs guard, a re-read for a late ACK. OUT: EPOUTEN off, a guard, a toggle check | The rule that a race the hook cannot account for stops the function | The WCH path takes no fence, so the fence-qualification rule ([Retirement qualification probes](#retirement-qualification-probes)) does not apply to it: it writes only an endpoint at NAK, or on USBHS one under a held completion that its own read attributes, and stops at the tripwire otherwise |
| RP2040 B0, B1 | Stops the function at the first call, as each WCH controller does until H21 and H22 select its in-place path | The stop, the hold and the fresh init | B0 and B1 keep the stop at every fall; whether the idle-IN rule here would serve them too is not part of this design |
| WCH configuration retirement (`ep_open`, `ep_close_all`) | Writes NAK at DATA0 to both directions under the SETUP dispatch's hold and drops the HAL state; USBHS sets `setup_data_transfer` to `.retire` from INT_ST | `retire_setup_data_transfer`'s release of a held TRANSFER without dispatch, for the USBHS scrub | Configuration retirement resets the toggles, which a session edge must not do (USB 2.0 §8.6) |

#### What changes in code

- `ep_retire` in `hals/usbfs.zig`, `hals/usbhs.zig` and `hals/usbd.zig`: the decision, the
  OUT case table, the USBHS attribution test and tripwire, and the reset reads, selected by a
  constant per HAL that is true once H21 and H22 pass on that controller, as they do on USBHS,
  USBD and the CH32V30x USBFS; USBFS on CH32V20x keeps it false until they pass there; with
  `Config.retire_in_place` false, the unconditional `stop` stays.
- The init comments in the three HALs and the module comment of `hals/usb_detach.zig`, which
  say that no WCH controller can retire a bulk endpoint in place.
- The doc comments of `DeviceInterface.ep_retire` and `retire_by_detach` in `core/src/core/usb.zig`,
  and the comment on the Initial exception in `CDC.set_control_line_state`, which says the
  attachment began after the previous session's detach: on WCH, Initial can follow an in-place
  session after a SET_CONFIGURATION.
  `retire_by_detach` keeps its name and its effect on CDC (the pre-DTR stream kept at the first
  rise) and is documented as "`ep_retire` can end a session by controlled detach": always on
  RP2040 B0/B1, and on WCH at a fall with output in flight, at the USBHS OUT tripwire at either
  edge, and at every fall while the in-place path is not selected.
- The host tests above, in the three HALs and in `core/src/core/usb/drivers/CDC.zig`'s tests.

### Retirement qualification probes

Use a firmware trace marker at fence acquire, completion reconciliation and rearm. The host
records tokens, payloads, ACKs and PIDs on the wire, and issues a final retry after each
swept edge. Label the old and next payloads distinctly. A pass requires the traced
ownership sequence and a documented or derived bound on each enabled wait. An
unobserved failure in a finite sweep alone does not qualify in-place retirement.
For **each** probe that fails or cannot establish its bound, select [controlled
detach](#controlled-detach-when-in-place-retirement-does-not-qualify) for that controller
and run the fallback case in the host and hardware plan. The rule governs a fence, a write
that takes an endpoint from the SIE while it can still serve it. An in-place path that never
writes such an endpoint is not subject to it; WCH's is selected by H21 and H22 instead
([WCH retirement](#wch-retirement-without-a-fence)).

The bench settled the selection in the controller table. On nRF52840 the IN disarm with
EPINEN kept on and a 100 µs guard passed the r_in criterion at every swept offset; a sequence
that turns EPINEN off and on around the clear with no wait failed it
([Nordic IN retirement guard](#nordic-in-retirement-guard)). The OUT guard is not qualified at
token level: in the OUT sweep one fence offset passed and the others were inconclusive,
because in most of their repetitions the racing packet latched only after re-enable with the
toggle unchanged through the fence, which the probe cannot tell apart from a host retry of a
packet NAKed through the fence; that needs a bus capture
([Disabled endpoints can answer as stalled](#disabled-endpoints-can-answer-as-stalled) gives the results).
On RP2040 B2 EP_ABORT failed for an armed bulk OUT listen, so OUT is
retired without it; on RP2040 B0/B1 the whole-controller stop passed and is the mechanism.
No WCH probe has run, so no WCH controller withdraws an armed IN packet: a fall with output in
flight detaches, as does the USBHS OUT tripwire at either edge. Every other edge that calls the
hook retires in place without a fence once H21 and H22 select that path on the controller, and
detaches at every fall until then ([WCH retirement](#wch-retirement-without-a-fence)).
The WCH rows below are candidate fences for withdrawing an armed IN, which this design does
not use. A WCH probe that passes would let that controller retire an armed IN in place too;
one that fails leaves the armed IN to the detach and does not change the in-place path. nRF52833 has not been probed
separately; it shares the nRF52840 path until it is.

| Controller | Firmware stimulus | Host action | Measurement and pass criterion |
| --- | --- | --- | --- |
| RP2040 B0 and B1 | Stage separate armed IN, OUT and halted real OUT cases. Exercise a direction-local endpoint-control disable and candidate bounded idle fence without EP_ABORT, then retire and restore the endpoint | Sweep bulk tokens and ACK completion around disable, including a token already started and continuous retries; reopen and clear halt in a separate run | Capture AVAILABLE, FULL, PID and BUFF_STATUS before and after the grant, plus STALL responses. Require a defensible bound for all pre-disable STATUS writebacks, no old arm served after the grant, no writeback after reuse, and correct next PID or DATA0 after clear. If endpoint disable gives no provable idle boundary, use USBCTRL reset and re-enumeration |
| nRF52840 and nRF52833 (run on each) | Load A by EasyDMA, independently queue A in `in_pending` after wake timeout, and bank two old OUT packets. Exercise direction disable/re-enable with the proposed ownership test and capture ENDEPIN, EPDATASTATUS, SIZE.EPOUT and toggle | Sweep IN transactions before, during and after acquisition, both ACKed before the fence and never taken. Sweep an already-started old OUT transaction across EPOUTEN disable, EPDATASTATUS clear and SIZE.EPOUT release. Retry on re-enable and send two new OUT packets before foreground rearm | Require retirement of loaded and deferred IN (including ZLP), no old payload or publication on re-enable, exactly one accounting of the racing ACK, correct next PID and exactly two new OUT deliveries. Account for the racing old OUT once without reporting it in the next generation and verify a usable replacement listen. Measure the disable-to-last-ACK/latch/slot-fill bound, loaded-IN withdrawal and ACK cutoff on each part. Otherwise select USBD disable and re-enumeration |
| WCH USBFS | Mark entry and release of SETUP TRANSFER under INT_BUSY. Retire an armed IN and an OUT with earlier completion. Observe endpoint response and length registers before W1C | Race IN and OUT across the held flag, then issue first new bulk tokens as the flag clears | Require NAK while fenced, one prior event accounted for, stable PID/length before publication and no lost completion or old payload. If a successful data token enters the held interval, an armed IN keeps the detach |
| WCH USBHS | Exercise standalone SETUP_ACT, SETUP_ACT co-latched with a bulk TRANSFER, and TRANSFER with TOKEN_SETUP alone, including its own W1C and OUT restore tail. Instrument token, TOG, TOG_OK, response and flag access; force a busy NAK after the sampled completion | Sweep competing IN/OUT during all three SETUP paths and across rearm, at full and high speed, including retries that overwrite TOG_OK | Require no successful token through either fence during reconciliation, one attribution of the co-latched data event, old completion suppressed, new event retained, and correct next PID. If the standalone path gives no bounded fence at either speed, an armed IN keeps the detach |
| WCH PMA USBD | Instrument STAT NAK, direction-local CTR/DTOG and PMA access. Use the PMA fixture to inject late addressed bulk CTR and opposite-direction CTR between register operations, then reproduce the window on hardware | Sweep IN ACK or OUT reception across the addressed STAT write and send unrelated traffic in the opposite direction before rearm | Require a bound from inhibit to stable PMA/CTR, no old callback, correct resulting PID and continued opposite-direction completion. If a late status update can invalidate the fence or touch reused PMA, an armed IN keeps the detach |

### Timing budget

| Quantity | Budget | Source and owner | Failure/result |
| --- | --- | --- | --- |
| CDC class work | Fixed number of state updates, up to two hook calls per edge, one bounded packet consume/rearm per Closed completion | CDC dispatch, existing fixed buffers | No EP0-status wait or unbounded drain loop |
| RP2xxx B2/RP2350 acquisition | At most 1,000 µs per IN EP_ABORT and per OUT writeback wait | HAL deadline, DONE when idle, H8 for idle/suspended evidence | Assert and hold USBCTRL reset before fatal panic |
| RP2040 B0/B1 acquisition | None: the first retirement call stops the function | Controlled detach | Host re-enumerates before the new session |
| WCH USBFS, USBHS and PMA USBD acquisition | None: no wait. A fixed number of register accesses per call, inside SETUP dispatch before its status. The IN call stops the function with output in flight, the USBHS OUT call at its tripwire at either edge, and the first call at every fall while the in-place path is not selected | [WCH retirement](#wch-retirement-without-a-fence); USB 2.0 §9.2.6.4 | After any of those stops, the host re-enumerates before the new session |
| Nordic acquisition | IN: a 100 µs guard after the disarm, EPINEN kept on. OUT: a 100 µs guard after EPOUTEN off. Both are counted in DWT cycles at 64 MHz by the HAL's `wait_cycles`, whose read bound still waits the count out when the counter stops. At most 200 µs of guard per DTR edge, inside SETUP dispatch before its status. Existing EasyDMA/ForceNormal guards each cap polling at 2²⁰ register reads | A full-speed 64-byte bulk transaction takes at most 59.2 µs ([Nordic IN retirement guard](#nordic-in-retirement-guard), USB 2.0 §5.11.3); late IN ACK and late OUT latch observed on nRF52840 (Controller table); HAL `EASYDMA_WAIT_TURNS`, `WAKE_WAIT_TURNS`, PS v1.11 §§6.35.8, 6.35.12 and nRF52833 PS v1.7 §§6.33.8, 6.33.12 | A toggle the OUT guard cannot account for, or an IN ACK seen at the IN guard's re-read, stops the function. An unexpected missing END or unsafe access triggers system reset even in quarantine |
| Nordic reconfiguration | 100 µs once per `ep_close_all` call that reaches the registers: SET_CONFIGURATION while configured (the same value included), SET_CONFIGURATION(0), and poll's reset branch with a configuration live. Inside SETUP dispatch before its status, or inside the reset branch. `ep_open` adds no wait. Counted by `wait_cycles` as the retirement guards are | The 59.2 µs transaction bound ([Nordic guard on reconfiguration](#nordic-guard-on-reconfiguration)); USB 2.0 §9.2.6.4 allows 50 ms for a standard request with no data stage, and §9.2.6.2 gives 10 ms of reset recovery before the host's first request | No tripwire: `ep_close_all` cannot fail, and a bit later than the guard is excluded by the bound, as for the IN retirement |
| Controlled detach | Pull-up off for more than 2 ms, 20 ms on WCH PMA. RP2xxx counts microseconds of its timer from the stop. WCH reads HAL time (`hal.time.get_time_since_boot`, the SysTick or TIM2 time base selected at startup, [ch32v-startup.md](ch32v-startup.md)), floored, from the stop; startup must establish usable HAL time before USB init. Nordic counts 70 ticks of the HAL time RTC at 32768 Hz (PRESCALER never written) from the poll that sees ENABLE read 0, and applies the same hold at boot | USB 2.0 §7.1.7.3/Table 7-13 for TDDIS; HAL timer. A hold read in whole units ends only once two readings differ by more than the minimum. A time base that is not crystal-derived is sized for a clock up to 5 % fast: the Nordic RTC runs on the LFRC, calibrated once at `hal.time.init` and given as "32.768 kHz +/-500 ppm" with a frequency that "will be affected by variation in temperature" (nRF52840 PS v1.11, CLOCK), so a release at N ticks is more than N − 1 periods of such a clock after the sample; both WCH time bases count a clock derived from HCLK, which can come from the HSI | Host re-enumerates before the new session |
| EP0 status and foreground latency | Existing control timing and normal polling cadence | Core/HAL and application | No CDC wait for an abandoned status |

### Spec rules

| Clause or contract | Session and hook rule | Regression evidence |
| --- | --- | --- |
| CDC PSTN 1.2 §6.3.12 | Use DTR bit only for valid edge events. RTS and same-level DTR are inert | Invalid direction/length/interface, RTS-only, initial low, first rise |
| USB 2.0 §§5.5, 5.8 and 8.5.3, Control lifetime | A software-owned status follows acceptance of its own SETUP. Host sends new bulk I/O only after rise status | First new OUT immediately after accepted rise status |
| USB 2.0 §§8.6.1–4 and 9.4.5 | Preserve the controller's sequence and halt during retirement. Clear-feature resets DATA0 under the existing halt contract | Both PIDs, racing completion, halted RX/rearm and wire STALL |
| USB 2.0 §5.8.3 and Packet lifetime | Retire accepted IN payload and ZLP, even if deferred. The next healthy idle submission is owned whole, or a fault stops the device | Accepted deferred ZLP, refused ZLP, next-generation termination |
| Configuration lifetime | Reset/reconfiguration retires leases and resets generation identity. Partial failure stops the whole device | Fall failure before IN or rise failure after OUT, reset/detach/reselection |
| Session API | A generation change discards application-owned terminal state and abandons the operation in progress | Old command batch and report stop, Closed discard cannot feed delivery watchdog |
| CDC PSTN 1.2 §6.3.10, §6.3.11 Table 17 and §6.3.12, Close record | A valid fall advances `count`, and `touches` when the `dwDTERate` in force at it is `touch_bit_rate`, before retirement, in storage that is zero at image start and outlives every configuration and controller re-init after it. Any change of `touches` since the consumer's last action is a request | Fall counted before `Detached` and `Unavailable`, record kept across reset, detach and a carried re-init, a touch followed by another close still a request, no count for RTS-only or a repeated low |

### Prior art

- TinyUSB 0.21.0 `cdc_device.c:cdcd_control_xfer_cb` records line state at control ACK. DTR
  clear can make its TX FIFO overwritable (configurable, default enabled). Its write path still
  queues and flushes and it does not fence bulk endpoints on DTR. Reuse the principle that a
  closed terminal should not stall log producers. Here closed writes are consumed and dropped
  to prevent buffered suffixes reaching a later session. [TinyUSB 0.21.0 cdc_device.c](https://github.com/hathach/tinyusb/blob/0.21.0/src/class/cdc/cdc_device.c)
- In Zephyr v4.5.0, `usbd_cdc_acm.c:usbd_cdc_acm_ctd` publishes a control-line-state event and updates
  the UART view. `cdc_acm_poll_out` and the TX worker service queued UART output independently
  of a DTR retirement. The CDC ACM sample can wait for DTR at application level. Reuse explicit
  state visibility for the app. The historical `cdc_acm.c` class exposes DTR through the UART
  line controls as well. The v4.5.1 release notes list a CDC shell-output fix. The source
  comparison here uses the accessible v4.5.0 tag. [Zephyr v4.5.1 release notes](https://github.com/zephyrproject-rtos/zephyr/releases/tag/v4.5.1), [Zephyr v4.5.0 class](https://github.com/zephyrproject-rtos/zephyr/blob/v4.5.0/subsys/usb/device_next/class/usbd_cdc_acm.c),
  [CDC ACM sample](https://github.com/zephyrproject-rtos/zephyr/blob/v4.5.0/samples/subsys/usb/cdc_acm/src/main.c),
  [legacy v4.4.0 class](https://github.com/zephyrproject-rtos/zephyr/blob/v4.4.0/subsys/usb/device/class/cdc_acm.c)
- Linux gadget v7.3 `f_acm.c:acm_setup` records handshake bits. In the inspected
  `u_serial.c` revision, `gs_close` waits
  for software TX drain within a bound and resets or frees its write FIFO. `gserial_disconnect`
  disables endpoints and frees request queues at USB disconnect. Reuse the separation of
  software buffering from endpoint ownership, with DTR retirement added between those lifetimes.
  [f_acm.c](https://github.com/torvalds/linux/blob/v7.3/drivers/usb/gadget/function/f_acm.c),
  [u_serial.c at edb471108cf1](https://gbmc.googlesource.com/linux/%2B/edb471108cf1477c44b95e87e8cec261825eb079/drivers/usb/gadget/function/u_serial.c)
- ESP-IDF's `esp_tinyusb` 3.0.1 wrapper forwards line-state callbacks and has separate
  `tinyusb_cdcacm_write_queue` and `tinyusb_cdcacm_write_flush` entry points. Flush is a
  bounded attempt to advance TinyUSB TX, not a DTR fence. Keep the distinction between
  accepting application bytes and delivering them to the host. [esp_tinyusb 3.0.1 component](https://components.espressif.com/components/espressif/esp_tinyusb/versions/3.0.1/readme),
  [3.0.1 CDC-ACM changelog](https://components.espressif.com/components/espressif/esp_tinyusb/versions/3.0.1/changelog)
- The 1200-baud touch. The host side is the Arduino tools' `Touch1200bps`: open the port at
  1200 bit/s, clear DTR except on Windows, close. TinyUSB 0.21.0 stores the line state after
  the status stage of every SET_CONTROL_LINE_STATE (`CONTROL_STAGE_ACK`) and then calls
  `tud_cdc_line_state_cb(itf, dtr, rts)`, whose declaration says "Invoked when line state DTR &
  RTS are changed via SET_CONTROL_LINE_STATE"; the call is made at every such request, changed
  or not. Adafruit TinyUSB for Arduino reacts in that callback: when DTR is clear on the first
  CDC instance it reads `tud_cdc_get_line_coding` and enters the bootloader if the rate is 1200.
  Arduino's SAMD core (`Serial_::setup` in `USB/CDC.cpp`) tests `dwDTERate == 1200` with DTR
  clear at each SET_LINE_CODING and SET_CONTROL_LINE_STATE, calls `initiateReset(250)` when the
  test holds, and `cancelReset()` when it fails. Both act on DTR low as a level at each request,
  where the [Close record](#close-record) counts only a fall from Open ([The 1200-baud
  touch](#the-1200-baud-touch) gives the reason). What the record takes from them is the rate
  test: the `dwDTERate` in force when the request that clears DTR is handled, compared with
  1200. It counts instead of calling back, because a reset from inside SETUP dispatch would
  precede the status, and the consumer reads the record from foreground after the poll.
  [go-serial-utils v0.1.4 reset.go](https://github.com/arduino/go-serial-utils/blob/v0.1.4/reset.go),
  [TinyUSB 0.21.0 cdc_device.c](https://github.com/hathach/tinyusb/blob/0.21.0/src/class/cdc/cdc_device.c),
  [cdc_device.h](https://github.com/hathach/tinyusb/blob/0.21.0/src/class/cdc/cdc_device.h),
  [Adafruit TinyUSB Arduino 3.8.3 Adafruit_USBD_CDC.cpp](https://github.com/adafruit/Adafruit_TinyUSB_Arduino/blob/3.8.3/src/arduino/Adafruit_USBD_CDC.cpp),
  [ArduinoCore-samd 1.8.14 CDC.cpp](https://github.com/arduino/ArduinoCore-samd/blob/1.8.14/cores/arduino/USB/CDC.cpp)
- Core's driver allocation (`usb/configuration.zig`: `DriverAlloc`, `initial_driver_alloc`,
  `init_with_alloc`, as HID uses for its buffers) is per-driver storage that the controller
  keeps across configurations. The close record uses it, so it needs no new core state.
  `cdc_console.poll` in the nRF5x examples already carries `configuration_generation` across
  its controller re-init; it carries `driver_alloc` the same way.
- This doc's [Endpoint halt](#endpoint-halt) retires an undelivered OUT while clearing halt
  and resetting DATA0. Share the local ownership mechanics. This doc's Configuration lifetime
  invalidates the whole set of endpoints. Keep that as the reset/reconfiguration authority.

### Consumer trace

Applications that hold output, partial input, command batches or deferred replies across
polls compare configuration and session generation after every poll, including polls
inside helpers. On a change, discard this state and abandon the command or report in
progress without replay. Carry the initiating identity through the entire batch, command
or report. A later write cannot claim a new identity for the remainder of an old operation.
This rule applies to application-owned terminal data. A completed self-test report is a
device result. A periodic producer may send it in a later session only as a new, whole copy
starting at byte zero under that session's identity. A report completed before USB starts
first acquires a send identity when an eligible runtime begins transmitting it. Each
periodic attempt checks the current identity before starting. A boundary abandons any
in-progress copy and its send cursor, even if a retained report is available for a later
whole transmission. CDC clears its own buffers and HAL state.
Paths below are relative to `examples/` except where noted.

| Caller | What it holds | What it drops | Extra step |
| --- | --- | --- | --- |
| `raspberrypi/rp2xxx/src/usb_cdc.zig` | Echo input and periodic or echo writes | Input and interrupted output | Use the shared writer check |
| `raspberrypi/rp2xxx/src/pio_selftest/cdc_write.zig` | Write suffix across polls | Interrupted write | Use the calling operation's identity |
| `raspberrypi/rp2xxx/src/pio_selftest/selftest.zig` | `run` command batch and `run_all` report | Remaining commands and in-progress report | Carry the initiating identity through `handle`, `run_all` and each write. Stop the batch after a handler polls across a change |
| `raspberrypi/rp2xxx/src/rp2350_only/sha256_selftest.zig` | `main` command batch and `run_all` report | Remaining commands and in-progress report | Carry the initiating identity through dispatch and every result line. Stop the batch after a handler polls across a change |
| `raspberrypi/rp2xxx/src/low_power_selftest.zig` | Per-line log and input parser | Log lines and partial input | Each line goes to the identity current when written; input resets on change; a batch stops after a command if the identity changed |
| `raspberrypi/rp2xxx/src/rp2350_only/non_secure_selftest.zig` | Command bytes and the suite run | Case and summary lines | A command captures the identity it was read under; its lines go only to that identity, a run stops at the first refused result line, and the batch stops after a command that polled across a change; a panic line goes to the identity current when it is written |
| `raspberrypi/rp2xxx/src/kv_store_reset.zig` | Command input, a live workload and `report.report(Board.log)`, which can poll at each line | Commands and all remaining output from an interrupted workload or report invocation | Pin the identity across every `Board.log` line of the invocation. Keep persistent workload evidence |
| `raspberrypi/rp2xxx/src/esp_peer.zig` | Record queue, partial commands, and command and trial owners | Verdict and trial records, and old input | A command's records, including a deferred `lp_trial`'s, go only to the issuing session; records queued for an ended session are dropped, and input resets on change. `status` and `lp_status` repeat every verdict a run needs, so a host judges a run from the reply in its own session (`examples/espressif/esp/tools/bench/pico_peer.py`). Keep underlying device measurements |
| `wch/ch32v/src/usb_cdc.zig` | Echo input, writer's remaining bytes, and the bench command's session (`command_received` and `reply`, used by `selftest_adc` and `selftest_timer`) | Input, interrupted output and the rest of a bench report | The writer compares the core configuration generation and the session generation directly. `command_received` records the session that sent the command, and `reply` writes only to it |
| `wch/ch32v/src/usb_cdc.zig` built for `yd_ch32v307vct6_usbfs` (the YD-CH32V307VCT6 with `hal.usb` on USBFS) | Echo input and the writer's remaining bytes | Input and interrupted output | The same checks as the row above, over the USBFS HAL |
| `wch/ch32v/src/selftest_console.zig` (shared by `selftest_rtc`, `selftest_flash`, `selftest_wdg` and `uf2_selftest`) | The session whose byte `wait_for_host` or `read` took, and the line `print` is queuing | The rest of the run's report | `print` returns `error.Disconnected` once that session has ended, which ends the run; the next run waits for a byte from a new session. `read` hands the run to the session that sent its bytes, so `uf2_selftest`'s replies go there, and tells when they come from another session than the last ones, so that `uf2_selftest` drops the partial line |
| `port/wch/ch32v/src/boards/uf2_loader.zig` (from the repository root: `Guard`, fed by `selftest_console.port`) | The 1200-baud touch count it last acted on, zero at image start, the configuration and session generation of the last poll, and how much of the line `uf2` the current line has matched | The partly matched line | A return to the loader by closing the port at 1200 baud follows the consumer rule of [Close record](#close-record): `selftest_console.port` passes `closes()`, and a `touches` other than the kept one is a request, whatever closes or reopens followed the touch, also when the close detached the device and the poll sees it under the next configuration, and also when it came during a `print` that polled USB without `Guard`. A touch from before the first poll is a request too: the record starts with the image. The identities serve only the line `uf2` |
| `wch/ch32v/src/selftest_can.zig` | The session whose start byte began the run, and the line `report` is writing | The run's remaining result lines | `report` writes only to the session that sent the start byte; the CAN checks still run |
| `wch/ch32v/src/net/usb_console.zig` | Cached `dtr_since_ms` and `open`, and `QueueOwner` (shared by `sd_card` and `ethernet_echo`) | Timer origin, cached eligibility and queued log bytes | Reset both on a configuration or session change. Restart the 200 ms settle interval on the observed new DTR-high, on identity change and on Initial→Open without a generation change (the controlled-detach first rise). `QueueOwner` binds queued bytes to a session and clears them when it ends. A workload started with no terminal open goes to the first session its output reaches |
| `wch/ch32v/src/sd_card.zig` | `usb_logs`, SD workload diagnostics, summary, and the local formatted line in `console_log` while it calls `service_usb` for space | Queued logs, a waiting line and remaining emissions from an interrupted workload or summary copy | Carry the initiating identity through `run_tests` diagnostics and each summary copy. In `console_log` check it after each nested poll and again before enqueue. A cleared queue cannot accept an old local line. A later periodic completed summary starts a whole new copy |
| `wch/ch32v/src/net/ethernet_echo.zig` | `uart_logs` used for USB output | Queued USB diagnostics | `uart_log` formats and enqueues without polling. Guard the later drain with the core identity and current settled open |
| `nordic/nrf5x/src/cdc_console.zig` | `Lines` accumulator, `write_all` suffix and the controller rebuild after the HAL's own stop, carrying `driver_alloc` | Partial line, interrupted write and configuration identity | Check identity when reacquiring the same Runtime type after poll. Advance `configuration_generation` across the `.init` reset instead of returning it to 0 |
| `nordic/nrf5x/src/usb_cdc.zig` | Partial command and output | Input and interrupted output | Use shared console checks |
| `nordic/nrf5x/src/xiao_probe.zig` | Partial command and reply | Input and interrupted reply | Use shared console checks |
| `nordic/nrf5x/src/usbd_ep0_probe.zig` | Partial console command; the console writes nothing | Input | Keep independent probe state |
| `shared/lines.zig` (the nRF5x examples' `cdc_console.Lines`, and the shared OpenThread command line) | A partial input line and the connection number it was typed in | The partial line | `sync` drops it whenever the number changes or the connection goes. The nRF5x examples pass the configuration and session identity as that number |
| `shared/openthread_console.zig`, used by `nordic/nrf5x/src/openthread_cli.zig` and `espressif/esp/src/openthread_cli.zig` | Input framing, the `out` ring of CLI text and the pending command | Partial input, queued output and replies from a retired session's command | Attribute by the connection captured at dispatch (below); clear text bound to an ended connection on change. The nRF board numbers connections by the configuration and session identity; the ESP board, on USB Serial/JTAG, has a single connection |
| `nordic/nrf5x/src/ieee802154_sniffer.zig` | Held input, pcapng ring and `pending_reply`/`awaiting_receive` in `Sniffer` | Held input, queued blocks and both deferred reply fields | Stop the old capture and require a fresh `start` from the new terminal. `drivers/src/ieee802154/Sniffer.zig:start` emits fresh pcapng Section Header and Interface Description blocks before capture records |
| `nordic/nrf5x/src/imu_common.zig` (the loop of `imu_stream`, `attitude` and `imu_mount_check`) | Report offset, input line and the 100 ms settle after the rise to Open | Partial report and partial input | Restart the report copy at byte zero on identity change; completion uses `session().tx_idle` |
| `nordic/nrf5x/src/selftest/ble.zig` | `report_offset`, in-progress report, partial input and repeat timer | Interrupted copy, cursor, input and pending repeat | Start any later copy at byte zero. Check eligible initiating identity and completed IN including the final ZLP before feeding bootloader fallback. Closed consumption cannot count as delivery |
| `nordic/nrf5x/src/selftest/ble_gate.zig` | `report_offset`, `replay_at` and command framing | Interrupted report, offset, scheduled repeat and input | Closed consumption cannot count as report completion |
| `nordic/nrf5x/src/selftest/coex.zig` | USB cursor, pending report and command framing | USB report copy and command state | Keep underlying evidence and independent RTT cursor. Start any later USB copy at byte zero |
| `nordic/nrf5x/src/selftest/harness.zig` | `serve` batch, partial input, retained `report_buf` and current `log` fragment | Remaining batch, line and interrupted report or log | Check the initiating identity after `rerun`, `log` or any nested poll before resuming batch dispatch. Carry it through handler output. Each periodic copy of completed `report_buf` starts at byte zero |
| `nordic/nrf5x/src/selftest/ieee802154.zig` | Harness report and `PassiveCapture.step` line/cursor | Interrupted report or partly emitted live record | Continue radio service and emit only fresh capture lines |
| `nordic/nrf5x/src/selftest/ieee802154_timed_peer.zig` (`shared/ieee802154_timed_peer.zig`'s `Peer`), `ieee802154_rail_peer.zig`, `ieee802154_events_peer.zig` and `ieee802154_mg24_peer.zig` | The line or log ring a `harness.serve_stream` stream is writing | The rest of a line a retired session took part of | The harness calls the stream's `boundary` on every identity change. The RAIL, event and MG24 peers leave the whole lines queued at a boundary for the next session; while that session is Closed, `CDC.write` takes and drops them with everything else |
| `nordic/nrf5x/src/circuit_playground_bluefruit/` (`console.zig`, and through it the examples and the hardware probe) | An offered line, a `print` in progress, an attended probe step, a key prompt, the microphone, touch and controls reports, the bootloader-request watch and the terminal settle | The rest of the offered or printed line, the attended step, a pending report line | Each carries the identity it began under and ends when it is no longer current. A key prompt reads the identity, then serves USB on every path before it checks for a session, so that a loop of prompts without a host still lets one enumerate the board. A bootloader request follows the consumer rule of [Close record](#close-record): `Console.poll` passes `closes()` to the bootloader-request watch, which keeps the 1200-baud touch count it last acted on from zero at image start, so a close at 1200 baud counts also when it came before the watch's first read, and also when it, and any close or reopen after it, came while `print` or `write_all` polled USB without the watch. `cdc_console.poll` carries the record across its controller re-init. The terminal settle restarts at every session change |
| `nordic/nrf5x/src/kv_store_reset.zig` | Its own command loop: command batch and partial input, the output of a command, `report.report(harness.log)` and the workload's lines | Remaining batch, partial input and all unissued lines of the interrupted output | Pin the identity in every pass of the loop and at the start of the workload. After a command, go on with its batch only while the identity is still the one that sent it. Keep underlying workload evidence |
| `nordic/nrf5x/src/selftest/analog.zig` | Harness `finish` report | Report in progress | Use harness generation checks |
| `nordic/nrf5x/src/selftest/harness_check.zig` | Harness `finish` report | Report in progress | Use harness generation checks |
| `nordic/nrf5x/src/selftest/harness_min.zig` | Harness `finish` report | Report in progress | Use harness generation checks |
| `nordic/nrf5x/src/selftest/ieee802154_enhanced.zig` | Harness `finish` report | Report in progress | Use harness generation checks |
| `nordic/nrf5x/src/selftest/p256.zig` | Harness `finish` report | Report in progress | Use harness generation checks |
| `nordic/nrf5x/src/selftest/sense.zig` | Harness `finish` report | Report in progress | Use harness generation checks |
| `nordic/nrf5x/src/selftest/storage.zig` | Harness `finish` report | Report in progress | Use harness generation checks |
| `nordic/nrf5x/src/selftest/timing.zig` | Harness `finish` report | Report in progress | Use harness generation checks |
| `nordic/nrf5x/src/selftest/fallback_hang.zig` | Harness `init` only | No application CDC data | No CDC change |
| Nordic OpenThread RCP `nordic/nrf5x/src/openthread_rcp.zig` and `modules/openthread/src/rcp.zig` | Spinel frame and send offset across polls, partial receive framing | Old frame remainder and partial receive state when either identity changes | The transport reads DTR from `session()`, reports `session().generation` as its terminal identity beside the configuration generation, and reports a slice sent only while the snapshot is eligible and transmit-idle. The RCP's handling of a terminal change is table 3 of [openthread-rcp.md](openthread-rcp.md). A same-session pseudo-reset (Spinel RESET) still calls `discard_rx()` |
| Core `TestDevice`, RP2xxx/Nordic HAL CDC fixtures and WCH example fake | Direct Runtime test state | State from a retired test generation | Exercise the new transitions alongside initial stream behavior |
| `microchip/samd21/src/usb_cdc.zig` | Echo input that waits for the writer | That input | Compare the configuration and session generation before each echo. A new count of `closes().touches` returns to the bootloader through `Device.leave` |
| STM32F103 `src/usb_cdc.zig` | Separate `usb_internals` stack | Outside the shared session contract | No CDC change |

**OpenThread CLI attribution.** The OpenThread CLI attributes replies; it cannot cancel
them, because OpenThread exposes no cancel API. The `out` ring of
`examples/shared/openthread_console.zig` records the connection current when a line is handed
to `otCliInputLine`. The interpreter runs
one command at a time and ends each with a result line (`Done` or `Error …`), a line end and
the prompt (OpenThread `src/cli/cli.cpp:OutputResult`). Every callback text up to that prompt
belongs to the command and is dropped unless that connection is still current. Output outside
a command goes to the connection current when it is produced. Text queued before any terminal
goes to the first one. On the nRF board that includes text queued while CDC is in its Initial
session: the first DTR rise retires what CDC holds, so `out` keeps that text until the rise. A
host that sends in the Initial session without raising DTR is answered there, and becomes that
first terminal. A line typed in a new session while an old command is pending is
ignored by the interpreter (`ProcessLine`), and that command's output stays attributed to the
old connection. An empty line is answered locally with a prompt and is not dispatched.

### Regression and hardware plan

Add host-side regression tests with core `core/src/core/usb.zig:TestDevice`, the CDC
Runtime tests, and existing HAL register/controller fakes where available. Start by running the
new cases on today's code and record which failures detect each change. For already
correct behavior, assert it alongside the new invariant.

| Case | Required observation |
| --- | --- |
| Old OUT ACKed before fall without callback, already reported OUT, and partially read `rx_data` | Retire each old source, suppress only addressed old completions, leave exactly one hardware listen |
| Late old OUT while Closed before or after an ordinary completion, including ZLP | Closed callback consumes one packet and rearms. Rise removes anything still present, even if the old packet had no callback |
| First rise, repeated DTR/RTS, rapid reopen | An in-place first rise retires pre-DTR class and controller data. A fallback controller's first rise continues the fresh stream. Same-level requests do not advance. A first new OUT after genuine rise status but before the next poll is delivered exactly once |
| IN staging, armed data, racing host ACK, owed and armed ZLP | The hook resolves ownership and preserves the resulting PID, next generation contains no old data or callback, new full IN can terminate with its own ZLP |
| Nordic `in_pending`, wake timeout, and missing END | Queue data and separately optional length zero from a wake timeout. Dispatch edge before poll's deferred load and assert the retired packet never loads. Inject refused idle ZLP and unknown EasyDMA completion, require data service stopped by reset; a successful defer still owes one completion |
| Halted fall, halt with pending OUT in Closed, read/rearm while halted | Preserve STALL, full payload and length until consumed unless a DTR edge explicitly retires them. Verify the real hardware listen keeps halt on rearm. Check clear gives first DATA0 and no stale old OUT event |
| Whole-device failure | Keep old IN armed and fail OUT acquisition before IN retirement, then fail IN after OUT retirement. For RP2xxx inject missing DONE and assert USBCTRL reset precedes panic, with no DPRAM access after the failed fence. For WCH assert SIE reset (on USBHS reset and released, USB_CTRL = 0) and pull-up off, for Nordic assert teardown or SYSRESETREQ without waiting for poll. Check both directions and EP0 cannot serve new traffic, and fresh configuration can start only after restart |
| Reset at either retirement call | For every HAL inject reset before and after OUT acquisition/publication, between OUT and IN, before and after IN acquisition/idle publication, and before the reply. Drive the real poll path. The old poll exits on Unavailable without a reply, STALL, register tail or old callback. The next poll consumes reset before other events and retires the partially changed runtime once |
| Reset, detach, reselect, and unrelated events | Hardware loss wins over publication, identities are invalidated, and unrelated endpoint latches are preserved during successful retirement. Same-value reselection plus first rise in one poll changes core identity even if pointer, phase and session count match, resetting WCH eligibility and dropping both diagnostic queues |
| Log line waiting for space | Fill the WCH SD queue, start a formatted workload log, then change generation inside `service_usb`. Check that the old line is not enqueued once the queue clears and subsequent diagnostics from the interrupted workload are suppressed. Inject the same boundary during a formatted writer's space wait on RP2xxx, WCH echo and Nordic, verifying no old suffix is sent |
| Callers | Closed writers exit. BLE cannot feed fallback from discard. An edge inside PIO, SHA256 or harness dispatch drops the rest of the old batch and report. Sniffer cancels deferred replies and sends fresh headers on a fresh start. PassiveCapture drops its partial record. A coalesced WCH fall and rise drops old diagnostics and restarts the settle timer. Let an old esp_peer trial finish after queue clear and interrupt each KV report between two polling log calls. Neither path emits a later old line. For harness, BLE, BLE Gate and Coex change generation during a write and between scheduled repeats. Every later whole report starts at byte zero under the new identity, and a pre-USB report has no send identity until eligible |
| Close record | CDC: a fall from Open at 1200 baud advances `count` and `touches`; one at 115200 advances `count` only; RTS-only, a repeated low and a rejected request advance neither; a fall whose first `ep_retire` returns `Detached`, and one whose second returns `Unavailable`, are counted; a new runtime bound to the same allocation keeps the record; both counts wrap. Core `TestDevice`: a fall at 1200 on a `retire_by_detach` device, then the software retirement, a bus reset and a fresh SET_CONFIGURATION, leaves `closes()` with the touch on the new runtime while its line coding is the default. nRF5x `cdc_console.poll`, host-tested from the RP2xxx examples build as `usb_hid.zig` is: a fault stop with the configuration still held, then its re-init, keeps the record and advances the configuration generation; VBUS loss leaves the record through `on_bus_reset`. `Guard` and the Circuit Playground Bluefruit watch, each from a kept count of zero: the sequence open at 1200, no runtime, new configuration at the default rate with the advanced record asks once; a close at 1200 and a reopen at another rate between two reads asks; a close at 1200 and then a close at another rate between two reads asks; a close at 115200 alone does not; a touch before the first read asks |
| RCP adapter | With the RCP adapter integrated, change session during a partial Spinel RX or outstanding TX and verify it abandons the old frame. A pending IN packet or terminating ZLP in the same generation keeps transmit idle false. A same-session pseudo-reset still invokes the adapter's explicit RX discard |
| Nordic late old OUT during retirement | Inject an ACKed old OUT in the Nordic fake for both parts at EPOUTEN disable, EPDATASTATUS clear and SIZE.EPOUT release, including a late status/slot update after a sampled clear. Account for that old packet once, never publish it in the new generation, and verify the replacement listen accepts new data |
| Nordic loaded IN racing the retirement | The cases in [Nordic IN guard tests](#nordic-in-guard-tests): an ACK latched during the guard is accounted once with no callback, a stale bit never completes B1, EPINEN is never cleared, and an ACK after the guard stops the function |
| Nordic two new OUT packets after retirement | Copy and report the first packet, ACK the second before foreground read rearms, and verify that it waits until the next listen. Deliver both exactly once in order |
| Controlled detach | Force fallback (on WCH, a fall with the bulk IN armed, and on USBHS also the OUT tripwire) in each HAL's real poll path with a SETUP plus old EP0, bulk and unrelated completions pending, including Nordic deferred IN. A register/buffer access sentinel after Detached rejects any old-transfer touch. Assert no EP0 reply, STALL, deferred load or old callback. In a two-CDC composite close A and re-enumerate, while B never raises DTR and resumes pre-DTR I/O on its new handles. Assert pull-up off before reuse, minimum detach interval, core identity invalidated at loss and advanced again at fresh configuration, no old completion or fabricated status, and a clean accepting rise on the reattached device. Verify that the fresh first rise itself does not detach. Reacquire each port through its supported fresh init/startup path, then enumerate again and transfer on both directions. On RP2xxx seed an old flash-reset target and status, verify software-only owner release and successful `Polled.init` without the ordinary deinit path or an old flash callback. On Nordic check no second HFXO acquisition; on WCH check no old control, pool or RX restore state |
| Port events | RP2xxx fake injects BUFF_STATUS before AVAILABLE writeback and fresh completion after rearm. Nordic OUT-flow/DMA fakes separate copied A and local B. WCH USBFS fake checks INT_BUSY through SETUP. USBHS fake covers standalone SETUP_ACT, SETUP_ACT co-latched with bulk TRANSFER, and TRANSFER/TOKEN_SETUP alone at retirement, TOG_OK overwrite and both speeds. Reuse the EP0 prerequisite PMA fixture for late addressed bulk CTR and opposite-direction CTR preservation |

The controller runs the hardware plan after implementation. Record board and silicon revision,
host OS/driver/terminal, SETUP and status ownership, PID sequence, callback order, and tagged
A/B payloads in both directions. Run CDC qualification across all controllers before enabling
the common behavior: the fence probes where a controller takes a fence, and on WCH H21 and H22,
which select the in-place path ([WCH retirement](#wch-retirement-without-a-fence)). For H11–H14 exercise controlled detach by forcing that selection and
measure pull-up-off time, old handle invalidation and clean re-enumeration, including a
composite image with traffic on a non-CDC function. Run each numbered test's in-place
cases where the corresponding probe qualifies the mechanism, and on WCH where H21 and H22 have
selected it. On USBD (PMA), terminal open and
close cycling with the foreground kept away from `poll` after each control read is H18 of the
[merged-stage hardware test](#merged-stage-hardware-test). An open there depends on the SETUP
that follows GET_LINE_CODING being answered
([EP0 OUT latches that no stage follows](#ep0-out-latches-that-no-stage-follows)).

| Test | Target and stimulus | Expected result |
| --- | --- | --- |
| H11 | Pico 2 W (RP2350) and XIAO RP2040 (record revision). Close/reopen with A in flight both ways, a max-size old IN/ZLP, old OUT retries after fall, and B immediately after rise status. Exercise fall while halted, halt in Closed with OUT held, read/rearm under halt, and injected OUT abort timeout with IN still armed | No A in the new generation and exactly one B. An empty real halted listen gives STALL, and the first packet after clear is DATA0. Record H3's unarmed halt interval separately. Fault injection stops both directions and removes the pull-up before panic. Hold USBCTRL reset through the disconnect interval. In the detach run, demonstrate successful RP2xxx reacquisition and enumeration after releasing the old flash-reset owner without normal deinit. Qualify B0/B1 on separate silicon before the common release |
| H12 | Seeed XIAO nRF52840, plus nRF52833 separately. Repeat close/reopen with copied and hardware OUT slots, loaded IN, deferred data and deferred ZLP from a wake timeout. Sweep a racing old OUT across EPOUTEN disable, EPDATASTATUS clear and SIZE.EPOUT release. After rise send two new OUT packets so the second is ACKed before foreground reads the first and rearms. Inject missing END and try IN while the old endpoint would still be armed. Run the IN guard re-run of [Nordic IN guard tests](#nordic-in-guard-tests). Reconfiguration: on the XIAO nRF52840, with a host read pending on the bulk IN, send a raw usbfs control SET_CONFIGURATION with the selected value ([Nordic guard on reconfiguration](#nordic-guard-on-reconfiguration)), sweeping its delay against the device's IN load, then load B1 | Both old OUT slots retire. Account for any racing old ACK once without a new-generation callback, and verify the replacement listen still works. No host read or write fails as stalled during an IN retirement. Deferred and loaded IN never escape after retirement. Both new OUT packets arrive once in order. Controller-wide reset takes both directions offline before serving again. Across the reconfiguration B1 completes once at every delay; a host read may fail with EPIPE there, followed in usbmon by CLEAR_FEATURE(ENDPOINT_HALT) to the IN endpoint, after which the next reads work and nothing arrives twice. B1 arrives once at the host; where an EPIPE recovery kills a read URB, record from usbmon whether B1's IN completion came before the kill |
| H13 | If available, Nano CH32V203 for PMA/USBFS where routed, and YD-CH32V307VCT6 for USBHS. Record the actual board, peripheral and both USBHS speeds. Repeat A/B close/reopen, exercise USBHS standalone SETUP_ACT, SETUP_ACT co-latched with bulk TRANSFER, and TRANSFER/TOKEN_SETUP alone, USBFS busy NAK, and PMA late addressed bulk CTR while preserving opposite-direction CTR. The WCH in-place path takes no ownership grant; force each of its stops instead: a fall with the bulk IN armed, and on USBHS the OUT tripwire | Each controller preserves completion attribution/PID, isolates both directions at each stop, and delivers B once. A run on one WCH peripheral cannot qualify the others |
| H14 | Linux, Windows and macOS. Ordinary close/reopen, Linux with shortened drain timeout and pending reads, and explicit DTR control after joining old requests. Capture a successful close with observed fall, an unchanged-DTR close, and force a DTR clear to fail before dispatch followed by DTR-high. On the XIAO nRF52840, race a write against a DTR fall so that its OUT reaches the OUT retirement guard and fails, then reopen and write again | Record Linux old-TX retries and possible IN before withdrawal separately. Only the observed fall followed by accepted rise qualifies reopen. Failed clear can leave high DTR and make the new high request succeed at the same level with no retirement. Verify no new traffic before rise status in qualified cases. After the raced fall, record how the host recovered the pipe (CLEAR_FEATURE seen or not), and require the first new write to arrive whole on each host |
| H20 | QT Py CH32V203 behind the UF2 loader (`uf2_selftest`) and Circuit Playground Bluefruit, from Linux and Windows, starting the image again after each entry. In order: open the port at 115200 and close it. Open at 115200 and close, then open at 1200 and close; on the QT Py run this sequence idle, where each close retires in place, and again while the image prints without pause and the host has stopped reading before each close, where each close re-enumerates and the image reads the record under the third configuration of the sequence, after the one closed at 115200 and the one closed at 1200. Open at 1200 and close, idle and while the image is printing a report line. On the Bluefruit, also open at 1200, then close and at once reopen at 115200 while a report line is printing | The 115200 close alone does not enter. Each sequence with a 1200-baud close enters the loader or bootloader once: after a 115200 close, after a reopen, and on the QT Py both after an in-place close and after the close re-enumerated the device. An entry shows that the open raised DTR, since only a fall from Open counts |

## Prior art

- Upstream issue #1144 for halt; upstream PR #1138 (`zeg-no-ai/usb-suspend`) for the suspend interface.
- `docs/design/ieee802154.md` (`R:Radio.resolve`) and DRIVER_DESIGN.md §3 for one resolver that every
  path reports through; the suspend reconcile step reuses that shape.
- TinyUSB's `dcd_rp2040.c` takes every DEV_SUSPEND as a suspend and DEV_RESUME_FROM_HOST as a resume,
  without reading the SUSPENDED level.
- TinyUSB's `dcd_rp2040.c` `dcd_edpt_stall` replaces the whole buffer-control register with STALL, cancelling the armed
  transfer. TinyUSB's device core then marks the endpoint idle. This design keeps the buffer instead,
  because this tree's classes do not re-arm after a halt.
- nrfx's `nrfx_usbd_ep_stall`, `nrfx_usbd_ep_stall_clear`, and `nrfx_usbd_ep_dtoggle_clear`
  (v3.9.0, `drivers/src/nrfx_usbd.c`) for the Nordic register sequences, and `nrfx_usbd_wakeup_req`
  and `ev_usbevent_handler` (v4.7.1) for remote wakeup and the SUSPEND-before-RESUME order.
- Nordic's `port/nordic/nrf5x/src/hal/usbd.zig:USBD` follows the RP2xxx interface and cites nrf-rs/nrf-usbd.
  `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.poll` follows TinyUSB and pico-examples in servicing reset last.
- Nordic EP0 follows the pending-SETUP check in TinyUSB's nrf5x DCD
  (`ep0_superseded`, `dma_dispatch_isr`, and `dcd_edpt_stall`). Foreground owns both the
  event and the actions, so the port needs no ISR-to-foreground SETUP tag. The nRF52840 PS v1.8
  (§§6.35.9, 6.35.13.1, 6.35.13.3, 6.35.13.5–7, 6.35.13.10 and 6.35.13.19) describes
  separate event and task registers and provides no atomic check-and-trigger. TinyUSB leaves
  the remaining window open ("Not caught: a SETUP landing between this check and the EP0 task");
  this port confirms each action afterwards ([Nordic EP0 action racing a new
  SETUP](#nordic-ep0-action-racing-a-new-setup)). nrfx's `nrfx_usbd_setup_clear`,
  `nrfx_usbd_setup_stall` and `nrfx_usbd_setup_data_clear` write the task with no check.
  [TinyUSB nrf5x DCD](https://github.com/hathach/tinyusb/blob/master/src/portable/nordic/nrf5x/dcd_nrf5x.c)
  · [nRF52840 Product Specification v1.8](https://docs-be.nordicsemi.com/bundle/nRF52840_PS_v1.8/raw/resource/enus/nRF52840_PS_v1.8.pdf)
  · [nRF52840 Revision 3 Errata, anomaly 199](https://docs.nordicsemi.com/r/bundle/errata_nrf52840_rev3/page/err/nrf52840/rev3/latest/anomaly_840_199.html)

## Shared patterns

- [Interrupt handling and ISR routing](interrupts.md) covers vector hookup and Nordic's IRQ-to-foreground handoff.

## Evidence

Run `zig build test` in each package. `core/build.zig:build` reaches USB via `core/src/microzig.zig`.
`port/nordic/nrf5x/build.zig:build` imports USB tests via `port/nordic/nrf5x/src/hal.zig`, and
`port/wch/ch32v/build.zig:build` runs `usb-hal-tests`.

- **`core/`** exercises configuration with `core/src/core/usb.zig` tests "completions and interface requests without a configuration reach no driver", "reconfiguration and deconfiguration close the old endpoints before reuse", "SET_CONFIGURATION with the current value opens the endpoints again" and "GET_CONFIGURATION returns the selected configuration, or 0 without one".
- **`core/`** exercises EP0 replacement in `core/src/core/usb.zig` with "a new setup request drops the rest of an abandoned control read", "a new setup request drops a control write whose data had not all arrived" and "a bus reset drops a control write whose data had not all arrived".
- **`core/`** checks software SET_ADDRESS status timing, abandonment, and the rejection of malformed requests at a nonzero address in `core/src/core/usb.zig`.
- **`core/`** checks EP0 IN and STALL in `core/src/core/usb.zig` with "a control read that ends on a packet boundary short of wLength ends with a zero-length packet" and "software EP0 stalls unhandled requests and clears the decision at SETUP".
- **`core/`** checks halt and device features in `core/src/core/usb.zig` with "isochronous endpoints have no halt feature", "endpoint halt requests change only the addressed endpoint and always clear its toggle", "endpoint requests reject unopened addresses and validate EP0 and legacy port requests", "configuration selection and bus reset retire endpoint halts", "device feature requests use all of wValue and report the remote wakeup enable bit", "class halt rejects unopened endpoints, EP0 and calls during configuration init" and "a class halt calls only ep_set_stall and leaves CDC awaiting completion".
- **`core/`** checks direct reopen in `core/src/core/usb.zig` with "reopening a halted endpoint in the active configuration clears its halt" and checks port failures with "endpoint halt requests report a port failure as a request error".
- **`core/`** checks EP0 writes in `core/src/core/usb.zig` with "software EP0 delivers a control write before acknowledging it", "the data stage of a control write is collected over its packets", "control write without class_data drains multiple packets before status", "control write without class_data keeps immediate status on a legacy HAL" and "SET_LINE_CODING reaches the CDC driver on a device that hands over the data stage".
- **`core/`** checks the abort handshake path in `core/src/core/usb/endpoint_buffer.zig` with "abort timeout retains buffer ownership and pending completion" and "successful abort withdraws the buffer before dropping its completion".
- **`core/`** checks Echo's initial listen, first echo and rearm at full-speed and high-speed packet capacities in `core/src/core/usb.zig` with "the controller configures the echo example driver".
- **`core/`** checks HID output callback ordering, numbered control output delivery and legacy status, and short and overlength OUT packets in `core/src/core/usb.zig`.
- **`core/`** checks HID IN submission results in `core/src/core/usb.zig`.
- **`core/`** checks boot keyboard protocol and report readback, idle deadlines, and malformed requests in `core/src/core/usb.zig`.
- **`core/`** checks CDC readiness in `core/src/core/usb/drivers/CDC.zig` with "full CDC packets terminate with a ZLP before making the endpoint writable", "CDC queued data continues a transfer and terminates its final full packet" and "CDC short final packets end transfers without an extra ZLP".
- **`port/nordic/nrf5x/`** checks IRQ startup and wakeup in `port/nordic/nrf5x/src/usb_tests.zig` with "init masks and clears a bootloader's USBD interrupt before late OUT listen" and "late OUT listen pends the previously enabled USBD interrupt".
- **`port/nordic/nrf5x/`** checks foreground dispatch, suspend and reselection in `port/nordic/nrf5x/src/usb_tests.zig` with "ISR poll leaves control OUT DMA for foreground", "CDC reads notified OUT across suspend without a successful wake", "CDC IN survives wake timeout and completes after host resume", "reselecting the active USB configuration invalidates the previous CDC lifetime" and "failed wake prevents OUT and IN DMA without quarantine".
- **`port/nordic/nrf5x/`** checks OUT halt retirement in `port/nordic/nrf5x/src/hal/usbd.zig` and halt register writes and lifecycle in `port/nordic/nrf5x/src/usb_tests.zig` with "clearing a Nordic IN halt resets DATA0 before clearing EPSTALL", "Nordic halt wakes the peripheral before writing EPSTALL", "Nordic halt wake timeout leaves the Halt bit clear and does not write EPSTALL" and "Nordic reset, close and detach retire endpoint halts".
- **`port/nordic/nrf5x/`** checks early arrival, listen and retirement in `port/nordic/nrf5x/src/hal/usbd/out_flow.zig` with "a packet is reported only to a driver that listens", "a packet is reported once, and the next one waits for the next listen" and "an endpoint that is opened again starts with nothing".
- **`port/nordic/nrf5x/`** checks DMA release and timeout in `port/nordic/nrf5x/src/hal/usbd/dma.zig` with "completed EasyDMA releases the workaround and allows the next transfer" and "EasyDMA timeout retains workaround and quarantines subsequent transfers".
- **`port/nordic/nrf5x/`** checks EP0 in `port/nordic/nrf5x/src/hal/usbd/ep0.zig` with "a control read gets its status stage when the host has taken the last packet", "a control write whose data could not be copied is stalled" and "SET_ADDRESS gets neither a status stage nor a stall".
- **`port/nordic/nrf5x/`** checks EP0 OUT termination in `port/nordic/nrf5x/src/hal/usbd/ep0.zig` with "a control write's data stage runs until wLength or a short packet".
- **`port/nordic/nrf5x/`** checks the EP0 race handling in `port/nordic/nrf5x/src/hal/usbd.zig` with the tests in [EP0 action spec rules](#ep0-action-spec-rules), and with "EP0 IN load leaves PRIMASK after its masked bound and goes on watching unmasked", "EP0 confirm waits end by cycles, and by turns when the cycle counter stops", "reset, detach and enable clear a refusal" and "init enables the cycle counter and ignores a failure to"; and in `port/nordic/nrf5x/src/hal/usbd/ep0.zig` with "a refused request answers nothing" and "SET_ADDRESS is told by bmRequestType and bRequest alone".
- **`port/raspberrypi/rp2xxx/`** models OUT clear and rearm in `port/raspberrypi/rp2xxx/src/hal/usb.zig` and checks that rejected configuration requests preserve the active generation and halt, while reselection retires both. Run `zig build test` from the port directory to load the MMIO fixture and USB core.
- **`port/microchip/samd21/`** runs core's controller and the CDC class on a model of the SAMD21 controller in `port/microchip/samd21/src/hal/usb_tests.zig`, in both dispatch modes ([samd21-usb.md](samd21-usb.md#evidence)).
- **`port/wch/ch32v/`** checks the control-write guard of each WCH HAL with the tests in [WCH control-write guard tests](#wch-control-write-guard-tests), and the EP0 stale-arm handling of each WCH HAL with the tests in [EP0 stale-arm spec rules](#ep0-stale-arm-spec-rules) and "USBD fits two CDC functions and an interrupt IN in the packet memory".
- **`port/wch/ch32v/`** checks USBFS reset priority in `port/wch/ch32v/src/hals/usbfs.zig`.
- **`port/wch/ch32v/`** checks USBHS reset priority in `port/wch/ch32v/src/hals/usbhs.zig`.
- **`port/wch/ch32v/`** checks the USBFS EP0 status OUT toggle in `port/wch/ch32v/src/hals/usbfs.zig`.
- **`port/wch/ch32v/`** checks the EP0 receive toggle on retried status OUT in `port/wch/ch32v/src/hals/usbfs.zig` and `port/wch/ch32v/src/hals/usbhs.zig`.
- **`port/wch/ch32v/`** checks USBHS bulk packet size in `port/wch/ch32v/src/hals/usbhs.zig`.
- **`port/stmicro/stm32/`** checks endpoint lookup and validation, PMA layout and RX count, co-latched SETUP and TX completion, and CDC/HID reset dispatch in the host suites registered when the checkout includes core, drivers and both examples.
- **`port/nordic/nrf5x/`** models VBUS loss and reattachment in `port/nordic/nrf5x/src/hal/usbd.zig`, including latched removal, the disconnect interval across RTC wrap, and endpoint calls from the detach callback.
- **`core/`** checks suspend callbacks, implied resume and feature state in `core/src/core/usb.zig`
  with "remote wakeup feature requests require an advertised capability", "remote wakeup status
  survives configuration selection and clears on reset", "bus reset reports resume from suspend and
  from a wakeup in progress", "remote wakeup checks phase, support, configuration and host permission
  in order" and "a remote wakeup and repeated events preserve one resume per suspend".
- **`port/raspberrypi/rp2xxx/`** runs `Polled.init`, `Polled.poll` and the device interface
  with the register fake in `port/raspberrypi/rp2xxx/src/hal/rom/test_microzig.zig`. The cases in
  `port/raspberrypi/rp2xxx/src/hal/usb.zig` check the suspend cause masks, sampling and dispatch
  order, bus reset, optional callbacks, timestamp refresh, wakeup refusal, host activity, silent
  retry after an ignored drive and a retired handle's refusal to drive resume. H5 observed level 0 through reset SE0 on both chips.
- **`port/nordic/nrf5x/`** runs the wakeup and poll logic in `port/nordic/nrf5x/src/usb_tests.zig`
  with register and timer fakes. Timing and latch tests include "Nordic remote wakeup waits
  T_WTRSM and reports resume only on host activity", "Nordic waking preserves SOF and SUSPEND
  latched during the post-drive wait", "Nordic wakeup refuses when live SOFs relatch during the
  guard", "Nordic wakeup drops a stale SOF in normal mode and in low power", "Nordic wake timeout
  keeps the SOF interrupt disabled in low power", "Nordic counter preflight failure preserves USB
  state", "Nordic counter stall during the idle guard preserves SOF and repends USBD",
  "Nordic counter stall after the drive preserves waking" and "Nordic wakeup notification
  preserves causes on both sides of the tail read".
  Other refusal tests are "Nordic wakeup refuses from awake and waking",
  "Nordic wakeup preserves pending host events on both readiness paths" and
  "Nordic wakeup refuses absent VBUS at entry and after attempting to wake".
  In `port/nordic/nrf5x/src/hal/usbd/errata.zig`, "erratum 187 brackets the control writes when locked"
  and "erratum 187 writes only the control register when already unlocked" check both register sequences.
  The reset, SETUP, completion, VBUS and attach tests use the same `USBD.poll` entry point,
  including "Nordic pending resume precedes control and data completions", "Nordic a counting
  controller sees suspend and resume alternate", "Nordic reset latched during SETUP dispatch
  leaves an older SUSPEND to the reset branch", "Nordic VBUS loss while suspended publishes awake
  before retiring the runtime" and "Nordic superseded SETUP still reports the resume before the
  newer request".
- **`port/nordic/nrf5x/`** checks DMA quarantine in the same file with "Nordic quarantine only resumes
  on host evidence and clears the SOF interrupt", "Nordic DMA fault exits reconcile pending host
  evidence in every packet path" and "Nordic quarantine finds late SETUP and reset as well as a
  foreground write's RESUME".
- **Nordic hardware-only (H6).** Actual DWT enable and cycle timing, the physical guard immediately
  after suspend, DPDMVALUE and DPDMDRIVE producing K with the preset duration, EVENTS_SOF
  reads, clearing and re-latching with a continuing or stopped SOF stream, and host SOF arrival
  during the post-drive wait or after prolonged host K. Host tests inject cycle counts, latch
  changes and drive effects.
- **Nordic hardware-only (H7).** The own-drive cause with no SOF, the timing and retention of the
  ignored drive's SUSPEND (including a delayed post-drive return), and the ability to drive
  again after it. The long-host-K and stale-SUSPEND cases use modelled latches on the host.
- **Nordic hardware-only (H9).** The live POWER.USBREGSTATUS and attachment transitions, actual
  INTENSET/INTENCLR.SOF behavior on refusal, timeout, resume, quarantine and detach, and real
  USBEVENT/EVENTCAUSE and NVIC delivery across the notification tail with either IRQ entry
  state. H9 CDC IN and OUT traffic exercises the production `suspend_io.start_dma` writes
  to TASKS_STARTEPIN and TASKS_STARTEPOUT of the data endpoints. The host fake supplies its own writes,
  register values and IRQ state, including the VBUS races and the causes arriving on either
  side of the tail read. H9 adds the Nordic suspend/resume cycle and ForceNormal observations
  on the bus; its row says which have a result.
- H6 on both RP chips recorded the RP2xxx level during the host's K (0 throughout). H6 on the
  XIAO nRF52840 with a host that arms remote wakeup saw the drive start, estimated from the cycle
  counter, come after the DWT guard for a wakeup at the suspend event, EVENTS_SOF stay clear on the
  idle bus after the guard clears it, and the host take over the resume; the drive duration, SOFs
  inside the guard or the post-drive wait and prolonged host K have no hardware result (see
  [Open questions](#open-questions)). H7 checked the ignored drive on all three boards with the Windows host. H8 covered the halt handshake on a suspended bus on both RP
  chips. H9 on the XIAO nRF52840 ran the notification tail with no cause pending, in either
  IRQ entry state, on successful wakeups, and checked INTEN.SOF while waking, after resume and
  after an ignored wakeup.
- Dedicated tests are absent for stationary handles, descriptor and handler rules, synchronous callbacks,
  packet and read capacities, clock and IRQ setup, physical toggles, RP2xxx and WCH USBD data register
  paths, STM32F103 hardware startup, and ROM reset effects.

## Open questions

- **WCH in-flight hypotheses.** [WCH retirement](#wch-retirement-without-a-fence)
  rests on two. O1: a WCH data endpoint at NAK stays inert. The SIE never moves a data IN at
  NAK to armed, and never accepts a bulk OUT into an endpoint at NAK. The manual gives RES and
  STAT_TX/STAT_RX as firmware fields that the SIE sets to NAK only at a completion
  (CH32FV2x_V3x RM v2.5 §§21.2.2, 21.3.6, 22.2.2.9–10, 23.2.2.8–9). The acknowledged OUT at
  STAT_RX NAK (S3) was observed on EP0 under a SETUP hold, not on a bulk endpoint. O2: an
  OUT that completes before a SETUP is visible to the retirement in that SETUP's dispatch. On
  USBHS it is visible as R_TOG against `rx_armed_toggle`; the scrub also needs the hook's INT_ST
  read to name the transaction its held TRANSFER reports, and a toggle it cannot attribute
  stops the function (the tripwire). On USBD it is visible as CTR_RX in the EPR or
  the pending set. On USBFS it is visible because the poll serves the OUT's TRANSFER first,
  which needs the poll's INT_ST read for that TRANSFER to name the bulk OUT and not the SETUP
  accepted under it (§23.2.1.6). H21 and H22 test both, and until both pass on a controller
  it keeps the detach at every fall. A failed O1 keeps that controller there. A failed O2 on USBFS does the same until the SETUP route
  can see the OUT.
- **WCH PMA status-write hypotheses.** The settle rule rests on S1 and S2 of
  [WCH PMA endpoint status writes](#wch-pma-endpoint-status-writes): that the SIE
  reads STAT only after it decodes a token's endpoint, and that PMAOVR and ERR leave STAT
  unchanged. The status-write hardware test checks both. S3, a CH32 EP0 that acknowledges a
  matching OUT while STAT_RX is NAK, is observed on CH32V203, and
  [WCH PMA SETUP slot against a merged data stage](#wch-pma-setup-slot-against-a-merged-data-stage)
  answers it.
- **WCH PMA EP0 gate hypotheses.** That rule keeps a merged data stage out by typing EP0 BULK
  while an EP0 latch is held, from an interrupt on vector 36. G1 (a BULK-typed EP0 NAKs an OUT
  and writes neither slot nor DTOG_RX), G2 (the gate write changes only EP_TYPE), G4 (a packet
  decided before the gate completes as a merge with a DTOG_RX toggle) and G5 (an OUT with the
  other PID is ACKed unwritten on a CONTROL-typed EP0, NAKed on a BULK-typed one) are observed
  on CH32V203 under SETUP holds. Open: G1 under a data packet's hold; G4 beyond the delays swept;
  the gate latency, in a USB-only image and beside CAN1, against the host's gap (a PC xHCI host's data
  stage as early as about 20 µs after the latch, observed on CH32V203; the requirement stays the
  2.4 µs bound); and the longest OUT completion after its token, which
  `pma_ep0_watch_us` must exceed. H17 measures each. If G1 fails on a part, nearly every control
  write with a data stage is refused whatever the poll rate, and the rule returns to review. S5,
  two matching OUTs merged before the latch snapshot, is a residual of the backstop only, and H17
  tests it with the gate service held off.
- **WCH PMA residual merge window.** With the whole USBD path in R0WAIT
  ([Merged-stage code placement](#merged-stage-code-placement)), a data stage whose OUT token the
  SIE decides before the gate write still merges into the SETUP slot (G4), rarely, observed on
  CH32V203; the backstop refuses that request and the host's transfer fails. Placement does not
  close the window, and no rule here does. H19 grades its rungs by gate writes past the bound,
  so a merge in this window does not fail a rung. Open: its rate against the host's gap, and
  whether anything shorter than the interrupt entry and the service's first EPR0 write can close
  it.
- **WCH PMA code placement.** Open for the placement rule: whether read-only data on the path
  needs R0WAIT too (P2, tested at one HCLK only; it cannot be placed by name, so the remedy would
  be all of `.rodata` early); whether core's USB code and the time base need placing, which the
  ladder did not separate from the residual window (P1; they stay placed, at no byte cost);
  whether a Debug USBD image fits the window behind a loader on a part whose flash holds one (a
  Debug `usb_cdc` does not fit the QT Py CH32V203's flash); the R0WAIT size of each CH32V208 and
  CH32V30x part, which the port bounds conservatively; whether a fetch from RAM is faster than one
  from R0WAIT, which the manual does not state and nothing has measured; and the delay from a
  SETUP's ACK to its CTR_RX latch, which the margin takes as zero. The application's handlers on
  other vectors stay off the path: their run time is gate latency, as a critical section's is.
- **WCH PMA SETUP after a hold's IN.** Chosen: no IN is armed under any hold, a control read's
  reply included ([release before an IN](#merged-stage-decision)), so neither a status OUT nor a
  SETUP merges into a hold after an IN, and no rule reads a TX field to guess that one did
  ([a SETUP after the hold's IN](#a-setup-after-the-holds-in)). That answers both observed
  failures: a GET_LINE_CODING refused after SET_LINE_CODING's status, and re-enumerations at
  control reads whose reply had completed with no SETUP after it. Not taken: STALL, which answers
  a request the driver has not read, and serving the SETUP from the slot, which would need an
  intake of a SETUP whose CTR_RX the clear has already erased and rests on the slot being whole.
- **WCH PMA, a PID mismatch at STAT_RX VALID.** The manual saves an OUT at VALID only if its PID
  matches DTOG_RX (§21.2.2 (3)) and does not say what the SIE answers otherwise. No rule depends
  on it today: the port arms at the PID it expects, and a retransmission under a gated hold is
  answered at NAK (G5).
- **WCH USBFS SETUP during a held EP0 TRANSFER.** A SETUP that lands during a held bulk
  TRANSFER is reported by its own TRANSFER after the W1C. One that lands during a held SETUP
  TRANSFER, before that SETUP's copy, is read by the copy and gets no TRANSFER of its own.
  Open: a SETUP during a held EP0 OUT data TRANSFER, during a held EP0 IN TRANSFER, and during
  a held SETUP TRANSFER after its copy. The USBFS failed-guard cell, the status IN completion
  rule and the reply-copy flag's clear condition depend on the answer. Where no TRANSFER
  follows, a dropped copy loses that SETUP. A third sample taken after a settle interval would
  serve it instead. A control read's status OUT TRANSFER is an EP0 OUT TRANSFER held until the
  poll, so the same answer decides whether a SETUP that the host sends right after that status
  stage, before the poll, is served on USBFS or dropped after its handshake (the USBFS row of
  [EP0 OUT latches that no stage follows](#ep0-out-latches-that-no-stage-follows)).
- **Software SET_ADDRESS recovery timing.** USB 2.0 §9.2.6.3 requires the new
  address to be usable after the 2 ms recovery interval following successful
  status. In `core/src/core/usb.zig:DeviceController.on_buffer` the address write
  waits for an EP0 IN completion callback from RP2xxx `hal/usb.zig` or WCH
  `hals/usbd.zig`, `usbfs.zig` and `usbhs.zig`. RP's existing less-than-10-ms
  poll assumption permits a status just after poll to wait past that interval.
  The WCH HALs specify no handshake-to-address-write service bound. These are
  code observations, with no worst-poll-phase hardware measurement. To characterize the gap, schedule
a status just after poll and address a SETUP to the new address at the end of
the recovery interval. Nordic's
  peripheral owns SET_ADDRESS (nRF52840 PS v1.11 §6.35.9).
- **Control-read status OUT format.** USB 2.0 §8.5.3 requires a zero-length
  DATA1 status OUT. RP2xxx `hal/usb.zig:ep_writev` arms status reception using
  packet capacity. WCH `hals/usbd.zig` programs EP0 RX capacity and does not
  select STATUS_OUT for this stage. CH32FV2x_V3x RM v2.5 §§21.2.2 and 21.3.6
  describe the STATUS_OUT hardware length check. WCH `hals/usbfs.zig:handle_out`
  and `usbhs.zig:handle_out` infer status from direction and the answered flag
  without requiring zero length. Nordic uses the hardware status task
  (nRF52840 PS v1.11 §6.35.9); malformed-status behavior there is unmeasured.
  The RP and WCH evidence comes from code inspection. Malformed-status handling
  and its interaction with valid retransmission remain unverified on the bus.

- Common CDC release prerequisites are listed in [EP0 stale-arm prerequisite](#ep0-stale-arm-prerequisite)
  and [Retirement qualification probes](#retirement-qualification-probes). The
  implementation of the selected mechanisms rests on host tests; H11–H13 have not run on it,
  and H14 records host-specific sequencing. nRF52833 shares the nRF52840 path without its
  own probe.
- Nordic OUT retirement turns EPOUTEN off for its 100 µs guard, and a host OUT arriving then can fail
  as stalled (observed); whether the host's pipe then stays halted is untested ([Disabled endpoints can answer as stalled](#disabled-endpoints-can-answer-as-stalled)).
  An EPOUTEN-kept OUT retirement is unmeasured: it needs a probe mode that keeps EPOUTEN on, a
  kept-listen attribution design in place of the fence, and a bus capture that also settles
  whether the racing packets that latch only after re-enable were NAKed through the fence and
  retried. Whether the Linux, Windows and macOS CDC drivers clear a halt on a bulk pipe they did
  not halt is not checked, nor whether a host that resets only its own endpoint state (an xHCI
  Reset Endpoint, a hypothesis) leaves the toggles disagreeing so that the device discards the
  first OUT of a later write as a retransmission; H14's DTR-fall write race checks the result on
  each host. The handshake a disabled Nordic data endpoint sends, NAK or STALL and on what
  state, is not captured on the wire: the PS says it does not respond, and the host can report a
  stall.
- RP2xxx kept-listen attribution leaves one window: the new session's first OUT could be
  scrubbed if the host sees the rise status and sends that OUT before the dispatch that
  published the status returns, which needs the poll stalled after publication (an
  interrupt preempting it, for example). No test covers it. STM32F103 keeps its separate stack and its PMA EP0 work is outside this design.

- `core/src/core/usb/descriptor.zig:BOS` has an empty capability type and `core/src/core/usb.zig:DeviceController.get_descriptor` has no BOS dispatch.
- `core/src/core/usb/configuration.zig:Configuration.deinit` has no class cleanup hook.
- `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.BufferWithdrawal.begin_abort` skips the abort handshake on RP2040 B0/B1 even with AVAILABLE set, so `core/src/core/usb/endpoint_buffer.zig:withdraw` rewrites buffer control and clears completion without hardware confirmation of ownership.
- `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.ep_writev`, `port/wch/ch32v/src/hals/usbfs.zig:Polled.ep_writev` and `port/wch/ch32v/src/hals/usbhs.zig:Polled.ep_writev` cap writes by buffer capacity, which can exceed the advertised packet size. ([#65](https://github.com/valthon/microzig/issues/65))
- `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.poll` orders co-latched events using a reset interval cited to TinyUSB without a datasheet section.
- Nordic EP0 race: the interval in which a new SETUP takes over a task was measured for EP0STATUS only, on one nRF52840; nRF52833 is not measured. A STALL written after a stale task won on the one bench host, whose first data transaction ended no sooner than about 44 us after the SETUP; a faster host can take the stale answer (a stale EP0STATUS gives a request with a data stage no data, and completes a no-data request the port then refuses). The port writes no task for a SET_ADDRESS that latches during a confirm and dispatches it; what a stale task (EP0STATUS, EP0RCVOUT, EP0STALL or an EP0 IN load) does to a SET_ADDRESS that took it over, beside the peripheral's own answer, is not measured. The confirm reads BMREQUESTTYPE and BREQUEST (`latched_set_address`) one register at a time: a SETUP that replaces the latched one between two reads can give a torn request, such as (0x00, 5) from two different SETUPs, which skips a STALL; this is not handled. Likewise, the check of the latched request and the STALL write are adjacent register accesses with PRIMASK set, but not one access: a SET_ADDRESS that replaces the request between them is stalled. No interrupt can widen that gap; it is not handled, and what such a STALL does to the peripheral's own answer to SET_ADDRESS is not measured. The copy time of a 64-byte EP0 IN EasyDMA is not measured. ([#132](https://github.com/valthon/microzig/issues/132))
- `port/stmicro/stm32/src/hals/STM32F103/usb_internals/usb_ll.zig:inner_init` waits for RESET without a deadline.
- No available host produces a SOF-only resume, a resume K held for 100 ms, or SOFs timed inside the
  device's idle guard or post-drive wait (the Linux host's hub times resume signalling). The resume
  drive length and the physical idle before it are not scope-measured, by the maintainer's decision.
  These rest on host tests, with the partial device-side evidence in the Suspend timing budget.
- H9 on Nordic: whether a class write's ForceNormal during suspend latches a
  SUSPEND is unknown: the class writes issued during suspend were refused with the IN endpoint busy.
  The notification tail pending the IRQ for a cause found at its read, and the tail on a refusal
  from the port, have no hardware result. The ForceNormal timeout case rests on host tests only.
- The nrf5x `signal_resume` VBUS checks read live VBUSDETECT only, so a VBUS dip and return between
  polls can let it drive K on an attachment the next poll retires (entry points).

### EP0 stale-arm prerequisite

No EP0 packet armed for an older transfer may be ACKed or taken as part of a newer
transfer. This includes IN and OUT, data and status, and a SETUP superseded before
dispatch. An undispatched or rejected software-owned SETUP cannot complete its status
or accept its data stage. Core must dispatch and accept the specific request before
success, including validating its data stage when present. Nordic's hardware-owned
SET_ADDRESS still needs its own uncontaminated answer (nRF52840 PS v1.11 §6.35.9).
Qualify this Control lifetime invariant in a separate design and PR before enabling CDC
sessions. Cover an old reply satisfying a skipped fall or rise, an old receive arm
ACKing a replacement write's first DATA1, and an inherited terminating ZLP.
[USB 2.0 §8.5.3](https://www.usb.org/document-library/usb-20-specification).

- RP2xxx `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.ep_writev`: late AVAILABLE
  for IN data, status or terminating ZLP, and status OUT through `ep_listen`.
  SETUP_REC and publication are separate (RP2040 datasheet §§4.1.2.7.4, 4.1.4,
  RP2350 §§12.7.3.7.4, 12.7.5).
- WCH PMA `port/wch/ch32v/src/hals/usbd.zig`: late TX or RX VALID from `ep_writev`,
  `handle_in` and `ep_listen` after SETUP's automatic NAK (CH32FV2x_V3x RM v2.2
  §§21.2.2, 21.3.6). Add a host register fixture for EPR, ISTR and PMA and register it in
  `port/wch/ch32v/src/usb_tests.zig`, the root of the existing `usb-hal-tests` build target.
  Inject SETUP or direction-specific CTR between register reads and writes, model autonomous
  STAT and DTOG updates, and assert that the opposite CTR and newer SETUP survive.
- WCH USBFS `port/wch/ch32v/src/hals/usbfs.zig`: qualify held TRANSFER and INT_BUSY
  around TX ACK and RX ACK in `ep_writev`, `ep_listen`, `handle_in` and `handle_out`,
  including the sole TRANSFER/TOKEN_SETUP dispatch and release of the interlock in `poll` (RM §§23.2.1.1, 23.2.1.5–6, 23.2.2.8–9).
- WCH USBHS `port/wch/ch32v/src/hals/usbhs.zig`: TX ACK in `ep_writev`, RX publication
  in `publish_ep0_out_ack` and RX pause/release in `poll`. Cover standalone SETUP_ACT, SETUP_ACT with a co-latched bulk TRANSFER,
  and the TRANSFER/TOKEN_SETUP-only dispatch through `handle_transfer`, including its
  TRANSFER clear and EP0 OUT restore, and shared EP0 DMA (RM §§22.2.1.1, 22.2.1.8–10, 22.2.2.9–10).
- Nordic `port/nordic/nrf5x/src/hal/usbd.zig:ep0_trigger`, `ep0_stage` and
  `ep0_confirm`: stale EP0RCVOUT, early EP0STATUS, the status shortcut and EP0 IN EasyDMA.
  Qualify the takeover window before EP0SETUP becomes visible on both parts. Measure
  the delay from accepted SETUP to task ownership and event visibility, the IN DMA load
  through END at maximum packet size, and the margin to the first legal host token.
  Use nRF52840 PS v1.11 §§6.35.8–9, 6.35.13.19–21 and the Nordic EP0 action bench above,
  and [nRF52833 PS 4452_021 v1.7 §§6.33.8–9, 6.33.13.19–21](https://comp.anu.edu.au/courses/comp2300/assets/manuals/nRF52833_PS_v1.7.pdf)
  with the revision-specific `err_833` documents and anomaly numbers in Nordic source and
  timing scope above.
