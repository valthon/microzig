#include "microzig-openthread.h"
#include <stddef.h>
#include <string.h>

#define LAYOUT_TYPES(T, U) \
    _Static_assert(sizeof(T) == sizeof(U), #T " size"); \
    _Static_assert(_Alignof(T) == _Alignof(U), #T " alignment")
#define OFFSET_FIELDS(T, a, U, b) \
    _Static_assert(offsetof(T, a) == offsetof(U, b), #T "." #a " offset")
#define LAYOUT(type) LAYOUT_TYPES(microzig_##type, ot##type)
#define OFFSET(type, field) OFFSET_FIELDS(microzig_##type, field, ot##type, field)

#define TRANSFER_FIELD(index, field) case index: previous = item.field; item.field = value; break

LAYOUT(LinkModeConfig);

uint32_t microzig_flags_LinkModeConfig(void *bytes, unsigned field, unsigned value)
{
    otLinkModeConfig item;
    memcpy(&item, bytes, sizeof(item));
    uint32_t previous;
    switch (field) {
    TRANSFER_FIELD(0, mRxOnWhenIdle);
    TRANSFER_FIELD(1, mDeviceType);
    TRANSFER_FIELD(2, mNetworkData);
    default: return 0;
    }
    memcpy(bytes, &item, sizeof(item));
    return previous;
}

LAYOUT(MessageInfo);
OFFSET(MessageInfo, mSockAddr);
OFFSET(MessageInfo, mPeerAddr);
OFFSET(MessageInfo, mSockPort);
OFFSET(MessageInfo, mPeerPort);
OFFSET(MessageInfo, mHopLimit);

uint32_t microzig_flags_MessageInfo(void *bytes, unsigned field, unsigned value)
{
    otMessageInfo item;
    memcpy(&item, bytes, sizeof(item));
    uint32_t previous;
    switch (field) {
    TRANSFER_FIELD(0, mEcn);
    TRANSFER_FIELD(1, mIsHostInterface);
    TRANSFER_FIELD(2, mAllowZeroHopLimit);
    TRANSFER_FIELD(3, mMulticastLoop);
    default: return 0;
    }
    memcpy(bytes, &item, sizeof(item));
    return previous;
}

LAYOUT(SecurityPolicy);
OFFSET(SecurityPolicy, mRotationTime);

uint32_t microzig_flags_SecurityPolicy(void *bytes, unsigned field, unsigned value)
{
    otSecurityPolicy item;
    memcpy(&item, bytes, sizeof(item));
    uint32_t previous;
    switch (field) {
    TRANSFER_FIELD(0, mObtainNetworkKeyEnabled);
    TRANSFER_FIELD(1, mNativeCommissioningEnabled);
    TRANSFER_FIELD(2, mRoutersEnabled);
    TRANSFER_FIELD(3, mExternalCommissioningEnabled);
    TRANSFER_FIELD(4, mCommercialCommissioningEnabled);
    TRANSFER_FIELD(5, mAutonomousEnrollmentEnabled);
    TRANSFER_FIELD(6, mNetworkKeyProvisioningEnabled);
    TRANSFER_FIELD(7, mTobleLinkEnabled);
    TRANSFER_FIELD(8, mNonCcmRoutersEnabled);
    TRANSFER_FIELD(9, mVersionThresholdForRouting);
    TRANSFER_FIELD(10, mReservedBit10Cleared);
    TRANSFER_FIELD(11, mReservedBit11Cleared);
    TRANSFER_FIELD(12, mReservedBit12Cleared);
    default: return 0;
    }
    memcpy(bytes, &item, sizeof(item));
    return previous;
}

LAYOUT(OperationalDataset);
OFFSET(OperationalDataset, mActiveTimestamp);
OFFSET(OperationalDataset, mPendingTimestamp);
OFFSET(OperationalDataset, mNetworkKey);
OFFSET(OperationalDataset, mNetworkName);
OFFSET(OperationalDataset, mExtendedPanId);
OFFSET(OperationalDataset, mMeshLocalPrefix);
OFFSET(OperationalDataset, mDelay);
OFFSET(OperationalDataset, mPanId);
OFFSET(OperationalDataset, mChannel);
OFFSET(OperationalDataset, mPskc);
OFFSET(OperationalDataset, mSecurityPolicy);
OFFSET(OperationalDataset, mChannelMask);
OFFSET(OperationalDataset, mComponents);

LAYOUT(NetifAddress);
OFFSET(NetifAddress, mAddress);
OFFSET(NetifAddress, mPrefixLength);
OFFSET(NetifAddress, mAddressOrigin);
OFFSET(NetifAddress, mNext);

uint32_t microzig_flags_NetifAddress(void *bytes, unsigned field, unsigned value)
{
    otNetifAddress item;
    memcpy(&item, bytes, sizeof(item));
    uint32_t previous;
    switch (field) {
    TRANSFER_FIELD(0, mPreferred);
    TRANSFER_FIELD(1, mValid);
    TRANSFER_FIELD(2, mScopeOverrideValid);
    TRANSFER_FIELD(3, mScopeOverride);
    TRANSFER_FIELD(4, mRloc);
    TRANSFER_FIELD(5, mMeshLocal);
    TRANSFER_FIELD(6, mSrpRegistered);
    default: return 0;
    }
    memcpy(bytes, &item, sizeof(item));
    return previous;
}

LAYOUT(ThreadLinkInfo);
OFFSET(ThreadLinkInfo, mPanId);
OFFSET(ThreadLinkInfo, mChannel);
OFFSET(ThreadLinkInfo, mRss);
OFFSET(ThreadLinkInfo, mLqi);
OFFSET(ThreadLinkInfo, mTimeSyncSeq);
OFFSET(ThreadLinkInfo, mNetworkTimeOffset);
OFFSET(ThreadLinkInfo, mRadioType);

uint32_t microzig_flags_ThreadLinkInfo(void *bytes, unsigned field, unsigned value)
{
    otThreadLinkInfo item;
    memcpy(&item, bytes, sizeof(item));
    uint32_t previous;
    switch (field) {
    TRANSFER_FIELD(0, mLinkSecurity);
    TRANSFER_FIELD(1, mIsDstPanIdBroadcast);
    default: return 0;
    }
    memcpy(bytes, &item, sizeof(item));
    return previous;
}

LAYOUT(Ip6AddressInfo);
OFFSET(Ip6AddressInfo, mAddress);
OFFSET(Ip6AddressInfo, mPrefixLength);

uint32_t microzig_flags_Ip6AddressInfo(void *bytes, unsigned field, unsigned value)
{
    otIp6AddressInfo item;
    memcpy(&item, bytes, sizeof(item));
    uint32_t previous;
    switch (field) {
    TRANSFER_FIELD(0, mScope);
    TRANSFER_FIELD(1, mPreferred);
    TRANSFER_FIELD(2, mMeshLocal);
    TRANSFER_FIELD(3, mIsLocator);
    default: return 0;
    }
    memcpy(bytes, &item, sizeof(item));
    return previous;
}

LAYOUT(NeighborInfo);
OFFSET(NeighborInfo, mExtAddress);
OFFSET(NeighborInfo, mAge);
OFFSET(NeighborInfo, mConnectionTime);
OFFSET(NeighborInfo, mRloc16);
OFFSET(NeighborInfo, mLinkFrameCounter);
OFFSET(NeighborInfo, mMleFrameCounter);
OFFSET(NeighborInfo, mLinkQualityIn);
OFFSET(NeighborInfo, mAverageRssi);
OFFSET(NeighborInfo, mLastRssi);
OFFSET(NeighborInfo, mLinkMargin);
OFFSET(NeighborInfo, mFrameErrorRate);
OFFSET(NeighborInfo, mMessageErrorRate);
OFFSET(NeighborInfo, mVersion);

uint32_t microzig_flags_NeighborInfo(void *bytes, unsigned field, unsigned value)
{
    otNeighborInfo item;
    memcpy(&item, bytes, sizeof(item));
    uint32_t previous;
    switch (field) {
    TRANSFER_FIELD(0, mRxOnWhenIdle);
    TRANSFER_FIELD(1, mFullThreadDevice);
    TRANSFER_FIELD(2, mFullNetworkData);
    TRANSFER_FIELD(3, mIsChild);
    default: return 0;
    }
    memcpy(bytes, &item, sizeof(item));
    return previous;
}

LAYOUT(RouterInfo);
OFFSET(RouterInfo, mExtAddress);
OFFSET(RouterInfo, mRloc16);
OFFSET(RouterInfo, mRouterId);
OFFSET(RouterInfo, mNextHop);
OFFSET(RouterInfo, mPathCost);
OFFSET(RouterInfo, mLinkQualityIn);
OFFSET(RouterInfo, mLinkQualityOut);
OFFSET(RouterInfo, mAge);
OFFSET(RouterInfo, mVersion);
OFFSET(RouterInfo, mCslClockAccuracy);
OFFSET(RouterInfo, mCslUncertainty);

uint32_t microzig_flags_RouterInfo(void *bytes, unsigned field, unsigned value)
{
    otRouterInfo item;
    memcpy(&item, bytes, sizeof(item));
    uint32_t previous;
    switch (field) {
    TRANSFER_FIELD(0, mAllocated);
    TRANSFER_FIELD(1, mLinkEstablished);
    default: return 0;
    }
    memcpy(bytes, &item, sizeof(item));
    return previous;
}

LAYOUT(ThreadDiscoveryRequestInfo);
OFFSET(ThreadDiscoveryRequestInfo, mExtAddress);

uint32_t microzig_flags_ThreadDiscoveryRequestInfo(void *bytes, unsigned field, unsigned value)
{
    otThreadDiscoveryRequestInfo item;
    memcpy(&item, bytes, sizeof(item));
    uint32_t previous;
    switch (field) {
    TRANSFER_FIELD(0, mVersion);
    TRANSFER_FIELD(1, mIsJoiner);
    default: return 0;
    }
    memcpy(bytes, &item, sizeof(item));
    return previous;
}

LAYOUT(ActiveScanResult);
OFFSET(ActiveScanResult, mExtAddress);
OFFSET(ActiveScanResult, mNetworkName);
OFFSET(ActiveScanResult, mExtendedPanId);
OFFSET(ActiveScanResult, mSteeringData);
OFFSET(ActiveScanResult, mPanId);
OFFSET(ActiveScanResult, mJoinerUdpPort);
OFFSET(ActiveScanResult, mChannel);
OFFSET(ActiveScanResult, mRssi);
OFFSET(ActiveScanResult, mLqi);

uint32_t microzig_flags_ActiveScanResult(void *bytes, unsigned field, unsigned value)
{
    otActiveScanResult item;
    memcpy(&item, bytes, sizeof(item));
    uint32_t previous;
    switch (field) {
    TRANSFER_FIELD(0, mVersion);
    TRANSFER_FIELD(1, mIsNative);
    TRANSFER_FIELD(2, mDiscover);
    TRANSFER_FIELD(3, mIsJoinable);
    default: return 0;
    }
    memcpy(bytes, &item, sizeof(item));
    return previous;
}

LAYOUT(LinkMetricsSeriesFlags);

uint32_t microzig_flags_LinkMetricsSeriesFlags(void *bytes, unsigned field, unsigned value)
{
    otLinkMetricsSeriesFlags item;
    memcpy(&item, bytes, sizeof(item));
    uint32_t previous;
    switch (field) {
    TRANSFER_FIELD(0, mLinkProbe);
    TRANSFER_FIELD(1, mMacData);
    TRANSFER_FIELD(2, mMacDataRequest);
    TRANSFER_FIELD(3, mMacAck);
    default: return 0;
    }
    memcpy(bytes, &item, sizeof(item));
    return previous;
}

LAYOUT(RadioFrame);
LAYOUT_TYPES(microzig_RadioTxInfo, __typeof__(((otRadioFrame *)0)->mInfo.mTxInfo));
LAYOUT_TYPES(microzig_RadioRxInfo, __typeof__(((otRadioFrame *)0)->mInfo.mRxInfo));
LAYOUT(LinkMetrics);
OFFSET_FIELDS(microzig_RadioFrame, psdu, otRadioFrame, mPsdu);
OFFSET_FIELDS(microzig_RadioFrame, length, otRadioFrame, mLength);
OFFSET_FIELDS(microzig_RadioFrame, channel, otRadioFrame, mChannel);
OFFSET_FIELDS(microzig_RadioFrame, radio_type, otRadioFrame, mRadioType);
OFFSET_FIELDS(microzig_RadioFrame, info, otRadioFrame, mInfo);
OFFSET_FIELDS(microzig_RadioFrame, info.tx.aes_key, otRadioFrame, mInfo.mTxInfo.mAesKey);
OFFSET_FIELDS(microzig_RadioFrame, info.tx.ie_info, otRadioFrame, mInfo.mTxInfo.mIeInfo);
OFFSET_FIELDS(microzig_RadioFrame, info.tx.delay_base_time, otRadioFrame, mInfo.mTxInfo.mTxDelayBaseTime);
OFFSET_FIELDS(microzig_RadioFrame, info.tx.delay, otRadioFrame, mInfo.mTxInfo.mTxDelay);
OFFSET_FIELDS(microzig_RadioFrame, info.tx.max_csma_backoffs, otRadioFrame, mInfo.mTxInfo.mMaxCsmaBackoffs);
OFFSET_FIELDS(microzig_RadioFrame, info.tx.max_frame_retries, otRadioFrame, mInfo.mTxInfo.mMaxFrameRetries);
OFFSET_FIELDS(microzig_RadioFrame, info.tx.rx_channel_after_tx_done, otRadioFrame, mInfo.mTxInfo.mRxChannelAfterTxDone);
OFFSET_FIELDS(microzig_RadioFrame, info.tx.power, otRadioFrame, mInfo.mTxInfo.mTxPower);
OFFSET_FIELDS(microzig_RadioFrame, info.tx.timestamp, otRadioFrame, mInfo.mTxInfo.mTimestamp);
OFFSET_FIELDS(microzig_RadioFrame, info.rx.timestamp, otRadioFrame, mInfo.mRxInfo.mTimestamp);
OFFSET_FIELDS(microzig_RadioFrame, info.rx.ack_frame_counter, otRadioFrame, mInfo.mRxInfo.mAckFrameCounter);
OFFSET_FIELDS(microzig_RadioFrame, info.rx.ack_key_id, otRadioFrame, mInfo.mRxInfo.mAckKeyId);
OFFSET_FIELDS(microzig_RadioFrame, info.rx.rssi, otRadioFrame, mInfo.mRxInfo.mRssi);
OFFSET_FIELDS(microzig_RadioFrame, info.rx.lqi, otRadioFrame, mInfo.mRxInfo.mLqi);

uint8_t microzig_radio_tx_flags(otRadioFrame *frame, uint8_t flags)
{
    uint8_t old = frame->mInfo.mTxInfo.mIsHeaderUpdated |
                  frame->mInfo.mTxInfo.mIsARetx << 1 |
                  frame->mInfo.mTxInfo.mCsmaCaEnabled << 2 |
                  frame->mInfo.mTxInfo.mCslPresent << 3 |
                  frame->mInfo.mTxInfo.mIsSecurityProcessed << 4;
    frame->mInfo.mTxInfo.mIsHeaderUpdated = flags & 1;
    frame->mInfo.mTxInfo.mIsARetx = flags & 2;
    frame->mInfo.mTxInfo.mCsmaCaEnabled = flags & 4;
    frame->mInfo.mTxInfo.mCslPresent = flags & 8;
    frame->mInfo.mTxInfo.mIsSecurityProcessed = flags & 16;
    return old;
}

uint8_t microzig_radio_rx_flags(otRadioFrame *frame, uint8_t flags)
{
    uint8_t old = frame->mInfo.mRxInfo.mAckedWithFramePending |
                  frame->mInfo.mRxInfo.mAckedWithSecEnhAck << 1;
    frame->mInfo.mRxInfo.mAckedWithFramePending = flags & 1;
    frame->mInfo.mRxInfo.mAckedWithSecEnhAck = flags & 2;
    return old;
}

uint8_t microzig_radio_metrics_bits(otLinkMetrics value)
{
    return value.mPduCount | value.mLqi << 1 | value.mLinkMargin << 2 |
           value.mRssi << 3 | value.mReserved << 4;
}

otLinkMetrics microzig_radio_metrics(uint8_t flags)
{
    return (otLinkMetrics){
        .mPduCount = flags & 1,
        .mLqi = flags & 2,
        .mLinkMargin = flags & 4,
        .mRssi = flags & 8,
        .mReserved = flags & 16,
    };
}

#if MICROZIG_OPENTHREAD_BORDER_ROUTER
#include <openthread/border_routing.h>
#if OPENTHREAD_CONFIG_BORDER_ROUTING_DHCP6_PD_ENABLE
otError microzig_ot_pd_prefix(otInstance *instance, otIp6Prefix *prefix)
{
    otBorderRoutingPrefixTableEntry entry;
    otError result = otBorderRoutingGetPdOmrPrefix(instance, &entry);
    if (result == OT_ERROR_NONE) *prefix = entry.mPrefix;
    return result;
}
#endif
#include <openthread/netdata.h>

otError microzig_ot_next_on_mesh(otInstance *instance, otNetworkDataIterator *iter, otIp6Prefix *prefix,
                                 bool *on_mesh)
{
    otBorderRouterConfig entry;
    otError result = otNetDataGetNextOnMeshPrefix(instance, iter, &entry);
    if (result == OT_ERROR_NONE)
    {
        *prefix = entry.mPrefix;
        *on_mesh = entry.mOnMesh;
    }
    return result;
}

otError microzig_ot_next_external_route(otInstance *instance, otNetworkDataIterator *iter, otIp6Prefix *prefix,
                                       int8_t *preference)
{
    otExternalRouteConfig entry;
    otError result = otNetDataGetNextRoute(instance, iter, &entry);
    if (result == OT_ERROR_NONE)
    {
        *prefix = entry.mPrefix;
        *preference = entry.mPreference;
    }
    return result;
}

otError microzig_ot_next_infra_prefix(otInstance *instance, otBorderRoutingPrefixTableIterator *iter,
                                     otIp6Prefix *prefix, otIp6Address *router, bool *on_link,
                                     int8_t *preference, uint32_t *lifetime)
{
    otBorderRoutingPrefixTableEntry entry;
    otError result = otBorderRoutingGetNextPrefixTableEntry(instance, iter, &entry);
    if (result == OT_ERROR_NONE)
    {
        *prefix = entry.mPrefix;
        *router = entry.mRouter.mAddress;
        *on_link = entry.mIsOnLink;
        *preference = entry.mIsOnLink ? 0 : entry.mRoutePreference;
        *lifetime = entry.mValidLifetime;
    }
    return result;
}
#endif
