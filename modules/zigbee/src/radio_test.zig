const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const Adapter = @import("radio.zig").Adapter;
const Radio = @import("radio.zig").Radio;
const Frame = @import("abi.zig").Frame;

pub const Fake = struct {
    phase: Radio.State = .disabled,
    time: u64 = 0,
    channel: u8 = 11,
    scan_channel: u8 = 0,
    scan_us: u32 = 0,
    tx_len: usize = 0,
    rx_calls: usize = 0,
    receive_error: ?Radio.Error = null,
    rx_idle_error: ?Radio.Error = null,
    enable_error: ?Radio.Error = null,
    disable_error: ?Radio.Error = null,
    disable_fault: ?Radio.Fault = null,
    tx_power_error: ?Radio.Error = null,
    tx_error: ?Radio.Error = null,
    scan_error: ?Radio.Error = null,
    scan_calls: usize = 0,
    pan: ?u16 = null,
    short: ?u16 = null,
    extended: ?[8]u8 = null,
    power: ?i8 = null,
    configured_power: i8 = 0,
    reject_high_power: bool = false,
    rx_idle: ?bool = null,
    src_enabled: ?bool = null,
    src_entries: [3]?Radio.Address = @splat(null),
    src_capacity: usize = 2,
    pending_fault: bool = false,
    notify: ?Radio.Notify = null,
    fifo: [16]Radio.Event = undefined,
    count: usize = 0,
    cursor: usize = 0,

    pub fn radio(self: *Fake) Radio {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn queue(self: *Fake, event: Radio.Event) void {
        self.fifo[self.count] = event;
        self.count += 1;
        if (self.notify) |wake| wake.call(wake.context);
    }

    fn get(ptr: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ptr));
    }

    fn capabilities(_: *anyopaque) Radio.Capabilities {
        return .{ .ack_timeout = true, .rx_on_when_idle = true, .src_match = true, .energy_scan = true };
    }

    fn enable(ptr: *anyopaque) Radio.Error!void {
        const self = get(ptr);
        if (self.enable_error) |err| return err;
        self.phase = .sleep;
    }

    fn disable(ptr: *anyopaque) Radio.Error!void {
        const self = get(ptr);
        if (self.disable_fault) |fault| {
            self.disable_fault = null;
            self.queue(.{ .fault = fault });
            return error.HardwareFault;
        }
        if (self.disable_error) |err| return err;
        self.phase = .disabled;
        self.power = null;
    }

    fn receive(ptr: *anyopaque, channel: u8) Radio.Error!void {
        const self = get(ptr);
        if (self.receive_error) |failure| return failure;
        self.phase = .receive;
        self.channel = channel;
        self.rx_calls += 1;
    }

    fn transmit(ptr: *anyopaque, request: *const Radio.TxRequest) Radio.Error!void {
        const self = get(ptr);
        if (self.phase == .disabled) return error.InvalidState;
        if (self.tx_error) |failure| return failure;
        std.debug.assert(request.csma_ca and request.max_csma_backoffs == 0 and request.max_frame_retries == 0);
        self.tx_len = request.bytes.len;
        self.phase = .transmit;
    }

    fn scan(ptr: *anyopaque, channel: u8, micros: u32) Radio.Error!void {
        const self = get(ptr);
        self.scan_calls += 1;
        if (self.phase == .disabled) return error.InvalidState;
        if (self.scan_error) |failure| return failure;
        if (micros > Radio.max_portable_scan_us) return error.InvalidArgument;
        self.scan_channel = channel;
        self.scan_us = micros;
        self.phase = .energy_scan;
    }

    fn poll(ptr: *anyopaque, _: Radio.PollMode) ?Radio.Event {
        const self = get(ptr);
        if (self.cursor == self.count) {
            self.cursor = 0;
            self.count = 0;
            return null;
        }
        const event = self.fifo[self.cursor];
        self.cursor += 1;
        switch (event) {
            .fault => {
                self.pending_fault = false;
                self.phase = .disabled;
                self.power = null;
            },
            .energy_scan_done, .energy_scan_failed, .tx_done => if (self.phase != .disabled) {
                // The fake resumes on its previous channel, like a transient measurement.
                self.phase = .receive;
            },
            else => {},
        }
        return event;
    }

    const vtable: Radio.VTable = .{
        .capabilities = capabilities,
        .now_us = struct {
            fn call(ptr: *anyopaque) u64 {
                return get(ptr).time;
            }
        }.call,
        .state = struct {
            fn call(ptr: *anyopaque) Radio.State {
                return get(ptr).phase;
            }
        }.call,
        .receive_sensitivity = signal,
        .enable = enable,
        .disable = disable,
        .sleep = enable,
        .receive = receive,
        .transmit = transmit,
        .energy_scan = scan,
        .rssi = struct {
            fn call(ptr: *anyopaque) Radio.Error!i8 {
                return signal(ptr);
            }
        }.call,
        .poll = poll,
        .fault_pending = struct {
            fn call(ptr: *anyopaque) Radio.FaultPending {
                return .{ .pending = get(ptr).pending_fault };
            }
        }.call,
        .set_notify = struct {
            fn call(ptr: *anyopaque, wake: ?Radio.Notify) void {
                get(ptr).notify = wake;
            }
        }.call,
        .set_pan_id = setting(u16, "pan"),
        .set_short_address = setting(u16, "short"),
        .set_extended_address = setting([8]u8, "extended"),
        .set_pan_coordinator = discard(bool),
        .set_promiscuous = discard(bool),
        .get_promiscuous = struct {
            fn call(_: *anyopaque) bool {
                return false;
            }
        }.call,
        .set_rx_on_when_idle = struct {
            fn call(ptr: *anyopaque, enabled: bool) Radio.Error!void {
                const self = get(ptr);
                if (self.rx_idle_error) |failure| return failure;
                self.rx_idle = enabled;
            }
        }.call,
        .set_tx_power = struct {
            fn call(ptr: *anyopaque, power: i8) Radio.Error!void {
                const self = get(ptr);
                if (self.tx_power_error) |err| return err;
                if (self.reject_high_power and power > 8) return error.InvalidArgument;
                self.power = @min(power, 20);
            }
        }.call,
        .get_tx_power = struct {
            fn call(ptr: *anyopaque) i8 {
                const self = get(ptr);
                return self.power orelse self.configured_power;
            }
        }.call,
        .set_cca_threshold = accept(i8),
        .get_cca_threshold = struct {
            fn call(ptr: *anyopaque) Radio.Error!i8 {
                return signal(ptr);
            }
        }.call,
        .set_src_match_enabled = setting(bool, "src_enabled"),
        .add_src_match = add_src,
        .remove_src_match = remove_src,
        .clear_src_match = clear_src,
    };

    fn setting(comptime T: type, comptime field: []const u8) *const fn (*anyopaque, T) void {
        return struct {
            fn call(ptr: *anyopaque, value: T) void {
                @field(get(ptr), field) = value;
            }
        }.call;
    }

    fn add_src(ptr: *anyopaque, address: Radio.Address) Radio.Error!void {
        const self = get(ptr);
        for (self.src_entries[0..self.src_capacity]) |*entry| {
            if (entry.* != null) continue;
            entry.* = address;
            return;
        }
        return error.NoSpace;
    }

    fn remove_src(ptr: *anyopaque, address: Radio.Address) Radio.Error!void {
        for (&get(ptr).src_entries) |*entry| {
            if (!std.meta.eql(entry.* orelse continue, address)) continue;
            entry.* = null;
            return;
        }
        return error.NotFound;
    }

    fn clear_src(ptr: *anyopaque, kind: Radio.AddressKind) void {
        for (&get(ptr).src_entries) |*entry| {
            if ((entry.* orelse continue) == kind) entry.* = null;
        }
    }

    fn signal(_: *anyopaque) i8 {
        return -90;
    }

    fn discard(comptime T: type) *const fn (*anyopaque, T) void {
        return struct {
            fn call(_: *anyopaque, _: T) void {}
        }.call;
    }

    fn accept(comptime T: type) *const fn (*anyopaque, T) Radio.Error!void {
        return struct {
            fn call(_: *anyopaque, _: T) Radio.Error!void {}
        }.call;
    }
};

