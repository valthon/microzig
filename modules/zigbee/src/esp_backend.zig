//! `zigbee.esp.Backend`: the backend contract of docs/design/zigbee-api.md
//! (table 7) over the ESP Zigbee core's `ezb_*` API. `Node` owns one; its C
//! callbacks find it through `owner.zig`, as the platform layer's do, and run
//! only inside `Node.process` or inside a core call this backend made.
const std = @import("std");
const c = @import("c");
const build = @import("zigbee_build");
const owner = @import("owner.zig");
const app = @import("application.zig");
const dev = @import("device.zig");
const zcl = @import("zcl.zig");
const codec = zcl.codec;
const map = @import("esp_backend/map.zig");
const descriptors = @import("esp_backend/descriptors.zig");

const log = std.log.scoped(.zigbee);

extern fn microzig_zigbee_endpoint(endpoint: u8, profile: u16, device_id: u16, version: u8) c.ezb_af_ep_desc_t;
extern fn microzig_zigbee_report(
    destination: *const c.ezb_address_t,
    destination_endpoint: u8,
    source_endpoint: u8,
    cluster: u16,
    to_client: bool,
    attribute: u16,
    manufacturer_specific: bool,
    manufacturer: u16,
    confirm: c.ezb_af_user_cnf_callback_t,
    context: ?*anyopaque,
) c.ezb_err_t;

