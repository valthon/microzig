const std = @import("std");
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

var core_open = false;
var frame: ?*c.ezb_radio_frame_t = null;

export fn ezb_core_init() c.ezb_err_t {
    if (core_open) return c.EZB_ERR_INV_STATE;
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
