# Network and lwIP

Covers: modules/network/, modules/lwip/, modules/foundation-libc/, drivers/build.zig, drivers/src/root.zig, drivers/src/wireless/cyw43439.zig, drivers/src/wireless/cyw43439/, port/raspberrypi/rp2xxx/build.zig, port/raspberrypi/rp2xxx/src/hal/drivers.zig, examples/raspberrypi/rp2xxx/build.zig, examples/raspberrypi/rp2xxx/src/net/, examples/espressif/esp/build.zig, examples/espressif/esp/src/lwip/, examples/espressif/esp/src/tcp_server.zig, examples/espressif/esp/src/softap.zig, examples/espressif/esp/src/selftest_wifi_checks.zig, examples/espressif/esp/src/selftest_wifi_softap_echo.zig, examples/espressif/esp/src/selftest_coex_wifi_ble.zig, port/espressif/esp/src/hal/rtos.zig, port/espressif/esp/src/hal/radio.zig, port/espressif/esp/src/hal/radio/, port/espressif/esp/README.md

## Purpose

A link driver moves Ethernet frames. A netif registers that link with lwIP, which handles
Ethernet input, IP and transport protocols. Pico W uses the network module to turn a
`Link` into a netif and expose raw UDP and TCP to Zig. The ESP examples use the lwIP
package directly and supply their own netif and RTOS glue.

## Code map

- `modules/lwip/build.zig:build` compiles the pinned upstream C sources and translates the
  umbrella header with the same port include directory and configured macros. `modules/lwip/src/root.zig:c`
  exports the translated bindings.
- `modules/network/build.zig:add_network_module` (called from `build`) links foundation libc and sizes the internal lwIP heap
  and packet buffer (pbuf) pool at build time. MTU counts IP bytes. Size the pool buffer
  for the Ethernet header, driver headroom and any extra receive storage.
  `ip_reass_max_pbufs` limits how many buffers each IP version may retain for reassembly.
  Reserve space for both versions plus normal RX and TX. `tcp_queue_ooseq` controls whether
  TCP holds out-of-order segments in the pool, and defaults to lwIP's setting.
- `modules/network/src/include/lwipopts.h:NO_SYS` selects the bare-metal raw API and
  disables sockets and netconn. `modules/network/src/include/arch/cc.h:sys_now` aliases the
  clock to `lwip_sys_now`. Pico supplies the clock and RNG in
  `examples/raspberrypi/rp2xxx/src/net/lwip_exports.zig:lwip_sys_now` and
  `examples/raspberrypi/rp2xxx/src/net/lwip_exports.zig:lwip_rand`.
- `examples/espressif/esp/build.zig:build` selects the ESP headers.
  `examples/espressif/esp/src/lwip/include/lwipopts.h:NO_SYS` selects RTOS mode. The header
  enables netifapi, core locking and locked input. `examples/espressif/esp/src/lwip/exports.zig:sys_thread_new`
  starts the TCP/IP task.

## Invariants

### Bare metal

Keep the link context and the caller-owned `Interface` at stable addresses.
`modules/network/src/root.zig:Interface.init` initializes the shared lwIP stack once and registers
the embedded netif with `netif_input`. A successful registration becomes the default.
A failed DHCP start removes the new netif and preserves the existing default. It installs ARP and
IPv6 output, sets the MAC and creates an IPv6 link-local address. Choose fixed IPv4 or
let the interface supply its embedded DHCP state. The wrapper has no teardown API,
so reserve these objects for the registered lifetime and treat initialization as one-time.
`Interface.ready` reports an up netif with link up and either an IPv4 address or a
valid IPv6 address outside link-local scope.

`Interface.Options.checksum_offload` delegates selected IPv4 header and TCP checksum operations
to that interface's link. The options default to software generation and verification, including
UDP and ICMP. lwIP's TCP flags cover both IP versions, so a link that offloads TCP takes
responsibility for IPv4 and IPv6. The [CH32V307 Ethernet driver](ch32v307-ethernet.md) documents
its hardware insertion and software fallback through `drivers/src/net/frame_checksum.zig`.

Run raw API calls, RX, TX and timers in one foreground context. From a callback,
defer `Interface.poll` and `Interface.tick` until the current stack call returns.
Both service lwIP timeouts, so schedule `tick` if RX wakes are the only reason to
poll. The clock supplies wrapping milliseconds since boot. The protection hooks
do nothing, so keep bus transfers, allocation and lwIP calls in the foreground.

