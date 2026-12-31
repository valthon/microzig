# Examples for the Port `espressif-esp`

- [Blinky](src/blinky.zig) on [ESP32-C3-32S-Kit](https://www.waveshare.com/wiki/ESP-C3-32S-Kit)
  Showcases how to do a simple RGB cycling.

- [XIAO blinky](src/xiao_esp32_c6_blinky.zig) on a
  [Seeed Studio XIAO ESP32C6](https://wiki.seeedstudio.com/xiao_esp32c6_getting_started/)
  Blinks the user led through the board definition and logs over the USB-C connector.

Most examples build for both the esp32c3 and the esp32c6; the `chips` field of each entry in
[build.zig](build.zig) lists its targets. `rtos`, `tcp_server`, `i2c_display_ssd1306_c3_oled_042`,
`selftest_ledc_fade` and the `selftest_sleep` stages are esp32c3 only, and `selftest_c6_core` and
`selftest_c6_ledc` are esp32c6 only. The pin numbers in the examples are the ones of the C3 kit, so
pick the pads of your own board. On a Seeed XIAO ESP32C6 the user led sits on GPIO15 and the usb
serial/jtag port is the USB-C connector itself.

- [OpenThread command line](src/openthread_cli.zig): a [Thread node](#thread-node) on the esp32c6,
  the XIAO ESP32C6 and the esp32h2.
- [Thread border router](src/thread_border_router.zig): routes [IPv6 between Thread and a Wi-Fi
  LAN](#thread-border-router) on the esp32c6 and the XIAO ESP32C6. Its [bench](#usb-bench) adds a
  console that takes the LAN away and measures what the shared radio costs.

- [Thread commissioning over Bluetooth LE](src/thread_ble_commissioning.zig): a Thread node that a
  phone or another board [gives its network](#thread-commissioning-over-bluetooth-le), on the esp32c6,
  the XIAO ESP32C6 and the esp32h2. [Its test peer](src/thread_ble_commissioner.zig) needs only
  Bluetooth LE.

- [SYSTIMER guard self-test](src/selftest_systimer_guard.zig) for ESP32-C6 and XIAO ESP32C6.
  `zig build -Dexample=selftest_systimer_guard -Doptimize=ReleaseSmall` builds the 1 kHz and
  1 Hz images. Each uses USB Serial/JTAG for its report and needs no peer or external wiring.

## Thread node

`openthread_cli_ftd` can lead or route a network; `openthread_cli_mtd` is an end device that can
sleep. Both are always built as ReleaseSmall, the only mode in which the radio driver offers the
timed operations that Thread 1.4 needs:

```sh
zig build -Dexample=openthread_cli
```

The settings are in a data partition named `openthread`, with subtype `0x40`, no flags and at least
20 KiB. The build writes a partition table with it, and leaves the bootloader to you:

```sh
esptool --chip esp32h2 write-flash 0x0 bootloader.bin \
        0x8000 zig-out/firmware/openthread_cli_partitions.bin \
        0x10000 zig-out/firmware/esp32_h2_openthread_cli_ftd.bin
```

Erase that partition before the first start, because the node refuses one that holds other data:

```sh
esptool --chip esp32h2 erase-region 0x110000 0x5000
```

Open the USB Serial/JTAG port in a terminal and type `help`. To form a network, enter
`dataset init new`, `dataset commit active`, `ifconfig up` and `thread start`; `dataset active -x`
prints the dataset that another node joins with. `stats` prints the radio's faults and the longest
passes of the main loop, and `memory` the unused stack and heap. On the XIAO ESP32C6,
`-Dantenna=external` selects the U.FL connector.

The node has the radio to itself: the images contain neither Wi-Fi nor Bluetooth, so `scan` and
`scan energy` measure for the whole time they are given. In an application that also connects to
Wi-Fi, an energy scan's level can miss what was sent during Wi-Fi's share of the time.

## Thread commissioning over Bluetooth LE

`thread_ble_commissioning` runs both radios in one image. It advertises as `MZ-THREAD`; a central
connects, pairs and writes an active dataset, and the node joins that network while the connection
stays open. It can become a router or the leader. A later dataset replaces the network without a
restart. The network is kept in flash: after a reset the node returns to it, and still advertises.

```sh
zig build -Dexample=thread_ble_commissioning
```

It is always built as ReleaseSmall. The settings partition is the one described under
[Thread node](#thread-node), and the build writes `thread_ble_commissioning_partitions.bin` with it.
OpenThread's command line is on USB Serial/JTAG as it is there, `memory` included. `factoryreset`
forgets the network. The node does not offer CSL, because the ESP32-H2's radio cannot promise
to listen at a set time beside Bluetooth LE; a sleepy end device attaches to it and polls instead.

The node prints a line every five seconds:

| Field | Meaning |
|---|---|
| `state`, `rloc16`, `failure`, `datasets` | what FFF2 holds, see below |
| `detaches` | times that the node lost its network, other than by a new dataset |
| `ble` | `off`, `connected`, or `encrypted` once the central has paired |
| `ble_disconnects`, `ble_reason` | connections that ended, and the HCI reason of the last one |
| `ble_errors`, `ble_error` | errors of the Bluetooth host that made the node drop the link, and the last one |
| `heap`, `main_stack`, `ble_stack` | bytes free, and bytes of each stack never used |

### The GATT service

The primary service is `FFF0`. All values fit the smallest ATT MTU, and integers are little-endian.

- **`FFF1`, write request, needs an encrypted link.** The dataset's TLVs, 1 to 254 bytes, in chunks of
  up to 20 bytes. The first chunk is `80`, the dataset's length in one byte, and up to 18 bytes of it.
  The chunks after it are the numbers 1, 2, … up to 127 in one byte and up to 19 bytes. A read returns an
  empty value. The node acts on the dataset only when the last chunk is in and the whole is a valid
  active dataset. An ATT error means that the chunk changed nothing and that the central has to start
  again from the first one; a disconnect has the same effect.

  | ATT error | Reason |
  |---|---|
  | `0d` | the chunk is empty, or a first chunk without a length |
  | `0f` | the link is not encrypted: pair first |
  | `80` | the chunk is not the next one |
  | `81` | no dataset has the length given |
  | `82` | the chunk has no data, more than the dataset still needs, or it is number 127 and not the last |
  | `83` | a TLV is a pending dataset's, cut short, repeated, missing or has a value that Thread cannot use |
  | `84` | the node has not taken the dataset before this one yet |

- **`FFF2`, read and notify.** Five bytes: the state (0 waiting for a dataset, 1 joining, 2 child,
  3 router, 4 leader), the failure of the last dataset (0 none, 1 refused by OpenThread, 2 Thread did
  not start), the RLOC16 (`fffe` while not attached) and the number of datasets taken since the
  node started, modulo 256. It is notified on every change.

### What the pairing protects

A dataset holds the network key, so whoever reads it can join the network. The node takes it only
over a link encrypted by LE Secure Connections. With no display and no buttons the pairing is Just
Works:

- It protects the dataset from a **listener**, even one that recorded the pairing.
- It does not protect it from an **active attacker** in the middle of the link while it pairs. That
  attacker can read the dataset.
- It does not say who the central is. **Anyone in range** can pair at any time, move the node to
  another network, or hold the one connection the node has.
- Anyone in range can read the state without pairing.

A product needs a passkey or a secret printed on it, checked before it accepts a dataset, and a time
limit or a button for its commissioning mode. No bonds are stored, so each connection pairs afresh.

### The test peer

`thread_ble_commissioner` is a central for a second esp32c6, XIAO ESP32C6 or esp32h2 that needs nobody at it. It
looks for the node, checks that a write before pairing and one out of order are refused, pairs, writes
the dataset, and then reads the state at a steady rate and prints each change. It connects again
whenever the link ends.

```sh
zig build -Dexample=thread_ble_commissioner -Doptimize=ReleaseSmall
```

| Option | Meaning |
|---|---|
| `-Dthread_dataset=<hex>` | the dataset, as `dataset active -x` prints it. The default is a fixed network for tests, whose key is public |
| `-Dthread_dataset_2=<hex>` | a second dataset. The connections take turns with the two, so each moves the node to the other network |
| `-Dthread_ping_ms=<n>` | time between two reads, 100 by default |
| `-Dthread_reconnect_s=<n>` | disconnect and connect again after this time. By default it stays connected |

Its `STATUS` line has the connections made, those lost and those that were not (`misses`), datasets
taken and refused, writes that the node should have refused and did not (`unprotected`), reads, the
slowest read since the last line in microseconds, and notifications.

The default dataset, which `dataset set active` on an [OpenThread command line](#thread-node) takes, is:

```text
0e080000000000010000000300000f35060004001fffe002084d5a5445535400010708fd4d5a5445535401051000112233445566778899aabbccddeeff030d4d6963726f5a69672d5465737401024d5a0410ffeeddccbbaa998877665544332211000c0402a0f7f8
```

## Thread border router

Build with the station's credentials. `-Dwifi_auth` selects the weakest acceptable Wi-Fi authentication
mode and defaults to `wpa2_personal` with a passphrase. The name of a new Thread network, the Wi-Fi
driver's settings and the task priorities are in [the example](src/thread_border_router.zig).

```sh
zig build -Dexample=thread_border_router -Doptimize=ReleaseSmall \
  -Dwifi_ssid=EXAMPLE -Dwifi_password=EXAMPLE-PASSPHRASE
esptool --chip esp32c6 write-flash 0x0 bootloader.bin \
  0x8000 zig-out/firmware/thread_border_router_partitions.bin \
  0x10000 zig-out/firmware/esp32_c6_thread_border_router.bin
```

Use the C6 image-boot bootloader for the board. For a XIAO use the `xiao_esp32_c6_` firmware and
`-Dantenna=external` if using the U.FL connector. If repurposing flash with data at the settings
offset, erase the 20 KiB settings partition **once** with
`esptool --chip esp32c6 erase-region 0x1d0000 0x5000` for the default partition table.
Subsequent boots use the stored Thread dataset.

The station connects automatically. Thread waits up to ten seconds for the first association
attempt; if that one fails, the first association that succeeds can hold Thread up for a second or
two. The router forms a Thread network if it has no complete stored dataset and brings up IPv6 routing
as soon as the Wi-Fi link has a usable link-local address.
It advertises an on-link prefix when the LAN has no IPv6 router. The USB log shows the phase,
network name, mesh-local prefix, favored off-mesh routable (OMR) prefix and favored LAN prefix as
they change. Both router images route unicast IPv6 and provide SRP,
DNS-SD discovery, mDNS, upstream DNS and the Border Agent. The Wi-Fi
station starts DHCP for its IPv4 address and upstream DNS servers. Set the
vendor and product names in [the example](src/thread_border_router.zig).
Both images use the raw lwIP API. If you add sockets, budget their control
blocks separately and leave UDP port 53 free. A startup shortage or collision
leaves the router stopped until the next 250 ms retry. The DHCP integration
restores manual resolvers when a lease drops a server. When changing LANs,
drain old station input before bringing the netif back up.
Use the [module integration guide](../../../modules/thread-border-router/README.md)
when bringing your own backbone netif or starting the router from your application.

### USB bench

Build `-Dexample=bench_border_router -Doptimize=ReleaseSmall` with the same Wi-Fi options
and flash the matching app and `bench_border_router_partitions.bin`. The bench starts as a
router and provides OpenThread's CLI on USB Serial/JTAG. Send commands terminated by a newline and
wait for `Done` or an error before sending the next. Use `router stop` and `router start` to manage
Thread and routing together. Native `thread`, `ifconfig`, and `br enable/disable` commands go
behind the router's lifecycle and can leave its reported phase out of sync. Timed Wi-Fi commands
track the observed carrier transition to within a few tens of milliseconds in steady state.

| Command | Effect |
| --- | --- |
| `router status` | Phase, epochs, routes, NAT64 prefix, translator state and counters by cause, drops, delegated prefix, PD state, BBR role, listeners and multicast forwarding and refusal counters by direction |
| `router stop`, `router start` | Request graceful stop, or start once the router reaches `stopped` |
| `wifi disconnect [ms]`, `wifi connect [ms]` | Set station association intent. With a duration, reverse it that many milliseconds after the carrier reaches the requested state |
| `netif down`, `netif up` | Change the backbone's lwIP administrative state |
| `load <ms> <bytes>`, `load 0 0` | Start or stop IPv4 echo requests to the Wi-Fi gateway |
| `wifi sleep none`, `wifi sleep min`, `wifi sleep max` | Change how an idle station sleeps. The image starts with `min` |
| `counters wifi reset`, `counters wifi` | Reset or read the Wi-Fi echo, disconnect, RX drop and coexistence loss counters |
| `memory`, `stats` | Stack high-water mark, current and lowest free radio heap, radio faults and longest processing gap |
| `restart`, `loader` | Reboot the firmware or enter the C6 ROM USB loader |

The original `bench_openthread_wifi` image starts with Wi-Fi off and still uses `wifi on` and
`wifi off` to start and stop the Wi-Fi driver. Its CLI can set up a Thread-only loss control.

The following checks require a board and a second Thread node.

1. On a LAN with no other IPv6 router, use `router status`, `ipaddr` on the Thread peer, and
   `ip -6 addr` and `ip -6 route` on a LAN host to find the LAN and mesh OMR addresses. Check
   the PIO and RIO with `tcpdump -ni <lan-if> icmp6`. Ping the peer from the LAN with
   `ping -6 -I <lan-address> <peer-omr>` and the LAN host from the peer with `ping <lan-address>`.
   Repeat with a LAN router advertising its own IPv6 prefix. Use that prefix for the LAN address.
2. Run `wifi disconnect 3000` and `wifi disconnect 15000`, sampling `router status` for the grace
   phase and the long outage's new epoch. Check that the Thread peer stays attached. Run
   `netif down` and `netif up` to force a LAN reset, and `router stop` and `router start`
   to check withdrawal and readvertisement in the packet capture. Repeat both pings after recovery.
3. Check `restart` with `networkname`, `extpanid` and `channel` before and after reboot.
   After `loader`, use `esptool --chip esp32c6 --before no-reset read-mac` to check the ROM port.
4. Use `counters wifi reset`, `load 20 64` for light traffic or `load 1 1400` for high load,
   and `counters wifi` after the run. Measure Thread loss with the bench CLI's `ping` or a peer
   pinging back, including fragmented packets, and compare with the original bench with Wi-Fi off.
   Check `memory` during a reassociation and `stats` under load against the 100 ms processing limit.
   The [routing design](../../../docs/design/thread-border-router.md#loss-while-wi-fi-is-active)
   gives the loss targets, sample sizes and sleepy-child checks.

## Verify standalone 802.15.4 image identity

From this directory, check that a committed change leaves the standalone 802.15.4
images byte-identical to its parent:

```sh
zig build test-standalone-154-identity -Dstandalone_identity_base=HEAD~1
```

The checked images are the ReleaseSmall images of every example marked
`portable_ieee802154` or `legacy_ieee802154` in `build.zig`, on each board target
it is built for, and the HP images of `selftest_lp_ieee802154` and
`selftest_lp_ieee802154_pmu`. Images with a coexistence set are left out, since
coexistence changes them on purpose. With `-Dexample`, only the matching
examples are checked.

Supply a commit, branch or tag as `-Dstandalone_identity_base`. The check builds
that revision and `HEAD` in a scratch worktree, compares loadable ELF bytes and
flash payloads, and verifies and accounts for the ELF-derived flash fields. An
image that either revision does not build fails the check.

## How to flash the image onto the device

The commands use [esptool](https://github.com/espressif/esptool) v5 (`pip install esptool`).
Its default `--before default-reset` enters download mode and `--after hard-reset` starts the
image when it is done.

- esp image

```sh
esptool --chip esp32c3 --baud 460800 write-flash \
        0x0 bootloader.bin 0x8000 partition_table.bin 0x10000 zig-out/firmware/esp32_c3_blinky.bin
```
NOTE: you have to provide a [bootloader](https://docs.espressif.com/projects/esp-idf/en/stable/esp32c3/api-guides/bootloader.html) and a [partition table](https://docs.espressif.com/projects/esp-idf/en/stable/esp32c3/api-guides/partition-tables.html).

The build packages esp images for the factory app slot of ESP-IDF's single-app partition
table (`partitions_singleapp.csv`) and fails an image that does not fit it. Some images do
not fit that slot, for example Debug builds of the Wi-Fi and BLE coexistence self-tests.
With a partition table whose app slot is larger, pass the slot size in decimal bytes, here
2 MiB:

```sh
zig build -Dexample=selftest_coex_wifi_ble -Dapp_partition_size=2097152
```

The build still fails an image that does not fit the slot you give.

- [direct boot image](https://github.com/espressif/esp32c3-direct-boot-example)

```sh
esptool --chip esp32c3 --baud 460800 write-flash 0x0 \
    zig-out/firmware/esp32_c3_direct_boot_blinky.bin
```

- flashless image

```sh
esptool --chip esp32c3 --baud 460800 --no-stub load-ram zig-out/firmware/esp32_c3_flashless_blinky.bin
```

For the esp32c6, and for the XIAO ESP32C6 board example, the commands are the same with
`--chip esp32c6` and the matching firmware name, for example:

```sh
esptool --chip esp32c6 --baud 460800 write-flash 0x0 \
    zig-out/firmware/esp32_c6_direct_boot_blinky.bin
```

On the esp32c6, esptool's hard reset is an RTS pulse on the USB Serial/JTAG port: a core reset
that does not re-sample the strapping pins, and the port stays connected. If an esp32c6
application stays silent after flashing, press the board's reset (EN) button or power-cycle it.
esptool does not offer its `--after watchdog-reset` on the esp32c6, because its
[troubleshooting guide](https://docs.espressif.com/projects/esptool/en/latest/esp32c6/troubleshooting.html#watchdog-reset-limitations)
says that reset can freeze the chip until a power cycle. Where nobody can reach the board,
`scripts/esp32c6_watchdog_boot.py` does that RTC watchdog chip reset anyway. The port should
re-enumerate. If it does not come back and the application keeps USB Serial/JTAG on, the chip
may have frozen; power-cycle it:

```sh
python scripts/esp32c6_watchdog_boot.py COM12
```

The script enters download mode first; pass `--before no-reset` if the chip is already in it,
for example after `esptool --chip esp32c6 --after no-reset write-flash ...`.

### Board checks for Thread services

Use the bench image with a Thread peer and a host on the same Wi-Fi LAN.

- On the bench, use `srp server state`, `srp server service`, `ba state`,
  `ba port`, `mdns state`, `dns server upstream` and `router status`.
  Use `memory` through association, service registration and commissioning to
  observe the main stack and radio heap watermarks.
- On the Thread peer, configure an SRP host and service, then use
  `srp client service` to confirm registration. On the LAN run
  `avahi-browse -rt _meshcop._udp` and browse the registered service type.
  Verify the `xp` TXT value against the bench's `extpanid`.
- Publish a LAN service with `avahi-publish-service lan-test _test._udp 4242`.
  On the Thread peer run `dns browse _test._udp.default.service.arpa.`,
  `dns service lan-test _test._udp.default.service.arpa.`, and
  `dns resolve example.com.` using the border router as its DNS server.
- Use `tcpdump -ni <lan-interface> udp port 5353` during `router stop` to
  observe zero-TTL goodbyes. Use `router start` to verify rediscovery.
  Rejoin any UDP multicast groups. Check the old ephemeral key is inactive
  before enabling a new one and browsing `_meshcop-e._udp`.
  Take Wi-Fi away for less and then more than ten seconds and run
  `router status` while a Thread peer continues pinging another Thread node.
- Use a Matter commissioner to run
  `chip-tool pairing code-thread <node-id> hex:<dataset> <setup-code>`
  against a Matter-over-Thread accessory and verify a functional command
  such as `chip-tool onoff read on-off <node-id> <endpoint>`.


To check a live DHCP restart, send `netif down` and `netif up` in succession while
carrier stays up. On the access point run `tcpdump -ni <lan-interface> 'udp port 67 or 68'`
and check for a fresh DHCP discovery and lease. Repeat with a brief carrier-only
outage using `wifi disconnect 1000` and check that lwIP revalidates the lease. On an
IPv4 LAN run `tcpdump -ni <lan-interface> 'ip and udp port 5353'` during an mDNS browse
and use the bench `memory` command to observe the lowest free radio heap through reassociation.

### IPv4 and prefix delegation on the C6

Both border router images enable NAT64 and DHCPv6 prefix delegation.
Use `-Dnat64=false` or `-Dprefix_delegation=false` to omit either feature.
Reserve port 546 for DHCPv6 and IPv4 ports and echo identifiers 49152–65535
for NAT64. See the [integration guide](../../../modules/thread-border-router/README.md#ipv4-hosts-and-delegated-prefixes)
for DNS client settings.

On the bench, use `router status` after Wi-Fi gets its address. The NAT64
prefix comes from Thread Network Data. `local=true` means this translator
serves it. The PD line shows a delegated prefix only when it is the favored
OMR prefix published in Network Data. Both lines show `prefix=none` after
`router stop`. On a Thread
peer run `netdata show`, then `dns resolve <A-only-name>` through the router
with NAT64 allowed. Run `ping <synthesized-address>`, `udp open` and
`udp send <synthesized-address> 7777 hello` against an IPv4 echo server.
On the LAN use `tcpdump -ni <interface> 'icmp or udp port 7777 or udp port 547'`
to check the Wi-Fi source address and DHCPv6 exchanges. Compare
`router status` and the peer's `ipaddr` during delegation, renewal and withdrawal.

The images run the Wi-Fi hot path from flash. The RAM this frees holds the
state of the translator, and the radio heap keeps its size. Check `memory`
and `stats` before and after `load 10 1200`, concurrent peer traffic,
`wifi disconnect 3000` and `wifi disconnect 15000`. Stop load with `load 0 0`.
Record the lowest free heap and untouched stack during reassociation. The main stack and lwIP radio
heap reserve are each 12 KiB. OpenThread services have 48 KiB.

### Multicast on the Thread border router

Both `thread_border_router` and `bench_border_router` forward IPv6 multicast
by default. Build with `-Dmulticast_forwarding=false` to omit forwarding.
Configure the access point to deliver joined multicast MACs. On a snooping LAN,
enable a querier with MLDv1 report support or configure flooding.

1. Run `ipmaddr add ff05::ed` on a Thread peer with listener registration.
   On the bench, wait for `router status` to show a primary and a listener.
2. On Linux, substitute the LAN interface for eth0 and run
   `sudo tcpdump -ni eth0 'icmp6 or dst ff05::ed or udp port 61631'`.
   Send `ping -6 -I eth0 -t 8 ff05::ed` from a host with a routable source.
   Look for listener reports, replies and a rising inbound count.
3. Join the group on the host and send `ping ff05::ed` from the Thread peer
   using a routable source. Compare the outbound count and captured packets.
   Repeat with two routers and a sleepy peer. Stop the primary with
   `router stop` and watch the other router take over. Compare sequence
   numbers on both links during failover. Expect one crossing and one hop
   decrement per eligible packet, with no loop on reflection. Check that
   neither direction crosses while both report no primary. Repeat with
   `-Dmulticast_forwarding=false` on both routers and verify no crossings.
4. During sustained traffic, run `wifi disconnect 3000` and
   `wifi disconnect 15000`. Check `router status`, `memory` and `stats`
   for recovery, refusals, heap low water and stack margins. Use a radio
   sniffer to measure airtime and compare concurrent unicast loss.
