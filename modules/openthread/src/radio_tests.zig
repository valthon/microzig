const std = @import("std");
const c = @import("c");
const plat = @import("radio.zig");
const abi = @import("radio_frame.zig");
const owner = @import("owner.zig");
const Radio = @import("microzig").drivers.base.IEEE802154_Radio;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;
const expect_bytes = std.testing.expectEqualSlices;

const Test = struct {
    adapter: plat.Adapter = undefined,
    radio: Script = .{},
    reports: [16]Report = undefined,
    count: usize = 0,
    tx_done_action: ?*const fn (*Test) void = null,
    rx_done_action: ?*const fn (*Test) void = null,
    key_stores: usize = 0,
    store_advance_us: u64 = 0,
    store_fails: bool = false,

    fn instance(self: *Test) *c.otInstance {
        return @ptrCast(self);
    }

    fn init(self: *Test) !void {
        try self.adapter.init(.{ .ptr = &self.radio, .vtable = &Script.vtable }, fatal);
    }

    fn process(self: *Test) void {
        self.adapter.process(self.instance());
    }

    fn tx_frame(self: *Test) *abi.Frame {
        const frame = plat.otPlatRadioGetTransmitBuffer(self.instance());
        frame.psdu[0..6].* = .{ 0x01, 0x00, 0x45, 0xfa, 0xf0, 0x0d };
        frame.length = 6;
        frame.channel = 19;
        frame.info.tx = .{ .max_frame_retries = 3, .max_csma_backoffs = 4, .flags = .{ .csma_ca_enabled = true } };
        return frame;
    }

    fn report(self: *Test, value: Report) void {
        self.reports[self.count] = value;
        self.count += 1;
    }

    fn fatal(cause: plat.FatalCause) noreturn {
        microzig_test_fatal(@as(c_int, @backingInt(cause)) + 1);
    }
};

export fn microzig_radio_test_owner_from(instance: *c.otInstance) *anyopaque {
    return &test_owner(instance).adapter;
}

export fn microzig_radio_test_owner_frame_counter(_: *c.otInstance) u32 {
    return 0;
}

export fn microzig_radio_test_owner_store(instance: *c.otInstance) void {
    const self = test_owner(instance);
    if (self.store_fails) {
        self.adapter.fail(.store);
    }
    self.key_stores += 1;
    self.radio.tick += self.store_advance_us;
    self.radio.raised_at_store = self.radio.raised;
    self.radio.stored_before_key_install = true;
}

fn test_owner(instance: *c.otInstance) *Test {
    return @ptrCast(@alignCast(instance));
}

const Report = union(enum) {
    rx: struct { err: c.otError, frame: ?Copied },
    started: u64,
    tx: struct { err: c.otError, timestamp: u64, ack: ?Copied },
    scan: i8,
};

const Copied = struct {
    bytes: [Radio.max_psdu_len]u8 = undefined,
    len: u16,
    channel: u8,
    info: abi.RxInfo,

    fn from(frame: *const abi.Frame) Copied {
        var copy: Copied = .{ .len = frame.length, .channel = frame.channel, .info = frame.info.rx };
        @memcpy(copy.bytes[0..copy.len], frame.psdu[0..copy.len]);
        return copy;
    }
};

export fn otPlatRadioReceiveDone(instance: *c.otInstance, frame: ?*abi.Frame, err: c.otError) void {
    const self = test_owner(instance);
    self.report(.{ .rx = .{ .err = err, .frame = if (frame) |value| Copied.from(value) else null } });
    if (frame) |value| value.psdu[0] ^= 0xff;
    if (self.rx_done_action) |call| call(self);
}

export fn otPlatRadioTxStarted(instance: *c.otInstance, frame: *abi.Frame) void {
    test_owner(instance).report(.{ .started = frame.info.tx.timestamp });
}

export fn otPlatRadioTxDone(instance: *c.otInstance, frame: *abi.Frame, ack: ?*abi.Frame, err: c.otError) void {
    const self = test_owner(instance);
    self.report(.{ .tx = .{ .err = err, .timestamp = frame.info.tx.timestamp, .ack = if (ack) |value| Copied.from(value) else null } });
    if (self.tx_done_action) |call| call(self);
}

export fn otPlatRadioEnergyScanDone(instance: *c.otInstance, peak: i8) void {
    test_owner(instance).report(.{ .scan = peak });
}