Raw UDP and TCP receive callbacks borrow one pbuf segment at a time. UDP marks the
last with `last_fragment`. Copy data you need after return. UDP and TCP copy outgoing
data, and TCP `on_sent` reports acknowledged bytes. `tcp.Connection.send` fails only
if the bytes were not queued, so the same bytes can be retried. If the immediate output
fails after queuing, lwIP sends the bytes later from its timers or on incoming segments.
The wrapper credits received bytes to the window before calling `on_recv`, so
`on_recv` may queue a reply and close without the close resetting the connection.
lwIP credits a FIN that arrives with the data only after `on_recv` returns, so a close
from `on_recv` then detaches the wrapper at once and leaves `tcp_close` to the FIN
callback that follows.
Keep callback contexts stationary. lwIP holds a TCP connection wrapper from `connect`
or accept until `close`, a reset or an abort. `close` detaches the wrapper from the PCB, which
lwIP keeps until the FIN exchange ends, and stops callbacks for that connection, including
`on_sent` for bytes still in flight. A wrapper that reads `.closed` can be reused or
reconnected at once.
The UDP and TCP listener wrappers have no close API. IPv6 endpoints format as
`[address]:port` and IPv4 endpoints as `address:port`.

### ESP tasks

Set `examples/espressif/esp/src/lwip/exports.zig:gpa` before `tcpip_init` and keep its
backing allocator alive while the task, queue storage, mutexes or semaphores can use
it. The configured heap and pools use C allocation. The radio exports weak C allocation
symbols in `port/espressif/esp/src/hal/radio/osi.zig:export_symbols`. The route in
`port/espressif/esp/src/hal/radio/osi.zig:callback_allocator` uses the single-radio
allocator or the boot-lifetime shared heap attached by coexistence applications.
Keep the C allocator route and its backing storage valid for all live lwIP allocations,
including across Wi-Fi deinit and reinit. Vendor RX allocates a pbuf before taking the
TCP/IP core lock, so both allocator routes must be safe across their calling tasks.
Keep the netif and its context alive while registered or reachable by callbacks.
The TCP server keeps its registered netif and allocator for the boot. SoftAP keeps its
allocator for the boot so the reporter, Wi-Fi and lwIP can retain it if the application
returns an error.

The TCP/IP task services lwIP timeouts using a wrapping millisecond clock. The
sys_arch mailbox and semaphore waits take milliseconds. Zero waits indefinitely,
and expiry returns `SYS_ARCH_TIMEOUT`. The port uses a separate task mutex for
lightweight protection (`examples/espressif/esp/src/lwip/exports.zig:core_mutex`).
`sys_mbox_trypost_fromisr` uses the ISR queue API and requests a deferred reschedule
when a higher-priority waiter wakes.

`tcpip_input`, netifapi and netconn API-message calls such as `netconn_bind`,
`netconn_listen` and `netconn_write_partly` acquire the non-recursive core mutex
(`port/espressif/esp/src/hal/rtos.zig:Mutex`). Enter `tcpip_input` with the lock released.
Raw callbacks hold the lock, so defer netifapi and netconn API-message calls to an
application task that calls them with the lock released. For raw calls from application
tasks, take `LOCK_TCPIP_CORE` as in `examples/espressif/esp/src/softap.zig:start_dhcp`.
`lwip_assert_core_locked` rejects ISR calls and checks that the calling task owns the
TCP/IP core mutex once lwIP has created it. Task calls during early lwIP initialization
are allowed before the mutex exists.

Vendor RX runs inline on the vendor task. Locked input can call `linkoutput` there
before RX returns, and TX can also run on the TCP/IP task or a caller holding the lock.
Keep `linkoutput` from waiting for vendor work that could be blocked on that lock.
Publish the registered netif before RX uses it. The TCP server publishes the pointer
with a release store after registration, and its vendor RX callback loads it with acquire.
Keep the caller-owned `Wifi` stationary
and quiesce calls into it, including TX through `linkoutput`, before deinit.
Run lifecycle waits in the application task outside the lwIP lock.

## Design tables

### Frame handoff

The bare-metal link in `modules/network/link/link.zig:vtable` holds an erased context and a
by-value table for `recv` and `send`. The ESP examples register `tcpip_input` through
`netifapi_netif_add` and implement `linkoutput` themselves. Both input functions
select `ethernet_input` by netif flags. With neither Ethernet flag, they pass the
Ethernet header to the IP parser.

