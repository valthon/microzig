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

#endif
