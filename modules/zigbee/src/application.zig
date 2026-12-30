//! `Application(Backend, Handler, device)`: the portable Zigbee application
//! layer of docs/design/zigbee-api.md. One context: every call, every backend
//! callback (through `Sink`) and every handler call runs in the foreground
//! context that calls `process`. The backend's callbacks only record events in
//! the ring; `process` dispatches them to the handler after `Backend.process`
//! returns.
const std = @import("std");
const zcl = @import("zcl.zig");
const codec = zcl.codec;
const foundation = zcl.foundation;
const dev = @import("device.zig");

const log = std.log.scoped(.zigbee);

pub const Device = dev.Device;
pub const Role = dev.Role;
pub const AttributeKey = dev.AttributeKey;

/// Chosen by this layer for each `send`, `report` and `respond`; wraps. It
/// names a send only in the session that issued it: `init` starts the
/// counter again.
pub const SendId = enum(u16) { _ };

/// A peer as a received frame names it. A backend that knows the sender only
/// by its IEEE address gives a short address in the broadcast range (ESP:
/// 0xfffe, unknown).
pub const Address = struct {
    short: u16,
    endpoint: u8,
    ieee: ?u64 = null,

    /// The unicast that reaches this peer, as every reply of this layer goes:
    /// its short address unless that lies in the broadcast range (0xfff8-0xffff,
    /// never a device's), else its IEEE address; null when it has neither.
    pub fn destination(self: Address) ?Destination {
        if (self.short < Destination.broadcast_min) return .{ .short = self };
        const ieee = self.ieee orelse return null;
        return .{ .ieee = .{ .address = ieee, .endpoint = self.endpoint } };
    }
};

/// Where a send goes. A group has no endpoint; a broadcast uses endpoint 0xff
/// unless given; `.bound` is every binding-table entry for the source endpoint
/// and cluster.
pub const Destination = union(enum) {
    short: Address,
    ieee: struct { address: u64, endpoint: u8 },
    group: u16,
    broadcast: struct { address: u16 = 0xffff, endpoint: u8 = 0xff },
    bound,

    pub fn eql(a: Destination, b: Destination) bool {
        return switch (a) {
            .short => |x| b == .short and b.short.short == x.short and b.short.endpoint == x.endpoint,
            .ieee => |x| b == .ieee and b.ieee.address == x.address and b.ieee.endpoint == x.endpoint,
            .group => |x| b == .group and b.group == x,
            .broadcast => |x| b == .broadcast and b.broadcast.address == x.address and b.broadcast.endpoint == x.endpoint,
            .bound => b == .bound,
        };
    }

    /// Whether a frame from `peer` can come from this destination: a unicast
    /// must be the peer, named by the address sent to or, for a short
    /// address that came with an IEEE address, by that one, at the endpoint
    /// sent to unless that is the broadcast endpoint; a broadcast admits
    /// anyone at that endpoint, a group or the binding table anyone.
    fn admits(self: Destination, peer: Address) bool {
        return switch (self.spread() orelse self) {
            .short => |x| (x.short == peer.short or (x.ieee != null and x.ieee == peer.ieee)) and endpoint_admits(x.endpoint, peer.endpoint),
            .ieee => |x| peer.ieee == x.address and endpoint_admits(x.endpoint, peer.endpoint),
            .broadcast => |x| endpoint_admits(x.endpoint, peer.endpoint),
            .group, .bound => true,
        };
    }

    /// Whether some peer or some confirmation could belong to both: a send
    /// to many receivers overlaps everything; two unicasts overlap when some
    /// peer at an endpoint both admit could pass `admits` for both. A short
    /// and an IEEE address always may: the core can name a peer by either in
    /// a confirmation, and a short address can pass to another device. Two
    /// short addresses may when they are equal, or when either came with an
    /// IEEE address: a peer at the other's short address can name that IEEE
    /// address. Two IEEE addresses may only when they are equal.
    fn overlaps(a: Destination, b: Destination) bool {
        const x = a.spread() orelse a;
        const y = b.spread() orelse b;
        if (x != .short and x != .ieee) return true;
        if (y != .short and y != .ieee) return true;
        const ex, const ey = .{ unicast_endpoint(x), unicast_endpoint(y) };
        if (!endpoints_overlap(ex, ey)) return false;
        if (x == .short and y == .short)
            return x.short.short == y.short.short or x.short.ieee != null or y.short.ieee != null;
        if (x == .ieee and y == .ieee) return x.ieee.address == y.ieee.address;
        return true;
    }

    fn unicast_endpoint(self: Destination) u8 {
        return switch (self) {
            .short => |x| x.endpoint,
            .ieee => |x| x.endpoint,
            else => unreachable,
        };
    }

    /// A short address in the broadcast range (0xfff8-0xffff) is a broadcast.
    fn spread(self: Destination) ?Destination {
        if (self == .short and self.short.short >= broadcast_min)
            return .{ .broadcast = .{ .address = self.short.short, .endpoint = self.short.endpoint } };
        return null;
    }

    fn endpoint_admits(sent_to: u8, from: u8) bool {
        return sent_to == broadcast_endpoint or sent_to == from;
    }

    fn endpoints_overlap(a: u8, b: u8) bool {
        return a == b or a == broadcast_endpoint or b == broadcast_endpoint;
    }

    const broadcast_min: u16 = 0xfff8;
    const broadcast_endpoint: u8 = 0xff;

    /// Whether a confirmation for `resolved` belongs to a send to `self`: a
    /// `.bound` send resolves to any destination.
    fn covers(self: Destination, resolved: Destination) bool {
        return self == .bound or self.eql(resolved);
    }
};

/// Base Device Behavior commissioning status (BDB 3.1, bdbCommissioningStatus;
/// ESP `bdb.h` `ezb_bdb_comm_status_e` 0-12). `failure` is local: a backend
/// code this enum cannot place, kept in the event's `code`.
pub const BdbStatus = enum(u8) {
    success = 0,
    in_progress = 1,
    not_aa_capable = 2,
    no_network = 3,
    target_failure = 4,
    formation_failure = 5,
    no_identify_query_response = 6,
    binding_table_full = 7,
    no_scan_response = 8,
    not_permitted = 9,
    tclk_ex_failure = 10,
    not_on_a_network = 11,
    on_a_network = 12,
    failure = 0xff,
    _,
};

/// APSDE-DATA.confirm status: APS codes (Zigbee PRO, APS status values), and
/// the NWK and MAC codes that pass through it (zigpy 2.5.2 `types/named.py`
/// `APSStatus`, `NWKStatus`, `MACStatus`). `failure` is local, as in `BdbStatus`.
pub const ApsStatus = enum(u8) {
    success = 0x00,
    asdu_too_long = 0xa0,
    defrag_deferred = 0xa1,
    defrag_unsupported = 0xa2,
    illegal_request = 0xa3,
    invalid_binding = 0xa4,
    invalid_group = 0xa5,
    invalid_parameter = 0xa6,
    no_ack = 0xa7,
    no_bound_device = 0xa8,
    no_short_address = 0xa9,
    not_supported = 0xaa,
    secured_link_key = 0xab,
    secured_nwk_key = 0xac,
    security_fail = 0xad,
    table_full = 0xae,
    unsecured = 0xaf,
    unsupported_attribute = 0xb0,
    nwk_route_error = 0xd1,
    mac_channel_access_failure = 0xe1,
    mac_no_ack = 0xe9,
    mac_transaction_expired = 0xf0,
    failure = 0xff,
    _,
};

pub const NetworkInfo = struct {
    role: Role,
    short_address: u16,
    pan_id: u16,
    extended_pan_id: u64,
    channel: u8,
};

pub const CommissionStep = enum { initialize, form, steer, permit_join, close_network, leave, factory_reset };

pub const CommissionRequest = union(CommissionStep) {
    initialize,
    form,
    steer,
    permit_join: struct { seconds: u8 },
    close_network,
    leave: struct { rejoin: bool = false },
    factory_reset,
};

/// A BDB result as the backend reports it.
pub const Result = struct {
    status: BdbStatus,
    /// The backend's own code, kept when `status` is `.failure`.
    code: u32 = 0,
};

