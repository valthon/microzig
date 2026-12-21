//! The ESP backend's lifecycle over a fake core (docs/design/zigbee-api.md,
//! "Settled by the ESP backend"): a failed `configure` or `start` ends the
//! core session, as `deinit` does, so the core keeps nothing the backend no
//! longer tracks, and the backend refuses a second `configure` until `Node`
//! starts a new session. The core cannot unregister a device (`af.h`): only
//! `ezb_core_deinit` releases it.
const std = @import("std");
const testing = std.testing;
const zigbee = @import("root.zig");
const c = zigbee.c;
const node_test = @import("node_test.zig");
const clusters = zigbee.zcl.clusters;
const zcl = zigbee.zcl;
const dev = @import("device.zig");

const custom_id: u16 = 0xfc00;
const level = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0000, .name = "level", .data_type = .uint8 });
const custom: zcl.Cluster = .{ .id = custom_id, .revision = 1, .name = "custom", .attributes = &.{level} };

const device: zigbee.Device = .{ .role = .router, .endpoints = &.{.{
    .id = 1,
    .device_id = 0x0100,
    .servers = &.{ clusters.on_off.instance(.{}), dev.instance(custom, .server, .{}) },
}} };

const Handler = struct {};
const App = zigbee.Application(zigbee.esp.Backend, Handler, device);

const options: zigbee.ApplicationOptions(zigbee.esp.Backend) = .{
    .stack = .{ .binding_table_size = 8, .primary_channel_mask = 1 << 11, .secondary_channel_mask = 1 << 15 },
};

/// Every fallible core call of `configure` and `start`, in their order. The
/// core registers a custom cluster's handlers inside the device's
/// registration, from the cluster's `init_func` (`zcl_ep_setup`), which
/// returns nothing to the core.
const Step = enum { config_memory, device_type, primary_channels, secondary_channels, register, custom_handlers, signal_handler, start };

/// The fake core's record. `fail` makes that step return an error.
const Core = struct {
    var fail: ?Step = null;
    /// Devices registered in the open core session.
    var registered: usize = 0;
    var signal_handlers: usize = 0;
    var started = false;
    var descriptor: u8 = 0;
    /// The custom cluster's `init_func`, which registration calls.
    var custom_init: c.ezb_zcl_custom_cluster_init_t = null;
    var signal_handler: c.ezb_app_signal_handler_t = null;
    /// The signal `signal_handler` is raised with: its type and status.
    var signal_kind: c.ezb_app_signal_type_t = 0;
    var signal_params: c.ezb_bdb_signal_simple_params_t = .{};
    /// The signal's handle, which only the fake reads.
    var signal: usize = 0;
    /// The result the core hands our Mgmt_Leave_req's callback.
    var leave_error: c.ezb_err_t = c.EZB_ERR_NONE;
    var leave_status: ?u8 = 0;

    fn reset(step: ?Step) void {
        fail = step;
        registered = 0;
        signal_handlers = 0;
        started = false;
        signal_handler = null;
        leave_error = c.EZB_ERR_NONE;
        leave_status = 0;
    }

    fn result(step: Step) c.ezb_err_t {
        return if (fail == step) c.EZB_ERR_INV_STATE else c.EZB_ERR_NONE;
    }

    fn handle() ?*anyopaque {
        return &descriptor;
    }
};

export fn ezb_config_memory(_: ?*const c.ezb_mem_config_t) c.ezb_err_t {
    return Core.result(.config_memory);
}
export fn ezb_nwk_set_device_type(_: c.ezb_nwk_device_type_t) c.ezb_err_t {
    return Core.result(.device_type);
}
export fn ezb_set_rx_on_when_idle(_: bool) void {}
export fn ezb_nwk_set_ed_timeout(_: c.ezb_nwk_ed_timeout_t) void {}
export fn ezb_nwk_set_keepalive_interval(_: u32) void {}
export fn ezb_bdb_set_primary_channel_set(_: u32) c.ezb_err_t {
    return Core.result(.primary_channels);
}
export fn ezb_bdb_set_secondary_channel_set(_: u32) c.ezb_err_t {
    return Core.result(.secondary_channels);
}
export fn ezb_aps_secur_enable_distributed_security(_: bool) void {}

