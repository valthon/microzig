//! The ESP backend's translations between the core's C types and the backend
//! contract (docs/design/zigbee-api.md table 7): addresses, signals, statuses,
//! the receive path of decision 3, and the attribute records registered at
//! `configure`. Only
//! the core's types are used here, never its functions, so the host tests
//! cover this file without the core archive.
const std = @import("std");
const c = @import("c");
const app = @import("../application.zig");
const dev = @import("../device.zig");
const zcl = @import("../zcl.zig");
const codec = zcl.codec;

/// The first short address of the broadcast range (Zigbee PRO, 3.6.5).
pub const broadcast_min: u16 = 0xfff8;
/// The short address the core reports for a device whose short it does not know.
pub const unknown_short: u16 = 0xfffe;
/// The broadcast address group frames go to: every device with its receiver on
/// when idle, as the ESP trial sent them.
pub const group_broadcast: u16 = 0xfffd;
pub const broadcast_endpoint: u8 = 0xff;

// ------------------------------------------------------------------ addresses

pub fn ieee_to_c(ieee: u64) c.ezb_extaddr_t {
    var address: c.ezb_extaddr_t = .{};
    std.mem.writeInt(u64, std.mem.asBytes(&address)[0..8], ieee, .little);
    return address;
}

pub fn ieee_from_c(address: c.ezb_extaddr_t) u64 {
    return std.mem.readInt(u64, std.mem.asBytes(&address)[0..8], .little);
}

pub fn short_address(short: u16) c.ezb_address_t {
    return .{ .addr_mode = @intCast(c.EZB_ADDR_MODE_SHORT), .u = .{ .short_addr = short } };
}

pub fn ieee_address(ieee: u64) c.ezb_address_t {
    return .{ .addr_mode = @intCast(c.EZB_ADDR_MODE_EXT), .u = .{ .extended_addr = ieee_to_c(ieee) } };
}

pub fn group_address(group: u16) c.ezb_address_t {
    return .{ .addr_mode = @intCast(c.EZB_ADDR_MODE_GROUP), .u = .{ .group_addr = .{ .group = group, .bcast = group_broadcast } } };
}

/// One APS data request's addressing (table 7, argument rules): a unicast
/// sets APS acknowledgement, a group or broadcast cannot; a group has no
/// endpoint. Null for `.bound`, which the backend expands from the binding table.
pub const Target = struct {
    address: c.ezb_address_t,
    endpoint: u8,
    tx_options: u8,
};

pub fn target(destination: app.Destination) ?Target {
    const ack: u8 = @intCast(c.EZB_APSDE_TX_OPT_ACK_TX);
    return switch (destination) {
        .short => |peer| .{
            .address = short_address(peer.short),
            .endpoint = peer.endpoint,
            .tx_options = if (peer.short < broadcast_min) ack else 0,
        },
        .ieee => |peer| .{ .address = ieee_address(peer.address), .endpoint = peer.endpoint, .tx_options = ack },
        .group => |group| .{ .address = group_address(group), .endpoint = 0, .tx_options = 0 },
        .broadcast => |peer| .{ .address = short_address(peer.address), .endpoint = peer.endpoint, .tx_options = 0 },
        .bound => null,
    };
}

/// The destination a binding-table entry stands for: a group, or a device
/// by its IEEE address (the core's binding table holds no short addresses).
pub fn binding_destination(entry: c.ezb_aps_bind_info_t) ?app.Destination {
    const mode: c_int = entry.dst_addr.addr_mode;
    if (mode == c.EZB_ADDR_MODE_GROUP) return .{ .group = entry.dst_addr.u.group_addr.group };
    if (mode == c.EZB_ADDR_MODE_EXT) return .{ .ieee = .{ .address = ieee_from_c(entry.dst_addr.u.extended_addr), .endpoint = entry.dst_ep } };
    if (mode == c.EZB_ADDR_MODE_SHORT) return .{ .short = .{ .short = entry.dst_addr.u.short_addr, .endpoint = entry.dst_ep } };
    return null;
}

/// The other name of a peer: its IEEE address for a short one, or its short
/// address for an IEEE one, as the core's address table maps them.
pub const Lookup = struct {
    context: ?*anyopaque = null,
    ieee_of: *const fn (?*anyopaque, u16) ?u64,
    short_of: *const fn (?*anyopaque, u64) ?u16,
};