/// Signals of table 3, from the backend to this layer.
pub const Signal = union(enum) {
    /// The core is ready for BDB initialization (ESP `ZDO_SIGNAL_SKIP_STARTUP`).
    start,
    initialized: struct { result: Result, factory_new: bool },
    formed: Result,
    steered: Result,
    permit_join: struct { seconds: u8 },
    left,
    /// Our `leave`, which the backend accepted, failed: no `left` follows.
    leave_failed: Result,
    parent_lost,
    device_announced: struct { short_address: u16, ieee: u64 },
    child_left: struct { ieee: u64 },
};

pub const NetworkEvent = union(enum) {
    /// The stack waits for `initialize` (`.manual`, or after `factory_reset`:
    /// then it follows the reset's `left`, unless an `initialize`, `form` or
    /// `steer` was accepted first).
    ready,
    started: struct { factory_new: bool },
    formed,
    joined,
    commissioning_failed: struct {
        step: CommissionStep,
        reason: union(enum) { status: Result, refused },
    },
    permit_join: struct { seconds: u8 },
    left,
    /// An end device's keep-alives have failed for a whole end device
    /// timeout. The core raises it again at every failed keep-alive while
    /// the parent stays silent, and no event marks the parent answering again:
    /// one outage brings a run of these, which an application that counts
    /// outages takes as one up to the next frame it receives or the next send
    /// the parent confirms.
    parent_lost,
    device_announced: struct { short_address: u16, ieee: u64 },
    child_left: struct { ieee: u64 },
};

pub const Outcome = union(enum) {
    /// The APS confirmation: delivered end to end for an acknowledged unicast,
    /// transmitted for a group or broadcast.
    status: struct { status: ApsStatus, code: u32 = 0 },
    /// The backend refused to submit this destination.
    refused,
    /// `deinit` ended the send before its confirmation.
    cancelled,
};

/// One destination of a send is done; `remaining` destinations are still to come.
pub const Sent = struct {
    id: SendId,
    remaining: u16,
    outcome: Outcome,
};

/// How a received frame was addressed, as the backend received it; never
/// inferred from the endpoint (zigbee-api.md, settled by the portable layer).
pub const Origin = union(enum) {
    /// To our address; `broadcast_endpoint` when to endpoint 0xff.
    unicast: struct { broadcast_endpoint: bool = false },
    /// To a group, which has no endpoint.
    group: u16,
    /// To a network broadcast address (0xfff8-0xffff).
    broadcast: struct { address: u16 = 0xffff, broadcast_endpoint: bool = false },

    /// Table 6: a Default Response goes only to a unicast, one to the
    /// broadcast endpoint included; never to a group or broadcast address.
    pub fn answered(self: Origin) bool {
        return self == .unicast;
    }
};

/// A received ZCL frame, as the backend hands it over: valid until the
/// callback returns.
pub const Indication = struct {
    source: Address,
    /// Our endpoint the frame is for, never 0xff: a frame for several of our
    /// endpoints (a group, the broadcast endpoint) comes once per endpoint.
    endpoint: u8,
    cluster: u16,
    origin: Origin = .{ .unicast = .{} },
    /// The whole ZCL frame, header and payload. Empty when the backend lost
    /// the frame (ESP: the core had no memory for its copy): counted in
    /// `dropped_frames` and left to the core.
    frame: []const u8,
};

/// Identifies a send the backend confirms.
pub const Match = union(enum) {
    /// The id of the request, where the core hands one back (always for
    /// `report`, whose frame the core builds): unambiguous by construction.
    send_id: SendId,
    /// The confirmed ASDU's identity, where the core hands back only the
    /// frame. No two sends this layer remembers share it with destinations
    /// that overlap, so it names at most one.
    frame: struct {
        tsn: u8,
        cluster: u16,
        source_endpoint: u8,
        frame_type: codec.FrameType,
        direction: codec.Direction,
        manufacturer: ?u16,
        command: u8,
    },
};

pub const Confirmation = struct {
    match: Match,
    /// The destination this confirmation is for, as resolved by the backend.
    destination: Destination,
    outcome: Outcome,
};

pub const SendRequest = struct {
    /// Null for this layer's own Default Responses, which the backend copies
    /// before `send` returns and whose confirmations match no send.
    send_id: ?SendId,
    source_endpoint: u8,
    profile: u16,
    cluster: u16,
    destination: Destination,
    tsn: u8,
    /// The whole ZCL frame. For a tracked send it stays valid until the send's
    /// last confirmation.
    frame: []const u8,
};

pub const ReportRequest = struct {
    send_id: SendId,
    key: AttributeKey,
    destination: Destination,
};

/// The callbacks a backend makes into this layer, only from inside
/// `Backend.process` or a backend call this layer made.
pub const Sink = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        signal: *const fn (*anyopaque, Signal) void,
        attribute_changed: *const fn (*anyopaque, AttributeKey) void,
        frame: *const fn (*anyopaque, Indication) bool,
        confirm: *const fn (*anyopaque, Confirmation) bool,
    };

    pub fn signal(self: Sink, value: Signal) void {
        self.vtable.signal(self.context, value);
    }
    pub fn attribute_changed(self: Sink, key: AttributeKey) void {
        self.vtable.attribute_changed(self.context, key);
    }
    /// True: this layer took the frame (a command it answers, decision 3).
    pub fn frame(self: Sink, indication: Indication) bool {
        return self.vtable.frame(self.context, indication);
    }
    /// True: the confirmation matched a send of this layer; false: forward it.
    pub fn confirm(self: Sink, confirmation: Confirmation) bool {
        return self.vtable.confirm(self.context, confirmation);
    }
};

/// Stack setup, applied by the backend between core init and start
/// (decision 7). Null keeps the core's default.
pub const Stack = struct {
    /// Must be non-zero and below `Device.event_capacity` (table 3).
    binding_table_size: u16 = 16,
    primary_channel_mask: ?u32 = null,
    secondary_channel_mask: ?u32 = null,
    distributed_security: bool = false,
    /// An end device's timeout: how long its keep-alives may fail before it
    /// raises `parent_lost`. A coordinator or router ages out a child that
    /// sends no keep-alive for this long.
    end_device_timeout: ?EndDeviceTimeout = null,
    /// An end device's keep-alive interval, which for a sleepy end device is
    /// also its poll interval: its parent holds a frame for it for about 7.7
    /// seconds, so a longer interval loses frames. A sleepy end device must set
    /// it, and so must an end device that sets `end_device_timeout`: the core's
    /// default is 64 minutes and does not follow the timeout.
    end_device_keep_alive_ms: ?u32 = null,
};

/// The end device timeouts a stack can request, shortest first: ten seconds,
/// then two minutes doubling to 16384 minutes.
pub const EndDeviceTimeout = enum(u8) {
    seconds_10,
    minutes_2,
    minutes_4,
    minutes_8,
    minutes_16,
    minutes_32,
    minutes_64,
    minutes_128,
    minutes_256,
    minutes_512,
    minutes_1024,
    minutes_2048,
    minutes_4096,
    minutes_8192,
    minutes_16384,

    pub fn milliseconds(self: EndDeviceTimeout) u64 {
        return switch (self) {
            .seconds_10 => 10_000,
            else => (@as(u64, 1) << @intCast(@backingInt(self))) * std.time.ms_per_min,
        };
    }
};

pub const Commissioning = union(enum) {
    manual,
    auto: struct {
        /// The permit-join window a restored coordinator (or router, when
        /// `router_permit_join`) opens.
        permit_join_seconds: u8 = 180,
        router_permit_join: bool = false,
    },
};

/// Table 5b.
pub const retry_ms: u32 = 1000;
pub const permit_join_timeout_ms: u32 = 3000;

pub const Counters = struct {
    /// Commands taken but not queued: the ring was full or the payload over
    /// the bound. Each is owed an INSUFFICIENT_SPACE Default Response.
    dropped_commands: u32 = 0,
    /// Commands taken and owed a Default Response with `owed` full: no answer.
    unanswered_commands: u32 = 0,
    /// Report Attributes and global responses not queued, and frames the
    /// backend lost before this layer could see them.
    dropped_frames: u32 = 0,
    /// Device announcements and child leaves not queued.
    dropped_device_events: u32 = 0,
    /// Default Responses the backend refused to send, or not sent because the
    /// requester had neither a usable short address nor an IEEE address.
    refused_responses: u32 = 0,
    /// Attribute changes delivered after the ring drained instead of in order.
    attribute_overflows: u32 = 0,
};

