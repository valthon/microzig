#include <openthread/link_raw.h>

#include "instance/instance.hpp"
#include "ncp/ncp_base.hpp"

extern "C" bool microzig_ot_rcp_adapter_can_transmit(otInstance *instance);

extern "C" bool microzig_ot_rcp_submac_busy(otInstance *instance)
{
    return ot::AsCoreType(instance).Get<ot::Mac::SubMac>().IsTransmittingOrScanning();
}

extern "C" otRadioFrame *microzig_ot_rcp_transmit_buffer(otInstance *instance)
{
    // STREAM_RAW decodes into this buffer before LinkRaw::Transmit can reject
    // a second request. Keep the first frame intact even between retries.
    if (microzig_ot_rcp_submac_busy(instance) || !microzig_ot_rcp_adapter_can_transmit(instance))
    {
        return nullptr;
    }
    return otLinkRawGetTransmitBuffer(instance);
}

extern "C" bool microzig_ot_rcp_can_log()
{
    return !ot::Ncp::NcpBase::GetNcpInstance()->ShouldDeferHostSend();
}

extern "C" bool microzig_ot_rcp_radio_available(otInstance *instance);
extern "C" void microzig_ot_rcp_before_phy_disable(otInstance *instance);

extern "C" otError microzig_ot_rcp_set_receive_done(otInstance *instance, otLinkRawReceiveDone callback)
{
    if (callback != nullptr && !microzig_ot_rcp_radio_available(instance))
    {
        return OT_ERROR_FAILED;
    }
    if (callback == nullptr) microzig_ot_rcp_before_phy_disable(instance);
    return otLinkRawSetReceiveDone(instance, callback);
}

extern "C" void microzig_ot_rcp_clear_link_raw(otInstance *instance)
{
    static_cast<void>(otLinkRawSetReceiveDone(instance, nullptr));
}
