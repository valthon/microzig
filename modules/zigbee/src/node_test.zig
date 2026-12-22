const std = @import("std");
const builtin = @import("builtin");
const zigbee = @import("root.zig");
const c = zigbee.c;
const drivers = @import("drivers");
const radio_test = @import("radio_test.zig");
const Frame = @import("abi.zig").Frame;

const Flash = drivers.kv_store.TestFlash(4, 4, 512);
const Store = zigbee.datasets.Store(*Flash, 3, limits: {
    var limits: zigbee.datasets.Limits = @splat(.{ .count = 0, .bytes = 0 });
    limits[1] = .{ .count = 1, .bytes = 68 };
    break :limits limits;
});
const Node = zigbee.Node(.{ .Datasets = Store });

/// Whether the fake core session is open: between `ezb_core_init` and `ezb_core_deinit`.
pub var core_open = false;
var reject_core_init = false;
var frame: ?*c.ezb_radio_frame_t = null;

export fn ezb_core_init() c.ezb_err_t {
    if (core_open or reject_core_init) return c.EZB_ERR_INV_STATE;
    core_open = true;
    frame = c.ezb_plat_radio_get_transmit_buffer();
    return c.EZB_ERR_NONE;
}

export fn ezb_core_deinit() void {
    if (!core_open) return;
    if (c.ezb_plat_radio_sleep() != c.EZB_ERR_NONE or c.ezb_plat_radio_disable() != c.EZB_ERR_NONE)
        @panic("SDK radio teardown did not return success");
    core_open = false;
    frame = null;
}

export fn ezb_tasklet_process() void {}
export fn ezb_plat_signal_milli_alarm_fired() void {}
export fn ezb_plat_signal_micro_alarm_fired() void {}

fn entropy(bytes: []u8) error{EntropyUnavailable}!void {
    @memset(bytes, 1);
}

pub const FaultFixture = struct {
    memory: [1536]u8 = @splat(0xff),
    flash: Flash = undefined,
    clock: drivers.base.ClockDevice.TestDevice = .init(),
    fake: radio_test.Fake = .{},
    node: Node = undefined,

    pub fn init(self: *FaultFixture) !void {
        self.flash = .{ .mem = &self.memory };
        try self.node.init(.{
            .allocator = std.testing.allocator,
            .radio = self.fake.radio(),
            .clock = self.clock.clock_device(),
            .flash = &self.flash,
            .entropy = entropy,
            .eui64 = @splat(0),
            .fatal = radio_test.fatal,
        });
    }
};

extern fn microzig_zigbee_fatal(bool, ?[*:0]const u8, c_int) noreturn;

fn sdk_assertion(_: *anyopaque) callconv(.c) void {
    microzig_zigbee_fatal(true, "sdk.c", 7);
}

fn sdk_abort(_: *anyopaque) callconv(.c) void {
    microzig_zigbee_fatal(false, null, 0);
}

test "SDK assertion drains faults before printing its source location" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: FaultFixture = .{};
    try fixture.init();
    defer {
        c.ezb_core_deinit();
        fixture.node.deinit() catch unreachable;
    }
    fixture.fake.queue(.{ .fault = .{ .reason = .clock_stalled } });
    try std.testing.expectEqual(@as(c_int, 1), radio_test.microzig_zigbee_test_expect_abort(
        sdk_assertion,
        &fixture,
        "assertion at sdk.c:7",
        "Zigbee radio fault kind=clock_stalled count=1",
    ));
    try std.testing.expectEqual(@as(c_int, 1), radio_test.microzig_zigbee_test_expect_abort(
        sdk_assertion,
        &fixture,
        "panic: unexpected Zigbee fatal: assertion fault_kinds=clock_stalled:1",
        "assertion at sdk.c:7",
    ));
}

