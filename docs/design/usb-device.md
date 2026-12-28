# USB device stack

Covers: core/build.zig, core/src/microzig.zig, core/src/core/usb.zig, core/src/core/usb/, port/nordic/nrf5x/build.zig, port/nordic/nrf5x/src/hal.zig, port/nordic/nrf5x/src/hal/usbd.zig, port/nordic/nrf5x/src/hal/usbd/, port/nordic/nrf5x/src/usb_tests.zig, port/raspberrypi/rp2xxx/src/hal/usb.zig, port/raspberrypi/rp2xxx/src/hal/clocks/, port/wch/ch32v/build.zig, port/wch/ch32v/src/hals/clocks.zig, port/wch/ch32v/src/hals/time.zig, port/wch/ch32v/src/hals/usbd.zig, port/wch/ch32v/src/hals/usbfs.zig, port/wch/ch32v/src/hals/usbhs.zig, port/wch/ch32v/src/usb_tests.zig, port/stmicro/stm32/src/hals/STM32F103/usb.zig, port/stmicro/stm32/src/hals/STM32F103/time.zig, port/stmicro/stm32/src/hals/STM32F103/usb_internals/, examples/stmicro/stm32/src/stm32f1xx/usb_cdc.zig, examples/stmicro/stm32/src/stm32f1xx/usb_hid.zig, port/espressif/esp/src/hal/usb_serial_jtag.zig, examples/nordic/nrf5x/src/cdc_console.zig, examples/nordic/nrf5x/src/usb_hid.zig, examples/raspberrypi/rp2xxx/src/pio_selftest/selftest.zig, examples/raspberrypi/rp2xxx/src/usb_cdc.zig, examples/wch/ch32v/src/usb_cdc.zig, port/nordic/nrf5x/src/hal/radio/ble.zig, port/nordic/nrf5x/src/hal/radio/ble/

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
  The Nordic HID example and `examples/nordic/nrf5x/src/cdc_console.zig:poll` clear the controller
  when `is_connected()` is false. Detect replacement across polls with `get_configuration_generation()`.
- **Packet lifetime.** An open, healthy, idle IN endpoint must copy and accept the whole submission
  before returning when it fits within the endpoint's maximum packet size; it never takes only a
  prefix. Class drivers rely on this (`core/src/core/usb.zig:DeviceInterface`). Publish busy before submission. Use nonempty vectors with payload in the first write
  slice or `&.{""}` for a zero-length packet (ZLP). A zero return can mean acceptance or refusal.
- **Control lifetime.** A fresh SETUP replaces pending control data and address changes.
  Retire stale EP0 packets and completions before dispatch. Suspend has no portable class callback.
  Core sends a `runtime_serial` descriptor in place, so its bytes must not change.

To add a class, supply a `driver_info` factory returning `core/src/core/usb.zig:DriverInfo`.
Use the descriptor allocator within port limits, start with an interface or association,
and match `Runtime.handlers` names to endpoint descriptor fields. `Configuration` requires
`Runtime.init`. With non-void `Alloc`, it passes a pointer to the storage to
`Runtime.init_with_alloc` if declared, or to `Runtime.init` otherwise. With void `Alloc`,
it calls `Runtime.init` without the pointer. In either initializer, rely only on your
own OUT endpoints being open. An optional IN-open callback can run before other IN endpoints
open or a later class's runtime exists.

Return null from `class_request` to refuse SETUP, an empty slice to accept, or a nonempty IN reply.
Core answers standard GET_STATUS and GET_INTERFACE to an interface itself. Other standard
interface requests, such as HID's GET_DESCRIPTOR and SET_INTERFACE, reach `class_request`. Core
does not track alternate settings: a class that declares an alternate setting other than 0 for
its interface answers SET_INTERFACE and GET_INTERFACE for it.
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
| EP0 OUT data | Core listens, reads each packet, and collects or discards the data. | With `control_out_data` set, withhold each data OUT ACK until `ep_listen(.ep0, len)`. |
| EP0 status IN | Core requests status after acceptance and applies a pending address, including zero, on EP0 IN completion. | For software SET_ADDRESS, send status at the old address and apply the new one when core calls `set_address`. |
| EP0 STALL | Core leaves a refused request unanswered. | After SETUP or data OUT, STALL if core neither listened nor replied, subject to hardware-owned SET_ADDRESS. |
| Data IN idle → armed → idle | The class marks busy before submitting and handles completion. | Release the buffer before notifying core. |
| Data OUT idle → listening → reported | The class keeps at most one listen outstanding per endpoint. | Keep the reported packet available until the read. |
| Boot keyboard IN idle or armed | With IN idle, a changed report can be armed immediately. An unchanged report waits for the configured idle interval. With IN armed, the class waits for completion. | Report IN completion after the host takes the packet. |

