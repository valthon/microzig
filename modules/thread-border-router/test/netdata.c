#include <openthread/border_router.h>

otError thread_fixture_add_off_mesh_prefix(otInstance *instance, const otIp6Address *address)
{
    otBorderRouterConfig config = {0};
    otError result;
    config.mPrefix.mPrefix = *address;
    config.mPrefix.mLength = 64;
    config.mStable = true;
    result = otBorderRouterAddOnMeshPrefix(instance, &config);
    return result == OT_ERROR_NONE ? otBorderRouterRegister(instance) : result;
}