test "SDK abort drains faults before reporting the failure" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: FaultFixture = .{};
    try fixture.init();
    defer {
        c.ezb_core_deinit();
        fixture.node.deinit() catch unreachable;
    }
    fixture.fake.queue(.{ .fault = .{ .reason = .clock_stalled } });
    try std.testing.expectEqual(@as(c_int, 1), radio_test.microzig_zigbee_test_expect_abort(
        sdk_abort,
        &fixture,
        "panic: unexpected Zigbee fatal: abort fault_kinds=clock_stalled:1",
        "Zigbee radio fault kind=clock_stalled count=1",
    ));
}

fn setup_panic(context: *anyopaque) callconv(.c) void {
    const node: *Node = @ptrCast(@alignCast(context));
    node.panic("ESP Zigbee error {d}", .{7});
}

test "example setup panic reports a pending driver fault before the error" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: FaultFixture = .{};
    try fixture.init();
    defer {
        c.ezb_core_deinit();
        fixture.node.deinit() catch unreachable;
    }
    fixture.fake.queue(.{ .fault = .{ .reason = .clock_stalled } });
    try std.testing.expectEqual(@as(c_int, 1), radio_test.microzig_zigbee_test_expect_abort(
        setup_panic,
        &fixture.node,
        "panic: ESP Zigbee error 7 fault_kinds=clock_stalled:1",
        "Zigbee radio fault kind=clock_stalled count=1",
    ));
}

test "failed core initialization drains a fault when the adapter is disabled" {
    var fixture: FaultFixture = .{};
    fixture.fake.queue(.{ .fault = .{ .reason = .interrupt_isolation } });
    reject_core_init = true;
    defer reject_core_init = false;
    try std.testing.expectError(error.CoreInit, fixture.init());
    try std.testing.expectEqual(@as(u32, 1), fixture.node.radio_fault_counts().get(.interrupt_isolation));
}

test "node deinit reports a fault queued after SDK teardown" {
    var fixture: FaultFixture = .{};
    try fixture.init();
    c.ezb_core_deinit();
    fixture.fake.queue(.{ .fault = .{ .reason = .interrupt_isolation } });
    try fixture.node.deinit();
    try std.testing.expectEqual(@as(u32, 1), fixture.node.radio_fault_counts().get(.interrupt_isolation));
}

test "periodic status keeps its fields in order and repeats the fault kinds" {
    var fixture: FaultFixture = .{};
    try fixture.init();
    defer {
        c.ezb_core_deinit();
        fixture.node.deinit() catch unreachable;
    }
    var buffer: [192]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Zigbee radio_faults=0 heap_peak_bytes=0 heap_failures=0 fault_kinds=none",
        try std.fmt.bufPrint(&buffer, "{f}", .{fixture.node.status()}),
    );
    fixture.node.owner_state.heap.peak.store(35193, .monotonic);
    fixture.node.owner_state.heap.failures.store(1, .monotonic);
    fixture.fake.queue(.{ .fault = .{ .reason = .interrupt_isolation } });
    fixture.fake.queue(.{ .fault = .{ .reason = .radio_timeout, .count = 2 } });
    for (0..2) |_| {
        fixture.node.process();
        try std.testing.expectEqualStrings(
            "Zigbee radio_faults=3 heap_peak_bytes=35193 heap_failures=1 fault_kinds=radio_timeout:2,interrupt_isolation:1",
            try std.fmt.bufPrint(&buffer, "{f}", .{fixture.node.status()}),
        );
    }
}

test "a stationary node claims the platform and allows init again after core teardown" {
    var memory: [1536]u8 = @splat(0xff);
    var flash: Flash = .{ .mem = &memory };
    var clock: drivers.base.ClockDevice.TestDevice = .init();
    var fake: radio_test.Fake = .{};
    const options: Node.Options = .{
        .allocator = std.testing.allocator,
        .radio = fake.radio(),
        .clock = clock.clock_device(),
        .flash = &flash,
        .entropy = entropy,
        .eui64 = .{ 1, 2, 3, 4, 5, 6, 7, 8 },
        .fatal = radio_test.fatal,
    };
    var node: Node = undefined;
    var second: Node = undefined;
    for (0..2) |_| {
        try node.init(options);
        try std.testing.expectError(error.Busy, second.init(options));
        try std.testing.expect(frame != null);
        try std.testing.expect(node.next_deadline() == null);
        c.ezb_tasklet_signal_pending();
        try std.testing.expectEqual(clock.time, node.next_deadline().?);
        node.process();
        try std.testing.expect(node.next_deadline() == null);
        try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_enable());
        try std.testing.expectError(error.Busy, node.deinit());
        try std.testing.expect(core_open and fake.notify != null);
        try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_receive(12));
        try std.testing.expectError(error.Busy, node.deinit());
        try std.testing.expect(core_open and fake.notify != null);
        c.ezb_core_deinit();
        try node.deinit();
        try std.testing.expect(fake.notify == null);
        try std.testing.expect(frame == null);
    }
}

