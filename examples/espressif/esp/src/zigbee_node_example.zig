const std = @import("std");
const microzig = @import("microzig");
const zigbee = @import("zigbee");

const c = zigbee.c;
const hal = microzig.hal;
extern fn zigbee_board_setup(options: *anyopaque) bool;

pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = hal.usb_serial_jtag.logger.log });
pub const panic = microzig.panic;

pub fn node_type(comptime sleepy: bool) type {
    const limits = if (sleepy) zigbee.datasets.end_device_limits else zigbee.datasets.coordinator_limits;
    const sector_count = if (sleepy) 3 else 5;
    const Store = zigbee.datasets.Store(Flash, sector_count, limits);
    return zigbee.Node(.{ .Datasets = Store });
}

pub fn run(comptime sleepy: bool) void {
    const Node = node_type(sleepy);
    comptime {
        if (@FieldType(Node.Options, "radio") != microzig.drivers.base.IEEE802154_Radio or
            @FieldType(Node.Options, "clock") != microzig.drivers.base.ClockDevice)
            @compileError("Zigbee and MicroZig must share the drivers module");
    }

    // Step 2 supplies this hook with the radio, its shared allocator, the
    // board's entropy source and a dedicated flash data region.
    var options: Node.Options = undefined;
    if (!zigbee_board_setup(&options)) {
        std.log.info("Zigbee board setup is required to start commissioning", .{});
        return;
    }

    var node: Node = undefined;
    node.init(options) catch |err| std.debug.panic("Zigbee init: {s}", .{@errorName(err)});
    check(c.ezb_config_memory(&.{
        .buffer_pool_size = 0,
        .address_table_size = 0,
        .neighbor_table_size = if (sleepy) 1 else 64,
        .route_table_size = 0,
        .route_discovery_table_size = 0,
        .route_record_table_size = 0,
        .aps_key_pair_set_size = if (sleepy) 4 else 64,
        .aps_bind_table_src_size = 16,
        .aps_bind_table_dst_size = 16,
        .aps_group_table_size = 16,
    }));
    check(c.ezb_nwk_set_device_type(if (sleepy) c.EZB_NWK_DEVICE_TYPE_END_DEVICE else c.EZB_NWK_DEVICE_TYPE_COORDINATOR));
    c.ezb_set_rx_on_when_idle(!sleepy);

    const device = c.ezb_af_create_device_desc() orelse @panic("Zigbee device descriptor allocation failed");
    check(c.ezb_af_device_desc_register(device));

    const Handler = struct {
        const Retry = struct {
            mode: c.ezb_bdb_comm_mode_mask_t,
            started_ms: u32,
        };
        var pending_retry: ?Retry = null;

        fn schedule_retry(mode: c.ezb_bdb_comm_mode_mask_t, status: c.ezb_bdb_comm_status_t) void {
            std.log.warn("Zigbee commissioning mode {d} failed with status {d}. Retrying in 1 s.", .{ mode, status });
            // Bare-metal equivalent of the SDK example's one-shot alarm_timer_schedule.
            pending_retry = .{ .mode = mode, .started_ms = c.ezb_plat_milli_alarm_get_now() };
        }

        fn process_retry() void {
            const retry = pending_retry orelse return;
            if (c.ezb_plat_milli_alarm_get_now() -% retry.started_ms < 1000) return;
            pending_retry = null;
            check(c.ezb_bdb_start_top_level_commissioning(retry.mode));
        }

        fn call(signal: [*c]const c.ezb_app_signal_t) callconv(.c) bool {
            const signal_type = c.ezb_app_signal_get_type(signal);
            switch (signal_type) {
                c.EZB_ZDO_SIGNAL_SKIP_STARTUP => check(c.ezb_bdb_start_top_level_commissioning(c.EZB_BDB_MODE_INITIALIZATION)),
                c.EZB_BDB_SIGNAL_DEVICE_FIRST_START, c.EZB_BDB_SIGNAL_DEVICE_REBOOT => {
                    const status: *const c.ezb_bdb_comm_status_t = @ptrCast(@alignCast(c.ezb_app_signal_get_params(signal) orelse return false));
                    if (status.* != c.EZB_BDB_STATUS_SUCCESS) {
                        schedule_retry(c.EZB_BDB_MODE_INITIALIZATION, status.*);
                    } else if (c.ezb_bdb_is_factory_new()) {
                        check(c.ezb_bdb_start_top_level_commissioning(if (sleepy) c.EZB_BDB_MODE_NETWORK_STEERING else c.EZB_BDB_MODE_NETWORK_FORMATION));
                    }
                },
                c.EZB_BDB_SIGNAL_FORMATION => {
                    const status: *const c.ezb_bdb_comm_status_t = @ptrCast(@alignCast(c.ezb_app_signal_get_params(signal) orelse return false));
                    if (status.* == c.EZB_BDB_STATUS_SUCCESS) {
                        check(c.ezb_bdb_start_top_level_commissioning(c.EZB_BDB_MODE_NETWORK_STEERING));
                    } else {
                        schedule_retry(c.EZB_BDB_MODE_NETWORK_FORMATION, status.*);
                    }
                },
                c.EZB_BDB_SIGNAL_STEERING => {
                    const status: *const c.ezb_bdb_comm_status_t = @ptrCast(@alignCast(c.ezb_app_signal_get_params(signal) orelse return false));
                    if (status.* != c.EZB_BDB_STATUS_SUCCESS) schedule_retry(c.EZB_BDB_MODE_NETWORK_STEERING, status.*);
                },
                else => return false,
            }
            return true;
        }
    };
    check(c.ezb_app_signal_add_handler(Handler.call));
    check(c.ezb_dev_start(false));
    while (true) {
        node.process();
        Handler.process_retry();
    }
}

fn check(result: c.ezb_err_t) void {
    if (result != c.EZB_ERR_NONE) std.debug.panic("ESP Zigbee error {d}", .{result});
}

const Flash = struct {
    region: hal.flash.DataRegion,

    pub const read_size = 4;
    pub const write_size = 4;
    pub const erase_size = hal.flash.sector_size;
    pub const Error = hal.flash.IO_Error;

    pub fn read(self: Flash, offset: u32, bytes: []u8) Error!void {
        try self.region.read(offset, bytes);
    }

    pub fn write(self: Flash, offset: u32, bytes: []const u8) Error!void {
        try self.region.write(offset, bytes);
    }

    pub fn erase(self: Flash, offset: u32) Error!void {
        try self.region.erase_sector(offset);
    }
};
