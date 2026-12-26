//! OpenThread's radio adapter over the driver's call table and reducer: what
//! the adapter relies on beyond the capability bits
//! (docs/design/esp-openthread.md proposal 16).
const std = @import("std");
const Radio = @import("drivers").base.IEEE802154_Radio;
const ot = @import("openthread_radio");
const core = @import("ieee802154/portable_core.zig");
const host = @import("ieee802154/portable_host_radio.zig");
const reference = @import("ieee802154/reference_model.zig");

const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

const Frame = @FieldType(ot.Adapter, "tx_frame");
/// `otError` and `otRadioState` values (openthread/error.h and radio.h).
const Error = @typeInfo(@TypeOf(ot.otPlatRadioSleep)).@"fn".return_type.?;
const State = @typeInfo(@TypeOf(ot.otPlatRadioGetState)).@"fn".return_type.?;
const Instance = @typeInfo(@TypeOf(ot.otPlatRadioSleep)).@"fn".param_types[0].?;
const none: Error = 0;
const abort: Error = 11;
const no_ack: Error = 14;
const channel_access_failure: Error = 15;
const receiving: State = 2;
const invalid_rssi: i8 = 127;

/// The adapter ends a refused operation itself after this long.
const staging_us = 10_000;
const rx_channel = 11;
const tx_channel = 19;

const data = [_]u8{ 1, 8, 7, 0x34, 0x12, 1, 0 };
const requesting = [_]u8{ 0x21, 8, 7, 0x34, 0x12, 1, 0 };
const ack = [_]u8{ 2, 0, 7 };

/// One OpenThread instance and the radio that it drives.
const Node = struct {
    radio: host.HostRadio,
    adapter: ot.Adapter,
    received: usize = 0,
    received_channel: u8 = 0,
    tx_done: usize = 0,
    tx_error: Error = none,
    scans: usize = 0,
    peak: i8 = 0,
    /// Driver calls that choose what the radio listens to.
    rx_calls: usize = 0,
    calls: usize = 0,

    fn init(self: *Node) !void {
        self.* = .{ .radio = undefined, .adapter = undefined };
        try self.radio.init(host.qualified_cpu_hz);
        try self.adapter.init(self.radio.interface(), fatal);
        self.radio.before_call = count_call;
    }

    /// Enabled, and listening on `rx_channel` or asleep.
    fn start(self: *Node, listens: bool) !void {
        try self.init();
        const instance = self.handle();
        ot.otPlatRadioSetPanId(instance, 0x1234);
        ot.otPlatRadioSetShortAddress(instance, 1);
        try expect_equal(none, ot.otPlatRadioEnable(instance));
        if (listens) try expect_equal(none, ot.otPlatRadioReceive(instance, rx_channel));
        self.process();
        try expect_equal(@as(?u8, if (listens) rx_channel else null), self.listening());
        self.rx_calls = 0;
    }

    fn handle(self: *Node) Instance {
        return @ptrCast(self);
    }

    fn process(self: *Node) void {
        self.adapter.process(self.handle());
    }

    fn listening(self: *const Node) ?u8 {
        return if (self.radio.mac.state.data) |arm| arm.channel else null;
    }

    const Options = struct { csma: bool = false, at: ?u64 = null };

    fn transmit(self: *Node, bytes: []const u8, options: Options) !void {
        const frame = ot.otPlatRadioGetTransmitBuffer(self.handle());
        @memcpy(frame.psdu[0..bytes.len], bytes);
        frame.length = @intCast(bytes.len + Radio.fcs_len);
        frame.channel = tx_channel;
        frame.info.tx = .{ .flags = .{ .csma_ca_enabled = options.csma } };
        if (options.at) |at| {
            frame.info.tx.delay_base_time = @intCast(self.radio.mac.now);
            frame.info.tx.delay = @intCast(at - self.radio.mac.now);
        }
        self.tx_done = 0;
        try expect_equal(none, ot.otPlatRadioTransmit(self.handle(), frame));
    }

    fn from(instance: Instance) *Node {
        return @ptrCast(@alignCast(instance));
    }

    fn count_call(radio: *host.HostRadio, call: core.Call) void {
        const self: *Node = @fieldParentPtr("radio", radio);
        self.calls += 1;
        switch (call) {
            .receive, .receive_at, .sleep => self.rx_calls += 1,
            .setting => |setting| self.rx_calls += @intFromBool(setting == .idle),
            else => {},
        }
    }

    fn fatal(cause: ot.FatalCause) noreturn {
        std.debug.panic("the adapter failed: {t}", .{cause});
    }
};

