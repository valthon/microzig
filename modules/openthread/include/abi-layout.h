#ifndef MICROZIG_OPENTHREAD_ABI_LAYOUT_H
#define MICROZIG_OPENTHREAD_ABI_LAYOUT_H

// Byte-level layout witnesses shared by C static assertions and Zig.
typedef struct microzig_LinkModeConfig {
    uint8_t flags;
} microzig_LinkModeConfig;

uint32_t microzig_flags_LinkModeConfig(void *bytes, unsigned field, unsigned value);

typedef struct microzig_MessageInfo {
    otIp6Address mSockAddr;
    otIp6Address mPeerAddr;
    uint16_t mSockPort;
    uint16_t mPeerPort;
    uint8_t mHopLimit;
    uint8_t flags;
} microzig_MessageInfo;

uint32_t microzig_flags_MessageInfo(void *bytes, unsigned field, unsigned value);

typedef struct microzig_SecurityPolicy {
    uint16_t mRotationTime;
    uint16_t flags;
} microzig_SecurityPolicy;

uint32_t microzig_flags_SecurityPolicy(void *bytes, unsigned field, unsigned value);

typedef struct microzig_OperationalDataset {
    otTimestamp mActiveTimestamp;
    otTimestamp mPendingTimestamp;
    otNetworkKey mNetworkKey;
    otNetworkName mNetworkName;
    otExtendedPanId mExtendedPanId;
    otMeshLocalPrefix mMeshLocalPrefix;
    uint32_t mDelay;
    otPanId mPanId;
    uint16_t mChannel;
    otPskc mPskc;
    microzig_SecurityPolicy mSecurityPolicy;
    otChannelMask mChannelMask;
    otOperationalDatasetComponents mComponents;
} microzig_OperationalDataset;

typedef struct microzig_NetifAddress {
    otIp6Address mAddress;
    uint8_t mPrefixLength;
    uint8_t mAddressOrigin;
    uint16_t flags;
    const struct microzig_NetifAddress *mNext;
} microzig_NetifAddress;

uint32_t microzig_flags_NetifAddress(void *bytes, unsigned field, unsigned value);

typedef struct microzig_ThreadLinkInfo {
    uint16_t mPanId;
    uint8_t mChannel;
    int8_t mRss;
    uint8_t mLqi;
    uint8_t flags;
    uint8_t mTimeSyncSeq;
    int64_t mNetworkTimeOffset;
    uint8_t mRadioType;
} microzig_ThreadLinkInfo;

uint32_t microzig_flags_ThreadLinkInfo(void *bytes, unsigned field, unsigned value);

typedef struct microzig_Ip6AddressInfo {
    const otIp6Address *mAddress;
    uint8_t mPrefixLength;
    uint8_t flags;
} microzig_Ip6AddressInfo;

uint32_t microzig_flags_Ip6AddressInfo(void *bytes, unsigned field, unsigned value);

typedef struct {
    otExtAddress mExtAddress;
    uint32_t mAge;
    uint32_t mConnectionTime;
    uint16_t mRloc16;
    uint32_t mLinkFrameCounter;
    uint32_t mMleFrameCounter;
    uint8_t mLinkQualityIn;
    int8_t mAverageRssi;
    int8_t mLastRssi;
    uint8_t mLinkMargin;
    uint16_t mFrameErrorRate;
    uint16_t mMessageErrorRate;
    uint16_t mVersion;
    uint8_t flags;
} microzig_NeighborInfo;
uint32_t microzig_flags_NeighborInfo(void *bytes, unsigned field, unsigned value);

typedef struct {
    otExtAddress mExtAddress;
    uint16_t mRloc16;
    uint8_t mRouterId;
    uint8_t mNextHop;
    uint8_t mPathCost;
    uint8_t mLinkQualityIn;
    uint8_t mLinkQualityOut;
    uint8_t mAge;
    uint8_t flags;
    uint8_t mVersion;
    uint8_t mCslClockAccuracy;
    uint8_t mCslUncertainty;
} microzig_RouterInfo;
uint32_t microzig_flags_RouterInfo(void *bytes, unsigned field, unsigned value);

typedef struct {
    otExtAddress mExtAddress;
    uint8_t flags;
} microzig_ThreadDiscoveryRequestInfo;
uint32_t microzig_flags_ThreadDiscoveryRequestInfo(void *bytes, unsigned field, unsigned value);

typedef struct {
    _Alignas(4) otExtAddress mExtAddress;
    otNetworkName mNetworkName;
    otExtendedPanId mExtendedPanId;
    otSteeringData mSteeringData;
    uint16_t mPanId;
    uint16_t mJoinerUdpPort;
    uint8_t mChannel;
    int8_t mRssi;
    uint8_t mLqi;
    uint8_t flags;
} microzig_ActiveScanResult;
uint32_t microzig_flags_ActiveScanResult(void *bytes, unsigned field, unsigned value);

typedef struct {
    uint8_t flags;
} microzig_LinkMetricsSeriesFlags;
uint32_t microzig_flags_LinkMetricsSeriesFlags(void *bytes, unsigned field, unsigned value);

/* The ordinary fields and the storage occupied by each group of bool bitfields. */
typedef struct {
    const otMacKeyMaterial *aes_key;
    otRadioIeInfo *ie_info;
    uint32_t delay_base_time, delay;
    uint8_t max_csma_backoffs, max_frame_retries, rx_channel_after_tx_done;
    int8_t power;
    uint8_t flags;
    uint64_t timestamp;
} microzig_RadioTxInfo;

typedef struct {
    uint64_t timestamp;
    uint32_t ack_frame_counter;
    uint8_t ack_key_id;
    int8_t rssi;
    uint8_t lqi, flags;
} microzig_RadioRxInfo;

typedef union {
    microzig_RadioTxInfo tx;
    microzig_RadioRxInfo rx;
} microzig_RadioFrameInfo;

typedef struct {
    uint8_t flags;
} microzig_LinkMetrics;

typedef struct {
    uint8_t *psdu;
    uint16_t length;
    uint8_t channel, radio_type;
    microzig_RadioFrameInfo info;
} microzig_RadioFrame;

#endif