test "core RX-when-idle hint updates only the shadow" {
    var memory: [1536]u8 = @splat(0xff);
    var flash: Flash = .{ .mem = &memory };
    var clock: drivers.base.ClockDevice.TestDevice = .init();
    var fake: radio_test.Fake = .{};
    var node: Node = undefined;
    try node.init(.{
        .allocator = std.testing.allocator,
        .radio = fake.radio(),
        .clock = clock.clock_device(),
        .flash = &flash,
        .entropy = entropy,
        .eui64 = @splat(0),
        .fatal = radio_test.fatal,
    });
    defer {
        c.ezb_core_deinit();
        node.deinit() catch unreachable;
    }
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_set_rx_when_idle(true));
    try std.testing.expect(node.owner_state.radio.core_rx_when_idle);
    try std.testing.expectEqual(null, fake.rx_idle);
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_enable());
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_receive(12));
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_set_rx_when_idle(false));
    try std.testing.expect(!node.owner_state.radio.core_rx_when_idle);
    try std.testing.expectEqual(@as(?bool, true), fake.rx_idle);
}

test "SDK teardown drains accepted and staged operations before node deinit" {
    var memory: [1536]u8 = @splat(0xff);
    var flash: Flash = .{ .mem = &memory };
    var clock: drivers.base.ClockDevice.TestDevice = .init();
    for ([_]bool{ false, true }) |is_tx| {
        for (0..3) |case| {
            var fake: radio_test.Fake = .{
                .tx_error = if (case == 0) error.Busy else null,
                .scan_error = if (case == 0) error.Busy else null,
            };
            var node: Node = undefined;
            try node.init(.{
                .allocator = std.testing.allocator,
                .radio = fake.radio(),
                .clock = clock.clock_device(),
                .flash = &flash,
                .entropy = entropy,
                .eui64 = @splat(0),
                .fatal = radio_test.fatal,
            });
            try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_enable());
            if (is_tx) {
                const tx: *Frame = @ptrCast(@alignCast(frame.?));
                tx.channel = 12;
                tx.length = 3;
                try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_transmit(frame));
                if (case == 2) fake.queue(.{ .tx_done = .{ .status = .sent, .timestamp_us = null } });
            } else {
                try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_energy_detect(12, 1));
                if (case == 2) fake.queue(.{ .energy_scan_done = -80 });
            }
            try std.testing.expectError(error.Busy, node.deinit());
            c.ezb_core_deinit();
            try std.testing.expectEqual(.disabled, fake.phase);
            try std.testing.expectEqual(@as(usize, 0), fake.count);
            node.process();
            try node.deinit();
        }
    }
}

test "node compares staging and alarm deadlines on the ClockDevice clock" {
    var memory: [1536]u8 = @splat(0xff);
    var flash: Flash = .{ .mem = &memory };
    var clock: drivers.base.ClockDevice.TestDevice = .init();
    clock.set_time(50_000);
    var fake: radio_test.Fake = .{ .time = 100, .scan_error = error.Busy };
    var node: Node = undefined;
    try node.init(.{
        .allocator = std.testing.allocator,
        .radio = fake.radio(),
        .clock = clock.clock_device(),
        .flash = &flash,
        .entropy = entropy,
        .eui64 = @splat(0),
        .fatal = radio_test.fatal,
    });
    defer {
        c.ezb_core_deinit();
        node.deinit() catch unreachable;
    }
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_enable());
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_energy_detect(12, 1));
    try std.testing.expectEqual(@as(?u64, 51_000), node.next_deadline());
    c.ezb_plat_micro_alarm_start_at(50_000, 800);
    try std.testing.expectEqual(@as(?u64, 50_800), node.next_deadline());
    c.ezb_plat_micro_alarm_start_at(50_000, 12_000);
    try std.testing.expectEqual(@as(?u64, 51_000), node.next_deadline());
    clock.elapse_time(11_000);
    fake.time += 11_000;
    try std.testing.expectEqual(@as(?u64, 61_000), node.next_deadline());
}