pub const Phase = enum { uninitialized, starting, running, deinitialized };

pub const GetError = error{ NotStarted, UnsupportedAttribute };
pub const SetError = error{ NotStarted, UnsupportedAttribute, InvalidValue, Failure };
pub const SendError = error{ NotStarted, NotOnNetwork, Busy, TooManyDestinations, InvalidPayload, Failure };
pub const RespondError = SendError || error{NoRequest};
pub const CommissionError = error{ NotStarted, Busy, Unsupported };

/// A received cluster-specific command, valid until the handler returns.
pub const CommandRequest = struct {
    source: Address,
    endpoint: u8,
    cluster: u16,
    /// The side of ours that receives it.
    side: zcl.Side,
    manufacturer: ?u16,
    command: u8,
    tsn: u8,
    disable_default_response: bool,
    origin: Origin,
    payload: []const u8,

    /// The payload as `command`'s, when this request is that command on `endpoint`.
    pub fn as(self: CommandRequest, comptime endpoint: u8, comptime command: zcl.Command) ?command.Payload {
        if (!self.is(endpoint, command)) return null;
        return codec.decode_payload(command, self.payload) catch null;
    }

    pub fn is(self: CommandRequest, endpoint: u8, comptime command: zcl.Command) bool {
        return self.endpoint == endpoint and self.cluster == command.cluster and self.side == command.side and
            self.command == command.id and self.manufacturer == command.manufacturer;
    }
};

/// An attribute another party changed; `value` is the current value, read
/// when dispatched.
pub const AttributeChange = struct {
    key: AttributeKey,
    data_type: zcl.DataType,
    value: []const u8,

    pub fn as(self: AttributeChange, endpoint: u8, comptime attribute: zcl.Attribute) ?attribute.Type {
        if (!self.key.eql(AttributeKey.of(endpoint, attribute))) return null;
        return (codec.decode_value(attribute.data_type, attribute.Type, self.value) catch return null).value;
    }
};

/// A Default Response, a cluster response or another global response from a peer.
pub const Response = struct {
    /// The send it answers, matched by TSN, peer, cluster and command answered.
    send_id: ?SendId,
    source: Address,
    endpoint: u8,
    cluster: u16,
    manufacturer: ?u16,
    body: union(enum) {
        default_response: foundation.DefaultResponse,
        cluster: struct { command: u8, payload: []const u8 },
        global: struct { command: foundation.Command, payload: []const u8 },
    },
};

/// Report Attributes from a peer.
pub const Report = struct {
    source: Address,
    endpoint: u8,
    cluster: u16,
    manufacturer: ?u16,
    payload: []const u8,

    pub fn records(self: Report) foundation.ReportIterator {
        return .{ .wire = self.payload };
    }
};

pub fn Options(comptime Backend: type) type {
    return struct {
        stack: Stack = .{},
        commissioning: Commissioning = .{ .auto = .{} },
        backend: Backend.Options = .{},
    };
}

const header_max = 5;

/// The longest ZCL frame `send` and `respond` build: the frame header plus a
/// command's longest payload must fit it (table 6).
pub const max_frame_len = 255;

