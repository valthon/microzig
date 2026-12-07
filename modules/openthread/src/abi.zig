//! C types that translate-c cannot express because of bitfields.
const c = @import("c");

pub const LinkModeConfig = extern struct {
    flags: packed struct(u8) {
        rx_on_when_idle: bool = false,
        device_type: bool = false,
        network_data: bool = false,
        reserved: u5 = 0,
    } = .{},
};

pub const MessageInfo = extern struct {
    mSockAddr: c.otIp6Address,
    mPeerAddr: c.otIp6Address,
    mSockPort: u16,
    mPeerPort: u16,
    mHopLimit: u8,
    flags: packed struct(u8) {
        ecn: u2 = 0,
        is_host_interface: bool = false,
        allow_zero_hop_limit: bool = false,
        multicast_loop: bool = false,
        reserved: u3 = 0,
    } = .{},
};

pub const SecurityPolicy = extern struct {
    mRotationTime: u16,
    flags: packed struct(u16) {
        obtain_network_key_enabled: bool = false,
        native_commissioning_enabled: bool = false,
        routers_enabled: bool = false,
        external_commissioning_enabled: bool = false,
        commercial_commissioning_enabled: bool = false,
        autonomous_enrollment_enabled: bool = false,
        network_key_provisioning_enabled: bool = false,
        toble_link_enabled: bool = false,
        non_ccm_routers_enabled: bool = false,
        version_threshold_for_routing: u3 = 0,
        reserved_bit10_cleared: bool = false,
        reserved_bit11_cleared: bool = false,
        reserved_bit12_cleared: bool = false,
        reserved: bool = false,
    } = .{},
};

pub const OperationalDataset = extern struct {
    mActiveTimestamp: c.otTimestamp,
    mPendingTimestamp: c.otTimestamp,
    mNetworkKey: c.otNetworkKey,
    mNetworkName: c.otNetworkName,
    mExtendedPanId: c.otExtendedPanId,
    mMeshLocalPrefix: c.otMeshLocalPrefix,
    mDelay: u32,
    mPanId: c.otPanId,
    mChannel: u16,
    mPskc: c.otPskc,
    mSecurityPolicy: SecurityPolicy,
    mChannelMask: c.otChannelMask,
    mComponents: c.otOperationalDatasetComponents,
};

pub const NetifAddress = extern struct {
    mAddress: c.otIp6Address,
    mPrefixLength: u8,
    mAddressOrigin: u8,
    flags: packed struct(u16) {
        preferred: bool = false,
        valid: bool = false,
        scope_override_valid: bool = false,
        scope_override: u4 = 0,
        rloc: bool = false,
        mesh_local: bool = false,
        srp_registered: bool = false,
        reserved: u6 = 0,
    } = .{},
    mNext: ?*const NetifAddress,
};

pub const ThreadLinkInfo = extern struct {
    mPanId: u16,
    mChannel: u8,
    mRss: i8,
    mLqi: u8,
    flags: packed struct(u8) {
        link_security: bool = false,
        is_dst_pan_id_broadcast: bool = false,
        reserved: u6 = 0,
    } = .{},
    mTimeSyncSeq: u8,
    mNetworkTimeOffset: i64,
    mRadioType: u8,
};

pub const Ip6AddressInfo = extern struct {
    mAddress: ?*const c.otIp6Address,
    mPrefixLength: u8,
    flags: packed struct(u8) {
        scope: u4 = 0,
        preferred: bool = false,
        mesh_local: bool = false,
        is_locator: bool = false,
        reserved: bool = false,
    } = .{},
};

pub const NeighborInfo = extern struct {
    mExtAddress: c.otExtAddress,
    mAge: u32,
    mConnectionTime: u32,
    mRloc16: u16,
    mLinkFrameCounter: u32,
    mMleFrameCounter: u32,
    mLinkQualityIn: u8,
    mAverageRssi: i8,
    mLastRssi: i8,
    mLinkMargin: u8,
    mFrameErrorRate: u16,
    mMessageErrorRate: u16,
    mVersion: u16,
    flags: packed struct(u8) {
        rx_on_when_idle: bool = false,
        full_thread_device: bool = false,
        full_network_data: bool = false,
        is_child: bool = false,
        reserved: u4 = 0,
    } = .{},
};