export fn ezb_af_create_device_desc() ?*anyopaque {
    return Core.handle();
}
export fn ezb_af_free_device_desc(_: ?*anyopaque) void {}
export fn ezb_af_device_add_endpoint_desc(_: ?*anyopaque, _: ?*anyopaque) c.ezb_err_t {
    return c.EZB_ERR_NONE;
}
export fn ezb_af_device_desc_register(_: ?*anyopaque) c.ezb_err_t {
    if (!node_test.core_open) @panic("device registered without a core session");
    if (Core.fail == .register) return c.EZB_ERR_INV_STATE;
    Core.registered += 1;
    // `zcl_ep_setup`: each cluster's `init_func`, with the endpoint.
    if (Core.custom_init) |init| init(1);
    return c.EZB_ERR_NONE;
}
export fn microzig_zigbee_endpoint(_: u8, _: u16, _: u16, _: u8) ?*anyopaque {
    return Core.handle();
}
export fn ezb_af_free_endpoint_desc(_: ?*anyopaque) void {}
export fn ezb_af_endpoint_add_cluster_desc(_: ?*anyopaque, _: ?*anyopaque) c.ezb_err_t {
    return c.EZB_ERR_NONE;
}
/// The backend's table of the core's cluster descriptor constructors links
/// every one of them.
fn create_cluster_desc(_: ?*const anyopaque, _: u8) callconv(.c) ?*anyopaque {
    return Core.handle();
}
comptime {
    for ([_][]const u8{
        "basic",                   "power_config",         "identify",                 "groups",            "scenes",
        "on_off",                  "level",                "time",                     "color_control",     "illuminance_measurement",
        "temperature_measurement", "pressure_measurement", "rel_humidity_measurement", "occupancy_sensing",
    }) |name| @export(&create_cluster_desc, .{ .name = "ezb_zcl_" ++ name ++ "_create_cluster_desc" });
}
export fn ezb_zcl_custom_create_cluster_desc(config: ?*const c.ezb_zcl_custom_cluster_config_t, _: u8) ?*anyopaque {
    Core.custom_init = config.?.init_func;
    return Core.handle();
}
/// The pinned core returns 0x89 when it cannot allocate the handlers' template.
export fn ezb_zcl_custom_cluster_handlers_register(_: ?*const c.ezb_zcl_custom_cluster_handlers_t) c.ezb_err_t {
    return if (Core.fail == .custom_handlers) 0x89 else c.EZB_ERR_NONE;
}
export fn ezb_zcl_free_cluster_desc(_: ?*anyopaque) void {}
export fn ezb_zcl_cluster_get_attr_desc(_: ?*anyopaque, _: u16, _: u16) ?*anyopaque {
    return null;
}
export fn ezb_zcl_cluster_remove_attr_desc(_: ?*anyopaque, _: u16, _: u16) ?*anyopaque {
    return null;
}
export fn ezb_zcl_create_attr_desc(_: u16, _: u8, _: u8, _: u16, _: ?*const anyopaque) ?*anyopaque {
    return Core.handle();
}
export fn ezb_zcl_free_attr_desc(_: ?*anyopaque) void {}
export fn ezb_zcl_cluster_add_attr_desc(_: ?*anyopaque, _: ?*anyopaque) c.ezb_err_t {
    return c.EZB_ERR_NONE;
}
export fn ezb_zcl_attr_desc_get_type(_: ?*anyopaque) u8 {
    return 0;
}
export fn ezb_zcl_attr_desc_get_access(_: ?*anyopaque) u8 {
    return 0;
}
export fn ezb_zcl_attr_desc_set_access(_: ?*anyopaque, _: u8) c.ezb_err_t {
    return c.EZB_ERR_NONE;
}
export fn ezb_zcl_attr_desc_set_value(_: ?*anyopaque, _: ?*const anyopaque) c.ezb_err_t {
    return c.EZB_ERR_NONE;
}
export fn ezb_zcl_read_attr_value(_: ?*anyopaque, _: ?*const u8, _: u8) bool {
    return true;
}

export fn ezb_app_signal_add_handler(handler: c.ezb_app_signal_handler_t) c.ezb_err_t {
    if (Core.fail == .signal_handler) return c.EZB_ERR_INV_STATE;
    Core.signal_handlers += 1;
    Core.signal_handler = handler;
    return c.EZB_ERR_NONE;
}
export fn ezb_app_signal_remove_handler(_: c.ezb_app_signal_handler_t) void {
    Core.signal_handlers -|= 1;
}
export fn ezb_zcl_core_action_handler_register(_: c.ezb_zcl_core_action_callback_t) void {}
export fn ezb_zcl_raw_command_handler_register(_: c.ezb_zcl_raw_frame_callback_t) void {}
export fn ezb_apsde_data_confirm_handler_register(_: c.ezb_apsde_data_confirm_callback_t) void {}
export fn ezb_apsde_data_indication_handler_register(_: c.ezb_apsde_data_indication_callback_t) void {}
export fn ezb_dev_start(_: bool) c.ezb_err_t {
    if (Core.fail == .start) return c.EZB_ERR_INV_STATE;
    Core.started = true;
    return c.EZB_ERR_NONE;
}