const Callback = union(enum) { rx: c.ezb_err_t, started, tx: c.ezb_err_t, scan: i8 };
var calls: [16]Callback = undefined;
var num_calls: usize = 0;
var last_rx_length: u8 = 0;
var last_rx_lqi: u8 = 0;
var last_ack: ?Frame = null;
var last_started_timestamp: u64 = 0;
var interrupt_on_rx = false;
var observe_rx: ?*const Adapter = null;
var rx_phase: ?Adapter.Phase = null;

fn record(call: Callback) void {
    calls[num_calls] = call;
    num_calls += 1;
}

export fn ezb_plat_radio_receive_done(frame: ?*Frame, result: c.ezb_err_t) void {
    if (observe_rx) |adapter| rx_phase = adapter.phase;
    last_rx_length = if (frame) |value| value.length else 0;
    last_rx_lqi = if (frame) |value| value.info.rx.lqi else 0;
    record(.{ .rx = result });
    if (interrupt_on_rx and microzig_zigbee_test_interrupt() != 0) @panic("could not raise test interrupt");
}

export fn ezb_plat_radio_transmit_started(frame: *Frame) void {
    last_started_timestamp = frame.info.tx.timestamp;
    record(.started);
}

export fn ezb_plat_radio_transmit_done(_: *Frame, ack: ?*Frame, result: c.ezb_err_t) void {
    last_ack = if (ack) |frame| frame.* else null;
    record(.{ .tx = result });
}

export fn ezb_plat_radio_energy_detect_done(peak: i8) void {
    record(.{ .scan = peak });
}

pub fn fatal(reason: @import("radio.zig").FatalReason, faults: @import("radio.zig").FaultKinds) noreturn {
    std.debug.panic("unexpected Zigbee fatal: {s} {f}", .{ @tagName(reason), faults });
}

fn fixture(adapter: *Adapter, fake: *Fake) !void {
    num_calls = 0;
    last_ack = null;
    try adapter.init(fake.radio(), fatal, @splat(0));
}

fn submit_tx(adapter: *Adapter) !void {
    adapter.tx_frame.length = 3;
    adapter.tx_frame.channel = 12;
    try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.transmit(&adapter.tx_frame));
}

const started_event: Radio.Event = .{ .tx_started = .{ .timestamp_us = 25, .attempt = 1 } };
const sent_event: Radio.Event = .{ .tx_done = .{ .status = .sent, .timestamp_us = 50 } };

test "tx_started in tx notifies immediately and only once before tx_done" {
    var fake: Fake = .{};
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    adapter.enable();
    try submit_tx(&adapter);

    fake.queue(started_event);
    fake.queue(started_event);
    adapter.process();
    try std.testing.expectEqual(.tx, adapter.phase);
    try std.testing.expectEqualSlices(Callback, &.{.started}, calls[0..num_calls]);
    try std.testing.expectEqual(@as(u64, 25), last_started_timestamp);

    fake.queue(sent_event);
    adapter.process();
    try std.testing.expectEqualSlices(Callback, &.{ .started, .{ .tx = c.EZB_ERR_NONE } }, calls[0..num_calls]);
}

test "owed transmit events in sleep and receive leave the phase unchanged" {
    for ([_]Adapter.Phase{ .sleep, .receive }) |phase| {
        for ([_]bool{ false, true }) |with_started| {
            var fake: Fake = .{};
            var adapter: Adapter = undefined;
            try fixture(&adapter, &fake);
            adapter.enable();
            try submit_tx(&adapter);
            adapter.sleep();
            if (phase == .receive) try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.receive(18));

            if (with_started) {
                fake.queue(started_event);
                adapter.process();
                try std.testing.expectEqual(phase, adapter.phase);
                try std.testing.expectEqual(.tx, adapter.owed);
                try std.testing.expectEqualSlices(Callback, &.{.started}, calls[0..num_calls]);
                try std.testing.expectEqual(@as(u64, 25), last_started_timestamp);
            }
            fake.queue(sent_event);
            adapter.process();
            try std.testing.expectEqual(phase, adapter.phase);
            try std.testing.expectEqual(.none, adapter.owed);
            try std.testing.expectEqualSlices(Callback, &.{ .started, .{ .tx = c.EZB_ERR_NONE } }, calls[0..num_calls]);
            try std.testing.expectEqual(@as(u64, if (with_started) 25 else 50), last_started_timestamp);
            try std.testing.expectEqual(@as(usize, if (phase == .receive) 1 else 0), fake.rx_calls);
        }
    }
}

test "owed scan terminals in sleep and receive leave the phase and channel request unchanged" {
    for ([_]Adapter.Phase{ .sleep, .receive }) |phase| {
        for ([_]Radio.Event{ .{ .energy_scan_done = -82 }, .{ .energy_scan_failed = error.Aborted } }) |event| {
            var fake: Fake = .{};
            var adapter: Adapter = undefined;
            try fixture(&adapter, &fake);
            adapter.enable();
            try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(20, 1));
            adapter.sleep();
            if (phase == .receive) try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.receive(18));

            fake.queue(event);
            adapter.process();
            try std.testing.expectEqual(phase, adapter.phase);
            try std.testing.expectEqual(.none, adapter.owed);
            try std.testing.expectEqualSlices(Callback, &.{.{ .scan = if (event == .energy_scan_done) -82 else c.EZB_RADIO_RSSI_INVALID }}, calls[0..num_calls]);
            try std.testing.expectEqual(@as(usize, if (phase == .receive) 1 else 0), fake.rx_calls);
            if (phase == .receive) try std.testing.expectEqual(@as(u8, 18), fake.channel);
        }
    }
}

pub extern fn microzig_zigbee_test_expect_abort(*const fn (*anyopaque) callconv(.c) void, *anyopaque, [*:0]const u8, ?[*:0]const u8) c_int;

fn process_in_child(context: *anyopaque) callconv(.c) void {
    const adapter: *Adapter = @ptrCast(@alignCast(context));
    adapter.process();
}

fn disable_in_child(context: *anyopaque) callconv(.c) void {
    const adapter: *Adapter = @ptrCast(@alignCast(context));
    adapter.disable();
}

