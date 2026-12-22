//! `Application` over `FakeBackend`: the cells of zigbee-api.md tables 3, 4
//! and 8, the Default Response rule of table 6, and send correlation.
const std = @import("std");
const testing = std.testing;
const zcl = @import("zcl.zig");
const codec = zcl.codec;
const foundation = zcl.foundation;
const clusters = zcl.clusters;
const dev = @import("device.zig");
const app = @import("application.zig");
const FakeBackend = @import("testing.zig").FakeBackend;

// ---------------------------------------------------------------- the device

const custom_id: u16 = 0xfc00;
const vendor: u16 = 0x1234;

const custom = struct {
    const level = zcl.attribute(u8, .{ .cluster = custom_id, .id = 0x0000, .name = "level", .data_type = .uint8, .access = .rwp, .mandatory = true, .default = 1, .min = 1, .max = 9 });
    const label = zcl.attribute(zcl.String(8), .{ .cluster = custom_id, .id = 0x0001, .name = "label", .data_type = .string, .access = .rw });
    const scale = zcl.attribute(f32, .{ .cluster = custom_id, .id = 0x0002, .name = "scale", .data_type = .single, .access = .rw, .min = 0, .max = 100 });
    const set_level: zcl.Command = .{ .cluster = custom_id, .id = 0x00, .name = "set_level", .Payload = struct { level: u8 }, .fields = &.{.uint8} };
    const ping: zcl.Command = .{ .cluster = custom_id, .id = 0x01, .name = "ping" };
    const query: zcl.Command = .{ .cluster = custom_id, .id = 0x02, .name = "query" };
    const query_response: zcl.Command = .{ .cluster = custom_id, .id = 0x02, .side = .client, .name = "query_response", .Payload = struct { value: u16 }, .fields = &.{.uint16}, .response_to = 0x02 };
    const blob: zcl.Command = .{ .cluster = custom_id, .id = 0x03, .name = "blob", .Payload = struct { data: zcl.Bytes(32) }, .fields = &.{.octstr} };
    const optional: zcl.Command = .{ .cluster = custom_id, .id = 4, .name = "optional", .Payload = struct { first: ?u8 = null, second: ?u8 = null }, .fields = &.{ .uint8, .uint8 } };
    const cluster: zcl.Cluster = .{
        .id = custom_id,
        .revision = 1,
        .name = "custom",
        .attributes = &.{ level, label, scale },
        .commands = &.{ set_level, ping, query, query_response, blob, optional },
    };
};

/// On/Off with one manufacturer-specific command: taken although the core
/// handles the cluster.
const vendor_flash: zcl.Command = .{ .cluster = 0x0006, .id = 0x80, .manufacturer = vendor, .name = "vendor_flash" };
const vendor_on_off: zcl.Cluster = blk: {
    var cluster = clusters.on_off.cluster;
    cluster.commands = cluster.commands ++ &[_]zcl.Command{vendor_flash};
    break :blk cluster;
};

fn light(comptime role: dev.Role) dev.Device {
    return .{ .role = role, .event_capacity = 24, .max_payload_len = 16, .endpoints = &.{
        .{
            .id = 1,
            .device_id = 0x0100,
            .servers = &.{
                clusters.basic.instance(.{ .power_source = .mains_single_phase }),
                clusters.identify.instance(.{}),
                dev.instance(vendor_on_off, .server, .{}),
                dev.instance(custom.cluster, .server, .{ .label = .init(""), .scale = 50 }).handled_by(.application),
            },
            .clients = &.{
                clusters.on_off.client(),
                dev.instance(custom.cluster, .client, .{}).handled_by(.application),
            },
        },
        .{ .id = 2, .device_id = 0x0302, .servers = &.{clusters.temperature_measurement.instance(.{})} },
    } };
}

const peer: app.Address = .{ .short = 0x4321, .endpoint = 7 };
const network: app.NetworkInfo = .{ .role = .router, .short_address = 0x1111, .pan_id = 0x2222, .extended_pan_id = 0x33, .channel = 15 };

// ---------------------------------------------------------------- the handler

const Recorded = union(enum) {
    network: app.NetworkEvent,
    sent: app.Sent,
    changed: struct { key: dev.AttributeKey, value: [app.max_frame_len]u8, len: usize },
    command: struct { command: u8, tsn: u8, endpoint: u8, origin: app.Origin },
    response: struct { send_id: ?app.SendId, kind: std.meta.Tag(@FieldType(app.Response, "body")), command: u8 },
    report: struct { cluster: u16, records: usize },
};

const Recorder = struct {
    events: [64]Recorded = undefined,
    count: usize = 0,
    result: zcl.CommandResult = .{ .status = .success },
    /// Inside `command`, answer with `query_response` first.
    respond: bool = false,
    respond_error: ?anyerror = null,
    /// A call made from inside the handler, to check table 4's dispatching cells.
    reentry: ?anyerror = null,
    reenter: bool = false,
    set_in_handler: bool = false,
    /// Inside `network`, on this event, make `commission_request`.
    commission_on: ?std.meta.Tag(app.NetworkEvent) = null,
    commission_request: app.CommissionRequest = .initialize,
    commission_result: ?(app.CommissionError!void) = null,

    fn add(self: *Recorder, event: Recorded) void {
        self.events[self.count] = event;
        self.count += 1;
    }

    pub fn network(self: *Recorder, a: anytype, event: app.NetworkEvent) void {
        self.add(.{ .network = event });
        if (self.reenter) {
            self.reentry = if (a.process()) |_| null else |err| err;
        }
        if (self.commission_on) |tag| if (tag == event) {
            self.commission_on = null;
            self.commission_result = a.commission(self.commission_request);
        };
    }

    pub fn sent(self: *Recorder, a: anytype, value: app.Sent) void {
        _ = a;
        self.add(.{ .sent = value });
    }

    pub fn attribute_changed(self: *Recorder, a: anytype, change: app.AttributeChange) void {
        _ = a;
        var recorded: Recorded = .{ .changed = .{ .key = change.key, .value = undefined, .len = change.value.len } };
        @memcpy(recorded.changed.value[0..change.value.len], change.value);
        self.add(recorded);
    }

    pub fn command(self: *Recorder, a: anytype, request: app.CommandRequest) zcl.CommandResult {
        self.add(.{ .command = .{ .command = request.command, .tsn = request.tsn, .endpoint = request.endpoint, .origin = request.origin } });
        if (self.set_in_handler) a.set(1, custom.level, 5) catch unreachable;
        if (self.respond) {
            if (a.respond(custom.query_response, .{ .value = 0xbeef })) |_| {} else |err| self.respond_error = err;
        }
        return self.result;
    }

    pub fn zcl_response(self: *Recorder, a: anytype, response: app.Response) void {
        _ = a;
        const answered: u8 = switch (response.body) {
            .default_response => |dr| dr.command,
            .cluster => |c| c.command,
            .global => |g| @backingInt(g.command),
        };
        self.add(.{ .response = .{ .send_id = response.send_id, .kind = response.body, .command = answered } });
    }

    pub fn report(self: *Recorder, a: anytype, value: app.Report) void {
        _ = a;
        var records = value.records();
        var count: usize = 0;
        while (records.next() catch null) |_| count += 1;
        self.add(.{ .report = .{ .cluster = value.cluster, .records = count } });
    }

    fn last(self: *const Recorder) Recorded {
        return self.events[self.count - 1];
    }

    fn networks(self: *const Recorder, out: []app.NetworkEvent) []app.NetworkEvent {
        var n: usize = 0;
        for (self.events[0..self.count]) |event| {
            if (event == .network) {
                out[n] = event.network;
                n += 1;
            }
        }
        return out[0..n];
    }
};

fn Fixture(comptime role: dev.Role, comptime options: app.Options(FakeBackend)) type {
    return struct {
        const App = app.Application(FakeBackend, Recorder, light(role));
        backend: FakeBackend = .{},
        recorder: Recorder = .{},
        app: App = .{},

        /// Initialized, started, and in `running` on a network.
        fn running(self: *@This()) !void {
            try self.app.init(&self.backend, &self.recorder, options);
            self.backend.inject_signal(.start);
            self.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = false } });
            try self.app.process();
            self.backend.network = network;
            self.recorder.count = 0;
            self.backend.commission_count = 0;
        }

        fn init(self: *@This()) !void {
            try self.app.init(&self.backend, &self.recorder, options);
        }
    };
}

const manual: app.Options(FakeBackend) = .{ .commissioning = .manual };
const auto: app.Options(FakeBackend) = .{};

fn indication(endpoint: u8, cluster: u16) app.Indication {
    return .{ .source = peer, .endpoint = endpoint, .cluster = cluster, .frame = &.{} };
}

fn to_server(command: u8, tsn: u8) codec.Header {
    return .{ .frame_type = .cluster, .tsn = tsn, .command = command };
}

fn expect_default_response(backend: *const FakeBackend, index: usize, command: u8, tsn: u8, status: zcl.Status) !void {
    try expect_default_response_to(backend, index, command, tsn, status, .{ .short = peer });
}

fn expect_default_response_to(backend: *const FakeBackend, index: usize, command: u8, tsn: u8, status: zcl.Status, destination: app.Destination) !void {
    const logged = &backend.sends[index];
    try testing.expectEqual(@as(?app.SendId, null), logged.send_id);
    const frame = logged.decoded();
    try testing.expectEqual(codec.FrameType.global, frame.header.frame_type);
    try testing.expectEqual(@as(u8, 0x0b), frame.header.command);
    try testing.expectEqual(tsn, frame.header.tsn);
    try testing.expect(frame.header.disable_default_response);
    const dr = try foundation.DefaultResponse.decode(frame.payload);
    try testing.expectEqual(command, dr.command);
    try testing.expectEqual(status, dr.status);
    try testing.expect(logged.destination.eql(destination));
}

// ---------------------------------------------------------------- table 4

test "table 4: uninitialized refuses every call but init" {
    var f: Fixture(.router, manual) = .{};
    try f.app.process();
    try testing.expectEqual(@as(u32, 0), f.backend.processes);
    try testing.expectEqual(@as(?u64, null), f.app.next_deadline());
    try testing.expectError(error.NotStarted, f.app.get(1, custom.level));
    try testing.expectError(error.NotStarted, f.app.set(1, custom.level, 2));
    try testing.expectError(error.NotStarted, f.app.send(1, clusters.on_off.commands.toggle, .{}, .bound));
    try testing.expectError(error.NotStarted, f.app.report(1, custom.level, .bound));
    try testing.expectError(error.NotStarted, f.app.commission(.initialize));
    try testing.expectError(error.NoRequest, f.app.respond(custom.query_response, .{ .value = 1 }));
    try testing.expectEqual(@as(?app.NetworkInfo, null), f.app.network_info());
    try testing.expectEqual(app.Counters{}, f.app.status());
    try f.app.deinit();
    try testing.expectEqual(@as(u32, 0), f.backend.deinits);
}

test "table 4: starting runs get and set, refuses sends and a second init" {
    var f: Fixture(.router, manual) = .{};
    try f.init();
    try testing.expectEqual(app.Phase.starting, f.app.phase_now());
    try testing.expectEqual(@as(u32, 1), f.backend.started);
    f.app.counters.dropped_frames = 7;
    try testing.expectError(error.Busy, f.init());
    try testing.expectEqual(@as(u32, 7), f.app.status().dropped_frames);
    try testing.expectEqual(@as(u8, 1), try f.app.get(1, custom.level));
    try f.app.set(1, custom.level, 3);
    try testing.expectEqual(@as(u8, 3), try f.app.get(1, custom.level));
    f.backend.network = network;
    try testing.expectError(error.NotOnNetwork, f.app.send(1, clusters.on_off.commands.toggle, .{}, .bound));
    try testing.expectError(error.NotOnNetwork, f.app.report(1, custom.level, .bound));
    try testing.expectEqual(@as(?app.NetworkInfo, null), f.app.network_info());
    try testing.expectEqual(@as(?u64, null), f.backend.deadline);
}

test "table 4: running sends only on a network; network_info follows the backend" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.network = null;
    try testing.expectError(error.NotOnNetwork, f.app.send(1, clusters.on_off.commands.toggle, .{}, .bound));
    try testing.expectEqual(@as(?app.NetworkInfo, null), f.app.network_info());
    f.backend.network = network;
    _ = try f.app.send(1, clusters.on_off.commands.toggle, .{}, .bound);
    try testing.expectEqual(network, f.app.network_info().?);
}

test "table 4: init, process and deinit return Busy from inside the handler" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.recorder.reenter = true;
    f.backend.inject_signal(.parent_lost);
    try f.app.process();
    try testing.expectEqual(@as(?anyerror, error.Busy), f.recorder.reentry);
}

test "table 4: deinitialized keeps the counters and needs a re-initialized node" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.inject_signal(.{ .device_announced = .{ .short_address = 1, .ieee = 2 } });
    try f.app.deinit();
    try testing.expectEqual(app.Phase.deinitialized, f.app.phase_now());
    try testing.expectEqual(@as(u32, 1), f.backend.deinits);
    try testing.expectError(error.NotStarted, f.app.get(1, custom.level));
    try testing.expectError(error.NotStarted, f.app.commission(.initialize));
    try testing.expectEqual(@as(?u64, null), f.app.next_deadline());
    try f.app.process();
    try f.app.deinit();
    try testing.expectEqual(@as(u32, 1), f.backend.deinits);
    f.app.counters.dropped_frames = 7;
    try testing.expectError(error.Busy, f.init());
    try testing.expectEqual(@as(u32, 7), f.app.status().dropped_frames);
    f.backend.node_ready = true;
    try f.init();
    try testing.expectEqual(app.Phase.starting, f.app.phase_now());
    // A successful init starts the new session's counters at zero.
    try testing.expectEqual(@as(u32, 0), f.app.status().dropped_frames);
}