const Script = struct {
    caps: Radio.Capabilities = .{
        .ack_timeout = true,
        .transmit_retries = true,
        .csma_backoff = true,
        .sleep_to_tx = true,
        .rx_on_when_idle = true,
        .enhanced_ack = true,
        .src_match = true,
        .transmit_security = true,
        .transmit_timing = true,
        .receive_timing = true,
        .receive_after_transmit = true,
        .energy_scan = true,
        .alternate_short_address = true,
    },
    tick: u64 = 100,
    time_step: u64 = 0,
    enabled: bool = false,
    idle_rx: bool = true,
    idle_result: Radio.Error!void = {},
    channel: u8 = 0,
    response_until: ?u64 = null,
    receive_calls: usize = 0,
    receive_at_calls: usize = 0,
    transmit_calls: usize = 0,
    idle_policy_calls: usize = 0,
    disable_calls: usize = 0,
    enable_calls: usize = 0,
    filter_calls: usize = 0,
    accept_unaddressed: bool = false,
    filter_at_enable: bool = false,
    rssi_busy: u16 = 0,
    rssi_invalid_state: u16 = 0,
    rssi_calls: usize = 0,
    fault_on_empty_poll: bool = false,
    fault: ?Radio.Fault = null,
    notify: ?Radio.Notify = null,
    events: []const Radio.Event = &.{},
    tx_result: Radio.Error!void = {},
    tx_request: ?Radio.TxRequest = null,
    tx_idle_before_submit: Radio.State = .disabled,
    tx_channel_before_submit: u8 = 0,
    missed_tx: bool = false,
    tx_bytes: [Radio.max_frame_len]u8 = undefined,
    scan_result: Radio.Error!void = {},
    scan_duration: u32 = 0,
    rx_result: Radio.Error!void = {},
    window: ?Window = null,
    window_result: Radio.Error!void = {},
    pan_id: u16 = 0,
    short: u16 = 0,
    extended: [8]u8 = @splat(0),
    alternate: ?u16 = null,
    fault_on_alternate: bool = false,
    fault_on_power: bool = false,
    promiscuous: bool = false,
    power: i8 = 0,
    threshold: i8 = -70,
    src_enabled: bool = false,
    sources: [8]Radio.Address = undefined,
    source_count: usize = 0,
    source_limit: usize = 8,
    csl: ?Radio.Csl = null,
    csl_sample: u64 = 0,
    uncertainty_10us: u8 = 2,
    lateness_us: u16 = 0,
    probing: ?Radio.Peer = null,
    metrics: Radio.LinkMetrics = .{ .lqi = false, .link_margin = false, .rssi = false },
    probing_result: Radio.Error!void = {},
    keys: ?Radio.MacKeys = null,
    raised: u32 = 0,
    last_raise: u32 = 0,
    raised_at_store: u32 = 0,
    key_result: Radio.Error!void = {},
    stored_before_key_install: bool = false,
    saw_store_at_key_install: bool = false,
    raised_at_key_install: u32 = 0,

    const Window = struct { channel: u8, start: u64, duration: u32 };

    fn get(ptr: *anyopaque) *Script {
        return @ptrCast(@alignCast(ptr));
    }

    fn inject_fault(self: *Script, count: u32) void {
        self.enabled = false;
        self.accept_unaddressed = false;
        self.window = null;
        self.response_until = null;
        self.fault = .{ .reason = .radio_reset, .count = count };
        self.signal();
    }

    fn queue(self: *Script, events: []const Radio.Event) void {
        if (self.enabled and self.tx_request != null) {
            const tx = self.tx_request.?;
            for (events) |event| {
                if (event != .tx_done or event.tx_done.status == .aborted) continue;
                self.idle_rx = tx.receive_after;
                self.channel = tx.channel;
                if (event.tx_done.ack) |ack| {
                    if (ack.acked_with_frame_pending and tx.bytes[0] & 7 == 3) {
                        self.response_until = self.tick + 100_000;
                    }
                }
            }
        }
        self.events = events;
        self.signal();
    }

    fn signal(self: *Script) void {
        if (self.notify) |handler| handler.call(handler.context);
    }

    fn capabilities(ptr: *anyopaque) Radio.Capabilities {
        return get(ptr).caps;
    }

    fn now_us(ptr: *anyopaque) u64 {
        const self = get(ptr);
        defer self.tick += self.time_step;
        return self.tick;
    }

    fn state(ptr: *anyopaque) Radio.State {
        const self = get(ptr);
        if (!self.enabled) return .disabled;
        if (self.idle_rx or self.tick < (self.response_until orelse 0)) return .receive;
        return .sleep;
    }

    fn sensitivity(_: *anyopaque) i8 {
        return -99;
    }

    fn enable(ptr: *anyopaque) Radio.Error!void {
        const self = get(ptr);
        self.enabled = true;
        self.enable_calls += 1;
        self.filter_at_enable = self.accept_unaddressed;
    }

    fn disable(ptr: *anyopaque) Radio.Error!void {
        const self = get(ptr);
        self.disable_calls += 1;
        if (self.fault != null) return error.InvalidState;
        self.enabled = false;
        self.window = null;
        self.response_until = null;
    }

    fn hard_sleep(_: *anyopaque) Radio.Error!void {
        @panic("OpenThread sleep must let hardware finish");
    }

    fn idle_policy(ptr: *anyopaque, enabled: bool) Radio.Error!void {
        const self = get(ptr);
        if (!self.enabled) return error.Aborted;
        self.idle_policy_calls += 1;
        try self.idle_result;
        self.idle_rx = enabled;
    }

    fn receive(ptr: *anyopaque, channel: u8) Radio.Error!void {
        const self = get(ptr);
        self.receive_calls += 1;
        if (!self.enabled) return error.Aborted;
        try self.rx_result;
        self.channel = channel;
    }

    fn receive_at(ptr: *anyopaque, channel: u8, start: u64, duration: u32) Radio.Error!void {
        const self = get(ptr);
        if (!self.enabled) return error.Aborted;
        try self.window_result;
        self.receive_at_calls += 1;
        self.window = if (duration == 0) null else .{ .channel = channel, .start = start, .duration = duration };
    }

    fn transmit(ptr: *anyopaque, request: *const Radio.TxRequest) Radio.Error!void {
        const self = get(ptr);
        self.transmit_calls += 1;
        if (!self.enabled) return error.Aborted;
        try self.tx_result;
        self.tx_idle_before_submit = state(ptr);
        self.tx_channel_before_submit = self.channel;
        self.tx_request = request.*;
        @memcpy(self.tx_bytes[0..request.bytes.len], request.bytes);
        self.tx_request.?.bytes = self.tx_bytes[0..request.bytes.len];
        if (request.tx_at_us) |when| {
            if (when <= self.tick) {
                self.missed_tx = true;
                self.idle_rx = request.receive_after;
                self.channel = request.channel;
                self.signal();
            }
        }
    }

    fn scan(ptr: *anyopaque, _: u8, duration: u32) Radio.Error!void {
        const self = get(ptr);
        if (!self.enabled) return error.Aborted;
        try self.scan_result;
        self.scan_duration = duration;
    }

    fn rssi(ptr: *anyopaque) Radio.Error!i8 {
        const self = get(ptr);
        self.rssi_calls += 1;
        if (self.rssi_invalid_state != 0) {
            self.rssi_invalid_state -= 1;
            return error.InvalidState;
        }
        if (!self.enabled) return error.Aborted;
        if (self.rssi_busy != 0) {
            self.rssi_busy -= 1;
            return error.Busy;
        }
        return -@as(i8, @intCast(self.channel));
    }

    fn poll(ptr: *anyopaque, _: Radio.PollMode) ?Radio.Event {
        const self = get(ptr);
        if (self.fault) |fault| {
            self.fault = null;
            return .{ .fault = fault };
        }
        if (self.events.len == 0) {
            if (self.fault_on_empty_poll) {
                self.fault_on_empty_poll = false;
                self.inject_fault(1);
            }
            if (!self.missed_tx) return null;
            self.missed_tx = false;
            return .{ .tx_done = .{ .status = .missed, .timestamp_us = null } };
        }
        const event = self.events[0];
        self.events = self.events[1..];
        return event;
    }

    fn fault_pending(ptr: *anyopaque) Radio.FaultPending {
        const fault = get(ptr).fault orelse return .{};
        return .{ .pending = true, .reason = fault.reason, .count = fault.count };
    }

    fn set_notify(ptr: *anyopaque, handler: ?Radio.Notify) void {
        get(ptr).notify = handler;
    }

    fn set_pan(ptr: *anyopaque, value: u16) void {
        const self = get(ptr);
        if (self.fault == null) self.pan_id = value;
    }

    fn set_short(ptr: *anyopaque, value: u16) void {
        const self = get(ptr);
        if (self.fault == null) self.short = value;
    }

    fn set_extended(ptr: *anyopaque, value: [8]u8) void {
        const self = get(ptr);
        if (self.fault == null) self.extended = value;
    }

    fn set_alternate(ptr: *anyopaque, value: ?u16) void {
        const self = get(ptr);
        // The vtable setter is void. The driver leaves the setting unchanged on fault.
        check(self.fault == null);
        if (self.fault_on_alternate) {
            self.fault_on_alternate = false;
            self.inject_fault(1);
            return;
        }
        self.alternate = value;
    }

    fn unused_coordinator(_: *anyopaque, _: bool) void {
        @panic("Thread uses its own address filter");
    }

    fn configure_filter(ptr: *anyopaque, enabled: bool) void {
        const self = get(ptr);
        self.filter_calls += 1;
        self.accept_unaddressed = enabled;
    }

    fn set_promiscuous(ptr: *anyopaque, value: bool) void {
        const self = get(ptr);
        if (self.fault == null) self.promiscuous = value;
    }

    fn get_promiscuous(ptr: *anyopaque) bool {
        return get(ptr).promiscuous;
    }

    fn set_power(ptr: *anyopaque, value: i8) Radio.Error!void {
        const self = get(ptr);
        if (self.fault_on_power) {
            self.fault_on_power = false;
            self.inject_fault(1);
            return error.InvalidState;
        }
        if (value > 8) return error.InvalidArgument;
        self.power = value;
    }

    fn get_power(ptr: *anyopaque) i8 {
        return get(ptr).power;
    }

    fn set_threshold(ptr: *anyopaque, value: i8) Radio.Error!void {
        const self = get(ptr);
        if (value > 0) return error.InvalidArgument;
        self.threshold = value;
    }

    fn get_threshold(ptr: *anyopaque) Radio.Error!i8 {
        return get(ptr).threshold;
    }

    fn src_enable(ptr: *anyopaque, enabled: bool) void {
        const self = get(ptr);
        if (self.fault == null) self.src_enabled = enabled;
    }

    fn src_add(ptr: *anyopaque, address: Radio.Address) Radio.Error!void {
        const self = get(ptr);
        if (self.fault != null) return error.Aborted;
        for (self.sources[0..self.source_count]) |entry| {
            if (std.meta.eql(entry, address)) return;
        }
        if (self.source_count == self.source_limit) return error.NoSpace;
        self.sources[self.source_count] = address;
        self.source_count += 1;
    }

    fn src_remove(ptr: *anyopaque, address: Radio.Address) Radio.Error!void {
        const self = get(ptr);
        if (self.fault != null) return error.InvalidState;
        for (self.sources[0..self.source_count], 0..) |entry, i| {
            if (std.meta.eql(entry, address)) {
                self.source_count -= 1;
                self.sources[i] = self.sources[self.source_count];
                return;
            }
        }
        return error.NotFound;
    }

    fn src_clear(ptr: *anyopaque, kind: Radio.AddressKind) void {
        const self = get(ptr);
        if (self.fault != null) return;
        var i: usize = 0;
        while (i < self.source_count) {
            if (self.sources[i] == kind) {
                self.source_count -= 1;
                self.sources[i] = self.sources[self.source_count];
            } else i += 1;
        }
    }

    fn set_keys(ptr: *anyopaque, keys: *const Radio.MacKeys) Radio.Error!void {
        const self = get(ptr);
        try self.key_result;
        self.keys = keys.*;
        self.raised_at_key_install = self.raised;
        self.saw_store_at_key_install = self.stored_before_key_install;
        self.stored_before_key_install = false;
    }

    fn raise(ptr: *anyopaque, counter: u32) void {
        const self = get(ptr);
        self.raised = @max(self.raised, counter);
        self.last_raise = counter;
    }

    fn set_csl(ptr: *anyopaque, csl: ?Radio.Csl) Radio.Error!void {
        get(ptr).csl = csl;
    }

    fn sample(ptr: *anyopaque, time: u64) void {
        get(ptr).csl_sample = time;
    }

    fn accuracy(ptr: *anyopaque) Radio.ClockAccuracy {
        return .{ .ppm = 40, .uncertainty_10us = get(ptr).uncertainty_10us };
    }

    fn lateness(ptr: *anyopaque) u16 {
        return get(ptr).lateness_us;
    }

    fn probing_set(ptr: *anyopaque, peer: Radio.Peer, metrics: Radio.LinkMetrics) Radio.Error!void {
        const self = get(ptr);
        try self.probing_result;
        self.probing = peer;
        self.metrics = metrics;
    }

    const vtable: Radio.VTable = .{
        .capabilities = capabilities,
        .now_us = now_us,
        .state = state,
        .receive_sensitivity = sensitivity,
        .enable = enable,
        .disable = disable,
        .sleep = hard_sleep,
        .receive = receive,
        .receive_at = receive_at,
        .transmit = transmit,
        .energy_scan = scan,
        .rssi = rssi,
        .poll = poll,
        .fault_pending = fault_pending,
        .set_notify = set_notify,
        .set_pan_id = set_pan,
        .set_short_address = set_short,
        .set_extended_address = set_extended,
        .set_accept_unaddressed = configure_filter,
        .set_pan_coordinator = unused_coordinator,
        .set_promiscuous = set_promiscuous,
        .get_promiscuous = get_promiscuous,
        .set_rx_on_when_idle = idle_policy,
        .set_tx_power = set_power,
        .get_tx_power = get_power,
        .set_cca_threshold = set_threshold,
        .get_cca_threshold = get_threshold,
        .set_src_match_enabled = src_enable,
        .add_src_match = src_add,
        .remove_src_match = src_remove,
        .clear_src_match = src_clear,
        .set_mac_keys = set_keys,
        .raise_frame_counter = raise,
        .set_csl = set_csl,
        .set_csl_sample_time = sample,
        .clock_accuracy = accuracy,
        .tx_at_lateness_us = lateness,
        .set_ack_probing = probing_set,
        .set_alternate_short_address = set_alternate,
    };
};

extern fn microzig_radio_tx_flags(frame: *abi.Frame, flags: u8) u8;
extern fn microzig_radio_rx_flags(frame: *abi.Frame, flags: u8) u8;
extern fn microzig_radio_metrics_bits(metrics: abi.LinkMetrics) u8;
extern fn microzig_radio_metrics(flags: u8) abi.LinkMetrics;

test "OpenThread radio bitfields round-trip through C" {
    var test_case: Test = .{};
    try test_case.init();
    const frame = test_case.tx_frame();
    for (0..32) |i| {
        const flags: u8 = @intCast(i);
        frame.info.tx.flags = @bitCast(flags ^ 0x1f);
        try expect_equal(flags ^ 0x1f, microzig_radio_tx_flags(frame, flags));
        try expect_equal(flags, @as(u8, @bitCast(frame.info.tx.flags)));
        const metrics: abi.LinkMetrics = .{ .flags = @bitCast(flags) };
        try expect_equal(flags, microzig_radio_metrics_bits(metrics));
        try expect_equal(metrics, microzig_radio_metrics(flags));
    }
    for (0..4) |i| {
        const flags: u8 = @intCast(i);
        frame.info.rx.flags = @bitCast(flags ^ 3);
        try expect_equal(flags ^ 3, microzig_radio_rx_flags(frame, flags));
        try expect_equal(flags, @as(u8, @bitCast(frame.info.rx.flags)));
    }
}

const Phase = enum { disabled, sleep, receive, tx_staged, tx, scan_staged, scan };

fn enter(self: *Test, phase: Phase) !void {
    try self.init();
    if (phase == .disabled) return;
    const instance = self.instance();
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioEnable(instance));
    switch (phase) {
        .disabled, .sleep => {},
        .receive => try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioReceive(instance, 15)),
        .tx_staged, .tx => {
            if (phase == .tx_staged) self.radio.tx_result = error.Busy;
            try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioTransmit(instance, self.tx_frame()));
        },
        .scan_staged, .scan => {
            if (phase == .scan_staged) self.radio.scan_result = error.Busy;
            try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioEnergyScan(instance, 15, 12));
        },
    }
}

const Entry = enum { enable, disable, sleep, receive, transmit, scan, receive_at, rssi, deinit };

