const std = @import("std");
const microzig = @import("microzig");
const zigbee = @import("zigbee");

const c = zigbee.c;
const hal = microzig.hal;
const portable = hal.radio.ieee802154_portable;
const ClockDevice = microzig.drivers.base.ClockDevice;
const is_h2 = hal.compatibility.chip == .esp32_h2;

var heap: microzig.Allocator = undefined;
var radio_device: portable.Radio = .{};

pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = hal.usb_serial_jtag.logger.log });
pub const panic = microzig.panic;

pub const esp_ieee802154_portable: hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
pub const microzig_options: microzig.Options = .{
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .interrupts = .{
        .interrupt29 = portable.interrupt_handler,
        .interrupt30 = if (is_h2) null else hal.radio.interrupt_handler,
        .interrupt31 = if (is_h2) null else hal.rtos.interrupt_handler,
    },
    .hal = .{
        .usb_serial_jtag_log_hold_size = 0,
        .rtos = .{ .enable = !is_h2 },
        .radio = .{ .radios = .{ .wifi = false, .ieee802154 = true } },
    },
};

fn dataset_sector_count(comptime sleepy: bool) u32 {
    return if (sleepy) 3 else 5;
}

fn node_type(comptime sleepy: bool) type {
    const limits = if (sleepy) zigbee.datasets.end_device_limits else zigbee.datasets.coordinator_limits;
    const Store = zigbee.datasets.Store(Flash, dataset_sector_count(sleepy), limits);
    return zigbee.Node(.{ .Datasets = Store });
}