test "node retries deferred receive and sleep without a radio wake" {
    var memory: [1536]u8 = @splat(0xff);
    var flash: Flash = .{ .mem = &memory };
    var clock: drivers.base.ClockDevice.TestDevice = .init();
    clock.set_time(50_000);
    var fake: radio_test.Fake = .{ .time = 100 };
    var node: Node = undefined;
    try node.init(.{
        .allocator = std.testing.allocator,
        .radio = fake.radio(),
        .clock = clock.clock_device(),
        .flash = &flash,
        .entropy = entropy,
        .eui64 = @splat(0),
        .fatal = radio_test.fatal,
    });
    defer {
        c.ezb_core_deinit();
        node.deinit() catch unreachable;
    }
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_enable());
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_receive(12));

    fake.receive_error = error.Busy;
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_receive(16));
    try std.testing.expectEqual(@as(u8, 12), fake.channel);
    try std.testing.expectEqual(@as(?u64, 51_000), node.next_deadline());
    fake.receive_error = null;
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_receive(16));
    try std.testing.expectEqual(@as(u8, 12), fake.channel);
    try std.testing.expectEqual(@as(?u64, 51_000), node.next_deadline());
    fake.rx_idle_error = error.Busy;
    fake.time += 1_000;
    clock.elapse_time(1_000);
    node.process();
    try std.testing.expectEqual(@as(u8, 16), fake.channel);
    try std.testing.expectEqual(@as(?u64, 52_000), node.next_deadline());
    fake.rx_idle_error = null;
    fake.time += 1_000;
    clock.elapse_time(1_000);
    node.process();
    try std.testing.expectEqual(@as(usize, 2), fake.rx_calls);
    try std.testing.expectEqual(null, node.next_deadline());

    fake.rx_idle_error = error.Busy;
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_sleep());
    try std.testing.expectEqual(@as(?bool, true), fake.rx_idle);
    try std.testing.expectEqual(@as(?u64, 53_000), node.next_deadline());
    fake.rx_idle_error = null;
    fake.time += 1_000;
    clock.elapse_time(1_000);
    node.process();
    try std.testing.expectEqual(@as(?bool, false), fake.rx_idle);
    try std.testing.expectEqual(null, node.next_deadline());
}

test "the package exports the portable application layer beside the ESP node" {
    const on_off = zigbee.zcl.clusters.on_off;
    const device: zigbee.Device = comptime .{ .role = .router, .endpoints = &.{.{
        .id = 1,
        .profile = .home_automation,
        .device_id = 0x0100,
        .servers = &.{
            zigbee.zcl.clusters.basic.instance(.{ .power_source = .mains_single_phase }),
            zigbee.zcl.clusters.identify.instance(.{}),
            on_off.instance(.{ .on_off = false }),
        },
        .clients = &.{},
    }} };
    const Light = struct {
        on: bool = false,
        pub fn attribute_changed(light: *@This(), _: anytype, change: zigbee.AttributeChange) void {
            if (change.as(1, on_off.attributes.on_off)) |on| light.on = on;
        }
    };
    const App = zigbee.Application(zigbee.testing.FakeBackend, Light, device);
    var backend: zigbee.testing.FakeBackend = .{};
    var light: Light = .{};
    var app: App = .{};
    try app.init(&backend, &light, .{});
    try app.process();
    try std.testing.expectEqual(zigbee.Phase.starting, app.phase_now());
    try app.deinit();
}