/// The destinations a confirmation's address can stand for, most direct
/// first. The core may name a peer in the confirmation by the other kind of
/// address than the request used, and a short address in the broadcast range
/// is a broadcast; `Application` matches by destination, so the backend
/// offers each form until one matches.
pub fn confirmed_destinations(address: c.ezb_address_t, endpoint: u8, lookup: Lookup, out: *[3]app.Destination) []const app.Destination {
    const mode: c_int = address.addr_mode;
    var count: usize = 0;
    if (mode == c.EZB_ADDR_MODE_GROUP) {
        out[0] = .{ .group = address.u.group_addr.group };
        return out[0..1];
    }
    if (mode == c.EZB_ADDR_MODE_EXT) {
        const ieee = ieee_from_c(address.u.extended_addr);
        out[count] = .{ .ieee = .{ .address = ieee, .endpoint = endpoint } };
        count += 1;
        if (lookup.short_of(lookup.context, ieee)) |short| {
            out[count] = .{ .short = .{ .short = short, .endpoint = endpoint } };
            count += 1;
        }
        return out[0..count];
    }
    if (mode != c.EZB_ADDR_MODE_SHORT) return out[0..0];
    const short = address.u.short_addr;
    if (short >= broadcast_min) {
        out[count] = .{ .broadcast = .{ .address = short, .endpoint = endpoint } };
        count += 1;
    }
    out[count] = .{ .short = .{ .short = short, .endpoint = endpoint } };
    count += 1;
    if (short < broadcast_min) if (lookup.ieee_of(lookup.context, short)) |ieee| {
        out[count] = .{ .ieee = .{ .address = ieee, .endpoint = endpoint } };
        count += 1;
    };
    return out[0..count];
}

/// Offers `Application` a confirmation under each of `confirmed_destinations`
/// in turn, until it takes one: the path of every confirmation the core
/// hands back, APS data and report alike. True: one was taken.
pub fn offer_confirmation(sink: app.Sink, match: app.Match, address: c.ezb_address_t, endpoint: u8, lookup: Lookup, outcome: app.Outcome) bool {
    var forms: [3]app.Destination = undefined;
    for (confirmed_destinations(address, endpoint, lookup, &forms)) |destination| {
        if (sink.confirm(.{ .match = match, .destination = destination, .outcome = outcome })) return true;
    }
    return false;
}

/// Default Responses in flight: the copies the core sends from, each kept
/// until its confirmation. A confirmation names its copy by frame bytes,
/// source endpoint, cluster and one of its `confirmed_destinations`, so no
/// two copies are kept that one confirmation could name: it would release
/// whichever comes first, perhaps one still in flight.
pub const DefaultResponses = struct {
    pub const capacity = 8;
    pub const frame_len = 8;

    pub const Copy = struct {
        used: bool = false,
        source_endpoint: u8 = 0,
        cluster: u16 = 0,
        destination: app.Destination = .bound,
        len: usize = 0,
        frame: [frame_len]u8 = undefined,

        pub fn bytes(self: *const Copy) []const u8 {
            return self.frame[0..self.len];
        }

        fn holds(self: *const Copy, source_endpoint: u8, cluster: u16, frame: []const u8) bool {
            return self.used and self.source_endpoint == source_endpoint and self.cluster == cluster and
                std.mem.eql(u8, self.bytes(), frame);
        }
    };

    copies: [capacity]Copy = @splat(.{}),

    /// A copy of `frame` for `destination`; null when the frame is too long,
    /// no copy is free, or a copy in flight holds the same frame from the
    /// same endpoint and cluster for a destination that one confirmation
    /// could name together with `destination`.
    pub fn take(self: *DefaultResponses, source_endpoint: u8, cluster: u16, destination: app.Destination, frame: []const u8) ?*Copy {
        if (frame.len > frame_len) return null;
        var free: ?*Copy = null;
        for (&self.copies) |*copy| {
            if (!copy.used) {
                if (free == null) free = copy;
            } else if (copy.holds(source_endpoint, cluster, frame) and confirmed_together(copy.destination, destination)) {
                return null;
            }
        }
        const copy = free orelse return null;
        copy.* = .{ .used = true, .source_endpoint = source_endpoint, .cluster = cluster, .destination = destination, .len = frame.len };
        @memcpy(copy.frame[0..frame.len], frame);
        return copy;
    }

    /// Releases the copy a confirmation of `asdu` under `destinations`
    /// names; false when it names none.
    pub fn release(self: *DefaultResponses, source_endpoint: u8, cluster: u16, asdu: []const u8, destinations: []const app.Destination) bool {
        for (&self.copies) |*copy| {
            if (!copy.holds(source_endpoint, cluster, asdu)) continue;
            for (destinations) |destination| {
                if (!copy.destination.eql(destination)) continue;
                copy.* = .{};
                return true;
            }
        }
        return false;
    }

    /// Whether one confirmation's `confirmed_destinations` can hold a
    /// destination equal to each: equal ones; a short and an IEEE address at
    /// one endpoint, which the core's address table can map to each other;
    /// a broadcast and the short address in the broadcast range it went to.
    fn confirmed_together(a: app.Destination, b: app.Destination) bool {
        if (a.eql(b)) return true;
        return switch (a) {
            .short => |x| switch (b) {
                .ieee => |y| x.endpoint == y.endpoint,
                .broadcast => |y| x.short == y.address and x.endpoint == y.endpoint,
                else => false,
            },
            .ieee => |x| b == .short and b.short.endpoint == x.endpoint,
            .broadcast => |x| b == .short and b.short.short == x.address and b.short.endpoint == x.endpoint,
            .group, .bound => false,
        };
    }
};