All portable ports supply `ep_close_all` and set `control_out_data`. Core refuses overruns and requests
status after data acceptance or discard. With the flag clear, the port handles data after SETUP.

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
| `poll` | Initialize the port and follow its timing budget. | Dispatch in foreground, serialized with class access. |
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
| WCH startup | Configure and enable the chosen USB peripheral clock before `Polled.init` using `enable_usbd_clock`, `enable_usbfs_clock` or `enable_usbhs_clock` in `port/wch/ch32v/src/hals/clocks.zig`. For USBD, start SysTick with `port/wch/ch32v/src/hals/time.zig:init` before `Polled.init` because its delays wait on that counter. |
| STM32F103 startup | Configure and enable the USB clock and start HAL time before `usb_init` or `usb_runtime_init`, as both examples do with `time.init_timer(.TIM2)`. A positive startup delay cannot expire while `port/stmicro/stm32/src/hals/STM32F103/time.zig:get_time_since_boot` returns zero for an uninitialized source. Provide the external D+ pull-up required by both STM32F103 examples. |
| Nordic DMA and wake | `port/nordic/nrf5x/src/hal/usbd.zig:USBD` bounds wake and EasyDMA waits in iterations. An EasyDMA timeout quarantines the instance until system reset. |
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
| USB 2.0 §9.4, §9.4.4 and §9.4.5 in `core/src/core/usb.zig:DeviceController.process_interface_setup` | For an interface of the active configuration, GET_STATUS returns two zero bytes and GET_INTERFACE returns alternate setting 0. In the Address state, for an interface the configuration lacks, or with a nonzero wValue or the wrong wLength, both are a request error. GET_INTERFACE to an interface that declares an alternate setting other than 0 goes to its class. |
| USB 2.0 §5.8.3 in `port/wch/ch32v/src/hals/usbhs.zig:Polled.device_capabilities` | Report 64 bytes for bulk endpoints in full-speed mode and 512 bytes when high speed is selected. |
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
| `port/wch/ch32v/src/hals/usbd.zig:Polled.handle_out` | Foreground via `poll(false, controller)`. | Stage EP0 OUT from PMA and set RX to NAK before handing the data to core. |
| `port/wch/ch32v/src/hals/usbfs.zig:Polled.ep_writev` | Keep the CPU IRQ disabled and call `poll(false, controller)`. | Arm status OUT at DATA1 when writing control IN and preserve it across each IN completion. |
| `port/wch/ch32v/src/hals/usbhs.zig:Polled.poll` | Keep the CPU IRQ disabled and call `poll(false, controller)`. | Copy the SETUP packet out of DMA before calling core. Acknowledge SETUP_ACT before the callback and keep any co-latched TRANSFER busy through reply publication. |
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

CDC starts each configuration with DTR low. The `dtr` field holds the current level.
`dtr_drops()` returns the controller-owned wrapping count of high-to-low requests, which
survives configuration changes, bus reset and VBUS detach for the lifetime of the controller.
The Nordic port's `get_configuration_generation()` tracks configuration replacement separately.
Suspend and resume preserve the level and
count. `tx_idle()` reports that no data packet, terminating ZLP or class-buffered bytes
are outstanding.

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
| Nordic DMA quarantine (`dma.faulted`) | port (existing) | `poll`, `reconcile`, `signal_resume` | foreground only. Lasts until system reset. |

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
| Nordic detach, in quarantine | `bus_state = awake` and `power = .detached` without `on_resume`; no USBD register write but INTENCLR.SOF; the retirement and `on_bus_reset` as when healthy. The application sees `is_connected()` false. Re-attach needs a system reset, as quarantine already does | same | same | — |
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