test "entry point matrix before and after a radio fault" {
    const ok: c.otError = c.OT_ERROR_NONE;
    const bad: c.otError = c.OT_ERROR_INVALID_STATE;
    const busy: c.otError = c.OT_ERROR_BUSY;
    const rows = [_]struct { call: Entry, results: [7]c_uint }{
        .{ .call = .enable, .results = .{ ok, ok, ok, ok, ok, ok, ok } },
        .{ .call = .disable, .results = .{ ok, ok, bad, bad, bad, bad, bad } },
        .{ .call = .sleep, .results = .{ bad, ok, ok, busy, busy, busy, busy } },
        .{ .call = .receive, .results = .{ bad, ok, ok, bad, bad, bad, bad } },
        .{ .call = .transmit, .results = .{ bad, ok, ok, bad, bad, bad, bad } },
        .{ .call = .scan, .results = .{ bad, ok, ok, busy, busy, busy, busy } },
        .{ .call = .receive_at, .results = .{ bad, ok, ok, ok, ok, ok, ok } },
        .{ .call = .rssi, .results = .{ bad, bad, ok, bad, bad, bad, bad } },
        .{ .call = .deinit, .results = .{ ok, busy, busy, busy, busy, busy, busy } },
    };
    for (rows) |row| {
        for (std.enums.values(Phase), 0..) |phase, i| {
            for ([_]bool{ false, true }) |faulted| {
                // Enable from Disabled can restart a faulted radio after dropping the old lifetime.
                var self: Test = .{};
                try enter(&self, phase);
                const instance = self.instance();
                if (faulted) self.radio.inject_fault(1);
                const actual = switch (row.call) {
                    .enable => plat.otPlatRadioEnable(instance),
                    .disable => plat.otPlatRadioDisable(instance),
                    .sleep => plat.otPlatRadioSleep(instance),
                    .receive => plat.otPlatRadioReceive(instance, 16),
                    .transmit => plat.otPlatRadioTransmit(instance, if (phase == .sleep or phase == .receive) self.tx_frame() else &self.adapter.tx_frame),
                    .scan => plat.otPlatRadioEnergyScan(instance, 16, 10),
                    .receive_at => plat.otPlatRadioReceiveAt(instance, 16, 120, 80),
                    .rssi => if (plat.otPlatRadioGetRssi(instance) == -15) ok else bad,
                    .deinit => if (self.adapter.deinit()) ok else |_| busy,
                };
                const expected: c.otError = if (faulted and phase != .disabled) switch (row.call) {
                    .receive_at => c.OT_ERROR_FAILED,
                    .rssi => bad,
                    else => row.results[i],
                } else row.results[i];
                try expect_equal(expected, actual);
                try expect_equal(@as(usize, 0), self.count);
                if (faulted) try check_recovery(&self, phase, row.call, actual == ok);
            }
        }
    }
}

fn check_recovery(self: *Test, phase: Phase, entry: Entry, success: bool) !void {
    const instance = self.instance();
    self.radio.tx_result = {};
    self.radio.scan_result = {};
    switch (phase) {
        .tx => self.radio.queue(&.{.{ .tx_done = .{ .status = .aborted, .timestamp_us = null } }}),
        .scan => self.radio.queue(&.{.{ .energy_scan_failed = error.Aborted }}),
        else => {},
    }
    self.process();
    const resumed_tx = phase == .tx_staged or (entry == .transmit and success);
    const resumed_scan = phase == .scan_staged or (entry == .scan and success);
    if (resumed_tx) {
        try expect_equal(@as(c.otRadioState, c.OT_RADIO_STATE_TRANSMIT), plat.otPlatRadioGetState(instance));
        try expect(self.radio.tx_request != null);
        self.radio.queue(&.{.{ .tx_done = .{ .status = .sent, .timestamp_us = 140 } }});
    }
    if (resumed_scan) {
        try expect_equal(@as(u32, if (phase == .scan_staged) 12_000 else 10_000), self.radio.scan_duration);
        self.radio.queue(&.{.{ .energy_scan_done = -55 }});
    }
    self.process();
    try expect_equal(@as(u32, 1), self.adapter.fault_total());
    try expect(self.radio.window == null);
    if ((phase == .disabled and entry != .enable) or (entry == .disable and success)) {
        try expect_equal(@as(c.otRadioState, c.OT_RADIO_STATE_DISABLED), plat.otPlatRadioGetState(instance));
        try expect(!self.radio.enabled);
        try expect_equal(@as(usize, 0), self.count);
        return;
    }

    const tx = phase == .tx or resumed_tx;
    const scan = phase == .scan or resumed_scan;
    try expect_equal(@as(usize, @intFromBool(tx or scan)), self.count);
    if (tx) try expect_equal(@as(c.otError, if (resumed_tx) c.OT_ERROR_NONE else c.OT_ERROR_ABORT), self.reports[0].tx.err);
    if (scan) try expect_equal(@as(i8, if (resumed_scan) -55 else c.OT_RADIO_RSSI_INVALID), self.reports[0].scan);

    const channel: ?u8 = if (tx) 19 else if (entry == .receive and success) 16 else if (phase == .receive and entry != .sleep) 15 else null;
    try expect(self.radio.enabled);
    try expect_equal(channel != null, self.radio.idle_rx);
    try expect_equal(@as(c.otRadioState, if (channel != null) c.OT_RADIO_STATE_RECEIVE else c.OT_RADIO_STATE_SLEEP), plat.otPlatRadioGetState(instance));
    if (channel) |value| try expect_equal(value, self.radio.channel);
}

const rx = Radio.RxFrame{
    .bytes = &.{ 0x41, 0xdc, 0x27, 0x9a },
    .fcs = .{ 0x7e, 0xc1 },
    .channel = 19,
    .rssi = -32,
    .lqi = 155,
    .timestamp_us = 0x1234_abcd_0123,
    .acked_with_frame_pending = true,
    .ack_security = .{ .frame_counter = 0x1837_abcd, .key_index = 43 },
};

test "RX and RX errors in every phase, including ahead of a staged submission" {
    const events = [_]Radio.Event{ .{ .rx = rx }, .{ .rx_error = .overrun }, .{ .rx_error = .aborted }, .{ .rx_error = .fcs } };
    for (std.enums.values(Phase)) |phase| {
        var self: Test = .{};
        try enter(&self, phase);
        self.radio.queue(&events);
        try expect(self.adapter.wake.load(.acquire));
        self.radio.tx_result = {};
        self.radio.scan_result = {};
        self.process();
        try expect(!self.adapter.wake.load(.acquire));
        switch (phase) {
            .disabled => {
                try expect_equal(@as(usize, 0), self.count);
                continue;
            },
            .tx_staged => try expect(self.radio.tx_request != null),
            .scan_staged => try expect_equal(@as(u32, 12_000), self.radio.scan_duration),
            else => {},
        }
        try expect_equal(@as(usize, 4), self.count);
        const frame = self.reports[0].rx.frame.?;
        try expect_equal(@as(c.otError, c.OT_ERROR_NONE), self.reports[0].rx.err);
        try expect_bytes(u8, &.{ 0x41, 0xdc, 0x27, 0x9a, 0x7e, 0xc1 }, frame.bytes[0..frame.len]);
        try expect_equal(@as(u8, 0x41), rx.bytes[0]);
        try expect_equal(rx.channel, frame.channel);
        try expect_equal(rx.rssi, frame.info.rssi);
        try expect_equal(rx.lqi, frame.info.lqi);
        try expect_equal(rx.timestamp_us.?, frame.info.timestamp);
        try expect(frame.info.flags.acked_with_frame_pending);
        try expect(frame.info.flags.acked_with_sec_enh_ack);
        try expect_equal(rx.ack_security.?.frame_counter, frame.info.ack_frame_counter);
        try expect_equal(rx.ack_security.?.key_index, frame.info.ack_key_id);
        for ([_]c.otError{ c.OT_ERROR_NO_BUFS, c.OT_ERROR_ABORT, c.OT_ERROR_FCS }, 1..) |err, i| {
            try expect_equal(err, self.reports[i].rx.err);
            try expect(self.reports[i].rx.frame == null);
        }
    }
}

test "every TX status, attempts, sent header and ACK are committed before callbacks" {
    const rows = [_]struct { status: Radio.TxStatus, err: c.otError }{
        .{ .status = .sent, .err = c.OT_ERROR_NONE },
        .{ .status = .acked, .err = c.OT_ERROR_NONE },
        .{ .status = .no_ack, .err = c.OT_ERROR_NO_ACK },
        .{ .status = .channel_access_failure, .err = c.OT_ERROR_CHANNEL_ACCESS_FAILURE },
        .{ .status = .aborted, .err = c.OT_ERROR_ABORT },
        .{ .status = .failed, .err = c.OT_ERROR_ABORT },
        .{ .status = .missed, .err = c.OT_ERROR_ABORT },
    };
    for (rows) |row| {
        var self: Test = .{};
        try enter(&self, .tx);
        const events = [_]Radio.Event{
            .{ .tx_started = .{ .timestamp_us = 1234, .attempt = 1 } },
            .{ .tx_started = .{ .timestamp_us = null, .attempt = 2 } },
            .{ .tx_done = .{
                .status = row.status,
                .timestamp_us = null,
                .sent_header = &.{ 0x83, 0x52, 0x18 },
                .ack = if (row.status == .acked) rx else null,
            } },
            .{ .rx = rx },
        };
        self.tx_done_action = struct {
            fn call(test_case: *Test) void {
                check(plat.otPlatRadioGetState(test_case.instance()) == c.OT_RADIO_STATE_RECEIVE);
                check(test_case.adapter.tx_frame.info.tx.flags.is_header_updated);
            }
        }.call;
        self.radio.queue(&events);
        if (row.status != .aborted) {
            try expect(self.radio.idle_rx);
            try expect_equal(@as(u8, 19), self.radio.channel);
        }
        self.process();
        try expect_equal(@as(usize, 4), self.count);
        try expect_equal(@as(u64, 1234), self.reports[0].started);
        try expect_equal(@as(u64, 0), self.reports[1].started);
        try expect_equal(row.err, self.reports[2].tx.err);
        try expect_equal(@as(u64, 0), self.reports[2].tx.timestamp);
        try expect_bytes(u8, &.{ 0x83, 0x52, 0x18, 0xfa, 0xf0, 0x0d }, self.adapter.tx_frame.psdu[0..6]);
        if (row.status == .acked) {
            const ack = self.reports[2].tx.ack.?;
            try expect_bytes(u8, &.{ 0x41, 0xdc, 0x27, 0x9a, 0x7e, 0xc1 }, ack.bytes[0..ack.len]);
        } else try expect(self.reports[2].tx.ack == null);
        try expect_equal(@as(c.otError, c.OT_ERROR_NONE), self.reports[3].rx.err);
        try expect_equal(@as(usize, if (row.status == .aborted) 1 else 0), self.radio.receive_calls);
        try expect_equal(@as(u8, 19), self.radio.channel);
    }
}