// ------------------------------------------------------------------ received frames

/// A declared endpoint as the receive path needs it.
pub const Endpoint = struct { id: u8, profile: u16 };

/// The profile id that matches every endpoint's (table 9b, R3).
pub const wildcard_profile: u16 = 0xffff;

/// The declared endpoints in ascending id: the order each frame's
/// indications reach `Application` in (zigbee-api.md, settled by the ESP
/// backend).
pub fn endpoints(comptime device: dev.Device) []const Endpoint {
    return comptime blk: {
        var list: [device.endpoints.len]Endpoint = undefined;
        for (device.endpoints, &list) |ep, *entry| entry.* = .{ .id = ep.id, .profile = @backingInt(ep.profile) };
        std.mem.sort(Endpoint, &list, {}, struct {
            fn less(_: void, a: Endpoint, b: Endpoint) bool {
                return a.id < b.id;
            }
        }.less);
        const final = list;
        break :blk &final;
    };
}

/// The core's group table: whether `endpoint` is in `group`
/// (`ezb_aps_group_table_is_endpoint_in_group`).
pub const Membership = struct {
    context: ?*anyopaque = null,
    in_group: *const fn (?*anyopaque, endpoint: u8, group: u16) bool,
};

/// `dev.takes` for one declared device.
pub const Takes = *const fn (endpoint: u8, cluster: u16, direction: codec.Direction, manufacturer: ?u16, command: u8) bool;

pub fn taker(comptime device: dev.Device) Takes {
    return struct {
        fn takes(endpoint: u8, cluster: u16, direction: codec.Direction, manufacturer: ?u16, command: u8) bool {
            return dev.takes(device, endpoint, cluster, direction, manufacturer, command);
        }
    }.takes;
}

/// What the receive path knows of the device and the core (decision 3).
pub const Receiver = struct {
    /// Ascending id, as `endpoints` returns them.
    endpoints: []const Endpoint,
    takes: Takes,
    membership: Membership,
    lookup: Lookup,
};

/// The highest endpoint id an application endpoint can have.
const last_endpoint: u8 = 240;

/// Decision 3's table: our declared endpoints an APS frame is for, by the
/// core's own rule (R3), keeping those whose profile is the frame's or all
/// of them for the wildcard profile; ascending. `out` holds one entry per
/// declared endpoint.
pub fn recipients(receiver: Receiver, ind: c.ezb_apsde_data_ind_t, out: []u8) []const u8 {
    const mode: c_int = ind.dst_address.addr_mode;
    var count: usize = 0;
    for (receiver.endpoints) |endpoint| {
        if (ind.profile_id != wildcard_profile and ind.profile_id != endpoint.profile) continue;
        const addressed = if (mode == c.EZB_ADDR_MODE_GROUP)
            receiver.membership.in_group(receiver.membership.context, endpoint.id, ind.dst_address.u.group_addr.group)
        else if (ind.dst_endpoint == broadcast_endpoint)
            true
        else
            ind.dst_endpoint >= 1 and ind.dst_endpoint <= last_endpoint and ind.dst_endpoint == endpoint.id;
        if (!addressed) continue;
        out[count] = endpoint.id;
        count += 1;
    }
    return out[0..count];
}

/// `Indication.origin` from the APS destination (zigbee-api.md, settled by
/// the ESP backend): GROUP mode is a group; a short address above 0xfff7 a
/// network broadcast; anything else a unicast.
pub fn origin(ind: c.ezb_apsde_data_ind_t) app.Origin {
    const mode: c_int = ind.dst_address.addr_mode;
    const to_all = ind.dst_endpoint == broadcast_endpoint;
    if (mode == c.EZB_ADDR_MODE_GROUP) return .{ .group = ind.dst_address.u.group_addr.group };
    if (mode == c.EZB_ADDR_MODE_SHORT and ind.dst_address.u.short_addr >= broadcast_min)
        return .{ .broadcast = .{ .address = ind.dst_address.u.short_addr, .broadcast_endpoint = to_all } };
    return .{ .unicast = .{ .broadcast_endpoint = to_all } };
}