**Nordic quarantine.** A DMA fault stops the peripheral for good: until system reset, no USB task,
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
| class I/O (`ep_writev`, `ep_readv`, `ep_listen`) | as today | as today (port-specific, existing: rp2xxx arms the buffer, Nordic wakes the peripheral first). A Nordic DMA timeout here leaves its evidence for the next poll. | as today |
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
   new SETUP, which does not inherit the task (first row). **Two exceptions,** read from the
   latched SETUP's registers (valid once EP0SETUP is set, §6.35.8), in which the confirm writes
   no STALL and does not set `refused`, and poll dispatches the request as today. First, after
   any task, SET_ADDRESS: "The USBD peripheral handles the SetAddress transfer by itself. As a
   consequence, the software shall not process this command other than updating its state
   machine [...], nor initiate a status stage" (§6.35.9, Note), so the port writes no task for
   it, whatever its wLength (`ep0.Control.setup` gives it no data stage), and core updates its
   state. Only BMREQUESTTYPE and BREQUEST are read for this check, so any other STALL is still
   written at once; bRequest 5 with any other bmRequestType is not SET_ADDRESS. Second, when
   the confirmed task is EP0STATUS and the latched request has wLength 0. Whether or not that
   request took the status task, completing its status stage is the answer core gives a no-data
   request it accepts (K1 shows the taken-over status completes it); and a later EP0STATUS from
   core does not carry over (K2a, SA). The cost is a no-data request that core would have
   stalled but the host already saw succeed; today's code has the same cost. For EP0STATUS,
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
EP0STATUS before the STALL, the request is a no-data one and is served by the exceptions in step
3: SET_ADDRESS after any task, any other no-data request after a status task (see Open questions);
for a request with a data stage the stale status permits no data, so there is nothing for such a
host to take but the STALL. For STARTEPIN[0] and EP0RCVOUT, a host faster than the STALL can take
the stale data or have its first OUT packet accepted; that request then fails at the host without
being applied on the device, and the host sees the failure. That host timing is an open question.

What this gives the issue's "Expected", as the maintainer accepted it (a refused request fails
with STALL and the device answers the next one correctly): a request that takes over an old data,
OUT-stage or STALL task fails with STALL instead of taking the old answer; one that takes over an
old status task is served when it has no data stage; and SET_ADDRESS, which the peripheral
answers by itself, is served after any task. The port cannot tell a takeover from a SETUP
that merely arrived during the confirm, so some refused requests were never taken over (in CF,
roughly half of the SETUPs seen in the poll came later than the takeover interval); each of those
fails once and the next is answered.

**Rejected alternatives.**

- *Re-read once right after the write* (the first draft): a SETUP that took over the task can
  become visible after that read.
- *Dispatch the refused request and suppress only the port's answer*: side effects the host
  believes did not happen, above.
- *Dispatch every request a stale task could not have answered wrongly*: adopted only for a
  status task and a no-data request (step 3). For the other tasks the stale task can have given a
  wrong data stage or an early stall, and the port cannot tell whether the host has seen it.
  SET_ADDRESS is dispatched after any task for another reason: software may not answer it.
- *A PPI gate* (a channel group that EVENTS_EP0SETUP disables, gating an EGU-to-task channel): it
  would close on the same event and miss the same interval (an inference, not measured), and it
  takes PPI channels that MPSL images also need.
- *Do nothing more* (TinyUSB, nrfx): a stale answer reaches the host.