test "failed recovery re-enable reports the fault before fatal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fake: Fake = .{};
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    adapter.enable();
    fake.queue(.{ .fault = .{ .reason = .radio_timeout, .count = 2 } });
    fake.queue(.{ .fault = .{ .reason = .clock_stalled } });
    fake.enable_error = error.HardwareFault;
    try std.testing.expectEqual(@as(c_int, 1), microzig_zigbee_test_expect_abort(
        process_in_child,
        &adapter,
        "panic: unexpected Zigbee fatal: radio fault_kinds=radio_timeout:2,clock_stalled:1",
        "Zigbee radio fault kind=radio_timeout count=2",
    ));
}

test "failed settings replay reports the fault before fatal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fake: Fake = .{};
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    adapter.enable();
    adapter.set_power(1);
    fake.queue(.{ .fault = .{ .reason = .producer_revocation } });
    fake.tx_power_error = error.HardwareFault;
    try std.testing.expectEqual(@as(c_int, 1), microzig_zigbee_test_expect_abort(
        process_in_child,
        &adapter,
        "panic: unexpected Zigbee fatal: radio fault_kinds=producer_revocation:1",
        "Zigbee radio fault kind=producer_revocation count=1",
    ));
}

test "failed shutdown reports the fault it queues before fatal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fake: Fake = .{};
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    adapter.enable();
    fake.disable_fault = .{ .reason = .interrupt_isolation };
    fake.disable_error = error.HardwareFault;
    try std.testing.expectEqual(@as(c_int, 1), microzig_zigbee_test_expect_abort(
        disable_in_child,
        &adapter,
        "panic: unexpected Zigbee fatal: radio fault_kinds=interrupt_isolation:1",
        "Zigbee radio fault kind=interrupt_isolation count=1",
    ));
}

test "an impossible event drains pending faults before panicking" {
    if (builtin.os.tag == .windows or (builtin.mode != .debug and builtin.mode != .safe))
        return error.SkipZigTest;
    var fake: Fake = .{};
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    adapter.enable();
    fake.queue(started_event);
    fake.queue(.{ .fault = .{ .reason = .event_reservation } });
    try std.testing.expectEqual(@as(c_int, 1), microzig_zigbee_test_expect_abort(
        process_in_child,
        &adapter,
        "panic: radio event has no matching Zigbee operation fault_kinds=event_reservation:1",
        "Zigbee radio fault kind=event_reservation count=1",
    ));
}

test "events without a matching operation assert in safe builds and drop otherwise" {
    const safe = builtin.mode == .debug or builtin.mode == .safe;
    if (safe and builtin.os.tag == .windows) return error.SkipZigTest;
    const cases = [_]struct { event: Radio.Event, matching: Adapter.Phase }{
        .{ .event = started_event, .matching = .tx },
        .{ .event = sent_event, .matching = .tx },
        .{ .event = .{ .energy_scan_done = -82 }, .matching = .scan },
        .{ .event = .{ .energy_scan_failed = error.Aborted }, .matching = .scan },
    };
    for (cases) |entry| {
        for (std.enums.values(Adapter.Phase)) |phase| {
            if (phase == entry.matching) continue;
            var fake: Fake = .{ .tx_error = error.Busy, .scan_error = error.Busy };
            var adapter: Adapter = undefined;
            try fixture(&adapter, &fake);
            if (phase != .disabled) adapter.enable();
            switch (phase) {
                .tx_staged => try submit_tx(&adapter),
                .scan_staged => try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(12, 1)),
                else => adapter.phase = phase,
            }
            fake.queue(entry.event);
            if (safe and phase != .disabled) {
                try std.testing.expectEqual(@as(c_int, 1), microzig_zigbee_test_expect_abort(
                    process_in_child,
                    &adapter,
                    "panic: radio event has no matching Zigbee operation fault_kinds=none",
                    null,
                ));
            } else {
                adapter.process();
                try std.testing.expectEqual(phase, adapter.phase);
                try std.testing.expectEqual(.none, adapter.owed);
                try std.testing.expectEqual(@as(usize, 0), num_calls);
            }
        }
    }
}

test "each transmit terminal delivers started first and restores the requested RX channel" {
    const results = [_]c.ezb_err_t{
        c.EZB_ERR_NONE,                       c.EZB_ERR_NONE,                       c.EZB_ERR_MAC_NO_ACK,                 c.EZB_ERR_MAC_CHANNEL_ACCESS_FAILURE,
        c.EZB_ERR_MAC_CHANNEL_ACCESS_FAILURE, c.EZB_ERR_MAC_CHANNEL_ACCESS_FAILURE, c.EZB_ERR_MAC_CHANNEL_ACCESS_FAILURE,
    };
    for (std.enums.values(Radio.TxStatus), results) |status, result| {
        var fake: Fake = .{};
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        adapter.enable();
        try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.receive(12));
        adapter.tx_frame.channel = 20;
        adapter.tx_frame.length = Radio.max_psdu_len;
        try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.transmit(&adapter.tx_frame));
        try std.testing.expectEqual(Radio.max_frame_len, fake.tx_len);
        fake.channel = 20;
        fake.queue(.{ .tx_done = .{ .status = status, .timestamp_us = null } });
        adapter.process();
        try std.testing.expectEqualSlices(Callback, &.{ .started, .{ .tx = result } }, calls[0..num_calls]);
        try std.testing.expectEqual(@as(u8, 12), fake.channel);
        try std.testing.expectEqual(@as(usize, 2), fake.rx_calls);
    }
}

test "scan results retune even when the radio already reports receive" {
    for ([_]Radio.Event{ .{ .energy_scan_done = -82 }, .{ .energy_scan_failed = error.Aborted } }) |event| {
        var fake: Fake = .{};
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        adapter.enable();
        try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.receive(17));
        try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(20, 5));
        try std.testing.expectEqual(@as(u32, 5_000), fake.scan_us);
        try std.testing.expectEqual(c.EZB_ERR_BUSY, adapter.energy_detect(16, 1));
        fake.queue(event);
        adapter.process();
        try std.testing.expectEqual(@as(u8, 20), fake.channel);
        try std.testing.expectEqualSlices(Callback, &.{.{ .scan = if (event == .energy_scan_done) -82 else 127 }}, calls[0..num_calls]);
    }
}

fn part_event(level: ?i8) Radio.Event {
    return if (level) |peak| .{ .energy_scan_done = peak } else .{ .energy_scan_failed = error.Aborted };
}