pub const RouterInfo = extern struct {
    mExtAddress: c.otExtAddress,
    mRloc16: u16,
    mRouterId: u8,
    mNextHop: u8,
    mPathCost: u8,
    mLinkQualityIn: u8,
    mLinkQualityOut: u8,
    mAge: u8,
    flags: packed struct(u8) {
        allocated: bool = false,
        link_established: bool = false,
        reserved: u6 = 0,
    } = .{},
    mVersion: u8,
    mCslClockAccuracy: u8,
    mCslUncertainty: u8,
};

pub const ThreadDiscoveryRequestInfo = extern struct {
    mExtAddress: c.otExtAddress,
    flags: packed struct(u8) {
        version: u4 = 0,
        is_joiner: bool = false,
        reserved: u3 = 0,
    } = .{},
};

pub const ActiveScanResult = extern struct {
    mExtAddress: c.otExtAddress align(4),
    mNetworkName: c.otNetworkName,
    mExtendedPanId: c.otExtendedPanId,
    mSteeringData: c.otSteeringData,
    mPanId: u16,
    mJoinerUdpPort: u16,
    mChannel: u8,
    mRssi: i8,
    mLqi: u8,
    flags: packed struct(u8) {
        version: u4 = 0,
        is_native: bool = false,
        discover: bool = false,
        is_joinable: bool = false,
        reserved: u1 = 0,
    } = .{},
};

pub const LinkMetricsSeriesFlags = extern struct {
    flags: packed struct(u8) {
        link_probe: bool = false,
        mac_data: bool = false,
        mac_data_request: bool = false,
        mac_ack: bool = false,
        reserved: u4 = 0,
    } = .{},
};

pub extern fn otThreadGetLinkMode(instance: *c.otInstance) LinkModeConfig;
pub extern fn otThreadSetLinkMode(instance: *c.otInstance, mode: LinkModeConfig) c.otError;
pub extern fn otDatasetCreateNewNetwork(instance: *c.otInstance, dataset: *OperationalDataset) c.otError;
pub extern fn otDatasetGetActive(instance: *c.otInstance, dataset: *OperationalDataset) c.otError;
pub extern fn otDatasetSetActive(instance: *c.otInstance, dataset: *const OperationalDataset) c.otError;
pub extern fn otDatasetGetPending(instance: *c.otInstance, dataset: *OperationalDataset) c.otError;
pub extern fn otDatasetSetPending(instance: *c.otInstance, dataset: *const OperationalDataset) c.otError;
pub extern fn otDatasetConvertToTlvs(dataset: *const OperationalDataset, tlvs: *c.otOperationalDatasetTlvs) void;
pub extern fn otDatasetParseTlvs(tlvs: *const c.otOperationalDatasetTlvs, dataset: *OperationalDataset) c.otError;
pub extern fn otDatasetUpdateTlvs(dataset: *const OperationalDataset, tlvs: *c.otOperationalDatasetTlvs) c.otError;
pub extern fn otIp6AddUnicastAddress(instance: *c.otInstance, address: *const NetifAddress) c.otError;
pub extern fn otIp6GetUnicastAddresses(instance: *c.otInstance) ?*const NetifAddress;

pub extern fn otIp6SetAddressCallback(instance: *c.otInstance, callback: ?*const fn (*const Ip6AddressInfo, bool, ?*anyopaque) callconv(.c) void, context: ?*anyopaque) void;
pub extern fn otUdpSend(instance: *c.otInstance, socket: *c.otUdpSocket, message: *c.otMessage, info: *const MessageInfo) c.otError;
pub extern fn otUdpSendDatagram(instance: *c.otInstance, message: *c.otMessage, info: *MessageInfo) c.otError;
pub extern fn otMessageGetThreadLinkInfo(message: *const c.otMessage, info: *ThreadLinkInfo) c.otError;