test "staging deadlines and submission refusals use one deferred terminal" {
    for ([_]Radio.Error{ error.Busy, error.InvalidFrame, error.Aborted }) |err| {
        for ([_]bool{ false, true }) |timed| {
            var self: Test = .{};
            try enter(&self, .sleep);
            self.radio.tx_result = err;
            const frame = self.tx_frame();
            if (timed) frame.info.tx.delay = 50;
            try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioTransmit(self.instance(), frame));
            try expect_equal(@as(c.otRadioState, c.OT_RADIO_STATE_TRANSMIT), plat.otPlatRadioGetState(self.instance()));
            try expect_equal(@as(usize, 0), self.count);
            if (err == error.Busy) {
                self.process();
                try expect_equal(@as(usize, 0), self.count);
                self.radio.tick = self.adapter.next_deadline_us().?;
            }
            self.process();
            self.process();
            try expect_equal(@as(usize, 1), self.count);
            try expect_equal(@as(c.otError, if (err == error.Busy and !timed) c.OT_ERROR_CHANNEL_ACCESS_FAILURE else c.OT_ERROR_ABORT), self.reports[0].tx.err);
            try expect(self.adapter.next_deadline_us() == null);
            try expect(self.radio.idle_rx);
        }
    }
    for ([_]Radio.Error{ error.Busy, error.Aborted }) |err| {
        var self: Test = .{};
        try enter(&self, .receive);
        self.radio.scan_result = err;
        try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioEnergyScan(self.instance(), 18, 12));
        try expect_equal(@as(c.otRadioState, c.OT_RADIO_STATE_RECEIVE), plat.otPlatRadioGetState(self.instance()));
        self.radio.tick = self.adapter.next_deadline_us().?;
        self.process();
        self.process();
        try expect_equal(@as(usize, 1), self.count);
        try expect_equal(@as(i8, c.OT_RADIO_RSSI_INVALID), self.reports[0].scan);
        try expect_equal(@as(c.otRadioState, c.OT_RADIO_STATE_RECEIVE), plat.otPlatRadioGetState(self.instance()));
    }
}

test "energy scan uses microseconds and restores its prior state" {
    for ([_]Phase{ .sleep, .receive }) |phase| {
        for ([_]Radio.Event{ .{ .energy_scan_done = -59 }, .{ .energy_scan_failed = error.Timeout } }) |event| {
            var self: Test = .{};
            try enter(&self, phase);
            const prior = plat.otPlatRadioGetState(self.instance());
            try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioEnergyScan(self.instance(), 13, 65_535));
            try expect_equal(prior, plat.otPlatRadioGetState(self.instance()));
            try expect_equal(@as(u32, 65_535_000), self.radio.scan_duration);
            self.radio.queue(&.{event});
            self.process();
            try expect_equal(prior, plat.otPlatRadioGetState(self.instance()));
            try expect_equal(if (event == .energy_scan_done) event.energy_scan_done else c.OT_RADIO_RSSI_INVALID, self.reports[0].scan);
        }
    }
}

test "callbacks can retune, sample and submit or sleep while the queue drains" {
    var self: Test = .{};
    try enter(&self, .tx);
    self.tx_done_action = struct {
        fn call(test_case: *Test) void {
            const instance = test_case.instance();
            check(plat.otPlatRadioSleep(instance) == c.OT_ERROR_NONE);
            check(plat.otPlatRadioGetState(instance) == c.OT_RADIO_STATE_SLEEP);
            check(test_case.radio.idle_rx);
        }
    }.call;
    self.rx_done_action = struct {
        fn call(test_case: *Test) void {
            const instance = test_case.instance();
            check(plat.otPlatRadioReceive(instance, 20) == c.OT_ERROR_NONE);
            check(test_case.radio.channel == 19);
            check(plat.otPlatRadioGetRssi(instance) == -20);
            check(plat.otPlatRadioReceive(instance, 21) == c.OT_ERROR_NONE);
            check(plat.otPlatRadioGetRssi(instance) == -21);
            check(plat.otPlatRadioTransmit(instance, test_case.tx_frame()) == c.OT_ERROR_NONE);
            check(test_case.adapter.next_deadline_us() != null);
        }
    }.call;
    self.radio.queue(&.{
        .{ .tx_done = .{ .status = .sent, .timestamp_us = 10 } },
        .{ .rx = rx },
    });
    self.process();
    try expect_equal(@as(usize, 2), self.count);
    try expect_equal(@as(usize, 2), self.radio.receive_calls);
    try expect_equal(@as(c.otRadioState, c.OT_RADIO_STATE_TRANSMIT), plat.otPlatRadioGetState(self.instance()));
    try expect(self.adapter.next_deadline_us() == null);
}

test "sleep preserves receive windows and disable drops the old lifetime" {
    var self: Test = .{};
    try enter(&self, .sleep);
    const instance = self.instance();
    try expect(!self.radio.idle_rx);
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioReceive(instance, 14));
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioReceiveAt(instance, 16, 130, 100));
    const idle_calls = self.radio.idle_policy_calls;
    const window_calls = self.radio.receive_at_calls;
    const disable_calls = self.radio.disable_calls;
    self.radio.queue(&.{.{ .rx = rx }});
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioSleep(instance));
    try expect_equal(idle_calls + 1, self.radio.idle_policy_calls);
    try expect_equal(window_calls, self.radio.receive_at_calls);
    try expect_equal(disable_calls, self.radio.disable_calls);
    try expect(!self.radio.idle_rx);
    self.process();
    try expect_equal(@as(usize, 1), self.count);
    self.radio.queue(&.{ .{ .rx = rx }, .{ .tx_started = .{ .timestamp_us = 1, .attempt = 1 } }, .{ .tx_done = .{ .status = .sent, .timestamp_us = 2 } }, .{ .energy_scan_done = -80 }, .{ .energy_scan_failed = error.Aborted } });
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioDisable(instance));
    try expect_equal(disable_calls + 1, self.radio.disable_calls);
    try expect_equal(window_calls, self.radio.receive_at_calls);
    try expect_equal(idle_calls + 1, self.radio.idle_policy_calls);
    self.radio.queue(&.{.{ .rx = rx }});
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioEnable(instance));
    self.process();
    try expect_equal(@as(usize, 1), self.count);
    try expect(!self.radio.idle_rx);
}

test "RSSI settles within a radio-clock millisecond" {
    var self: Test = .{};
    try enter(&self, .receive);
    self.radio.time_step = 50;
    self.radio.rssi_busy = 3;
    try expect_equal(@as(i8, -15), plat.otPlatRadioGetRssi(self.instance()));
    self.radio.rssi_busy = 30;
    try expect_equal(@as(i8, c.OT_RADIO_RSSI_INVALID), plat.otPlatRadioGetRssi(self.instance()));
    try expect(self.radio.rssi_busy != 0);
}

test "all phases drain saved results before recovery or drop them if disabled" {
    for (std.enums.values(Phase)) |phase| {
        var self: Test = .{};
        try enter(&self, phase);
        const events = [_]Radio.Event{
            .{ .rx = rx },
            switch (phase) {
                .tx => .{ .tx_done = .{ .status = .aborted, .timestamp_us = null } },
                .scan => .{ .energy_scan_failed = error.Aborted },
                else => .{ .rx_error = .overrun },
            },
        };
        self.radio.queue(&events);
        self.radio.inject_fault(3);
        self.rx_done_action = struct {
            fn call(test_case: *Test) void {
                check(!test_case.radio.enabled);
                plat.otPlatRadioSetShortAddress(test_case.instance(), 0x1234);
            }
        }.call;
        self.radio.tx_result = {};
        self.radio.scan_result = {};
        self.process();
        try expect_equal(@as(u32, 3), self.adapter.fault_total());
        try expect_equal(phase != .disabled, self.radio.enabled);
        if (phase == .disabled) {
            try expect_equal(@as(usize, 0), self.count);
        } else {
            try expect_equal(@as(usize, 2), self.count);
            try expect_equal(@as(usize, 2), self.radio.enable_calls);
            try expect_equal(@as(u16, 0x1234), self.radio.short);
        }
    }
}

test "faults are counted by reason while enabled and while disabled" {
    var self: Test = .{};
    try enter(&self, .sleep);
    self.radio.inject_fault(2);
    self.process();
    self.radio.inject_fault(1);
    self.radio.fault.?.reason = .clock_stalled;
    self.process();
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioDisable(self.instance()));
    self.radio.inject_fault(4);
    self.process();
    try expect_equal(@as(u32, 6), self.adapter.faults.get(.radio_reset));
    try expect_equal(@as(u32, 1), self.adapter.faults.get(.clock_stalled));
    try expect_equal(@as(u32, 0), self.adapter.faults.get(.radio_timeout));
    try expect_equal(@as(u32, 7), self.adapter.fault_total());
}

const ext: c.otExtAddress = .{ .m8 = .{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef } };
const ext_reversed: [8]u8 = .{ 0xef, 0xcd, 0xab, 0x89, 0x67, 0x45, 0x23, 0x01 };
const mac_key: c.otMacKeyMaterial = .{ .mKeyMaterial = .{ .mKey = .{ .m8 = .{
    0x01, 0x21, 0x43, 0x65, 0x87, 0xa9, 0xcb, 0xed,
    0x10, 0x32, 0x54, 0x76, 0x98, 0xba, 0xdc, 0xfe,
} } } };
const probe_metrics: abi.LinkMetrics = .{ .flags = .{ .rssi = true, .lqi = true } };