/// The sender as `Indication.source` names it: the short address and, where
/// the core knows it, the IEEE address, so a response matches a send to
/// either (zigbee-api.md, sends and responses).
pub fn source_of(address: c.ezb_address_t, endpoint: u8, lookup: Lookup) app.Address {
    const mode: c_int = address.addr_mode;
    if (mode == c.EZB_ADDR_MODE_EXT) {
        const ieee = ieee_from_c(address.u.extended_addr);
        return .{ .short = lookup.short_of(lookup.context, ieee) orelse unknown_short, .endpoint = endpoint, .ieee = ieee };
    }
    const short = address.u.short_addr;
    return .{ .short = short, .endpoint = endpoint, .ieee = lookup.ieee_of(lookup.context, short) };
}

/// Whether the APS indication handler hands `header` to `Application` for
/// `endpoint`: a cluster-specific command `takes` accepts, or Report
/// Attributes or a global response (decision 3's first two rules).
fn delivered(receiver: Receiver, header: codec.Header, endpoint: u8, cluster: u16) bool {
    return switch (header.frame_type) {
        .cluster => receiver.takes(endpoint, cluster, header.direction, header.manufacturer, header.command),
        .global => switch (@as(zcl.foundation.Command, @fromBackingInt(header.command))) {
            .report_attributes, .read_attributes_response, .write_attributes_response, .configure_reporting_response, .default_response => true,
            else => false,
        },
    };
}

/// The APS indication handler (decision 3, job 1): `hook` first, whose true
/// consumes the frame; then one indication per endpoint the frame is for, in
/// ascending id. Returns the value the handler returns to the core: false,
/// so the core fans the frame out as usual, unless `hook` consumed it.
pub fn indicate(receiver: Receiver, ind: [*c]const c.ezb_apsde_data_ind_t, hook: c.ezb_apsde_data_indication_callback_t, sink: app.Sink) bool {
    if (ind == null) return false;
    if (hook) |offer| if (offer(ind)) return true;
    var buffer: [last_endpoint]u8 = undefined;
    const targets = recipients(receiver, ind.*, buffer[0..@min(buffer.len, receiver.endpoints.len)]);
    if (targets.len == 0) return false;
    var indication: app.Indication = .{
        .source = source_of(ind.*.src_address, ind.*.src_endpoint, receiver.lookup),
        .endpoint = 0,
        .cluster = ind.*.cluster_id,
        .origin = origin(ind.*),
        .frame = &.{},
    };
    const asdu: []const u8 = if (ind.*.asdu) |bytes| bytes[0..ind.*.asdu_length] else &.{};
    if (asdu.len == 0) {
        // R4: the core had no memory for the handler's copy. Counted once;
        // the filter then drops any application command in it unanswered.
        indication.endpoint = targets[0];
        _ = sink.frame(indication);
        return false;
    }
    const frame = codec.decode_frame(asdu) catch return false;
    indication.frame = asdu;
    for (targets) |endpoint| {
        if (!delivered(receiver, frame.header, endpoint, ind.*.cluster_id)) continue;
        indication.endpoint = endpoint;
        _ = sink.frame(indication);
    }
    return false;
}

/// The raw ZCL hook's filter (decision 3, job 2): for one endpoint of the
/// core's fan-out, true (the core skips it) exactly where `takes` holds for
/// a cluster-specific command; false for everything else.
pub fn filter(receiver: Receiver, header: c.ezb_zcl_cmd_hdr_t) bool {
    if (header.fc & 3 != @backingInt(codec.FrameType.cluster)) return false;
    const manufacturer: ?u16 = if (header.fc & 4 != 0) header.manuf_code else null;
    const direction: codec.Direction = if (header.fc & 8 != 0) .to_client else .to_server;
    return receiver.takes(header.dst_ep, header.cluster_id, direction, manufacturer, header.cmd_id);
}

/// What a confirmed ASDU says about the send it belongs to (decision 4): the
/// core's APS confirmation hands back the frame, not a handle for the request.
pub fn confirmed_match(asdu: []const u8, cluster: u16, source_endpoint: u8) ?app.Match {
    const frame = codec.decode_frame(asdu) catch return null;
    return .{ .frame = .{
        .tsn = frame.header.tsn,
        .cluster = cluster,
        .source_endpoint = source_endpoint,
        .frame_type = frame.header.frame_type,
        .direction = frame.header.direction,
        .manufacturer = frame.header.manufacturer,
        .command = frame.header.command,
    } };
}

