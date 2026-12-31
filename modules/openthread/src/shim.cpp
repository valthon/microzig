#include "common/settings.hpp"
#include "instance/instance.hpp"
#include "thread/key_manager.hpp"
#include "thread/mle.hpp"
#include <mbedtls/aes.h>
#include <string.h>

// A node that never attached stores nothing: it boots with a new extended address.
extern "C" void microzig_ot_store(otInstance *instance)
{
    static_cast<ot::Instance *>(instance)->Get<ot::Mle::Mle>().Store();
}

extern "C" uint32_t microzig_ot_frame_counter(otInstance *instance)
{
    return static_cast<ot::Instance *>(instance)->Get<ot::KeyManager>().GetMaximumMacFrameCounter();
}

// Mle::Store adds its margin in 32 bits. Even a reset counter is stored as the margin, so less has wrapped.
extern "C" bool microzig_ot_counters_wrapped(const uint8_t *value, uint16_t length)
{
    ot::Settings::NetworkInfo info;
    if (length != sizeof(info))
    {
        return true;
    }
    memcpy(&info, value, sizeof(info));
    return info.GetMacFrameCounter() < OPENTHREAD_CONFIG_STORE_FRAME_COUNTER_AHEAD ||
           info.GetMleFrameCounter() < OPENTHREAD_CONFIG_STORE_FRAME_COUNTER_AHEAD;
}

extern "C" otError microzig_ot_aes_init(otCryptoContext *context)
{
    if (context->mContextSize < sizeof(mbedtls_aes_context))
    {
        return OT_ERROR_INVALID_ARGS;
    }
    mbedtls_aes_init(static_cast<mbedtls_aes_context *>(context->mContext));
    return OT_ERROR_NONE;
}

extern "C" otError microzig_ot_aes_set_key(otCryptoContext *context, const uint8_t *key)
{
    return mbedtls_aes_setkey_enc(static_cast<mbedtls_aes_context *>(context->mContext), key, 128) == 0
               ? OT_ERROR_NONE
               : OT_ERROR_FAILED;
}

extern "C" otError microzig_ot_aes_encrypt(otCryptoContext *context, const uint8_t *input, uint8_t *output)
{
    return mbedtls_aes_crypt_ecb(static_cast<mbedtls_aes_context *>(context->mContext),
                                 MBEDTLS_AES_ENCRYPT, input, output) == 0
               ? OT_ERROR_NONE
               : OT_ERROR_FAILED;
}

extern "C" otError microzig_ot_aes_free(otCryptoContext *context)
{
    mbedtls_aes_free(static_cast<mbedtls_aes_context *>(context->mContext));
    return OT_ERROR_NONE;
}

#if OPENTHREAD_CONFIG_NAT64_TRANSLATOR_ENABLE
// Use the same Network Data selection as the DNS client, including ties.
extern "C" bool microzig_ot_preferred_nat64(otInstance *instance, otIp6Prefix *prefix)
{
    ot::NetworkData::ExternalRouteConfig route;
    auto &leader = static_cast<ot::Instance *>(instance)->Get<ot::NetworkData::Leader>();
    if (leader.FindPreferredNat64Prefix(route) != ot::kErrorNone)
    {
        return false;
    }
    *prefix = route.mPrefix;
    return true;
}
#endif
