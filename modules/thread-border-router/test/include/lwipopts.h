#ifndef THREAD_BORDER_ROUTER_TEST_LWIPOPTS_H
#define THREAD_BORDER_ROUTER_TEST_LWIPOPTS_H

#define NO_SYS 1
#if ENABLE_THREAD_HOOKS == 1 && __STDC_HOSTED__
#include <stddef.h>
#define LWIP_DHCP 1
void *fixture_allocate(size_t);
void *fixture_calloc(size_t, size_t);
void fixture_free(void *);
#define MEM_CUSTOM_ALLOCATOR 1
#define MEM_CUSTOM_MALLOC fixture_allocate
#define MEM_CUSTOM_CALLOC fixture_calloc
#define MEM_CUSTOM_FREE fixture_free
#endif
#define SYS_LIGHTWEIGHT_PROT 0
#define LWIP_SOCKET 0
#define LWIP_NETCONN 0
#define LWIP_IPV6 1
#define LWIP_DNS (ENABLE_THREAD_HOOKS != 5)
#define LWIP_IGMP 1
#define LWIP_NETIF_LOOPBACK 1
#define LWIP_HAVE_LOOPIF 0
#define LWIP_MULTICAST_TX_OPTIONS 1
#define IP_REASSEMBLY                       0
#define LWIP_IPV6_REASS                     0
#define LWIP_LOOPBACK_MAX_PBUFS             2
#define DNS_MAX_SOURCE_PORTS DNS_TABLE_SIZE
#define MEMP_NUM_UDP_PCB (4 + FIXTURE_FORWARDING + 4 + 2 + 4 + 1 + LWIP_DHCP + DNS_MAX_SOURCE_PORTS)
#define LWIP_IPV6_FORWARD 1
#if ENABLE_THREAD_HOOKS == 3
#define LWIP_SINGLE_NETIF 1
#define LWIP_IPV6_SCOPES 1
#endif
#define LWIP_IPV6_NUM_ADDRESSES 12
#define LWIP_MULTICAST_PING 1
#define LWIP_RAW 1
#define LWIP_IPV6_AUTOCONFIG 1
#define LWIP_NETIF_EXT_STATUS_CALLBACK 1
#if ENABLE_THREAD_HOOKS
#define LWIP_HOOK_FILENAME "fixture_hooks.h"
#include LWIP_HOOK_FILENAME
#endif
#define PBUF_POOL_SIZE 24
#if ENABLE_THREAD_HOOKS != 4
#define MEMP_NUM_ND6_QUEUE 4
#endif
#define MEMP_NUM_MLD6_GROUP (76 * FIXTURE_FORWARDING + 2 * LWIP_IPV6_NUM_ADDRESSES + 24 + 2 + 4)
#define LWIP_STATS 1

#endif