/// `ezb_nwk_ed_timeout_e` for a requested end device timeout.
pub fn ed_timeout(timeout: app.EndDeviceTimeout) c.ezb_nwk_ed_timeout_t {
    return switch (timeout) {
        .seconds_10 => c.EZB_NWK_ED_TIMEOUT_10SEC,
        .minutes_2 => c.EZB_NWK_ED_TIMEOUT_2MIN,
        .minutes_4 => c.EZB_NWK_ED_TIMEOUT_4MIN,
        .minutes_8 => c.EZB_NWK_ED_TIMEOUT_8MIN,
        .minutes_16 => c.EZB_NWK_ED_TIMEOUT_16MIN,
        .minutes_32 => c.EZB_NWK_ED_TIMEOUT_32MIN,
        .minutes_64 => c.EZB_NWK_ED_TIMEOUT_64MIN,
        .minutes_128 => c.EZB_NWK_ED_TIMEOUT_128MIN,
        .minutes_256 => c.EZB_NWK_ED_TIMEOUT_256MIN,
        .minutes_512 => c.EZB_NWK_ED_TIMEOUT_512MIN,
        .minutes_1024 => c.EZB_NWK_ED_TIMEOUT_1024MIN,
        .minutes_2048 => c.EZB_NWK_ED_TIMEOUT_2048MIN,
        .minutes_4096 => c.EZB_NWK_ED_TIMEOUT_4096MIN,
        .minutes_8192 => c.EZB_NWK_ED_TIMEOUT_8192MIN,
        .minutes_16384 => c.EZB_NWK_ED_TIMEOUT_16384MIN,
    };
}

// ------------------------------------------------------------------ statuses and signals

/// `ezb_bdb_comm_status_e` 0-12 are BDB's codes; the core's own (CANCELLED,
/// DEV_ANNCE_SEND_FAILURE and anything later) become `failure`, code kept.
pub fn bdb_result(status: u8) app.Result {
    if (status <= @backingInt(app.BdbStatus.on_a_network)) return .{ .status = @fromBackingInt(status) };
    return .{ .status = .failure, .code = status };
}

/// The outcome of our own Mgmt_Leave_req (`zdo_nwk_mgmt.h`,
/// `ezb_zdo_nwk_mgmt_leave_req_result_t`): null when the core reports none,
/// as for a leave it carries out; else `failure` with the core's code
/// (`error.h`), a refusing ZDP status in the core's ZDP category.
pub fn leave_failure(err: c.ezb_err_t, response_status: ?u8) ?app.Result {
    if (err != c.EZB_ERR_NONE) return .{ .status = .failure, .code = @bitCast(@as(i32, err)) };
    const status = response_status orelse return null;
    if (status == c.EZB_ZDP_STATUS_SUCCESS) return null;
    return .{ .status = .failure, .code = (@as(u32, c.EZB_ERR_CATEGORY_ZDP) << 8) | status };
}

/// An APS confirmation status: a code `ApsStatus` names, or `failure` with
/// the code (0xff included).
pub fn aps_outcome(status: u8) app.Outcome {
    const value: app.ApsStatus = @fromBackingInt(status);
    if (value == .failure or std.enums.tagName(app.ApsStatus, value) == null)
        return .{ .status = .{ .status = .failure, .code = status } };
    return .{ .status = .{ .status = value } };
}

pub const MappedSignal = struct {
    signal: app.Signal,
    /// The backend's signal handler returns this: true for the signals that
    /// drive the commissioning policy, which another handler must not act on
    /// too; false for the rest, so the core's default handling and the
    /// application's own C handlers still see them (decision 6).
    consumed: bool,
};

