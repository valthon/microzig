// The OpenThread C API an application sees as `openthread.c`.
#include <openthread/instance.h>
#include <openthread/dataset.h>
#include <openthread/commissioner.h>
#include <openthread/dataset_ftd.h>
#include <openthread/dns_client.h>
#include <openthread/link_metrics.h>
#include <openthread/icmp6.h>
#include <openthread/ip6.h>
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

#if defined(MICROZIG_ECP_STEPS)
#include <mbedtls/ecp.h>
#include <mbedtls/error.h>
#endif
#if defined(MBEDTLS_SHA256_ALT)
#include <mbedtls/sha256.h>
#endif

#if defined(MICROZIG_CRYPTO_SELF_TEST)
#include <mbedtls/ecdsa.h>
#include <mbedtls/ecjpake.h>
#include <mbedtls/hkdf.h>
#endif