### EP0 action phases

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `idle` | NAKing, or finishing the current stage | SETUP dispatch, the end of a confirm | an action is chosen | foreground |
| `guarded` | as `idle` | the critical section is entered | a set event (action dropped, section left) or the write | foreground, PRIMASK set |
| `confirming` | acting on the task for whichever request owns it; for STARTEPIN[0], copying then arming IN | the write | EP0SETUP seen (STALL, `refused`; or nothing for SET_ADDRESS, and for EP0STATUS with a no-data request), USBRESET seen, the poll ending, or (STARTEPIN[0]) `ep0_dma_masked_cycles` passing without ENDEPIN[0]. For STARTEPIN[0], a SETUP or a USBRESET sighting before ENDEPIN[0] ends only the SETUP watch: the END wait goes on, masked to the bound, then in `dma_unmasked` | foreground, PRIMASK set |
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
| EP0SETUP visible | poll dispatches | action dropped | STALL, `refused` (SET_ADDRESS, or EP0STATUS with a no-data request: nothing, poll dispatches); STARTEPIN[0]: the END wait goes on | STALL, `refused` (SET_ADDRESS: nothing, poll dispatches); the END wait goes on | poll consumes it, STALLs, no dispatch; a SET_ADDRESS that replaced the refused request: dispatched, nothing written | by poll, as today |
| SETUP takes over the task before it is visible | n/a | n/a: no write yet | becomes visible during the poll (CF): as above | the data goes to it unless the STALL comes first: as above | n/a: the guard drops actions while EP0SETUP is latched | n/a |
| USBRESET | poll's reset path | action dropped | poll stops (STARTEPIN[0]: the END wait goes on); reset path next | the post-DMA check drops the result; reset path next | reset path clears `refused` | by poll, as today |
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
| nRF52840 PS v1.11 §6.35.9 (status stage) | A no-data request that may have taken a stale status task is served, not refused. | "poll withholds the EP0 IN callback if SETUP arrives after the status task" (existing; its later request is a no-data one and is still dispatched), and "EP0 status confirm stalls a request with a data stage that appears during it" |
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
- **`core/`** checks standard interface requests in `core/src/core/usb.zig` with "interface GET_STATUS and GET_INTERFACE answer for each interface of the configuration", "other standard interface requests still reach the class driver" and "the driver of an interface with alternate settings answers GET_INTERFACE".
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
- **`port/nordic/nrf5x/`** checks EP0 in `port/nordic/nrf5x/src/hal/usbd/ep0.zig` with "a control read gets its status stage when the host has taken the last packet", "a control write whose data the controller refuses is stalled" and "SET_ADDRESS gets neither a status stage nor a stall".
- **`port/nordic/nrf5x/`** checks EP0 OUT listen and termination in `port/nordic/nrf5x/src/hal/usbd/ep0.zig` with "a control write the controller listens for runs packet by packet" and "a control write's data stage runs until wLength or a short packet".
- **`port/nordic/nrf5x/`** checks the EP0 race handling in `port/nordic/nrf5x/src/hal/usbd.zig` with the tests in [EP0 action spec rules](#ep0-action-spec-rules), and with "EP0 IN load leaves PRIMASK after its masked bound and goes on watching unmasked", "EP0 confirm waits end by cycles, and by turns when the cycle counter stops", "reset, detach and enable clear a refusal" and "init enables the cycle counter and ignores a failure to"; and in `port/nordic/nrf5x/src/hal/usbd/ep0.zig` with "a refused request answers nothing", "only a request without data is served after a status task" and "SET_ADDRESS is told by bmRequestType and bRequest alone".
- **`port/raspberrypi/rp2xxx/`** models OUT clear and rearm in `port/raspberrypi/rp2xxx/src/hal/usb.zig` and checks that rejected configuration requests preserve the active generation and halt, while reselection retires both. Run `zig build test` from the port directory to load the MMIO fixture and USB core.
- **`port/wch/ch32v/`** checks wrong-toggle OUT in `port/wch/ch32v/src/usb_tests.zig` with "USBFS EP0 discards retransmitted OUT without advancing state" and "USBHS EP0 discards retransmitted OUT without advancing state".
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

- `core/src/core/usb/descriptor.zig:BOS` has an empty capability type and `core/src/core/usb.zig:DeviceController.get_descriptor` has no BOS dispatch.
- `core/src/core/usb/configuration.zig:Configuration.deinit` has no class cleanup hook.
- `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.BufferWithdrawal.begin_abort` skips the abort handshake on RP2040 B0/B1 even with AVAILABLE set, so `core/src/core/usb/endpoint_buffer.zig:withdraw` rewrites buffer control and clears completion without hardware confirmation of ownership.
- `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.ep_writev`, `port/wch/ch32v/src/hals/usbfs.zig:Polled.ep_writev` and `port/wch/ch32v/src/hals/usbhs.zig:Polled.ep_writev` cap writes by buffer capacity, which can exceed the advertised packet size. ([#65](https://github.com/valthon/microzig/issues/65))
- `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.poll` orders co-latched events using a reset interval cited to TinyUSB without a datasheet section. Its reset branch leaves EP0 buffer retirement to the next SETUP.
- Nordic EP0 race: the interval in which a new SETUP takes over a task was measured for EP0STATUS only, on one nRF52840; nRF52833 is not measured. A STALL written after a stale task won on the one bench host, whose first data transaction ended no sooner than about 44 us after the SETUP; a faster host can take the stale answer (a stale EP0STATUS gives a request with a data stage no data, and a no-data request is served). The port writes no task for a SET_ADDRESS that latches during a confirm and dispatches it; what a stale task (EP0STATUS, EP0RCVOUT, EP0STALL or an EP0 IN load) does to a SET_ADDRESS that took it over, beside the peripheral's own answer, is not measured. The confirm reads BMREQUESTTYPE and BREQUEST (`latched_set_address`), and for the status exception the whole SETUP (`read_setup`), one register at a time: a SETUP that replaces the latched one between two reads can give a torn request, such as (0x00, 5) from two different SETUPs, which skips a STALL; this is not handled. Likewise, the check of the latched request and the STALL write are adjacent register accesses with PRIMASK set, but not one access: a SET_ADDRESS that replaces the request between them is stalled. No interrupt can widen that gap; it is not handled, and what such a STALL does to the peripheral's own answer to SET_ADDRESS is not measured. The copy time of a 64-byte EP0 IN EasyDMA is not measured. ([#132](https://github.com/valthon/microzig/issues/132))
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