/// Table 3's signals from the core's application signals. `factory_new` is
/// `ezb_bdb_is_factory_new()` when the signal is a BDB start, read by the
/// caller. Null for a signal this layer has no use for, or one without its
/// parameters.
pub fn signal(kind: c.ezb_app_signal_type_t, params: ?*const anyopaque, factory_new: bool) ?MappedSignal {
    const id: c_int = kind;
    switch (id) {
        c.EZB_ZDO_SIGNAL_SKIP_STARTUP => return .{ .signal = .start, .consumed = true },
        c.EZB_BDB_SIGNAL_DEVICE_FIRST_START, c.EZB_BDB_SIGNAL_DEVICE_REBOOT => {
            const p: *const c.ezb_bdb_signal_simple_params_t = @ptrCast(@alignCast(params orelse return null));
            return .{ .signal = .{ .initialized = .{ .result = bdb_result(p.status), .factory_new = factory_new } }, .consumed = true };
        },
        c.EZB_BDB_SIGNAL_FORMATION => {
            const p: *const c.ezb_bdb_signal_simple_params_t = @ptrCast(@alignCast(params orelse return null));
            return .{ .signal = .{ .formed = bdb_result(p.status) }, .consumed = true };
        },
        c.EZB_BDB_SIGNAL_STEERING => {
            const p: *const c.ezb_bdb_signal_simple_params_t = @ptrCast(@alignCast(params orelse return null));
            return .{ .signal = .{ .steered = bdb_result(p.status) }, .consumed = true };
        },
        c.EZB_NWK_SIGNAL_PERMIT_JOIN_STATUS => {
            const p: *const c.ezb_nwk_signal_permit_join_status_params_t = @ptrCast(@alignCast(params orelse return null));
            return .{ .signal = .{ .permit_join = .{ .seconds = p.duration } }, .consumed = false };
        },
        // T7: a local reset raises this signal and no start signal follows.
        c.EZB_ZDO_SIGNAL_LEAVE => return .{ .signal = .left, .consumed = false },
        c.EZB_ZDO_SIGNAL_PARENT_LOST => return .{ .signal = .parent_lost, .consumed = false },
        c.EZB_ZDO_SIGNAL_DEVICE_ANNCE => {
            const p: *const c.ezb_zdo_signal_device_annce_params_t = @ptrCast(@alignCast(params orelse return null));
            return .{ .signal = .{ .device_announced = .{ .short_address = p.short_addr, .ieee = ieee_from_c(p.device_addr) } }, .consumed = false };
        },
        c.EZB_ZDO_SIGNAL_LEAVE_INDICATION => {
            const p: *const c.ezb_zdo_signal_leave_indication_params_t = @ptrCast(@alignCast(params orelse return null));
            return .{ .signal = .{ .child_left = .{ .ieee = ieee_from_c(p.device_addr) } }, .consumed = false };
        },
        else => return null,
    }
}

/// Whether `signal` needs `ezb_bdb_is_factory_new()`.
pub fn wants_factory_new(kind: c.ezb_app_signal_type_t) bool {
    const id: c_int = kind;
    return id == c.EZB_BDB_SIGNAL_DEVICE_FIRST_START or id == c.EZB_BDB_SIGNAL_DEVICE_REBOOT;
}

// ------------------------------------------------------------------ descriptors

pub fn role_mask(side: zcl.Side) u8 {
    return @intCast(switch (side) {
        .server => c.EZB_ZCL_CLUSTER_SERVER,
        .client => c.EZB_ZCL_CLUSTER_CLIENT,
    });
}

pub fn side_of(role: u8) ?zcl.Side {
    if (role == c.EZB_ZCL_CLUSTER_SERVER) return .server;
    if (role == c.EZB_ZCL_CLUSTER_CLIENT) return .client;
    return null;
}

/// The core's access bits (`zcl_type.h`) for a ZCL access; the core's
/// `PERSISTENT` bit has no ZCL meaning and is never set (open question).
pub fn access_mask(access: zcl.Access) u8 {
    var mask: u8 = 0;
    if (access.read) mask |= @intCast(c.EZB_ZCL_ATTR_ACCESS_READ);
    if (access.write) mask |= @intCast(c.EZB_ZCL_ATTR_ACCESS_WRITE);
    if (access.report) mask |= @intCast(c.EZB_ZCL_ATTR_ACCESS_REPORTING);
    if (access.scene) mask |= @intCast(c.EZB_ZCL_ATTR_ACCESS_SCENE);
    return mask;
}

/// The access of an attribute the core created, with the four ZCL bits taken
/// from the declaration: the core checks a peer's write and a Configure
/// Reporting against them. The core's own bits (the reserved 0x08, 0x20 and
/// 0x40, and `PERSISTENT`) stay as the core set them.
pub fn core_access(core: u8, declared: u8) u8 {
    const zcl_bits: u8 = access_mask(.{ .write = true, .report = true, .scene = true });
    return (core & ~zcl_bits) | declared;
}

pub fn custom_cluster(id: u16) bool {
    return id >= c.EZB_ZCL_CLUSTER_ID_MIN_CUSTOM;
}

pub fn is_string(kind: zcl.DataType) bool {
    return switch (kind) {
        .octstr, .string, .octstr16, .string16 => true,
        else => false,
    };
}