pub fn run(comptime sleepy: bool) void {
    const Node = node_type(sleepy);
    comptime {
        if (@FieldType(Node.Options, "radio") != microzig.drivers.base.IEEE802154_Radio or
            @FieldType(Node.Options, "clock") != microzig.drivers.base.ClockDevice)
            @compileError("Zigbee and MicroZig must share the drivers module");
    }

    const options = zigbee_board_setup(sleepy) catch |err|
        std.debug.panic("Zigbee board setup: {s} {f}", .{ @errorName(err), zigbee.FaultKinds{} });
    var node: Node = undefined;
    node.init(options) catch |err| {
        // CoreInit has already drained the initialized adapter during cleanup.
        const faults: zigbee.FaultKinds = if (err == error.CoreInit) .{ .counts = node.radio_fault_counts() } else .{};
        std.debug.panic("Zigbee init: {s} {f}", .{ @errorName(err), faults });
    };
    // Static setup. The default buffer pool skips the SDK's fallible resize.
    check_setup(&node, c.ezb_config_memory(&.{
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
    check_setup(&node, c.ezb_nwk_set_device_type(if (sleepy) c.EZB_NWK_DEVICE_TYPE_END_DEVICE else c.EZB_NWK_DEVICE_TYPE_COORDINATOR));
    c.ezb_set_rx_on_when_idle(!sleepy);
    // The core's default minimum join quality accepts only parents heard at
    // -49 dBm or better; 20 accepts -67 dBm (docs/design/zigbee-esp.md).
    c.ezb_nwk_set_min_join_lqi(20);

    const device = c.ezb_af_create_device_desc() orelse node.panic("Zigbee device descriptor allocation failed", .{});
    check_setup(&node, c.ezb_af_device_desc_register(device));

    const Handler = struct {
        var commissioning: Commissioning = .{};

        fn retry(action: Action, status: c.ezb_bdb_comm_status_t) void {
            std.log.warn("Zigbee {s} failed with status {d}. Retrying in 1 s.", .{ @tagName(action), status });
            commissioning.schedule(action, c.ezb_plat_milli_alarm_get_now(), Commissioning.retry_ms);
        }

        fn start(action: Action) void {
            commissioning.schedule(action, c.ezb_plat_milli_alarm_get_now(), 0);
        }

        fn submit(action: Action) bool {
            const message: []const u8 = switch (action) {
                .initialize => "initializing",
                .form => "forming",
                .steer => if (sleepy) "joining" else "opening network (steering)",
                .permit_join => "opening network (permit join request)",
            };
            std.log.info("Zigbee {s}", .{message});
            const result = switch (action) {
                .initialize => c.ezb_bdb_start_top_level_commissioning(c.EZB_BDB_MODE_INITIALIZATION),
                .form => c.ezb_bdb_start_top_level_commissioning(c.EZB_BDB_MODE_NETWORK_FORMATION),
                .steer => c.ezb_bdb_start_top_level_commissioning(c.EZB_BDB_MODE_NETWORK_STEERING),
                .permit_join => c.ezb_bdb_open_network(180),
            };
            if (result == c.EZB_ERR_NONE) return true;
            std.log.warn("Zigbee {s} request refused with error {d}. Retrying in 1 s.", .{ @tagName(action), result });
            return false;
        }

        fn log_network(event: []const u8) void {
            std.log.info("Zigbee {s} channel={d} pan=0x{x:0>4} short=0x{x:0>4}", .{
                event, c.ezb_get_current_channel(), c.ezb_get_panid(), c.ezb_get_short_address(),
            });
        }

        fn call(signal: [*c]const c.ezb_app_signal_t) callconv(.c) bool {
            const signal_type = c.ezb_app_signal_get_type(signal);
            switch (signal_type) {
                c.EZB_ZDO_SIGNAL_SKIP_STARTUP => start(.initialize),
                c.EZB_BDB_SIGNAL_DEVICE_FIRST_START, c.EZB_BDB_SIGNAL_DEVICE_REBOOT => {
                    const status: *const c.ezb_bdb_comm_status_t = @ptrCast(@alignCast(c.ezb_app_signal_get_params(signal) orelse return false));
                    if (status.* != c.EZB_BDB_STATUS_SUCCESS) {
                        retry(.initialize, status.*);
                    } else if (c.ezb_bdb_is_factory_new()) {
                        if (sleepy)
                            start(.steer)
                        else
                            start(.form);
                    } else {
                        log_network("restored");
                        if (!sleepy) start(.permit_join);
                    }
                },
                c.EZB_BDB_SIGNAL_FORMATION => {
                    const status: *const c.ezb_bdb_comm_status_t = @ptrCast(@alignCast(c.ezb_app_signal_get_params(signal) orelse return false));
                    if (status.* == c.EZB_BDB_STATUS_SUCCESS) {
                        log_network("formed");
                        start(.steer);
                    } else {
                        retry(.form, status.*);
                    }
                },
                c.EZB_BDB_SIGNAL_STEERING => {
                    const status: *const c.ezb_bdb_comm_status_t = @ptrCast(@alignCast(c.ezb_app_signal_get_params(signal) orelse return false));
                    if (status.* != c.EZB_BDB_STATUS_SUCCESS) {
                        retry(.steer, status.*);
                    } else {
                        log_network(if (sleepy) "joined" else "steering complete");
                        if (!sleepy) commissioning.expect_permit_join(c.ezb_plat_milli_alarm_get_now());
                    }
                },
                c.EZB_ZDO_SIGNAL_DEVICE_ANNCE => {
                    if (sleepy) return false;
                    const peer: *const c.ezb_zdo_signal_device_annce_params_t = @ptrCast(@alignCast(c.ezb_app_signal_get_params(signal) orelse return false));
                    std.log.info("Zigbee peer announced short=0x{x:0>4} capability=0x{x:0>2}", .{ peer.short_addr, peer.capability });
                },
                c.EZB_NWK_SIGNAL_PERMIT_JOIN_STATUS => {
                    if (sleepy) return false;
                    const permit: *const c.ezb_nwk_signal_permit_join_status_params_t = @ptrCast(@alignCast(c.ezb_app_signal_get_params(signal) orelse return false));
                    commissioning.permit_join_status(permit.duration);
                    std.log.info("Zigbee permit join seconds={d}", .{permit.duration});
                },
                else => return false,
            }
            return true;
        }
    };
    check_setup(&node, c.ezb_app_signal_add_handler(Handler.call));
    // The pinned core starts only its built-in endpoints here.
    check_setup(&node, c.ezb_dev_start(false));
    var last_report = options.clock.get_time_since_boot().to_us();
    while (true) {
        node.process();
        Handler.commissioning.process(c.ezb_plat_milli_alarm_get_now(), Handler.submit);
        const now = options.clock.get_time_since_boot().to_us();
        if (now - last_report >= 10 * std.time.us_per_s) {
            last_report = now;
            std.log.info("{f}", .{node.status()});
        }
    }
}

fn check_setup(node: anytype, result: c.ezb_err_t) void {
    if (result != c.EZB_ERR_NONE) node.panic("ESP Zigbee error {d}", .{result});
}

const Action = enum { initialize, form, steer, permit_join };

const Commissioning = struct {
    const retry_ms = 1000;
    const permit_join_timeout_ms = 3000;

    pending: ?struct { action: Action, started_ms: u32, delay_ms: u32 } = null,
    permit_join_requested_ms: ?u32 = null,
    permit_join_open: bool = false,

    fn expect_permit_join(self: *Commissioning, now_ms: u32) void {
        if (!self.permit_join_open) self.permit_join_requested_ms = now_ms;
    }

    fn permit_join_status(self: *Commissioning, duration: u8) void {
        self.permit_join_open = duration != 0;
        if (!self.permit_join_open) return;
        self.permit_join_requested_ms = null;
        // A late confirmation also satisfies a request queued for retry.
        if (self.pending) |pending| {
            if (pending.action == .permit_join) self.pending = null;
        }
    }

    fn schedule(self: *Commissioning, action: Action, now_ms: u32, delay_ms: u32) void {
        self.pending = .{ .action = action, .started_ms = now_ms, .delay_ms = delay_ms };
    }

    fn process(self: *Commissioning, now_ms: u32, comptime submit: fn (Action) bool) void {
        if (self.permit_join_requested_ms) |requested_ms| {
            if (now_ms -% requested_ms >= permit_join_timeout_ms) {
                self.permit_join_requested_ms = null;
                std.log.warn("Zigbee permit join was not confirmed. Retrying in 1 s.", .{});
                self.schedule(.permit_join, now_ms, retry_ms);
            }
        }
        const pending = self.pending orelse return;
        if (now_ms -% pending.started_ms < pending.delay_ms) return;
        // A synchronous signal from the SDK can queue the next action.
        self.pending = null;
        if (submit(pending.action)) {
            if (pending.action == .permit_join) self.expect_permit_join(now_ms);
        } else if (self.pending == null and (pending.action != .permit_join or !self.permit_join_open)) {
            self.schedule(pending.action, now_ms, retry_ms);
        }
    }
};

test "a refused permit-join request leaves foreground free and retries across clock wrap" {
    const Fake = struct {
        var calls: usize = 0;

        fn submit(action: Action) bool {
            std.debug.assert(action == .permit_join);
            calls += 1;
            return calls == 3;
        }
    };
    var commissioning: Commissioning = .{};
    const now: u32 = std.math.maxInt(u32) - 500;
    commissioning.schedule(.permit_join, now, 0);
    try std.testing.expectEqual(@as(usize, 0), Fake.calls);
    commissioning.process(now, Fake.submit);
    commissioning.process(now +% 999, Fake.submit);
    try std.testing.expectEqual(@as(usize, 1), Fake.calls);
    commissioning.process(now +% 1000, Fake.submit);
    commissioning.process(now +% 1999, Fake.submit);
    try std.testing.expectEqual(@as(usize, 2), Fake.calls);
    commissioning.process(now +% 2000, Fake.submit);
    try std.testing.expect(!commissioning.permit_join_open);
    commissioning.permit_join_status(180);
    commissioning.process(now +% 6000, Fake.submit);
    try std.testing.expectEqual(@as(usize, 3), Fake.calls);
    try std.testing.expectEqual(null, commissioning.pending);
}

test "an accepted permit-join request retries when only a closed status arrives" {
    const Fake = struct {
        var calls: usize = 0;

        fn submit(action: Action) bool {
            std.debug.assert(action == .permit_join);
            calls += 1;
            return true;
        }
    };
    var commissioning: Commissioning = .{};
    const now: u32 = std.math.maxInt(u32) - 500;
    commissioning.schedule(.permit_join, now, 0);
    commissioning.process(now, Fake.submit);
    commissioning.permit_join_status(0);
    commissioning.process(now +% 2999, Fake.submit);
    commissioning.process(now +% 3000, Fake.submit);
    commissioning.process(now +% 3999, Fake.submit);
    try std.testing.expectEqual(@as(usize, 1), Fake.calls);
    commissioning.process(now +% 4000, Fake.submit);
    try std.testing.expectEqual(@as(usize, 2), Fake.calls);
    try std.testing.expect(!commissioning.permit_join_open);
    commissioning.permit_join_status(180);
    commissioning.process(now +% 8000, Fake.submit);
    try std.testing.expectEqual(@as(usize, 2), Fake.calls);
    try std.testing.expect(commissioning.permit_join_open);
}

test "a late permit-join signal cancels the retry after steering" {
    const Fake = struct {
        fn submit(_: Action) bool {
            @panic("a confirmed join window does not need a retry");
        }
    };
    var commissioning: Commissioning = .{};
    commissioning.expect_permit_join(0);
    commissioning.process(3000, Fake.submit);
    try std.testing.expect(commissioning.pending != null);
    commissioning.permit_join_status(180);
    commissioning.process(4000, Fake.submit);
    commissioning.permit_join_status(0);
    commissioning.process(5000, Fake.submit);
    try std.testing.expectEqual(null, commissioning.pending);
}

const dataset_partition_subtype: hal.partition_table.DataSubtype = @fromBackingInt(0x40);

fn zigbee_board_setup(comptime sleepy: bool) !node_type(sleepy).Options {
    const flash = try hal.flash.Flash.init(.{});
    const partition = try hal.partition_table.find_data(flash, dataset_partition_subtype, "zigbee") orelse
        return error.MissingDatasetPartition;
    const size = dataset_sector_count(sleepy) * Flash.erase_size;
    if (partition.flags != 0 or partition.size < size) return error.InvalidDatasetPartition;
    const region = try flash.data_region(partition.offset, size);

    heap = try microzig.Allocator.init_with_heap(16_384);
    const allocator = heap.allocator();
    try radio_device.init(allocator);
    var eui64 = hal.efuse.read_eui64();
    std.mem.reverse(u8, &eui64);
    return .{
        .allocator = allocator,
        .radio = radio_device.ieee802154_radio(),
        .clock = .{ .ptr = undefined, .vtable = &clock_vtable },
        .flash = .{ .region = region },
        .entropy = entropy_fill,
        .eui64 = eui64,
        .aes = aes_encrypt,
        .fatal = fatal,
    };
}

fn entropy_fill(output: []u8) error{EntropyUnavailable}!void {
    try radio_device.entropy_fill(output);
}

fn aes_encrypt(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) error{HardwareFailure}!void {
    var iv: [16]u8 = @splat(0);
    hal.aes.crypt(key, .ecb, .encrypt, &iv, input, output) catch return error.HardwareFailure;
}

fn fatal(reason: zigbee.FatalReason, faults: zigbee.FaultKinds) noreturn {
    std.debug.panic("Zigbee fatal: {s} {f}", .{ @tagName(reason), faults });
}

// The H2 has the SYSTIMER and flash HALs without the hal.drivers facade.
const clock_vtable: ClockDevice.VTable = .{ .get_time_since_boot = clock_now };

fn clock_now(_: *anyopaque) microzig.drivers.time.Absolute {
    return hal.time.get_time_since_boot();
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
