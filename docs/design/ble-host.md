# Bluetooth LE host

Covers: drivers/src/ble/, port/espressif/esp/src/hal/radio/ble/smp_bond_test.zig

## Purpose

A small Bluetooth LE host in Zig that runs over an HCI controller: scanning, advertising, one
connection in either role, a fixed GATT service, a GATT client for that service, and LE Secure
Connections pairing with bonds. It allocates nothing and imports only `std` and the base driver
interfaces. The controller must offer ACL buffers of at least 27 bytes, or `initialize` returns
`Unsupported`. It runs on the nRF52840 over the [SoftDevice Controller](nrf-ble.md) and on the
ESP32-C6 and ESP32-H2 over [Espressif's controller](esp32-h2-ble.md).

It is not a general GATT stack: an app can supply the values behind the fixed service, but not
define services of its own. It has no extended advertising, controller privacy, legacy pairing or
L2CAP channels beyond the fixed ones.

This doc is the map and the application's contract. The internal rules for commands, frames and
security work that outlive a call, with their state tables, are in [Host operation
ownership](nrf-ble.md#host-operation-ownership).

## Code map

- `drivers/src/ble/host.zig:Host`: the public API, HCI events, ACL credits and reassembly, ATT
  client
- `drivers/src/ble/gatt.zig:Server`: the ATT server, its attributes and their permissions
- `drivers/src/ble/smp.zig:Session`, `Config`: pairing state for one link, and the app's settings
- `drivers/src/ble/smp_bond.zig:Store`, `Nvs`: bond storage interface, and its adapter for the ESP
  [NVS](../../port/espressif/esp/src/hal/nvs.zig) store
- `drivers/src/ble/smp_crypto.zig`: AES-CMAC and the pairing functions built on it
- `drivers/src/ble/protocol.zig`: shared errors, packet types and advertising-data parsing
- `drivers/src/base/HCI_Transport.zig`, `drivers/src/base/SMP_Crypto.zig`: what a port supplies

`drivers/src/root.zig` exports `host.zig` and `smp.zig` as `microzig.drivers.ble.host` and `.smp`.
The ESP HAL re-exports `host.zig` as `hal.radio.bluetooth.host`.

## Invariants

### Calling the host

- **One task.** Every method and callback runs on the task that owns the `Host`. A callback must
  not call back into the host; operations that would nest return `Busy`.
- **Setup order.** Start the controller, set `identity` if the public address is not wanted, call
  `initialize`, then `configure_security`. `configure_security` returns `Busy` while a link is up,
  so a link's security policy cannot change under it. The transport, crypto provider, bond store
  and IO context must outlive the host.
- **The app drives everything.** The host has no task or timer. `poll(timeout_ms)` receives one
  packet. `Timeout` means none came and is the normal idle result; `InvalidPacket` means a malformed
  or unexpected packet was skipped, and the next call carries on. One exception: before `poll` or
  `secure` returns `CommandFailed` because the controller refused an encryption command (LE Enable
  Encryption or an LTK reply), it handles every packet already waiting, so callbacks can run several
  times in that call. During pairing the app calls `poll` at least every 13 ms, because each call
  runs one slice of a P-256 job and the peer's 30 s SMP timer is running (the [timing
  budget](nrf-ble.md#5-timing-budget) derives the figure).
- **Blocking calls keep the link alive.** `connect_*`, `disconnect`, `secure`, `notify`, and the
  client calls run their own passes over incoming packets, so pairing and LTK requests progress
  during them, except while the call waits for the reply to an HCI command of its own. `notify`
  receives only while it has to wait, so a loop on `notify` still needs `poll`. Each wait has a
  deadline: `timeout_ms` for the connection in `connect_*`, 30 s for an ATT request and its
  response, 30 s for `secure` outside a pairing, the supervision timeout plus 2 s for the link to
  end in `disconnect`, and 2 s for a command, or for room in the send queue in `notify` and a write
  without response. These bound waits, not calls: one call can have several, and a deadline is
  judged only when a receive finds nothing, so steady incoming traffic can delay it.
- **An unanswered ATT request closes the bearer.** If a request was sent and its call ended without
  the response, a late response could be taken for the next request's. Client calls then return
  `Timeout`, and the server stops answering and notifying, until the link is replaced.

### Roles and links

- **One link.** The host tracks one connection and tries to disconnect any other link the controller
  reports. That cleanup is not guaranteed: two can be queued and a third is `NoBuffer`, and a queued
  one is dropped after a Disconnect or Reset command has timed out without its reply.
- **Advertising is explicit.** `advertise` configures and starts. To set permissions before a peer
  can connect, call `configure_advertising`, set them, then `resume_advertising`. Advertising must
  be off for `configure_advertising`, which replaces the server before it sends any command.
  Advertising ends when a peer connects and nothing restarts it: the app calls `resume_advertising`
  after the link ends.
- **Connection parameters are the app's.** `connect_named` and `connect_address` refuse a set
  outside the Core's ranges with `InvalidParameters`, before sending anything. The host rejects a
  peripheral's L2CAP parameter update request, and follows a change that the controller reports. The
  app stops its own scan before `connect_address`; `connect_named` runs and stops its own.
- **A new link starts clean.** The end of a link wipes receive and transmit buffers and the pairing
  session, and clears the subscription. Work queued for the old link never reaches the next one:
  each link has its own `connection_epoch`.

### GATT

- **The server table is fixed.** It has the GAP device name and service FFF0 with two
  characteristics: FFF1 (read, write, write without response, up to 20 bytes) and FFF2 (notify),
  with its CCCD. `gatt.zig` names the handles. The MTU stays at 23.
- **An app can take over the two values.** `server.write_handler` gets each permitted write to FFF1
  instead of the server, and its result is the write's ATT error code, so a refused write changes
  nothing the server holds. The server then keeps no FFF1 value: a read returns an empty one, which
  is what a value that must not be read back, such as a credential, needs. `set_notify_value`
  replaces the FFF2 counter and makes FFF2 readable. Both are set after `configure_advertising`,
  which replaces the server, and stay across links. The handler runs inside whichever host call
  received the write, so it can run for a new link before the app has seen the old one end:
  `connection_epoch` tells the two apart.
- **FFF2 sends a counter by default.** `tick` queues it for a subscribed peer at most once a second, and skips
  it when permission or buffer room is missing; `notify` sends it on demand and returns false when
  the link, subscription or permission does not allow it.
- **Permissions are per attribute.** `server.permissions[handle - 1]` is `open` (the default),
  `encrypted` or `authenticated`. They are checked when a request arrives. A response that carries
  protected data, and every notification, is checked again just before it leaves the host: if the
  link lost its security in between, the peer gets an error response, or no notification. Write
  acknowledgements carry no data and are not checked again, and Find Information lists every handle
  and type whatever its permission. Just Works never satisfies `authenticated`.
- **The client finds handles by discovery.** `discover` looks for FFF0, its two characteristics and
  the CCCD, and returns `NotFound` or `Unsupported` for a peer that lacks them. `read` and `write`
  accept any handle but 0.

### Pairing and bonds

- **LE Secure Connections only.** Just Works, Numeric Comparison and Passkey Entry, with 128-bit
  keys. Legacy pairing and OOB are refused, never downgraded to. Cross-transport and signing keys
  are never exchanged: a peer that offers them pairs without them. Without `configure_security`, a
  pairing request gets Pairing Not Supported.
- **`require_authenticated` fails closed.** With it set, pairing fails when the IO capabilities
  allow only Just Works. An unreadable bond store has the same effect for that link, because the
  lost record may have been an authenticated bond.
- **The IO hook never blocks.** Without `Config.io_fn`, pairing with a number or passkey fails,
  whatever the IO capability says. The hook answers a comparison or an input with `.pending` while
  the user decides and is asked again on each pass; its answer to `.display` is ignored. One
  `.cancel` withdraws a question the procedure no longer needs.
- **One pairing per link.** After a failed or timed-out procedure, disconnect before trying again.
- **A bond is saved once.** After key distribution, `poll`, `secure` or a blocking call saves it;
  there is no second attempt. If the save fails, the link stays encrypted without a bond. `poll` and
  `secure` return the store's error from the call that tried the save. Any other call carries on,
  and the next `poll`, `secure` or `start_security` returns the error, unless a security failure is
  already waiting or the link ends first (the [Bond save](nrf-ble.md#host-operation-ownership)
  rule).
- **Bonds are never evicted or downgraded.** The `Nvs` adapter holds eight peers in one blob, so a
  save replaces the table atomically. A new peer is an error when the table is full, and an
  unauthenticated pairing cannot replace an authenticated bond. The adapter needs a handle opened
  `.read_write_purge`, so that replaced keys are erased from flash.
- **Removing a bond leaves the link up.** `remove_bond` deletes the stored key; disconnect
  afterwards. If only the peripheral removed its bond, a central that still has the key tries it,
  encryption fails, and the host does not pair again by itself. A central that removed its own bond
  pairs afresh on its next link.

## Prior art

- NimBLE, Zephyr and embassy's `trouble` are general hosts. This one covers what the self-tests and
  examples need without a heap, a task of its own or a C build. The comparison for each internal
  rule closes [Host operation ownership](nrf-ble.md#host-operation-ownership).
- [IEEE 802.15.4](ieee802154.md): the "one terminal per operation" rule the host's internals follow.

## Shared patterns

- [Base driver interfaces](base-interfaces.md): the transport and crypto contracts, traced per
  consumer in [nrf-ble.md](nrf-ble.md#7-interface-consumer-traces).
- `drivers/` rather than `modules/`: see Host location in [nrf-ble.md](nrf-ble.md#opt-in).

## Evidence

- Server table and permissions: the `ATT …` tests in `drivers/src/ble/gatt.zig`, and "notify applies
  the notified attribute's permission like tick" in `host.zig`.
- The app's values: "ATT writes reach the app's handler only when permitted, and its error is the
  reply" and "ATT FFF2 is the counter until the app gives it a readable value" in `gatt.zig`, and
  "notify and tick send the app's FFF2 value" in `host.zig`.
- Late loss of security: "host: a protected response loses its encryption while queued and is
  answered with an error response" and "host: a protected notification loses its encryption while
  queued and is dropped" in `host.zig`.
- Pairing methods, failures and the IO hook: the tests in `drivers/src/ble/smp.zig`, starting with
  "both roles perform Just Works, Numeric Comparison and twenty passkey rounds".
- Failing closed on an unreadable store: "an unreadable bond store fails the connection's pairing
  policy closed" in `host.zig`.
- Bond adapter over the real NVS code: `smp_bond_test.zig`, run by the ESP port's `zig build test`.
- Hardware: `selftest_ble_smp` for each pairing method between two ESP32-C6, and `selftest_ble` and
  the pairing gate on the nRF52840 with ESP32-C6 peers.

## Open questions

- An app that needs more than one written and one notified value has to change `gatt.zig`.
- The nRF port has no bond store, so it pairs without bonding and every link pairs afresh.
  `smp_bond.zig:Store` is the place to connect the [key-value store](kv-store.md).
- With a random-static `identity` the app must supply the address, and the host does not rotate it.
