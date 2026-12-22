//! `FakeBackend`: the backend contract of docs/design/zigbee-api.md table 7 in
//! memory, for host tests of `Application`. Events a test injects are handed
//! to the sink inside `process`, as a real backend's callbacks fire inside the
//! core's tasklets; writes and refused send destinations call the sink
//! synchronously, as table 7 allows.
const zcl = @import("zcl.zig");
const codec = zcl.codec;
const dev = @import("device.zig");
const app = @import("application.zig");

pub const max_attributes = 64;
pub const max_value = app.max_frame_len;
pub const log_capacity = 32;

pub const Stored = struct {
    key: dev.AttributeKey,
    data_type: zcl.DataType,
    len: usize,
    data: [max_value]u8,

    pub fn value(self: *const Stored) []const u8 {
        return self.data[0..self.len];
    }
};

/// One APS data request the fake accepted or refused, per resolved destination.
pub const LoggedSend = struct {
    send_id: ?app.SendId,
    source_endpoint: u8,
    profile: u16,
    cluster: u16,
    destination: app.Destination,
    tsn: u8,
    refused: bool,
    len: usize,
    frame: [app.max_frame_len]u8,

    pub fn bytes(self: *const LoggedSend) []const u8 {
        return self.frame[0..self.len];
    }

    pub fn decoded(self: *const LoggedSend) codec.Frame {
        return codec.decode_frame(self.bytes()) catch unreachable;
    }
};

pub const LoggedReport = struct { request: app.ReportRequest, destination: app.Destination, refused: bool };

pub const Injection = union(enum) {
    signal: app.Signal,
    attribute_changed: dev.AttributeKey,
    frame: struct { indication: app.Indication, len: usize, data: [app.max_frame_len]u8 },
    confirm: app.Confirmation,
};