pub extern fn otThreadGetNextNeighborInfo(instance: *c.otInstance, iterator: *c.otNeighborInfoIterator, info: *NeighborInfo) c.otError;
pub extern fn otThreadGetNeighborInfoByRloc16(instance: *c.otInstance, rloc16: u16, info: *NeighborInfo) c.otError;
pub extern fn otThreadGetParentInfo(instance: *c.otInstance, info: *RouterInfo) c.otError;
pub extern fn otThreadGetRouterInfo(instance: *c.otInstance, router_id: u16, info: *RouterInfo) c.otError;
pub extern fn otThreadSetDiscoveryRequestCallback(instance: *c.otInstance, callback: ?*const fn (*const ThreadDiscoveryRequestInfo, ?*anyopaque) callconv(.c) void, context: ?*anyopaque) void;
pub extern fn otLinkActiveScan(instance: *c.otInstance, channels: u32, duration: u16, callback: ActiveScanCallback, context: ?*anyopaque) c.otError;
pub extern fn otThreadDiscover(instance: *c.otInstance, channels: u32, pan: c.otPanId, joiner: bool, filter: bool, callback: ActiveScanCallback, context: ?*anyopaque) c.otError;
pub extern fn otIp6Init(instance: *c.otInstance, unicast: ?[*]NetifAddress, unicast_len: u16, multicast: ?[*]c.otNetifMulticastAddress, multicast_len: u16) c.otError;
pub extern fn otIp6SelectSourceAddress(instance: *c.otInstance, info: *MessageInfo) c.otError;
pub extern fn otIcmp6SendEchoRequest(instance: *c.otInstance, message: *c.otMessage, info: *const MessageInfo, identifier: u16) c.otError;
pub extern fn otDatasetSendMgmtActiveSet(instance: *c.otInstance, dataset: *const OperationalDataset, tlvs: ?[*]const u8, length: u8, callback: c.otDatasetMgmtSetCallback, context: ?*anyopaque) c.otError;
pub extern fn otDatasetSendMgmtPendingSet(instance: *c.otInstance, dataset: *const OperationalDataset, tlvs: ?[*]const u8, length: u8, callback: c.otDatasetMgmtSetCallback, context: ?*anyopaque) c.otError;

pub const ActiveScanCallback = ?*const fn (?*ActiveScanResult, ?*anyopaque) callconv(.c) void;

comptime {
    check_layout(LinkModeConfig, c.microzig_LinkModeConfig);
    check_layout(MessageInfo, c.microzig_MessageInfo);
    check_layout(SecurityPolicy, c.microzig_SecurityPolicy);
    check_layout(OperationalDataset, c.microzig_OperationalDataset);
    check_layout(NetifAddress, c.microzig_NetifAddress);
    check_layout(ThreadLinkInfo, c.microzig_ThreadLinkInfo);
    check_layout(Ip6AddressInfo, c.microzig_Ip6AddressInfo);
    check_layout(NeighborInfo, c.microzig_NeighborInfo);
    check_layout(RouterInfo, c.microzig_RouterInfo);
    check_layout(ThreadDiscoveryRequestInfo, c.microzig_ThreadDiscoveryRequestInfo);
    check_layout(ActiveScanResult, c.microzig_ActiveScanResult);
    check_layout(LinkMetricsSeriesFlags, c.microzig_LinkMetricsSeriesFlags);
}

pub fn check_layout(comptime Zig: type, comptime C: type) void {
    if (@sizeOf(Zig) != @sizeOf(C) or @alignOf(Zig) != @alignOf(C))
        @compileError("OpenThread ABI size or alignment mismatch: " ++ @typeName(Zig));
    if (@typeInfo(Zig) == .@"struct") {
        for (@typeInfo(Zig).@"struct".field_names) |field| {
            if (@offsetOf(Zig, field) != @offsetOf(C, field))
                @compileError("OpenThread ABI field offset mismatch: " ++ field);
        }
    }
}