test "init failures leave the application where it was" {
    var f: Fixture(.router, manual) = .{};
    f.backend.configure_error = error.Failure;
    try testing.expectError(error.Failure, f.init());
    try testing.expectEqual(app.Phase.uninitialized, f.app.phase_now());
    f.backend.configure_error = null;
    f.backend.start_fails = true;
    try testing.expectError(error.Failure, f.init());
    try testing.expectEqual(app.Phase.uninitialized, f.app.phase_now());
    try testing.expectEqual(@as(u32, 1), f.backend.deinits);
}

// ---------------------------------------------------------------- table 3: signals

test "table 3: start signal in starting records initialize (.auto) or reports ready (.manual)" {
    var a: Fixture(.router, auto) = .{};
    try a.init();
    a.backend.inject_signal(.start);
    try a.app.process();
    try testing.expectEqual(@as(usize, 1), a.backend.commission_count);
    try testing.expectEqual(app.CommissionRequest.initialize, a.backend.commissions[0]);
    try testing.expectEqual(@as(usize, 0), a.recorder.count);

    var m: Fixture(.router, manual) = .{};
    try m.init();
    m.backend.inject_signal(.start);
    try m.app.process();
    try testing.expectEqual(@as(usize, 0), m.backend.commission_count);
    try testing.expectEqual(app.NetworkEvent.ready, m.recorder.last().network);
}

test "table 3: BDB initialization moves starting to running, or reports the failure" {
    var f: Fixture(.router, manual) = .{};
    try f.init();
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .no_network }, .factory_new = true } });
    try f.app.process();
    try testing.expectEqual(app.Phase.starting, f.app.phase_now());
    const failed = f.recorder.last().network.commissioning_failed;
    try testing.expectEqual(app.CommissionStep.initialize, failed.step);
    try testing.expectEqual(app.BdbStatus.no_network, failed.reason.status.status);
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = true } });
    try f.app.process();
    try testing.expectEqual(app.Phase.running, f.app.phase_now());
    try testing.expect(f.recorder.last().network.started.factory_new);
    // In running, after our own initialize, the phase stays running.
    try f.app.commission(.initialize);
    try f.app.process();
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .failure, .code = 0x1234 }, .factory_new = false } });
    try f.app.process();
    try testing.expectEqual(app.Phase.running, f.app.phase_now());
    try testing.expectEqual(@as(u32, 0x1234), f.recorder.last().network.commissioning_failed.reason.status.code);
}

test "table 3: formation, steering, permit join, leave and parent loss are ignored in starting" {
    var f: Fixture(.router, manual) = .{};
    try f.init();
    f.backend.inject_signal(.{ .formed = .{ .status = .success } });
    f.backend.inject_signal(.{ .steered = .{ .status = .success } });
    f.backend.inject_signal(.{ .permit_join = .{ .seconds = 30 } });
    f.backend.inject_signal(.left);
    f.backend.inject_signal(.parent_lost);
    f.backend.inject_signal(.{ .device_announced = .{ .short_address = 1, .ieee = 2 } });
    f.backend.inject_signal(.{ .child_left = .{ .ieee = 2 } });
    try f.app.process();
    try testing.expectEqual(@as(usize, 0), f.recorder.count);
}

test "table 3: network signals in running become events, flags before the ring in row order" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.inject_signal(.{ .device_announced = .{ .short_address = 0x99, .ieee = 0xaa } });
    f.backend.inject_signal(.parent_lost);
    f.backend.inject_signal(.left);
    f.backend.inject_signal(.{ .permit_join = .{ .seconds = 10 } });
    f.backend.inject_signal(.{ .permit_join = .{ .seconds = 20 } });
    f.backend.inject_signal(.{ .steered = .{ .status = .success } });
    f.backend.inject_signal(.{ .formed = .{ .status = .formation_failure } });
    f.backend.inject_signal(.{ .child_left = .{ .ieee = 0xbb } });
    try f.app.process();
    var buffer: [16]app.NetworkEvent = undefined;
    const events = f.recorder.networks(&buffer);
    try testing.expectEqual(@as(usize, 7), events.len);
    try testing.expectEqual(app.CommissionStep.form, events[0].commissioning_failed.step);
    try testing.expectEqual(app.NetworkEvent.joined, events[1]);
    try testing.expectEqual(@as(u8, 20), events[2].permit_join.seconds);
    try testing.expectEqual(app.NetworkEvent.left, events[3]);
    try testing.expectEqual(app.NetworkEvent.parent_lost, events[4]);
    try testing.expectEqual(@as(u16, 0x99), events[5].device_announced.short_address);
    try testing.expectEqual(@as(u64, 0xbb), events[6].child_left.ieee);
}

test "table 3: parent_lost is one event per process call that drains it, never coalesced across calls" {
    var f: Fixture(.end_device, manual) = .{};
    try f.running();
    // The core repeats the signal at every failed keep-alive while the parent
    // stays silent, and raises nothing when it answers again: each signal a
    // later process call drains is its own event.
    f.backend.inject_signal(.parent_lost);
    try f.app.process();
    f.backend.inject_signal(.parent_lost);
    try f.app.process();
    // Two before one drain are one flag, so one event.
    f.backend.inject_signal(.parent_lost);
    f.backend.inject_signal(.parent_lost);
    try f.app.process();
    var buffer: [8]app.NetworkEvent = undefined;
    const events = f.recorder.networks(&buffer);
    try testing.expectEqual(@as(usize, 3), events.len);
    for (events) |event| try testing.expectEqual(app.NetworkEvent.parent_lost, event);
}

test "table 3: device events are dropped and counted when the ring is full" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    for (0..30) |i| f.backend.inject_signal(.{ .device_announced = .{ .short_address = @intCast(i), .ieee = i } });
    try f.app.process();
    try testing.expectEqual(@as(usize, 24), f.recorder.count);
    try testing.expectEqual(@as(u32, 6), f.app.status().dropped_device_events);
}

// ---------------------------------------------------------------- table 3: attributes

fn level_key() dev.AttributeKey {
    return dev.AttributeKey.of(1, custom.level);
}

test "table 3: a remote change is queued with the value read at dispatch, coalesced per key" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.remote_write(level_key(), &.{4});
    f.backend.remote_write(level_key(), &.{6});
    f.backend.remote_write(dev.AttributeKey.of(1, clusters.on_off.attributes.on_off), &.{1});
    try f.app.process();
    try testing.expectEqual(@as(usize, 2), f.recorder.count);
    const first = f.recorder.events[0].changed;
    try testing.expect(first.key.eql(level_key()));
    try testing.expectEqualSlices(u8, &.{6}, first.value[0..first.len]);
    const change: app.AttributeChange = .{ .key = first.key, .data_type = .uint8, .value = first.value[0..first.len] };
    try testing.expectEqual(@as(?u8, 6), change.as(1, custom.level));
    try testing.expectEqual(@as(?u8, null), change.as(2, custom.level));
    try testing.expectEqual(@as(?bool, null), change.as(1, clusters.on_off.attributes.on_off));
}

test "table 3: set produces no change event; undeclared keys are ignored" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    try f.app.set(1, custom.level, 7);
    f.backend.inject(.{ .attribute_changed = dev.AttributeKey.of(2, custom.level) });
    try f.app.process();
    try testing.expectEqual(@as(usize, 0), f.recorder.count);
    // A set from inside the handler is not news either.
    f.recorder.set_in_handler = true;
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.ping.id, 1), &.{});
    try f.app.process();
    for (f.recorder.events[0..f.recorder.count]) |event| try testing.expect(event != .changed);
}

test "table 3: with the ring full, the latest value per attribute is still delivered" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    for (0..24) |i| f.backend.inject_signal(.{ .device_announced = .{ .short_address = @intCast(i), .ieee = i } });
    f.backend.remote_write(level_key(), &.{2});
    f.backend.remote_write(level_key(), &.{8});
    try f.app.process();
    try testing.expectEqual(@as(usize, 25), f.recorder.count);
    const change = f.recorder.last().changed;
    try testing.expectEqualSlices(u8, &.{8}, change.value[0..change.len]);
    try testing.expectEqual(@as(u32, 1), f.app.status().attribute_overflows);
}

test "set maps backend statuses and refuses values outside the declared range" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    try testing.expectError(error.InvalidValue, f.app.set(1, custom.level, 10));
    // NaN lies inside no declared range; the default is not NaN.
    try testing.expectError(error.InvalidValue, f.app.set(1, custom.scale, std.math.nan(f32)));
    try testing.expectError(error.InvalidValue, f.app.set(1, custom.scale, std.math.inf(f32)));
    f.backend.write_status = .read_only;
    try testing.expectError(error.Failure, f.app.set(1, custom.level, 2));
    f.backend.write_status = .unsupported_attribute;
    try testing.expectError(error.UnsupportedAttribute, f.app.set(1, custom.level, 2));
    f.backend.write_status = .invalid_value;
    try testing.expectError(error.InvalidValue, f.app.set(1, custom.level, 2));
    f.backend.write_status = null;
    try f.app.set(1, custom.label, .init("lamp"));
    const label = try f.app.get(1, custom.label);
    try testing.expectEqualStrings("lamp", label.data[0..label.len]);
    try testing.expectEqual(@as(i16, -0x8000), try f.app.get(2, clusters.temperature_measurement.attributes.measured_value));
}

// ---------------------------------------------------------------- table 3: frames, table 6: Default Response

test "table 3: application commands are taken in starting and owed FAILURE, sent at the end of process" {
    var f: Fixture(.router, manual) = .{};
    try f.init();
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.ping.id, 9), &.{});
    try f.app.process();
    try testing.expect(f.backend.taken[0]);
    try testing.expectEqual(@as(usize, 0), f.recorder.count);
    try testing.expectEqual(@as(usize, 1), f.backend.send_count);
    try expect_default_response(&f.backend, 0, custom.ping.id, 9, .failure);
    try testing.expectEqual(app.Counters{}, f.app.status());
}

test "table 3: frames on the core's clusters are left to the core" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.inject_frame(indication(1, 0x0006), to_server(clusters.on_off.commands.toggle.id, 1), &.{});
    f.backend.inject_frame(indication(1, 0x0006), .{ .frame_type = .global, .tsn = 2, .command = 0x00 }, &.{ 0, 0 });
    f.backend.inject_frame(indication(2, custom_id), to_server(custom.ping.id, 3), &.{});
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.ping.id, 4), &.{});
    try f.app.process();
    try testing.expectEqualSlices(bool, &.{ false, false, false, true }, f.backend.taken[0..4]);
    try testing.expectEqual(@as(usize, 1), f.recorder.count);
}

test "table 3: a manufacturer-specific command on a core cluster is taken; others with a code are not" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    var header = to_server(vendor_flash.id, 5);
    header.manufacturer = vendor;
    f.backend.inject_frame(indication(1, 0x0006), header, &.{});
    header.manufacturer = vendor + 1;
    f.backend.inject_frame(indication(1, 0x0006), header, &.{});
    try f.app.process();
    try testing.expectEqualSlices(bool, &.{ true, false }, f.backend.taken[0..2]);
    try testing.expectEqual(vendor_flash.id, f.recorder.last().command.command);
}

test "table 6: Default Response by status and Disable Default Response" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    // Success, DDR clear: SUCCESS goes back with the request's TSN.
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.set_level.id, 20), &.{3});
    try f.app.process();
    try expect_default_response(&f.backend, 0, custom.set_level.id, 20, .success);
    try testing.expectEqual(@as(u8, 20), f.recorder.last().command.tsn);
    // Success, DDR set: nothing.
    var header = to_server(custom.set_level.id, 21);
    header.disable_default_response = true;
    f.backend.inject_frame(indication(1, custom_id), header, &.{3});
    try f.app.process();
    try testing.expectEqual(@as(usize, 1), f.backend.send_count);
    // An error status goes back even with DDR set.
    f.recorder.result = .{ .status = .invalid_value };
    header.tsn = 22;
    f.backend.inject_frame(indication(1, custom_id), header, &.{3});
    try f.app.process();
    try expect_default_response(&f.backend, 1, custom.set_level.id, 22, .invalid_value);
}

test "table 6: a cluster response suppresses the Default Response; .responded without one owes FAILURE" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.recorder.respond = true;
    f.recorder.result = .responded;
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.query.id, 30), &.{});
    try f.app.process();
    try testing.expectEqual(@as(?anyerror, null), f.recorder.respond_error);
    try testing.expectEqual(@as(usize, 1), f.backend.send_count);
    const response = &f.backend.sends[0];
    try testing.expect(response.send_id != null);
    const frame = response.decoded();
    try testing.expectEqual(codec.FrameType.cluster, frame.header.frame_type);
    try testing.expectEqual(codec.Direction.to_client, frame.header.direction);
    try testing.expectEqual(@as(u8, 30), frame.header.tsn);
    try testing.expect(frame.header.disable_default_response);
    try testing.expectEqualSlices(u8, &.{ 0xef, 0xbe }, frame.payload);
    try testing.expect(response.destination.eql(.{ .short = peer }));

    f.recorder.respond = false;
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.query.id, 31), &.{});
    try f.app.process();
    try expect_default_response(&f.backend, 1, custom.query.id, 31, .failure);
}