export fn ezb_app_signal_get_type(_: ?*const c.ezb_app_signal_t) c.ezb_app_signal_type_t {
    return Core.signal_kind;
}
export fn ezb_app_signal_get_params(_: ?*const c.ezb_app_signal_t) ?*const anyopaque {
    return &Core.signal_params;
}
export fn ezb_bdb_is_factory_new() bool {
    return false;
}
export fn ezb_bdb_dev_joined() bool {
    return true;
}
export fn ezb_get_short_address() c.ezb_shortaddr_t {
    return 0x1234;
}
export fn ezb_get_extended_address(address: ?*c.ezb_extaddr_t) void {
    address.?.* = .{};
}
/// The core runs our own Mgmt_Leave_req and calls back with its result.
export fn ezb_zdo_nwk_mgmt_leave_req(request: ?*const c.ezb_zdo_nwk_mgmt_leave_req_t) c.ezb_err_t {
    var response: c.ezb_zdp_nwk_mgmt_leave_rsp_field_t = .{ .status = Core.leave_status orelse 0 };
    const result: c.ezb_zdo_nwk_mgmt_leave_req_result_t = .{
        .@"error" = Core.leave_error,
        .rsp = if (Core.leave_status != null) &response else null,
    };
    request.?.cb.?(&result, request.?.user_ctx);
    return c.EZB_ERR_NONE;
}

// Linked by the backend's callbacks and attribute access, which these tests
// do not reach.
export fn ezb_bdb_start_top_level_commissioning(_: c.ezb_bdb_comm_mode_mask_t) c.ezb_err_t {
    @panic("not reached");
}
export fn ezb_bdb_open_network(_: u8) c.ezb_err_t {
    @panic("not reached");
}
export fn ezb_bdb_close_network() c.ezb_err_t {
    @panic("not reached");
}
export fn ezb_bdb_reset_via_local_action() void {
    @panic("not reached");
}
export fn ezb_aps_bind_table_iterator_init(_: ?*c.ezb_aps_bind_table_iterator_t) void {
    @panic("not reached");
}
export fn ezb_aps_get_next_binding(_: ?*c.ezb_aps_bind_table_iterator_t, _: ?*c.ezb_aps_bind_info_t) c.ezb_err_t {
    @panic("not reached");
}
export fn ezb_apsde_data_request(_: ?*const c.ezb_apsde_data_req_t) c.ezb_err_t {
    @panic("not reached");
}
export fn ezb_address_extended_by_short(_: c.ezb_shortaddr_t, _: ?*c.ezb_extaddr_t) c.ezb_err_t {
    @panic("not reached");
}
export fn ezb_address_short_by_extended(_: ?*const c.ezb_extaddr_t, _: ?*c.ezb_shortaddr_t) c.ezb_err_t {
    @panic("not reached");
}
export fn ezb_aps_group_table_is_endpoint_in_group(_: u8, _: c.ezb_shortaddr_t) bool {
    @panic("not reached");
}
export fn ezb_zcl_get_attr_desc(_: u8, _: u16, _: u8, _: u16, _: u16) ?*anyopaque {
    @panic("not reached");
}
export fn ezb_zcl_attr_desc_get_value_size(_: ?*anyopaque) u16 {
    @panic("not reached");
}
export fn ezb_zcl_attr_desc_get_value(_: ?*anyopaque, _: ?*anyopaque) c.ezb_err_t {
    @panic("not reached");
}
export fn ezb_zcl_write_attr_value(_: ?*u8, _: ?*const anyopaque, _: u8) bool {
    @panic("not reached");
}
export fn ezb_zcl_get_attr_value_size(_: u8, _: ?*const anyopaque) u16 {
    @panic("not reached");
}
export fn ezb_zcl_set_attr_value(_: u8, _: u16, _: u8, _: u16, _: u16, _: ?*anyopaque, _: bool) c.ezb_zcl_status_t {
    @panic("not reached");
}

/// A `Node` with the session the fake core counts: `ezb_core_init` and
/// `ezb_core_deinit` are `node_test.zig`'s.
const Fixture = struct {
    inner: node_test.FaultFixture = .{},
    app: App = .{},
    handler: Handler = .{},

    fn backend(self: *Fixture) *zigbee.esp.Backend {
        return &self.inner.node.backend;
    }

    fn init_app(self: *Fixture) error{ Busy, Failure }!void {
        return self.app.init(self.backend(), &self.handler, options);
    }

    /// Ends the node; the core session must be over already.
    fn end(self: *Fixture) !void {
        try testing.expect(!node_test.core_open);
        try self.inner.node.deinit();
    }

    /// After a failed check: leaves no node active for the next test.
    fn abandon(self: *Fixture) void {
        c.ezb_core_deinit();
        self.inner.node.deinit() catch {};
    }

    /// A new core session, as the backend's refusal asks for.
    fn restart(self: *Fixture) !void {
        try self.end();
        Core.reset(null);
        try self.inner.init();
    }
};

