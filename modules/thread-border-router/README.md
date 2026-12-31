# Thread border router

Connects an OpenThread full Thread device to an Ethernet-like lwIP netif for
IPv6 routing and service discovery. OpenThread publishes Thread SRP registrations
on the backbone through mDNS, proxies LAN discovery to Thread, and advertises
its Border Agent as `_meshcop._udp`. The module learns routes from Thread Network Data and backbone
Router Advertisements. Thread stays up during backbone outages.

Build the `openthread` dependency with `.border_router = true` and
`.border_router_services = true`. To omit LAN discovery from the Thread
DNS-SD server, set `.discovery_proxy = false`. Import that
instance of the package as `openthread` and the application's configured
`lwip` module as `lwip` on the `thread_border_router` module.

Use these settings in `lwipopts.h`.

| Option | Value |
| --- | --- |
| `LWIP_IPV6`, `LWIP_IPV6_SCOPES`, `LWIP_IPV6_FORWARD`, `LWIP_IPV6_AUTOCONFIG` | 1 |
| `LWIP_SINGLE_NETIF` | 0 |
| `LWIP_IPV6_ADDRESS_LIFETIMES` | 1 |
| `LWIP_IPV6_SEND_ROUTER_SOLICIT`, `LWIP_ND6_ALLOW_RA_UPDATES` | 1, lwIP's defaults |
| `LWIP_IPV6_NUM_ADDRESSES` | At least 12 |
| `LWIP_RAW`, `LWIP_ICMP6`, `LWIP_IPV6_MLD`, `LWIP_MULTICAST_PING` | 1 |
| `LWIP_NETIF_EXT_STATUS_CALLBACK` | 1 |
| `LWIP_HOOK_FILENAME` | `"thread_border_router_hooks.h"` from this package's `include` directory |
| `LWIP_TCPIP_CORE_LOCKING` | 1 when `NO_SYS=0` |
| `MEMP_NUM_ND6_QUEUE` | So many packets of 1280 bytes, with their link header, may take half of `PBUF_POOL_SIZE` at most. lwIP's default of 20 needs a large pool |
| `MEMP_MEM_MALLOC` | 0 to keep packet buffers in a fixed pool |
| `LWIP_IPV4`, `LWIP_UDP`, `LWIP_IGMP`, `LWIP_DNS` | 1 |
| `LWIP_NETIF_LOOPBACK`, `LWIP_MULTICAST_TX_OPTIONS` | 1 |
| `LWIP_LOOPBACK_MAX_PBUFS` | A finite queue bound |
| `IP_REASSEMBLY`, `LWIP_IPV6_REASS`, `SO_REUSE_RXTOALL`, `LWIP_MDNS_RESPONDER` | 0 |
| `CHECKSUM_CHECK_UDP`, `CHECKSUM_GEN_UDP` | 1 |
| `ARP_QUEUEING` | 0 |
| `MEMP_NUM_UDP_PCB` | At least 14 + one for multicast forwarding when enabled + one for prefix delegation when enabled + `LWIP_DHCP` + `DNS_MAX_SOURCE_PORTS`, plus the application's raw lwIP sockets |
| `MEMP_NUM_IGMP_GROUP` | At least 2, plus other IPv4 memberships |

Include `LWIP_HOOK_FILENAME` from `lwipopts.h` after defining the options.
An application hook header can include `thread_border_router_hooks.h` alongside
its other hooks.

The backbone netif needs `NETIF_FLAG_MLD6` and `NETIF_FLAG_IGMP`, a six-byte Ethernet address, and
an IPv6 output callback. Create its IPv6 link-local address under the core
lock. The router waits for that address to become valid before starting
backbone discovery. Keep the netif's administrative state separate from
carrier so that a brief carrier loss can use the grace period.

Set the netif down and up again when it moves to another LAN with its carrier
up, such as another VLAN, and set it up only once lwIP has taken in every frame
received before: a frame counts for the LAN that is there when lwIP reads it.

IPv6 autoconfiguration on the backbone netif is optional. When it is off, lwIP
creates no automatic address from either a foreign router or this router's own
prefix advertisements, and routing still works. The netif from
`modules/network` enables it.

Size `MEMP_NUM_MLD6_GROUP` at build time for one
solicited-node group per IPv6 address slot on every MLD netif, up to 24
mirrored Thread groups, backbone ff02::2 and ff02::fb, four platform UDP memberships, and all other application and
lwIP memberships. Count a group separately on each netif. With 12 IPv6
slots on each of the two netifs, reserve at least 130 entries with multicast forwarding or 54 without it before adding
other memberships. lwIP does not retry a solicited-node join that fails
during address detection.

Configure a backbone IPv4 address to use IPv4 mDNS and IPv4 upstream DNS.
Use DHCP or populate lwIP's DNS server list with `dns_setserver`.
A link-local resolver for the router's OpenThread DNS client means the
backbone. Use a mesh-local or routable address for a Thread resolver.
The application owns the lwIP list. Replace the complete lease contribution
on each ACK, including one that omits DNS. Preserve DHCP across a brief carrier loss,
and remove lease-provided resolvers when the LAN resets. Preserve manually
configured resolvers. The optional `lan_reset` hook runs under the core lock
before the module can start a query on the new LAN. IPv6
announcements carry the backbone's IPv6 addresses. The application can set
the Border Agent service base name with `otBorderAgentSetMeshCoPServiceBaseName`
on the OpenThread task.

