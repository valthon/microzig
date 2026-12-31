# Thread border router (design)

Covers: modules/thread-border-router/, modules/openthread/, examples/espressif/esp/src/lwip/, examples/espressif/esp/src/thread_border_router.zig, examples/espressif/esp/src/bench_openthread_wifi.zig

Status: design for [#182](https://github.com/valthon/microzig/issues/182). The measurement image
exists. The module and the example are added by the [steps](#steps) below.

## Purpose

Link a Thread network to an IP network ("the backbone") on one ESP32-C6: Thread on the chip's
802.15.4 radio, Wi-Fi station as the backbone. Phones and controllers on the LAN reach Thread devices
over IPv6 and find their services, and Thread devices reach the LAN and IPv4-only hosts.

`modules/thread-border-router` joins `modules/openthread` to lwIP and names no chip: the backbone is
any Ethernet-like lwIP netif, the Thread side any radio that `openthread.Node` accepts. The ESP32-C6
example is its first user.

Out of scope: an 802.15.4 co-processor on a second chip as the Thread radio, Thread over the backbone
link (TREL), a web interface, a Wi-Fi access point as the backbone.

## Decisions

### 1. OpenThread's own services

| | OpenThread core | Separate components |
| --- | --- | --- |
| Routing prefixes, router advertisements | routing manager | none exists for lwIP |
| Service registry and its LAN side | SRP server with advertising proxy | lwIP's mDNS responder has a fixed service table and no proxy |
| Finding LAN services from Thread | DNS-SD server with discovery proxy | a second mDNS client |
| mDNS | in the core, needs only sockets from the platform | lwIP's responder, or another library |
| NAT64 | translator with port translation | lwIP 2.2.1 has no IPv4 address translation |
| Prefix delegation | DHCPv6 client in the core | lwIP has no prefix delegation |

The core's versions share one state machine for "backbone up" and "backbone down", so nothing in this
tree mirrors service lists. ESP-IDF keeps the same split, except that its mDNS is a separate component
with a fixed service count; ESPHome had to raise that count.

### 2. Thread is an lwIP netif, and lwIP forwards

| | Thread as an lwIP netif | Pass packets between OpenThread and the backbone netif |
| --- | --- | --- |
| Hop limit, "packet too big", "no route" | lwIP's forwarding | written again here |
| Commissioner, DNS and backbone sockets | OpenThread hands them to platform UDP, which needs the Thread addresses in the host's stack | the same sockets, with a second path for datagrams to Thread addresses |
| Application on the border router | uses lwIP for both networks | must pick a stack for each network |

ESP-IDF and OpenThread's POSIX platform both do the first.

lwIP lacks five things for this, and the module supplies each without a change to lwIP's sources:

| Gap in lwIP 2.2.1 | Consequence | Supplied by |
| --- | --- | --- |
| It ignores route information options | networks behind other border routers are unreachable | `LWIP_HOOK_IP6_ROUTE` and `LWIP_HOOK_ND6_GET_GW` read the route table ([routes](#9-routes)) |
| Its neighbour advertisements never set the Router flag | RFC 4861 §7.2.5: a host that sees the flag clear stops using the sender as a router | the backbone netif's output wrapper sets the flag, and corrects the checksum, while the phase is `routing` or `grace` |
| It does not see the router advertisements that this node sends | no address or on-link prefix for the prefix this node advertises | the module gives the backbone netif a copy of each one |
| It has no address translation for IPv4 | NAT64 needs an address of its own | decision 3 |
| It accepts a packet for any of its addresses on any netif | the LAN could reach services that the application bound to a mesh-local address, and send as the border router itself | the backbone filter below |

**The backbone filter.** `LWIP_HOOK_IP6_INPUT` sees every IPv6 packet before lwIP does. On the backbone
netif it drops a packet

- shorter than an IPv6 header;
- whose source is an address of the Thread netif, or mesh-local;
- whose destination is mesh-local;
- whose source lies in another on-mesh prefix, unless the destination is one of the backbone netif's own
  addresses. A mesh node can reach the border router's LAN address through a second border router.

The hook reads the prefixes from the route table, which never drops them ([routes](#9-routes)).

**Who answers what.** `start` turns on OpenThread's receive filter, which keeps datagrams for its own
sockets from lwIP, and sets its echo mode to answer for RLOCs and ALOCs only. lwIP answers echo
requests to every other address. Without the filter each such packet would be handled twice.

### 3. NAT64 shares the Wi-Fi address by port range

The translator runs with port translation on the backbone's one IPv4 address, as a /32. It
takes ports 49152 to 65535 (`nat64_translator.hpp:kMinTranslationPort`). lwIP's ephemeral UDP and TCP
ports move to 32768 to 49151, so the destination port alone says whose an IPv4 packet is, and the choice
needs no lookup in OpenThread. Echo replies are told apart by identifier in the same way. An
application must not bind an IPv4 port in the translator's range, nor use an echo identifier in it.

lwIP defines the range's start, end and rounding together, so `lwipopts.h` sets all three for UDP and for
TCP: `*_LOCAL_PORT_RANGE_START` 0x8000, `*_END` 0xbfff and `*_ENSURE_LOCAL_PORT_RANGE(port)`
`(((port) & 0x3fff) + 0x8000)`. The stock rounding would leave the range.

`LWIP_HOOK_IP4_INPUT` runs before lwIP has checked anything. It takes a packet only if it came in on the
backbone, the header is whole and its checksum right, the destination is the backbone's own address, the
protocol is UDP, TCP or an ICMP echo reply, and the port or identifier is in the translator's range. It
cuts the packet to its total length first, since OpenThread refuses Ethernet's padding. Every other
packet stays lwIP's. A fragment does too: a later one has no port, so a fragmented IPv4 datagram does not
cross NAT64. It is lost, as is an answer to a translated flow that arrives as an ICMP error.

mDNS is told the backbone's IPv6 addresses only. OpenThread takes the border agent's ports from the
translator's range, so a commissioner that picked an IPv4 address from the announcement would fail.
mDNS itself still runs over both IP versions.

If the backbone announces a NAT64 prefix of its own, the routing manager prefers it.

### 4. One task owns OpenThread

[openthread.md](openthread.md) decision 4 holds: one task makes every `ot*` call. lwIP runs in its own
task and in others under its core lock. So:

- The OpenThread task calls lwIP with the core lock held, and calls OpenThread without it.
- An lwIP callback never calls OpenThread. It puts work in the inbox and wakes the task.

No code path holds one side while it waits for the other. ESP-IDF guards OpenThread with a second lock,
which its lwIP callbacks take; ESPHome moved start and stop to the OpenThread task to avoid the
resulting aborts.

### 5. Off unless asked for

`modules/openthread` gains the build option `border_router`, which sets OpenThread's options; the
module requires it. Features can be turned off one at a time, for memory: `nat64`, `prefix_delegation`,
`discovery_proxy`, `multicast_forwarding`. All default to on, as in ESP-IDF. An image that uses neither
module is unchanged.

### 6. lwIP options

| Option | Value | For |
| --- | --- | --- |
| `LWIP_IPV6_FORWARD` | 1 | decision 2 |
| `LWIP_IPV6_NUM_ADDRESSES` | 12, as in ESP-IDF | the Thread netif's addresses |
| `LWIP_MULTICAST_PING` | 1, as in ESP-IDF | an echo request to a group of the mesh is answered; it holds for IPv4 too |
| `LWIP_RAW` | 1 | neighbour discovery |
| `LWIP_HOOK_FILENAME` | the module's header | the four hooks |
| `LWIP_NETIF_EXT_STATUS_CALLBACK` | 1 | link and address events |
| `LWIP_NETIF_LOOPBACK`, `LWIP_MULTICAST_TX_OPTIONS` | 1 | mDNS hears its own multicasts, with `UDP_FLAGS_MULTICAST_LOOP` on its control blocks |
| local port ranges | decision 3 | NAT64 |
| `LWIP_MDNS_RESPONDER` | 0 | port 5353 belongs to OpenThread's mDNS |

The module checks them at compile time.

## Code map

Files in `modules/thread-border-router/`:

- `src/root.zig:Border_Router`: lifecycle, phases, `process`.
- `src/thread_netif.zig`: the Thread netif: addresses, groups, packets in both directions.
- `src/infra.zig`: `otPlatInfraIf*`: neighbour discovery messages, DHCPv6 client socket.
- `src/udp.zig`, `src/mdns.zig`: `otPlatUdp*` and `otPlatMdns*` over lwIP's raw UDP.
- `src/dns_upstream.zig`: `otPlatDns*UpstreamQuery`, to the DNS server that DHCP gave.
- `src/nat64.zig`: IPv4 packets to and from the translator.
- `src/routes.zig`: the route table and the two lwIP hooks.
- `src/inbox.zig`: work from lwIP to the OpenThread task.

## Invariants

- **One terminal per packet.** Each packet is forwarded, delivered, or dropped and counted by cause.
- **Bounded inbox.** The inbox holds a fixed number of packets and a separate fixed number of state
  changes. A full packet queue drops the packet. State changes are flags and never drop.
- **No link-local or mesh-local traffic across.** A packet with a link-local source or destination, or a
  mesh-local one, is never forwarded in either direction. The backbone filter and lwIP's zone check stop
  it on the way in, `Ip6::PassToHost` and the output wrapper on the way out.
- **No spoofing into the mesh.** The backbone filter drops sources that belong to the mesh. It must,
  since OpenThread lets the border router's own addresses pass. Every packet from lwIP enters OpenThread
  as host-untrusted, the application's own too, as on POSIX, so nothing has to tell them apart.
- **Neighbour discovery is checked.** Only messages with hop limit 255, a valid checksum (RFC 4861 §6.1,
  §7.1) and a link-local source (`infra_if.h`) reach OpenThread. The sent ones have all three.
- **The Thread netif is never the default netif.**
- **Addresses have one owner.** OpenThread's address callback alone changes the Thread netif's
  addresses. The callback is removed before OpenThread is stopped.
- **Thread outlives the backbone.** Loss of the backbone stops no Thread function.
- **Goodbye before silence.** A requested stop withdraws what this node advertised before it takes down
  the link that carries the withdrawal.
- **Bounded memory.** Packets of the mesh use OpenThread's fixed buffer pool, never the heap that Wi-Fi
  allocates from. A flood on either side costs packets, not the other radio's memory.

## Loss while Wi-Fi is active

One radio serves both networks. While the station is connected, the arbiter keeps 802.15.4 reception
closed for more than half of each 102.4 ms period
([coexistence](esp-ieee802154-coex.md#fair-time-sharing-with-a-connected-station), Rule 2). What that
means for each kind of traffic follows from the sender's retries
([OpenThread on the C6](esp-openthread.md#12-coexistence-on-the-c6)):

- **Acknowledged unicast from an OpenThread node.** Up to 16 attempts with random waits between them. A
  simulation of those waits against the closed part (OpenThread's `mac.h` defaults, longest frame,
  closed for up to 61 ms) leaves no measurable loss.
- **Acknowledged unicast from a sender with the IEEE default of 4 close attempts.** A third to a half of
  the frames can be lost; they recover above the MAC.
- **Broadcast to the C6.** No retry: more than half are lost. It matters for what only a neighbouring
  router sends: route advertisements and multicast data. A child sends multicasts to its parent as
  unicast. A router that has not heard its neighbour for 100 s asks it by unicast before it drops the
  link (`mle_ftd.cpp:HandleTimeTick`).

**Acceptable loss.** With Wi-Fi idle and under light load, measured against the same nodes with Wi-Fi
off in the same run:

| Traffic | Limit | Reason |
| --- | --- | --- |
| Echo to and from a neighbouring router and a child, one frame and fragmented | at most 1 % lost | the slot explains none; more points at a defect |
| The same while Wi-Fi is saturated | at most 5 % lost | an application protocol that sends a message five times then rarely loses one |
| Broadcasts received by the C6 | no more lost than the closed share of the period plus 5 percentage points | the slot explains the share, the margin covers frames cut at its edges |
| Links to neighbouring routers and children, partitions | none lost | recovery must stay below the level that applications see |
| Sleepy child, polling or CSL | stays attached; at most 1 % of downlink messages lost | parents repeat a frame over four polls or windows |
| Attaching a child | at most twice the time without Wi-Fi, at the median | the first request is a broadcast, which it repeats |
| Wi-Fi echo to the gateway | at most 1 % lost | [the coexistence doc's bound](esp-ieee802154-coex.md#wi-fi-echo-loss-against-a-wi-fi-only-control) |

A limit is judged on enough messages that one loss is well below it: at least 500 for 1 %.

**Which parent a child chooses.** A child asks for a parent with one broadcast a round, and the C6 hears
fewer than half of them while the station is connected. A child in reach of another router therefore
often joins that one, and reaches the border router through the mesh. Where the C6 is the only router
the child asks again, which costs a few seconds at most. ESP-IDF has the same split of the radio, with
normal 802.15.4 reception at the lowest priority, and recommends a second chip for a product
(`coexist.rst`, `ot_br/README.md`). Ours keeps the single chip usable and leaves the second chip as
remedy 3.

`bench_openthread_wifi` is the image to measure them with: it has OpenThread's command line for the
echo requests and counts what the arbiter took. If a limit is missed, these are the remedies, in order
of cost:

1. Raise the reception's priority once a frame has started, so that the arbiter does not cut it.
2. [Wi-Fi modem sleep](esp-radio.md), so that an idle station gives its slot back. The default
   with both radios is `.min`. The comparison bench selects `.none`.
3. A second chip as the Thread radio.

## Design tables

### 1. Phases

`Border_Router.phase`, written only by the OpenThread task.

| Phase | Thread | Backbone | Entered by | Left by |
| --- | --- | --- | --- | --- |
| `stopped` | off | not used | `init`, end of `stopping` | `start` |
| `thread_only` | running | none yet, or lost longer than the grace time | `start`; grace time over | backbone ready; `stop` |
| `routing` | running | link up with a link-local address | backbone ready | backbone lost; `stop` |
| `grace` | running | lost, for less than the grace time | backbone lost | backbone ready, on the same netif; grace time over; `stop` |
| `stopping` | finishing | in use for the withdrawal, if the link is up | `stop` | the last step of "Stop, in order" |

OpenThread sees the backbone as running in `routing` and `grace`. In `grace` its packets to the
backbone are dropped at the closed link. It exists because the core drops its SRP registry's LAN side,
its prefixes and its NAT64 mappings when told of a loss, and an access point's restart of the group
key or a roam would do that each time.

**Start, in order.** Call `otBorderRoutingInit` with the backbone netif's index, as not running: every
other call of its API needs it, and repeating it does nothing. Enable the receive filter and set the
echo mode. Set the callbacks for packets, addresses and state. Enable the SRP server's automatic mode
(`otSrpServerSetAutoEnableMode`), which ties it to border routing, then NAT64, prefix delegation and
the border agent. Enable border routing (`otBorderRoutingSetEnabled`), which is off by default and
waits for the backbone. Enable IPv6 and Thread.

**Entering `routing` from `thread_only`.** Join the all-routers group ff02::2 on the backbone, or lwIP
drops router solicitations. Then report the backbone as running with `otPlatInfraIfStateChanged`. Then
report every backbone address to mDNS, IPv6 ones only (decision 3). The module keeps the backbone
netif's index and no socket bound to an address, so nothing has to be created anew when the backbone
returns.

**Leaving for `thread_only`.** Report the backbone as not running, and leave the group.

### 2. Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase`, deadlines | OpenThread task | OpenThread task | none |
| `advertise_router` (set in `routing` and `grace`) | OpenThread task | backbone output wrapper, on any task | atomic |
| inbox packets and their running number | lwIP callbacks, under the core lock | OpenThread task | the inbox's critical section |
| inbox state flags (link, IPv4 address, IPv6 addresses, stop), each with its place in the queue | lwIP callbacks, `stop` | OpenThread task | the inbox's critical section; cleared before the state they announce is read |
| route table | OpenThread task | lwIP hooks | lwIP's core lock |
| Thread netif's addresses and groups | OpenThread task | lwIP | lwIP's core lock |
| UDP and raw control blocks | OpenThread task | lwIP | lwIP's core lock |
| packet from a UDP callback or taken by the IPv4 hook | lwIP until queued, then the OpenThread task, which frees it | OpenThread task | ownership passes with the queue entry; a full queue frees it at once |
| packet seen by the raw callback or given to `output_ip6` | lwIP's caller keeps it and frees it | OpenThread task reads a copy, made in the callback, and frees that | the callback never frees or changes the original |
| OpenThread message | OpenThread task, start to end | | none |

A copy is made at each crossing: lwIP buffers are never handed to OpenThread, nor its messages to lwIP.

### 3. Events × phases

| Event | `stopped` | `thread_only` | `routing` | `grace` | `stopping` |
| --- | --- | --- | --- | --- | --- |
| backbone up with a link-local address | note | `routing` | none | `routing`; `otPlatMdnsHandleHostAddressRemoveAll`, then report every address, so that no old one stays | none |
| backbone down | note | none | `grace`, arm its deadline | none | skip the wait for goodbyes |
| grace time over | impossible | impossible | impossible | tell OpenThread; `thread_only` | impossible |
| IPv4 address changed | note | note; applied on `routing` | give the translator the new address, which ends its mappings | the same | ignore |
| IPv4 address lost | note | `otNat64ClearIp4Cidr` | the same | the same | ignore |
| IPv6 address changed | note | note | report to mDNS | note; reported on return | ignore |
| neighbour discovery message | drop | drop | to OpenThread, then compare the routes | the same: one can be queued before the link's flag is read | drop |
| packet from lwIP for the mesh | drop | to OpenThread | to OpenThread | to OpenThread | drop |
| packet from OpenThread for the host | impossible | to lwIP | to lwIP | to lwIP | to lwIP |
| datagram for an OpenThread UDP or mDNS socket | impossible | to OpenThread | to OpenThread | to OpenThread | drop |
| OpenThread address added or removed | impossible | change the netif | the same | the same | the same, until the callback is removed |
| network data or an own address changed (`otSetStateChangedCallback`), or the route check is due | impossible | compare the routes | the same | the same | ignore |
| `Node` calls `fatal` | the application's hook; it does not return | the same | the same | the same | the same |

**Latched work.** Each state flag carries a place in the packet queue: the number of packets queued up
to the moment it was set, taken in the same critical section that queues a packet. The task handles
packets in the old phase until it has reached the place of the earliest flag, then applies that flag,
and judges every later packet by the new phase. A flag that is set again before it was applied keeps its
first place, because the task reads the state itself and not the event. The flag for a lost link is its
own, apart from the one for a changed state: the task goes from `routing` to `grace` at its place even
if the link is already back, and then applies the state it reads. So a short loss is not missed, and the
addresses are reported again after it. The packets keep their order with the changes, the router
solicitation that follows a link's return is not lost, and traffic that keeps the inbox full holds a
change or a `stop` back by one inbox at most.

**A reset without `stop`.** The dataset, the router role, frame counters and the advertised on-link
prefixes are in the settings store, so the node returns under the same addresses. The neighbours see a
router that was silent for a few seconds. Services register again when the SRP server is back.

### 4. Entry points × phases

| Call | `stopped` | `thread_only` | `routing` | `grace` | `stopping` |
| --- | --- | --- | --- | --- | --- |
| `init` | once | `Busy` | `Busy` | `Busy` | `Busy` |
| `start` | run | `Busy` | `Busy` | `Busy` | `Busy` |
| `stop`, from any task | none | request | request | request | none |
| `process` | run | run | run | run | run |
| `deinit` | run | `Busy` | `Busy` | `Busy` | `Busy` |
| `ot*` calls by the application | on the OpenThread task only | the same | the same | the same | only reads |

The application reports nothing about the link: the module follows the netif through lwIP's extended
status callback. The application still owns Wi-Fi and sets the netif's link state. It starts the Wi-Fi
driver before `start`: the driver's first start keeps the OpenThread task from running for most of a
second, far beyond the gap in table 5. Later connects and disconnects do not.

**Stop, in order.** With the backbone link down, steps 1 and 2 still run but nothing is waited for.

1. Disable border routing. The core sends its last advertisement, which withdraws its prefixes and routes,
   and disables the SRP server, which takes the mesh's services out of mDNS. Disable the border agent,
   whose own service goes the same way.
2. Wait the goodbye time. mDNS repeats a goodbye after 1 s and reports no completion; the wait covers
   the first two.
3. Detach from the mesh with notice (`otThreadDetachGracefully`), until its callback.
4. Report the backbone as not running. mDNS and DHCPv6 close their sockets, and the next `start` can
   report it as running again. Leave ff02::2.
5. Remove the address callback. Disable Thread and IPv6. OpenThread forgets its upstream queries
   without cancelling them, so the module closes their control blocks itself and completes none of them.
6. Empty the route table and clear lwIP's destination cache under one hold of the core lock. From then
   on lwIP alone routes the application's traffic. Take down the Thread netif, close the control blocks
   that are left, free the inbox.

A service that the application itself registers with mDNS is the application's to unregister before
`stop`.

### 5. Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Grace time | 10 s | design choice: longer than a reassociation, far shorter than the lifetime of the routes that hosts hold | `grace` |
| Goodbye time | 1.5 s | mDNS announces a removal at 0, 1 and 3 s (`mdns.cpp:UpdateStateAfterAnswer`) | step 2 of a stop |
| Detach with notice | 1 s at most | `mle.hpp:Detacher::kTimeout` | step 3 of a stop |
| Route check | 5 s, and after each neighbour discovery message | design choice: OpenThread reports no change of its prefix table, and drops a silent router on its own timers | [routes](#9-routes) |
| Gap between `process` calls | 100 ms at most | [openthread.md](openthread.md#5-timing-budget), a child's wait for polled data | the task's priority against lwIP and Wi-Fi |
| Upstream DNS query | answered or cancelled by OpenThread's timer | `OPENTHREAD_CONFIG_DNSSD_QUERY_TIMEOUT` | `dns_upstream.zig` |
| Timed 802.15.4 operations beside Wi-Fi | enhanced C6 at 160 MHz in ReleaseSmall | [esp-openthread.md](esp-openthread.md), proposal 6 | `Node.init` requires timed TX and receive windows |

### 6. Memory budget

RAM is the tight resource. The coexistence layout keeps the image's constants in RAM, because radio code
runs while the flash cache is off. OpenThread's and Mbed TLS's constants are the exception: no radio
interrupt uses them, so the linker script leaves them in flash.

Costs on top of a full Thread node with a Wi-Fi station, from a trial build:

| Part | RAM | Choice |
| --- | --- | --- |
| Message buffers | 128 bytes each | 100, against 44 in a node and OpenThread's 256 for a border router. A full-size packet takes about eleven |
| Address cache | about 35 bytes an entry | 64 entries; OpenThread's default for a border router is 256 |
| NAT64 | about 200 bytes a mapping | 32 mappings; OpenThread's default is 254 |
| Routing manager, SRP, DNS-SD, mDNS, border agent | a few KiB of static state, the rest on the heap | the heap grows with the services on the LAN and the mesh |

The example has no command line's output buffer and a smaller main stack than the measurement image.
Together those cover the static growth. The heap must keep room for a Wi-Fi reconnection at any time:
OpenThread's share of it is capped, and an allocation past the cap fails as `NO_BUFS`, which OpenThread
handles.

The image is larger than 1 MB, so the example has its own partition table. It fits a 4 MB flash.

### 7. Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| RFC 4861 §6.1, §7.1 | hop limit 255 and a valid checksum on received messages | each rule broken in turn |
| RFC 4861 §7.2.4 | the Router flag is set in every neighbour advertisement of a router | solicited and unsolicited, checksum checked; clear outside `routing` and `grace` |
| RFC 4191 §3.1 | route choice by longest prefix, then preference | overlapping prefixes from two routers; a withdrawn one |
| RFC 4007 §9 | no forwarding out of a zone | link-local and mesh-local, as source and destination, both ways |
| RFC 8200 §5 | a packet over the Thread link's 1280 bytes gets "packet too big" | UDP of 1280 and 1281 bytes |
| RFC 6146 §3.5 | a binding is not shared between two flows | two Thread nodes with the same source port |
| RFC 791 §3.1 | NAT64 input takes only whole, valid packets for this host | an acknowledgment padded to Ethernet's minimum; a broadcast; a wrong checksum; first and later fragments |
| RFC 4861 §6.2.6 | a router solicitation is answered | one on the LAN |
| RFC 6762 §11 | mDNS answers only peers on the link | a query from off the link |

### 8. Consumer trace

| OpenThread call or callback | lwIP | Notes |
| --- | --- | --- |
| `otIp6SetReceiveCallback` | a new packet buffer to the Thread netif's input | fails to a counted drop when lwIP has no buffer |
| `otIp6Send` | the Thread netif's `output_ip6`, through the inbox | always host-untrusted |
| `otIp6SetReceiveFilterEnabled`, `otIcmp6SetEchoMode` | none | on; `RLOC_ALOC_ONLY` (decision 2) |
| `otIp6SetAddressCallback` | `netif_add_ip6_address`, state preferred or deprecated | an address past the last slot is dropped and counted |
| `otPlatInfraIfSendIcmp6Nd` | raw control block bound to the backbone netif | adds the checksum |
| `otPlatInfraIfRecvIcmp6Nd` | the same block's receive callback, through the inbox | the callback leaves the packet to lwIP |
| `otPlatGetInfraIfLinkLayerAddress` | the backbone netif's MAC address | the default fails, and advertisements would lack it |
| `otPlatInfraIfDhcp6PdClientSetListeningEnabled`, `...Send`, `...HandleReceived` | a UDP control block on port 546, bound to the backbone netif | opened and closed by OpenThread's call |
| `otPlatInfraIfHasAddress` | the backbone netif's addresses | under the core lock |
| `otPlatInfraIfDiscoverNat64Prefix` | none | NOT_IMPLEMENTED: the core then relies on router advertisements |
| `otPlatUdpSocket`, `...Close`, `...Bind`, `...Connect`, `...Send` | one UDP control block a socket | sockets of the mesh itself never come here |
| `otPlatUdpBindToNetif`, `...JoinMulticastGroup`, `...LeaveMulticastGroup` | `udp_bind_netif`; the group on the backbone or the Thread netif | a received message has `mIsHostInterface` set if it came over the backbone, which OpenThread matches sockets by |
| `otPlatMdnsSetListeningEnabled`, `...SendMulticast`, `...SendUnicast`, `otPlatMdnsHandleReceive` | a UDP control block on port 5353 for each IP version, bound to the backbone netif | joins ff02::fb and 224.0.0.251 when enabled; multicasts come back to the sender, as the core expects |
| `otPlatMdnsHandleHostAddressEvent`, `...RemoveAll` | the backbone netif's address events | every IPv6 address is reported once listening is enabled; `RemoveAll` first after a `grace` |
| `otPlatDnsIsUpstreamQueryAvailable` | lwIP's DNS server list | false with no server |
| `otPlatDnsStartUpstreamQuery`, `...Cancel...`, `...Done` | one UDP control block a query, a fixed number of them | a random source port and transaction; every started query is completed once, a cancelled or refused one without a response, except those open at a stop |
| `otNat64SetReceiveIp4Callback`, `otNat64Send` | `ip4_output_if` and `LWIP_HOOK_IP4_INPUT` | decision 3 |

### 9. Routes

The route table has a fixed size. An entry is a prefix, a preference, and where it leads: the mesh, the
backbone link itself, or a next hop on the backbone. The hooks search by longest prefix, then preference.
For an entry on the backbone link the next hop is the destination itself. Without a match lwIP decides.
Once a packet goes to the backbone, lwIP asks for a next hop only if the destination is outside the
prefixes that it holds as on-link there. A more specific route to a router on the backbone, for a part
of such a prefix, is therefore not followed, as in ESP-IDF's lwIP. With an empty table the hooks give no
answer, and the backbone filter keeps only its checks that need no prefix. lwIP asks the hook that picks
the netif before it looks for its own addresses, so that hook gives no answer for the loopback address
or an address of this host: ::/0 would send those packets out. The entries come from:

| Source | Leads to | Note |
| --- | --- | --- |
| on-mesh prefixes in the network data, and the mesh-local prefix | the mesh | wins over any other entry for the same prefix: another border router of this mesh advertises it on the backbone too |
| on-link prefixes that OpenThread found or advertises itself (`otBorderRoutingGetNextPrefixTableEntry`, `otBorderRoutingGetFavoredOnLinkPrefix`) | the backbone link | the hook that picks the netif runs before lwIP looks at its own on-link prefixes, so a shorter route must not win |
| route prefixes that routers on the backbone advertise (the same iterator) | that router's link-local address | the core removes a router that no longer answers. ::/0 is included: lwIP can pick any router whose advertisement it has just seen, even one that offers no default route |
| external routes of other border routers in the network data | the mesh | in `routing` and `grace` without ::/0 and fc00::/7, which each border router publishes for its own backbone: they would draw this node's LAN traffic into the mesh |

The task builds the new table aside and compares it. On a difference it installs the table and calls
`nd6_clear_destination_cache`, both under one hold of the core lock, since lwIP asks the hooks only for a destination that it has not cached. Entries of the mesh's
own prefixes come first and are never dropped, since the backbone filter depends on them and a LAN host
can advertise any number of routes. Of the others, a full table drops the least specific and counts them.

## Test plan

| Level | What runs | What it proves |
| --- | --- | --- |
| Host unit | the route table with a router that goes silent and one that withdraws, a table filled with long prefixes, a second border router of the same mesh, an outside address right after this node's own advertisement, and a LAN host while another border router publishes fc00::/7; the loopback address and the host's own addresses with ::/0 in the table; the port range for every random seed; the output wrapper; both hooks; the inbox with each packet source, counting buffers, full queue included, packets on both sides of a flag while the queue stays full, and a link that is lost and back before the task runs | tables 2, 7 and 9 |
| Host network | OpenThread's in-memory mesh and lwIP with a scripted LAN: every cell of tables 3 and 4 | routing, discovery and NAT64 without hardware. Among them: start, stop and start again; one echo, one DNS query and one management message from the mesh each get one reply; goodbyes on the LAN before the sockets close; a backbone that returns with another prefix; a LAN packet to a mesh-local address, and one sent as the border router, both dropped; one from a mesh address to the backbone's own, accepted; an advertisement after the very first start; a stop with an upstream query open, whose late answer is ignored; a LAN router replaced after a stop, which the application's next packet uses |
| Hardware | the C6 with two Thread nodes and a test access point with a host behind it | the list below |

1. The C6 forms a network, and joins an existing one from a dataset.
2. A LAN host and a Thread node ping each other, small and at 1280 bytes.
3. A service registered on a Thread node is found on the LAN by mDNS, and the reverse.
4. A Thread node reaches an IPv4-only host.
5. The access point goes away and returns, for less and for more than the grace time. Thread traffic
   continues.
6. A stop, and a reset without one, leave the other nodes attached and the LAN without stale routes.
7. A second border router on the same LAN: each sees the other, and one on-link prefix remains.
8. Nodes that were on the network before the border router joined stay reachable for a long soak.
9. The limits of [Loss while Wi-Fi is active](#loss-while-wi-fi-is-active), with the border router
   running.

## Steps

Each is one pull request that stands on its own.

1. **Shared radio.** The measurement image, OpenThread's constants in flash, and this document.
2. **Timed operations beside Wi-Fi.** Start `openthread.Node` with the qualified coexistence radio
   described in [ESP OpenThread](esp-openthread.md), proposal 6.
3. **Routing.** The module with the Thread netif, neighbour discovery, routes and phases; the example.
   IPv6 both ways.
4. **Services.** SRP advertising proxy, mDNS, DNS-SD with discovery proxy and upstream queries, border
   agent.
5. **NAT64 and prefix delegation.**
6. **Multicast across the backbone.** The backbone router's listener table and forwarding of groups wider
   than the mesh.

## Prior art

- **OpenThread `src/posix/platform`** (BSD-3-Clause): the reference for every platform call here. Linux
  gives it forwarding, address translation and the Router flag; decision 2 lists what replaces those.
- **ESP-IDF `components/openthread`** (Apache-2.0): Thread as an lwIP netif, and the same OpenThread
  options. The border router glue itself comes without source, and its lwIP is a fork with extra hooks.
  Espressif rates a Thread router that shares its radio with a Wi-Fi station as unstable, hence the
  measured limits.
- **ESPHome `components/openthread`** (GPL-3.0 for its C++, read for behaviour only): routing starts only
  once Wi-Fi has an address, pauses when it is lost, and is created anew on return, since ESP-IDF's
  interface keeps the old socket. Coexistence is enabled before Thread starts. The address callback is
  removed before the stack is stopped. This design keeps all but the re-creation.
- **In this tree**: [Network and lwIP](network.md) for the core lock and the Wi-Fi netif;
  [coexistence](esp-ieee802154-coex.md) for the shared radio.

## Shared patterns

- [Thread over OpenThread](openthread.md): the node, its settings and its single context.
- [ESP RTOS](esp-rtos.md): queues and task priorities.
- [Key-value flash store](kv-store.md): the settings.

## Open questions

- Whether the limits hold on hardware, and with them whether a remedy is needed
  ([#159](https://github.com/valthon/microzig/issues/159)).
- TREL would carry Thread traffic between border routers over Wi-Fi and so past the shared radio. It is
  off by default in ESP-IDF.