test "configuration entry points and getters across phases and pending faults" {
    const ok: c.otError = c.OT_ERROR_NONE;
    for (std.enums.values(Phase)) |phase| {
        for ([_]bool{ false, true }) |faulted| {
            var self: Test = .{};
            try enter(&self, phase);
            const instance = self.instance();
            const prior = plat.otPlatRadioGetState(instance);
            if (faulted) self.radio.inject_fault(1);
            self.adapter.eui64 = ext.m8;
            var eui64: [8]u8 = undefined;
            plat.otPlatRadioGetIeeeEui64(instance, &eui64);
            try expect_equal(ext.m8, eui64);
            try expect_equal(@as(i8, -99), plat.otPlatRadioGetReceiveSensitivity(instance));
            try expect_equal(self.radio.tick, plat.otPlatRadioGetNow(instance));
            try expect_equal(prior, plat.otPlatRadioGetState(instance));
            try expect_equal(phase != .disabled, plat.otPlatRadioIsEnabled(instance));
            try expect_equal(@as(u32, 0x07ff_f800), plat.otPlatRadioGetSupportedChannelMask(instance));
            self.adapter.supported_channels = (@as(u32, 1) << 15) | 1;
            try expect_equal(@as(u32, 1) << 15, plat.otPlatRadioGetPreferredChannelMask(instance));
            try expect_equal(@as(c.otRadioCaps, 0x06fb), plat.otPlatRadioGetCaps(instance));

            plat.otPlatRadioSetPanId(instance, 0x1234);
            plat.otPlatRadioSetShortAddress(instance, 0x5678);
            plat.otPlatRadioSetExtendedAddress(instance, &ext);
            plat.otPlatRadioSetPromiscuous(instance, true);
            plat.otPlatRadioSetAlternateShortAddress(instance, 0x9abc);
            try expect(plat.otPlatRadioGetPromiscuous(instance));
            try expect_equal(ok, plat.otPlatRadioSetTransmitPower(instance, -7));
            try expect_equal(ok, plat.otPlatRadioSetCcaEnergyDetectThreshold(instance, -57));
            var level: i8 = undefined;
            try expect_equal(ok, plat.otPlatRadioGetTransmitPower(instance, &level));
            try expect_equal(@as(i8, -7), level);
            try expect_equal(ok, plat.otPlatRadioGetCcaEnergyDetectThreshold(instance, &level));
            try expect_equal(@as(i8, -57), level);

            plat.otPlatRadioEnableSrcMatch(instance, true);
            try expect_equal(ok, plat.otPlatRadioAddSrcMatchShortEntry(instance, 0x7722));
            try expect_equal(ok, plat.otPlatRadioClearSrcMatchShortEntry(instance, 0x7722));
            try expect_equal(ok, plat.otPlatRadioAddSrcMatchExtEntry(instance, &ext));
            try expect_equal(ok, plat.otPlatRadioClearSrcMatchExtEntry(instance, &ext));
            plat.otPlatRadioClearSrcMatchShortEntries(instance);
            plat.otPlatRadioClearSrcMatchExtEntries(instance);
            try expect_equal(ok, plat.otPlatRadioAddSrcMatchExtEntry(instance, &ext));

            plat.otPlatRadioSetMacFrameCounter(instance, 0x1234);
            plat.otPlatRadioSetMacFrameCounterIfLarger(instance, 0x4567);
            plat.otPlatRadioSetMacKey(instance, 8, 7, &mac_key, &mac_key, &mac_key, c.OT_KEY_TYPE_LITERAL_KEY);
            try expect_equal(@as(u32, 0x1234 + Radio.unreported_counters), self.radio.keys.?.frame_counter);
            try expect_equal(@as(u32, 0x4567), self.radio.raised);
            try expect_equal(mac_key.mKeyMaterial.mKey.m8, self.radio.keys.?.current);
            try expect_equal(ok, plat.otPlatRadioEnableCsl(instance, 135, 0x5489, &ext));
            try expect_equal(@as(u16, 135), self.radio.csl.?.period);
            try expect_equal(Radio.Peer{ .short = 0x5489, .extended = ext_reversed }, self.radio.csl.?.peer);
            try expect_equal(ok, plat.otPlatRadioResetCsl(instance));
            try expect(self.radio.csl == null);
            plat.otPlatRadioUpdateCslSampleTime(instance, 101);
            try expect_equal(@as(u64, 101), self.radio.csl_sample);
            try expect_equal(@as(u8, 40), plat.otPlatRadioGetCslAccuracy(instance));
            try expect_equal(@as(u8, 2), plat.otPlatRadioGetCslUncertainty(instance));
            const probe = plat.otPlatRadioConfigureEnhAckProbing;
            try expect_equal(ok, probe(instance, probe_metrics, 0x5955, &ext));
            try expect_equal(Radio.Peer{ .short = 0x5955, .extended = ext_reversed }, self.radio.probing.?);
            try expect_equal(Radio.LinkMetrics{ .lqi = true, .link_margin = false, .rssi = true }, self.radio.metrics);

            if (phase == .disabled) {
                try expect_equal(@as(u16, 0), self.radio.pan_id);
                try expect_equal(ok, plat.otPlatRadioEnable(instance));
            } else if (faulted) {
                if (phase == .tx) self.radio.queue(&.{.{ .tx_done = .{ .status = .aborted, .timestamp_us = null } }});
                if (phase == .scan) self.radio.queue(&.{.{ .energy_scan_failed = error.Aborted }});
                self.process();
            }

            try expect_equal(@as(u16, 0x1234), self.radio.pan_id);
            try expect_equal(@as(u16, 0x5678), self.radio.short);
            try expect_equal(ext.m8, self.radio.extended);
            try expect_equal(@as(?u16, 0x9abc), self.radio.alternate);
            try expect(self.radio.promiscuous);
            try expect(self.radio.src_enabled);
            try expect_equal(@as(usize, 1), self.radio.source_count);
            try expect_equal(Radio.Address{ .extended = ext.m8 }, self.radio.sources[0]);
            try expect_equal(@as(i8, -7), self.radio.power);
            try expect_equal(@as(i8, -57), self.radio.threshold);
            plat.otPlatRadioSetAlternateShortAddress(instance, 0xfffe);
            try expect(self.radio.alternate == null);
        }
    }
}

test "radio setter errors, source-match replay overflow and unsupported controls" {
    var self: Test = .{};
    try enter(&self, .sleep);
    const instance = self.instance();
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioSetTransmitPower(instance, 4));
    try expect_equal(@as(c.otError, c.OT_ERROR_INVALID_ARGS), plat.otPlatRadioSetTransmitPower(instance, 20));
    try expect_equal(@as(c.otError, c.OT_ERROR_INVALID_ARGS), plat.otPlatRadioSetCcaEnergyDetectThreshold(instance, 20));
    self.radio.window_result = error.InvalidArgument;
    try expect_equal(@as(c.otError, c.OT_ERROR_INVALID_ARGS), plat.otPlatRadioReceiveAt(instance, 3, 100, 3));
    self.radio.window_result = error.Busy;
    try expect_equal(@as(c.otError, c.OT_ERROR_FAILED), plat.otPlatRadioReceiveAt(instance, 13, 100, 3));
    const probe = plat.otPlatRadioConfigureEnhAckProbing;
    try expect_equal(@as(c.otError, c.OT_ERROR_INVALID_ARGS), probe(instance, probe_metrics, 56, null));
    self.radio.probing_result = error.NoSpace;
    try expect_equal(@as(c.otError, c.OT_ERROR_NO_BUFS), probe(instance, probe_metrics, 56, &ext));
    self.radio.probing_result = error.NotFound;
    try expect_equal(@as(c.otError, c.OT_ERROR_NOT_FOUND), probe(instance, .{}, 56, &ext));
    self.radio.probing_result = error.InvalidArgument;
    try expect_equal(@as(c.otError, c.OT_ERROR_FAILED), probe(instance, probe_metrics, 56, &ext));

    plat.otPlatRadioEnableSrcMatch(instance, true);
    self.radio.source_limit = 1;
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioAddSrcMatchShortEntry(instance, 0x4421));
    try expect_equal(@as(c.otError, c.OT_ERROR_NO_BUFS), plat.otPlatRadioAddSrcMatchExtEntry(instance, &ext));
    try expect_equal(@as(c.otError, c.OT_ERROR_NO_ADDRESS), plat.otPlatRadioClearSrcMatchExtEntry(instance, &ext));
    self.radio.inject_fault(1);
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioAddSrcMatchExtEntry(instance, &ext));
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioAddSrcMatchShortEntry(instance, 0x3344));
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioClearSrcMatchShortEntry(instance, 0x3344));
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioAddSrcMatchShortEntry(instance, 0x1122));
    try expect_equal(@as(c.otError, c.OT_ERROR_INVALID_ARGS), plat.otPlatRadioSetTransmitPower(instance, 22));
    self.radio.power = 0;
    self.process();
    try expect_equal(@as(i8, 4), self.radio.power);
    try expect(!self.radio.src_enabled);
    try expect_equal(@as(usize, 1), self.radio.source_count);
    try expect_equal(Radio.Address{ .short = 0x4421 }, self.radio.sources[0]);
    plat.otPlatRadioEnableSrcMatch(instance, true);
    try expect(!self.radio.src_enabled);
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioClearSrcMatchExtEntry(instance, &ext));
    try expect(!self.radio.src_enabled);
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioClearSrcMatchShortEntry(instance, 0x1122));
    try expect(self.radio.src_enabled);
    try expect_equal(@as(c.otError, c.OT_ERROR_NO_ADDRESS), plat.otPlatRadioClearSrcMatchShortEntry(instance, 0x1122));

    var dbm: i8 = undefined;
    var region: u16 = undefined;
    var coex: c.otRadioCoexMetrics = undefined;
    const unsupported: c.otError = c.OT_ERROR_NOT_IMPLEMENTED;
    try expect_equal(unsupported, plat.otPlatRadioGetFemLnaGain(instance, &dbm));
    try expect_equal(unsupported, plat.otPlatRadioSetFemLnaGain(instance, 1));
    try expect_equal(unsupported, plat.otPlatRadioSetCoexEnabled(instance, true));
    try expect_equal(unsupported, plat.otPlatRadioGetCoexMetrics(instance, &coex));
    try expect(!plat.otPlatRadioIsCoexEnabled(instance));
    try expect_equal(unsupported, plat.otPlatRadioSetRegion(instance, 0));
    try expect_equal(unsupported, plat.otPlatRadioGetRegion(instance, &region));
    try expect_equal(unsupported, plat.otPlatRadioSetChannelMaxTransmitPower(instance, 12, 1));
    try expect_equal(unsupported, plat.otPlatRadioSetChannelTargetPower(instance, 12, 1));
    try expect_equal(unsupported, plat.otPlatRadioAddCalibratedPower(instance, 12, 1, &.{0}, 1));
    try expect_equal(unsupported, plat.otPlatRadioClearCalibratedPowers(instance));
    var raw: [1]u8 = undefined;
    var raw_len: u16 = raw.len;
    try expect_equal(unsupported, plat.otPlatRadioGetRawPowerSetting(instance, 12, &raw, &raw_len));
    const invalid: c.otError = c.OT_ERROR_INVALID_ARGS;
    try expect_equal(invalid, plat.otPlatRadioGetTransmitPower(instance, null));
    try expect_equal(invalid, plat.otPlatRadioGetCcaEnergyDetectThreshold(instance, null));
    try expect_equal(invalid, plat.otPlatRadioGetFemLnaGain(instance, null));
    try expect_equal(invalid, plat.otPlatRadioGetCoexMetrics(instance, null));
    try expect_equal(invalid, plat.otPlatRadioGetRegion(instance, null));
    try expect_equal(invalid, plat.otPlatRadioGetRawPowerSetting(instance, 12, null, &raw_len));
    try expect_equal(invalid, plat.otPlatRadioGetRawPowerSetting(instance, 12, &raw, null));
    try expect_equal(invalid, plat.otPlatRadioAddCalibratedPower(instance, 12, 1, null, 0));
}

