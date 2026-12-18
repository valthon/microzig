#ifndef LWIP_LWIPOPTS_H
#define LWIP_LWIPOPTS_H

#define NO_SYS                  0
#define SYS_LIGHTWEIGHT_PROT    1

#define LWIP_TCPIP_CORE_LOCKING 1
/* RX goes through the tcpip thread's mailbox, ESP-IDF's default input path
 * (CONFIG_LWIP_TCPIP_CORE_LOCKING_INPUT n): the Wi-Fi task only queues the
 * packet and never waits on the core lock. The thread's priority (2, from
 * sys_thread_new) and TCPIP_MBOX_SIZE (16) stay below IDF's 18 and 32. */
#define LWIP_TCPIP_CORE_LOCKING_INPUT 0

#define LWIP_IPV4 1
#ifndef LWIP_IPV6
#define LWIP_IPV6 1
#endif
#define LWIP_UDP 1
#ifndef LWIP_TCP
#define LWIP_TCP 1
#endif
#define LWIP_DHCP 1
#define LWIP_IGMP LWIP_IPV4
#define LWIP_ICMP LWIP_IPV4
#ifndef LWIP_DNS
#define LWIP_DNS LWIP_UDP
#endif
#define LWIP_MDNS_RESPONDER LWIP_UDP

#define MEM_LIBC_MALLOC         1
#define MEMP_MEM_MALLOC         1
#define MEM_ALIGNMENT           4

#define TCPIP_THREAD_NAME       "lwip_tcpip"
// #define TCPIP_THREAD_STACKSIZE  1024
// #define TCPIP_THREAD_PRIO       3

#define TCPIP_MBOX_SIZE           16
#define DEFAULT_RAW_RECVMBOX_SIZE 16
#define DEFAULT_UDP_RECVMBOX_SIZE 16
#define DEFAULT_TCP_RECVMBOX_SIZE 16
#define DEFAULT_ACCEPTMBOX_SIZE   16

#define LWIP_NETIF_API 1
#define LWIP_NETIF_STATUS_CALLBACK 1

#endif
