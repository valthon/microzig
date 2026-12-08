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
