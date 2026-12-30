#ifndef MICROZIG_ROUTER_LWIPOPTS_H
#define MICROZIG_ROUTER_LWIPOPTS_H

#include "lwipopts_common.h"

#undef MEMP_MEM_MALLOC
#define MEMP_MEM_MALLOC                    0
#define LWIP_IPV6_SCOPES                    1
#define LWIP_IPV6_FORWARD                   1
#define LWIP_IPV6_AUTOCONFIG                1
#define LWIP_IPV6_NUM_ADDRESSES             12
#define LWIP_IPV6_ADDRESS_LIFETIMES         1
#define LWIP_SINGLE_NETIF                   0
#define LWIP_IPV6_MLD                       1
#define LWIP_MULTICAST_PING                 1
#define LWIP_NETIF_EXT_STATUS_CALLBACK      1
/* Two sets of 12 solicited-node groups, 24 mirrored groups and ff02::2. */
#define MEMP_NUM_MLD6_GROUP                 52
/* The access point sends what it kept for the station while 802.15.4 had the radio in one burst, and
 * the Wi-Fi task queues all of it before lwIP's task runs. 32 frames is ESP-IDF's default for the
 * mailbox. A fixed pool also needs a message for each. */
#undef TCPIP_MBOX_SIZE
#define TCPIP_MBOX_SIZE                     32
#define MEMP_NUM_TCPIP_MSG_INPKT            32
/* Most frames are short, so many small buffers hold more of them than few large ones. */
#define PBUF_POOL_SIZE                      48
#define PBUF_POOL_BUFSIZE                   256
/* At most half of the pool waits for a neighbour, so that its answer can still be received. */
#define MEMP_NUM_ND6_QUEUE                  4
#define LWIP_HOOK_FILENAME "thread_border_router_hooks.h"
#include LWIP_HOOK_FILENAME

#endif
