#ifndef THREAD_BORDER_ROUTER_HOOKS_H
#define THREAD_BORDER_ROUTER_HOOKS_H

/* Include through LWIP_HOOK_FILENAME from lwipopts.h as well as lwIP C. */
#define MICROZIG_THREAD_BORDER_ROUTER_HOOKS 1
struct ip6_addr;
struct netif;
struct pbuf;

struct netif *microzig_thread_ip6_route(const struct ip6_addr *src, const struct ip6_addr *dest);
const struct ip6_addr *microzig_thread_nd6_get_gw(struct netif *netif, const struct ip6_addr *dest);
int microzig_thread_ip6_input(struct pbuf *p, struct netif *netif);

#define LWIP_HOOK_IP6_ROUTE microzig_thread_ip6_route
#define LWIP_HOOK_ND6_GET_GW microzig_thread_nd6_get_gw
#define LWIP_HOOK_IP6_INPUT microzig_thread_ip6_input
#ifndef MICROZIG_NAT64
#define MICROZIG_NAT64 1
#endif
#if MICROZIG_NAT64
int microzig_thread_ip4_input(struct pbuf *, struct netif *);
#define LWIP_HOOK_IP4_INPUT microzig_thread_ip4_input
#define UDP_LOCAL_PORT_RANGE_START 0x8000
#define UDP_LOCAL_PORT_RANGE_END 0xbfff
#define TCP_LOCAL_PORT_RANGE_START 0x8000
#define TCP_LOCAL_PORT_RANGE_END 0xbfff
#define UDP_ENSURE_LOCAL_PORT_RANGE(port) (((port) & 0x3fff) + 0x8000)
/* tcp_new_port increments before comparing with END. Never seed it at END. */
#define TCP_ENSURE_LOCAL_PORT_RANGE(port) (((port) % 0x3fff) + 0x8000)
#define DNS_PORT_ALLOWED(port) ((port) >= 1024 && (port) < 0xc000)
#endif

#endif