test "table 6: undeclared and malformed commands are answered without the handler" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.inject_frame(indication(1, custom_id), to_server(0x7f, 40), &.{});
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.set_level.id, 41), &.{});
    try f.app.process();
    try testing.expectEqualSlices(bool, &.{ true, true }, f.backend.taken[0..2]);
    try testing.expectEqual(@as(usize, 0), f.recorder.count);
    try expect_default_response(&f.backend, 0, 0x7f, 40, .unsupported_cluster_command);
    try expect_default_response(&f.backend, 1, custom.set_level.id, 41, .malformed_command);
}

test "table 6: a malformed cluster response is answered MALFORMED_COMMAND and never reaches zcl_response" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    _ = try f.app.send(1, custom.query, .{}, .{ .short = peer });
    const tsn = f.backend.sends[0].tsn;
    // `query_response` carries a uint16: none, or one byte of it, is malformed.
    var header: codec.Header = .{ .frame_type = .cluster, .direction = .to_client, .tsn = tsn, .command = custom.query_response.id };
    f.backend.inject_frame(indication(1, custom_id), header, &.{});
    f.backend.inject_frame(indication(1, custom_id), header, &.{1});
    // An error status goes back even with Disable Default Response set.
    header.disable_default_response = true;
    f.backend.inject_frame(indication(1, custom_id), header, &.{});
    // Never to a group.
    var group = indication(1, custom_id);
    group.origin = .{ .group = 3 };
    f.backend.inject_frame(group, header, &.{});
    try f.app.process();
    try testing.expectEqualSlices(bool, &.{ true, true, true, true }, f.backend.taken[0..4]);
    for (f.recorder.events[0..f.recorder.count]) |event| try testing.expect(event != .response);
    try testing.expectEqual(@as(usize, 4), f.backend.send_count);
    for (1..4) |i| try expect_default_response(&f.backend, i, custom.query_response.id, tsn, .malformed_command);
}

test "a handler without `command` answers UNSUP_COMMAND" {
    const Quiet = struct {};
    const App = app.Application(FakeBackend, Quiet, light(.router));
    var backend: FakeBackend = .{};
    var quiet: Quiet = .{};
    var a: App = .{};
    try a.init(&backend, &quiet, manual);
    backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = false } });
    try a.process();
    backend.inject_frame(indication(1, custom_id), to_server(custom.ping.id, 50), &.{});
    try a.process();
    try expect_default_response(&backend, 0, custom.ping.id, 50, .unsupported_cluster_command);
}

test "respond refuses outside the request and for another cluster's response" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    try testing.expectError(error.NoRequest, f.app.respond(custom.query_response, .{ .value = 1 }));
    try testing.expectError(error.NoRequest, f.app.respond(clusters.identify.commands.identify_query_response, .{ .timeout = 1 }));
}

test "table 3: a full ring or an oversized payload owes INSUFFICIENT_SPACE; a full owed list drops" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const big: [17]u8 = @splat(1);
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.blob.id, 60), &big);
    for (0..24) |i| f.backend.inject_signal(.{ .device_announced = .{ .short_address = @intCast(i), .ieee = i } });
    for (0..4) |i| f.backend.inject_frame(indication(1, custom_id), to_server(custom.ping.id, @intCast(61 + i)), &.{});
    try f.app.process();
    try testing.expectEqualSlices(bool, &.{ true, true, true, true, true }, f.backend.taken[0..5]);
    try testing.expectEqual(@as(usize, 4), f.backend.send_count);
    try expect_default_response(&f.backend, 0, custom.blob.id, 60, .insufficient_space);
    for (1..4) |i| try expect_default_response(&f.backend, i, custom.ping.id, @intCast(60 + i), .insufficient_space);
    try testing.expectEqual(@as(u32, 5), f.app.status().dropped_commands);
    try testing.expectEqual(@as(u32, 1), f.app.status().unanswered_commands);
}

test "a Default Response the backend refuses is dropped and counted" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.refuse_untracked = true;
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.ping.id, 70), &.{});
    try f.app.process();
    try testing.expectEqual(@as(u32, 1), f.app.status().refused_responses);
}

test "table 3: Report Attributes and global responses are queued and left to the core" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    var record: [8]u8 = undefined;
    const n = try foundation.encode_report_record(0x0000, .int16, @as(i16, 2150), &record);
    var header: codec.Header = .{ .frame_type = .global, .direction = .to_client, .tsn = 1, .command = 0x0a };
    f.backend.inject_frame(indication(1, 0x0402), header, record[0..n]);
    header.command = 0x01;
    f.backend.inject_frame(indication(1, 0x0006), header, &.{ 0x00, 0x00, 0x00, 0x10, 0x01 });
    header.command = 0x0b;
    f.backend.inject_frame(indication(1, 0x0006), header, &.{ 0x02, 0x00 });
    try f.app.process();
    try testing.expectEqualSlices(bool, &.{ false, false, false }, f.backend.taken[0..3]);
    try testing.expectEqual(@as(usize, 3), f.recorder.count);
    try testing.expectEqual(@as(usize, 1), f.recorder.events[0].report.records);
    try testing.expectEqual(.global, f.recorder.events[1].response.kind);
    try testing.expectEqual(@as(?app.SendId, null), f.recorder.events[1].response.send_id);
    try testing.expectEqual(.default_response, f.recorder.events[2].response.kind);
}

test "table 3: reports are dropped and counted when the ring is full or the payload over the bound" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    for (0..24) |i| f.backend.inject_signal(.{ .device_announced = .{ .short_address = @intCast(i), .ieee = i } });
    const header: codec.Header = .{ .frame_type = .global, .direction = .to_client, .tsn = 1, .command = 0x0a };
    f.backend.inject_frame(indication(1, 0x0402), header, &.{ 0, 0, 0x29, 1, 0 });
    try f.app.process();
    const big: [17]u8 = @splat(0);
    f.backend.inject_frame(indication(1, 0x0402), header, &big);
    try f.app.process();
    try testing.expectEqualSlices(bool, &.{ false, false }, f.backend.taken[0..2]);
    try testing.expectEqual(@as(u32, 2), f.app.status().dropped_frames);
}

test "table 3: malformed Report Attributes and global responses are left to the core without reaching the handler" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const Case = struct { command: foundation.Command, payload: []const u8 };
    const malformed = [_]Case{
        .{ .command = .report_attributes, .payload = &.{} },
        // An int16 record one byte short.
        .{ .command = .report_attributes, .payload = &.{ 0, 0, 0x29, 1 } },
        .{ .command = .read_attributes_response, .payload = &.{} },
        // SUCCESS with a boolean type and no value.
        .{ .command = .read_attributes_response, .payload = &.{ 0, 0, 0, 0x10 } },
        .{ .command = .write_attributes_response, .payload = &.{} },
        // A failed write without its attribute identifier.
        .{ .command = .write_attributes_response, .payload = &.{0x86} },
        .{ .command = .configure_reporting_response, .payload = &.{} },
        .{ .command = .configure_reporting_response, .payload = &.{ 0x86, 0 } },
        .{ .command = .default_response, .payload = &.{0x02} },
    };
    for (malformed, 0..) |case, i| {
        f.backend.inject_frame(indication(1, 0x0006), .{ .frame_type = .global, .direction = .to_client, .tsn = @intCast(i), .command = @backingInt(case.command) }, case.payload);
    }
    // A single SUCCESS record is a whole Write Attributes or Configure Reporting response.
    f.backend.inject_frame(indication(1, 0x0006), .{ .frame_type = .global, .direction = .to_client, .tsn = 20, .command = 0x04 }, &.{0});
    f.backend.inject_frame(indication(1, 0x0006), .{ .frame_type = .global, .direction = .to_client, .tsn = 21, .command = 0x07 }, &.{0});
    try f.app.process();
    for (f.backend.taken[0 .. malformed.len + 2]) |taken| try testing.expect(!taken);
    try testing.expectEqual(@as(usize, 2), f.recorder.count);
    try testing.expectEqual(@as(u8, 0x04), f.recorder.events[0].response.command);
    try testing.expectEqual(@as(u8, 0x07), f.recorder.events[1].response.command);
    try testing.expectEqual(@as(usize, 0), f.backend.send_count);
    try testing.expectEqual(app.Counters{}, f.app.status());
}

// ---------------------------------------------------------------- sends

const toggle = clusters.on_off.commands.toggle;
const ok: app.Outcome = .{ .status = .{ .status = .success } };

fn sents(recorder: *const Recorder, out: []app.Sent) []app.Sent {
    var n: usize = 0;
    for (recorder.events[0..recorder.count]) |event| {
        if (event == .sent) {
            out[n] = event.sent;
            n += 1;
        }
    }
    return out[0..n];
}

test "sends: each destination of a bound send is answered, out of order, with the remaining count" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.bound_destinations = 3;
    const first = try f.app.send(1, toggle, .{}, .bound);
    const second = try f.app.send(1, custom.query, .{}, .{ .short = peer });
    try testing.expect(first != second);
    try testing.expectEqual(@as(usize, 4), f.backend.send_count);
    const tsn0 = f.backend.sends[0].tsn;
    try testing.expect(f.backend.sends[3].tsn != tsn0);
    const frame = f.backend.sends[0].decoded();
    try testing.expectEqual(codec.Direction.to_server, frame.header.direction);
    try testing.expect(!frame.header.disable_default_response);
    try testing.expectEqual(@as(u16, 0x0104), f.backend.sends[0].profile);
    f.backend.confirm_send(3, ok);
    f.backend.confirm_send(2, .{ .status = .{ .status = .mac_no_ack } });
    f.backend.confirm_send(0, ok);
    f.backend.confirm_send(1, ok);
    try f.app.process();
    var buffer: [8]app.Sent = undefined;
    const events = sents(&f.recorder, &buffer);
    try testing.expectEqual(@as(usize, 4), events.len);
    try testing.expectEqual(second, events[0].id);
    try testing.expectEqual(@as(u16, 0), events[0].remaining);
    try testing.expectEqual(first, events[1].id);
    try testing.expectEqual(@as(u16, 2), events[1].remaining);
    try testing.expectEqual(app.ApsStatus.mac_no_ack, events[1].outcome.status.status);
    try testing.expectEqual(@as(u16, 1), events[2].remaining);
    try testing.expectEqual(@as(u16, 0), events[3].remaining);
    try testing.expectEqual(@as(usize, 0), f.backend.forwarded_confirmations);
    // A confirmation that matches none of ours is forwarded.
    f.backend.confirm_send(0, ok);
    try f.app.process();
    try testing.expectEqual(@as(usize, 1), f.backend.forwarded_confirmations);
}

test "sends: a refused first destination fails with no events; later refusals are `refused` events" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.refuse_first = true;
    try testing.expectError(error.Failure, f.app.send(1, toggle, .{}, .bound));
    try f.app.process();
    try testing.expectEqual(@as(usize, 0), f.recorder.count);
    f.backend.refuse_first = false;
    f.backend.refuse_rest = true;
    f.backend.bound_destinations = 3;
    const id = try f.app.send(1, toggle, .{}, .bound);
    try f.app.process();
    var buffer: [8]app.Sent = undefined;
    const refused = sents(&f.recorder, &buffer);
    try testing.expectEqual(@as(usize, 2), refused.len);
    try testing.expectEqual(id, refused[0].id);
    try testing.expectEqual(app.Outcome.refused, refused[0].outcome);
    try testing.expectEqual(@as(u16, 1), refused[1].remaining);
    f.backend.confirm_send(2, ok);
    try f.app.process();
    try testing.expectEqual(@as(u16, 0), f.recorder.last().sent.remaining);
}

test "sends: Busy when the slots or the ring reservation are full; bound limits" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.bound_destinations = 25;
    try testing.expectError(error.TooManyDestinations, f.app.send(1, toggle, .{}, .bound));
    f.backend.bound_destinations = 0;
    try testing.expectError(error.Failure, f.app.send(1, toggle, .{}, .bound));
    f.backend.bound_destinations = 10;
    _ = try f.app.send(1, toggle, .{}, .bound);
    _ = try f.app.send(1, toggle, .{}, .bound);
    try testing.expectError(error.Busy, f.app.send(1, toggle, .{}, .bound));
    _ = try f.app.send(1, toggle, .{}, .{ .group = 5 });
    _ = try f.app.send(1, toggle, .{}, .{ .broadcast = .{} });
    try testing.expectError(error.Busy, f.app.send(1, toggle, .{}, .{ .short = peer }));
    // Sends' confirmations are never dropped: the ring has room for each.
    for (0..f.backend.send_count) |i| f.backend.confirm_send(i, ok);
    for (0..4) |i| f.backend.inject_signal(.{ .device_announced = .{ .short_address = @intCast(i), .ieee = i } });
    try f.app.process();
    var buffer: [32]app.Sent = undefined;
    try testing.expectEqual(@as(usize, 22), sents(&f.recorder, &buffer).len);
    try testing.expectEqual(@as(u32, 2), f.app.status().dropped_device_events);
    // Completed sends free their slots.
    _ = try f.app.send(1, toggle, .{}, .{ .short = peer });
}

