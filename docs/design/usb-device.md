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

To add a class, supply a `driver_info` factory returning `core/src/core/usb.zig:DriverInfo`.
Use the descriptor allocator within port limits, start with an interface or association,
and match `Runtime.handlers` names to endpoint descriptor fields. `Configuration` requires
`Runtime.init`. With non-void `Alloc`, it passes a pointer to the storage to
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
| Nordic EP0 tasks and callbacks | Poll owns the control transfer. Read reset, SETUP, then reset again before issuing a task or publishing the result. Check the OUT result again after EasyDMA returns and restores the IRQ, before marking the packet available to core. A superseded action leaves the event for poll. A task already issued retains DMA ownership through END. |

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
| `core/src/core/usb/drivers/CDC.zig:Runtime` | Init listens and starts IN ready. A terminating ZLP holds IN busy until completion. | SET_LINE_CODING requires seven bytes at SETUP and validates the delivered length in `class_data`. |
| `core/src/core/usb/drivers/HID.zig:Runtime` | Init listens and starts IN ready. The driver reads at device packet capacity, rearms OUT after each read and publishes only complete reports of the advertised wire length. | Serves HID and report descriptors and accepts SET_REPORT(Output). Control output reaches `receive_report` on HALs with `control_out_data`. |
| `core/src/core/usb/drivers/HID.zig:Runtime.send_report` | A refused nonempty write leaves IN ready. An accepted packet holds IN busy through completion, and `send_report` succeeds only when all report bytes were queued. | |
| `core/src/core/usb/drivers/EchoExample.zig:Runtime` | Init listens and starts IN ready. The OUT handler reads into the allocated packet buffer and rearms at the advertised packet size. It echoes when IN is ready. | Accepts interface requests without a data hook. |
| `port/raspberrypi/rp2xxx/src/hal/usb.zig:ResetDriver` | Interface only. | Request 0x01 enters BOOTSEL with the selected activity GPIO and interface disable mask (RP2040 datasheet §2.8.3.1.5, RP2350 datasheet §5.4.8.24). A class/interface OUT request 0x02 with no data arms an EP0 IN status packet. The vendor/interface form is also accepted for compatibility. Completing the status packet triggers the normal flash boot path (RP2040 datasheet §2.8.1.1–2.8.1.2 and §4.7 WATCHDOG CTRL, RP2350 datasheet §5.4.8.24). |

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
| rp2xxx completion on an endpoint whose bit is set (H8 fallback below) | n/a | write STALL again before reporting | same |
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
| rp2xxx (`Polled`) | On RP2040 B0/B1 return `error.NotSupported` before touching buffer control (erratum RP2040-E2 rules out EP_ABORT). On RP2040 B2 and RP2350, if AVAILABLE is set, take ownership with the EP_ABORT handshake first: at a transaction's STATUS phase the controller rewrites the buffer-control half, "Everything else is written to zero" (RP2040 datasheet §4.1.2.8.2; RP2350 §12.7.3.8.2), which would erase a STALL written during the transaction. Then write the register back with STALL set and every other bit kept, so an armed buffer stays AVAILABLE and a completed one keeps its BUFF_STATUS bit for the next poll, and release EP_ABORT after that write. If H8 shows EP_ABORT_DONE does not come on a suspended bus, then while the bus is idle (a port flag that suspend support, #44, adds) the stall is written without the handshake instead: no transaction can be in progress on an idle bus, so nothing can erase the write (the premise of the Halt timing budget row). That flag can outlast the idle bus (until the next resume event, SETUP, reset or dispatched completion); a transaction that erases the STALL completes on that endpoint, and the "write STALL again before reporting" row covers it. IN checks STALL before AVAILABLE ("If STALL is set in the buffer control register ... then send a STALL response", §4.1.2.8.2), so a held IN buffer is not sent. OUT checks STALL inside the AVAILABLE branch ("Is the AVAILABLE bit set and the FULL bit unset. If so go to the data phase, unless the STALL bit is set", §4.1.2.8.3), so a held OUT buffer is not filled. An OUT endpoint halted with nothing armed is not covered by that text and may answer NAK; TinyUSB's `dcd_edpt_stall` writes STALL alone and relies on it (unverified here: hardware test H3). EP_STALL_ARM gates EP0 only (§4.1.2.8.1) and is not written. | On RP2040 B0/B1 return `error.NotSupported` before touching buffer control. On RP2040 B2 and RP2350, if the endpoint is active and AVAILABLE is set, take ownership as for a stall. With `.clear`, leave a completed OUT buffer and its BUFF_STATUS bit for poll. With `.clear_and_retire_out`, clear only that endpoint's BUFF_STATUS bit (RP2040 datasheet §4.1.4, RP2350 §12.7.5) and replace the received LENGTH and FULL with the saved listen capacity and an empty buffer. Set DATA0 for an armed or restored buffer and DATA1 for an unarmed buffer so the next arm flips it to DATA0. Let those fields settle before making the restored buffer AVAILABLE and clearing STALL (RP2040 §4.1.2.7.4, RP2350 §12.7.3.7.4). Release EP_ABORT if taken. |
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
| rp2xxx EP_ABORT_DONE wait (RP2040 B2 and RP2350) | one full-speed frame, then panic | existing bound, `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.BufferWithdrawal` | `ep_set_stall` on an armed endpoint, inside SETUP handling or from a class; same panic as `withdraw_buffer`, since ownership was not established. On a suspended bus no transaction is in progress, so DONE is expected at once; that is an assumption (H8) |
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
| H8 | Pico 2 W | A class halts an armed IN endpoint while the bus is suspended: EP_ABORT_DONE comes, no panic. If not, the handshake-free write in the rp2xxx stall cell applies. |

