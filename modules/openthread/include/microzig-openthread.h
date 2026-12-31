// The OpenThread C API an application sees as `openthread.c`.
#include <openthread/instance.h>
#include <openthread/border_routing.h>
#include <openthread/nat64.h>
#include <openthread/border_agent.h>
#include <openthread/border_agent_ephemeral_key.h>
#include <openthread/dnssd_server.h>
#include <openthread/srp_server.h>
#include <openthread/netdata.h>
#include <openthread/platform/infra_if.h>
#include <openthread/platform/mdns_socket.h>
#include <openthread/mdns.h>
#include <openthread/platform/dns.h>
#include <openthread/platform/udp.h>
#include <openthread/random_crypto.h>
#include <openthread/dataset.h>
#include <openthread/commissioner.h>
#include <openthread/dataset_ftd.h>
#include <openthread/dns_client.h>
#include <openthread/link_metrics.h>
#include <openthread/icmp6.h>
#include <openthread/ip6.h>
#include <openthread/backbone_router_ftd.h>
#include <openthread/joiner.h>
#include <openthread/link.h>
#include <openthread/ping_sender.h>
#include <openthread/srp_client.h>
#include <openthread/tasklet.h>
#include <openthread/thread.h>
#include <openthread/thread_ftd.h>
#include <openthread/udp.h>
#include <openthread/platform/alarm-micro.h>
#include <openthread/platform/alarm-milli.h>
#include <openthread/platform/crypto.h>
#include <openthread/platform/entropy.h>
#include <openthread/platform/logging.h>
#include <openthread/platform/misc.h>
#include <openthread/platform/radio.h>
#include <openthread/platform/settings.h>
#include "abi-layout.h"

/* Bit-field-free views for Zig consumers of the routing tables. */
otError microzig_ot_next_on_mesh(otInstance *, otNetworkDataIterator *, otIp6Prefix *, bool *);
otError microzig_ot_next_external_route(otInstance *, otNetworkDataIterator *, otIp6Prefix *, int8_t *);
otError microzig_ot_next_infra_prefix(otInstance *, otBorderRoutingPrefixTableIterator *,
                                     otIp6Prefix *, otIp6Address *, bool *, int8_t *, uint32_t *);