test "sends: Default and cluster responses carry the SendId they answer, also after the last confirmation" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const query = try f.app.send(1, custom.query, .{}, .{ .short = peer });
    const tsn = f.backend.sends[0].tsn;
    const on = try f.app.send(1, toggle, .{}, .{ .short = peer });
    const toggle_tsn = f.backend.sends[1].tsn;
    f.backend.confirm_send(0, ok);
    f.backend.confirm_send(1, ok);
    try f.app.process();
    // The cluster response arrives on our client instance, DDR clear: a Default Response goes back.
    f.backend.inject_frame(indication(1, custom_id), .{ .frame_type = .cluster, .direction = .to_client, .tsn = tsn, .command = custom.query_response.id }, &.{ 1, 0 });
    // A Default Response for the toggle, from the peer.
    f.backend.inject_frame(indication(1, 0x0006), .{ .frame_type = .global, .direction = .to_client, .tsn = toggle_tsn, .command = 0x0b }, &.{ toggle.id, 0x00 });
    // From another peer: no match.
    var other = indication(1, 0x0006);
    other.source.short = 0x7777;
    f.backend.inject_frame(other, .{ .frame_type = .global, .direction = .to_client, .tsn = toggle_tsn, .command = 0x0b }, &.{ toggle.id, 0x00 });
    try f.app.process();
    const responses = f.recorder.events[f.recorder.count - 3 .. f.recorder.count];
    try testing.expectEqual(@as(?app.SendId, query), responses[0].response.send_id);
    try testing.expectEqual(.cluster, responses[0].response.kind);
    try testing.expectEqual(@as(?app.SendId, on), responses[1].response.send_id);
    try testing.expectEqual(@as(?app.SendId, null), responses[2].response.send_id);
    try expect_default_response(&f.backend, 2, custom.query_response.id, tsn, .success);
}

test "sends: report is correlated by its SendId" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.bound_destinations = 2;
    const id = try f.app.report(1, custom.level, .bound);
    try testing.expectEqual(@as(usize, 2), f.backend.report_count);
    try testing.expect(f.backend.reports[0].request.key.eql(level_key()));
    f.backend.confirm_report(1, ok);
    f.backend.confirm_report(0, ok);
    try f.app.process();
    try testing.expectEqual(id, f.recorder.last().sent.id);
    try testing.expectEqual(@as(u16, 0), f.recorder.last().sent.remaining);
    f.backend.refuse_reports = true;
    try testing.expectError(error.Failure, f.app.report(1, custom.level, .bound));
}

test "sends: SendId and TSN skip values still in use across the wrap" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.app.next_tsn = 0xff;
    f.app.next_send_id = 0xffff;
    const a = try f.app.send(1, toggle, .{}, .{ .short = peer });
    try testing.expectEqual(@as(u8, 0xff), f.backend.sends[0].tsn);
    f.app.next_tsn = 0xff;
    f.app.next_send_id = 0xffff;
    const b = try f.app.send(1, toggle, .{}, .{ .short = peer });
    try testing.expect(a != b);
    try testing.expectEqual(@as(u8, 0x00), f.backend.sends[1].tsn);
    try testing.expectEqual(@as(u16, 0), @backingInt(b));
}

test "deinit answers queued confirmations, then cancels every outstanding destination" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.bound_destinations = 3;
    const id = try f.app.send(1, toggle, .{}, .bound);
    const single = try f.app.send(1, toggle, .{}, .{ .short = peer });
    f.backend.confirm_send(0, ok);
    try f.app.process();
    f.recorder.count = 0;
    f.backend.confirm_send(1, ok);
    f.backend.process();
    try f.app.deinit();
    var buffer: [8]app.Sent = undefined;
    const events = sents(&f.recorder, &buffer);
    try testing.expectEqual(@as(usize, 3), events.len);
    try testing.expectEqual(@as(u16, 1), events[0].remaining);
    try testing.expectEqual(ok, events[0].outcome);
    try testing.expectEqual(id, events[1].id);
    try testing.expectEqual(app.Outcome.cancelled, events[1].outcome);
    try testing.expectEqual(@as(u16, 0), events[1].remaining);
    try testing.expectEqual(single, events[2].id);
    try testing.expectEqual(app.Outcome.cancelled, events[2].outcome);
}

// ---------------------------------------------------------------- table 8: commissioning

fn last_commission(backend: *const FakeBackend) app.CommissionRequest {
    return backend.commissions[backend.commission_count - 1];
}

fn success(signal: enum { formed, steered }) app.Signal {
    return switch (signal) {
        .formed => .{ .formed = .{ .status = .success } },
        .steered => .{ .steered = .{ .status = .success } },
    };
}

test "auto policy: a factory-new coordinator initializes, forms, steers, then opens the network" {
    var f: Fixture(.coordinator, auto) = .{};
    try f.init();
    f.backend.inject_signal(.start);
    try f.app.process();
    try testing.expectEqual(app.CommissionRequest.initialize, last_commission(&f.backend));
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = true } });
    try f.app.process();
    try testing.expectEqual(app.CommissionRequest.form, last_commission(&f.backend));
    f.backend.inject_signal(success(.formed));
    try f.app.process();
    try testing.expectEqual(app.CommissionRequest.steer, last_commission(&f.backend));
    f.backend.inject_signal(success(.steered));
    try f.app.process();
    try testing.expectEqual(@as(usize, 3), f.backend.commission_count);
    // Network steering opens the network itself; the policy waits for it.
    f.backend.now_ms_value = app.permit_join_timeout_ms - 1;
    try f.app.process();
    try testing.expectEqual(@as(usize, 3), f.backend.commission_count);
    f.backend.now_ms_value = app.permit_join_timeout_ms;
    try f.app.process();
    try testing.expectEqual(@as(u8, 180), last_commission(&f.backend).permit_join.seconds);
    // The permit-join signal satisfies the expectation; nothing more is submitted.
    f.backend.inject_signal(.{ .permit_join = .{ .seconds = 180 } });
    try f.app.process();
    f.backend.now_ms_value += 10 * app.permit_join_timeout_ms;
    try f.app.process();
    try testing.expectEqual(@as(usize, 4), f.backend.commission_count);
    try testing.expectEqual(@as(?u64, null), f.app.next_deadline());
}

test "auto policy: steering's own permit join satisfies the coordinator; a zero-second one does not" {
    var f: Fixture(.coordinator, auto) = .{};
    try f.init();
    f.backend.inject_signal(.start);
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = false } });
    try f.app.process();
    // A restored coordinator opens the network straight away.
    try testing.expectEqual(@as(u8, 180), last_commission(&f.backend).permit_join.seconds);
    const count = f.backend.commission_count;
    f.backend.inject_signal(.{ .permit_join = .{ .seconds = 0 } });
    try f.app.process();
    f.backend.now_ms_value = app.permit_join_timeout_ms;
    try f.app.process();
    try testing.expectEqual(count + 1, f.backend.commission_count);
    try testing.expectEqual(@as(u8, 180), last_commission(&f.backend).permit_join.seconds);
}

test "auto policy: a router steers, retries a failure after retry_ms, across the u32 wrap" {
    var f: Fixture(.router, auto) = .{};
    f.backend.now_ms_value = 0xffff_ffff - 500;
    try f.init();
    f.backend.inject_signal(.start);
    try f.app.process();
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = true } });
    try f.app.process();
    try testing.expectEqual(app.CommissionRequest.steer, last_commission(&f.backend));
    f.backend.inject_signal(.{ .steered = .{ .status = .no_network } });
    try f.app.process();
    try testing.expectEqual(app.CommissionStep.steer, f.recorder.last().network.commissioning_failed.step);
    try testing.expectEqual(@as(usize, 2), f.backend.commission_count);
    f.backend.now_ms_value +%= app.retry_ms - 1;
    try f.app.process();
    try testing.expectEqual(@as(usize, 2), f.backend.commission_count);
    f.backend.now_ms_value +%= 1;
    try f.app.process();
    try testing.expectEqual(@as(usize, 3), f.backend.commission_count);
    try testing.expectEqual(app.CommissionRequest.steer, last_commission(&f.backend));
    f.backend.inject_signal(success(.steered));
    try f.app.process();
    try testing.expectEqual(app.NetworkEvent.joined, f.recorder.last().network);
    // A router does not open the network unless asked to.
    f.backend.now_ms_value +%= 10 * app.permit_join_timeout_ms;
    try f.app.process();
    try testing.expectEqual(@as(usize, 3), f.backend.commission_count);
}

test "auto policy: a refused submit is reported and retried" {
    var f: Fixture(.router, auto) = .{};
    try f.init();
    f.backend.refuse_commissions = 1;
    f.backend.inject_signal(.start);
    try f.app.process();
    try f.app.process();
    const failed = f.recorder.last().network.commissioning_failed;
    try testing.expectEqual(app.CommissionStep.initialize, failed.step);
    try testing.expect(failed.reason == .refused);
    try testing.expectEqual(@as(usize, 0), f.backend.commission_count);
    try testing.expectEqual(@as(?u64, app.retry_ms * 1000), f.app.next_deadline());
    f.backend.now_ms_value = app.retry_ms;
    try f.app.process();
    try testing.expectEqual(app.CommissionRequest.initialize, last_commission(&f.backend));
}

test "auto policy: a restored router with router_permit_join opens the network" {
    var f: Fixture(.router, .{ .commissioning = .{ .auto = .{ .router_permit_join = true, .permit_join_seconds = 60 } } }) = .{};
    try f.init();
    f.backend.inject_signal(.start);
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = false } });
    try f.app.process();
    try testing.expectEqual(@as(u8, 60), last_commission(&f.backend).permit_join.seconds);
}

test "auto policy: leaving re-initializes; leave without rejoin and factory reset stop the policy" {
    var f: Fixture(.router, auto) = .{};
    try f.running();
    f.backend.inject_signal(.left);
    try f.app.process();
    try testing.expectEqual(app.CommissionRequest.initialize, last_commission(&f.backend));

    try f.app.commission(.{ .leave = .{} });
    try f.app.process();
    try testing.expect(last_commission(&f.backend) == .leave);
    f.backend.inject_signal(.left);
    try f.app.process();
    const count = f.backend.commission_count;
    f.backend.now_ms_value += 10 * app.retry_ms;
    try f.app.process();
    try testing.expectEqual(count, f.backend.commission_count);
    try testing.expectEqual(@as(?u64, null), f.app.next_deadline());
    // The application restarts a stopped policy.
    try f.app.commission(.initialize);
    try testing.expectError(error.Busy, f.app.commission(.initialize));
    try f.app.process();
    try testing.expectEqual(app.CommissionRequest.initialize, last_commission(&f.backend));

    try f.app.commission(.factory_reset);
    try f.app.process();
    try testing.expect(last_commission(&f.backend) == .factory_reset);
    // T7: the core raises the leave signal and no start signal.
    f.recorder.count = 0;
    f.backend.inject_signal(.left);
    try f.app.process();
    try expect_networks(&f.recorder, &.{ .left, .ready });
    f.backend.now_ms_value += 10 * app.retry_ms;
    try f.app.process();
    try testing.expect(last_commission(&f.backend) == .factory_reset);
}

fn expect_networks(recorder: *const Recorder, expected: []const app.NetworkEvent) !void {
    var buffer: [16]app.NetworkEvent = undefined;
    const events = recorder.networks(&buffer);
    try testing.expectEqual(expected.len, events.len);
    for (expected, events) |want, got| try testing.expectEqual(want, got);
}

fn has_ready(recorder: *const Recorder) bool {
    for (recorder.events[0..recorder.count]) |event| {
        if (event == .network and event.network == .ready) return true;
    }
    return false;
}

test "table 3: after a factory reset, the core's leave signal alone brings left, then ready (T7)" {
    inline for (.{ manual, auto }) |options| {
        var f: Fixture(.router, options) = .{};
        try f.running();
        try f.app.commission(.factory_reset);
        try f.app.process();
        try testing.expect(last_commission(&f.backend) == .factory_reset);
        f.backend.network = null;
        f.backend.inject_signal(.left);
        try f.app.process();
        try expect_networks(&f.recorder, &.{ .left, .ready });
        // The stack waits for the application: nothing is submitted on its own.
        f.backend.now_ms_value += 10 * app.retry_ms;
        try f.app.process();
        try testing.expectEqual(@as(usize, 1), f.backend.commission_count);
        // Answering `ready` restarts commissioning.
        try f.app.commission(.initialize);
        try f.app.process();
        try testing.expectEqual(app.CommissionRequest.initialize, last_commission(&f.backend));
        f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = true } });
        try f.app.process();
        try testing.expect(f.recorder.last().network.started.factory_new);
        try expect_networks(&f.recorder, &.{ .left, .ready, .{ .started = .{ .factory_new = true } } });
    }
}

test "table 3: a start signal that follows the factory reset's leave adds no second ready" {
    // A core that raises the start signal too, with the leave or after it.
    inline for (.{ true, false }) |together| {
        var f: Fixture(.router, manual) = .{};
        try f.running();
        try f.app.commission(.factory_reset);
        try f.app.process();
        f.backend.inject_signal(.left);
        if (!together) try f.app.process();
        f.backend.inject_signal(.start);
        try f.app.process();
        try expect_networks(&f.recorder, &.{ .left, .ready });
    }
}

