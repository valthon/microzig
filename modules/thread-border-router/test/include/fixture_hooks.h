#if ENABLE_THREAD_HOOKS != 2
#include "thread_border_router_hooks.h"
#endif
/* The application can also define independent lwIP hooks here. */
#define LWIP_HOOK_UNKNOWN_ETH_PROTOCOL(p, netif) ERR_VAL