export fn microzig_radio_test_owner_from(instance: Instance) *anyopaque {
    return &Node.from(instance).adapter;
}

export fn microzig_radio_test_owner_frame_counter(_: Instance) u32 {
    return 0;
}

export fn microzig_radio_test_owner_store(_: Instance) void {}

export fn otPlatRadioReceiveDone(instance: Instance, frame: ?*Frame, err: Error) void {
    if (err != none) return;
    const self = Node.from(instance);
    self.received += 1;
    self.received_channel = frame.?.channel;
}

export fn otPlatRadioTxStarted(_: Instance, _: *Frame) void {}

export fn otPlatRadioTxDone(instance: Instance, _: *Frame, _: ?*Frame, err: Error) void {
    const self = Node.from(instance);
    self.tx_done += 1;
    self.tx_error = err;
}

export fn otPlatRadioEnergyScanDone(instance: Instance, peak: i8) void {
    const self = Node.from(instance);
    self.scans += 1;
    self.peak = peak;
}

fn event(input: reference.Stimulus) reference.Injection {
    return .{ .at = .read, .stimulus = input };
}

fn latch(which: reference.Latch) reference.Injection {
    return event(.{ .visible = .{ .latch = which } });
}

fn aborted(reason: u8) reference.Injection {
    return event(.{ .visible = .{ .latch = .tx_abort, .reason = reason } });
}

/// A frame for the node ends on `channel` with a good FCS.
fn receive(node: *Node, channel: u8) void {
    node.radio.interrupt(&.{ event(.{ .rx_end = .{ .bytes = &data, .channel = channel } }), latch(.rx_end) });
}

const queued_at = 50_000;

fn at_far_stage(node: *Node) void {
    node.radio.mac.now = queued_at - reference.launch_offset(false) - reference.stage_lead_us;
}

/// End the TX of `status` in the driver, with no call from the adapter.
fn finish(node: *Node, status: Radio.TxStatus) !void {
    const radio = &node.radio;
    switch (status) {
        .sent => {
            try node.transmit(&data, .{});
            radio.interrupt(&.{ event(.tx_end), latch(.tx_end) });
        },
        .acked, .no_ack => {
            try node.transmit(&requesting, .{});
            radio.interrupt(&.{ event(.tx_end), latch(.tx_end) });
            if (status == .acked) {
                radio.interrupt(&.{ event(.{ .peer_end = .{ .bytes = &ack, .channel = tx_channel } }), latch(.peer_ack) });
            } else radio.interrupt(&.{aborted(16)});
        },
        .channel_access_failure => {
            try node.transmit(&data, .{ .csma = true });
            radio.interrupt(&.{aborted(25)});
        },
        .missed => {
            try node.transmit(&data, .{ .at = queued_at });
            radio.mac.now = queued_at;
            radio.interrupt(&.{});
        },
        // The launch stops after its ramp began.
        .failed => {
            try node.transmit(&data, .{ .at = queued_at });
            at_far_stage(node);
            radio.mac.launch_skew_ticks = reference.launch_skew_ticks + 1;
            radio.mac.launch_latch = true;
            radio.interrupt(&.{ .{ .at = .status, .stimulus = .tx_sfd }, .{ .at = .status, .stimulus = .{ .visible = .{ .latch = .tx_sfd } } } });
        },
        // The association pause takes the radio.
        .aborted => {
            try node.transmit(&data, .{});
            const timed = &radio.mac.state.extension().timed;
            timed.hold_windows = true;
            try expect_equal(core.Reply.ok, radio.dispatch(.sleep));
            timed.hold_windows = false;
        },
    }
}

test "every TX status leaves RX on the TX channel before the adapter calls the driver" {
    for (std.enums.values(Radio.TxStatus)) |status| for ([_]bool{ false, true }) |listens| {
        errdefer std.debug.print("{t}, listens {}\n", .{ status, listens });
        var node: Node = undefined;
        try node.start(listens);
        try finish(&node, status);
        // Only after `aborted` does the adapter ask for RX.
        const asks = status == .aborted;
        if (!asks) try expect_equal(@as(?u8, tx_channel), node.listening());
        node.rx_calls = 0;
        try expect(node.adapter.wake.load(.acquire));
        node.process();
        try expect_equal(1, node.tx_done);
        try expect_equal(switch (status) {
            .sent, .acked => none,
            .no_ack => no_ack,
            .channel_access_failure => channel_access_failure,
            .failed, .aborted, .missed => abort,
        }, node.tx_error);
        try expect_equal(asks, node.rx_calls != 0);
        try expect_equal(@as(?u8, tx_channel), node.listening());
        try expect_equal(receiving, ot.otPlatRadioGetState(node.handle()));
        // It is ordinary RX: more than one frame arrives.
        for (1..3) |count| {
            receive(&node, tx_channel);
            node.process();
            try expect_equal(count, node.received);
            try expect_equal(@as(u8, tx_channel), node.received_channel);
        }
        try expect_equal(none, ot.otPlatRadioSleep(node.handle()));
        try expect_equal(@as(?u8, null), node.listening());
    };
}