test "table 3: no ready without an accepted factory reset" {
    // A refused reset: the core raises nothing for it, and a later leave is not the reset's.
    var r: Fixture(.router, manual) = .{};
    try r.running();
    r.backend.refuse_commissions = 1;
    try r.app.commission(.factory_reset);
    try r.app.process();
    try r.app.process();
    r.backend.inject_signal(.left);
    try r.app.process();
    try testing.expect(!has_ready(&r.recorder));
    try testing.expectEqual(app.NetworkEvent.left, r.recorder.last().network);

    // A leave without rejoin is not a reset: `left` alone.
    var l: Fixture(.router, manual) = .{};
    try l.running();
    try l.app.commission(.{ .leave = .{} });
    try l.app.process();
    l.backend.inject_signal(.left);
    try l.app.process();
    try expect_networks(&l.recorder, &.{.left});

    // An application that commissioned again before the reset's leave arrived
    // is not waited for.
    var m: Fixture(.router, manual) = .{};
    try m.running();
    try m.app.commission(.factory_reset);
    try m.app.process();
    try m.app.commission(.initialize);
    try m.app.process();
    m.backend.inject_signal(.left);
    try m.app.process();
    try expect_networks(&m.recorder, &.{.left});
}

test "table 8: auto refusals; permit_join replaces a pending policy permit join" {
    var f: Fixture(.coordinator, auto) = .{};
    try testing.expectError(error.NotStarted, f.app.commission(.initialize));
    try f.init();
    try testing.expectError(error.Busy, f.app.commission(.steer));
    f.backend.inject_signal(.start);
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = false } });
    f.backend.refuse_commissions = 1;
    try f.app.process();
    // The policy's permit join was refused and waits for its retry.
    try testing.expectError(error.Busy, f.app.commission(.initialize));
    try testing.expectError(error.Busy, f.app.commission(.form));
    try f.app.commission(.{ .permit_join = .{ .seconds = 30 } });
    try testing.expectError(error.Busy, f.app.commission(.close_network));
    try f.app.process();
    try testing.expectEqual(@as(u8, 30), last_commission(&f.backend).permit_join.seconds);
    f.backend.now_ms_value = 10 * app.retry_ms;
    try f.app.process();
    try testing.expectEqual(@as(usize, 1), f.backend.commission_count);

    var r: Fixture(.router, auto) = .{};
    try r.running();
    try testing.expectError(error.Unsupported, r.app.commission(.form));
}

test "table 8: manual accepts one request at a time, only initialize while starting" {
    var f: Fixture(.router, manual) = .{};
    try f.init();
    try testing.expectError(error.Busy, f.app.commission(.steer));
    try f.app.commission(.initialize);
    try testing.expectError(error.Busy, f.app.commission(.initialize));
    try f.app.process();
    try testing.expectEqual(app.CommissionRequest.initialize, last_commission(&f.backend));
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = true } });
    try f.app.process();
    // Manual never commissions on its own.
    try testing.expectEqual(@as(usize, 1), f.backend.commission_count);
    try f.app.commission(.steer);
    try testing.expectError(error.Busy, f.app.commission(.{ .permit_join = .{ .seconds = 10 } }));
    f.backend.refuse_commissions = 1;
    try f.app.process();
    try f.app.process();
    try testing.expect(f.recorder.last().network.commissioning_failed.reason == .refused);
    try testing.expectEqual(app.CommissionStep.steer, f.recorder.last().network.commissioning_failed.step);
}

test "next_deadline: now with work pending, else the earliest of the backend and the policy" {
    var f: Fixture(.router, auto) = .{};
    try testing.expectEqual(@as(?u64, null), f.app.next_deadline());
    f.backend.now_us_value = 7_000_000;
    f.backend.now_ms_value = 7000;
    try f.init();
    try testing.expectEqual(@as(?u64, null), f.app.next_deadline());
    f.backend.inject_signal(.start);
    f.backend.process();
    try testing.expectEqual(@as(?u64, 7_000_000), f.app.next_deadline());
    f.backend.refuse_commissions = 1;
    try f.app.process();
    try f.app.process();
    try testing.expectEqual(@as(?u64, 7_000_000 + app.retry_ms * 1000), f.app.next_deadline());
    f.backend.deadline = 7_000_500;
    try testing.expectEqual(@as(?u64, 7_000_500), f.app.next_deadline());
}

test "table 6: no Default Response for a group or broadcast-address origin, in starting and on overflow too" {
    const origins = [_]app.Origin{
        .{ .group = 12 },
        .{ .broadcast = .{} },
        .{ .broadcast = .{ .address = 0xfffd, .broadcast_endpoint = true } },
    };
    inline for (.{ false, true }) |starting| {
        for (origins) |origin| {
            var f: Fixture(.router, manual) = .{};
            if (starting) try f.init() else try f.running();
            var dest = indication(1, custom_id);
            dest.origin = origin;
            for (0..30) |_| {
                f.backend.inject_frame(dest, to_server(custom.ping.id, 9), &.{});
                if (!starting) f.recorder.result = .{ .status = .failure };
            }
            try f.app.process();
            try testing.expectEqual(@as(usize, 0), f.backend.send_count);
            // A suppressed response still counts a capacity drop (table 3).
            try testing.expectEqual(@as(u32, if (starting) 0 else 6), f.app.status().dropped_commands);
            try testing.expectEqual(@as(u32, 0), f.app.status().unanswered_commands);
        }
    }
}

test "table 6: a unicast to the broadcast endpoint is a unicast, answered in starting and on overflow too" {
    const to_all: app.Origin = .{ .unicast = .{ .broadcast_endpoint = true } };
    // Running: the handler's status goes back, and SUCCESS unless Disable Default Response is set.
    {
        var f: Fixture(.router, manual) = .{};
        try f.running();
        var dest = indication(1, custom_id);
        dest.origin = to_all;
        f.backend.inject_frame(dest, to_server(custom.ping.id, 10), &.{});
        try f.app.process();
        try testing.expectEqual(@as(usize, 1), f.backend.send_count);
        try expect_default_response(&f.backend, 0, custom.ping.id, 10, .success);
        try testing.expectEqual(to_all, f.recorder.last().command.origin);
    }
    // Starting: owed FAILURE.
    {
        var f: Fixture(.router, manual) = .{};
        try f.init();
        var dest = indication(1, custom_id);
        dest.origin = to_all;
        f.backend.inject_frame(dest, to_server(custom.ping.id, 11), &.{});
        try f.app.process();
        try expect_default_response(&f.backend, 0, custom.ping.id, 11, .failure);
    }
    // Ring full: owed INSUFFICIENT_SPACE.
    {
        var f: Fixture(.router, manual) = .{};
        try f.running();
        for (0..24) |i| f.backend.inject_signal(.{ .device_announced = .{ .short_address = @intCast(i), .ieee = i } });
        var dest = indication(1, custom_id);
        dest.origin = to_all;
        f.backend.inject_frame(dest, to_server(custom.ping.id, 12), &.{});
        try f.app.process();
        try testing.expectEqual(@as(usize, 1), f.backend.send_count);
        try expect_default_response(&f.backend, 0, custom.ping.id, 12, .insufficient_space);
    }
}

test "a command request carries the indication's origin" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const origins = [_]app.Origin{
        .{ .unicast = .{} },
        .{ .unicast = .{ .broadcast_endpoint = true } },
        .{ .group = 0x1234 },
        .{ .broadcast = .{ .address = 0xfffc, .broadcast_endpoint = true } },
    };
    for (origins, 0..) |origin, i| {
        var dest = indication(1, custom_id);
        dest.origin = origin;
        f.backend.inject_frame(dest, to_server(custom.ping.id, @intCast(i)), &.{});
    }
    try f.app.process();
    try testing.expectEqual(origins.len, f.recorder.count);
    for (origins, f.recorder.events[0..origins.len]) |origin, event| try testing.expectEqual(origin, event.command.origin);
}

test "table 3: an indication without its frame is counted in dropped_frames and left to the core" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.inject(.{ .frame = .{ .indication = indication(1, custom_id), .len = 0, .data = undefined } });
    try f.app.process();
    try testing.expect(!f.backend.taken[0]);
    try testing.expectEqual(@as(usize, 0), f.recorder.count);
    try testing.expectEqual(@as(usize, 0), f.backend.send_count);
    try testing.expectEqual(@as(u32, 1), f.app.status().dropped_frames);
}

test "takes is a function of the declaration alone" {
    const device = comptime light(.router);
    try testing.expect(dev.takes(device, 1, custom_id, .to_server, null, custom.ping.id));
    try testing.expect(dev.takes(device, 1, custom_id, .to_server, null, 0x7f));
    try testing.expect(dev.takes(device, 1, custom_id, .to_client, null, custom.query_response.id));
    try testing.expect(dev.takes(device, 1, 0x0006, .to_server, vendor, vendor_flash.id));
    try testing.expect(!dev.takes(device, 1, 0x0006, .to_server, vendor + 1, vendor_flash.id));
    try testing.expect(!dev.takes(device, 1, 0x0006, .to_server, null, clusters.on_off.commands.toggle.id));
    try testing.expect(!dev.takes(device, 2, custom_id, .to_server, null, custom.ping.id));
    try testing.expect(!dev.takes(device, 0xff, custom_id, .to_server, null, custom.ping.id));
}

test "status result after a successful cluster response never sends a Default Response" {
    inline for (.{ zcl.Status.success, zcl.Status.failure }) |status| {
        var f: Fixture(.router, manual) = .{};
        try f.running();
        f.recorder.respond = true;
        f.recorder.result = .{ .status = status };
        f.backend.inject_frame(indication(1, custom_id), to_server(custom.query.id, 9), &.{});
        try f.app.process();
        try testing.expectEqual(@as(usize, 1), f.backend.send_count);
    }
}

test "opposite direction sends with identical TSNs and commands correlate independently" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const sent = try f.app.send(1, custom.query, .{}, .{ .short = peer });
    f.recorder.respond = true;
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.query.id, f.backend.sends[0].tsn), &.{});
    try f.app.process();
    const responded = f.backend.sends[1].send_id.?;
    var dr = to_server(0x0b, f.backend.sends[0].tsn);
    dr.frame_type = .global;
    f.backend.inject_frame(indication(1, custom_id), dr, &.{ custom.query.id, 0 });
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, responded), f.recorder.last().response.send_id);

    f.backend.confirm_send(1, .{ .status = .{ .status = .mac_no_ack } });
    try f.app.process();
    try testing.expectEqual(responded, f.recorder.last().sent.id);
    f.backend.confirm_send(0, .{ .status = .{ .status = .success } });
    try f.app.process();
    try testing.expectEqual(sent, f.recorder.last().sent.id);
}

test "IEEE sends only correlate responses from the addressed peer" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const id = try f.app.send(1, custom.query, .{}, .{ .ieee = .{ .address = 42, .endpoint = peer.endpoint } });
    var dest = indication(1, custom_id);
    var header = to_server(0x0b, f.backend.sends[0].tsn);
    header.frame_type = .global;
    header.direction = .to_client;
    f.backend.inject_frame(dest, header, &.{ custom.query.id, 0 });
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, null), f.recorder.last().response.send_id);
    dest.source.ieee = 42;
    f.backend.inject_frame(dest, header, &.{ custom.query.id, 0 });
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, id), f.recorder.last().response.send_id);
}

// ---------------------------------------------------------------- replies to the requester

/// A sender the backend names by its IEEE address alone: the core does not
/// know its short address (ESP: `map.unknown_short`).
const ieee_only: app.Address = .{ .short = 0xfffe, .endpoint = 7, .ieee = 0xaa55 };
const to_ieee_only: app.Destination = .{ .ieee = .{ .address = 0xaa55, .endpoint = 7 } };

fn from(source: app.Address, endpoint: u8, cluster: u16) app.Indication {
    var at = indication(endpoint, cluster);
    at.source = source;
    return at;
}

test "Address.destination: the short address when usable, else the IEEE address" {
    try testing.expect(app.Address.destination(.{ .short = 0x1234, .endpoint = 3, .ieee = 9 }).?.eql(.{ .short = .{ .short = 0x1234, .endpoint = 3 } }));
    for ([_]u16{ 0xfff8, 0xfffc, 0xfffd, 0xfffe, 0xffff }) |short| {
        try testing.expect(app.Address.destination(.{ .short = short, .endpoint = 3, .ieee = 9 }).?.eql(.{ .ieee = .{ .address = 9, .endpoint = 3 } }));
        try testing.expectEqual(@as(?app.Destination, null), app.Address.destination(.{ .short = short, .endpoint = 3 }));
    }
}

