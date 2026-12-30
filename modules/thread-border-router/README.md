# Thread border router

Connects an OpenThread full Thread device to an Ethernet-like lwIP netif for
IPv6 routing. The module learns routes from Thread Network Data and backbone
Router Advertisements. Thread stays up during backbone outages.

Build the `openthread` dependency with `.border_router = true`. Import that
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

Include `LWIP_HOOK_FILENAME` from `lwipopts.h` after defining the options.
An application hook header can include `thread_border_router_hooks.h` alongside
its other hooks.

The backbone netif needs `NETIF_FLAG_MLD6`, a six-byte Ethernet address, and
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
mirrored Thread groups, backbone ff02::2, and all other application and
lwIP memberships. Count a group separately on each netif. With 12 IPv6
slots on each of the two netifs, reserve at least 49 entries before adding
other memberships. lwIP does not retry a solicited-node join that fails
during address detection.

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
lwIP. Call `router.stop()` from a task when shutting down. It takes about six
seconds, in which the LAN is told three times that the routes end. Keep processing until
`router.phase` reaches `.stopped`, then call `router.deinit()` on the
OpenThread task inside the node's scope before releasing either netif.

Run the host tests with `zig build test`.
