#include "common/settings.hpp"
#include "instance/instance.hpp"
#include "thread/key_manager.hpp"

extern "C" bool microzig_ot_read_stored_counter(otInstance *instance, uint32_t *counter)
{
    ot::Settings::NetworkInfo info;
    if (static_cast<ot::Instance *>(instance)->Get<ot::Settings>().Read(info) != OT_ERROR_NONE)
    {
        return false;
    }
    *counter = info.GetMacFrameCounter();
    return true;
}

extern "C" otError microzig_test_store_counters(otInstance *instance, uint32_t mac, uint32_t mle)
{
    auto &settings = static_cast<ot::Instance *>(instance)->Get<ot::Settings>();
    ot::Settings::NetworkInfo info;
    const otError error = settings.Read(info);
    if (error != OT_ERROR_NONE)
    {
        return error;
    }
    info.SetMacFrameCounter(mac);
    info.SetMleFrameCounter(mle);
    settings.Save(info);
    return OT_ERROR_NONE;
}

extern "C" bool microzig_test_stored_mle_counter(otInstance *instance, uint32_t *counter)
{
    ot::Settings::NetworkInfo info;
    if (static_cast<ot::Instance *>(instance)->Get<ot::Settings>().Read(info) != OT_ERROR_NONE)
    {
        return false;
    }
    *counter = info.GetMleFrameCounter();
    return true;
}

extern "C" void microzig_test_use_mle_counter(otInstance *instance)
{
    static_cast<ot::Instance *>(instance)->Get<ot::KeyManager>().IncrementMleFrameCounter();
}