test "replies: a sender known only by its IEEE address is answered at that address" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    // A Default Response from dispatch.
    f.backend.inject_frame(from(ieee_only, 1, custom_id), to_server(0x7f, 40), &.{});
    try f.app.process();
    try testing.expectEqual(@as(usize, 1), f.backend.send_count);
    try testing.expect(f.backend.sends[0].destination.eql(to_ieee_only));

    // An owed INSUFFICIENT_SPACE.
    const big: [17]u8 = @splat(1);
    f.backend.inject_frame(from(ieee_only, 1, custom_id), to_server(custom.blob.id, 41), &big);
    try f.app.process();
    try testing.expectEqual(@as(usize, 2), f.backend.send_count);
    try testing.expect(f.backend.sends[1].destination.eql(to_ieee_only));

    // A cluster response by `respond`, its confirmation, and the peer's
    // Default Response to it, from the peer once its short address is known.
    f.recorder.respond = true;
    f.recorder.result = .responded;
    f.backend.inject_frame(from(ieee_only, 1, custom_id), to_server(custom.query.id, 42), &.{});
    try f.app.process();
    try testing.expectEqual(@as(?anyerror, null), f.recorder.respond_error);
    try testing.expectEqual(@as(usize, 3), f.backend.send_count);
    const responded = f.backend.sends[2].send_id.?;
    try testing.expect(f.backend.sends[2].destination.eql(to_ieee_only));
    f.backend.confirm_send(2, ok);
    try f.app.process();
    try testing.expectEqual(responded, f.recorder.last().sent.id);
    var known = ieee_only;
    known.short = 0x2468;
    f.backend.inject_frame(from(known, 1, custom_id), .{ .frame_type = .global, .direction = .to_server, .tsn = 42, .command = 0x0b }, &.{ custom.query_response.id, @backingInt(zcl.Status.failure) });
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, responded), last_response(&f));
    try testing.expectEqual(@as(u32, 0), f.app.status().refused_responses);
}

test "replies: an owed FAILURE in starting goes to a sender's IEEE address" {
    var f: Fixture(.router, manual) = .{};
    try f.init();
    f.backend.inject_frame(from(ieee_only, 1, custom_id), to_server(custom.ping.id, 9), &.{});
    try f.app.process();
    try expect_default_response_to(&f.backend, 0, custom.ping.id, 9, .failure, to_ieee_only);
}

test "replies: a sender with neither a usable short nor an IEEE address gets no reply" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const nameless: app.Address = .{ .short = 0xfffe, .endpoint = 7 };
    f.backend.inject_frame(from(nameless, 1, custom_id), to_server(0x7f, 40), &.{});
    try f.app.process();
    try testing.expectEqual(@as(usize, 0), f.backend.send_count);
    try testing.expectEqual(@as(u32, 1), f.app.status().refused_responses);
    f.recorder.respond = true;
    f.recorder.result = .responded;
    f.backend.inject_frame(from(nameless, 1, custom_id), to_server(custom.query.id, 41), &.{});
    try f.app.process();
    try testing.expectEqual(@as(?anyerror, error.Failure), f.recorder.respond_error);
    // `.responded` without a response owes FAILURE, which cannot be sent either.
    try testing.expectEqual(@as(usize, 0), f.backend.send_count);
    try testing.expectEqual(@as(u32, 2), f.app.status().refused_responses);
}

test "replies: a response to a short-addressed reply matches when the peer names itself by IEEE" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    var both = ieee_only;
    both.short = 0x2468;
    f.recorder.respond = true;
    f.recorder.result = .responded;
    f.backend.inject_frame(from(both, 1, custom_id), to_server(custom.query.id, 42), &.{});
    try f.app.process();
    const responded = f.backend.sends[0].send_id.?;
    try testing.expect(f.backend.sends[0].destination.eql(.{ .short = both }));
    f.backend.inject_frame(from(ieee_only, 1, custom_id), .{ .frame_type = .global, .direction = .to_server, .tsn = 42, .command = 0x0b }, &.{ custom.query_response.id, @backingInt(zcl.Status.failure) });
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, responded), last_response(&f));
}

// ---------------------------------------------------------------- identity of sends

/// A Default Response from `source`, received on our `endpoint`, answering
/// `answered` with SUCCESS.
fn inject_default(f: anytype, source: app.Address, endpoint: u8, cluster: u16, tsn: u8, answered: u8, manufacturer: ?u16) void {
    var at = indication(endpoint, cluster);
    at.source = source;
    f.backend.inject_frame(at, .{ .frame_type = .global, .manufacturer = manufacturer, .direction = .to_client, .tsn = tsn, .command = 0x0b }, &.{ answered, 0x00 });
}

fn last_response(f: anytype) ?app.SendId {
    return f.recorder.last().response.send_id;
}

test "identity: respond refuses an echoed TSN that a remembered send holds for the same frame" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const unsolicited = try f.app.send(1, custom.query_response, .{ .value = 0xbeef }, .{ .short = peer });
    const tsn = f.backend.sends[0].tsn;
    f.recorder.respond = true;
    f.recorder.result = .responded;
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.query.id, tsn), &.{});
    try f.app.process();
    try testing.expectEqual(@as(?anyerror, error.Busy), f.recorder.respond_error);
    // `.responded` without a response owes FAILURE; no second cluster frame.
    try testing.expectEqual(@as(usize, 2), f.backend.send_count);
    try expect_default_response(&f.backend, 1, custom.query.id, tsn, .failure);
    // The confirmation completes the one send that holds the identity.
    f.backend.confirm_send(0, ok);
    try f.app.process();
    try testing.expectEqual(unsolicited, f.recorder.last().sent.id);
    try testing.expectEqual(@as(usize, 0), f.backend.forwarded_confirmations);
}

test "identity: respond refuses an echoed TSN held by a send whose destination can be the requester" {
    const overlapping = [_]app.Destination{
        .{ .ieee = .{ .address = 42, .endpoint = peer.endpoint } },
        .{ .short = .{ .short = peer.short, .endpoint = 0xff } },
        .bound,
        .{ .group = 5 },
        .{ .broadcast = .{} },
        .{ .short = .{ .short = 0xfffd, .endpoint = 0xff } },
    };
    for (overlapping) |destination| {
        var f: Fixture(.router, manual) = .{};
        try f.running();
        f.app.next_tsn = 0x40;
        _ = try f.app.send(1, custom.query_response, .{ .value = 1 }, destination);
        f.recorder.respond = true;
        f.recorder.result = .responded;
        f.backend.inject_frame(indication(1, custom_id), to_server(custom.query.id, 0x40), &.{});
        try f.app.process();
        try testing.expectEqual(@as(?anyerror, error.Busy), f.recorder.respond_error);
    }
    // Destinations that cannot be the requester leave the response free.
    const apart = [_]app.Destination{
        .{ .short = .{ .short = 0x7777, .endpoint = peer.endpoint } },
        .{ .short = .{ .short = peer.short, .endpoint = 9 } },
        .{ .ieee = .{ .address = 42, .endpoint = 9 } },
    };
    for (apart) |destination| {
        var f: Fixture(.router, manual) = .{};
        try f.running();
        f.app.next_tsn = 0x40;
        _ = try f.app.send(1, custom.query_response, .{ .value = 1 }, destination);
        f.recorder.respond = true;
        f.recorder.result = .responded;
        f.backend.inject_frame(indication(1, custom_id), to_server(custom.query.id, 0x40), &.{});
        try f.app.process();
        try testing.expectEqual(@as(?anyerror, null), f.recorder.respond_error);
        try testing.expect(f.backend.sends[f.backend.send_count - 1].send_id != null);
    }
}

test "identity: respond refuses an echoed TSN held by a send to another short address of the requester's IEEE address" {
    // A reply naming the device by its IEEE address would match either send.
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.app.next_tsn = 0x40;
    _ = try f.app.send(1, custom.query_response, .{ .value = 1 }, .{ .short = .{ .short = 0x7777, .endpoint = 7, .ieee = 0x99 } });
    f.recorder.respond = true;
    f.recorder.result = .responded;
    f.backend.inject_frame(from(.{ .short = 0x4321, .endpoint = 7, .ieee = 0x99 }, 1, custom_id), to_server(custom.query.id, 0x40), &.{});
    try f.app.process();
    try testing.expectEqual(@as(?anyerror, error.Busy), f.recorder.respond_error);
}

test "identity: respond refuses an echoed TSN held by a send to another short address when either side carries an IEEE address" {
    // A short address passes to another device: a peer at one destination's
    // short address that names the other's IEEE address would match both.
    const cases = [_]struct { sent: app.Address, requester: app.Address }{
        .{ .sent = .{ .short = 0x7777, .endpoint = 7 }, .requester = .{ .short = 0x4321, .endpoint = 7, .ieee = 0x99 } },
        .{ .sent = .{ .short = 0x7777, .endpoint = 7, .ieee = 0x55 }, .requester = .{ .short = 0x4321, .endpoint = 7 } },
        .{ .sent = .{ .short = 0x7777, .endpoint = 7, .ieee = 0x55 }, .requester = .{ .short = 0x4321, .endpoint = 7, .ieee = 0x99 } },
    };
    for (cases) |case| {
        var f: Fixture(.router, manual) = .{};
        try f.running();
        f.app.next_tsn = 0x40;
        _ = try f.app.send(1, custom.query_response, .{ .value = 1 }, .{ .short = case.sent });
        f.recorder.respond = true;
        f.recorder.result = .responded;
        f.backend.inject_frame(from(case.requester, 1, custom_id), to_server(custom.query.id, 0x40), &.{});
        try f.app.process();
        try testing.expectEqual(@as(?anyerror, error.Busy), f.recorder.respond_error);
    }
}

test "identity: a reply from a peer that took over the short address sent to matches the one send holding the identity" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.app.next_tsn = 0x40;
    const first = try f.app.send(1, custom.query_response, .{ .value = 1 }, .{ .short = .{ .short = 0x7777, .endpoint = 7 } });
    f.recorder.respond = true;
    f.recorder.result = .responded;
    f.backend.inject_frame(from(.{ .short = 0x4321, .endpoint = 7, .ieee = 0x99 }, 1, custom_id), to_server(custom.query.id, 0x40), &.{});
    try f.app.process();
    try testing.expectEqual(@as(?anyerror, error.Busy), f.recorder.respond_error);
    // The requester rejoins at the short address the first send went to.
    f.backend.inject_frame(from(.{ .short = 0x7777, .endpoint = 7, .ieee = 0x99 }, 1, custom_id), .{ .frame_type = .global, .direction = .to_server, .tsn = 0x40, .command = 0x0b }, &.{ custom.query_response.id, 0 });
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, first), last_response(&f));
}

test "identity: a repeated request with the same TSN gets one response while the first is remembered" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.recorder.respond = true;
    f.recorder.result = .responded;
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.query.id, 0x50), &.{});
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.query.id, 0x50), &.{});
    try f.app.process();
    try testing.expectEqual(@as(?anyerror, error.Busy), f.recorder.respond_error);
    try testing.expectEqual(@as(usize, 2), f.backend.send_count);
    try testing.expect(f.backend.sends[0].send_id != null);
    try expect_default_response(&f.backend, 1, custom.query.id, 0x50, .failure);
}

test "identity: respond proceeds when the slot holding the identity is the history it reuses" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.app.next_tsn = 0x60;
    _ = try f.app.send(1, custom.query_response, .{ .value = 1 }, .{ .short = peer });
    for (0..3) |_| _ = try f.app.send(1, toggle, .{}, .{ .short = peer });
    for (0..4) |i| f.backend.confirm_send(i, ok);
    try f.app.process();
    f.recorder.respond = true;
    f.recorder.result = .responded;
    f.backend.inject_frame(indication(1, custom_id), to_server(custom.query.id, 0x60), &.{});
    try f.app.process();
    try testing.expectEqual(@as(?anyerror, null), f.recorder.respond_error);
    try testing.expect(f.backend.sends[4].send_id != null);
}

test "identity: a confirmation by SendId completes a frame send" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const id = try f.app.send(1, toggle, .{}, .{ .short = peer });
    f.backend.inject(.{ .confirm = .{ .match = .{ .send_id = id }, .destination = .{ .short = peer }, .outcome = ok } });
    try f.app.process();
    try testing.expectEqual(@as(usize, 0), f.backend.forwarded_confirmations);
    try testing.expectEqual(id, f.recorder.last().sent.id);
    try testing.expectEqual(@as(u16, 0), f.recorder.last().sent.remaining);
}

test "identity: a confirmation matches only the send with its manufacturer code" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const id = try f.app.send(1, vendor_flash, .{}, .{ .short = peer });
    var match = FakeBackend.frame_match(&f.backend.sends[0]);
    match.frame.manufacturer = null;
    f.backend.inject(.{ .confirm = .{ .match = match, .destination = .{ .short = peer }, .outcome = ok } });
    match.frame.manufacturer = vendor +% 1;
    f.backend.inject(.{ .confirm = .{ .match = match, .destination = .{ .short = peer }, .outcome = ok } });
    try f.app.process();
    try testing.expectEqual(@as(usize, 2), f.backend.forwarded_confirmations);
    f.backend.confirm_send(0, ok);
    try f.app.process();
    try testing.expectEqual(@as(usize, 2), f.backend.forwarded_confirmations);
    try testing.expectEqual(id, f.recorder.last().sent.id);
}

test "responses: a Default Response matches only a send with its manufacturer code" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const standard = try f.app.send(1, custom.query, .{}, .{ .short = peer });
    const standard_tsn = f.backend.sends[0].tsn;
    const vendor_send = try f.app.send(1, vendor_flash, .{}, .{ .short = peer });
    const vendor_tsn = f.backend.sends[1].tsn;
    try testing.expectEqual(@as(?u16, vendor), f.backend.sends[1].decoded().header.manufacturer);

    inject_default(&f, peer, 1, custom_id, standard_tsn, custom.query.id, vendor);
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, null), last_response(&f));
    inject_default(&f, peer, 1, custom_id, standard_tsn, custom.query.id, null);
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, standard), last_response(&f));

    inject_default(&f, peer, 1, 0x0006, vendor_tsn, vendor_flash.id, null);
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, null), last_response(&f));
    inject_default(&f, peer, 1, 0x0006, vendor_tsn, vendor_flash.id, vendor);
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, vendor_send), last_response(&f));
}