test "a failed configure or start ends the core session and refuses a retry until the node restarts" {
    for (std.enums.values(Step)) |step| {
        errdefer std.debug.print("failed at step {t}\n", .{step});
        var f: Fixture = .{};
        Core.reset(step);
        try f.inner.init();
        errdefer f.abandon();

        try testing.expectError(error.Failure, f.init_app());
        try testing.expectEqual(zigbee.Phase.uninitialized, f.app.phase_now());
        // The core keeps nothing: its session is over, and the callbacks
        // route nowhere.
        try testing.expect(!node_test.core_open);
        try testing.expectEqual(@as(?*anyopaque, null), f.inner.node.owner_state.backend);
        try testing.expectEqual(@as(usize, 0), Core.signal_handlers);
        // A retry on this session registers nothing more.
        const registered = Core.registered;
        Core.fail = null;
        try testing.expectError(error.Busy, f.init_app());
        try testing.expectEqual(registered, Core.registered);
        try testing.expect(!Core.started);

        // A new node session starts the application.
        try f.restart();
        try f.init_app();
        try testing.expectEqual(@as(usize, 1), Core.registered);
        try testing.expectEqual(@as(usize, 1), Core.signal_handlers);
        try testing.expect(Core.started);
        try f.app.deinit();
        try testing.expectEqual(@as(usize, 0), Core.signal_handlers);
        try f.end();
    }
}

test "configure refused for a busy backend leaves the core session to its owner" {
    var f: Fixture = .{};
    Core.reset(null);
    try f.inner.init();
    errdefer f.abandon();
    try f.init_app();
    // A second application over the same backend is refused without
    // touching the core.
    var other: App = .{};
    try testing.expectError(error.Busy, other.init(f.backend(), &f.handler, options));
    try testing.expect(node_test.core_open);
    try testing.expectEqual(@as(usize, 1), Core.registered);
    try testing.expectEqual(@as(usize, 1), Core.signal_handlers);
    try f.app.deinit();
    try f.end();
}

/// Records the application's network events.
const Recorder = struct {
    events: [8]zigbee.NetworkEvent = undefined,
    count: usize = 0,

    pub fn network(self: *Recorder, _: anytype, event: zigbee.NetworkEvent) void {
        self.events[self.count] = event;
        self.count += 1;
    }
};

test "our leave that the core accepts and then fails is commissioning_failed for leave" {
    const Leaving = zigbee.Application(zigbee.esp.Backend, Recorder, device);
    const Case = struct { @"error": c.ezb_err_t, status: ?u8, code: ?u32 };
    for ([_]Case{
        // The request failed in the core (here a MAC no-ack): its own code.
        .{ .@"error" = 0x01e9, .status = null, .code = 0x01e9 },
        // The response refused the leave: its ZDP status, in the core's ZDP
        // category (`error.h`).
        .{ .@"error" = c.EZB_ERR_NONE, .status = c.EZB_ZDP_STATUS_NOT_PERMITTED, .code = (c.EZB_ERR_CATEGORY_ZDP << 8) | c.EZB_ZDP_STATUS_NOT_PERMITTED },
        // Accepted: `left` comes from the core's leave signal.
        .{ .@"error" = c.EZB_ERR_NONE, .status = c.EZB_ZDP_STATUS_SUCCESS, .code = null },
    }) |case| {
        var inner: node_test.FaultFixture = .{};
        var application: Leaving = .{};
        var recorder: Recorder = .{};
        Core.reset(null);
        try inner.init();
        errdefer {
            c.ezb_core_deinit();
            inner.node.deinit() catch {};
        }
        try application.init(&inner.node.backend, &recorder, .{ .stack = options.stack, .commissioning = .manual });
        // The core's first start: the application runs.
        Core.signal_kind = c.EZB_BDB_SIGNAL_DEVICE_FIRST_START;
        Core.signal_params = .{ .status = 0 };
        _ = Core.signal_handler.?(@ptrCast(@alignCast(&Core.signal)));
        try application.process();
        try testing.expectEqual(zigbee.Phase.running, application.phase_now());

        Core.leave_error = case.@"error";
        Core.leave_status = case.status;
        recorder.count = 0;
        try application.commission(.{ .leave = .{} });
        try application.process();
        try application.process();
        if (case.code) |code| {
            try testing.expectEqual(@as(usize, 1), recorder.count);
            try testing.expectEqual(zigbee.NetworkEvent{ .commissioning_failed = .{ .step = .leave, .reason = .{ .status = .{ .status = .failure, .code = code } } } }, recorder.events[0]);
        } else {
            try testing.expectEqual(@as(usize, 0), recorder.count);
        }
        try application.deinit();
        try inner.node.deinit();
    }
}
