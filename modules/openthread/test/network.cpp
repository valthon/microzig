#include <string.h>
#include <openthread/border_router.h>
#include <openthread/ip6.h>
#include "common/settings.hpp"
#include "instance/instance.hpp"
#include "thread/key_manager.hpp"
#include <openthread/link_metrics.h>
#include <string.h>

extern "C" bool microzig_test_kek(otInstance *instance, uint8_t *key)
{
    auto &manager = static_cast<ot::Instance *>(instance)->Get<ot::KeyManager>();
    if (!manager.IsKekSet())
    {
        return false;
    }

    const auto &kek = manager.GetKek().GetKey();
    memcpy(key, kek.m8, sizeof(kek.m8));
    return true;
}

extern "C" void microzig_test_rssi_report(void *context, int8_t rssi);

static void report_rssi(otShortAddress, const otExtAddress *, const otLinkMetricsValues *values, void *context)
{
    if (values->mMetrics.mRssi)
    {
        microzig_test_rssi_report(context, values->mRssiValue);
    }
}

extern "C" otError microzig_test_probe(otInstance *instance, const otIp6Address *peer, void *context)
{
    otLinkMetrics metrics = {};
    metrics.mRssi = true;
    return otLinkMetricsConfigEnhAckProbing(instance, peer, OT_LINK_METRICS_ENH_ACK_REGISTER, &metrics,
                                           nullptr, nullptr, report_rssi, context);
}

extern "C" bool microzig_test_stored_sequence(otInstance *instance, uint32_t *sequence)
{
    ot::Settings::NetworkInfo info;
    if (static_cast<ot::Instance *>(instance)->Get<ot::Settings>().Read(info) != OT_ERROR_NONE)
    {
        return false;
    }

    *sequence = info.GetKeySequence();
    return true;
}

// The prefix is fd00:abcd::/64, flagged as a border router flags the one it routes.
extern "C" otError microzig_test_publish_prefix(otInstance *instance)
{
    otBorderRouterConfig config = {};
    config.mPrefix.mPrefix.mFields.m8[0] = 0xfd;
    config.mPrefix.mPrefix.mFields.m8[2] = 0xab;
    config.mPrefix.mPrefix.mFields.m8[3] = 0xcd;
    config.mPrefix.mLength = 64;
    config.mPreferred = config.mSlaac = config.mOnMesh = config.mStable = true;
    otError error = otBorderRouterAddOnMeshPrefix(instance, &config);
    return error == OT_ERROR_NONE ? otBorderRouterRegister(instance) : error;
}

extern "C" bool microzig_test_routed_address(otInstance *instance, otIp6Address *found)
{
    const uint8_t prefix[8] = {0xfd, 0, 0xab, 0xcd};
    for (const otNetifAddress *address = otIp6GetUnicastAddresses(instance); address; address = address->mNext)
        if (memcmp(address->mAddress.mFields.m8, prefix, sizeof(prefix)) == 0 && address->mValid)
        {
            *found = address->mAddress;
            return true;
        }
    return false;
}
