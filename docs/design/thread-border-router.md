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
| It does not see the router advertisements that this node sends | no address or on-link prefix for the prefix this node advertises | the module applies each local Prefix Information Option to the on-link table and SLAAC addresses without registering an ND6 router |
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

**Who answers what.** OpenThread receives UDP for its own sockets on the mesh, including
a datagram sent to another of those sockets on this node. The receive filter keeps local
unicasts for these sockets from lwIP. A multicast wider than realm-local can reach both
stacks. Only OpenThread delivers it to its sockets.

lwIP receives UDP for the backbone. It also receives a datagram from the mesh for a
unicast address of the backbone, which OpenThread does not own. Table 8 assigns each
delivery to one stack.

OpenThread answers echo requests for RLOCs and ALOCs only. lwIP answers the others.

### 3. NAT64 shares the Wi-Fi address by port range

The translator runs with port translation on the backbone's one IPv4 address, as a /32. It
takes ports 49152 to 65535 (`nat64_translator.hpp:kMinTranslationPort`). lwIP's automatic TCP, UDP and DNS
ports stay below 49152, so the destination port alone says whose an IPv4 packet is, and the choice
needs no lookup in OpenThread. Echo replies are told apart by identifier in the same way. An
application must not bind an IPv4 port in the translator's range, nor use an echo identifier in it.

The hook header sets both local port ranges to start at 32768 and end at 49151.
In lwIP 2.2.1, `udp_new_port` compares the old port to the end before incrementing,
so UDP seeds with `32768 + (random & 0x3fff)`. `tcp_new_port` increments first
and wraps on equality. Seed TCP with `32768 + random % 16383` so both the seed
and allocated port stay below 49151. The DNS resolver binds its own random
port, retrying until `DNS_PORT_ALLOWED` accepts a value from 1024 through 49151.

`LWIP_HOOK_IP4_INPUT` runs before lwIP has checked anything. It takes a packet only if it came in on the
backbone, the header is whole and its checksum right, the destination is the backbone's own address, the
protocol is UDP, TCP or an ICMP echo reply, and the port or identifier is in the translator's range. It
copies only the IPv4 total length, excluding Ethernet padding. Before translation, lwIP checks TCP, ICMP
and nonzero UDP checksums. Count and drop failures. Every other
packet stays lwIP's. A fragment does too: a later one has no port, so a fragmented IPv4 datagram does not
cross NAT64. It is lost, as is an answer to a translated flow that arrives as an ICMP error.

mDNS is told the backbone's IPv6 addresses only. OpenThread takes the border agent's ports from the
translator's range, so a commissioner that picked an IPv4 address from the announcement would fail.
mDNS itself still runs over both IP versions.

Enable NAT64 once the translator has the backbone IPv4 address. Clear mappings immediately on address loss,
but keep the local prefix for the ten-second backbone grace period. Without an IPv4 address enable NAT64 only while
OpenThread favors a prefix from the backbone, whose translator needs no IPv4 address here. A short backbone
outage keeps that prefix for the same grace period. With an infrastructure-derived favored OMR
prefix (for example, a delegated prefix), OpenThread prefers a valid PREF64 from a backbone router
advertisement. With a locally generated OMR prefix it keeps the local NAT64 prefix.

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
module is unchanged. The switches arrive with their respective steps.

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
| `LWIP_IPV6_SEND_ROUTER_SOLICIT`, `LWIP_ND6_ALLOW_RA_UPDATES` | 1, lwIP's defaults | the LAN's routers and MTU are learned again after an outage |
| local port ranges | decision 3 | NAT64 |
| `LWIP_MDNS_RESPONDER` | 0 | port 5353 belongs to OpenThread's mDNS |
| `LWIP_IPV4`, `LWIP_UDP`, `LWIP_IGMP`, `LWIP_DNS` | 1 | UDP over both IP versions, IPv4 mDNS membership, upstream DNS |
| `LWIP_LOOPBACK_MAX_PBUFS` | bounded | copies of multicast transmissions awaiting loopback |
| `IP_REASSEMBLY`, `LWIP_IPV6_REASS`, `SO_REUSE_RXTOALL` | 0 | service input uses whole datagrams and releases the original receive buffer in the callback |
| `MEMP_NUM_UDP_PCB` | The sum in table 6 | Service sockets and the application's other consumers |
| `ARP_QUEUEING` | 0 | One waiting packet per ARP entry |
| `LWIP_ND6_QUEUEING` | 1 | One pool of waiting packets for IPv6 |
| `CHECKSUM_CHECK_UDP`, `CHECKSUM_GEN_UDP` | 1 | UDP input and output |

The module checks the options used by each step at compile time. Routing also requires IPv6 MLD
and autoconfiguration and a fixed lwIP pbuf pool. Include the configured hook header from
`lwipopts.h` so the bindings can verify that it includes the module's hooks.
The backbone input hook reports Packet Too Big for an oversized packet routed to Thread,
including ICMPv6 informational messages. It suppresses answers to ICMPv6 errors under RFC 4443
§2.4(e). Routing does not forward backbone multicast to Thread.

## Code map

Files in `modules/thread-border-router/`:

- `src/root.zig:BorderRouter`: lifecycle, phases, `process`.
- `src/thread_netif.zig`: the Thread netif: addresses, groups, packets in both directions.
- `src/infra.zig`: `otPlatInfraIf*`: neighbour discovery messages, DHCPv6 client socket.
- `src/services.zig`: platform UDP and mDNS and the service inbox.
- `src/upstream.zig`: upstream queries to lwIP's DNS servers.
- `src/nat64.zig`: IPv4 packets to and from the translator.
- `src/routes.zig`: the route table and the two lwIP hooks.
- `src/inbox.zig`: work from lwIP to the OpenThread task.

## Invariants