| Step | Bare-metal Link | ESP netif |
| --- | --- | --- |
| Ethernet dispatch | Set `NETIF_FLAG_ETHERNET` or `NETIF_FLAG_ETHARP` for `netif_input`. | Set either flag for `tcpip_input`. |
| Receive | Finish all writes, including DMA, and release the borrowed pool buffer before `recv` returns, including on error. | Copy the borrowed vendor frame into a pool pbuf before returning. |
| Frame range | Return `head` and `len` for the Ethernet bytes within the supplied slice. | Start the pbuf payload at the Ethernet header. |
| Empty or down | Return zero length if empty and set link state even then, since it defaults to up. | Drop RX until the netif is published and on allocation failure. |
| Drain | Zero length or `next_packet_available = false` ends the poll. A driver can end a batch with false while more frames are queued. A frame with true or null triggers another receive. | `port/espressif/esp/src/hal/radio/wifi.zig:recv_cb_sta` and `port/espressif/esp/src/hal/radio/wifi.zig:recv_cb_ap` free the vendor buffer after the callback returns. |
| Link state | The receive result drives link up and down. | The application task reports link changes through netifapi. |
| Input | `Interface.poll` adjusts the pbuf and passes the frame to the stack. | Call the registered input function with the copy. |
| Ownership | The wrapper frees the pbuf on empty RX, driver error, invalid range or rejected input. Successful input transfers ownership to lwIP. | lwIP takes the pbuf on successful input, and the adapter frees it on copy or input error. |
| Transmit | `Interface.c_netif_linkoutput` exposes headroom in a single pbuf only while `send` runs and restores it, if the exposed start is word-aligned. It copies a chain, a pbuf without headroom or a misaligned one after the headroom of a pool pbuf. | Flatten the whole chain into transmit scratch without freeing or modifying the input pbuf. |
| TX lifetime | `send` may fill the reserved prefix and borrows the slice until return. | Reuse scratch only once the driver releases its borrow. A new asynchronous adapter must copy into owned storage or retain a buffer until completion. |
| TX failure | `OutOfMemory`, `LinkDown` and `InternalError` become `ERR_MEM`, `ERR_IF` and `ERR_ARG`. | The examples map `send_packet` failure to `ERR_IF`. |

ESP registration and `netif_set_up` leave the link down. The application calls
`netif_set_link_up` through `netifapi_netif_common` after station association or AP
start. This releases a DHCP client waiting for link up. In the coexistence example,
shutdown releases DHCP while TX is available, closes the TX gate under the core lock,
then calls `netif_set_link_down` before deinitializing Wi-Fi. Acquiring the core lock
drains any admitted `linkoutput`, and the closed gate rejects later output, including
pending ARP retries. The TCP server closes its gate under the same lock on exit from
`serve`, before deinitializing Wi-Fi.

On bare metal, TX can run during a send, while input is processed or when timers
are serviced. `linkoutput` returns the caller's pbuf unchanged, as lwIP expects it to
send the pbuf as-is. lwIP aligns the payload offset it allocates, so a `PBUF_RAW_TX` pbuf
exposes a misaligned start when the headroom is not a multiple of four, as with the
example's 22 bytes, and is then copied. The copy starts word-aligned, and a failed copy
allocation returns `ERR_MEM`. The wrapper frees its temporary copy. Preserve the
Ethernet bytes and release the driver's borrow before returning from `send`.
For RX, the wrapper checks that `head` and `len` describe a frame within the supplied buffer.

## Prior art

- For a polled link that can use the stack's storage, start with
  `drivers/src/wireless/cyw43439.zig:link` and `examples/raspberrypi/rp2xxx/src/net/udp.zig:main`.
  `port/raspberrypi/rp2xxx/src/hal/drivers.zig:WiFi.init` supplies PIO SPI. The RP2xxx
  example build reserves 22 bytes of headroom and a 1540-byte RX buffer, including the
  bus status word. Preserve the four-byte alignment and accessible tail padding
  for the TX adapter's word-rounded transfer. The driver reports association as
  link state and checks firmware credit before writing TX.