test "formation scan measures consecutive parts and reports one peak" {
    // An aborted part has no level, and the other parts still run.
    const Case = struct { levels: [3]?i8, result: i8 };
    for ([_]Case{
        .{ .levels = .{ -91, -72, -82 }, .result = -72 },
        .{ .levels = .{ null, -72, -82 }, .result = -72 },
        .{ .levels = .{ -91, null, -82 }, .result = -82 },
        .{ .levels = .{ -91, -72, null }, .result = -72 },
        .{ .levels = .{ null, null, -91 }, .result = -91 },
        .{ .levels = @splat(null), .result = c.EZB_RADIO_RSSI_INVALID },
    }) |case| {
        var fake: Fake = .{};
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        adapter.enable();
        try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.receive(17));
        try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(20, 138));

        for ([_]u32{ Radio.max_portable_scan_us, Radio.max_portable_scan_us, 6_930 }, case.levels, 1..) |part_us, level, part| {
            try std.testing.expectEqual(part, fake.scan_calls);
            try std.testing.expectEqual(part_us, fake.scan_us);
            try std.testing.expectEqual(@as(u8, 20), fake.scan_channel);
            try std.testing.expectEqual(@as(usize, 1), fake.rx_calls);
            try std.testing.expectEqual(@as(usize, 0), num_calls);
            try std.testing.expectEqual(c.EZB_ERR_BUSY, adapter.energy_detect(16, 1));
            fake.time += part_us;
            fake.queue(part_event(level));
            adapter.process();
        }

        adapter.process();
        try std.testing.expectEqual(@as(usize, 3), fake.scan_calls);
        try std.testing.expectEqual(@as(u8, 20), fake.channel);
        try std.testing.expectEqual(@as(usize, 2), fake.rx_calls);
        try std.testing.expectEqualSlices(Callback, &.{.{ .scan = case.result }}, calls[0..num_calls]);
    }
}

test "an aborted scan part costs its own time and the rest runs" {
    var fake: Fake = .{};
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    adapter.enable();
    try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(20, 138));
    // The second part fails at once. Its time is not measured again.
    fake.time = Radio.max_portable_scan_us;
    fake.queue(.{ .energy_scan_done = -72 });
    adapter.process();
    fake.queue(.{ .energy_scan_failed = error.Aborted });
    adapter.process();
    try std.testing.expectEqual(@as(usize, 0), num_calls);
    try std.testing.expectEqual(@as(usize, 3), fake.scan_calls);
    try std.testing.expectEqual(@as(u32, 6_930), fake.scan_us);
    fake.queue(.{ .energy_scan_done = -60 });
    adapter.process();
    try std.testing.expectEqual(@as(usize, 3), fake.scan_calls);
    try std.testing.expectEqualSlices(Callback, &.{.{ .scan = -60 }}, calls[0..num_calls]);
}

test "a refused scan part ends the request with the level so far" {
    for ([_]Radio.Error{ error.InvalidArgument, error.Busy }) |refusal| for ([_]?i8{ -72, null }) |level| {
        var fake: Fake = .{};
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        adapter.enable();
        try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(20, 138));
        fake.time = Radio.max_portable_scan_us;
        fake.scan_error = refusal;
        fake.queue(part_event(level));
        adapter.process();
        if (refusal == error.Busy) {
            try std.testing.expectEqual(@as(usize, 0), num_calls);
            try std.testing.expectEqual(@as(?u64, fake.time + 1_000), adapter.next_deadline());
            fake.time += 10_000;
        }
        adapter.process();

        try std.testing.expectEqual(@as(usize, 2), fake.scan_calls);
        try std.testing.expectEqual(@as(u8, 20), fake.channel);
        try std.testing.expectEqualSlices(Callback, &.{.{ .scan = level orelse c.EZB_RADIO_RSSI_INVALID }}, calls[0..num_calls]);
    };
}

test "sleep and disable stop a split scan with a part staged or running" {
    // `running`: the terminal of the second part, null while it is staged.
    for ([_]?Radio.Event{ null, part_event(-62), part_event(-80), part_event(null) }) |running| {
        const staged = running == null;
        for ([_]enum { sleep, disable, sleep_disable }{ .sleep, .disable, .sleep_disable }) |cancel| {
            var fake: Fake = .{};
            var adapter: Adapter = undefined;
            try fixture(&adapter, &fake);
            adapter.enable();
            try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(20, 138));
            if (staged) fake.scan_error = error.Busy;
            fake.queue(.{ .energy_scan_done = -72 });
            adapter.process();
            try std.testing.expectEqual(if (staged) Adapter.Phase.scan_staged else .scan, adapter.phase);
            try std.testing.expectEqual(@as(usize, 0), num_calls);

            // A completion already queued for this part counts, but no further part starts.
            if (running) |event| fake.queue(event);
            if (cancel != .disable) adapter.sleep();
            if (cancel != .sleep) adapter.disable();
            fake.scan_error = null;
            adapter.process();
            adapter.process();

            try std.testing.expectEqual(@as(usize, 2), fake.scan_calls);
            try std.testing.expectEqual(@as(usize, 0), fake.rx_calls);
            if (cancel == .sleep) {
                try std.testing.expectEqual(.sleep, adapter.phase);
                const level: i8 = if (running) |event| switch (event) {
                    .energy_scan_done => |peak| @max(-72, peak),
                    else => -72,
                } else -72;
                try std.testing.expectEqualSlices(Callback, &.{.{ .scan = level }}, calls[0..num_calls]);
            } else {
                try std.testing.expectEqual(.disabled, adapter.phase);
                try std.testing.expectEqual(@as(usize, 0), num_calls);
            }
        }
    }
}

test "refused transmits report from process and retry Busy until the deadline" {
    for ([_]Radio.Error{ error.Busy, error.InvalidFrame, error.HardwareFault }) |failure| {
        var fake: Fake = .{ .tx_error = failure };
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        adapter.enable();
        adapter.tx_frame.channel = 11;
        adapter.tx_frame.length = 3;
        try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.transmit(&adapter.tx_frame));
        try std.testing.expectEqual(@as(usize, 0), num_calls);
        fake.time = if (failure == error.Busy) 10_000 else adapter.next_deadline().?;
        adapter.process();
        try std.testing.expectEqualSlices(Callback, &.{ .started, .{ .tx = c.EZB_ERR_MAC_CHANNEL_ACCESS_FAILURE } }, calls[0..num_calls]);
    }
}

test "disable retires staged, active, or queued TX and scans without callbacks" {
    for ([_]bool{ false, true }) |tx| {
        for (0..3) |scenario| {
            var fake: Fake = .{
                .tx_error = if (scenario == 0) error.Busy else null,
                .scan_error = if (scenario == 0) error.Busy else null,
            };
            var adapter: Adapter = undefined;
            try fixture(&adapter, &fake);
            adapter.enable();
            adapter.tx_frame.length = 3;
            adapter.tx_frame.channel = 11;
            if (tx) {
                try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.transmit(&adapter.tx_frame));
                if (scenario == 2) fake.queue(.{ .tx_done = .{ .status = .sent, .timestamp_us = null } });
            } else {
                try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(11, 1));
                if (scenario == 2) fake.queue(.{ .energy_scan_done = -90 });
            }
            adapter.sleep();
            adapter.disable();
            adapter.process();
            try std.testing.expectEqual(@as(usize, 0), num_calls);
            try std.testing.expectEqual(Adapter.Phase.disabled, adapter.phase);
            try fixture(&adapter, &fake);
            try std.testing.expectEqual(@intFromPtr(&adapter.tx_bytes), @intFromPtr(adapter.tx_frame.psdu));
        }
    }
}