const Key = @typeInfo(@typeInfo(@TypeOf(ot.otPlatRadioSetMacKey)).@"fn".param_types[3].?).optional.child;
const key_type_literal = 0;

fn key(value: u8) @typeInfo(Key).pointer.child {
    return .{ .mKeyMaterial = .{ .mKey = .{ .m8 = @splat(value) } } };
}

fn set_keys(node: *Node, index: u8) void {
    const keys = [_]@typeInfo(Key).pointer.child{ key(index), key(index + 1), key(index + 2) };
    ot.otPlatRadioSetMacKey(node.handle(), 0, index, &keys[0], &keys[1], &keys[2], key_type_literal);
}

fn configure(node: *Node, pan: u16) !void {
    const instance = node.handle();
    ot.otPlatRadioSetPanId(instance, pan);
    ot.otPlatRadioSetShortAddress(instance, 1);
    ot.otPlatRadioSetExtendedAddress(instance, &.{ .m8 = .{ 1, 2, 3, 4, 5, 6, 7, 8 } });
    try expect_equal(none, ot.otPlatRadioAddSrcMatchShortEntry(instance, 0xfa01));
    ot.otPlatRadioEnableSrcMatch(instance, true);
    try expect_equal(none, ot.otPlatRadioSetTransmitPower(instance, 5));
    try expect_equal(none, ot.otPlatRadioSetCcaEnergyDetectThreshold(instance, -65));
    try expect_equal(none, ot.otPlatRadioEnableCsl(instance, 3125, 0xfa01, &.{ .m8 = @splat(9) }));
    ot.otPlatRadioUpdateCslSampleTime(instance, 1000);
    set_keys(node, 1);
}

fn expect_configured(node: *Node, pan: u16) !void {
    const state = &node.radio.mac.state;
    const settings = state.settings();
    try expect_equal(pan, settings.filter.pan);
    try expect_equal(@as(u16, 1), settings.filter.short);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, &settings.filter.extended);
    try expect(settings.filter.accept_unaddressed);
    const security = &state.extension().security;
    try expect(security.csl != null);
    try expect_equal(@as(u8, 1), security.keys.index);
}

test "the settings apply before the first enable and survive a fault" {
    var node: Node = undefined;
    try node.init();
    try configure(&node, 0x1234);
    // The adapter replays its own copy of the filter at the enable, and the
    // driver takes the keys and CSL at once.
    try expect_equal(none, ot.otPlatRadioEnable(node.handle()));
    try expect_equal(none, ot.otPlatRadioReceive(node.handle(), rx_channel));
    node.process();
    try expect_configured(&node, 0x1234);

    for ([_]u16{ 0x5678, 0x1234 }) |pan| {
        node.radio.interrupt(&.{event(.{ .fault = .radio_timeout })});
        try expect_equal(core.Phase.D, node.radio.mac.state.phase);
        // OpenThread does not see the fault, and its calls go on.
        try configure(&node, pan);
        node.process();
        try expect_equal(@as(?u8, rx_channel), node.listening());
        try expect_configured(&node, pan);
    }
    receive(&node, rx_channel);
    node.process();
    try expect_equal(1, node.received);
}

test "a fault gives each TX and scan one terminal" {
    const Operation = enum { on_air, ack_wait, queued, scan };
    for (std.enums.values(Operation)) |operation| for ([_]bool{ false, true }) |earned| {
        errdefer std.debug.print("{t}, earned {}\n", .{ operation, earned });
        var node: Node = undefined;
        try node.start(true);
        const radio = &node.radio;
        const fault = event(.{ .fault = .radio_timeout });
        // `earned`: the operation ends in the service that finds the fault.
        switch (operation) {
            .on_air => {
                try node.transmit(&data, .{});
                radio.interrupt(if (earned) &.{ event(.tx_end), latch(.tx_end), fault } else &.{fault});
            },
            .ack_wait => {
                try node.transmit(&requesting, .{});
                radio.interrupt(&.{ event(.tx_end), latch(.tx_end) });
                radio.interrupt(if (earned) &.{ aborted(16), fault } else &.{fault});
            },
            .queued => {
                try node.transmit(&data, .{ .at = queued_at });
                if (earned) radio.mac.now = queued_at;
                radio.interrupt(&.{fault});
            },
            .scan => {
                try expect_equal(none, ot.otPlatRadioEnergyScan(node.handle(), tx_channel, 10));
                const ended = [_]reference.Injection{ event(.{ .measurement = .{ .peak = -40, .clear = false } }), latch(.ed_end), fault };
                radio.interrupt(if (earned) &ended else ended[2..]);
            },
        }
        try expect_equal(core.Phase.D, radio.mac.state.phase);
        node.process();
        node.process();
        try expect_equal(@intFromBool(operation == .scan), node.scans);
        try expect_equal(@intFromBool(operation != .scan), node.tx_done);
        // The adapter enables the radio and asks for RX again.
        try expect_equal(@as(?u8, if (operation == .scan) rx_channel else tx_channel), node.listening());
        try expect_equal(receiving, ot.otPlatRadioGetState(node.handle()));
    };
}