/// One declared attribute as the backend registers it.
pub const Record = struct {
    key: dev.AttributeKey,
    attribute: zcl.Attribute,
    data_type: u8,
    access: u8,
    /// The declared value in ZCL wire format.
    initial: []const u8,
    /// For a string, a value at the declared capacity, so the core sizes the
    /// attribute's storage for the longest value before the real one is set.
    placeholder: ?[]const u8,
    /// Bytes enough for the value in the core's in-memory form (where
    /// `uint24` occupies four octets) and in wire form.
    len: usize,
};

/// Every declared attribute, in `dev.attributes` order.
pub fn records(comptime device: dev.Device) []const Record {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        const declared = dev.attributes(device);
        var list: [declared.len]Record = undefined;
        for (declared, &list) |d, *record| {
            const a = d.value.attribute;
            const max = codec.max_value_len(a.data_type, a.Type);
            var wire: [max]u8 = undefined;
            const len = codec.encode_value(a.data_type, d.value.get(), &wire) catch unreachable;
            const initial = wire[0..len].*;
            record.* = .{
                .key = d.key,
                .attribute = a,
                .data_type = @backingInt(a.data_type),
                .access = access_mask(a.access),
                .initial = &initial,
                .placeholder = if (is_string(a.data_type)) &placeholder(a.data_type, max) else null,
                .len = std.mem.alignForward(usize, @max(max, 8), 8),
            };
        }
        const final = list;
        break :blk &final;
    };
}

/// The ESP backend's attribute-identity rule (zigbee-api.md, settled by the
/// ESP backend): the first declaration that breaks it, or null. The core names
/// an attribute without a manufacturer code in two callbacks: a custom
/// cluster's `check_value_cb` (`custom.h`, `ezb_zcl_custom_cluster_check_value_t`:
/// attribute id, endpoint, value) and the SET_ATTR_VALUE action of a cluster
/// below 0x8000 (`zcl_common.h`, `ezb_zcl_set_attr_value_message_t`: endpoint,
/// cluster, role, attribute id). So no two declared attributes may share
/// endpoint, cluster, side and id. The core's code for a standard attribute,
/// `EZB_ZCL_STD_MANUF_CODE` (`zcl_type.h`), is 0x0000, so no declared
/// attribute may carry that code either.
pub fn check_identity(comptime device: dev.Device) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        const declared = dev.attributes(device);
        for (declared, 0..) |d, i| {
            const key = d.key;
            if (key.manufacturer) |code| if (code == c.EZB_ZCL_STD_MANUF_CODE)
                return std.fmt.comptimePrint("endpoint {d}: cluster 0x{x:0>4} {s} attribute 0x{x:0>4} has manufacturer code 0x0000, the core's code for a standard attribute", .{ key.endpoint, key.cluster, @tagName(key.side), key.attribute });
            for (declared[0..i]) |other| {
                if (other.key.endpoint == key.endpoint and other.key.cluster == key.cluster and
                    other.key.side == key.side and other.key.attribute == key.attribute)
                    return std.fmt.comptimePrint("endpoint {d}: cluster 0x{x:0>4} {s} attribute 0x{x:0>4} is declared under two manufacturer codes; the core names it without one", .{ key.endpoint, key.cluster, @tagName(key.side), key.attribute });
            }
        }
        return null;
    }
}

/// The ESP backend's peer-write rule (zigbee-api.md, settled by the ESP
/// backend): the first declaration that breaks it, or null. A peer's Write
/// Attributes to a cluster below 0x8000 is checked by the core against the
/// descriptor's type and access, then by the core's own check handler for that
/// cluster, which knows only the attributes the core defines (table 9b, R6);
/// a custom cluster's goes to `check_value_cb`, which checks the declaration.
/// So below 0x8000 no attribute peers can write may state what the core does
/// not check: a range, a boolean's 0 or 1, or a string (its length, and the
/// invalid-length marker 0xff or 0xffff the portable codec refuses).
pub fn check_peer_writes(comptime device: dev.Device) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        for (dev.attributes(device)) |d| {
            const key = d.key;
            const a = d.value.attribute;
            if (custom_cluster(key.cluster) or !a.access.write) continue;
            const where = std.fmt.comptimePrint("endpoint {d}: cluster 0x{x:0>4} {s} attribute 0x{x:0>4}", .{ key.endpoint, key.cluster, @tagName(key.side), key.attribute });
            const numeric = switch (@typeInfo(a.Type)) {
                .int, .float => true,
                else => false,
            };
            if (numeric and (a.min != null or a.max != null))
                return where ++ " is writable by peers and declares a range; the core checks no declared range below cluster 0x8000";
            if (a.data_type == .boolean)
                return where ++ " is a boolean writable by peers; below cluster 0x8000 the core stores any octet a peer writes";
            if (is_string(a.data_type))
                return where ++ " is a string writable by peers; below cluster 0x8000 the core stores a peer's string unchecked, at any length and with the invalid-length marker";
        }
        return null;
    }
}