test "RX reports LQI on the ESP Zigbee scale" {
    var fake: Fake = .{};
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    adapter.enable();
    const samples = [_]struct { rssi: i8, raw_lqi: u8, sdk_lqi: u8 }{
        .{ .rssi = -29, .raw_lqi = 11, .sdk_lqi = 255 },
        .{ .rssi = -30, .raw_lqi = 10, .sdk_lqi = 255 },
        .{ .rssi = -50, .raw_lqi = 10, .sdk_lqi = 153 },
        .{ .rssi = -65, .raw_lqi = 10, .sdk_lqi = 76 },
        .{ .rssi = -79, .raw_lqi = 7, .sdk_lqi = 5 },
        .{ .rssi = -80, .raw_lqi = 7, .sdk_lqi = 0 },
        .{ .rssi = -81, .raw_lqi = 7, .sdk_lqi = 0 },
    };
    for (samples) |sample| {
        fake.queue(.{ .rx = .{
            .bytes = &.{0x00},
            .fcs = .{ 0x12, 0x34 },
            .channel = 11,
            .rssi = sample.rssi,
            .lqi = sample.raw_lqi,
            .timestamp_us = null,
        } });
        adapter.process();
        try std.testing.expectEqual(sample.sdk_lqi, last_rx_lqi);
    }
}

test "transmit_done reports ACK LQI on the ESP Zigbee scale" {
    var fake: Fake = .{};
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    adapter.enable();
    try submit_tx(&adapter);

    fake.queue(.{ .tx_done = .{
        .status = .acked,
        .timestamp_us = 50,
        .ack = .{
            .bytes = &.{ 0x12, 0x00, 0x01 },
            .fcs = .{ 0x12, 0x34 },
            .channel = 12,
            .rssi = -50,
            .lqi = 10,
            .timestamp_us = 100,
        },
    } });
    adapter.process();

    try std.testing.expectEqualSlices(Callback, &.{ .started, .{ .tx = c.EZB_ERR_NONE } }, calls[0..num_calls]);
    const ack = last_ack orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(i8, -50), ack.info.rx.rssi);
    try std.testing.expectEqual(@as(u8, 153), ack.info.rx.lqi);
}

test "RX adds FCS and only overrun reports an error" {
    for ([_]usize{ 1, Radio.max_frame_len }) |size| {
        var fake: Fake = .{};
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        adapter.enable();
        const bytes: [Radio.max_frame_len]u8 = @splat(0x42);
        fake.queue(.{ .rx = .{
            .bytes = bytes[0..size],
            .fcs = .{ 0x12, 0x34 },
            .channel = 11,
            .rssi = -20,
            .lqi = 0xff,
            .timestamp_us = null,
        } });
        fake.queue(.{ .rx_error = .fcs });
        fake.queue(.{ .rx_error = .aborted });
        adapter.process();
        try std.testing.expectEqual(size + Radio.fcs_len, last_rx_length);
        try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34 }, adapter.rx_bytes[size..][0..2]);
        fake.queue(.{ .rx_error = .overrun });
        adapter.process();
        try std.testing.expectEqualSlices(Callback, &.{ .{ .rx = c.EZB_ERR_NONE }, .{ .rx = c.EZB_ERR_NO_MEM } }, calls[0..num_calls]);
        try std.testing.expectEqual(@as(u8, 0), last_rx_length);
    }
}

extern fn microzig_zigbee_test_interrupt() c_int;

test "tasklet wake signalled by a host interrupt while radio callbacks drain" {
    const owner = @import("owner.zig");
    var fake: Fake = .{};
    var state: owner.Owner = .{
        .radio = undefined,
        .alarms = undefined,
        .heap = undefined,
        .datasets = undefined,
        .aes = null,
        .entropy = undefined,
    };
    try fixture(&state.radio, &fake);
    owner.active.store(&state, .release);
    defer owner.active.store(null, .release);
    state.radio.enable();
    fake.queue(.{ .rx_error = .overrun });
    interrupt_on_rx = true;
    defer interrupt_on_rx = false;
    state.radio.process();
    try std.testing.expect(state.wake.swap(false, .acquire));
}

test "entry points admit only the operations in table 4" {
    for (std.enums.values(Adapter.Phase)) |phase| {
        var fake: Fake = .{};
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        adapter.enable();
        const idle = phase == .sleep or phase == .receive;
        adapter.phase = phase;
        try std.testing.expectEqual(if (idle) c.EZB_ERR_NONE else c.EZB_ERR_INV_STATE, adapter.receive(12));
        adapter.phase = phase;
        adapter.tx_frame.length = 3;
        adapter.tx_frame.channel = 12;
        try std.testing.expectEqual(if (idle) c.EZB_ERR_NONE else c.EZB_ERR_INV_STATE, adapter.transmit(&adapter.tx_frame));
        adapter.phase = phase;
        try std.testing.expectEqual(if (idle) c.EZB_ERR_NONE else if (phase == .disabled) c.EZB_ERR_INV_STATE else c.EZB_ERR_BUSY, adapter.energy_detect(12, 1));
        adapter.phase = phase;
        adapter.sleep();
        const slept: Adapter.Phase = if (phase == .disabled) .disabled else .sleep;
        try std.testing.expectEqual(slept, adapter.phase);
        adapter.disable();
        adapter.process();
        try std.testing.expectEqual(@as(usize, 0), num_calls);
    }
}

test "fault counts retain the reason and batch size during recovery and disable" {
    var fake: Fake = .{};
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    try std.testing.expectEqual(@as(u32, 0), adapter.fault_counts.get(.radio_timeout));
    adapter.enable();
    fake.pending_fault = true;
    fake.queue(.{ .fault = .{ .reason = .radio_timeout, .count = 3 } });
    adapter.process();
    try std.testing.expectEqual(@as(u32, 3), adapter.fault_counts.get(.radio_timeout));
    try std.testing.expectEqual(@as(u32, 3), adapter.faults);

    fake.queue(.{ .fault = .{ .reason = .producer_revocation } });
    fake.queue(.{ .fault = .{ .reason = .radio_timeout, .count = 2 } });
    adapter.disable();
    try std.testing.expectEqual(@as(u32, 5), adapter.fault_counts.get(.radio_timeout));
    try std.testing.expectEqual(@as(u32, 1), adapter.fault_counts.get(.producer_revocation));
    try std.testing.expectEqual(@as(u32, 6), adapter.faults);
}