test "responses: TSN, cluster, our endpoint, direction and command answered must all agree" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const id = try f.app.send(1, toggle, .{}, .{ .short = peer });
    const tsn = f.backend.sends[0].tsn;
    inject_default(&f, peer, 1, 0x0006, tsn +% 1, toggle.id, null);
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, null), last_response(&f));
    inject_default(&f, peer, 1, 0x0008, tsn, toggle.id, null);
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, null), last_response(&f));
    inject_default(&f, peer, 2, 0x0006, tsn, toggle.id, null);
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, null), last_response(&f));
    inject_default(&f, peer, 1, 0x0006, tsn, clusters.on_off.commands.on.id, null);
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, null), last_response(&f));
    // The same direction as the toggle: a Default Response to a command the peer sent.
    var same_direction = indication(1, 0x0006);
    same_direction.source = peer;
    f.backend.inject_frame(same_direction, .{ .frame_type = .global, .direction = .to_server, .tsn = tsn, .command = 0x0b }, &.{ toggle.id, 0x00 });
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, null), last_response(&f));
    inject_default(&f, peer, 1, 0x0006, tsn, toggle.id, null);
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, id), last_response(&f));
}

test "responses: a broadcast to one endpoint matches only that endpoint's responses" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const id = try f.app.send(1, toggle, .{}, .{ .broadcast = .{ .endpoint = 7 } });
    const tsn = f.backend.sends[0].tsn;
    inject_default(&f, .{ .short = 0x5555, .endpoint = 9 }, 1, 0x0006, tsn, toggle.id, null);
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, null), last_response(&f));
    inject_default(&f, .{ .short = 0x5555, .endpoint = 7 }, 1, 0x0006, tsn, toggle.id, null);
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, id), last_response(&f));
}

test "responses: group and broadcast sends match responses from every source" {
    const spread = [_]app.Destination{ .{ .group = 5 }, .{ .broadcast = .{} }, .{ .short = .{ .short = 0xfffd, .endpoint = 0xff } } };
    for (spread) |destination| {
        var f: Fixture(.router, manual) = .{};
        try f.running();
        const id = try f.app.send(1, toggle, .{}, destination);
        const tsn = f.backend.sends[0].tsn;
        for ([_]app.Address{ peer, .{ .short = 0x5555, .endpoint = 3 } }) |source| {
            inject_default(&f, source, 1, 0x0006, tsn, toggle.id, null);
            try f.app.process();
            try testing.expectEqual(@as(?app.SendId, id), last_response(&f));
        }
    }
}

test "responses: a unicast to the broadcast endpoint matches each endpoint of the peer" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const by_short = try f.app.send(1, toggle, .{}, .{ .short = .{ .short = peer.short, .endpoint = 0xff } });
    const short_tsn = f.backend.sends[0].tsn;
    const by_ieee = try f.app.send(1, toggle, .{}, .{ .ieee = .{ .address = 42, .endpoint = 0xff } });
    const ieee_tsn = f.backend.sends[1].tsn;
    for ([_]u8{ 3, 4 }) |endpoint| {
        inject_default(&f, .{ .short = peer.short, .endpoint = endpoint }, 1, 0x0006, short_tsn, toggle.id, null);
        try f.app.process();
        try testing.expectEqual(@as(?app.SendId, by_short), last_response(&f));
        inject_default(&f, .{ .short = 0x2222, .endpoint = endpoint, .ieee = 42 }, 1, 0x0006, ieee_tsn, toggle.id, null);
        try f.app.process();
        try testing.expectEqual(@as(?app.SendId, by_ieee), last_response(&f));
    }
    // Another device does not answer a unicast.
    inject_default(&f, .{ .short = 0x5555, .endpoint = 3 }, 1, 0x0006, short_tsn, toggle.id, null);
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, null), last_response(&f));
}

test "invalid payload preserves history and returns a caller error" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    const id = try f.app.send(1, custom.query, .{}, .{ .short = peer });
    f.backend.confirm_send(0, ok);
    try f.app.process();
    for (0..8) |_| try testing.expectError(error.InvalidPayload, f.app.send(1, custom.optional, .{ .second = 1 }, .{ .short = peer }));
    var header = to_server(0x0b, f.backend.sends[0].tsn);
    header.direction = .to_client;
    header.frame_type = .global;
    f.backend.inject_frame(indication(1, custom_id), header, &.{ custom.query.id, 0 });
    try f.app.process();
    try testing.expectEqual(@as(?app.SendId, id), f.recorder.last().response.send_id);
}

test "report partial refusal keeps SendId and counts refused destinations" {
    var f: Fixture(.router, manual) = .{};
    try f.running();
    f.backend.refuse_report_rest = true;
    const id = try f.app.report(1, custom.level, .bound);
    try f.app.process();
    try testing.expectEqual(id, f.recorder.last().sent.id);
    try testing.expectEqual(@as(u16, 1), f.recorder.last().sent.remaining);
    try testing.expect(f.recorder.last().sent.outcome == .refused);
    f.backend.confirm_report(0, ok);
    try f.app.process();
    try testing.expectEqual(@as(u16, 0), f.recorder.last().sent.remaining);
}

test "table 6: the frame bound is per command, so a short command sends when max_payload_len is 255" {
    const wide = comptime blk: {
        var d = light(.router);
        d.max_payload_len = 255;
        break :blk d;
    };
    const App = app.Application(FakeBackend, Recorder, wide);
    var backend: FakeBackend = .{};
    var recorder: Recorder = .{};
    var a: App = .{};
    try a.init(&backend, &recorder, manual);
    backend.inject_signal(.start);
    backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = false } });
    try a.process();
    backend.network = network;
    _ = try a.send(1, toggle, .{}, .{ .short = peer });
    try testing.expectEqual(@as(usize, 1), backend.send_count);
}

/// A manufacturer-specific command (the longest header) whose longest
/// payload fills `app.max_frame_len`.
const longest = struct {
    const id: u16 = 0xfc01;
    const command: zcl.Command = .{ .cluster = id, .id = 0x00, .manufacturer = vendor, .name = "longest", .Payload = struct { data: zcl.Bytes(249) }, .fields = &.{.octstr} };
    const cluster: zcl.Cluster = .{ .id = id, .revision = 1, .name = "longest", .commands = &.{command} };
    const device: dev.Device = .{
        .role = .router,
        .max_payload_len = 250,
        .endpoints = &.{.{
            .id = 1,
            .device_id = 0,
            // `Recorder` sets `custom.level` on endpoint 1.
            .servers = &.{ dev.instance(cluster, .server, .{}).handled_by(.application), dev.instance(custom.cluster, .server, .{ .label = .init("") }).handled_by(.application) },
            .clients = &.{dev.instance(cluster, .client, .{}).handled_by(.application)},
        }},
    };
    const header: codec.Header = .{ .frame_type = .cluster, .manufacturer = vendor, .tsn = 1, .command = command.id };

    fn running(a: anytype, backend: *FakeBackend, recorder: *Recorder) !void {
        try a.init(backend, recorder, manual);
        backend.inject_signal(.start);
        backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = false } });
        try a.process();
        backend.network = network;
    }
};

test "table 6: a frame of the full frame bound sends through the fake" {
    const App = app.Application(FakeBackend, Recorder, longest.device);
    var backend: FakeBackend = .{};
    var recorder: Recorder = .{};
    var a: App = .{};
    try longest.running(&a, &backend, &recorder);
    _ = try a.send(1, longest.command, .{ .data = .{ .data = @splat(0x5a), .len = 249 } }, .{ .short = peer });
    try testing.expectEqual(@as(usize, 1), backend.send_count);
    try testing.expectEqual(@as(usize, app.max_frame_len), backend.sends[0].len);
    const frame = backend.sends[0].decoded();
    try testing.expectEqual(@as(?u16, vendor), frame.header.manufacturer);
    try testing.expectEqual(@as(usize, 250), frame.payload.len);
}

test "table 3: a received frame of the full frame bound reaches the handler" {
    const App = app.Application(FakeBackend, Recorder, longest.device);
    var backend: FakeBackend = .{};
    var recorder: Recorder = .{};
    var a: App = .{};
    try longest.running(&a, &backend, &recorder);
    recorder.count = 0;
    var payload: [250]u8 = @splat(0x5a);
    payload[0] = 249;
    backend.inject_frame(indication(1, longest.id), longest.header, &payload);
    try testing.expectEqual(@as(usize, app.max_frame_len), backend.queue[0].frame.len);
    try a.process();
    try testing.expectEqual(@as(usize, 1), recorder.count);
    try testing.expectEqual(longest.command.id, recorder.events[0].command.command);
}

test "auto policy: a refused leave that rejoins keeps the policy's pending step" {
    var f: Fixture(.router, auto) = .{};
    try f.running();
    f.backend.refuse_commissions = 1;
    f.backend.inject_signal(.left);
    try f.app.process();
    // The policy's initialize was refused and waits for its retry.
    try testing.expectEqual(@as(usize, 0), f.backend.commission_count);
    try f.app.commission(.{ .leave = .{ .rejoin = true } });
    f.backend.refuse_commissions = 1;
    try f.app.process();
    f.backend.now_ms_value = app.retry_ms;
    try f.app.process();
    try testing.expectEqual(app.CommissionRequest.initialize, last_commission(&f.backend));
    var leave_refused = false;
    for (f.recorder.events[0..f.recorder.count]) |event| {
        if (event == .network and event.network == .commissioning_failed and event.network.commissioning_failed.step == .leave) leave_refused = true;
    }
    try testing.expect(leave_refused);
}

test "table 3: a leave the backend accepted and then failed is commissioning_failed for leave" {
    const failure: app.Result = .{ .status = .failure, .code = 0x0485 };
    {
        var f: Fixture(.router, manual) = .{};
        try f.init();
        f.backend.inject_signal(.{ .leave_failed = failure });
        try f.app.process();
        try testing.expectEqual(@as(usize, 0), f.recorder.count);
    }
    inline for (.{ manual, auto }) |options| {
        inline for (.{ false, true }) |rejoin| {
            var f: Fixture(.router, options) = .{};
            try f.running();
            try f.app.commission(.{ .leave = .{ .rejoin = rejoin } });
            try f.app.process();
            try testing.expect(last_commission(&f.backend) == .leave);
            const count = f.backend.commission_count;
            f.recorder.count = 0;
            f.backend.inject_signal(.{ .leave_failed = failure });
            try f.app.process();
            try expect_networks(&f.recorder, &.{.{ .commissioning_failed = .{ .step = .leave, .reason = .{ .status = failure } } }});
            // The policy stays as the accepted leave left it: stopped, or
            // with its pending step cancelled.
            f.backend.now_ms_value += 10 * app.retry_ms;
            try f.app.process();
            try testing.expectEqual(count, f.backend.commission_count);
        }
    }
}

/// A factory-new `.auto` coordinator whose policy has submitted `form`.
fn forming(f: anytype) !void {
    try f.init();
    f.backend.inject_signal(.start);
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = true } });
    try f.app.process();
    try testing.expectEqual(app.CommissionRequest.form, last_commission(&f.backend));
}

test "auto policy: a leave or factory reset made in the handler wins over the policy's reaction to the event" {
    // On `formed`, the policy steers; on `left` it initializes; after a failed step it retries.
    inline for (.{ app.CommissionRequest.factory_reset, app.CommissionRequest{ .leave = .{} } }) |request| {
        var f: Fixture(.coordinator, auto) = .{};
        try forming(&f);
        const count = f.backend.commission_count;
        f.recorder.commission_on = .formed;
        f.recorder.commission_request = request;
        f.backend.inject_signal(success(.formed));
        try f.app.process();
        try f.recorder.commission_result.?;
        try testing.expectEqual(count + 1, f.backend.commission_count);
        try testing.expectEqual(request, last_commission(&f.backend));
        f.backend.now_ms_value += 10 * app.retry_ms;
        try f.app.process();
        try testing.expectEqual(count + 1, f.backend.commission_count);

        var l: Fixture(.router, auto) = .{};
        try l.running();
        l.recorder.commission_on = .left;
        l.recorder.commission_request = request;
        l.backend.inject_signal(.left);
        try l.app.process();
        try l.recorder.commission_result.?;
        try testing.expectEqual(@as(usize, 1), l.backend.commission_count);
        try testing.expectEqual(request, last_commission(&l.backend));

        var s: Fixture(.coordinator, auto) = .{};
        try forming(&s);
        s.backend.inject_signal(success(.formed));
        try s.app.process();
        const steering = s.backend.commission_count;
        s.recorder.commission_on = .commissioning_failed;
        s.recorder.commission_request = request;
        s.backend.inject_signal(.{ .steered = .{ .status = .no_network } });
        try s.app.process();
        try s.recorder.commission_result.?;
        s.backend.now_ms_value += 10 * app.retry_ms;
        try s.app.process();
        try testing.expectEqual(steering + 1, s.backend.commission_count);
        try testing.expectEqual(request, last_commission(&s.backend));

        // A `left` dispatched later in the same process does not restart the stopped policy.
        var o: Fixture(.coordinator, auto) = .{};
        try forming(&o);
        const before = o.backend.commission_count;
        o.recorder.commission_on = .formed;
        o.recorder.commission_request = request;
        o.backend.inject_signal(success(.formed));
        o.backend.inject_signal(.left);
        try o.app.process();
        try o.recorder.commission_result.?;
        o.backend.now_ms_value += 10 * app.retry_ms;
        try o.app.process();
        try testing.expectEqual(before + 1, o.backend.commission_count);
        try testing.expectEqual(request, last_commission(&o.backend));
    }
}