pub fn Application(comptime Backend: type, comptime Handler: type, comptime device: Device) type {
    comptime {
        dev.validate(device);
        if (!Backend.supports(device.role)) @compileError("Zigbee: this backend's build does not hold the device role");
        if (device.send_capacity >= 256) @compileError("Zigbee: send_capacity must be below 256, the TSN space");
        if (device.event_capacity > std.math.maxInt(u16)) @compileError("Zigbee: event_capacity must fit u16");
    }
    const declared = dev.attributes(device);
    const commands = dev.received_commands(device);
    const max_payload = device.max_payload_len;

    return struct {
        const Self = @This();

        pub const Opts = Options(Backend);

        const FrameInfo = struct {
            source: Address,
            endpoint: u8,
            cluster: u16,
            header: codec.Header,
            origin: Origin,
        };
        const Body = union(enum) {
            command: FrameInfo,
            global: FrameInfo,
            sent: Sent,
            attribute: u16,
            device_announced: struct { short_address: u16, ieee: u64 },
            child_left: u64,
        };
        const Entry = struct {
            body: Body,
            len: u16 = 0,
            data: [max_payload]u8 = undefined,
        };
        const Slot = struct {
            state: enum { free, active, history } = .free,
            kind: enum { frame, report } = .frame,
            age: u32 = 0,
            id: SendId = @fromBackingInt(@intCast(0)),
            tsn: u8 = 0,
            cluster: u16 = 0,
            frame_type: codec.FrameType = .cluster,
            direction: codec.Direction = .to_server,
            manufacturer: ?u16 = null,
            command: u8 = 0,
            source_endpoint: u8 = 0,
            destination: Destination = .bound,
            remaining: u16 = 0,
            frame_len: u8 = 0,
            frame: [header_max + max_payload]u8 = undefined,
        };
        const Owed = struct {
            source: Address,
            endpoint: u8,
            cluster: u16,
            manufacturer: ?u16,
            direction: codec.Direction,
            command: u8,
            tsn: u8,
            status: zcl.Status,
        };
        const Flags = struct {
            start: bool = false,
            initialized: ?@FieldType(Signal, "initialized") = null,
            formed: ?Result = null,
            steered: ?Result = null,
            permit_join: ?u8 = null,
            left: bool = false,
            leave_failed: ?Result = null,
            parent_lost: bool = false,
            refused_request: ?CommissionStep = null,
            refused_policy: ?CommissionStep = null,

            fn any(self: Flags) bool {
                return self.start or self.initialized != null or self.formed != null or self.steered != null or
                    self.permit_join != null or self.left or self.leave_failed != null or self.parent_lost or
                    self.refused_request != null or self.refused_policy != null;
            }
        };
        const Policy = struct {
            stopped: bool = false,
            /// The step the policy waits on: due at `submit_at` when set, in
            /// flight when not.
            step: ?CommissionRequest = null,
            submit_at: ?u32 = null,
            permit_confirm_by: ?u32 = null,
            /// The latest permit-join status since the policy submitted
            /// `steer` said the network is open: steering opened it before
            /// reporting its own completion.
            opened_since_steer: bool = false,
        };
        const Current = struct {
            request: *const CommandRequest,
            responded: bool = false,
        };

        phase: Phase = .uninitialized,
        dispatching: bool = false,
        backend: *Backend = undefined,
        handler: *Handler = undefined,
        commissioning: Commissioning = .manual,

        ring: [device.event_capacity]Entry = undefined,
        ring_head: usize = 0,
        ring_len: usize = 0,
        /// Ring entries held for confirmations of outstanding destinations.
        reserved: usize = 0,
        pending_attributes: std.bit_set.Static(@max(declared.len, 1)) = .empty,
        flags: Flags = .{},
        owed: [device.owed_capacity]Owed = undefined,
        owed_len: usize = 0,
        counters: Counters = .{},
        setting: ?AttributeKey = null,
        policy: Policy = .{},
        request: ?CommissionRequest = null,
        /// An accepted `factory_reset` whose `ready` is still owed.
        after_factory_reset: bool = false,
        sends: [device.send_capacity]Slot = @splat(.{}),
        send_age: u32 = 0,
        next_send_id: u16 = 0,
        next_tsn: u8 = 0,
        current: ?Current = null,

        // ---------------------------------------------------------------- lifecycle

        /// Registers the device with the backend and starts the stack. The
        /// application, handler and backend stay at stable addresses until `deinit`.
        pub fn init(self: *Self, backend: *Backend, handler: *Handler, comptime options: Opts) error{ Busy, Failure }!void {
            comptime {
                if (options.stack.binding_table_size == 0)
                    @compileError("Zigbee: Stack.binding_table_size must be set; zero is the core's unknown default");
                if (device.event_capacity <= options.stack.binding_table_size)
                    @compileError("Zigbee: Device.event_capacity must exceed Stack.binding_table_size");
                if (options.commissioning == .auto and options.commissioning.auto.router_permit_join and device.role != .router)
                    @compileError("Zigbee: router_permit_join applies to a router");
                if (options.stack.end_device_keep_alive_ms) |keep_alive| {
                    if (device.role != .end_device)
                        @compileError("Zigbee: end_device_keep_alive_ms applies to an end device");
                    // The core raises parent_lost when keep-alives fail for a
                    // whole timeout, and the parent ages the child out after
                    // it: a keep-alive as long as the timeout loses the parent
                    // every period.
                    if (options.stack.end_device_timeout) |timeout| if (keep_alive >= timeout.milliseconds())
                        @compileError("Zigbee: end_device_keep_alive_ms must be shorter than end_device_timeout");
                } else if (device.role == .end_device) {
                    // The core then keeps its own interval, 64 minutes, whatever
                    // the timeout: longer than its parent holds a frame, and
                    // than a short timeout.
                    if (device.sleepy)
                        @compileError("Zigbee: a sleepy end device must set end_device_keep_alive_ms, its poll interval");
                    if (options.stack.end_device_timeout != null)
                        @compileError("Zigbee: end_device_timeout on an end device needs end_device_keep_alive_ms");
                }
            }
            if (self.dispatching) return error.Busy;
            if (self.phase == .starting or self.phase == .running) return error.Busy;
            const previous = self.phase;
            // A successful init starts a session with zeroed counters; a failed
            // one leaves the phase and the counters as they were (table 4).
            const saved_counters = self.counters;
            self.* = .{ .phase = previous, .backend = backend, .handler = handler, .commissioning = options.commissioning };
            backend.configure(device, options.stack, options.backend, self.sink()) catch |err| {
                self.phase = previous;
                self.counters = saved_counters;
                return err;
            };
            self.phase = .starting;
            backend.start() catch {
                backend.deinit();
                self.phase = previous;
                self.counters = saved_counters;
                return error.Failure;
            };
        }

        /// Stops the stack. Every outstanding send destination is answered with
        /// `.cancelled` (after the confirmations already queued) before it returns.
        pub fn deinit(self: *Self) error{Busy}!void {
            if (self.dispatching) return error.Busy;
            if (self.phase != .starting and self.phase != .running) return;
            self.phase = .deinitialized;
            self.backend.deinit();
            self.dispatching = true;
            defer self.dispatching = false;
            while (self.pop()) |entry| {
                if (entry.body == .sent) self.deliver_sent(entry.body.sent);
            }
            for (&self.sends) |*slot| {
                if (slot.state != .active) continue;
                slot.state = .history;
                while (slot.remaining > 0) {
                    slot.remaining -= 1;
                    self.reserved -= 1;
                    self.deliver_sent(.{ .id = slot.id, .remaining = slot.remaining, .outcome = .cancelled });
                }
            }
        }

        pub fn phase_now(self: *const Self) Phase {
            return self.phase;
        }

        /// Runs the backend, then hands the queued events to the handler, then
        /// sends what is owed and submits what is due.
        pub fn process(self: *Self) error{Busy}!void {
            if (self.dispatching) return error.Busy;
            if (self.phase != .starting and self.phase != .running) return;
            self.backend.process();
            {
                self.dispatching = true;
                defer self.dispatching = false;
                self.dispatch_flags();
                while (self.pop()) |entry| self.dispatch_entry(&entry);
                self.dispatch_overflowed_attributes();
            }
            self.send_owed();
            self.submit();
        }

        /// The earliest time, in the backend's microsecond clock, `process`
        /// has work: the backend's own, a policy deadline, or now when work is pending.
        pub fn next_deadline(self: *const Self) ?u64 {
            if (self.phase != .starting and self.phase != .running) return null;
            const now_us = self.backend.now_us();
            if (self.flags.any() or self.request != null or self.ring_len > 0 or self.owed_len > 0) return now_us;
            var earliest = self.backend.next_deadline();
            const now_ms = self.backend.now_ms();
            for ([_]?u32{ self.policy.submit_at, self.policy.permit_confirm_by }) |deadline| {
                const at = deadline orelse continue;
                const wait: u64 = if (due(now_ms, at)) 0 else at -% now_ms;
                const at_us = now_us + wait * 1000;
                earliest = if (earliest) |e| @min(e, at_us) else at_us;
            }
            return earliest;
        }

        pub fn network_info(self: *const Self) ?NetworkInfo {
            if (self.phase != .running) return null;
            return self.backend.network_info();
        }

        pub fn status(self: *const Self) Counters {
            return self.counters;
        }

        // ---------------------------------------------------------------- attributes

        pub fn get(self: *Self, comptime endpoint: u8, comptime attribute: zcl.Attribute) GetError!attribute.Type {
            comptime require_attribute(endpoint, attribute);
            if (self.phase != .starting and self.phase != .running) return error.NotStarted;
            var buffer: [codec.max_value_len(attribute.data_type, attribute.Type)]u8 = undefined;
            const len = try self.backend.read_attribute(AttributeKey.of(endpoint, attribute), &buffer);
            const decoded = codec.decode_value(attribute.data_type, attribute.Type, buffer[0..len]) catch |err| {
                log.warn("attribute {s} on endpoint {d} does not decode: {t}", .{ attribute.name, endpoint, err });
                return error.UnsupportedAttribute;
            };
            return decoded.value;
        }

        /// Writes our own attribute. It produces no `attribute_changed`.
        pub fn set(self: *Self, comptime endpoint: u8, comptime attribute: zcl.Attribute, value: attribute.Type) SetError!void {
            comptime require_attribute(endpoint, attribute);
            if (self.phase != .starting and self.phase != .running) return error.NotStarted;
            if (!attribute.valid(value)) return error.InvalidValue;
            var buffer: [codec.max_value_len(attribute.data_type, attribute.Type)]u8 = undefined;
            const len = codec.encode_value(attribute.data_type, value, &buffer) catch return error.InvalidValue;
            const key = AttributeKey.of(endpoint, attribute);
            self.setting = key;
            defer self.setting = null;
            const result = self.backend.write_attribute(key, buffer[0..len]);
            switch (result) {
                .success => {},
                .unsupported_attribute => return error.UnsupportedAttribute,
                .invalid_value, .invalid_data_type => return error.InvalidValue,
                else => {
                    log.warn("set {s} on endpoint {d}: status 0x{x:0>2}", .{ attribute.name, endpoint, @backingInt(result) });
                    return error.Failure;
                },
            }
        }

        fn require_attribute(comptime endpoint: u8, comptime attribute: zcl.Attribute) void {
            if (!dev.declares_attribute(device, endpoint, attribute))
                @compileError(std.fmt.comptimePrint("Zigbee: endpoint {d} does not declare attribute {s} of cluster 0x{x:0>4}", .{ endpoint, attribute.name, attribute.cluster }));
        }

        // ---------------------------------------------------------------- sends

        /// Sends `command` from `endpoint`, which declares the command's cluster
        /// on the side that sends it. One `sent` follows per destination.
        pub fn send(self: *Self, comptime endpoint: u8, comptime command: zcl.Command, payload: command.Payload, destination: Destination) SendError!SendId {
            comptime {
                const sender: zcl.Side = if (command.side == .server) .client else .server;
                if (dev.find_instance(device, endpoint, command.cluster, sender) == null)
                    @compileError(std.fmt.comptimePrint("Zigbee: endpoint {d} does not declare cluster 0x{x:0>4} on the {t} side to send {s}", .{ endpoint, command.cluster, sender, command.name }));
                if (codec.max_payload_len(command) > max_payload)
                    @compileError("Zigbee: command " ++ command.name ++ " is longer than Device.max_payload_len");
            }
            try self.check_send();
            const tsn = self.allocate_tsn();
            return self.send_frame(endpoint, command, payload, destination, tsn, false);
        }

        /// Answers the command being handled with `command`, a response of the
        /// same cluster: echoes its TSN, goes to its source, suppresses the
        /// Default Response. Valid only inside the handler's `command`. The
        /// source is addressed by its short address, or by its IEEE address
        /// when the backend knows no usable short one (`Address.destination`);
        /// `Failure` when it knows neither. `Busy`
        /// when a send still remembered has this frame's identity (its TSN,
        /// cluster, endpoint, direction, manufacturer code and command) and a
        /// destination that can be the requester: a confirmation or a reply
        /// could not tell the two apart.
        pub fn respond(self: *Self, comptime command: zcl.Command, payload: command.Payload) RespondError!SendId {
            comptime {
                if (codec.max_payload_len(command) > max_payload)
                    @compileError("Zigbee: command " ++ command.name ++ " is longer than Device.max_payload_len");
            }
            const current = &(self.current orelse return error.NoRequest);
            const request = current.request;
            if (request.cluster != command.cluster or request.side == command.side or request.manufacturer != command.manufacturer)
                return error.NoRequest;
            try self.check_send();
            const destination = request.source.destination() orelse return error.Failure;
            const endpoint = request.endpoint;
            const id = inline for (device.endpoints) |ep| {
                if (ep.id == endpoint) break try self.send_frame(ep.id, command, payload, destination, request.tsn, true);
            } else return error.NoRequest;
            current.responded = true;
            return id;
        }

        /// Asks the core to send Report Attributes for one attribute from its
        /// storage. One `sent` follows per destination.
        pub fn report(self: *Self, comptime endpoint: u8, comptime attribute: zcl.Attribute, destination: Destination) SendError!SendId {
            comptime {
                require_attribute(endpoint, attribute);
                if (!attribute.access.report) @compileError("Zigbee: attribute " ++ attribute.name ++ " is not reportable");
            }
            try self.check_send();
            const count = try self.reserve(endpoint, attribute.cluster, destination);
            const slot = self.find_slot() orelse return error.Busy;
            const id = self.allocate_send_id();
            slot.* = .{ .state = .active, .kind = .report, .age = self.next_age(), .id = id, .cluster = attribute.cluster, .source_endpoint = endpoint, .destination = destination, .remaining = @intCast(count) };
            self.reserved += count;
            self.backend.report(.{ .send_id = id, .key = AttributeKey.of(endpoint, attribute), .destination = destination }) catch {
                self.release(slot);
                return error.Failure;
            };
            return id;
        }

        fn check_send(self: *Self) SendError!void {
            switch (self.phase) {
                .uninitialized, .deinitialized => return error.NotStarted,
                .starting => return error.NotOnNetwork,
                .running => if (self.backend.network_info() == null) return error.NotOnNetwork,
            }
        }

        /// The destination count, checked against the ring.
        fn reserve(self: *Self, endpoint: u8, cluster: u16, destination: Destination) SendError!usize {
            const count = if (destination == .bound) self.backend.destination_count(endpoint, cluster, destination) else 1;
            if (count == 0) return error.Failure;
            if (count > device.event_capacity) return error.TooManyDestinations;
            if (self.ring_len + self.reserved + count > device.event_capacity) return error.Busy;
            return count;
        }

        fn send_frame(self: *Self, comptime endpoint: u8, comptime command: zcl.Command, payload: command.Payload, destination: Destination, tsn: u8, response: bool) SendError!SendId {
            comptime if (header_max + codec.max_payload_len(command) > max_frame_len) @compileError(std.fmt.comptimePrint("Zigbee: command {s} can exceed a {d}-byte frame", .{ command.name, max_frame_len }));
            const count = try self.reserve(endpoint, command.cluster, destination);
            var scratch: [header_max + max_payload]u8 = undefined;
            const header: codec.Header = .{
                .frame_type = .cluster,
                .manufacturer = command.manufacturer,
                .direction = command.direction(),
                .disable_default_response = response,
                .tsn = tsn,
                .command = command.id,
            };
            const head = codec.encode_header(header, &scratch) catch unreachable;
            const body = codec.encode_payload(command, payload, scratch[head..]) catch return error.InvalidPayload;
            const slot = self.find_slot() orelse return error.Busy;
            // `send` picks a TSN no remembered slot holds; a response echoes
            // the request's, so its identity may already be taken.
            if (self.taken(slot, header, command.cluster, endpoint, destination)) return error.Busy;
            // A reused history slot is forgotten: a late reply to it matches nothing.
            slot.* = .{};
            @memcpy(slot.frame[0 .. head + body], scratch[0 .. head + body]);
            const id = self.allocate_send_id();
            slot.state = .active;
            slot.kind = .frame;
            slot.age = self.next_age();
            slot.id = id;
            slot.tsn = tsn;
            slot.cluster = command.cluster;
            slot.frame_type = .cluster;
            slot.command = command.id;
            slot.direction = command.direction();
            slot.manufacturer = command.manufacturer;
            slot.source_endpoint = endpoint;
            slot.destination = destination;
            slot.remaining = @intCast(count);
            slot.frame_len = @intCast(head + body);
            self.reserved += count;
            self.backend.send(.{
                .send_id = id,
                .source_endpoint = endpoint,
                .profile = comptime profile_of(endpoint),
                .cluster = command.cluster,
                .destination = destination,
                .tsn = tsn,
                .frame = slot.frame[0..slot.frame_len],
            }) catch {
                self.release(slot);
                return error.Failure;
            };
            return id;
        }

        /// Undoes a send the backend refused at its first destination.
        fn release(self: *Self, slot: *Slot) void {
            self.reserved -= slot.remaining;
            slot.* = .{};
        }

        /// The slot a new send takes, without taking it: a free one, else the
        /// oldest history.
        fn find_slot(self: *Self) ?*Slot {
            var oldest: ?*Slot = null;
            for (&self.sends) |*slot| {
                switch (slot.state) {
                    .free => return slot,
                    .active => {},
                    .history => if (oldest == null or slot.age -% oldest.?.age > std.math.maxInt(u31)) {
                        oldest = slot;
                    },
                }
            }
            return oldest;
        }

        /// Whether a remembered frame send other than `reused` has the
        /// identity of `header` from `endpoint` on `cluster` and a destination
        /// overlapping `destination`. A report slot holds no TSN of ours (the
        /// core numbers its frame) and is confirmed by its `SendId`.
        fn taken(self: *const Self, reused: *const Slot, header: codec.Header, cluster: u16, endpoint: u8, destination: Destination) bool {
            for (&self.sends) |*slot| {
                if (slot.state == .free or slot.kind != .frame or slot == reused) continue;
                if (slot.tsn == header.tsn and slot.cluster == cluster and slot.source_endpoint == endpoint and
                    slot.frame_type == header.frame_type and slot.direction == header.direction and
                    slot.manufacturer == header.manufacturer and slot.command == header.command and
                    slot.destination.overlaps(destination)) return true;
            }
            return false;
        }

        fn next_age(self: *Self) u32 {
            self.send_age +%= 1;
            return self.send_age;
        }

        fn allocate_send_id(self: *Self) SendId {
            while (true) {
                const id: SendId = @fromBackingInt(@intCast(self.next_send_id));
                self.next_send_id +%= 1;
                for (self.sends) |slot| {
                    if (slot.state != .free and slot.id == id) break;
                } else return id;
            }
        }

        fn allocate_tsn(self: *Self) u8 {
            while (true) {
                const tsn = self.next_tsn;
                self.next_tsn +%= 1;
                for (self.sends) |slot| {
                    if (slot.state != .free and slot.kind == .frame and slot.tsn == tsn) break;
                } else return tsn;
            }
        }

        fn profile_of(comptime endpoint: u8) u16 {
            for (device.endpoints) |ep| {
                if (ep.id == endpoint) return @backingInt(ep.profile);
            }
            return @backingInt(dev.Profile.home_automation);
        }

        fn runtime_profile(endpoint: u8) u16 {
            inline for (device.endpoints) |ep| {
                if (ep.id == endpoint) return @backingInt(ep.profile);
            }
            return @backingInt(dev.Profile.home_automation);
        }

        // ---------------------------------------------------------------- commissioning

        /// Table 8. A request waits until the end of `process`.
        pub fn commission(self: *Self, request: CommissionRequest) CommissionError!void {
            if (self.phase != .starting and self.phase != .running) return error.NotStarted;
            if (request == .form and device.role != .coordinator) return error.Unsupported;
            switch (self.commissioning) {
                .manual => {
                    if (self.phase == .starting and request != .initialize) return error.Busy;
                    if (self.request != null) return error.Busy;
                    self.request = request;
                },
                .auto => {
                    if (self.phase == .starting) return error.Busy;
                    switch (request) {
                        .initialize => {
                            if (!self.policy.stopped) return error.Busy;
                            self.schedule(request, 0);
                        },
                        .form, .steer => {
                            if (self.policy.step != null) return error.Busy;
                            self.schedule(request, 0);
                        },
                        .permit_join, .close_network => {
                            if (self.request != null) return error.Busy;
                            self.request = request;
                            if (self.policy.step) |step| if (step == .permit_join) {
                                self.policy.step = null;
                                self.policy.submit_at = null;
                            };
                            self.policy.permit_confirm_by = null;
                        },
                        .leave, .factory_reset => {
                            if (self.request != null) return error.Busy;
                            self.request = request;
                            // A request that stops the policy cancels its step
                            // now; a leave that rejoins cancels it only once the
                            // backend accepts the leave, so a refusal leaves the
                            // policy running.
                            if (request == .factory_reset or !request.leave.rejoin) {
                                self.cancel_policy_step();
                                self.policy.stopped = true;
                            }
                        },
                    }
                },
            }
        }

        fn cancel_policy_step(self: *Self) void {
            self.policy.step = null;
            self.policy.submit_at = null;
            self.policy.permit_confirm_by = null;
        }

        /// A new step supersedes the permit-join expectation of the last
        /// steering: the step's own outcome decides what follows.
        fn schedule(self: *Self, step: CommissionRequest, delay_ms: u32) void {
            self.policy.stopped = false;
            self.policy.step = step;
            self.policy.submit_at = self.backend.now_ms() +% delay_ms;
            self.policy.permit_confirm_by = null;
        }

        fn auto(self: *const Self) ?@FieldType(Commissioning, "auto") {
            return switch (self.commissioning) {
                .auto => |options| options,
                .manual => null,
            };
        }

        fn on_initialized(self: *Self, factory_new: bool) void {
            const options = self.auto() orelse return;
            if (self.policy.stopped) return;
            self.policy.step = null;
            self.policy.submit_at = null;
            if (factory_new) {
                self.schedule(if (device.role == .coordinator) .form else .steer, 0);
            } else if (device.role == .coordinator or (device.role == .router and options.router_permit_join)) {
                self.schedule(.{ .permit_join = .{ .seconds = options.permit_join_seconds } }, 0);
            }
        }

        /// Whether a result for `step` is the policy's, which then reacts to
        /// it. A success ends the step the policy waits on even with its
        /// retry queued, since the step's goal is met by whatever route; a
        /// failure is the policy's only while its step is in flight, as a
        /// queued retry already answers an earlier one.
        fn policy_done(self: *Self, step: CommissionStep, succeeded: bool) bool {
            const pending = self.policy.step orelse return false;
            if (pending != step) return false;
            if (!succeeded and self.policy.submit_at != null) return false;
            self.policy.step = null;
            self.policy.submit_at = null;
            return true;
        }

        fn submit(self: *Self) void {
            if (self.phase != .starting and self.phase != .running) return;
            if (self.request) |request| {
                self.request = null;
                if (self.backend.commission(request)) |_| {
                    switch (request) {
                        // The policy stopped when a leave without rejoin was
                        // requested; one that rejoins cancels its step now.
                        .leave => if (self.auto() != null) self.cancel_policy_step(),
                        .factory_reset => self.after_factory_reset = true,
                        .initialize, .form, .steer => self.after_factory_reset = false,
                        else => {},
                    }
                } else |_| self.flags.refused_request = request;
            }
            const now = self.backend.now_ms();
            if (self.policy.permit_confirm_by) |by| if (due(now, by)) {
                self.policy.permit_confirm_by = null;
                if (self.auto()) |options| if (self.policy.step == null and !self.policy.stopped)
                    self.schedule(.{ .permit_join = .{ .seconds = options.permit_join_seconds } }, 0);
            };
            const at = self.policy.submit_at orelse return;
            if (!due(now, at)) return;
            const step = self.policy.step.?;
            if (self.backend.commission(step)) |_| {
                self.policy.submit_at = null;
                if (step == .initialize or step == .form or step == .steer) self.after_factory_reset = false;
                if (step == .steer) self.policy.opened_since_steer = false;
                if (step == .permit_join) {
                    self.policy.step = null;
                    self.policy.permit_confirm_by = now +% permit_join_timeout_ms;
                }
            } else |_| {
                self.policy.submit_at = now +% retry_ms;
                self.flags.refused_policy = step;
            }
        }

        fn due(now: u32, at: u32) bool {
            return @as(i32, @bitCast(now -% at)) >= 0;
        }

        // ---------------------------------------------------------------- sink

        fn sink(self: *Self) Sink {
            return .{ .context = self, .vtable = &sink_vtable };
        }

        const sink_vtable: Sink.VTable = .{
            .signal = sink_signal,
            .attribute_changed = sink_attribute_changed,
            .frame = sink_frame,
            .confirm = sink_confirm,
        };

        fn from(context: *anyopaque) *Self {
            return @ptrCast(@alignCast(context));
        }

        fn live(self: *const Self) bool {
            return self.phase == .starting or self.phase == .running;
        }

        fn sink_signal(context: *anyopaque, signal: Signal) void {
            const self = from(context);
            if (!self.live()) return;
            switch (signal) {
                .start => self.flags.start = true,
                .initialized => |value| self.flags.initialized = value,
                .formed => |value| self.flags.formed = value,
                .steered => |value| self.flags.steered = value,
                .permit_join => |value| self.flags.permit_join = value.seconds,
                .left => self.flags.left = true,
                .leave_failed => |value| self.flags.leave_failed = value,
                .parent_lost => self.flags.parent_lost = true,
                .device_announced => |value| {
                    if (self.phase != .running) return;
                    const entry = self.push() orelse {
                        self.counters.dropped_device_events +|= 1;
                        return;
                    };
                    entry.body = .{ .device_announced = .{ .short_address = value.short_address, .ieee = value.ieee } };
                },
                .child_left => |value| {
                    if (self.phase != .running) return;
                    const entry = self.push() orelse {
                        self.counters.dropped_device_events +|= 1;
                        return;
                    };
                    entry.body = .{ .child_left = value.ieee };
                },
            }
        }

        fn sink_attribute_changed(context: *anyopaque, key: AttributeKey) void {
            const self = from(context);
            if (!self.live()) return;
            if (self.setting) |setting| if (setting.eql(key)) return;
            const index = attribute_index(key) orelse return;
            if (self.pending_attributes.isSet(index)) return;
            self.pending_attributes.set(index);
            const entry = self.push() orelse {
                self.counters.attribute_overflows +|= 1;
                return;
            };
            entry.body = .{ .attribute = @intCast(index) };
        }

        fn attribute_index(key: AttributeKey) ?usize {
            inline for (declared, 0..) |attribute, index| {
                if (attribute.key.eql(key)) return index;
            }
            return null;
        }

        fn sink_frame(context: *anyopaque, indication: Indication) bool {
            const self = from(context);
            if (!self.live()) return false;
            if (indication.frame.len == 0) {
                self.counters.dropped_frames +|= 1;
                return false;
            }
            const frame = codec.decode_frame(indication.frame) catch return false;
            const header = frame.header;
            const info: FrameInfo = .{
                .source = indication.source,
                .endpoint = indication.endpoint,
                .cluster = indication.cluster,
                .header = header,
                .origin = indication.origin,
            };
            switch (header.frame_type) {
                .cluster => {
                    if (!dev.takes(device, indication.endpoint, indication.cluster, header.direction, header.manufacturer, header.command)) return false;
                    if (self.phase == .starting) {
                        self.owe(info, .failure);
                        return true;
                    }
                    if (frame.payload.len > max_payload) {
                        self.owe(info, .insufficient_space);
                        return true;
                    }
                    const entry = self.push() orelse {
                        self.owe(info, .insufficient_space);
                        return true;
                    };
                    entry.body = .{ .command = info };
                    entry.len = @intCast(frame.payload.len);
                    @memcpy(entry.data[0..frame.payload.len], frame.payload);
                    return true;
                },
                .global => {
                    const command: foundation.Command = @fromBackingInt(@intCast(header.command));
                    switch (command) {
                        .report_attributes, .read_attributes_response, .write_attributes_response, .configure_reporting_response, .default_response => {},
                        else => return false,
                    }
                    if (frame.payload.len > max_payload) {
                        self.counters.dropped_frames +|= 1;
                        return false;
                    }
                    if (!well_formed(command, frame.payload)) {
                        log.warn("malformed global command 0x{x:0>2} from 0x{x:0>4}", .{ header.command, indication.source.short });
                        return false;
                    }
                    const entry = self.push() orelse {
                        self.counters.dropped_frames +|= 1;
                        return false;
                    };
                    entry.body = .{ .global = info };
                    entry.len = @intCast(frame.payload.len);
                    @memcpy(entry.data[0..frame.payload.len], frame.payload);
                    return false;
                },
            }
        }

        /// Whether a queued global command's payload parses as one or more of
        /// its records (ZCL 8 2.5), so the handler only sees ones that do.
        fn well_formed(command: foundation.Command, payload: []const u8) bool {
            if (payload.len == 0) return false;
            return switch (command) {
                .report_attributes => walks(foundation.ReportIterator{ .wire = payload }),
                .read_attributes_response => walks(foundation.ReadResponseIterator{ .wire = payload }),
                .write_attributes_response => walks(foundation.WriteResponseIterator{ .wire = payload }),
                .configure_reporting_response => walks(foundation.ConfigureResponseIterator{ .wire = payload }),
                .default_response => if (foundation.DefaultResponse.decode(payload)) |_| true else |_| false,
                else => unreachable,
            };
        }

        fn walks(records: anytype) bool {
            var iterator = records;
            while (iterator.next() catch return false) |_| {}
            return true;
        }

        fn owe(self: *Self, info: FrameInfo, status_code: zcl.Status) void {
            if (status_code == .insufficient_space) self.counters.dropped_commands +|= 1;
            if (!info.origin.answered()) return;
            if (self.owed_len == self.owed.len) {
                self.counters.unanswered_commands +|= 1;
                return;
            }
            self.owed[self.owed_len] = .{
                .source = info.source,
                .endpoint = info.endpoint,
                .cluster = info.cluster,
                .manufacturer = info.header.manufacturer,
                .direction = info.header.direction,
                .command = info.header.command,
                .tsn = info.header.tsn,
                .status = status_code,
            };
            self.owed_len += 1;
        }

        fn sink_confirm(context: *anyopaque, confirmation: Confirmation) bool {
            const self = from(context);
            if (!self.live()) return false;
            for (&self.sends) |*slot| {
                if (slot.state != .active) continue;
                const matched = switch (confirmation.match) {
                    .send_id => |id| slot.id == id,
                    .frame => |m| slot.kind == .frame and slot.tsn == m.tsn and slot.cluster == m.cluster and
                        slot.source_endpoint == m.source_endpoint and slot.frame_type == m.frame_type and
                        slot.direction == m.direction and slot.manufacturer == m.manufacturer and
                        slot.command == m.command and slot.destination.covers(confirmation.destination),
                };
                if (!matched) continue;
                slot.remaining -= 1;
                if (slot.remaining == 0) slot.state = .history;
                // The reserved entry becomes this confirmation's.
                self.reserved -= 1;
                const entry = self.push_reserved();
                entry.body = .{ .sent = .{ .id = slot.id, .remaining = slot.remaining, .outcome = confirmation.outcome } };
                return true;
            }
            return false;
        }

        // ---------------------------------------------------------------- ring

        fn push(self: *Self) ?*Entry {
            if (self.ring_len + self.reserved >= device.event_capacity) return null;
            return self.push_reserved();
        }

        fn push_reserved(self: *Self) *Entry {
            std.debug.assert(self.ring_len < device.event_capacity);
            const index = (self.ring_head + self.ring_len) % device.event_capacity;
            self.ring_len += 1;
            self.ring[index].len = 0;
            return &self.ring[index];
        }

        fn pop(self: *Self) ?Entry {
            if (self.ring_len == 0) return null;
            const entry = self.ring[self.ring_head];
            self.ring_head = (self.ring_head + 1) % device.event_capacity;
            self.ring_len -= 1;
            return entry;
        }

        // ---------------------------------------------------------------- dispatch

        fn deliver_network(self: *Self, event: NetworkEvent) void {
            if (@hasDecl(Handler, "network")) self.handler.network(self, event);
        }

        fn deliver_sent(self: *Self, value: Sent) void {
            if (@hasDecl(Handler, "sent")) self.handler.sent(self, value);
        }

        fn failed(self: *Self, step: CommissionStep, result: Result) void {
            self.deliver_network(.{ .commissioning_failed = .{ .step = step, .reason = .{ .status = result } } });
        }

        /// The policy reacts to each event before the handler sees it, so a
        /// `commission` call from the handler acts on that reaction (table 8)
        /// instead of being overridden by it.
        fn dispatch_flags(self: *Self) void {
            const flags = self.flags;
            self.flags = .{};
            if (flags.start and self.phase == .starting) {
                if (self.auto() != null) self.schedule(.initialize, 0) else self.deliver_network(.ready);
            }
            if (flags.initialized) |value| {
                const starting = self.phase == .starting;
                const ours = self.policy_done(.initialize, value.result.status == .success);
                if (value.result.status == .success) {
                    self.phase = .running;
                    if (starting or ours) self.on_initialized(value.factory_new);
                    self.deliver_network(.{ .started = .{ .factory_new = value.factory_new } });
                } else {
                    if (ours) self.schedule(.initialize, retry_ms);
                    self.failed(.initialize, value.result);
                }
            }
            if (self.phase == .running) {
                if (flags.formed) |result| {
                    const ours = self.policy_done(.form, result.status == .success);
                    if (result.status == .success) {
                        if (ours) self.schedule(.steer, 0);
                        self.deliver_network(.formed);
                    } else {
                        if (ours) self.schedule(.form, retry_ms);
                        self.failed(.form, result);
                    }
                }
                if (flags.steered) |result| {
                    const ours = self.policy_done(.steer, result.status == .success);
                    if (result.status == .success) {
                        // Steering may report the network open before its
                        // own completion (table 8); that status is the one
                        // the coordinator expects.
                        if (ours and device.role == .coordinator and !self.policy.opened_since_steer)
                            self.policy.permit_confirm_by = self.backend.now_ms() +% permit_join_timeout_ms;
                        self.deliver_network(.joined);
                    } else {
                        if (ours) self.schedule(.steer, retry_ms);
                        self.failed(.steer, result);
                    }
                }
                if (flags.permit_join) |seconds| {
                    self.policy.opened_since_steer = seconds > 0;
                    if (seconds > 0) {
                        // The network is open, by whatever route: the
                        // expectation is met, and the policy's own permit
                        // join, queued or due, would only restart the window.
                        self.policy.permit_confirm_by = null;
                        if (self.policy.step) |step| if (step == .permit_join) {
                            self.policy.step = null;
                            self.policy.submit_at = null;
                        };
                    }
                    self.deliver_network(.{ .permit_join = .{ .seconds = seconds } });
                }
                if (flags.left) {
                    // A leave without rejoin or a factory reset stopped the
                    // policy when it was requested, and a stopped policy
                    // waits for the application's `initialize`, `form` or
                    // `steer` (table 8). One the application restarted
                    // before this `left` arrived runs on: off the network,
                    // it initializes again.
                    if (self.auto() != null and !self.policy.stopped) self.schedule(.initialize, 0);
                    self.deliver_network(.left);
                }
                // The policy stays as the accepted leave left it (table 8).
                if (flags.leave_failed) |result| self.failed(.leave, result);
                if (flags.parent_lost) self.deliver_network(.parent_lost);
                // Our factory reset ends in the core's leave signal and no
                // start signal (T7); a start signal that comes as well, with
                // the leave or alone, gives no second `ready`. An
                // `initialize`, `form` or `steer` accepted since then
                // cancelled it (`submit`).
                if (self.after_factory_reset and (flags.left or flags.start)) {
                    self.after_factory_reset = false;
                    self.deliver_network(.ready);
                }
            }
            if (flags.refused_request) |step| {
                self.deliver_network(.{ .commissioning_failed = .{ .step = step, .reason = .refused } });
            }
            if (flags.refused_policy) |step| {
                self.deliver_network(.{ .commissioning_failed = .{ .step = step, .reason = .refused } });
            }
        }

        fn dispatch_entry(self: *Self, entry: *const Entry) void {
            switch (entry.body) {
                .sent => |value| self.deliver_sent(value),
                .attribute => |index| {
                    if (!self.pending_attributes.isSet(index)) return;
                    self.pending_attributes.unset(index);
                    self.deliver_attribute(index);
                },
                .device_announced => |value| self.deliver_network(.{ .device_announced = .{ .short_address = value.short_address, .ieee = value.ieee } }),
                .child_left => |ieee| self.deliver_network(.{ .child_left = .{ .ieee = ieee } }),
                .global => |info| self.dispatch_global(info, entry.data[0..entry.len]),
                .command => |info| self.dispatch_command(info, entry.data[0..entry.len]),
            }
        }

        fn dispatch_overflowed_attributes(self: *Self) void {
            while (self.pending_attributes.findFirstSet()) |index| {
                self.pending_attributes.unset(index);
                self.deliver_attribute(index);
            }
        }

        fn deliver_attribute(self: *Self, index: usize) void {
            if (!@hasDecl(Handler, "attribute_changed")) return;
            inline for (declared, 0..) |attribute, i| {
                if (i == index) {
                    const a = attribute.value.attribute;
                    var buffer: [codec.max_value_len(a.data_type, a.Type)]u8 = undefined;
                    const len = self.backend.read_attribute(attribute.key, &buffer) catch {
                        log.warn("changed attribute {s} on endpoint {d} cannot be read", .{ a.name, attribute.key.endpoint });
                        return;
                    };
                    self.handler.attribute_changed(self, .{ .key = attribute.key, .data_type = a.data_type, .value = buffer[0..len] });
                    return;
                }
            }
        }

        fn dispatch_global(self: *Self, info: FrameInfo, payload: []const u8) void {
            const command: foundation.Command = @fromBackingInt(@intCast(info.header.command));
            if (command == .report_attributes) {
                if (@hasDecl(Handler, "report")) self.handler.report(self, .{
                    .source = info.source,
                    .endpoint = info.endpoint,
                    .cluster = info.cluster,
                    .manufacturer = info.header.manufacturer,
                    .payload = payload,
                });
                return;
            }
            if (!@hasDecl(Handler, "zcl_response")) return;
            var response: Response = .{
                .send_id = null,
                .source = info.source,
                .endpoint = info.endpoint,
                .cluster = info.cluster,
                .manufacturer = info.header.manufacturer,
                .body = .{ .global = .{ .command = command, .payload = payload } },
            };
            if (command == .default_response) {
                // `sink_frame` queues only a Default Response that decodes.
                const decoded = foundation.DefaultResponse.decode(payload) catch unreachable;
                response.body = .{ .default_response = decoded };
                response.send_id = self.match_response(info, decoded.command);
            }
            self.handler.zcl_response(self, response);
        }

        /// The remembered send a reply answers: one frame send at most, since
        /// no two share an identity with overlapping destinations. A reply
        /// carries the answered command's manufacturer code; it does not say
        /// whether that command was cluster-specific, and this layer sends
        /// only cluster-specific ones.
        fn match_response(self: *const Self, info: FrameInfo, answered: u8) ?SendId {
            for (self.sends) |slot| {
                if (slot.state == .free or slot.kind != .frame) continue;
                if (slot.tsn == info.header.tsn and slot.cluster == info.cluster and slot.source_endpoint == info.endpoint and
                    slot.frame_type == .cluster and slot.direction != info.header.direction and
                    slot.manufacturer == info.header.manufacturer and slot.command == answered and
                    slot.destination.admits(info.source)) return slot.id;
            }
            return null;
        }

        fn dispatch_command(self: *Self, info: FrameInfo, payload: []const u8) void {
            const side: zcl.Side = if (info.header.direction == .to_server) .server else .client;
            const request: CommandRequest = .{
                .source = info.source,
                .endpoint = info.endpoint,
                .cluster = info.cluster,
                .side = side,
                .manufacturer = info.header.manufacturer,
                .command = info.header.command,
                .tsn = info.header.tsn,
                .disable_default_response = info.header.disable_default_response,
                .origin = info.origin,
                .payload = payload,
            };
            const found = self.check_command(&request);
            switch (found) {
                .unsupported => return self.default_response(&request, .unsupported_cluster_command),
                .malformed => return self.default_response(&request, .malformed_command),
                .response => |answered| {
                    if (@hasDecl(Handler, "zcl_response")) self.handler.zcl_response(self, .{
                        .send_id = self.match_response(info, answered),
                        .source = info.source,
                        .endpoint = info.endpoint,
                        .cluster = info.cluster,
                        .manufacturer = info.header.manufacturer,
                        .body = .{ .cluster = .{ .command = info.header.command, .payload = payload } },
                    });
                    if (!request.disable_default_response) self.default_response(&request, .success);
                },
                .request => {
                    if (!@hasDecl(Handler, "command")) return self.default_response(&request, .unsupported_cluster_command);
                    self.current = .{ .request = &request };
                    const result: zcl.CommandResult = self.handler.command(self, request);
                    const responded = self.current.?.responded;
                    self.current = null;
                    switch (result) {
                        .status => |code| if (!responded and (code != .success or !request.disable_default_response)) self.default_response(&request, code),
                        .responded => if (!responded) self.default_response(&request, .failure),
                    }
                },
            }
        }

        const Check = union(enum) { unsupported, malformed, response: u8, request };

        fn check_command(self: *const Self, request: *const CommandRequest) Check {
            _ = self;
            inline for (commands) |declared_command| {
                const command = declared_command.command;
                if (request.is(declared_command.endpoint, command)) {
                    _ = codec.decode_payload(command, request.payload) catch return .malformed;
                    if (command.response_to) |answered| return .{ .response = answered };
                    return .request;
                }
            }
            return .unsupported;
        }

        /// A Default Response to `request`, echoing its TSN; never queued.
        fn default_response(self: *Self, request: *const CommandRequest, code: zcl.Status) void {
            if (!request.origin.answered()) return;
            self.send_default_response(request.source, request.endpoint, request.cluster, request.manufacturer, if (request.side == .server) .to_server else .to_client, request.command, request.tsn, code);
        }

        fn send_default_response(self: *Self, source: Address, endpoint: u8, cluster: u16, manufacturer: ?u16, request_direction: codec.Direction, command: u8, tsn: u8, code: zcl.Status) void {
            const destination = source.destination() orelse {
                self.counters.refused_responses +|= 1;
                return;
            };
            var frame: [header_max + 2]u8 = undefined;
            const head = codec.encode_header(.{
                .frame_type = .global,
                .manufacturer = manufacturer,
                .direction = if (request_direction == .to_server) .to_client else .to_server,
                .disable_default_response = true,
                .tsn = tsn,
                .command = @backingInt(foundation.Command.default_response),
            }, &frame) catch unreachable;
            const body = (foundation.DefaultResponse{ .command = command, .status = code }).encode(frame[head..]) catch unreachable;
            self.backend.send(.{
                .send_id = null,
                .source_endpoint = endpoint,
                .profile = runtime_profile(endpoint),
                .cluster = cluster,
                .destination = destination,
                .tsn = tsn,
                .frame = frame[0 .. head + body],
            }) catch {
                self.counters.refused_responses +|= 1;
            };
        }

        fn send_owed(self: *Self) void {
            for (self.owed[0..self.owed_len]) |owed| {
                self.send_default_response(owed.source, owed.endpoint, owed.cluster, owed.manufacturer, owed.direction, owed.command, owed.tsn, owed.status);
            }
            self.owed_len = 0;
        }
    };
}