pub const Backend = struct {
    /// The core's table sizes for `ezb_config_memory`; zero keeps the core's
    /// default. The binding tables come from `Stack.binding_table_size`.
    pub const Tables = struct {
        address: u16 = 0,
        neighbor: u16 = 0,
        route: u16 = 0,
        route_discovery: u16 = 0,
        route_record: u16 = 0,
        key_pairs: u16 = 0,
        groups: u16 = 0,
    };

    /// Decision 6: the core's single registrations stay usable by `zigbee.c`
    /// code through these hooks.
    pub const Options = struct {
        tables: Tables = .{},
        /// Every action id the backend does not consume (all but `SET_ATTR_VALUE`).
        action_hook: c.ezb_zcl_core_action_callback_t = null,
        /// Every raw frame, per endpoint, that `Application` does not take;
        /// its result is the hook's.
        raw_hook: c.ezb_zcl_raw_frame_callback_t = null,
        /// Every APS confirmation that matches no send of this layer.
        confirm_hook: c.ezb_apsde_data_confirm_callback_t = null,
        /// Every APS data indication, before the backend delivers anything;
        /// true consumes the frame, so neither `Application` nor the core
        /// sees it.
        indication_hook: c.ezb_apsde_data_indication_callback_t = null,
    };

    /// The `Node` the backend runs: set by `Node.init`.
    pub const NodeHandle = struct {
        context: *anyopaque,
        process: *const fn (*anyopaque) void,
        next_deadline: *const fn (*anyopaque) ?u64,
    };

    const State = enum { ready, configured, started, stopped };

    /// The device-specific half, generated at `configure` from the declaration.
    const Ops = struct {
        role: dev.Role,
        /// Ascending id, with each endpoint's profile.
        endpoints: []const map.Endpoint,
        takes: map.Takes,
        key_of: *const fn (endpoint: u8, cluster: u16, side: zcl.Side, attribute: u16) ?dev.AttributeKey,
        read: *const fn (key: dev.AttributeKey, out: []u8) error{UnsupportedAttribute}!usize,
        write: *const fn (key: dev.AttributeKey, wire: []const u8) zcl.Status,
    };

    owner: *owner.Owner,
    node: NodeHandle,
    state: State = .ready,
    sink: ?app.Sink = null,
    options: Options = .{},
    ops: *const Ops = undefined,
    default_responses: map.DefaultResponses = .{},
    /// A custom cluster's handlers were not registered: their `init_func`
    /// runs inside the device's registration and returns nothing to the core.
    custom_handlers_failed: bool = false,

    /// Decision 7: `zczr` archives hold the coordinator and router, `zed`
    /// archives the end device.
    pub fn supports(comptime role: dev.Role) bool {
        return switch (role) {
            .coordinator, .router => build.role == .zczr,
            .end_device => build.role == .zed,
        };
    }

    // ---------------------------------------------------------------- lifecycle

    /// Decision 7's order: memory, device type, rx-on-when-idle, end device
    /// timeout, keep-alive, channels, security; then the device and the
    /// handlers. The timeout comes first because the core derives a default
    /// keep-alive from it (`nwk.h`). The core can neither unregister a device
    /// (`af.h`) nor undo a setting, so a failure ends the core session as
    /// `deinit` does, and the backend refuses `configure` (`Busy`) until
    /// `Node.deinit` and `Node.init` start the next. The device's
    /// registration registers the custom clusters' handlers, and a failure
    /// there fails `configure` too. Adding the signal handler is the last
    /// call that can fail, so a failure leaves no handler to remove.
    pub fn configure(self: *Backend, comptime device: dev.Device, stack: app.Stack, options: Options, sink: app.Sink) error{ Busy, Failure }!void {
        if (self.state != .ready or owner.active.load(.acquire) != self.owner) return error.Busy;
        errdefer {
            self.owner.backend = null;
            c.ezb_core_deinit();
            self.stop();
        }
        const Plan = DevicePlan(device);
        try check(c.ezb_config_memory(&.{
            .buffer_pool_size = 0,
            .address_table_size = options.tables.address,
            .neighbor_table_size = options.tables.neighbor,
            .route_table_size = options.tables.route,
            .route_discovery_table_size = options.tables.route_discovery,
            .route_record_table_size = options.tables.route_record,
            .aps_key_pair_set_size = options.tables.key_pairs,
            .aps_bind_table_src_size = stack.binding_table_size,
            .aps_bind_table_dst_size = stack.binding_table_size,
            .aps_group_table_size = options.tables.groups,
        }));
        try check(c.ezb_nwk_set_device_type(switch (device.role) {
            .coordinator => c.EZB_NWK_DEVICE_TYPE_COORDINATOR,
            .router => c.EZB_NWK_DEVICE_TYPE_ROUTER,
            .end_device => c.EZB_NWK_DEVICE_TYPE_END_DEVICE,
        }));
        c.ezb_set_rx_on_when_idle(!device.sleepy);
        if (stack.end_device_timeout) |timeout| c.ezb_nwk_set_ed_timeout(map.ed_timeout(timeout));
        if (stack.end_device_keep_alive_ms) |ms| c.ezb_nwk_set_keepalive_interval(ms);
        if (stack.primary_channel_mask) |mask| try check(c.ezb_bdb_set_primary_channel_set(mask));
        if (stack.secondary_channel_mask) |mask| try check(c.ezb_bdb_set_secondary_channel_set(mask));
        if (stack.distributed_security) c.ezb_aps_secur_enable_distributed_security(true);

        self.ops = &Plan.ops;
        self.options = options;
        self.sink = sink;
        self.owner.backend = self;
        try Plan.register();
        if (self.custom_handlers_failed) return error.Failure;
        try check(c.ezb_app_signal_add_handler(on_signal));
        c.ezb_zcl_core_action_handler_register(on_action);
        c.ezb_zcl_raw_command_handler_register(on_raw_frame);
        c.ezb_apsde_data_confirm_handler_register(on_confirm);
        c.ezb_apsde_data_indication_handler_register(on_indication);
        self.state = .configured;
    }

    pub fn start(self: *Backend) error{Failure}!void {
        if (self.state != .configured) return error.Failure;
        // The pinned core starts its endpoints here; BDB waits for `initialize`.
        check(c.ezb_dev_start(false)) catch return error.Failure;
        self.state = .started;
    }

    /// Stops the core (`ezb_core_deinit`, as `Node.deinit` requires first) and
    /// drops the routing, so a late callback finds no backend. `Node.deinit`
    /// and `Node.init` follow before the next `configure`.
    pub fn deinit(self: *Backend) void {
        if (self.state == .configured or self.state == .started) {
            self.owner.backend = null;
            c.ezb_app_signal_remove_handler(on_signal);
            c.ezb_core_deinit();
        }
        self.stop();
    }

    fn stop(self: *Backend) void {
        self.sink = null;
        self.default_responses = .{};
        self.state = .stopped;
    }

    pub fn process(self: *Backend) void {
        self.node.process(self.node.context);
    }

    pub fn next_deadline(self: *const Backend) ?u64 {
        return self.node.next_deadline(self.node.context);
    }

    pub fn now_us(self: *const Backend) u64 {
        return self.owner.alarms.now_us();
    }

    /// Table 7: the core's millisecond alarm clock, which its own timers use.
    pub fn now_ms(self: *const Backend) u32 {
        _ = self;
        return c.ezb_plat_milli_alarm_get_now();
    }

    pub fn network_info(self: *const Backend) ?app.NetworkInfo {
        if (self.state != .started or !c.ezb_bdb_dev_joined()) return null;
        var extended: c.ezb_extpanid_t = .{};
        c.ezb_get_extended_panid(&extended);
        return .{
            .role = self.ops.role,
            .short_address = c.ezb_get_short_address(),
            .pan_id = c.ezb_get_panid(),
            .extended_pan_id = map.ieee_from_c(extended),
            .channel = c.ezb_get_current_channel(),
        };
    }

    pub fn commission(self: *Backend, request: app.CommissionRequest) error{Refused}!void {
        if (self.state != .started) return error.Refused;
        // The core acts on a leave or a reset only on a network (bdb.h,
        // ezb_bdb_reset_via_local_action); off one it would accept the call
        // and raise nothing, so refuse it here and the application hears so.
        if ((request == .leave or request == .factory_reset) and !c.ezb_bdb_dev_joined()) return error.Refused;
        const result = switch (request) {
            .initialize => c.ezb_bdb_start_top_level_commissioning(c.EZB_BDB_MODE_INITIALIZATION),
            .form => c.ezb_bdb_start_top_level_commissioning(c.EZB_BDB_MODE_NETWORK_FORMATION),
            .steer => c.ezb_bdb_start_top_level_commissioning(c.EZB_BDB_MODE_NETWORK_STEERING),
            .permit_join => |window| c.ezb_bdb_open_network(window.seconds),
            .close_network => c.ezb_bdb_close_network(),
            // Table 7: a Mgmt_Leave_req to our own address. `left` follows
            // from ZDO_SIGNAL_LEAVE.
            .leave => |leave| leave: {
                var ieee: c.ezb_extaddr_t = .{};
                c.ezb_get_extended_address(&ieee);
                break :leave c.ezb_zdo_nwk_mgmt_leave_req(&.{
                    .dst_nwk_addr = c.ezb_get_short_address(),
                    .field = .{ .device_addr = ieee, .remove_children = false, .rejoin = leave.rejoin },
                    .cb = on_leave_result,
                    .user_ctx = null,
                });
            },
            // T7: the reset raises ZDO_SIGNAL_LEAVE, reported as `left`.
            .factory_reset => reset: {
                c.ezb_bdb_reset_via_local_action();
                break :reset c.EZB_ERR_NONE;
            },
        };
        if (result != c.EZB_ERR_NONE) {
            log.warn("commission {t} refused: error {d}", .{ request, result });
            return error.Refused;
        }
    }

    // ---------------------------------------------------------------- attributes

    pub fn read_attribute(self: *const Backend, key: dev.AttributeKey, out: []u8) error{UnsupportedAttribute}!usize {
        if (self.state == .ready or self.state == .stopped) return error.UnsupportedAttribute;
        return self.ops.read(key, out);
    }

    pub fn write_attribute(self: *Backend, key: dev.AttributeKey, wire: []const u8) zcl.Status {
        if (self.state == .ready or self.state == .stopped) return .failure;
        return self.ops.write(key, wire);
    }

    // ---------------------------------------------------------------- sends

    pub fn destination_count(self: *const Backend, source_endpoint: u8, cluster: u16, destination: app.Destination) usize {
        _ = self;
        if (destination != .bound) return 1;
        var bindings = Bindings.init(source_endpoint, cluster);
        var count: usize = 0;
        while (bindings.next()) |_| count += 1;
        return count;
    }

    /// Table 7, send: one APS data request per resolved destination.
    pub fn send(self: *Backend, request: app.SendRequest) error{Refused}!void {
        if (self.state != .started) return error.Refused;
        if (request.send_id == null) return self.send_untracked(request);
        if (request.destination != .bound) {
            const resolved = map.target(request.destination).?;
            submit(request, request.frame, resolved) catch return error.Refused;
            return;
        }
        var bindings = Bindings.init(request.source_endpoint, request.cluster);
        var index: usize = 0;
        while (bindings.next()) |destination| : (index += 1) {
            submit(request, request.frame, map.target(destination).?) catch {
                if (index == 0) return error.Refused;
                self.refuse_later(request, destination);
            };
        }
        if (index == 0) return error.Refused;
    }

    /// A Default Response of `Application`: copied here before `send`
    /// returns, kept until its confirmation.
    fn send_untracked(self: *Backend, request: app.SendRequest) error{Refused}!void {
        const resolved = map.target(request.destination) orelse return error.Refused;
        const copy = self.default_responses.take(request.source_endpoint, request.cluster, request.destination, request.frame) orelse return error.Refused;
        submit(request, copy.bytes(), resolved) catch {
            copy.* = .{};
            return error.Refused;
        };
    }

    /// A destination the core refused after the first: the request is at
    /// hand, so it is confirmed by its `SendId`.
    fn refuse_later(self: *Backend, request: app.SendRequest, destination: app.Destination) void {
        const sink = self.sink orelse return;
        const id = request.send_id orelse return;
        _ = sink.confirm(.{ .match = .{ .send_id = id }, .destination = destination, .outcome = .refused });
    }

    fn submit(request: app.SendRequest, frame: []const u8, resolved: map.Target) error{Refused}!void {
        // Table 7, argument rules: radius 0 (the stack's default), no APS
        // security, acknowledgement for a unicast only.
        const result = c.ezb_apsde_data_request(&.{
            .dst_address = resolved.address,
            .src_endpoint = request.source_endpoint,
            .dst_endpoint = resolved.endpoint,
            .cluster_id = request.cluster,
            .profile_id = request.profile,
            .radius = 0,
            .alias_seq_num = 0,
            .alias_src_addr = 0,
            .tx_options = resolved.tx_options,
            .asdu_length = @intCast(frame.len),
            .asdu = @constCast(frame.ptr),
        });
        if (result != c.EZB_ERR_NONE) return error.Refused;
    }

    /// Table 7, report: the core's Report Attributes sender, once per
    /// destination, with the `SendId` as the confirmation's context.
    pub fn report(self: *Backend, request: app.ReportRequest) error{Refused}!void {
        if (self.state != .started) return error.Refused;
        if (request.destination != .bound) {
            report_to(request, request.destination) catch return error.Refused;
            return;
        }
        var bindings = Bindings.init(request.key.endpoint, request.key.cluster);
        var index: usize = 0;
        while (bindings.next()) |destination| : (index += 1) {
            report_to(request, destination) catch {
                if (index == 0) return error.Refused;
                if (self.sink) |sink| _ = sink.confirm(.{ .match = .{ .send_id = request.send_id }, .destination = destination, .outcome = .refused });
            };
        }
        if (index == 0) return error.Refused;
    }

    fn report_to(request: app.ReportRequest, destination: app.Destination) error{Refused}!void {
        const resolved = map.target(destination) orelse return error.Refused;
        const result = microzig_zigbee_report(
            &resolved.address,
            resolved.endpoint,
            request.key.endpoint,
            request.key.cluster,
            request.key.side == .server,
            request.key.attribute,
            request.key.manufacturer != null,
            request.key.manufacturer orelse 0,
            on_report_confirm,
            context_of(request.send_id),
        );
        if (result != c.EZB_ERR_NONE) return error.Refused;
    }

    /// The `SendId` as the confirmation's `user_ctx`, offset so it is never null.
    fn context_of(id: app.SendId) ?*anyopaque {
        return @ptrFromInt(@as(usize, @backingInt(id)) + 1);
    }

    fn id_of(context: ?*anyopaque) ?app.SendId {
        const value = @intFromPtr(context);
        if (value == 0 or value > std.math.maxInt(u16) + 1) return null;
        return @fromBackingInt(@as(u16, @intCast(value - 1)));
    }

    // ---------------------------------------------------------------- callbacks

    fn active() ?*Backend {
        const state = owner.active.load(.acquire) orelse return null;
        return @ptrCast(@alignCast(state.backend orelse return null));
    }

    const lookup: map.Lookup = .{ .ieee_of = ieee_of, .short_of = short_of };

    fn ieee_of(_: ?*anyopaque, short: u16) ?u64 {
        var ieee: c.ezb_extaddr_t = .{};
        if (c.ezb_address_extended_by_short(short, &ieee) != c.EZB_ERR_NONE) return null;
        return map.ieee_from_c(ieee);
    }

    fn short_of(_: ?*anyopaque, ieee: u64) ?u16 {
        var short: c.ezb_shortaddr_t = 0;
        if (c.ezb_address_short_by_extended(&map.ieee_to_c(ieee), &short) != c.EZB_ERR_NONE) return null;
        return short;
    }

    /// Table 7, event: signal.
    fn on_signal(signal: [*c]const c.ezb_app_signal_t) callconv(.c) bool {
        const self = active() orelse return false;
        const sink = self.sink orelse return false;
        const kind = c.ezb_app_signal_get_type(signal);
        const factory_new = map.wants_factory_new(kind) and c.ezb_bdb_is_factory_new();
        const mapped = map.signal(kind, c.ezb_app_signal_get_params(signal), factory_new) orelse return false;
        sink.signal(mapped.signal);
        return mapped.consumed;
    }

    /// Table 7, event: attribute changed, for clusters below 0x8000. A custom
    /// cluster's change comes from its `write_attr_cb` alone (T8), which
    /// carries the manufacturer code; this action carries none, so the key
    /// is the one `map.check_identity` leaves for the id.
    fn on_action(id: c.ezb_zcl_core_action_callback_id_t, message: ?*anyopaque) callconv(.c) void {
        const self = active() orelse return;
        if (id != c.EZB_ZCL_CORE_SET_ATTR_VALUE_CB_ID) {
            if (self.options.action_hook) |hook| hook(id, message);
            return;
        }
        const set: *c.ezb_zcl_set_attr_value_message_t = @ptrCast(@alignCast(message orelse return));
        set.out.result = @intCast(c.EZB_ZCL_STATUS_SUCCESS);
        if (set.info.status != c.EZB_ZCL_STATUS_SUCCESS or map.custom_cluster(set.info.cluster_id)) return;
        const sink = self.sink orelse return;
        const side = map.side_of(set.info.cluster_role) orelse return;
        const key = self.ops.key_of(set.info.dst_ep, set.info.cluster_id, side, set.in.attribute.id) orelse return;
        sink.attribute_changed(key);
    }

    fn receiver(self: *const Backend) map.Receiver {
        return .{ .endpoints = self.ops.endpoints, .takes = self.ops.takes, .membership = membership, .lookup = lookup };
    }

    const membership: map.Membership = .{ .in_group = in_group };

    fn in_group(_: ?*anyopaque, endpoint: u8, group: u16) bool {
        return c.ezb_aps_group_table_is_endpoint_in_group(endpoint, group);
    }

    /// Table 7, event: received frame (decision 3). The core calls the APS
    /// indication handler once per frame, before its fan-out to our
    /// endpoints, with the frame's true destination: `indication_hook` sees
    /// it first, then `Application` gets one indication per endpoint the
    /// frame is for. False lets the core fan the frame out as usual.
    fn on_indication(indication: [*c]const c.ezb_apsde_data_ind_t) callconv(.c) bool {
        const self = active() orelse return false;
        const sink = self.sink orelse {
            if (self.options.indication_hook) |hook| return hook(indication);
            return false;
        };
        return map.indicate(self.receiver(), indication, self.options.indication_hook, sink);
    }

    /// The raw ZCL hook, once per endpoint of the core's fan-out (decision
    /// 3): it delivers nothing. True, so the core skips that endpoint, where
    /// `takes` holds; anything else goes to `raw_hook`, then the core.
    fn on_raw_frame(raw: [*c]const c.ezb_zcl_raw_frame_t) callconv(.c) bool {
        const self = active() orelse return false;
        if (raw != null) if (raw.*.header) |header| {
            if (map.filter(self.receiver(), header.*)) return true;
        };
        if (self.options.raw_hook) |hook| return hook(raw);
        return false;
    }

    /// Table 7, event: APS confirmation (T3). Not ours: a pending Default
    /// Response copy is released; anything else goes to `confirm_hook`.
    fn on_confirm(confirm: [*c]const c.ezb_apsde_data_confirm_t) callconv(.c) void {
        const self = active() orelse return;
        if (confirm == null) return;
        const asdu: []const u8 = if (confirm.*.asdu) |bytes| bytes[0..confirm.*.asdu_length] else &.{};
        if (self.sink) |sink| if (map.confirmed_match(asdu, confirm.*.cluster_id, confirm.*.src_endpoint)) |match| {
            if (map.offer_confirmation(sink, match, confirm.*.dst_address, confirm.*.dst_endpoint, lookup, map.aps_outcome(confirm.*.status))) return;
        };
        var forms: [3]app.Destination = undefined;
        const destinations = map.confirmed_destinations(confirm.*.dst_address, confirm.*.dst_endpoint, lookup, &forms);
        if (self.default_responses.release(confirm.*.src_endpoint, confirm.*.cluster_id, asdu, destinations)) return;
        if (self.options.confirm_hook) |hook| hook(confirm);
    }

    /// Table 7, event: the confirmation of a report, by its `SendId`.
    fn on_report_confirm(confirm: [*c]c.ezb_af_user_cnf_t, context: ?*anyopaque) callconv(.c) void {
        const self = active() orelse return;
        const sink = self.sink orelse return;
        if (confirm == null) return;
        const id = id_of(context) orelse return;
        _ = map.offer_confirmation(sink, .{ .send_id = id }, confirm.*.dst_addr, confirm.*.dst_ep, lookup, map.aps_outcome(confirm.*.status));
    }

    /// Our Mgmt_Leave_req's result: a failure is the application's
    /// `commissioning_failed` for `leave`, as no `left` follows.
    fn on_leave_result(result: [*c]const c.ezb_zdo_nwk_mgmt_leave_req_result_t, _: ?*anyopaque) callconv(.c) void {
        if (result == null) return;
        const status: ?u8 = if (result.*.rsp != null) result.*.rsp.*.status else null;
        const failure = map.leave_failure(result.*.@"error", status) orelse return;
        log.warn("leave request failed: code 0x{x}", .{failure.code});
        const self = active() orelse return;
        const sink = self.sink orelse return;
        sink.signal(.{ .leave_failed = failure });
    }
};

