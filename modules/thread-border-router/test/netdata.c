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

otError thread_fixture_publish_nat64(otInstance *instance)
{
    otExternalRouteConfig route = {0};
    route.mPrefix.mPrefix.mFields.m8[0] = 0x20;
    route.mPrefix.mPrefix.mFields.m8[1] = 1;
    route.mPrefix.mLength = 96;
    route.mNat64 = true;
    route.mStable = true;
    route.mPreference = OT_ROUTE_PREFERENCE_HIGH;
    otError result = otBorderRouterAddRoute(instance, &route);
    return result == OT_ERROR_NONE ? otBorderRouterRegister(instance) : result;
}