- **One terminal per packet.** Each packet that the module takes is handed over to lwIP, handed over to
  OpenThread, or dropped and counted by cause, once. An output that returns an error is a drop. An
  output that accepts the packet ends the module's part: lwIP may still hold it for an unresolved
  neighbour and give it up, so no counter of the module claims that a packet was transmitted. A neighbour
  discovery message that OpenThread cannot send is counted by the module too, since OpenThread ignores the
  failure of its probes. What a stop finds in the inbox is freed and counted.
- **Bounded inbox.** The inbox holds a fixed number of packets and a separate fixed number of state
  changes. A full packet queue drops the packet. State changes are flags and never drop.
  Once OpenThread takes a forwarded packet, it lets it wait 1000 ms for transmission. After that it
  marks the congestion on an ECN-capable packet, which it drops at 2000 ms, and drops any other.
  ESP-IDF forwards for as long. OpenThread's own 500 ms leave less room for a radio shared with Wi-Fi.
- **No link-local or mesh-local traffic across.** A packet with a link-local source or destination, or a
  mesh-local one, is never forwarded in either direction. The input filter, which covers every netif but
  the Thread one, and lwIP's zone check stop it on the way in, `Ip6::PassToHost` and the output wrapper on the way out.
- **No spoofing into the mesh.** The input filter drops sources that belong to the mesh. It must,
  since OpenThread lets the border router's own addresses pass. Every packet from lwIP enters OpenThread
  as host-untrusted, the application's own too, as on POSIX, so nothing has to tell them apart.
- **Neighbour discovery is checked.** Only messages with hop limit 255, a valid checksum (RFC 4861 §6.1,
  §7.1) and a link-local source (`infra_if.h`) reach OpenThread. The sent ones have all three.
- **The Thread netif is never the default netif.**
- **Addresses have one owner.** OpenThread's address callback alone changes the Thread netif's
  addresses. Multicast groups use MLD membership instead. The task reconciles unicast removals
  after the callbacks finish, so a remove/add pair for a preference change keeps the address
  valid. Failed MLD joins are retried while the subscription exists. The callback is removed
  before OpenThread is stopped.