/// The caller returns the failure; the log carries the core's code.
fn check(result: c.ezb_err_t) error{Failure}!void {
    if (result != c.EZB_ERR_NONE) {
        log.warn("ESP Zigbee setup error {d}", .{result});
        return error.Failure;
    }
}

/// The binding-table entries for one source endpoint and cluster of ours, in
/// table order (T4).
const Bindings = struct {
    iterator: c.ezb_aps_bind_table_iterator_t = .{},
    /// The core initializes the iterator in place, at the first `next`, so
    /// it is never copied after initialization.
    started: bool = false,
    source_endpoint: u8,
    cluster: u16,
    own: u64,

    fn init(source_endpoint: u8, cluster: u16) Bindings {
        var own: c.ezb_extaddr_t = .{};
        c.ezb_get_extended_address(&own);
        return .{ .source_endpoint = source_endpoint, .cluster = cluster, .own = map.ieee_from_c(own) };
    }

    fn next(self: *Bindings) ?app.Destination {
        if (!self.started) {
            c.ezb_aps_bind_table_iterator_init(&self.iterator);
            self.started = true;
        }
        while (true) {
            var entry: c.ezb_aps_bind_info_t = .{};
            if (c.ezb_aps_get_next_binding(&self.iterator, &entry) != c.EZB_ERR_NONE) return null;
            if (entry.src_ep != self.source_endpoint or entry.cluster_id != self.cluster) continue;
            if (map.ieee_from_c(entry.src_addr) != self.own) continue;
            return map.binding_destination(entry) orelse continue;
        }
    }
};