Start reserves four UDP control blocks for DNS-SD, the DNS client and
the two Border Agent listeners. Leave port 53 free. Multicast forwarding reserves
a fifth control block on backbone port 61631 for TMF until stop, including
while the backbone router is disabled. Retry `NoBuffers`, `PortInUse` or
`Port61631InUse` after 250 ms, even without another link change. The remaining
ten blocks cover four application LAN bindings, both mDNS families and four
upstream queries. Thread-only sockets take no platform endpoint.

Check bind and connect results. A failed change retires the old LAN binding.
Bind again explicitly. On restart the router restores successful bindings
of sockets left open, including their peer filters. Rejoin platform multicast
groups and start a new ephemeral key if needed.

The service inbox copies complete UDP payloads up to 1232 bytes and releases
the receive buffer immediately. The counters distinguish delivery from
oversize, malformed, off-link, stale, and resource-limited datagrams. A brief
carrier loss preserves the service state. A LAN reset discards the old
backbone state and enables discovery on the new link.

The router calls the supplied core lock functions from task context. It may call
the wake function with the core lock held, so that one must not block.

Initialize the router on the task that owns the OpenThread node.

```zig
const BorderRouter = @import("thread_border_router").BorderRouter;

// Keep the node, router and backbone at stationary addresses.
var router: BorderRouter = undefined;
{
    const scope = node.enter();
    defer scope.leave();
    try router.init(node.instance, backbone, hooks);
    try router.start();
}

// Run on the OpenThread task when woken and at least every 100 ms.
node.process();
{
    const scope = node.enter();
    defer scope.leave();
    try router.process();
}
```

Supply a monotonic millisecond clock as `hooks.now_ms`. Schedule the owning
task when OpenThread signals work or the router invokes its wake hook. Keep a
periodic deadline even when neither has pending work. Use the same clock as
lwIP. Call `router.stop()` from a task when shutting down. Unregister any
application-owned mDNS services before calling it. It takes about six seconds,
in which the LAN is told three times that the routes end. Keep
processing OpenThread and the router while they send the goodbyes. When
`router.phase` reaches `.stopped`, call `router.deinit()` on the
OpenThread task inside the node's scope before releasing either netif.

Run the host tests with `zig build test`.

## IPv4 hosts and delegated prefixes

The OpenThread dependency defaults both `.nat64` and `.prefix_delegation`
to `.border_router`. Either can be set to false independently. When disabling
NAT64 also define `MICROZIG_NAT64 0` before including the hook header.
When disabling prefix delegation omit its UDP control block.

The IPv4 hook shares the backbone address with 32 OpenThread mappings.
The hook header limits automatic TCP ports to 32768–49150, UDP ports to
32768–49151 and randomized DNS source ports to 1024–49151. IPv4 ports and
ICMP echo identifiers 49152–65535 belong to the translator. Applications
must not explicitly bind those ports or choose those identifiers. The
compile-time checks cover lwIP's automatic choices only.
A mapping ends when the address changes, the LAN resets or routing stops.
A carrier outage shorter than ten seconds preserves mappings if the address
stays assigned. IPv4 fragments and ICMP errors do not cross the translator.
One 1280-byte receive slot holds a complete IP packet without Ethernet padding.
While occupied, further replies increment `translator.drops.full`. The task
uses its route collection scratch space for IPv4 output.

On a Thread node, use the router as the DNS server and allow NAT64 in the
OpenThread DNS client (`OT_DNS_NAT64_ALLOW`). When the AAAA lookup has no
address, the client can request A records and synthesize IPv6 addresses
with the preferred NAT64 prefix from Thread Network Data. Send IPv6 to
that result. The upstream proxy relays the DNS answers unchanged. For an
IPv4 literal use `otNat64SynthesizeIp6Address` on the node.

Leave UDP port 546 free on the backbone. The OpenThread DHCPv6 client
requests a prefix from port 547 and manages renewal, deprecation and
fallback to a local OMR prefix. Replies share the bounded service inbox
and its 1232-byte payload limit. No DHCPv6 server is required for local
Thread routing.

## Multicast across the backbone

With border routing and platform services enabled, OpenThread enables
`multicast_forwarding` by default. Set it to false on the OpenThread
dependency to omit the backbone router and forwarding. By default the router
registers its own groups. Set `multicast_registration = false` to turn that off
while retaining forwarding and registration for other devices. Reserve 75 additional MLD groups for listeners and one for
backbone TMF when enabled. The TMF socket also needs one UDP PCB.

Subscribe a Thread device with `otIp6SubscribeMulticastAddress`. After
registration, the primary backbone router joins the group on the LAN.
A LAN sender can then reach the subscribers with an IPv6 packet up to
1280 bytes. A Thread sender can reach LAN subscribers without a Thread
registration. Use a routable source, scope 4 or wider and a hop limit
of at least two. Discovery, neighbour discovery and listener control stay
local. Identical packets within three seconds may be suppressed.

The backbone must deliver joined multicast MAC addresses or all multicast.
A snooping switch needs an MLD querier and MLDv1 any-source report support.
Otherwise configure multicast flooding. The router holds 75 distinct groups.
When full, existing groups can refresh but a new group must retry later.