- **Thread outlives the backbone.** Loss of the backbone stops no Thread function, and the search for it
  leaves Thread its share of the radio ([section 4](#4-entry-points--phases)).
- **Goodbye before silence.** A requested stop sends the final advertisement three times before it takes down
  the backbone, unless the link was lost or the LAN reset since the request. The advertisement sets the mesh route lifetimes to zero and the on-link prefixes’
  preferred lifetimes to zero. The on-link prefixes retain their remaining valid lifetimes.
- **Bounded memory.** OpenThread owns 108 message buffers of 128 bytes. Before forwarding
  from the LAN, charge a head and enough continuations for the packet. Leave 64
  buffers for a probe and response, including the copy of additional records
  made during transmission. Count a refused packet in `drops.mesh` or `translator.drops.buffers`. If fewer
  than 64 remain, mDNS timers retry after 20 ms without advancing their state.
  Drop and count received mDNS datagrams until a pass fits.

  On the 48 KiB OpenThread heap, count the usable free space at the entrance
  to each pass. A refusal leaves the registry and advertisements unchanged.
  Once admitted, the pass completes without another heap check.

  A registration lives as long as its device and may lie anywhere, so one
  small record in the middle must not make half of the heap unusable. Space
  in several free blocks counts, less what a pass may be unable to use. A
  block turns an allocation down only when it is smaller than the request,
  so each block wastes less than the largest request of the pass: 640 bytes,
  or 1280 when a received datagram is taken in. Sum the free blocks, each
  less that size. A single block that is large enough counts whole. Every
  allocation takes at most its own size from that sum, so the space that a
  growing pass leaves still covers the lower floor.

  * New state requires 24,712 usable bytes. Check an incoming mDNS datagram
    before receiving it into the cache, an SRP update after parsing its signed
    names and leases but before replacement, and an application registration
    or discovery start before allocating anything. Duplicate discovery starts
    return `ALREADY` even under pressure. An SRP update that grows must
    advertise in the same pass. With the proxy stopped, return `SERVFAIL`
    so the client retries. Refused API calls return `NO_BUFS`.
  * Only a failed growth check displaces discovery results. Walk the browse,
    SRV, TXT, IPv6, IPv4 and record lists once, freeing entries with no active
    subscriber, then count again. Otherwise idle results keep their normal
    timeout. A stopped callback stays protected until OpenThread unlinks it.
    SRP owns a separate signed candidate and has yet to replace the host.
    Receive has yet to parse the datagram. Application registration has yet
    to enter the advertisement lists. Discovery checks duplicates first and
    discards its saved match if the walk freed it.
  * Response processing, cache expiry and immediate replay on discovery start
    can call back with list entries still in use. Nested growth that lacks
    room gets the usual refusal and schedules the cache timer for now.
    The timer drops idle entries after the walk unwinds, before budgeting
    message buffers for queries. Disabling mDNS cancels that request.
  * An allocated public mDNS iterator pins all six cache lists against
    eviction and expiry. The cursor borrows the next entry and the returned
    names borrow the current one. Browser iteration returns the service type
    and subtype, SRV and TXT return instance and type, IPv6 and IPv4 return
    the host name, and record iteration returns the first and remaining
    labels. CacheInfo copies two flags. The last iterator release schedules
    pending work on the cache timer. Result callbacks borrow names and data
    only during the protected response, expiry or replay walk.
  * Renew a live host with 12 KiB usable after parsing, without evicting
    discovery results. The proxy must be running with no advertisement owed.
    Addresses may change but their count cannot increase. Each supplied service
    must already be live with the same subtypes, or fewer, and at least as many
    TXT bytes. Treat reactivation, extra addresses, new services, new subtype
    names and larger records as growth.
    Keep the old registration until advertisement completes. Charge each
    candidate separately, checking again for each overlapping update.
  * Removals, TTL-zero goodbyes, single-packet queries, recovery and the
    router's own addresses, Border Agent and ephemeral key require 12 KiB.
    A deletion can retain known keys or leave the live host's addresses
    unchanged. It never creates a missing advertisement. Expiry withdraws
    registered and probing names directly.
  * While any advertisement is owed, new growth waits. Every 250 ms compare
    the committed SRP registry with registered and probing owners, skipping
    pending updates. Restore one host or service with its key per step.
    Reconcile the local host from the current backbone addresses, applying
    removals before additions in one pass. Retry the Border Agent from its
    current state. Disabling mDNS clears its discovery caches.

  The bench console reports usable services heap capacity, current free
  bytes and the lowest free count since boot.
  Firmware without the console omits this accounting.

  The largest measured pass uses 10,152 bytes for compressed PTRs and their
  passive caches. The upper gap also covers 2,272 bytes for all router-owned
  records. The lower gap covers a complete pass,
  including the overlap between old and candidate SRP records. Exercise
  unchanged and renumbered renewals in batches and with fragmented space. Run `zig build test
  -Dfull-heap=true` in `modules/thread-border-router` for all 97 levels
  with the free space whole, beside small holes and split in three, and 300
  deterministic sequences of 30 operations.

  Bound a host to eight addresses, six service names and ten subtypes in
  total, including services omitted from incremental updates. Each service
  has at most eight subtypes and 512 TXT bytes. Cache at most 12 records per
  response, or eight with generic record queries, and 16 addresses per cache.

  Forwarded IPv6 packets and
  "packet too big" messages are lwIP packet buffers from the receive pool. At most half of that pool can
  wait for a neighbour, by `MEMP_NUM_ND6_QUEUE`.
  What the module itself originates on the backbone uses `PBUF_RAM`, which in the example is the heap that
  the radios share. `linkoutput` copies the frame, so a buffer is held only while its neighbour is
  unresolved. lwIP bounds how many wait: one packet for each entry of the ARP table, and
  `MEMP_NUM_ND6_QUEUE` in all for IPv6.
  The bounds limit the number of packets held, not the heap left for Wi-Fi. The example
  admits a unicast only when the free heap covers its payload, headers, pbuf, allocator
  overhead and a further 12 KiB. This is an admission check. Other tasks can allocate
  between the check and the allocation, and a failed allocation is still a counted drop.
  Wi-Fi needs that heap to reconnect. So the module asks the application, through the hook
  `transmit_room`, before each unicast service datagram, and drops and counts the datagram on a refusal.
  Without the hook every datagram is admitted. Multicasts and neighbour discovery messages skip the check:
  a multicast never waits, and neighbour discovery messages are small and keep the router reachable.
  Incoming service callbacks copy bounded payloads and release their receive buffers at once.
  lwIP's own copies for multicast loopback have a limit of two buffers per interface.
- **Reception does not wait for the stack.** The Wi-Fi task copies a frame into a buffer and queues it for
  lwIP's task without the core lock, whose owner may be sending through that same Wi-Fi task. While
  802.15.4 has the radio the access point keeps the station's frames, and then sends them in one burst.
  Messages and mailbox take 32 frames, as ESP-IDF's mailbox does, and the buffers as many short ones, less
  what then waits for a neighbour.

## Loss while Wi-Fi is active

One radio serves both networks. While the station is awake, the arbiter keeps 802.15.4 reception
closed for more than half of each 102.4 ms period, whether or not Wi-Fi has traffic
([coexistence](esp-ieee802154-coex.md#fair-time-sharing-with-a-connected-station), Rule 2). The station
therefore uses [modem sleep](esp-radio.md) (`.min`): when idle it wakes only for the access point's
beacons and leaves the rest to Thread. With traffic it stays awake, and the closed part returns. What that
means for each kind of traffic follows from the sender's retries
([OpenThread on the C6](esp-openthread.md#12-coexistence-on-the-c6)):

- **Acknowledged unicast from an OpenThread node.** Up to 16 attempts with random waits between them. A
  simulation of those waits against the closed part (OpenThread's `mac.h` defaults, longest frame,
  closed for up to 61 ms) leaves no measurable loss.
- **Acknowledged unicast from a sender with the IEEE default of 4 close attempts.** A third to a half of
  the frames can be lost; they recover above the MAC.
- **Broadcast to the C6.** The MAC does not retry it: those that meet a beacon are lost while the station
  sleeps, and more than half while it is awake. It matters for what only a neighbouring router sends:
  route advertisements, multicast data, and address queries. A router sends a query twice, tens of
  milliseconds apart. When both are lost, it waits 15 s or more before it asks again
  (`tmf.h:OPENTHREAD_CONFIG_TMF_ADDRESS_QUERY_INITIAL_RETRY_DELAY`). A child sends multicasts to its parent as
  unicast. A router that has not heard its neighbour for 100 s asks it by unicast before it drops the
  link (`mle_ftd.cpp:HandleTimeTick`).

**Acceptable loss.** With Wi-Fi idle and under light load, measured against the same nodes with Wi-Fi
off in the same run:

| Traffic | Limit | Reason |
| --- | --- | --- |
| Echo to and from a neighbouring router and a child, one frame and fragmented | at most 1 % lost | the slot explains none; more points at a defect |
| The same while Wi-Fi is saturated | at most 5 % lost | an application protocol that sends a message five times then rarely loses one |
| Broadcasts received by the C6, Wi-Fi idle | at most 20 % lost | an address query, sent twice, then fails about once in 25 times |
| The same while Wi-Fi has traffic | no more lost than the closed share of the period plus 5 percentage points | the slot explains the share, the margin covers frames cut at its edges |
| Links to neighbouring routers and children, partitions | none lost | recovery must stay below the level that applications see |
| Sleepy child, polling or CSL | stays attached; at most 1 % of downlink messages lost | parents repeat a frame over four polls or windows |
| Attaching a child | at most twice the time without Wi-Fi, at the median | the first request is a broadcast, which it repeats |
| Wi-Fi echo to the gateway | at most 1 % lost | [the coexistence doc's bound](esp-ieee802154-coex.md#wi-fi-echo-loss-against-a-wi-fi-only-control) |

A limit is judged on enough messages that one loss is well below it: at least 500 for 1 %.

**Which parent a child chooses.** A child asks for a parent with one broadcast a round, and the C6 hears
fewer than half of them while the station has traffic. A child in reach of another router therefore
often joins that one, and reaches the border router through the mesh. Where the C6 is the only router
the child asks again, which costs a few seconds at most. ESP-IDF has the same split of the radio, with
normal 802.15.4 reception at the lowest priority, and recommends a second chip for a product
(`coexist.rst`, `ot_br/README.md`). Ours keeps the single chip usable and leaves the second chip as
remedy 3.

`bench_border_router` measures them: it has OpenThread's command line, sends IPv4 echo requests as
load and counts what the arbiter took. `bench_openthread_wifi` is the control, without routing and
with Wi-Fi off until asked. If a limit is missed, these are the remedies, in order of cost:

1. Raise the reception's priority once a frame has started, so that the arbiter does not cut it.
2. The longer modem sleep `.max`, with which the station skips beacons, at the cost of Wi-Fi latency and
   of LAN broadcasts.
3. A second chip as the Thread radio.

## Design tables

### 1. Phases

`BorderRouter.phase`, written only by the OpenThread task.

| Phase | Thread | Backbone | Entered by | Left by |
| --- | --- | --- | --- | --- |
| `stopped` | off | not used | `init`, end of `stopping` | `start` |
| `thread_only` | running | none yet, lost with a LAN reset, or open without a link-local address | `start`; a new epoch; link-local address lost | backbone ready; `stop` |
| `routing` | running | link up with a link-local address | backbone ready | backbone lost; `stop` |
| `grace` | running | lost, for less than the grace time | backbone lost | backbone ready, on the same netif; a new epoch; `stop` |
| `stopping` | finishing | carries the withdrawal and packets Thread nodes still send while the link is up. Accepts no new packets for the mesh | `stop` | the last step of "Stop, in order" |

OpenThread sees the backbone as running in `routing` and `grace`. In `grace` its packets to the
backbone are dropped at the closed link. It exists because the core drops its SRP registry's LAN side,
its prefixes and its NAT64 mappings when told of a loss, and an access point's restart of the group
key or a roam would do that each time.

**One reconciler.** `process` compares what the owners want with what the platform
has. A socket call that needs an immediate result uses the same operation on its entry.

| Owner | Wanted | Actual |
|---|---|---|
| OpenThread UDP socket | Its interface, local name and peer | A matching bound control block, if the interface needs one |
| mDNS | Listening on the backbone | One bound control block and membership per IP version |
| A multicast subscriber | Its socket, interface and group | One membership reference |
| Upstream query | Its current server turn | A control block connected to that server |

A missing resource remains due while wanted. One pass tries each due entry once.
A failed attempt releases what it acquired. A change of owner or binding invalidates
the old receive generation before a new one is published. A closed socket wants nothing.

An application bind that failed is not a request to bind later. A successful binding
that needs restoring after a router restart is. A failed datagram is never an instruction
to resend it, except for the two repetitions in tables 4 and 5.

**Start, in order.** Reserve the four built-in UDP endpoints and obtain their four lwIP control blocks
before enabling IPv6. Bind one to port 53 for the DNS-SD server. Keep the other three
available for the DNS client, the Border Agent and its ephemeral-key listener.
A built-in close returns its reservation for reuse for the rest of the run.

A failed reservation, including a collision on 53, unwinds the start and returns an error.
The example repeats a recoverable start without waiting for a link or role change.
After the reservations, the automatic consumers need no allocation from lwIP to open.

Call `otBorderRoutingInit` with the backbone netif's index, as not running: every
other call of its API needs it, and repeating it does nothing. Enable the receive filter and set the
echo mode. Set the callbacks for packets, addresses and state. Enable the SRP server's automatic mode
(`otSrpServerSetAutoEnableMode`), which ties it to border routing. Enable upstream
queries in the DNS-SD server and enable the border agent. Install the NAT64 callback and enable
prefix delegation when configured. Enable border routing (`otBorderRoutingSetEnabled`), which is off by default and
waits for the backbone. Enable IPv6 and Thread.

Walk `otUdpGetSockets` and restore the LAN bindings of the application's surviving
sockets before opening service input. A missing application binding remains due.
Report its cause. The application rejoins its platform multicast groups.

**Entering `routing` from `thread_only`.** Join ff02::2 before reporting the backbone running. A failed join or notification
remains due. Record the notification as complete only when it succeeds. Report the
backbone's valid IPv6 addresses to mDNS (decision 3). Reconcile the listeners.
Report the addresses again on a change and when listening becomes available.

**Leaving for `thread_only`.** Report the backbone as not running, and leave the group.

### 2. Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase`, deadlines | OpenThread task | OpenThread task | none |
| `advertise_router` (set in `routing` and `grace`) | OpenThread task | backbone output wrapper, on any task | atomic |
| inbox packets and their running number | lwIP callbacks, under the core lock | OpenThread task | the inbox's critical section |
| backbone record, with the epoch | status callback; `process` for a reset at the end of the grace time | OpenThread task, output wrapper | lwIP core lock, in one hold with the clock sample |
| the epoch OpenThread has seen | OpenThread task | OpenThread task | none |
| inbox stop flag and its place in the packet queue | `stop` | OpenThread task | lwIP core lock |
| route table | OpenThread task; a LAN reset removes the backbone's routes | lwIP hooks | lwIP's core lock |
| Thread netif's addresses and groups | OpenThread task | lwIP | lwIP's core lock |
| UDP and raw control blocks | OpenThread task | lwIP | lwIP's core lock |
| Received UDP pbuf | lwIP | UDP callback | Freed before the callback returns |
| Service FIFO, claims, endpoint generation and actual binding | lwIP callback for input, OpenThread task for bindings and removal | Both | lwIP core lock |
| Socket, handler and peer | OpenThread task | OpenThread task | Until close returns |
| Saved DNS request, transaction and deadlines | OpenThread task | OpenThread task | Until completion or stop |
| Lease-derived DNS entries | Application's DHCP integration | Resolver | lwIP core lock |
| packet seen by the raw callback or given to `output_ip6` | lwIP's caller keeps it and frees it | OpenThread task reads a copy, made in the callback, and frees that | the callback never frees or changes the original |
| OpenThread message | OpenThread task, start to end | | none |

A copy is made at each crossing: lwIP buffers are never handed to OpenThread, nor its messages to lwIP.

A service inbox entry names an endpoint and generation and carries the loss number,
epoch, packet information and copied payload. A callback never reads the OpenThread
socket. The task checks the entry against the live binding and backbone record before
claiming it. Under the core lock the task snapshots the batch length and checks
each head independently. It skips stale entries and keeps a valid head claimed
while reading its payload and calling the handler outside the lock. Stop discards
the rest of the batch. Even across restart the claimed bytes remain reserved
until the handler returns. Later arrivals leave a wake for the next pass.

### 3. Events × phases

| Event | `stopped` | `thread_only` | `routing` | `grace` | `stopping` |
| --- | --- | --- | --- | --- | --- |
| backbone up with a link-local address | note | `routing` | none | `routing`; clear and report addresses only if the snapshot changed or a retry is due | none |
| backbone down | record | record | `grace` | none | end the withdrawal |
| new epoch ([backbone record](#3-events--phases)) | impossible | none, OpenThread's prefix table is empty | `thread_only`, then `routing` if the link is ready | the same | end the withdrawal |
| IPv4 address changed | note | note; applied on `routing` | give the translator the new address, which ends its mappings | the same | ignore |
| IPv4 address lost | note | `otNat64ClearIp4Cidr` | the same | the same | ignore |
| IPv6 address changed | note | note | report to mDNS | note; reported on return | ignore |
| neighbour discovery message | drop | drop | to OpenThread, then compare the routes | the same: one can be queued before the link's flag is read | drop |
| packet from lwIP for the mesh | drop | to OpenThread | to OpenThread | to OpenThread | drop |
| packet from OpenThread for the host | impossible | to lwIP | to lwIP | to lwIP | to lwIP |
| Native mesh UDP | IPv6 off | OpenThread | OpenThread | OpenThread | Core shutdown |
| LAN service input | Drop | Drop | Queue | Drop | Drop |
| Missing listener or membership | None | Prepare eligible bindings | Reconcile | Keep wanted | Withdrawal only |
| Upstream deadline | None | Finish unavailable | Advance or finish | Clock continues | Retire |
| OpenThread address added or removed | impossible | change the netif | the same | the same | the same, until the callback is removed |
| network data or an own address changed (`otSetStateChangedCallback`), or the route check is due | impossible | compare the routes | the same | the same | ignore |
| `Node` calls `fatal` | the application's hook; it does not return | the same | the same | the same | the same |

**Backbone record.** Two stacks know the LAN: lwIP (routers, neighbours, on-link prefixes, destination
cache, dynamic addresses) and OpenThread (its prefix table). lwIP can use a link in the moment it returns,
the OpenThread task sees it later. So the lwIP side is reset where lwIP reports the link, and the
OpenThread side catches up.

The record belongs to the lwIP core lock. It holds: set up or down, link up or down, the time of the last
loss, a count of losses, and an *epoch*, the number of LAN resets. The backbone is *open* when it is set up
with its link up, and *ready* when it is open and has a valid link-local address. A loss is the end of
"open". `init` reads the first two fields from the netif in the hold of the core lock that
registers the status callback, since lwIP reports no state that already holds. From then on only the
callback changes them. "Set up or down" comes from the argument of a
status event, never from the netif's flag: lwIP clears the flag after the callback, and a reset inside
the callback causes nested address events that would read it as still set. The callback for a netif that is
set down records the loss before it resets the LAN. Only these three places reset the LAN, each under one
hold of the core lock:

| Where | When |
| --- | --- |
| status callback, backbone open again | the outage lasted the grace time or longer, and was not reset yet |
| status callback, netif set down | always: lwIP forgets its neighbours, routers and prefixes there itself, whatever the outage's length |
| `process` | the grace time of a loss that still lasts is over, once per loss |

A *LAN reset* clears lwIP's routers, neighbours, on-link prefixes and destination cache for the backbone,
invalidates its dynamic IPv6 addresses, sets its IPv6 MTU back to the interface's (lwIP itself only ever
lowers it), restarts solicitation, removes the backbone's routes from the
route table, and counts up the epoch. Static addresses and the link-local address stay. In `stopped` the
module resets nothing: lwIP alone uses the backbone, and `start` begins with an empty prefix table.
The application keeps DHCPv4 across a carrier loss. An administrative down sets a
restart request from the callback argument, even if the netif is up again at the next
station poll. The station task starts a client that should run and whose actual lwIP
state is absent or off. lwIP can stop the client on its own.

On a LAN reset the application removes the lease's IPv4 address and DNS contribution
before the new LAN can use them. Keep explicit resolver configuration separately.
The module fails the old upstream transactions and forgets its preferred server.
Disable manual mDNS as well as reporting infra down. The core then empties its
discovery caches. Restart automatic discovery on the new LAN.

The application reports a move to another LAN by setting the netif down and up.
It lets lwIP consume the frames of the old LAN before reopening it.


A driver can hand over a frame of the new LAN before the application reports the link. The IPv6 input
hook, which lwIP calls before anything else, therefore drops and counts what comes from a backbone that is
not open in the record. So nothing is learned before the reset, and nothing learned after it is erased. An
open backbone that is not ready yet passes IPv6 in both directions: lwIP checks its link-local address for
duplicates then.
The dropped advertisement comes again: both stacks solicit routers when the link returns, OpenThread
three times, 4 s apart, and it repeats a solicitation that could not be sent.

`process` copies the record under the core lock and compares the epoch with the one OpenThread has seen.
If it is newer, the task reports the backbone as not running to OpenThread, which empties the prefix
table, and then, if the link is ready, as running again, which starts the solicitations. This holds also
when the backbone went down and came back between two calls. Until then the two epochs differ, and:

- neighbour discovery messages carry the epoch in which they arrived, and reach OpenThread only if it is
  the one that OpenThread has seen;
- `otPlatInfraIfSendIcmp6Nd` fails, so that no old prefix goes to the new LAN or into lwIP. The comparison
  shares one hold of the core lock with the entry of an own prefix into lwIP and with the sending, in every
  phase;
- a route table collected from OpenThread is installed without the backbone's routes. The comparison is
  made in the hold of the core lock that installs it.

A loss of the link that ends within the grace time preserves discovery in both stacks. The IPv6 MTU is
an exception: lwIP restores the physical interface MTU on link down and learns the advertised MTU again
from a Router Advertisement answering its solicitation after link up. Leave this refresh to lwIP.
The outage is judged by the times of the
events, not by when `process` runs. The module takes it for the same LAN, as lwIP does. An application that
moves the netif to another LAN sets it down and up, which always resets. An open backbone that loses only
its link-local address resets nothing: the phase becomes `thread_only` until there is one again.

**A closed link carries nothing.** While the backbone is not open, the route hook returns no backbone
route, and each place where the module hands a packet to the backbone drops and counts it: the IPv6 output
wrapper, the translator's IPv4 packets, and OpenThread's IPv4 datagrams. The check and the hand-over share
one hold of the core lock. The packet does not reach lwIP's neighbour or ARP queue, which would send it
after the return. The routes stay in the table for the rest of the grace time.

**Loss during `stopping`.** Any loss after `stop`, seen by the count, ends the repeats of the final
advertisement, also if the link is back. The first sending and every repeat also need equal epochs: a
withdrawal still carries the on-link prefix with its remaining valid lifetime, which another LAN's hosts
would take up. In `stopping` OpenThread does not catch up with a new epoch, so the withdrawal ends there.
The stop request keeps its reserved place in the packet queue.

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
| Application UDP open, close | Run | Run | Run | Run | Close only |
| LAN bind, connect, join | Unavailable | Prepare | Run | Prepare | Reject |
| LAN send | Reject | Reject | Run | Reject | mDNS answers and router advertisements |
| mDNS enable | Reject | Record | Run | Record | Reject |
| mDNS disable, group leave | Run | Run | Run | Run | Run |
| Upstream start | Refuse | Refuse | Run | Refuse | Refuse |
| Upstream cancel | No live query | Run | Run | Run | Retire |

The module follows the netif through lwIP's extended status callback. The application still owns Wi-Fi
and sets the netif's link state, on a task of its own. It starts the Wi-Fi driver before `start`: the
driver's first start keeps the OpenThread task from running for most of a second, far beyond the gap in
table 5. The first association does the same while it derives the key, so the application also waits
for the first attempt to end, for at most ten seconds. The OpenThread task runs `process` for its own
pending work, for the router's wake hook, and at a fixed interval for the route and phase timers.

On the ESP32-C6 a connection keeps 802.15.4 quiet only while the station associates and exchanges keys,
and lets it listen between those ([shared connect](esp-ieee802154-coex.md#shared-connect)). After four
unanswered frames a neighbouring router stops using the link until it hears this node again, so the image
keeps that default. The driver's own search for the access point scans all channels without a rest, and
repeats for as long as the access point is away. So the application searches first: one channel at a time
with a rest after each once Thread runs, the channel of the last association first. It requests a
connection only once the access point has answered, on that channel. After an access point has refused
the station the search rests for 1 s, after each further refusal twice as long, up to 32 s. From the
second refusal on it also goes past that access point, to another one of the same name
(`thread_wifi_search.zig`).

**Stop, in order.** With the backbone link down, steps 1 and 2 still run but nothing is waited for.

1. Disable border routing. The core sends its last advertisement, withdrawing the mesh routes and
   deprecating its on-link prefixes. The core sends it once, but nothing acknowledges a multicast frame
   on Wi-Fi, and a host that misses it keeps the routes for up to 30 minutes. While the epochs are equal
   and no link was lost since the `stop` request, the module therefore keeps the message, since the core
   cannot build it again, and sends it three times in all, 3 s apart. A send that fails is tried again in
   `process` for up to one second. Steps 2 and 3 start after the first copy and run beside the others;
   step 4 waits for the last. As soon as one of the two conditions changes, the module drops the message,
   counts it and continues immediately.
   OpenThread schedules its initial router solicitations and advertisements itself.
   Then disable the SRP server explicitly, since an application that enabled it by hand
   took it out of automatic mode. This takes the mesh's services out of mDNS. `start`
   puts the server back into automatic mode. Disable the border agent to withdraw its service.
   End an active ephemeral key explicitly. Disabling the standard Border Agent does not
   end it. Do this before the goodbye wait.
2. Wait the goodbye time, counted from the start of step 1. mDNS repeats a goodbye after 1 s and
   reports no completion; the wait covers the first two. A goodbye is best effort. If those sends fail,
   peers keep the record until its advertised lifetime expires.
3. Detach from the mesh with notice (`otThreadDetachGracefully`), until its callback.
4. Report the backbone as not running. mDNS and DHCPv6 close their sockets, and the next `start` can
   report it as running again. Leave ff02::2.
5. Remove the address callback. Disable Thread and IPv6. OpenThread forgets its upstream queries
   without cancelling them, so the module closes their control blocks itself and completes none of them.
   A unicast datagram already held by lwIP for an unresolved neighbour can still leave within
   lwIP's resolution time, or when a silent router returns. An upstream DNS query then has no
   control block left for its reply. An mDNS answer that leaves after the goodbyes has the
   effect of a lost goodbye. The module leaves these queues alone because lwIP cleanup would
   also discard the application's neighbours, routers and prefixes.
6. Empty the route table and clear lwIP's destination cache under one hold of the core lock. From then
   on lwIP alone routes the application's traffic. Take down the Thread netif, close the control blocks
   that are left, free the inbox.
   Release all reserved control blocks too. A startup rollback and `deinit` use the same
   resource cleanup. Neither a callback nor a platform handle may refer to released
   storage. An application's open UDP socket stays in OpenThread's list.

A service that the application itself registers with mDNS is the application's to unregister before
`stop`.

### 5. Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Grace time | 10 s | design choice: longer than a reassociation, far shorter than the lifetime of the routes that hosts hold | `grace` |
| Goodbye time | 1.5 s | mDNS announces a removal at 0, 1 and 3 s (`mdns.cpp:UpdateStateAfterAnswer`) | step 2 of a stop |
| Final advertisement | 3 copies, 3 s apart | RFC 4861 §6.2.5, §6.2.6 and §10 | step 1 of a stop, which takes about 6 s |
| Detach with notice | 1 s at most | `mle.hpp:Detacher::kTimeout` | step 3 of a stop |
| Route check | 5 s, and after each neighbour discovery message in either direction | design choice: OpenThread reports no change of its prefix table, and drops a silent router on its own timers | [routes](#9-routes) |
| Gap between `process` calls | 100 ms at most in steady state. A late first WPA2 association can cost one gap of a second or two per boot while the Wi-Fi worker derives the key. | [openthread.md](openthread.md#5-timing-budget), a child's wait for polled data | the task's priority against lwIP and Wi-Fi |
| Upstream DNS query | each configured server gets one turn of min(1.5 s, 5 s / `DNS_MAX_SERVERS`); OpenThread cancels after 6 s | `OPENTHREAD_CONFIG_DNSSD_QUERY_TIMEOUT` | `upstream.zig` |
| Timed 802.15.4 operations beside Wi-Fi | enhanced C6 at 160 MHz in ReleaseSmall | [esp-openthread.md](esp-openthread.md), proposal 6 | `Node.init` requires timed TX and receive windows |
| Missing resource or recoverable start | First eligible pass, then every 250 ms | Design choice | Reconciliation |
| Local DNS send failure | 100 ms | Design choice | Within a server turn |

### 6. Memory budget

RAM is the tight resource. The coexistence layout keeps the image's constants in RAM, because radio code
runs while the flash cache is off. OpenThread's and Mbed TLS's constants are the exception: no radio
interrupt uses them, so the linker script leaves them in flash.

Costs on top of a full Thread node with a Wi-Fi station, from a trial build:

| Part | RAM | Choice |
| --- | --- | --- |
| Message buffers | 128 bytes each | 108, against 44 in a node and OpenThread's 256 for a border router. A full-size packet takes about eleven |
| lwIP MLD groups (`MEMP_NUM_MLD6_GROUP`) | one pool entry per group per netif | one solicited-node group for every IPv6 address slot on each MLD netif, up to 24 mirrored Thread groups, backbone ff02::2, and all other application or lwIP memberships. Reserve all entries at build time because lwIP does not retry a solicited-node join that fails during address detection |
| Address cache | about 35 bytes an entry | 64 entries; OpenThread's default for a border router is 256 |
| NAT64 | about 200 bytes a mapping | 32 mappings; OpenThread's default is 254 |
| Routing manager, SRP, DNS-SD, mDNS, border agent | a few KiB of static state, the rest on the heap | the heap grows with the services on the LAN and the mesh |

| UDP control blocks | Count |
|---|---:|
| DNS-SD, DNS client, Border Agent, ephemeral-key Border Agent | 4 reserved |
| Application platform sockets on the LAN | 4 |
| mDNS | 2 |
| Upstream DNS | 4 |
| DHCPv6 prefix delegation | 1 while listening |
| DHCPv4, lwIP DNS and other application sockets | Add their configured maximum |

The example needs 15 for the module, plus one for DHCPv4 and the configured
`DNS_MAX_SOURCE_PORTS` for lwIP DNS. Check the sum at build time. Reserve the four
built-ins at run time as well. Size the group pools for the memberships of table 8
in addition to the address and mirrored memberships.

Native Thread sockets cost no platform endpoint. Four application LAN bindings,
four platform group references, four simultaneous upstream transactions and a
1232-byte service payload are the example's limits. ESP-IDF allocates socket work
dynamically. The payload bound fits an unfragmented UDP datagram on Thread.

The production example has no command line output buffer. Both images reserve
room for a Wi-Fi reconnection in a separate radio heap. An allocation past
the OpenThread heap's capacity fails as `NO_BUFS`. The service receive inbox has ten descriptors
and a separate 4096-byte payload ring outside the routing inbox. Each payload
occupies contiguous space, wrapping before a packet when necessary. An empty
ring fits ten 300-byte answers or three maximum datagrams. Refuse and count
a packet in `full` if either resource runs out. Release lwIP's buffer before
returning from the callback.

The image is larger than 1 MB, so the example has its own partition table. It fits a 4 MB flash.

### 7. Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| RFC 768, length | UDP length includes its header and agrees with the IP payload | inconsistent lengths and Ethernet padding |
| RFC 8200 §8.1 | A nonzero UDP checksum is required for IPv6 here | zero and incorrect checksums for each family |
| RFC 4007 §9 | A scoped peer has the zone of its interface | connected socket and unzoned link-local resolver |
| RFC 5452 §9 | Match an upstream answer to the current server and question | wrong peer, ID, question and late answer |
| RFC 4861 §6.1, §7.1 | hop limit 255 and a valid checksum on received messages | each rule broken in turn |
| RFC 4861 §7.2.4 | the Router flag is set in every neighbour advertisement of a router | solicited and unsolicited, checksum checked; clear outside `routing` and `grace` |
| RFC 4191 §3.1 | route choice by longest prefix, then preference | overlapping prefixes from two routers; a withdrawn one |
| RFC 4007 §9 | no forwarding out of a zone | link-local and mesh-local, as source and destination, both ways |
| RFC 8200 §5 | a packet over the Thread link's 1280 bytes gets "packet too big" | 1280-byte IPv6 traffic and 1281-byte UDP and ICMPv6 echo |
| RFC 6146 §3.5 | a binding is not shared between two flows | two Thread nodes with the same source port |
| RFC 791 §3.1 | NAT64 input takes only whole, valid packets for this host | an acknowledgment padded to Ethernet's minimum; a broadcast; a wrong checksum; first and later fragments |
| RFC 4861 §6.2.6 | a router solicitation is answered | one on the LAN |
| RFC 4861 §6.2.5 | a stop sends up to three final advertisements, at least 3 s apart | the first lost on the LAN; the link lost between two |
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
| `otPlatUdpSocket`, `...Close`, `...Bind`, `...Connect`, `...Send` | The common UDP builder below | Open takes no application endpoint. A successful LAN bind has a real control block. A successful send consumes the message |
| `otPlatUdpBindToNetif`, `...JoinMulticastGroup`, `...LeaveMulticastGroup` | Interface and membership references | Retire the old binding before the core can reject the new local address. A move to internal Thread also retires it |
| `otPlatMdnsSetListeningEnabled`, `...SendMulticast`, `...SendUnicast`, `otPlatMdnsHandleReceive` | a UDP control block on port 5353 for each IP version, bound to the backbone netif | joins ff02::fb and 224.0.0.251 when enabled; enable requires the backbone index and disable accepts any index; multicasts come back to the sender, as the core expects |
| `otPlatMdnsHandleHostAddressEvent`, `...RemoveAll` | the backbone netif's address events | report the valid IPv6 addresses when listening starts and replace the snapshot when it changes |
| `otPlatDnsIsUpstreamQueryAvailable` | lwIP's DNS server list | false with no server |
| `otPlatDnsStartUpstreamQuery`, `...Cancel...`, `...Done` | one connected control block per live turn | Random source port and wire ID. Complete once with an answer or null, except at stop. Free the request before allocating the answer |
| `otNat64SetReceiveIp4Callback`, `otNat64Send` | `ip4_output_if` and `LWIP_HOOK_IP4_INPUT` | decision 3 |

**Platform UDP sockets.** The mesh columns assume a matching socket and subscription.

| Socket | Mesh unicast | Mesh multicast | Backbone receive | Send |
|---|---|---|---|---|
| `THREAD_INTERNAL` | OpenThread | OpenThread | None | OpenThread |
| `THREAD_HOST` | OpenThread | OpenThread | None | OpenThread |
| `UNSPECIFIED` | OpenThread | OpenThread | lwIP | According to the interface and destination |
| `BACKBONE` | None | None | lwIP | Backbone |

For a mesh send from a platform socket use `otUdpSendDatagram`. The native path
also delivers local unicast and requested multicast loopback. Keep the interface
check in OpenThread's socket matching even without multicast routing enabled.

As in ESP-IDF, leave an `UNSPECIFIED` PCB unbound to a netif. Accept backbone input,
and from the Thread netif only a unicast addressed to the backbone and absent from
OpenThread's own addresses. Reject every other input. `BACKBONE` binds to the exact
backbone netif. A reply keeps the received destination as its source when it is a
valid address of the router and its scope permits it, including a routable address
of the other netif.

A host-interface reply goes to the backbone. On an unspecified socket use the
destination route for a new global unicast and the interface indication for scoped
traffic. Enable the DNS client's `UNSPECIFIED` socket. Its configured infrastructure
resolver uses the backbone, including for link-local DNS. Preserve hop limit and ECN
in both directions. Multicast loopback is a send option. A looped packet carries
the same receive fields as LAN input. Select a source for an unspecified or
multicast source.

**One UDP builder.** Apply the family, local name, peer, interface and options to a
reserved or newly allocated PCB. Zone scoped addresses before bind, connect and send.
Apply the interface after disconnect, which clears it in lwIP. Publish the receive
callback last. Bind, connect, restoration, mDNS and upstream DNS use this builder.

Retire the old LAN binding on rebind, including a move for which OpenThread skips
the platform callbacks. A failed rebind can leave the socket without a LAN binding.
A failed connect must leave no old peer filter serving the new peer. The application
can bind again. Invalidate queued receives on either change.

Obtain resources before the port-zero search. Try only occupied ports again and
bound the search to one traversal of OpenThread's allowed range. A fixed-port
collision is an error, including an application bind to 53.

**Upstream DNS.** Measure the turns of table 5 from an absolute schedule fixed at
query start. A local failure consumes time in the same turn. Keep trying local
failures on the last server until cancellation. Repeat a successful send to the last
or only server every 2 s until the first valid answer or cancellation.
A delayed pass never extends a turn.
Accept a reply from the current server only if the wire ID and the full
question section (one or two questions, in order) match. Compare the expanded
labels, type and class of each question.
Retire the previous generation before changing servers. Release the transaction slot
before reporting completion. A cancellation can also concern a transaction that the
core allocated before discovering that no server was available.

The DHCPv6 client uses the same builder and reconciler for its backbone socket.
Its receive path shares the service inbox. NAT64 replies use a separate single
slot so a burst cannot occupy the routing inbox. DHCPv6 and IPv4 output borrow
the task's route collection storage while no withdrawal is pending.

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