test "faults drain the current terminal before re-enabling RX" {
    for ([_]bool{ false, true }) |tx| {
        var fake: Fake = .{};
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        fake.pending_fault = true;
        fake.queue(.{ .fault = .{ .reason = .radio_reset } });
        adapter.enable();
        adapter.sleep();
        try std.testing.expectEqual(.sleep, adapter.phase);
        adapter.process();
        try std.testing.expectEqual(.sleep, fake.phase);
        try std.testing.expectEqual(@as(u32, 1), adapter.faults);

        try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.receive(13));
        if (tx) {
            adapter.tx_frame.length = 3;
            adapter.tx_frame.channel = 13;
            try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.transmit(&adapter.tx_frame));
            fake.queue(.{ .tx_started = .{ .timestamp_us = 25, .attempt = 1 } });
        } else {
            try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(14, 1));
        }

        fake.pending_fault = true;
        fake.queue(.{ .fault = .{ .reason = .radio_reset } });
        fake.queue(if (tx) .{ .tx_done = .{ .status = .aborted, .timestamp_us = null } } else .{ .energy_scan_failed = error.Aborted });
        adapter.process();
        try std.testing.expectEqual(@as(u32, 2), adapter.faults);
        try std.testing.expectEqual(.receive, fake.phase);
        try std.testing.expectEqual(@as(u8, if (tx) 13 else 14), fake.channel);
        if (tx) {
            try std.testing.expectEqualSlices(Callback, &.{ .started, .{ .tx = c.EZB_ERR_MAC_CHANNEL_ACCESS_FAILURE } }, calls[0..num_calls]);
        } else {
            try std.testing.expectEqualSlices(Callback, &.{.{ .scan = 127 }}, calls[0..num_calls]);
        }
    }
    // A fault ends one part of a split scan. The next one starts after
    // recovery has enabled the radio, whichever event comes first.
    for ([_]bool{ false, true }) |fault_first| for ([_]bool{ false, true }) |refused| {
        var fake: Fake = .{};
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        adapter.enable();
        try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(20, 138));
        fake.queue(.{ .energy_scan_done = -72 });
        adapter.process();
        try std.testing.expectEqual(@as(usize, 2), fake.scan_calls);

        fake.pending_fault = true;
        if (fault_first) fake.queue(.{ .fault = .{ .reason = .radio_reset } });
        fake.queue(.{ .energy_scan_failed = error.Aborted });
        if (!fault_first) fake.queue(.{ .fault = .{ .reason = .radio_reset } });
        if (refused) fake.scan_error = error.InvalidState;
        adapter.process();
        try std.testing.expectEqual(@as(u32, 1), adapter.faults);
        try std.testing.expectEqual(@as(usize, 3), fake.scan_calls);
        if (!refused) {
            try std.testing.expectEqual(@as(usize, 0), num_calls);
            try std.testing.expectEqual(.energy_scan, fake.phase);
            try std.testing.expectEqual(@as(u32, 6_930), fake.scan_us);
            fake.queue(.{ .energy_scan_done = -91 });
            adapter.process();
        }
        try std.testing.expectEqual(.receive, adapter.phase);
        try std.testing.expectEqualSlices(Callback, &.{.{ .scan = -72 }}, calls[0..num_calls]);
    };
}

test "a staged operation canceled by sleep emits one terminal from process" {
    for ([_]bool{ false, true }) |tx| {
        var fake: Fake = .{ .tx_error = error.Busy, .scan_error = error.Busy };
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        adapter.enable();
        if (tx) {
            adapter.tx_frame.length = 3;
            adapter.tx_frame.channel = 12;
            try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.transmit(&adapter.tx_frame));
        } else {
            try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(12, 1));
        }

        adapter.sleep();
        try std.testing.expectEqual(@as(usize, 0), num_calls);
        adapter.process();
        adapter.process();
        try std.testing.expectEqual(.sleep, adapter.phase);
        if (tx) {
            try std.testing.expectEqualSlices(Callback, &.{ .started, .{ .tx = c.EZB_ERR_MAC_CHANNEL_ACCESS_FAILURE } }, calls[0..num_calls]);
        } else {
            try std.testing.expectEqualSlices(Callback, &.{.{ .scan = 127 }}, calls[0..num_calls]);
        }
    }
}

test "staged phases deliver RX before pumping the pending operation" {
    for ([_]bool{ false, true }) |tx| {
        var fake: Fake = .{ .tx_error = error.Busy, .scan_error = error.Busy };
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        adapter.enable();
        if (tx) {
            try submit_tx(&adapter);
        } else {
            try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(12, 1));
        }

        const staged: Adapter.Phase = if (tx) .tx_staged else .scan_staged;
        try std.testing.expectEqual(staged, adapter.phase);
        observe_rx = &adapter;
        defer observe_rx = null;
        rx_phase = null;
        fake.queue(.{ .rx = .{
            .bytes = &.{0x42},
            .fcs = .{ 0x12, 0x34 },
            .channel = 12,
            .rssi = -40,
            .lqi = 0xff,
            .timestamp_us = 15,
        } });
        fake.tx_error = null;
        fake.scan_error = null;
        adapter.process();
        try std.testing.expectEqual(@as(?Adapter.Phase, staged), rx_phase);
        try std.testing.expectEqualSlices(Callback, &.{.{ .rx = c.EZB_ERR_NONE }}, calls[0..num_calls]);
        try std.testing.expectEqual(staged, adapter.phase);
        fake.time = 1_000;
        adapter.process();
        try std.testing.expectEqual(if (tx) Adapter.Phase.tx else .scan, adapter.phase);
        try std.testing.expectEqual(if (tx) Radio.State.transmit else .energy_scan, fake.phase);
    }
}

test "fault recovery enables the radio before pumping a staged operation" {
    for ([_]bool{ false, true }) |tx| {
        var fake: Fake = .{ .tx_error = error.Busy, .scan_error = error.Busy };
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        adapter.enable();
        if (tx) {
            try submit_tx(&adapter);
        } else {
            try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(12, 1));
        }

        try std.testing.expectEqual(if (tx) Adapter.Phase.tx_staged else .scan_staged, adapter.phase);
        fake.pending_fault = true;
        fake.queue(.{ .fault = .{ .reason = .radio_reset } });
        fake.tx_error = null;
        fake.scan_error = null;
        adapter.process();
        try std.testing.expectEqual(@as(u32, 1), adapter.faults);
        try std.testing.expectEqual(@as(usize, 0), num_calls);
        try std.testing.expectEqual(.sleep, fake.phase);
        try std.testing.expectEqual(@as(?u64, 1_000), adapter.next_deadline());
        fake.time = 1_000;
        adapter.process();
        try std.testing.expectEqual(if (tx) Adapter.Phase.tx else .scan, adapter.phase);
        try std.testing.expectEqual(if (tx) Radio.State.transmit else .energy_scan, fake.phase);
    }
}

test "process only retries a Busy scan when its retry is due" {
    var fake: Fake = .{ .scan_error = error.Busy, .time = 50 };
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    adapter.enable();
    try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(20, 1));
    try std.testing.expectEqual(@as(usize, 1), fake.scan_calls);

    const retry_at = 1_050;
    try std.testing.expectEqual(@as(?u64, retry_at), adapter.next_deadline());
    for ([_]u64{ 50, 200, retry_at - 1 }) |now| {
        fake.time = now;
        adapter.process();
    }
    try std.testing.expectEqual(@as(usize, 1), fake.scan_calls);
    try std.testing.expectEqual(@as(?u64, retry_at), adapter.next_deadline());

    fake.time = retry_at;
    adapter.process();
    try std.testing.expectEqual(@as(usize, 2), fake.scan_calls);
    try std.testing.expectEqual(@as(?u64, retry_at + 1_000), adapter.next_deadline());
    try std.testing.expectEqual(@as(usize, 0), num_calls);
}