/// The core's descriptor constructors for the clusters below 0x8000 it can
/// describe (`zcl/cluster/*_desc.h`). A cluster outside this table fails the build.
const cluster_factories = [_]struct { id: c_int, create: *const fn (?*const anyopaque, u8) callconv(.c) c.ezb_zcl_cluster_desc_t }{
    .{ .id = c.EZB_ZCL_CLUSTER_ID_BASIC, .create = c.ezb_zcl_basic_create_cluster_desc },
    .{ .id = c.EZB_ZCL_CLUSTER_ID_POWER_CONFIG, .create = c.ezb_zcl_power_config_create_cluster_desc },
    .{ .id = c.EZB_ZCL_CLUSTER_ID_IDENTIFY, .create = c.ezb_zcl_identify_create_cluster_desc },
    .{ .id = c.EZB_ZCL_CLUSTER_ID_GROUPS, .create = c.ezb_zcl_groups_create_cluster_desc },
    .{ .id = c.EZB_ZCL_CLUSTER_ID_SCENES, .create = c.ezb_zcl_scenes_create_cluster_desc },
    .{ .id = c.EZB_ZCL_CLUSTER_ID_ON_OFF, .create = c.ezb_zcl_on_off_create_cluster_desc },
    .{ .id = c.EZB_ZCL_CLUSTER_ID_LEVEL, .create = c.ezb_zcl_level_create_cluster_desc },
    .{ .id = c.EZB_ZCL_CLUSTER_ID_TIME, .create = c.ezb_zcl_time_create_cluster_desc },
    .{ .id = c.EZB_ZCL_CLUSTER_ID_COLOR_CONTROL, .create = c.ezb_zcl_color_control_create_cluster_desc },
    .{ .id = c.EZB_ZCL_CLUSTER_ID_ILLUMINANCE_MEASUREMENT, .create = c.ezb_zcl_illuminance_measurement_create_cluster_desc },
    .{ .id = c.EZB_ZCL_CLUSTER_ID_TEMPERATURE_MEASUREMENT, .create = c.ezb_zcl_temperature_measurement_create_cluster_desc },
    .{ .id = c.EZB_ZCL_CLUSTER_ID_PRESSURE_MEASUREMENT, .create = c.ezb_zcl_pressure_measurement_create_cluster_desc },
    .{ .id = c.EZB_ZCL_CLUSTER_ID_REL_HUMIDITY_MEASUREMENT, .create = c.ezb_zcl_rel_humidity_measurement_create_cluster_desc },
    .{ .id = c.EZB_ZCL_CLUSTER_ID_OCCUPANCY_SENSING, .create = c.ezb_zcl_occupancy_sensing_create_cluster_desc },
};