test "C and Zig agree on OpenThread bitfields" {
    const std = @import("std");
    var linkmodeconfig: LinkModeConfig = std.mem.zeroes(LinkModeConfig);
    try round_trip(c.microzig_flags_LinkModeConfig, &linkmodeconfig, "rx_on_when_idle", 0);
    try round_trip(c.microzig_flags_LinkModeConfig, &linkmodeconfig, "device_type", 1);
    try round_trip(c.microzig_flags_LinkModeConfig, &linkmodeconfig, "network_data", 2);
    var messageinfo: MessageInfo = std.mem.zeroes(MessageInfo);
    try round_trip(c.microzig_flags_MessageInfo, &messageinfo, "ecn", 0);
    try round_trip(c.microzig_flags_MessageInfo, &messageinfo, "is_host_interface", 1);
    try round_trip(c.microzig_flags_MessageInfo, &messageinfo, "allow_zero_hop_limit", 2);
    try round_trip(c.microzig_flags_MessageInfo, &messageinfo, "multicast_loop", 3);
    var securitypolicy: SecurityPolicy = std.mem.zeroes(SecurityPolicy);
    try round_trip(c.microzig_flags_SecurityPolicy, &securitypolicy, "obtain_network_key_enabled", 0);
    try round_trip(c.microzig_flags_SecurityPolicy, &securitypolicy, "native_commissioning_enabled", 1);
    try round_trip(c.microzig_flags_SecurityPolicy, &securitypolicy, "routers_enabled", 2);
    try round_trip(c.microzig_flags_SecurityPolicy, &securitypolicy, "external_commissioning_enabled", 3);
    try round_trip(c.microzig_flags_SecurityPolicy, &securitypolicy, "commercial_commissioning_enabled", 4);
    try round_trip(c.microzig_flags_SecurityPolicy, &securitypolicy, "autonomous_enrollment_enabled", 5);
    try round_trip(c.microzig_flags_SecurityPolicy, &securitypolicy, "network_key_provisioning_enabled", 6);
    try round_trip(c.microzig_flags_SecurityPolicy, &securitypolicy, "toble_link_enabled", 7);
    try round_trip(c.microzig_flags_SecurityPolicy, &securitypolicy, "non_ccm_routers_enabled", 8);
    try round_trip(c.microzig_flags_SecurityPolicy, &securitypolicy, "version_threshold_for_routing", 9);
    try round_trip(c.microzig_flags_SecurityPolicy, &securitypolicy, "reserved_bit10_cleared", 10);
    try round_trip(c.microzig_flags_SecurityPolicy, &securitypolicy, "reserved_bit11_cleared", 11);
    try round_trip(c.microzig_flags_SecurityPolicy, &securitypolicy, "reserved_bit12_cleared", 12);
    var netifaddress: NetifAddress = std.mem.zeroes(NetifAddress);
    try round_trip(c.microzig_flags_NetifAddress, &netifaddress, "preferred", 0);
    try round_trip(c.microzig_flags_NetifAddress, &netifaddress, "valid", 1);
    try round_trip(c.microzig_flags_NetifAddress, &netifaddress, "scope_override_valid", 2);
    try round_trip(c.microzig_flags_NetifAddress, &netifaddress, "scope_override", 3);
    try round_trip(c.microzig_flags_NetifAddress, &netifaddress, "rloc", 4);
    try round_trip(c.microzig_flags_NetifAddress, &netifaddress, "mesh_local", 5);
    try round_trip(c.microzig_flags_NetifAddress, &netifaddress, "srp_registered", 6);
    var threadlinkinfo: ThreadLinkInfo = std.mem.zeroes(ThreadLinkInfo);
    try round_trip(c.microzig_flags_ThreadLinkInfo, &threadlinkinfo, "link_security", 0);
    try round_trip(c.microzig_flags_ThreadLinkInfo, &threadlinkinfo, "is_dst_pan_id_broadcast", 1);
    var ip6addressinfo: Ip6AddressInfo = std.mem.zeroes(Ip6AddressInfo);
    try round_trip(c.microzig_flags_Ip6AddressInfo, &ip6addressinfo, "scope", 0);
    try round_trip(c.microzig_flags_Ip6AddressInfo, &ip6addressinfo, "preferred", 1);
    try round_trip(c.microzig_flags_Ip6AddressInfo, &ip6addressinfo, "mesh_local", 2);
    try round_trip(c.microzig_flags_Ip6AddressInfo, &ip6addressinfo, "is_locator", 3);
    var neighborinfo: NeighborInfo = std.mem.zeroes(NeighborInfo);
    try round_trip(c.microzig_flags_NeighborInfo, &neighborinfo, "rx_on_when_idle", 0);
    try round_trip(c.microzig_flags_NeighborInfo, &neighborinfo, "full_thread_device", 1);
    try round_trip(c.microzig_flags_NeighborInfo, &neighborinfo, "full_network_data", 2);
    try round_trip(c.microzig_flags_NeighborInfo, &neighborinfo, "is_child", 3);
    var routerinfo: RouterInfo = std.mem.zeroes(RouterInfo);
    try round_trip(c.microzig_flags_RouterInfo, &routerinfo, "allocated", 0);
    try round_trip(c.microzig_flags_RouterInfo, &routerinfo, "link_established", 1);
    var threaddiscoveryrequestinfo: ThreadDiscoveryRequestInfo = std.mem.zeroes(ThreadDiscoveryRequestInfo);
    try round_trip(c.microzig_flags_ThreadDiscoveryRequestInfo, &threaddiscoveryrequestinfo, "version", 0);
    try round_trip(c.microzig_flags_ThreadDiscoveryRequestInfo, &threaddiscoveryrequestinfo, "is_joiner", 1);
    var activescanresult: ActiveScanResult = std.mem.zeroes(ActiveScanResult);
    try round_trip(c.microzig_flags_ActiveScanResult, &activescanresult, "version", 0);
    try round_trip(c.microzig_flags_ActiveScanResult, &activescanresult, "is_native", 1);
    try round_trip(c.microzig_flags_ActiveScanResult, &activescanresult, "discover", 2);
    try round_trip(c.microzig_flags_ActiveScanResult, &activescanresult, "is_joinable", 3);
    var linkmetricsseriesflags: LinkMetricsSeriesFlags = std.mem.zeroes(LinkMetricsSeriesFlags);
    try round_trip(c.microzig_flags_LinkMetricsSeriesFlags, &linkmetricsseriesflags, "link_probe", 0);
    try round_trip(c.microzig_flags_LinkMetricsSeriesFlags, &linkmetricsseriesflags, "mac_data", 1);
    try round_trip(c.microzig_flags_LinkMetricsSeriesFlags, &linkmetricsseriesflags, "mac_data_request", 2);
    try round_trip(c.microzig_flags_LinkMetricsSeriesFlags, &linkmetricsseriesflags, "mac_ack", 3);
}

fn round_trip(comptime transfer: anytype, value: anytype, comptime field: []const u8, index: c_uint) !void {
    const std = @import("std");
    const Flag = @TypeOf(@field(value.flags, field));
    const max = if (Flag == bool) 1 else std.math.maxInt(Flag);
    for (0..max + 1) |raw| {
        const bits: c_uint = @intCast(raw);
        const flag: Flag = if (Flag == bool) bits != 0 else @intCast(bits);
        @field(value.flags, field) = flag;
        try std.testing.expectEqual(bits, transfer(value, index, 0));
        _ = transfer(value, index, bits);
        try std.testing.expectEqual(flag, @field(value.flags, field));
    }
}