test "a busy scan retries before the deadline and fails at the deadline" {
    var fake: Fake = .{ .scan_error = error.Busy, .time = 50 };
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    adapter.enable();
    try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(20, 1));
    try std.testing.expectEqual(@as(?u64, 1_050), adapter.next_deadline());

    fake.time = 10_049;
    adapter.process();
    try std.testing.expectEqual(.scan_staged, adapter.phase);
    try std.testing.expectEqual(@as(usize, 2), fake.scan_calls);
    try std.testing.expectEqual(@as(usize, 0), num_calls);
    try std.testing.expectEqual(@as(?u64, 10_050), adapter.next_deadline());

    fake.time += 1;
    fake.scan_error = null;
    adapter.process();
    adapter.process();
    try std.testing.expectEqual(@as(usize, 2), fake.scan_calls);
    try std.testing.expectEqual(.receive, adapter.phase);
    try std.testing.expectEqualSlices(Callback, &.{.{ .scan = c.EZB_RADIO_RSSI_INVALID }}, calls[0..num_calls]);
    try std.testing.expectEqual(@as(usize, 0), fake.rx_calls);
    try std.testing.expectEqual(@as(?u64, 11_049), adapter.next_deadline());

    fake.time = 11_049;
    adapter.process();
    try std.testing.expectEqual(@as(usize, 1), fake.rx_calls);
    try std.testing.expectEqual(@as(u8, 20), fake.channel);
    try std.testing.expectEqual(null, adapter.next_deadline());
}

test "staged operations can gain admission at a retry deadline with no radio event" {
    for ([_]bool{ false, true }) |tx| {
        var fake: Fake = .{ .tx_error = error.Busy, .scan_error = error.Busy, .time = 50 };
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        adapter.enable();
        if (tx) {
            try submit_tx(&adapter);
        } else {
            try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(20, 1));
        }
        try std.testing.expectEqual(@as(?u64, 1_050), adapter.next_deadline());
        fake.time = adapter.next_deadline().?;
        fake.tx_error = null;
        fake.scan_error = null;
        adapter.process();
        try std.testing.expectEqual(if (tx) Adapter.Phase.tx else .scan, adapter.phase);
        try std.testing.expectEqual(null, adapter.next_deadline());
        try std.testing.expectEqual(@as(usize, 0), num_calls);
    }
}

test "a non-Busy scan refusal reports invalid RSSI immediately from process" {
    var fake: Fake = .{ .scan_error = error.InvalidArgument, .time = 50 };
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    adapter.enable();
    try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.energy_detect(20, 1));
    try std.testing.expectEqual(@as(?u64, 50), adapter.next_deadline());
    try std.testing.expectEqual(@as(usize, 0), num_calls);

    fake.scan_error = null;
    adapter.process();
    adapter.process();
    try std.testing.expectEqual(@as(usize, 1), fake.scan_calls);
    try std.testing.expectEqual(.receive, adapter.phase);
    try std.testing.expectEqual(@as(u8, 20), fake.channel);
    try std.testing.expectEqualSlices(Callback, &.{.{ .scan = c.EZB_RADIO_RSSI_INVALID }}, calls[0..num_calls]);
}

test "enable applies the IDF default TX power and restores it after a radio fault" {
    var fake: Fake = .{};
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    try std.testing.expectEqual(null, fake.power);

    adapter.enable();
    try std.testing.expectEqual(@as(?i8, 20), fake.power);

    fake.pending_fault = true;
    fake.queue(.{ .fault = .{ .reason = .radio_reset } });
    adapter.process();
    try std.testing.expectEqual(@as(?i8, 20), fake.power);
}

extern fn microzig_zigbee_test_catch_fatal(*const fn () callconv(.c) void) c_int;
extern fn microzig_zigbee_test_fatal() noreturn;

var power_test_adapter: ?*Adapter = null;

fn catch_power_test_fatal(adapter: *Adapter, comptime action: fn (*Adapter) void) c_int {
    power_test_adapter = adapter;
    defer power_test_adapter = null;
    return microzig_zigbee_test_catch_fatal(struct {
        fn run() callconv(.c) void {
            action(power_test_adapter.?);
        }
    }.run);
}

fn power_test_fatal(_: @import("radio.zig").FatalReason, _: @import("radio.zig").FaultKinds) noreturn {
    microzig_zigbee_test_fatal();
}

test "a rejected default TX power preserves the configured setting on initial enable" {
    var fake: Fake = .{ .configured_power = 4, .reject_high_power = true };
    var adapter: Adapter = undefined;
    try adapter.init(fake.radio(), power_test_fatal, @splat(0));

    try std.testing.expectEqual(@as(c_int, 0), catch_power_test_fatal(&adapter, Adapter.enable));
    try std.testing.expectEqual(.sleep, fake.phase);
    try std.testing.expectEqual(@as(i8, 4), fake.radio().get_tx_power());
}

test "a rejected default TX power preserves the configured setting on re-enable" {
    var fake: Fake = .{ .configured_power = 4 };
    var adapter: Adapter = undefined;
    try adapter.init(fake.radio(), power_test_fatal, @splat(0));
    adapter.enable();
    adapter.disable();
    fake.reject_high_power = true;

    try std.testing.expectEqual(@as(c_int, 0), catch_power_test_fatal(&adapter, Adapter.enable));
    try std.testing.expectEqual(.sleep, fake.phase);
    try std.testing.expectEqual(@as(i8, 4), fake.radio().get_tx_power());
}

test "a rejected default TX power preserves the configured setting on enable deferred by a fault" {
    var fake: Fake = .{ .configured_power = 4, .reject_high_power = true, .pending_fault = true };
    var adapter: Adapter = undefined;
    try adapter.init(fake.radio(), power_test_fatal, @splat(0));
    fake.queue(.{ .fault = .{ .reason = .radio_reset } });
    adapter.enable();
    try std.testing.expectEqual(.disabled, fake.phase);

    try std.testing.expectEqual(@as(c_int, 0), catch_power_test_fatal(&adapter, Adapter.process));
    try std.testing.expectEqual(.sleep, fake.phase);
    try std.testing.expectEqual(@as(i8, 4), fake.radio().get_tx_power());
}

test "a rejected default TX power preserves the configured setting on fault recovery" {
    var fake: Fake = .{ .configured_power = 4 };
    var adapter: Adapter = undefined;
    try adapter.init(fake.radio(), power_test_fatal, @splat(0));
    adapter.enable();
    try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.receive(15));
    fake.reject_high_power = true;
    fake.pending_fault = true;
    fake.queue(.{ .fault = .{ .reason = .radio_reset } });

    try std.testing.expectEqual(@as(c_int, 0), catch_power_test_fatal(&adapter, Adapter.process));
    try std.testing.expectEqual(.receive, fake.phase);
    try std.testing.expectEqual(@as(u8, 15), fake.channel);
    try std.testing.expectEqual(@as(i8, 4), fake.radio().get_tx_power());
}

test "a rejected application TX power still fails on replay" {
    var fake: Fake = .{ .reject_high_power = true };
    var adapter: Adapter = undefined;
    try adapter.init(fake.radio(), power_test_fatal, @splat(0));
    adapter.set_power(20);

    try std.testing.expectEqual(@as(c_int, 1), catch_power_test_fatal(&adapter, Adapter.enable));
    try std.testing.expectEqual(.disabled, fake.phase);
}