/// `check_value_cb`'s verdict on a peer's write to a custom cluster, in wire
/// form: it decodes as the declared type and meets the declaration.
pub fn peer_value_valid(comptime a: zcl.Attribute, wire: []const u8) bool {
    const decoded = codec.decode_value(a.data_type, a.Type, wire) catch return false;
    return a.valid(decoded.value);
}

/// The ESP backend's custom-command rule (zigbee-api.md, settled by the ESP
/// backend): the first declaration that breaks it, or null. The core keeps
/// one template per custom cluster id and role, the first registered
/// (`custom.h`, `ezb_zcl_custom_cluster_handlers_t`; R6), and its
/// `cmd_disc_cb` (`ezb_zcl_custom_cluster_disc_cmd_t`) has no endpoint, so
/// every endpoint answers Discover Commands from one list. So every instance
/// of a custom cluster on one side declares the same standard commands. The
/// template's other callbacks name the endpoint (`check_value_cb`,
/// `write_attr_cb`) or answer alike for all (`process_cmd_cb`).
pub fn check_custom_commands(comptime device: dev.Device) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        for (device.endpoints, 0..) |ep, i| for (dev.instances(ep)) |ci| {
            if (!custom_cluster(ci.cluster.id)) continue;
            for (device.endpoints[0..i]) |earlier| for (dev.instances(earlier)) |other| {
                if (other.cluster.id != ci.cluster.id or other.side != ci.side) continue;
                if (same_commands(other.cluster, ci.cluster, ci.side, true) and same_commands(other.cluster, ci.cluster, ci.side, false)) break;
                return std.fmt.comptimePrint("cluster 0x{x:0>4} {s} lists other standard commands on endpoint {d} than on endpoint {d}; the core keeps one command list per custom cluster id and side", .{ ci.cluster.id, @tagName(ci.side), ep.id, earlier.id });
            };
        };
        return null;
    }
}

/// Whether `a` and `b` list the same command ids to Discover Commands, in any order.
fn same_commands(comptime a: zcl.Cluster, comptime b: zcl.Cluster, comptime side: zcl.Side, comptime received: bool) bool {
    const left = discovered_commands(a, side, received);
    const right = discovered_commands(b, side, received);
    if (left.len != right.len) return false;
    for (left) |id| {
        if (std.mem.findScalar(u8, right, id) == null) return false;
    }
    return true;
}

/// Every declared attribute's key, in `dev.attributes` order.
pub fn keys(comptime device: dev.Device) []const dev.AttributeKey {
    return comptime blk: {
        const declared = dev.attributes(device);
        var list: [declared.len]dev.AttributeKey = undefined;
        for (declared, &list) |d, *key| key.* = d.key;
        const final = list;
        break :blk &final;
    };
}

/// The declared key a core callback names without a manufacturer code;
/// under `check_identity` there is at most one.
pub fn callback_key(declared: []const dev.AttributeKey, endpoint: u8, cluster: u16, side: zcl.Side, attribute: u16) ?dev.AttributeKey {
    for (declared) |key| {
        if (key.endpoint == endpoint and key.cluster == cluster and key.side == side and key.attribute == attribute) return key;
    }
    return null;
}

fn placeholder(comptime kind: zcl.DataType, comptime max: usize) [max]u8 {
    var wire: [max]u8 = @splat(0);
    switch (kind) {
        .octstr, .string => wire[0] = max - 1,
        else => std.mem.writeInt(u16, wire[0..2], max - 2, .little),
    }
    return wire;
}

/// The command ids a custom cluster instance lists to Discover Commands
/// Received (`received`) or Generated: the standard commands it declares.
pub fn discovered_commands(comptime cluster: zcl.Cluster, comptime side: zcl.Side, comptime received: bool) []const u8 {
    return comptime blk: {
        var count = 0;
        for (cluster.commands) |command| {
            if (command.manufacturer == null and (command.side == side) == received) count += 1;
        }
        var list: [count]u8 = undefined;
        var i = 0;
        for (cluster.commands) |command| {
            if (command.manufacturer == null and (command.side == side) == received) {
                list[i] = command.id;
                i += 1;
            }
        }
        const final = list;
        break :blk &final;
    };
}