## Prior art

- Upstream issue #1144 for halt.
- TinyUSB's `dcd_rp2040.c` `dcd_edpt_stall` replaces the whole buffer-control register with STALL, cancelling the armed
  transfer. TinyUSB's device core then marks the endpoint idle. This design keeps the buffer instead,
  because this tree's classes do not re-arm after a halt.
- nrfx's `nrfx_usbd_ep_stall`, `nrfx_usbd_ep_stall_clear`, and `nrfx_usbd_ep_dtoggle_clear`
  (v3.9.0, `drivers/src/nrfx_usbd.c`) for the Nordic register sequences.
- Nordic's `port/nordic/nrf5x/src/hal/usbd.zig:USBD` follows the RP2xxx interface and cites nrf-rs/nrf-usbd.
  `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.poll` follows TinyUSB and pico-examples in servicing reset last.
- Nordic EP0 follows the pending-SETUP check in TinyUSB's nrf5x DCD
  (`ep0_superseded`, `dma_dispatch_isr`, and `dcd_edpt_stall`). Foreground owns both the
  event and the actions, so the port needs no ISR-to-foreground SETUP tag. The nRF52840 PS v1.8
  (§§6.35.9, 6.35.13.1, 6.35.13.3, 6.35.13.5–7, 6.35.13.10 and 6.35.13.19) describes
  separate event and task registers and provides no atomic check-and-trigger. Either event
  can still latch between its final read and the task write.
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
- **`port/nordic/nrf5x/`** checks EP0 in `port/nordic/nrf5x/src/hal/usbd/ep0.zig` with "a control read gets its status stage when the host has taken the last packet", "a control write whose data the controller refuses is stalled" and "SET_ADDRESS gets neither a status stage nor a stall".
- **`port/nordic/nrf5x/`** checks EP0 OUT listen and termination in `port/nordic/nrf5x/src/hal/usbd/ep0.zig` with "a control write the controller listens for runs packet by packet" and "a control write's data stage runs until wLength or a short packet".
- **`port/raspberrypi/rp2xxx/`** models OUT clear and rearm in `port/raspberrypi/rp2xxx/src/hal/usb.zig` and checks that rejected configuration requests preserve the active generation and halt, while reselection retires both. Run `zig build test` from the port directory to load the MMIO fixture and USB core.
- **`port/wch/ch32v/`** checks wrong-toggle OUT in `port/wch/ch32v/src/usb_tests.zig` with "USBFS EP0 discards retransmitted OUT without advancing state" and "USBHS EP0 discards retransmitted OUT without advancing state".
- **`port/wch/ch32v/`** checks USBFS reset priority in `port/wch/ch32v/src/hals/usbfs.zig`.
- **`port/wch/ch32v/`** checks USBHS reset priority in `port/wch/ch32v/src/hals/usbhs.zig`.
- **`port/wch/ch32v/`** checks the USBFS EP0 status OUT toggle in `port/wch/ch32v/src/hals/usbfs.zig`.
- **`port/wch/ch32v/`** checks the EP0 receive toggle on retried status OUT in `port/wch/ch32v/src/hals/usbfs.zig` and `port/wch/ch32v/src/hals/usbhs.zig`.
- **`port/wch/ch32v/`** checks USBHS bulk packet size in `port/wch/ch32v/src/hals/usbhs.zig`.
- **`port/stmicro/stm32/`** checks endpoint lookup and validation, PMA layout and RX count, co-latched SETUP and TX completion, and CDC/HID reset dispatch in the host suites registered when the checkout includes core, drivers and both examples.
- **`port/nordic/nrf5x/`** models VBUS loss and reattachment in `port/nordic/nrf5x/src/hal/usbd.zig`, including latched removal, the disconnect interval across RTC wrap, and endpoint calls from the detach callback.
- Dedicated tests are absent for stationary handles, descriptor and handler rules, synchronous callbacks,
  packet and read capacities, clock and IRQ setup, physical toggles, RP2xxx and
  WCH USBD register paths, STM32F103 hardware startup, and ROM reset effects.