test "application TX power overrides the enabled default and survives re-enable and recovery" {
    var fake: Fake = .{};
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    adapter.enable();
    const startup_power = fake.radio().get_tx_power();

    adapter.set_power(9);
    try std.testing.expectEqual(@as(?i8, 9), fake.power);
    adapter.disable();
    try std.testing.expectEqual(null, fake.power);
    adapter.enable();
    try std.testing.expectEqual(@as(?i8, 9), fake.power);

    fake.pending_fault = true;
    fake.queue(.{ .fault = .{ .reason = .radio_reset } });
    adapter.process();
    try std.testing.expectEqual(@as(?i8, 9), fake.power);
    try std.testing.expectEqual(@as(i8, 20), startup_power);
}

test "platform TX power getter reports the radio setting after a queued or clamped set" {
    const owner = @import("owner.zig");
    var fake: Fake = .{};
    var state: owner.Owner = .{
        .radio = undefined,
        .alarms = undefined,
        .heap = undefined,
        .datasets = undefined,
        .aes = null,
        .entropy = undefined,
    };
    try fixture(&state.radio, &fake);
    owner.active.store(&state, .release);
    defer owner.active.store(null, .release);

    var applied: i8 = undefined;
    c.ezb_plat_radio_set_tx_power(9);
    c.ezb_plat_radio_get_tx_power(&applied);
    try std.testing.expectEqual(@as(i8, 0), applied);
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_radio_enable());
    c.ezb_plat_radio_get_tx_power(&applied);
    try std.testing.expectEqual(@as(i8, 9), applied);

    c.ezb_plat_radio_set_tx_power(30);
    c.ezb_plat_radio_get_tx_power(&applied);
    try std.testing.expectEqual(@as(i8, 20), applied);
}

test "radio setters update the shadow in every phase and apply when enabled" {
    const address: Radio.Address = .{ .short = 0x1234 };
    const extended: [8]u8 = .{ 0x83, 1, 2, 3, 4, 5, 6, 7 };
    for (std.enums.values(Adapter.Phase)) |phase| {
        var fake: Fake = .{};
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        if (phase != .disabled) adapter.enable();
        adapter.phase = phase;
        adapter.set_pan(0x5678);
        adapter.set_short(address.short);
        adapter.set_extended(extended);
        adapter.set_power(-5);
        adapter.set_src(true);
        try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.add_src(address));
        try std.testing.expectEqual(@as(?u16, 0x5678), adapter.shadow.pan);
        try std.testing.expectEqual(@as(?u16, address.short), adapter.shadow.short);
        try std.testing.expectEqual(@as(?[8]u8, extended), adapter.shadow.extended);
        try std.testing.expectEqual(@as(?i8, -5), adapter.shadow.power);
        try std.testing.expect(adapter.shadow.src_enabled);
        try std.testing.expectEqual(@as(?Radio.Address, address), adapter.shadow.entries[0]);

        if (phase == .disabled) {
            try std.testing.expectEqual(null, fake.pan);
            try std.testing.expectEqual(null, fake.short);
            try std.testing.expectEqual(null, fake.extended);
            try std.testing.expectEqual(null, fake.power);
            try std.testing.expectEqual(null, fake.src_enabled);
            try std.testing.expectEqual(null, fake.src_entries[0]);
            adapter.enable();
        }
        try std.testing.expectEqual(adapter.shadow.pan, fake.pan);
        try std.testing.expectEqual(adapter.shadow.short, fake.short);
        try std.testing.expectEqual(adapter.shadow.extended, fake.extended);
        try std.testing.expectEqual(adapter.shadow.power, fake.power);
        try std.testing.expectEqual(@as(?bool, true), fake.src_enabled);
        try std.testing.expectEqual(@as(?Radio.Address, address), fake.src_entries[0]);
        adapter.clear_src(.short);
        try std.testing.expectEqual(null, adapter.shadow.entries[0]);
        try std.testing.expectEqual(null, fake.src_entries[0]);
    }
}

test "source matching maps NoSpace and NotFound and preserves the shadow on refusal" {
    const first: Radio.Address = .{ .short = 1 };
    const second: Radio.Address = .{ .short = 2 };
    var fake: Fake = .{ .src_capacity = 1 };
    var adapter: Adapter = undefined;
    try fixture(&adapter, &fake);
    adapter.enable();
    try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.add_src(first));
    try std.testing.expectEqual(c.EZB_ERR_NO_MEM, adapter.add_src(second));
    try std.testing.expectEqual(null, adapter.shadow.entries[1]);
    try std.testing.expectEqual(c.EZB_ERR_NOT_FOUND, adapter.remove_src(second));

    // Remove it underneath the adapter to exercise the radio's NotFound path.
    try fake.radio().remove_src_match(first);
    try std.testing.expectEqual(c.EZB_ERR_NOT_FOUND, adapter.remove_src(first));
    try std.testing.expectEqual(@as(?Radio.Address, first), adapter.shadow.entries[0]);
}

test "source-match replay overflow recovers on remove, clear, set and add" {
    const first: Radio.Address = .{ .short = 1 };
    const second: Radio.Address = .{ .extended = @splat(2) };
    const third: Radio.Address = .{ .short = 3 };
    for (std.enums.values(enum { remove_present, remove_missing, clear, enable_match, disable_match, add, add_duplicate })) |action| {
        var fake: Fake = .{};
        var adapter: Adapter = undefined;
        try fixture(&adapter, &fake);
        adapter.enable();
        try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.add_src(first));
        try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.add_src(second));
        adapter.set_src(true);

        fake.src_capacity = 1;
        fake.pending_fault = true;
        fake.queue(.{ .fault = .{ .reason = .radio_reset } });
        adapter.process();
        adapter.set_src(true);
        try std.testing.expectEqual(c.EZB_ERR_NO_MEM, adapter.add_src(third));
        try std.testing.expect(adapter.shadow.incomplete);
        try std.testing.expect(adapter.shadow.src_enabled);
        try std.testing.expectEqual(@as(?bool, false), fake.src_enabled);
        try std.testing.expectEqual([3]?Radio.Address{ first, null, null }, fake.src_entries);
        try std.testing.expectEqual([3]?Radio.Address{ first, second, null }, adapter.shadow.entries[0..3].*);

        const expected: [3]?Radio.Address = switch (action) {
            .remove_present => entries: {
                try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.remove_src(first));
                break :entries .{ second, null, null };
            },
            .remove_missing => entries: {
                try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.remove_src(second));
                break :entries .{ first, null, null };
            },
            .clear => entries: {
                adapter.clear_src(.short);
                break :entries .{ second, null, null };
            },
            .enable_match, .disable_match => entries: {
                fake.src_capacity = 2;
                adapter.set_src(action == .enable_match);
                break :entries .{ first, second, null };
            },
            .add => entries: {
                fake.src_capacity = 3;
                try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.add_src(third));
                break :entries .{ first, second, third };
            },
            .add_duplicate => entries: {
                fake.src_capacity = 2;
                try std.testing.expectEqual(c.EZB_ERR_NONE, adapter.add_src(second));
                break :entries .{ first, second, null };
            },
        };
        try std.testing.expect(!adapter.shadow.incomplete);
        try std.testing.expectEqual(@as(?bool, action != .disable_match), fake.src_enabled);
        try std.testing.expectEqual(expected, fake.src_entries);
    }
}