test "the driver is busy with a received frame only until it ends" {
    const Work = enum { tx, scan };
    for (std.enums.values(Work)) |work| for ([_]bool{ false, true }) |stuck| {
        errdefer std.debug.print("{t}, stuck {}\n", .{ work, stuck });
        var node: Node = undefined;
        try node.start(true);
        const radio = &node.radio;
        radio.mac.now += 100;
        radio.interrupt(&.{ event(.rx_sfd), latch(.rx_sfd) });
        switch (work) {
            .tx => try node.transmit(&data, .{}),
            .scan => try expect_equal(none, ot.otPlatRadioEnergyScan(node.handle(), tx_channel, 10)),
        }
        try expect(radio.mac.state.tx == null and radio.mac.state.measurement == null);
        node.process();
        try expect_equal(0, node.tx_done + node.scans);
        if (stuck) {
            // The adapter gives up after its own wait.
            radio.mac.now += staging_us;
            node.process();
            try expect_equal(1, node.tx_done + node.scans);
            if (work == .tx) {
                try expect_equal(channel_access_failure, node.tx_error);
            } else try expect_equal(invalid_rssi, node.peak);
            continue;
        }
        receive(&node, rx_channel);
        node.process();
        try expect_equal(1, node.received);
        try expect_equal(work == .tx, radio.mac.state.tx != null);
        try expect_equal(work == .scan, radio.mac.state.measurement != null);
        try expect_equal(0, node.tx_done + node.scans);
    };
}

test "an RSSI read right after receive waits for the receiver to settle" {
    const Settles = struct {
        /// Each driver call takes 50 us, and the receiver settles late.
        fn call(radio: *host.HostRadio, _: core.Call) void {
            radio.mac.now += 50;
            if (radio.mac.now >= 500) radio.mac.rssi = -71;
        }
    };
    var node: Node = undefined;
    try node.start(false);
    node.radio.before_call = Settles.call;
    try expect_equal(none, ot.otPlatRadioReceive(node.handle(), rx_channel));
    try expect(node.radio.mac.rssi == null);
    try expect_equal(@as(i8, -71), ot.otPlatRadioGetRssi(node.handle()));
}

test "an energy scan of any length that OpenThread asks for runs as one operation" {
    for ([_]u16{ 1, 65, 66, 2_000, std.math.maxInt(u16) }) |duration_ms| for ([_]bool{ false, true }) |listens| {
        errdefer std.debug.print("{d} ms, listens {}\n", .{ duration_ms, listens });
        var node: Node = undefined;
        try node.start(listens);
        try expect_equal(none, ot.otPlatRadioEnergyScan(node.handle(), tx_channel, duration_ms));
        const state = &node.radio.mac.state;
        const end = (state.measurement orelse return error.ScanRefused).end;
        while (state.measurement != null) {
            // The driver ends one detection and starts the next.
            node.radio.mac.now = state.timers[@backingInt(core.Timer.terminal)].target - 320;
            node.radio.interrupt(&.{ event(.{ .measurement = .{ .peak = -40, .clear = false } }), latch(.ed_end) });
        }
        const asked = @as(u64, duration_ms) * 1000;
        try expect(node.radio.mac.now > asked - 274 and node.radio.mac.now <= end);
        node.process();
        try expect_equal(1, node.scans);
        try expect_equal(@as(i8, -40), node.peak);
        try expect_equal(@as(?u8, if (listens) rx_channel else null), node.listening());
    };
}

test "the adapter refuses the radio at a CPU clock without timed operations" {
    var node: Node = undefined;
    try node.init();
    try node.radio.init(host.qualified_cpu_hz / 2);
    try std.testing.expectError(error.Unsupported, node.adapter.init(node.radio.interface(), Node.fatal));
}