test "secured transmit bytes and counter handoff on retry and key rotation" {
    var self: Test = .{};
    try enter(&self, .sleep);
    const instance = self.instance();
    for ([_]u32{ 1, 1001, 2001 }) |restored| {
        plat.otPlatRadioSetMacFrameCounter(instance, restored);
        plat.otPlatRadioSetMacKey(instance, 1, 1, &mac_key, &mac_key, &mac_key, c.OT_KEY_TYPE_LITERAL_KEY);
        try expect_equal(restored + Radio.unreported_counters, self.radio.keys.?.frame_counter);
        try expect(!self.radio.saw_store_at_key_install);
    }
    plat.otPlatRadioSetMacFrameCounterIfLarger(instance, std.math.maxInt(u32));
    try expect_equal(@as(u32, std.math.maxInt(u32)), self.radio.raised);
    try expect_equal(@as(u32, 2001 + Radio.unreported_counters), self.adapter.first_counter);
    self.adapter.initialized = true;
    plat.otPlatRadioSetMacFrameCounter(instance, 0);
    plat.otPlatRadioSetMacKey(instance, 1, 2, &mac_key, &mac_key, &mac_key, c.OT_KEY_TYPE_LITERAL_KEY);
    try expect_equal(@as(u8, 1), self.radio.keys.?.index);
    try expect_equal(@as(usize, 0), self.key_stores);
    self.process();
    try expect_equal(@as(u32, 0), self.radio.keys.?.frame_counter);
    try expect_equal(@as(u8, 2), self.radio.keys.?.index);
    try expect(self.radio.saw_store_at_key_install);
    try expect_equal(@as(usize, 1), self.key_stores);

    const frame = self.tx_frame();
    frame.psdu[0] |= 0x08;
    frame.info.tx.power = -4;
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioTransmit(instance, frame));
    var request = self.radio.tx_request.?;
    try expect_equal(Radio.TxSecurity.assign_counter, request.security);
    try expect_equal(@as(?i8, -4), request.tx_power);
    try expect_equal(@as(u8, 0), request.max_frame_retries);
    try expect_equal(@as(u8, 4), request.max_csma_backoffs);
    try expect(request.csma_ca);
    try expect(request.receive_after);
    try expect_bytes(u8, &.{ 0x09, 0, 0x45, 0xfa }, request.bytes);

    self.radio.queue(&.{.{ .tx_done = .{
        .status = .no_ack,
        .timestamp_us = 500,
        .sent_header = &.{ 0x09, 0, 0x5a },
    } }});
    self.process();
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioTransmit(instance, frame));
    request = self.radio.tx_request.?;
    try expect_equal(Radio.TxSecurity.keep_counter, request.security);
    try expect_bytes(u8, &.{ 0x09, 0, 0x5a, 0xfa }, request.bytes);
    // The radio may spend a fresh counter instead of keeping the one it was given.
    self.radio.queue(&.{.{ .tx_done = .{
        .status = .sent,
        .timestamp_us = 600,
        .sent_header = &.{ 0x09, 0, 0x6b },
    } }});
    self.process();
    try expect_bytes(u8, &.{ 0x09, 0, 0x6b, 0xfa }, frame.psdu[0..4]);
    frame.info.tx.flags.is_security_processed = true;
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioTransmit(instance, frame));
    try expect_equal(Radio.TxSecurity.none, self.radio.tx_request.?.security);
}

test "timed TX and receive extend offsets around the radio clock wrap" {
    var self: Test = .{};
    try enter(&self, .sleep);
    self.radio.tick = 0x0001_ffff_fff0;
    const instance = self.instance();
    const frame = self.tx_frame();
    frame.info.tx.delay_base_time = 0xffff_ffe0;
    frame.info.tx.delay = 0x40;
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioTransmit(instance, frame));
    var request = self.radio.tx_request.?;
    try expect_equal(@as(?u64, 0x0002_0000_0020), request.tx_at_us);
    try expect_equal(@as(u8, 0), request.max_frame_retries);
    try expect_equal(@as(u8, 0), request.max_csma_backoffs);
    try expect(request.csma_ca);
    try expect_equal(@as(?i8, null), request.tx_power);
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioReceiveAt(instance, 26, 0x0000_0010, 100));
    try expect_equal(@as(u64, 0x0002_0000_0010), self.radio.window.?.start);
    self.radio.tick = 0x0002_0000_0040;
    plat.otPlatRadioUpdateCslSampleTime(instance, 0xffff_fffe);
    try expect_equal(@as(u64, 0x0001_ffff_fffe), self.radio.csl_sample);
    self.radio.queue(&.{.{ .tx_done = .{ .status = .sent, .timestamp_us = request.tx_at_us } }});
    self.process();
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), self.reports[0].tx.err);
    frame.info.tx.delay_base_time = 0xffff_ffff;
    frame.info.tx.delay = 0;
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioTransmit(instance, frame));
    request = self.radio.tx_request.?;
    try expect_equal(@as(?u64, 0x0001_ffff_ffff), request.tx_at_us);
    self.process();
    try expect_equal(@as(c.otError, c.OT_ERROR_ABORT), self.reports[1].tx.err);
    try expect_equal(@as(c.otRadioState, c.OT_RADIO_STATE_RECEIVE), plat.otPlatRadioGetState(instance));
}

test "capability checks require hardware RX continuation and omit optional scan" {
    var self: Test = .{};
    self.radio.caps.receive_after_transmit = false;
    try std.testing.expectError(error.Unsupported, self.init());
    try expect(self.radio.notify == null);
    self.radio.caps.receive_after_transmit = true;
    self.radio.caps.energy_scan = false;
    self.radio.caps.alternate_short_address = false;
    try enter(&self, .sleep);
    try expect_equal(@as(c.otRadioCaps, 0x02f9), plat.otPlatRadioGetCaps(self.instance()));
    try expect_equal(@as(c.otError, c.OT_ERROR_NOT_IMPLEMENTED), plat.otPlatRadioEnergyScan(self.instance(), 16, 100));
}

test "init refuses a radio without a call that a node makes" {
    inline for (.{
        "receive_at",       "set_rx_on_when_idle",    "set_src_match_enabled", "add_src_match",
        "remove_src_match", "clear_src_match",        "set_mac_keys",          "raise_frame_counter",
        "set_csl",          "set_csl_sample_time",    "clock_accuracy",        "tx_at_lateness_us",
        "set_ack_probing",  "set_accept_unaddressed", "energy_scan",           "set_alternate_short_address",
    }) |name| {
        var self: Test = .{};
        var vtable = Script.vtable;
        @field(vtable, name) = null;
        try std.testing.expectError(error.Unsupported, self.adapter.init(.{ .ptr = &self.radio, .vtable = &vtable }, Test.fatal));
        try expect(self.radio.notify == null);
    }
}

test "init refuses a radio that offers no timed operations" {
    var self: Test = .{};
    self.radio.caps.transmit_timing = false;
    self.radio.caps.receive_timing = false;
    var vtable = Script.vtable;
    vtable.receive_at = null;
    vtable.set_csl = null;
    vtable.set_csl_sample_time = null;
    vtable.tx_at_lateness_us = null;
    try std.testing.expectError(error.Unsupported, self.adapter.init(.{ .ptr = &self.radio, .vtable = &vtable }, Test.fatal));
    try expect(self.radio.notify == null);
}

test "without CSL, init takes a radio that offers no timed operations" {
    owner.has_csl = false;
    defer owner.has_csl = true;
    var self: Test = .{};
    self.radio.caps.transmit_timing = false;
    self.radio.caps.receive_timing = false;
    self.radio.caps.energy_scan = false;
    self.radio.caps.alternate_short_address = false;
    var vtable = Script.vtable;
    vtable.receive_at = null;
    vtable.set_csl = null;
    vtable.set_csl_sample_time = null;
    vtable.clock_accuracy = null;
    vtable.tx_at_lateness_us = null;
    try self.adapter.init(.{ .ptr = &self.radio, .vtable = &vtable }, Test.fatal);
    try expect(self.radio.notify != null);
    try expect_equal(@as(c.otRadioCaps, 0x0239), plat.otPlatRadioGetCaps(self.instance()));

    // What every node needs is still required.
    vtable.set_mac_keys = null;
    try std.testing.expectError(error.Unsupported, self.adapter.init(.{ .ptr = &self.radio, .vtable = &vtable }, Test.fatal));
}

test "CSL uncertainty adds the launch lateness in whole 10 us units and saturates" {
    const Case = struct { uncertainty_10us: u8, lateness_us: u16, expected: u8 };
    for ([_]Case{
        .{ .uncertainty_10us = 2, .lateness_us = 0, .expected = 2 },
        .{ .uncertainty_10us = 2, .lateness_us = 1, .expected = 3 },
        .{ .uncertainty_10us = 2, .lateness_us = 3, .expected = 3 },
        .{ .uncertainty_10us = 2, .lateness_us = 10, .expected = 3 },
        .{ .uncertainty_10us = 2, .lateness_us = 11, .expected = 4 },
        .{ .uncertainty_10us = 250, .lateness_us = 50, .expected = 255 },
        .{ .uncertainty_10us = 250, .lateness_us = 51, .expected = 255 },
        .{ .uncertainty_10us = 255, .lateness_us = 0, .expected = 255 },
        .{ .uncertainty_10us = 0, .lateness_us = std.math.maxInt(u16), .expected = 255 },
    }) |case| {
        var self: Test = .{};
        self.radio.uncertainty_10us = case.uncertainty_10us;
        self.radio.lateness_us = case.lateness_us;
        try enter(&self, .sleep);
        try expect_equal(case.expected, plat.otPlatRadioGetCslUncertainty(self.instance()));
        // The bound is a fixed delay, not drift.
        try expect_equal(@as(u8, 40), plat.otPlatRadioGetCslAccuracy(self.instance()));
    }
}

test "the bus latency is the radio's lead for a timed TX, or zero if it declares none" {
    var self: Test = .{};
    try enter(&self, .sleep);
    try expect_equal(@as(u32, 0), plat.otPlatRadioGetBusLatency(self.instance()));
    const Lead = struct {
        fn us(_: *anyopaque) u16 {
            return 1_700;
        }
    };
    var vtable = Script.vtable;
    vtable.tx_at_lead_us = Lead.us;
    self.adapter.radio.vtable = &vtable;
    try expect_equal(@as(u32, 1_700), plat.otPlatRadioGetBusLatency(self.instance()));
}

test "a disabled radio rejects an invalid power or CCA threshold" {
    var self: Test = .{};
    try enter(&self, .disabled);
    const instance = self.instance();
    const ok: c.otError = c.OT_ERROR_NONE;
    const invalid: c.otError = c.OT_ERROR_INVALID_ARGS;
    for ([_]bool{ false, true }) |enabled_before| {
        if (enabled_before) {
            try expect_equal(ok, plat.otPlatRadioEnable(instance));
            try expect_equal(ok, plat.otPlatRadioDisable(instance));
        }
        try expect_equal(ok, plat.otPlatRadioSetTransmitPower(instance, 4));
        try expect_equal(ok, plat.otPlatRadioSetCcaEnergyDetectThreshold(instance, -57));
        try expect_equal(invalid, plat.otPlatRadioSetTransmitPower(instance, 20));
        try expect_equal(invalid, plat.otPlatRadioSetCcaEnergyDetectThreshold(instance, 20));
        var dbm: i8 = undefined;
        try expect_equal(ok, plat.otPlatRadioGetTransmitPower(instance, &dbm));
        try expect_equal(@as(i8, 4), dbm);
        try expect_equal(ok, plat.otPlatRadioGetCcaEnergyDetectThreshold(instance, &dbm));
        try expect_equal(@as(i8, -57), dbm);
    }
    try expect_equal(ok, plat.otPlatRadioEnable(instance));
    try expect_equal(@as(i8, 4), self.radio.power);
    try expect_equal(@as(i8, -57), self.radio.threshold);
}