pub const FakeBackend = struct {
    pub const Options = struct {};

    pub fn supports(comptime role: dev.Role) bool {
        _ = role;
        return true;
    }

    sink: ?app.Sink = null,
    /// False after `deinit` until the test re-initializes the node.
    node_ready: bool = true,
    configure_error: ?error{ Busy, Failure } = null,
    start_fails: bool = false,
    configured: u32 = 0,
    started: u32 = 0,
    deinits: u32 = 0,
    processes: u32 = 0,
    stack: app.Stack = .{},

    attributes: [max_attributes]Stored = undefined,
    attribute_count: usize = 0,
    /// The status `write_attribute` returns instead of writing.
    write_status: ?zcl.Status = null,
    /// Raise `attribute_changed` synchronously for our own writes (T2 "yes").
    echo_writes: bool = true,

    now_ms_value: u32 = 0,
    now_us_value: u64 = 0,
    deadline: ?u64 = null,
    network: ?app.NetworkInfo = null,

    /// How many binding-table entries a `.bound` send resolves to.
    bound_destinations: usize = 2,
    refuse_first: bool = false,
    /// Refuse every destination after the first: each becomes a `refused` confirmation.
    refuse_rest: bool = false,
    refuse_untracked: bool = false,
    sends: [log_capacity]LoggedSend = undefined,
    send_count: usize = 0,
    reports: [log_capacity]LoggedReport = undefined,
    report_count: usize = 0,
    refuse_reports: bool = false,
    refuse_report_rest: bool = false,

    commissions: [log_capacity]app.CommissionRequest = undefined,
    commission_count: usize = 0,
    /// The next this many `commission` calls are refused.
    refuse_commissions: u32 = 0,

    queue: [log_capacity]Injection = undefined,
    queue_len: usize = 0,
    taken: [log_capacity]bool = undefined,
    taken_count: usize = 0,
    forwarded_confirmations: usize = 0,

    // ------------------------------------------------------------ contract

    pub fn configure(self: *FakeBackend, comptime device: dev.Device, stack: app.Stack, options: Options, sink: app.Sink) error{ Busy, Failure }!void {
        _ = options;
        if (!self.node_ready) return error.Busy;
        if (self.configure_error) |err| return err;
        self.configured += 1;
        self.stack = stack;
        self.sink = sink;
        const declared = comptime dev.attributes(device);
        comptime if (declared.len > max_attributes) @compileError("FakeBackend: too many attributes");
        self.attribute_count = declared.len;
        inline for (declared, 0..) |attribute, index| {
            const a = attribute.value.attribute;
            comptime if (codec.max_value_len(a.data_type, a.Type) > max_value) @compileError("FakeBackend: value too long");
            const stored = &self.attributes[index];
            stored.key = attribute.key;
            stored.data_type = a.data_type;
            stored.len = codec.encode_value(a.data_type, comptime attribute.value.get(), &stored.data) catch unreachable;
        }
    }

    pub fn start(self: *FakeBackend) error{Failure}!void {
        if (self.start_fails) return error.Failure;
        self.started += 1;
    }

    pub fn deinit(self: *FakeBackend) void {
        self.deinits += 1;
        self.node_ready = false;
        self.sink = null;
        self.queue_len = 0;
    }

    pub fn process(self: *FakeBackend) void {
        self.processes += 1;
        const sink = self.sink orelse return;
        var index: usize = 0;
        while (index < self.queue_len) : (index += 1) {
            const injection = &self.queue[index];
            switch (injection.*) {
                .signal => |signal| sink.signal(signal),
                .attribute_changed => |key| sink.attribute_changed(key),
                .frame => |*frame| {
                    var indication = frame.indication;
                    indication.frame = frame.data[0..frame.len];
                    const taken = sink.frame(indication);
                    if (self.taken_count < log_capacity) {
                        self.taken[self.taken_count] = taken;
                        self.taken_count += 1;
                    }
                },
                .confirm => |confirmation| if (!sink.confirm(confirmation)) {
                    self.forwarded_confirmations += 1;
                },
            }
        }
        self.queue_len = 0;
    }

    pub fn next_deadline(self: *const FakeBackend) ?u64 {
        return self.deadline;
    }

    pub fn now_us(self: *const FakeBackend) u64 {
        return self.now_us_value;
    }

    pub fn now_ms(self: *const FakeBackend) u32 {
        return self.now_ms_value;
    }

    pub fn network_info(self: *const FakeBackend) ?app.NetworkInfo {
        return self.network;
    }

    pub fn commission(self: *FakeBackend, request: app.CommissionRequest) error{Refused}!void {
        if (self.refuse_commissions > 0) {
            self.refuse_commissions -= 1;
            return error.Refused;
        }
        self.commissions[self.commission_count] = request;
        self.commission_count += 1;
    }

    pub fn read_attribute(self: *const FakeBackend, key: dev.AttributeKey, out: []u8) error{UnsupportedAttribute}!usize {
        const stored = self.find(key) orelse return error.UnsupportedAttribute;
        @memcpy(out[0..stored.len], stored.value());
        return stored.len;
    }

    pub fn write_attribute(self: *FakeBackend, key: dev.AttributeKey, wire: []const u8) zcl.Status {
        if (self.write_status) |status| return status;
        const stored = self.find_mut(key) orelse return .unsupported_attribute;
        @memcpy(stored.data[0..wire.len], wire);
        stored.len = wire.len;
        if (self.echo_writes) if (self.sink) |sink| sink.attribute_changed(key);
        return .success;
    }

    pub fn destination_count(self: *const FakeBackend, source_endpoint: u8, cluster: u16, destination: app.Destination) usize {
        _ = source_endpoint;
        _ = cluster;
        return if (destination == .bound) self.bound_destinations else 1;
    }

    /// The `index`th destination a `.bound` send resolves to.
    pub fn bound_destination(index: usize) app.Destination {
        return .{ .short = .{ .short = @intCast(0x1000 + index), .endpoint = 1 } };
    }

    pub fn send(self: *FakeBackend, request: app.SendRequest) error{Refused}!void {
        if (request.send_id == null) {
            self.log_send(request, request.destination, self.refuse_untracked);
            if (self.refuse_untracked) return error.Refused;
            return;
        }
        const count = self.destination_count(request.source_endpoint, request.cluster, request.destination);
        for (0..count) |index| {
            const resolved = if (request.destination == .bound) bound_destination(index) else request.destination;
            const refused = if (index == 0) self.refuse_first else self.refuse_rest;
            self.log_send(request, resolved, refused);
            if (!refused) continue;
            if (index == 0) return error.Refused;
            // The backend knows the request it refused: it confirms by id.
            _ = self.sink.?.confirm(.{ .match = .{ .send_id = request.send_id.? }, .destination = resolved, .outcome = .refused });
        }
    }

    pub fn report(self: *FakeBackend, request: app.ReportRequest) error{Refused}!void {
        const count = self.destination_count(request.key.endpoint, request.key.cluster, request.destination);
        for (0..count) |index| {
            const resolved = if (request.destination == .bound) bound_destination(index) else request.destination;
            const refused = if (index == 0) self.refuse_reports else self.refuse_report_rest;
            self.reports[self.report_count] = .{ .request = request, .destination = resolved, .refused = refused };
            self.report_count += 1;
            if (refused) {
                if (index == 0) return error.Refused;
                _ = self.sink.?.confirm(.{ .match = .{ .send_id = request.send_id }, .destination = resolved, .outcome = .refused });
            }
        }
    }

    // ------------------------------------------------------------ test controls

    pub fn inject(self: *FakeBackend, injection: Injection) void {
        self.queue[self.queue_len] = injection;
        self.queue_len += 1;
    }

    pub fn inject_signal(self: *FakeBackend, signal: app.Signal) void {
        self.inject(.{ .signal = signal });
    }

    /// A received frame: `header` and `payload` encoded as the peer sent them,
    /// at most `app.max_frame_len` octets.
    pub fn inject_frame(self: *FakeBackend, indication: app.Indication, header: codec.Header, payload: []const u8) void {
        var injection: Injection = .{ .frame = .{ .indication = indication, .len = 0, .data = undefined } };
        const head = codec.encode_header(header, &injection.frame.data) catch unreachable;
        @memcpy(injection.frame.data[head..][0..payload.len], payload);
        injection.frame.len = head + payload.len;
        self.inject(injection);
    }

    /// A remote write: the store changes and the core reports the key.
    pub fn remote_write(self: *FakeBackend, key: dev.AttributeKey, wire: []const u8) void {
        const stored = self.find_mut(key).?;
        @memcpy(stored.data[0..wire.len], wire);
        stored.len = wire.len;
        self.inject(.{ .attribute_changed = key });
    }

    /// The APS confirmation of logged send `index`, by the confirmed ASDU's
    /// identity, as a core that hands back only the frame gives it.
    pub fn confirm_send(self: *FakeBackend, index: usize, outcome: app.Outcome) void {
        const logged = &self.sends[index];
        self.inject(.{ .confirm = .{ .match = frame_match(logged), .destination = logged.destination, .outcome = outcome } });
    }

    /// The identity a confirmation of logged send `index` carries.
    pub fn frame_match(logged: *const LoggedSend) app.Match {
        const header = logged.decoded().header;
        return .{ .frame = .{
            .tsn = header.tsn,
            .cluster = logged.cluster,
            .source_endpoint = logged.source_endpoint,
            .frame_type = header.frame_type,
            .direction = header.direction,
            .manufacturer = header.manufacturer,
            .command = header.command,
        } };
    }

    /// The confirmation of logged report `index`, carrying its `SendId`.
    pub fn confirm_report(self: *FakeBackend, index: usize, outcome: app.Outcome) void {
        const logged = self.reports[index];
        self.inject(.{ .confirm = .{ .match = .{ .send_id = logged.request.send_id }, .destination = logged.destination, .outcome = outcome } });
    }

    pub fn find(self: *const FakeBackend, key: dev.AttributeKey) ?*const Stored {
        for (self.attributes[0..self.attribute_count]) |*stored| {
            if (stored.key.eql(key)) return stored;
        }
        return null;
    }

    fn find_mut(self: *FakeBackend, key: dev.AttributeKey) ?*Stored {
        for (self.attributes[0..self.attribute_count]) |*stored| {
            if (stored.key.eql(key)) return stored;
        }
        return null;
    }

    fn log_send(self: *FakeBackend, request: app.SendRequest, destination: app.Destination, refused: bool) void {
        const logged = &self.sends[self.send_count];
        logged.* = .{
            .send_id = request.send_id,
            .source_endpoint = request.source_endpoint,
            .profile = request.profile,
            .cluster = request.cluster,
            .destination = destination,
            .tsn = request.tsn,
            .refused = refused,
            .len = request.frame.len,
            .frame = undefined,
        };
        @memcpy(logged.frame[0..request.frame.len], request.frame);
        self.send_count += 1;
    }
};