test "auto policy: a permit join or close made in the handler replaces the policy's on `started` and `joined`" {
    // A restored coordinator opens the network after `started`.
    var f: Fixture(.coordinator, auto) = .{};
    try f.init();
    f.recorder.commission_on = .started;
    f.recorder.commission_request = .close_network;
    f.backend.inject_signal(.start);
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = false } });
    try f.app.process();
    try f.recorder.commission_result.?;
    f.backend.now_ms_value += 10 * app.permit_join_timeout_ms;
    try f.app.process();
    try testing.expectEqual(@as(usize, 1), f.backend.commission_count);
    try testing.expectEqual(app.CommissionRequest.close_network, last_commission(&f.backend));

    // After its own steering, a coordinator expects a permit join within 3 s, else opens the network.
    var j: Fixture(.coordinator, auto) = .{};
    try forming(&j);
    j.backend.inject_signal(success(.formed));
    try j.app.process();
    try testing.expectEqual(app.CommissionRequest.steer, last_commission(&j.backend));
    const count = j.backend.commission_count;
    j.recorder.commission_on = .joined;
    j.recorder.commission_request = .close_network;
    j.backend.inject_signal(success(.steered));
    try j.app.process();
    try j.recorder.commission_result.?;
    j.backend.now_ms_value += 10 * app.permit_join_timeout_ms;
    try j.app.process();
    try testing.expectEqual(count + 1, j.backend.commission_count);
    try testing.expectEqual(app.CommissionRequest.close_network, last_commission(&j.backend));
}

test "auto policy: a form or steer made in the handler finds the policy's reaction pending" {
    var f: Fixture(.coordinator, auto) = .{};
    try f.init();
    f.recorder.commission_on = .started;
    f.recorder.commission_request = .steer;
    f.backend.inject_signal(.start);
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = true } });
    try f.app.process();
    try testing.expectError(error.Busy, f.recorder.commission_result.?);
    try testing.expectEqual(@as(usize, 1), f.backend.commission_count);
    try testing.expectEqual(app.CommissionRequest.form, last_commission(&f.backend));

    f.recorder.commission_on = .formed;
    f.recorder.commission_request = .form;
    f.backend.inject_signal(success(.formed));
    try f.app.process();
    try testing.expectError(error.Busy, f.recorder.commission_result.?);
    try testing.expectEqual(@as(usize, 2), f.backend.commission_count);
    try testing.expectEqual(app.CommissionRequest.steer, last_commission(&f.backend));
}

/// A restored `.auto` coordinator whose policy permit join was refused and
/// waits for its retry.
fn permit_join_retry_queued(f: anytype) !void {
    try f.init();
    f.backend.inject_signal(.start);
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = false } });
    f.backend.refuse_commissions = 1;
    try f.app.process();
    try testing.expectEqual(@as(usize, 0), f.backend.commission_count);
}

test "auto policy: an open network cancels the policy's queued permit join; a closed one keeps it" {
    var f: Fixture(.coordinator, auto) = .{};
    try permit_join_retry_queued(&f);
    // The network opens by another route before the retry is due.
    f.backend.inject_signal(.{ .permit_join = .{ .seconds = 180 } });
    try f.app.process();
    f.backend.now_ms_value = 10 * app.retry_ms;
    try f.app.process();
    try testing.expectEqual(@as(usize, 0), f.backend.commission_count);
    try testing.expectEqual(@as(?u64, null), f.app.next_deadline());

    var z: Fixture(.coordinator, auto) = .{};
    try permit_join_retry_queued(&z);
    z.backend.inject_signal(.{ .permit_join = .{ .seconds = 0 } });
    try z.app.process();
    z.backend.now_ms_value = app.retry_ms;
    try z.app.process();
    try testing.expectEqual(@as(usize, 1), z.backend.commission_count);
    try testing.expectEqual(@as(u8, 180), last_commission(&z.backend).permit_join.seconds);
}

/// A factory-new `.auto` coordinator whose policy has submitted `steer`.
fn steering_submitted(f: anytype) !void {
    try forming(f);
    f.backend.inject_signal(success(.formed));
    try f.app.process();
    try testing.expectEqual(app.CommissionRequest.steer, last_commission(&f.backend));
}

test "auto policy: steering's permit join satisfies the coordinator whether it comes before or after steering completes" {
    // Before, in an earlier process call.
    var f: Fixture(.coordinator, auto) = .{};
    try steering_submitted(&f);
    const count = f.backend.commission_count;
    f.backend.inject_signal(.{ .permit_join = .{ .seconds = 180 } });
    try f.app.process();
    f.backend.inject_signal(success(.steered));
    try f.app.process();
    f.backend.now_ms_value += 10 * app.permit_join_timeout_ms;
    try f.app.process();
    try testing.expectEqual(count, f.backend.commission_count);
    try testing.expectEqual(@as(?u64, null), f.app.next_deadline());

    // Before and after, in the same process call.
    inline for (.{ true, false }) |open_first| {
        var s: Fixture(.coordinator, auto) = .{};
        try steering_submitted(&s);
        const before = s.backend.commission_count;
        if (open_first) s.backend.inject_signal(.{ .permit_join = .{ .seconds = 180 } });
        s.backend.inject_signal(success(.steered));
        if (!open_first) s.backend.inject_signal(.{ .permit_join = .{ .seconds = 180 } });
        try s.app.process();
        s.backend.now_ms_value += 10 * app.permit_join_timeout_ms;
        try s.app.process();
        try testing.expectEqual(before, s.backend.commission_count);
    }
}

test "auto policy: an open network that closed again, or opened before steering began, does not satisfy the coordinator" {
    var c: Fixture(.coordinator, auto) = .{};
    try steering_submitted(&c);
    const count = c.backend.commission_count;
    c.backend.inject_signal(.{ .permit_join = .{ .seconds = 180 } });
    try c.app.process();
    c.backend.inject_signal(.{ .permit_join = .{ .seconds = 0 } });
    try c.app.process();
    c.backend.inject_signal(success(.steered));
    try c.app.process();
    c.backend.now_ms_value += app.permit_join_timeout_ms;
    try c.app.process();
    try testing.expectEqual(count + 1, c.backend.commission_count);
    try testing.expectEqual(@as(u8, 180), last_commission(&c.backend).permit_join.seconds);

    var e: Fixture(.coordinator, auto) = .{};
    try forming(&e);
    e.backend.inject_signal(.{ .permit_join = .{ .seconds = 180 } });
    try e.app.process();
    e.backend.inject_signal(success(.formed));
    try e.app.process();
    try testing.expectEqual(app.CommissionRequest.steer, last_commission(&e.backend));
    const steered = e.backend.commission_count;
    e.backend.inject_signal(success(.steered));
    try e.app.process();
    e.backend.now_ms_value += app.permit_join_timeout_ms;
    try e.app.process();
    try testing.expectEqual(steered + 1, e.backend.commission_count);
    try testing.expectEqual(@as(u8, 180), last_commission(&e.backend).permit_join.seconds);
}

test "auto policy: a steering success that arrives while its retry is queued completes the step" {
    // The failure queued a retry; a success by another route ends it.
    var r: Fixture(.router, auto) = .{};
    try r.init();
    r.backend.inject_signal(.start);
    try r.app.process();
    r.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = true } });
    try r.app.process();
    try testing.expectEqual(app.CommissionRequest.steer, last_commission(&r.backend));
    r.backend.inject_signal(.{ .steered = .{ .status = .no_network } });
    try r.app.process();
    const count = r.backend.commission_count;
    r.backend.inject_signal(success(.steered));
    try r.app.process();
    try testing.expectEqual(app.NetworkEvent.joined, r.recorder.last().network);
    r.backend.now_ms_value += 10 * app.retry_ms;
    try r.app.process();
    try testing.expectEqual(count, r.backend.commission_count);
}

test "auto policy: a formation success that arrives while its retry is queued goes on to steer" {
    var f: Fixture(.coordinator, auto) = .{};
    try forming(&f);
    f.backend.inject_signal(.{ .formed = .{ .status = .formation_failure } });
    try f.app.process();
    const formed = f.backend.commission_count;
    f.backend.inject_signal(success(.formed));
    try f.app.process();
    try testing.expectEqual(formed + 1, f.backend.commission_count);
    try testing.expectEqual(app.CommissionRequest.steer, last_commission(&f.backend));
    f.backend.now_ms_value += 10 * app.retry_ms;
    try f.app.process();
    try testing.expectEqual(formed + 1, f.backend.commission_count);
}

test "auto policy: an initialization success in `running` that arrives while its retry is queued completes the step" {
    var i: Fixture(.router, auto) = .{};
    try i.running();
    i.backend.inject_signal(.left);
    try i.app.process();
    try testing.expectEqual(app.CommissionRequest.initialize, last_commission(&i.backend));
    i.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .failure }, .factory_new = false } });
    try i.app.process();
    i.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = false } });
    try i.app.process();
    i.backend.now_ms_value += 10 * app.retry_ms;
    try i.app.process();
    try testing.expectEqual(@as(usize, 1), i.backend.commission_count);
}

/// The application stops the policy with `request`, restarts it before the
/// core reports the leave, then the `left` arrives: the policy runs on.
fn late_left_after_restart(request: app.CommissionRequest) !void {
    var f: Fixture(.router, auto) = .{};
    try f.running();
    try f.app.commission(request);
    try f.app.process();
    try testing.expectEqual(request, last_commission(&f.backend));
    try f.app.commission(.initialize);
    try f.app.process();
    try testing.expectEqual(@as(usize, 2), f.backend.commission_count);
    f.backend.inject_signal(.left);
    try f.app.process();
    try testing.expectEqual(@as(usize, 3), f.backend.commission_count);
    try testing.expectEqual(app.CommissionRequest.initialize, last_commission(&f.backend));
    // The application already restarted: no `ready` asks it to.
    try testing.expect(!has_ready(&f.recorder));
    f.backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = true } });
    try f.app.process();
    try testing.expectEqual(app.CommissionRequest.steer, last_commission(&f.backend));
}

test "auto policy: a late `left` after a leave without rejoin and a restart re-initializes" {
    try late_left_after_restart(.{ .leave = .{} });
}

test "auto policy: a late `left` after a factory reset and a restart re-initializes" {
    try late_left_after_restart(.factory_reset);
}

test "auto policy: a `left` drops the coordinator's permit-join expectation" {
    var f: Fixture(.coordinator, auto) = .{};
    try steering_submitted(&f);
    f.backend.inject_signal(success(.steered));
    try f.app.process();
    try testing.expect(f.app.next_deadline() != null);
    f.backend.inject_signal(.left);
    try f.app.process();
    try testing.expectEqual(app.CommissionRequest.initialize, last_commission(&f.backend));
    try testing.expectEqual(@as(?u64, null), f.app.next_deadline());
}

test "end device timeouts in milliseconds: ten seconds, then two minutes doubling" {
    try testing.expectEqual(@as(u64, 10_000), app.EndDeviceTimeout.seconds_10.milliseconds());
    try testing.expectEqual(@as(u64, 2 * 60_000), app.EndDeviceTimeout.minutes_2.milliseconds());
    try testing.expectEqual(@as(u64, 16384 * 60_000), app.EndDeviceTimeout.minutes_16384.milliseconds());
}

test "a broadcast to On/Off taken on one endpoint and left to the core on another reaches both" {
    // The ESP core delivers a frame for several endpoints (endpoint 0xff, a
    // group) once per endpoint, and the backend hands each to this layer
    // with that endpoint, so each delivery is decided for its own endpoint.
    const mixed: dev.Device = comptime .{ .role = .router, .endpoints = &.{
        .{ .id = 1, .device_id = 0x0100, .servers = &.{ clusters.on_off.instance(.{}).handled_by(.application), dev.instance(custom.cluster, .server, .{ .label = .init("") }).handled_by(.application) } },
        .{ .id = 2, .device_id = 0x0100, .servers = &.{clusters.on_off.instance(.{})} },
    } };
    const App = app.Application(FakeBackend, Recorder, mixed);
    var backend: FakeBackend = .{};
    var recorder: Recorder = .{};
    var a: App = .{};
    try a.init(&backend, &recorder, manual);
    backend.inject_signal(.start);
    backend.inject_signal(.{ .initialized = .{ .result = .{ .status = .success }, .factory_new = false } });
    try a.process();
    backend.network = network;
    recorder.count = 0;

    const toggle_id = clusters.on_off.commands.toggle.id;
    for ([_]u8{ 1, 2 }) |endpoint| {
        var dest = indication(endpoint, 0x0006);
        dest.origin = .{ .broadcast = .{} };
        backend.inject_frame(dest, to_server(toggle_id, 7), &.{});
    }
    try a.process();
    try testing.expectEqualSlices(bool, &.{ true, false }, backend.taken[0..2]);
    try testing.expectEqual(@as(usize, 1), recorder.count);
    try testing.expectEqual(@as(u8, 1), recorder.last().command.endpoint);
    try testing.expectEqual(@as(usize, 0), backend.send_count);
}