- `drivers/src/wireless/cyw43439/wifi.zig:start_ap` makes the same link an access point:
  it marks the station join events done, so link state follows the chip's link event. In the
  access point role, ioctls wait longer while the AP starts, and link state follows only the
  link event: `deauth_ind` (one per departing station) and the station `auth`, `psk_sup` and
  `set_ssid` events are ignored, and a link drop sets no `err`. Station mode keeps the short
  wait and still fails authentication on `deauth_ind`. After a finished AP teardown, the driver
  returns to `.none` and ignores join events. A join in progress stays
  `.joining` until an essential event (`auth`, `link`, `psk_sup`, `set_ssid`, or a station's
  `deauth_ind`) decides it, and scan results never change join state. `join` and `start_ap`
  check the SSID and passphrase lengths against what their fixed buffers hold, and return
  `error.InvalidSsid` or `error.InvalidPassphrase` before they talk to the chip. The phases of a
  join and an access point, including a failed AP start or stop, are in
  [CYW43439 Wi-Fi lifecycle](cyw43439-wifi.md).
  `examples/raspberrypi/rp2xxx/src/net/access_point.zig:main` serves DHCP from
  [DHCPv4 server](dhcp-server.md) and a TCP echo.
- In `examples/raspberrypi/rp2xxx/src/net/irq.zig:main`, GPIO masks the source and posts a wake,
  and the foreground reads and clears the wake flags in one critical section
  (`examples/raspberrypi/rp2xxx/src/net/irq.zig:take_wakeup_source`).
  The HAL also masks the pin around SPI transfers and restores its previous state. Foreground drains RX, and
  `drivers/src/wireless/cyw43439/wifi.zig:read` asks the HAL to re-arm when the interrupt
  is set, no packet remains and join state is other than `.none`.
- For RTOS station RX, use `examples/espressif/esp/src/selftest_wifi_checks.zig:on_packet_received`
  and `examples/espressif/esp/src/selftest_wifi_checks.zig:exercise`. They use release/acquire
  to publish the registered netif across tasks. `examples/espressif/esp/src/tcp_server.zig:serve` shows
  station DHCP. `examples/espressif/esp/src/softap.zig:main` registers the AP with a
  static IPv4 address, mask and gateway. `examples/espressif/esp/src/selftest_coex_wifi_ble.zig:cycle_wifi`
  keeps the netif registered, reinitializes the same `Wifi` handle, and reopens TX after association.

## Shared patterns

- [Interrupt handling and ISR routing](interrupts.md) covers the ISR-to-foreground handoff.
- [Base driver interfaces](base-interfaces.md) describes device vtables for portable drivers.
- [ESP Wi-Fi handle](esp-wifi-handle.md) covers Wi-Fi ownership and lifecycle.
- [CYW43439 Wi-Fi lifecycle](cyw43439-wifi.md) covers the Pico W station and access point phases.

## Evidence

- `drivers/src/wireless/cyw43439/wifi.zig` defines "events to join_state" for association
  state, "deauth_ind ends a station association but not an access point", "an access point
  link drop sets no error and recovers" and "an access point follows only its link, not station
  join events" for the role split, "join events during pending AP teardown are ignored",
  "a finished AP teardown leaves no join state behind",
  "a driver with no join or access point ignores join events but takes scan results",
  "a station join survives scan and association events before any essential event",
  "join and start_ap reject credentials their buffers cannot hold" for the length checks,
  and "receive capacity rejects oversized packets and polls full Ethernet frames"
  for checking RX capacity before the bus read. Run them with `zig build test` in `drivers/`.
- The AP's DHCP server and its tests are in [DHCPv4 server](dhcp-server.md).
- The ESP example host tests exercise the C exports for ISR mailbox posting and TCP/IP
  core lock ownership. They also exercise the TCP server bind failure and coexistence
  shutdown with a paused send and pending link output.
- The ESP port README records station DHCP and TCP echo between an ESP32-C3 and a XIAO ESP32-C6
  in both roles. Build the images in `examples/espressif/esp/` with `-Dexample=selftest_wifi_softap_echo` and `-Dexample=softap`.
  [ESP Wi-Fi self-tests](../../port/espressif/esp/README.md#wi-fi-station-and-rtos)
- The network host tests check TCP send limits against the compiled lwIP configuration and
  the exact software checksum mask for each offload option and isolation between interfaces.
- The network host tests check that RX driver errors and invalid frame ranges return the
  pbuf to the pool.
- The network host tests check that TX returns the caller's pbuf unchanged and hands the
  link a word-aligned buffer.
- The network host tests run TCP through a link that loops frames back to the interface.
  They check that a reply sent and closed from `on_recv` reaches the peer, also when the
  received segment carries FIN, and that a
  closed wrapper gets no callbacks from its closing PCB and can reconnect at once. A send
  whose immediate output fails reaches the peer once, after lwIP's slow timer runs.
- No host test checks ESP adapter pbuf failure ownership, TX
  scratch lifetime, netif flags and link handoff,
  allocator lifetime and concurrency, timers, sys_arch waits or Pico ISR handoff and re-arm.

## Open questions

- None open.