## Open questions

- `core/src/core/usb/descriptor.zig:BOS` has an empty capability type and `core/src/core/usb.zig:DeviceController.get_descriptor` has no BOS dispatch.
- `core/src/core/usb/configuration.zig:Configuration.deinit` has no class cleanup hook.
- On RP2040 B2 and RP2350 if hardware test H8 fails, `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.ep_set_stall` sets STALL by a read-modify-write without EP_ABORT. A STATUS-phase rewrite landing between the read and the write would be undone, leaving the already-sent buffer AVAILABLE and STALL set until the clear.
- `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.BufferWithdrawal.begin_abort` skips the abort handshake on RP2040 B0/B1 even with AVAILABLE set, so `core/src/core/usb/endpoint_buffer.zig:withdraw` rewrites buffer control and clears completion without hardware confirmation of ownership.
- `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.ep_writev`, `port/wch/ch32v/src/hals/usbfs.zig:Polled.ep_writev` and `port/wch/ch32v/src/hals/usbhs.zig:Polled.ep_writev` cap writes by buffer capacity, which can exceed the advertised packet size. ([#65](https://github.com/valthon/microzig/issues/65))
- `port/raspberrypi/rp2xxx/src/hal/usb.zig:Polled.poll` orders co-latched events using a reset interval cited to TinyUSB without a datasheet section. Its reset branch leaves EP0 buffer retirement to the next SETUP.
- `port/nordic/nrf5x/src/hal/usbd.zig:USBD.ep0_trigger` can issue an old transfer's task if a new SETUP arrives after the guard. ([#132](https://github.com/valthon/microzig/issues/132))
- `port/nordic/nrf5x/src/hal/usbd.zig:USBD.load_in` can arm old EP0 IN data if SETUP arrives between its check and `TASKS_STARTEPIN`. ([#132](https://github.com/valthon/microzig/issues/132))
- `port/stmicro/stm32/src/hals/STM32F103/usb_internals/usb_ll.zig:inner_init` waits for RESET without a deadline.