fn factory(comptime id: u16) *const fn (?*const anyopaque, u8) callconv(.c) c.ezb_zcl_cluster_desc_t {
    inline for (cluster_factories) |entry| {
        if (entry.id == id) return entry.create;
    }
    @compileError(std.fmt.comptimePrint("Zigbee ESP backend: the core has no descriptor for cluster 0x{x:0>4}", .{id}));
}

/// The descriptors, attribute storage and custom-cluster handlers for one
/// declared device (table 7, configure; decision 3).
fn DevicePlan(comptime device: dev.Device) type {
    if (comptime map.check_identity(device)) |message| @compileError("Zigbee ESP backend: " ++ message);
    if (comptime map.check_peer_writes(device)) |message| @compileError("Zigbee ESP backend: " ++ message);
    if (comptime map.check_custom_commands(device)) |message| @compileError("Zigbee ESP backend: " ++ message);
    const records = map.records(device);
    const keys = map.keys(device);

    return struct {
        const ops: Backend.Ops = .{ .role = device.role, .endpoints = map.endpoints(device), .takes = map.taker(device), .key_of = key_of, .read = read, .write = write };

        const register = descriptors.Registration(Calls, device).register;

        /// The core's descriptor calls, for `descriptors.Registration`.
        const Calls = struct {
            pub const create_device_desc = c.ezb_af_create_device_desc;
            pub const free_device_desc = c.ezb_af_free_device_desc;
            pub const device_add_endpoint_desc = c.ezb_af_device_add_endpoint_desc;
            pub const device_desc_register = c.ezb_af_device_desc_register;
            pub const create_endpoint_desc = microzig_zigbee_endpoint;
            pub const free_endpoint_desc = c.ezb_af_free_endpoint_desc;
            pub const endpoint_add_cluster_desc = c.ezb_af_endpoint_add_cluster_desc;
            pub const free_cluster_desc = c.ezb_zcl_free_cluster_desc;
            pub const cluster_get_attr_desc = c.ezb_zcl_cluster_get_attr_desc;
            pub const cluster_remove_attr_desc = c.ezb_zcl_cluster_remove_attr_desc;
            pub const create_attr_desc = c.ezb_zcl_create_attr_desc;
            pub const free_attr_desc = c.ezb_zcl_free_attr_desc;
            pub const cluster_add_attr_desc = c.ezb_zcl_cluster_add_attr_desc;
            pub const attr_desc_get_type = c.ezb_zcl_attr_desc_get_type;
            pub const attr_desc_get_access = c.ezb_zcl_attr_desc_get_access;
            pub const attr_desc_set_access = c.ezb_zcl_attr_desc_set_access;
            pub const attr_desc_set_value = c.ezb_zcl_attr_desc_set_value;
            pub const read_attr_value = c.ezb_zcl_read_attr_value;

            pub fn create_cluster_desc(comptime id: u16, comptime side: zcl.Side) c.ezb_zcl_cluster_desc_t {
                const role = comptime map.role_mask(side);
                if (comptime map.custom_cluster(id))
                    return c.ezb_zcl_custom_create_cluster_desc(&.{ .cluster_id = id, .init_func = Custom(id, side).init, .deinit_func = null }, role);
                return factory(id)(null, role);
            }

            /// `configure` returns the failure; the log carries the reason.
            pub fn log_failure(comptime format: []const u8, args: anytype) void {
                log.warn(format, args);
            }
        };

        /// The declared key for a change the core reports without a
        /// manufacturer code: the only one `check_identity` allows.
        fn key_of(endpoint: u8, cluster: u16, side: zcl.Side, attribute: u16) ?dev.AttributeKey {
            return map.callback_key(keys, endpoint, cluster, side, attribute);
        }

        /// Table 7, read_attribute: the core's value, converted to wire format.
        fn read(key: dev.AttributeKey, out: []u8) error{UnsupportedAttribute}!usize {
            inline for (records) |record| {
                if (record.key.eql(key)) {
                    const desc = c.ezb_zcl_get_attr_desc(key.endpoint, key.cluster, map.role_mask(key.side), key.attribute, key.manufacturer orelse c.EZB_ZCL_STD_MANUF_CODE) orelse
                        return error.UnsupportedAttribute;
                    if (c.ezb_zcl_attr_desc_get_value_size(desc) > record.len) return error.UnsupportedAttribute;
                    var value: [record.len]u8 align(8) = undefined;
                    if (c.ezb_zcl_attr_desc_get_value(desc, &value) != c.EZB_ERR_NONE) return error.UnsupportedAttribute;
                    var wire: [record.len]u8 = undefined;
                    if (!c.ezb_zcl_write_attr_value(&wire, &value, record.data_type)) return error.UnsupportedAttribute;
                    const len = codec.value_len(record.attribute.data_type, &wire) catch return error.UnsupportedAttribute;
                    if (len > out.len) return error.UnsupportedAttribute;
                    @memcpy(out[0..len], wire[0..len]);
                    return len;
                }
            }
            return error.UnsupportedAttribute;
        }

        /// Table 7, write_attribute: the wire value converted to the core's
        /// form and set without the access check (a local write).
        fn write(key: dev.AttributeKey, wire: []const u8) zcl.Status {
            inline for (records) |record| {
                if (record.key.eql(key)) {
                    if (wire.len > record.len) return .invalid_value;
                    var value: [record.len]u8 align(8) = undefined;
                    if (!c.ezb_zcl_read_attr_value(&value, wire.ptr, record.data_type)) return .invalid_value;
                    return @fromBackingInt(c.ezb_zcl_set_attr_value(key.endpoint, key.cluster, map.role_mask(key.side), key.attribute, key.manufacturer orelse c.EZB_ZCL_STD_MANUF_CODE, &value, false));
                }
            }
            return .unsupported_attribute;
        }

        /// Decision 3: the handlers of a cluster from 0x8000, registered for
        /// its role when the core initializes it on an endpoint. The core
        /// keeps the first template per id and role, so every endpoint shares
        /// these; the command lists come from the first declaration, which
        /// `map.check_custom_commands` makes the same on every endpoint.
        fn Custom(comptime cluster_id: u16, comptime side: zcl.Side) type {
            const cluster = comptime blk: {
                for (device.endpoints) |ep| for (dev.instances(ep)) |ci| {
                    if (ci.cluster.id == cluster_id and ci.side == side) break :blk ci.cluster;
                };
                unreachable;
            };
            return struct {
                const received = map.discovered_commands(cluster, side, true);
                const generated = map.discovered_commands(cluster, side, false);

                /// Runs inside `ezb_af_device_desc_register`, during
                /// `configure`, which fails when a registration did: the
                /// core's `zcl_ep_setup` ignores this function's outcome.
                fn init(_: u8) callconv(.c) void {
                    const result = c.ezb_zcl_custom_cluster_handlers_register(&.{
                        .cluster_id = cluster_id,
                        .cluster_role = map.role_mask(side),
                        .check_value_cb = check_value,
                        .write_attr_cb = written,
                        .cmd_disc_cb = discover,
                        .process_cmd_cb = process_command,
                    });
                    if (result == c.EZB_ERR_NONE) return;
                    log.warn("cluster 0x{x:0>4} handlers not registered: error {d}", .{ cluster_id, result });
                    if (Backend.active()) |self| self.custom_handlers_failed = true;
                }

                /// Checks a peer's write against the declared range, from the
                /// declaration alone. The core gives no manufacturer code
                /// here; `check_identity` leaves one attribute per id.
                fn check_value(attribute_id: u16, endpoint: u8, value: ?*anyopaque) callconv(.c) c.ezb_zcl_status_t {
                    const key = map.callback_key(keys, endpoint, cluster_id, side, attribute_id) orelse return success;
                    inline for (records) |record| {
                        if (record.key.eql(key)) {
                            const a = record.attribute;
                            // A peer's value: bound its size before converting
                            // it into this fixed buffer.
                            if (c.ezb_zcl_get_attr_value_size(record.data_type, value) > record.len) return invalid_value;
                            var wire: [record.len]u8 = undefined;
                            if (!c.ezb_zcl_write_attr_value(&wire, value, record.data_type)) return invalid_value;
                            return if (map.peer_value_valid(a, &wire)) success else invalid_value;
                        }
                    }
                    return success;
                }

                fn written(endpoint: u8, attribute_id: u16, _: ?*anyopaque, manufacturer: u16) callconv(.c) void {
                    const self = Backend.active() orelse return;
                    const sink = self.sink orelse return;
                    sink.attribute_changed(.{
                        .endpoint = endpoint,
                        .cluster = cluster_id,
                        .side = side,
                        .attribute = attribute_id,
                        .manufacturer = if (manufacturer == c.EZB_ZCL_STD_MANUF_CODE) null else manufacturer,
                    });
                }

                fn discover(is_received: bool, list: [*c][*c]u8) callconv(.c) u8 {
                    const ids = if (is_received) received else generated;
                    if (list != null) list.* = @constCast(ids.ptr);
                    return @intCast(ids.len);
                }

                /// Commands the raw hook did not take (the cluster is
                /// `.handled = .core`) have no handler in the core.
                fn process_command(_: [*c]const c.ezb_zcl_cmd_hdr_t, _: [*c]const u8, _: u16) callconv(.c) c.ezb_zcl_status_t {
                    return @intCast(c.EZB_ZCL_STATUS_UNSUP_CMD);
                }
            };
        }
    };
}

const success: c.ezb_zcl_status_t = @intCast(c.EZB_ZCL_STATUS_SUCCESS);
const invalid_value: c.ezb_zcl_status_t = @intCast(c.EZB_ZCL_STATUS_INVALID_VALUE);