test "unapplied receive remains pending after Busy and is restored after fault" {
    var self: Test = .{};
    try enter(&self, .sleep);
    self.radio.rx_result = error.Busy;
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioReceive(self.instance(), 22));
    try expect_equal(@as(usize, 1), self.radio.receive_calls);
    self.radio.inject_fault(1);
    self.radio.rx_result = {};
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioReceive(self.instance(), 23));
    self.process();
    try expect_equal(@as(u8, 23), self.radio.channel);
    try expect(self.radio.idle_rx);
    const calls = self.radio.receive_calls;
    self.process();
    try expect_equal(calls, self.radio.receive_calls);
}

test "sleep in data poll TxDone lets the radio's response window expire" {
    var self: Test = .{};
    try enter(&self, .sleep);
    const instance = self.instance();
    const frame = self.tx_frame();
    frame.psdu[0] = 0x23; // MAC command with ACK request
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioTransmit(instance, frame));
    self.tx_done_action = struct {
        fn call(test_case: *Test) void {
            check(plat.otPlatRadioSleep(test_case.instance()) == c.OT_ERROR_NONE);
        }
    }.call;
    self.radio.queue(&.{.{ .tx_done = .{ .status = .acked, .timestamp_us = 10, .ack = rx } }});
    self.process();
    try expect(!self.radio.idle_rx);
    try expect_equal(Radio.State.receive, Script.state(&self.radio));
    self.radio.tick = self.radio.response_until.?;
    self.process();
    try expect_equal(Radio.State.sleep, Script.state(&self.radio));
    try expect_equal(@as(usize, 1), self.count);
}

test "unexpected terminal and start events drop in builds with safety disabled" {
    if (@import("builtin").mode.runtimeSafety()) return error.SkipZigTest;
    const events = [_]Radio.Event{
        .{ .tx_started = .{ .timestamp_us = null, .attempt = 1 } },
        .{ .tx_done = .{ .status = .aborted, .timestamp_us = null } },
        .{ .energy_scan_done = -40 },
        .{ .energy_scan_failed = error.Aborted },
        .{ .cca_done = true },
    };
    for (std.enums.values(Phase)) |phase| {
        for (events, 0..) |event, i| {
            if ((phase == .tx and i < 2) or (phase == .scan and (i == 2 or i == 3))) continue;
            var self: Test = .{};
            try enter(&self, phase);
            self.radio.queue(&.{event});
            self.process();
            try expect_equal(@as(usize, 0), self.count);
        }
    }
}

test "Receive from TxDone replaces hardware continuation exactly once" {
    var self: Test = .{};
    try enter(&self, .tx);
    self.tx_done_action = struct {
        fn call(test_case: *Test) void {
            check(test_case.radio.channel == 19);
            check(plat.otPlatRadioReceive(test_case.instance(), 25) == c.OT_ERROR_NONE);
            check(test_case.radio.receive_calls == 0);
        }
    }.call;
    self.radio.queue(&.{.{ .tx_done = .{ .status = .sent, .timestamp_us = 10 } }});
    self.process();
    try expect_equal(@as(u8, 25), self.radio.channel);
    try expect_equal(@as(usize, 1), self.radio.receive_calls);
    self.process();
    try expect_equal(@as(usize, 1), self.radio.receive_calls);
}

test "restored counters skip the driver's unreported range on every reboot" {
    // Model the persisted value supplied by the owner. The adapter starts
    // each restored key beyond the counters the old driver could have spent.
    var stored: u32 = 1;
    var last_spent: u32 = 0;
    for (0..4) |_| {
        var self: Test = .{};
        try enter(&self, .disabled);
        const instance = self.instance();
        plat.otPlatRadioSetMacFrameCounter(instance, stored);
        plat.otPlatRadioSetMacKey(instance, 8, 40, &mac_key, &mac_key, &mac_key, c.OT_KEY_TYPE_LITERAL_KEY);
        const counter = self.radio.keys.?.frame_counter;
        try expect(counter > last_spent);
        try expect_equal(stored + Radio.unreported_counters, counter);
        try expect_equal(counter, self.adapter.first_counter);

        // The owner stores the restored counter plus 1000 before the first TX.
        stored += 1000;
        last_spent = counter;
        try self.adapter.deinit();
    }
}

test "transmit tries a callback's idle request even after recovery" {
    const Action = struct {
        fn retune(test_case: *Test) void {
            check(plat.otPlatRadioReceive(test_case.instance(), 24) == c.OT_ERROR_NONE);
            transmit(test_case);
        }

        fn sleep(test_case: *Test) void {
            check(plat.otPlatRadioSleep(test_case.instance()) == c.OT_ERROR_NONE);
            transmit(test_case);
        }

        fn transmit(test_case: *Test) void {
            const frame = test_case.tx_frame();
            frame.info.tx.delay_base_time = 100;
            frame.info.tx.delay = 100;
            check(plat.otPlatRadioTransmit(test_case.instance(), frame) == c.OT_ERROR_NONE);
        }
    };
    for ([_]bool{ false, true }) |faulted| {
        for ([_]bool{ false, true }) |retune| {
            var self: Test = .{};
            try enter(&self, .receive);
            self.rx_done_action = if (retune) Action.retune else Action.sleep;
            self.radio.queue(&.{.{ .rx = rx }});
            if (faulted) self.radio.inject_fault(1);
            self.process();
            try expect_equal(@as(?u64, 200), self.radio.tx_request.?.tx_at_us);
            try expect_equal(if (retune) Radio.State.receive else .sleep, self.radio.tx_idle_before_submit);
            if (retune) try expect_equal(@as(u8, 24), self.radio.tx_channel_before_submit);
            const calls = self.radio.receive_calls;
            self.radio.queue(&.{.{ .tx_done = .{ .status = .sent, .timestamp_us = 200 } }});
            self.process();
            try expect_equal(calls, self.radio.receive_calls);
            try expect_equal(@as(u8, 19), self.radio.channel);
        }
    }
}

test "times before the radio epoch are already past" {
    var self: Test = .{};
    try enter(&self, .sleep);
    const instance = self.instance();
    const before_epoch = 0xffff_fffe;
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioReceiveAt(instance, 26, before_epoch, 100));
    try expect_equal(@as(u64, 0), self.radio.window.?.start);
    plat.otPlatRadioUpdateCslSampleTime(instance, before_epoch);
    try expect_equal(@as(u64, 0), self.radio.csl_sample);
    const frame = self.tx_frame();
    frame.info.tx.delay_base_time = before_epoch;
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioTransmit(instance, frame));
    try expect_equal(@as(?u64, 0), self.radio.tx_request.?.tx_at_us);
    self.process();
    try expect_equal(@as(c.otError, c.OT_ERROR_ABORT), self.reports[0].tx.err);
}

test "shadow setters survive faults raised inside radio dispatch" {
    var self: Test = .{};
    try enter(&self, .receive);
    const instance = self.instance();
    self.radio.fault_on_alternate = true;
    plat.otPlatRadioSetAlternateShortAddress(instance, 0x63ab);
    try expect(self.radio.alternate == null);
    plat.otPlatRadioSetShortAddress(instance, 0x1234);
    self.process();
    try expect_equal(@as(?u16, 0x63ab), self.radio.alternate);
    try expect_equal(@as(u16, 0x1234), self.radio.short);

    self.radio.fault_on_power = true;
    try expect_equal(@as(c.otError, c.OT_ERROR_FAILED), plat.otPlatRadioSetTransmitPower(instance, 4));
    self.process();
    var power: i8 = undefined;
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioGetTransmitPower(instance, &power));
    try expect_equal(@as(i8, 0), power);
    try expect_equal(@as(i8, 0), self.radio.power);
    try expect_equal(@as(u32, 2), self.adapter.fault_total());
    try expect_equal(@as(u8, 15), self.radio.channel);
}

test "held keys install after callbacks and start the staging budget after storage" {
    var self: Test = .{};
    try enter(&self, .sleep);
    const instance = self.instance();
    plat.otPlatRadioSetMacFrameCounter(instance, 10);
    plat.otPlatRadioSetMacKey(instance, 1, 9, &mac_key, &mac_key, &mac_key, c.OT_KEY_TYPE_LITERAL_KEY);
    try expect_equal(@as(usize, 0), self.key_stores);
    try expect_equal(@as(u8, 9), self.radio.keys.?.index);
    self.adapter.initialized = true;
    self.store_advance_us = 50_000;
    self.radio.tx_result = error.Busy;
    self.rx_done_action = struct {
        fn call(test_case: *Test) void {
            const inst = test_case.instance();
            check(test_case.key_stores == 0);
            check(test_case.radio.keys.?.index == 9);
            if (test_case.count != 1) return;

            plat.otPlatRadioSetMacFrameCounter(inst, 0);
            plat.otPlatRadioSetMacKey(inst, 1, 10, &mac_key, &mac_key, &mac_key, c.OT_KEY_TYPE_LITERAL_KEY);
            plat.otPlatRadioSetMacFrameCounter(inst, 30);
            plat.otPlatRadioSetMacFrameCounterIfLarger(inst, 60);
            plat.otPlatRadioSetMacFrameCounter(inst, 20);
            check(test_case.radio.raised == 10 + Radio.unreported_counters);

            const frame = test_case.tx_frame();
            frame.info.tx.delay_base_time = 100;
            frame.info.tx.delay = 70_000;
            check(plat.otPlatRadioTransmit(inst, frame) == c.OT_ERROR_NONE);
            check(test_case.adapter.wake.load(.acquire));
            check(test_case.adapter.next_deadline_us() == null);
            check(test_case.radio.tx_request == null);
        }
    }.call;
    self.radio.queue(&.{ .{ .rx = rx }, .{ .rx = rx } });
    self.process();
    try expect_equal(@as(usize, 2), self.count);
    try expect_equal(@as(usize, 1), self.key_stores);
    try expect(self.radio.saw_store_at_key_install);
    try expect_equal(@as(u8, 10), self.radio.keys.?.index);
    try expect_equal(@as(u32, 60), self.radio.keys.?.frame_counter);
    try expect_equal(@as(u32, 10 + Radio.unreported_counters), self.radio.raised_at_store);
    try expect_equal(@as(u32, 20), self.adapter.first_counter);
    const deadline = self.adapter.next_deadline_us().?;
    try expect_equal(self.radio.tick + 10_000, deadline);
    self.radio.tick = deadline - 1;
    self.process();
    try expect_equal(@as(usize, 2), self.count);
    self.radio.tick += 1;
    self.process();
    try expect_equal(@as(usize, 3), self.count);
    try expect_equal(@as(c.otError, c.OT_ERROR_ABORT), self.reports[2].tx.err);
    try expect_equal(@as(u8, 19), self.radio.channel);
    try expect(self.radio.idle_rx);
}

test "transmit discards idle requests that the radio refuses once" {
    const Action = struct {
        fn retune(test_case: *Test) void {
            const inst = test_case.instance();
            check(plat.otPlatRadioReceive(inst, 24) == c.OT_ERROR_NONE);
            check(plat.otPlatRadioTransmit(inst, test_case.tx_frame()) == c.OT_ERROR_NONE);
        }

        fn sleep(test_case: *Test) void {
            const inst = test_case.instance();
            check(plat.otPlatRadioSleep(inst) == c.OT_ERROR_NONE);
            check(plat.otPlatRadioTransmit(inst, test_case.tx_frame()) == c.OT_ERROR_NONE);
        }
    };
    for ([_]bool{ false, true }) |retune| {
        var self: Test = .{};
        try enter(&self, .receive);
        self.rx_done_action = if (retune) Action.retune else Action.sleep;
        self.radio.rx_result = error.Busy;
        self.radio.idle_result = error.Busy;
        self.radio.tx_result = error.Busy;
        const receive_calls = self.radio.receive_calls + @intFromBool(retune);
        const idle_calls = self.radio.idle_policy_calls + @intFromBool(!retune);
        self.radio.queue(&.{.{ .rx = rx }});
        self.process();
        try expect_equal(receive_calls, self.radio.receive_calls);
        try expect_equal(idle_calls, self.radio.idle_policy_calls);

        self.radio.rx_result = {};
        self.radio.idle_result = {};
        self.radio.tx_result = {};
        self.process();
        try expect_equal(@as(u8, 15), self.radio.tx_channel_before_submit);
        self.radio.queue(&.{.{ .tx_done = .{ .status = .sent, .timestamp_us = 111 } }});
        self.process();
        try expect_equal(@as(u8, 19), self.radio.channel);
        try expect_equal(receive_calls, self.radio.receive_calls);
        try expect_equal(idle_calls, self.radio.idle_policy_calls);
    }
}

extern fn microzig_test_catch_fatal(run: *const fn (*anyopaque) callconv(.c) void, context: *anyopaque) c_int;
extern fn microzig_test_fatal(cause: c_int) noreturn;

test "fatal causes reach the hook after disabling radio work" {
    const verify = struct {
        fn process(ptr: *anyopaque) callconv(.c) void {
            const self: *Test = @ptrCast(@alignCast(ptr));
            self.process();
        }
    };

    for ([_]plat.FatalCause{ .radio, .store }) |cause| {
        var self: Test = .{};
        try enter(&self, .receive);
        self.adapter.initialized = true;
        switch (cause) {
            .radio => self.radio.key_result = error.HardwareFault,
            .store => self.store_fails = true,
            else => unreachable,
        }
        const instance = self.instance();
        plat.otPlatRadioSetMacKey(instance, 1, 11, &mac_key, &mac_key, &mac_key, c.OT_KEY_TYPE_LITERAL_KEY);
        try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioTransmit(instance, self.tx_frame()));
        try expect(self.radio.enabled);
        try expect(self.radio.tx_request == null);
        try expect_equal(@as(c_int, @backingInt(cause)) + 1, microzig_test_catch_fatal(verify.process, &self));
        try expect_equal(@as(usize, 1), self.radio.disable_calls);
        try expect(!self.radio.enabled);
        try expect_equal(@as(c.otRadioState, c.OT_RADIO_STATE_DISABLED), plat.otPlatRadioGetState(instance));
        try expect(self.radio.keys == null);
        try expect(self.radio.tx_request == null);
        try expect_equal(@as(usize, 0), self.count);
    }
}

test "keys held while a transmit is already staged restart its budget" {
    var self: Test = .{};
    try enter(&self, .tx_staged);
    const old_deadline = self.adapter.next_deadline_us().?;
    self.adapter.initialized = true;
    self.store_advance_us = 20_000;
    const instance = self.instance();
    plat.otPlatRadioSetMacKey(instance, 1, 19, &mac_key, &mac_key, &mac_key, c.OT_KEY_TYPE_LITERAL_KEY);
    try expect(self.adapter.next_deadline_us() == null);
    self.radio.tx_result = {};
    self.process();
    try expect(self.radio.tick > old_deadline);
    try expect_equal(@as(usize, 1), self.key_stores);
    try expect(self.radio.saw_store_at_key_install);
    try expect(self.radio.tx_request != null);
    try expect_equal(@as(usize, 0), self.count);
}

test "enable and disable preserve wake for held keys" {
    for ([_]bool{ false, true }) |enabled| {
        var self: Test = .{};
        try enter(&self, if (enabled) .sleep else .disabled);
        self.adapter.initialized = true;
        const instance = self.instance();
        plat.otPlatRadioSetMacKey(instance, 1, 6, &mac_key, &mac_key, &mac_key, c.OT_KEY_TYPE_LITERAL_KEY);
        try expect(self.adapter.wake.load(.acquire));
        if (enabled) {
            try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioDisable(instance));
            try expect(self.adapter.wake.load(.acquire));
        }
        try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioEnable(instance));
        try expect(self.adapter.wake.load(.acquire));

        try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioTransmit(instance, self.tx_frame()));
        try expect(self.adapter.wake.load(.acquire));
        try expect(self.adapter.next_deadline_us() == null);
        try expect(self.radio.tx_request == null);
        self.process();
        try expect_equal(@as(usize, 1), self.key_stores);
        try expect(self.radio.tx_request != null);
    }
}

test "held counter floor reaches new and retained keys before installation" {
    var other_key = mac_key;
    other_key.mKeyMaterial.mKey.m8[0] ^= 0xff;
    for ([_]bool{ false, true }) |same_key| {
        var self: Test = .{};
        try enter(&self, .sleep);
        self.adapter.initialized = true;
        const instance = self.instance();
        plat.otPlatRadioSetMacFrameCounter(instance, 9);
        plat.otPlatRadioSetMacKey(instance, 1, 6, &mac_key, &mac_key, &mac_key, c.OT_KEY_TYPE_LITERAL_KEY);
        plat.otPlatRadioSetMacFrameCounterIfLarger(instance, 100);
        plat.otPlatRadioSetMacFrameCounter(instance, 1);
        const current = if (same_key) &mac_key else &other_key;
        plat.otPlatRadioSetMacKey(instance, 1, 7, &other_key, current, &other_key, c.OT_KEY_TYPE_LITERAL_KEY);
        plat.otPlatRadioSetMacFrameCounterIfLarger(instance, 0);
        try expect_equal(@as(u32, 0), self.radio.raised);
        self.process();
        try expect_equal(@as(u32, 1), self.adapter.first_counter);
        const floor: u32 = if (same_key) 100 else 1;
        try expect_equal(floor, self.radio.keys.?.frame_counter);
        try expect_equal(current.mKeyMaterial.mKey.m8, self.radio.keys.?.current);
        try expect_equal(floor, self.radio.last_raise);
        try expect_equal(floor, self.radio.raised_at_key_install);
        try expect_equal(@as(usize, 1), self.key_stores);
    }
}

test "a counter set with no key waits for storage and keeps the installed key" {
    var self: Test = .{};
    try enter(&self, .sleep);
    const instance = self.instance();
    plat.otPlatRadioSetMacKey(instance, 1, 6, &mac_key, &mac_key, &mac_key, c.OT_KEY_TYPE_LITERAL_KEY);
    self.adapter.initialized = true;
    plat.otPlatRadioSetMacFrameCounter(instance, 5);
    try expect_equal(@as(u32, 0), self.radio.raised);
    try expect(self.adapter.wake.load(.acquire));
    try expect_equal(@as(c.otError, c.OT_ERROR_NONE), plat.otPlatRadioTransmit(instance, self.tx_frame()));
    try expect(self.radio.tx_request == null);
    self.process();
    try expect_equal(@as(usize, 1), self.key_stores);
    try expect_equal(@as(u32, 5), self.radio.raised);
    try expect_equal(@as(u8, 6), self.radio.keys.?.index);
    try expect(self.radio.tx_request != null);
}

test "destinationless filtering is configured before initial and recovery enable" {
    var self: Test = .{};
    try enter(&self, .receive);
    try expect(self.radio.filter_at_enable);
    try expect_equal(@as(usize, 1), self.radio.filter_calls);
    self.radio.inject_fault(1);
    try expect(!self.radio.accept_unaddressed);
    self.process();
    try expect_equal(@as(usize, 2), self.radio.enable_calls);
    try expect_equal(@as(usize, 2), self.radio.filter_calls);
    try expect(self.radio.filter_at_enable);
}

test "a fault after the drain defers staged work and keeps its wake" {
    for ([_]bool{ false, true }) |expired| {
        var self: Test = .{};
        try enter(&self, .tx_staged);
        self.radio.tx_result = {};
        const attempts = self.radio.transmit_calls;
        if (expired) self.radio.tick = self.adapter.next_deadline_us().?;
        self.radio.fault_on_empty_poll = true;
        self.process();
        try expect(self.radio.tx_request == null);
        try expect_equal(attempts, self.radio.transmit_calls);
        try expect_equal(@as(usize, 0), self.count);
        try expect(self.adapter.wake.load(.acquire));

        self.radio.events = &.{.{ .rx = rx }};
        self.process();
        try expect_equal(@as(usize, 2), self.radio.enable_calls);
        try expect(self.reports[0] == .rx);
        if (expired) {
            try expect_equal(@as(usize, 2), self.count);
            try expect_equal(@as(c.otError, c.OT_ERROR_CHANNEL_ACCESS_FAILURE), self.reports[1].tx.err);
        } else {
            try expect_equal(@as(usize, 1), self.count);
            try expect(self.radio.tx_request != null);
        }
    }
}

test "RSSI retries an unsettled receiver only within budget and without a fault" {
    var self: Test = .{};
    try enter(&self, .receive);
    self.radio.time_step = 100;
    self.radio.rssi_invalid_state = 2;
    try expect_equal(@as(i8, -15), plat.otPlatRadioGetRssi(self.instance()));
    try expect_equal(@as(usize, 3), self.radio.rssi_calls);

    self.radio.rssi_invalid_state = 20;
    try expect_equal(@as(i8, c.OT_RADIO_RSSI_INVALID), plat.otPlatRadioGetRssi(self.instance()));
    try expect_equal(@as(usize, 13), self.radio.rssi_calls);

    self.radio.inject_fault(1);
    try expect_equal(@as(i8, c.OT_RADIO_RSSI_INVALID), plat.otPlatRadioGetRssi(self.instance()));
    try expect_equal(@as(usize, 13), self.radio.rssi_calls);
}

/// Asserts in every build mode, inside callbacks that cannot return an error.
fn check(ok: bool) void {
    if (!ok) @panic("check failed in a callback");
}
