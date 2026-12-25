//! BLE admission for the Thread joiner, commissioner and SRP client.
pub const JoinGate = struct {
    paused: bool = false,

    pub fn begin(self: *JoinGate, host: anytype) !bool {
        if (self.paused or host.connection != null) return false;
        try host.stop_advertising();
        self.paused = true;
        // The command drains controller events. A connection can win before
        // the controller accepts the advertising disable.
        return host.connection == null;
    }

    pub fn start(self: *JoinGate, host: anytype, comptime api: type, comptime start_fn: anytype, args: anytype) api.otError {
        const admitted = self.begin(host) catch return api.OT_ERROR_FAILED;
        if (!admitted) return api.OT_ERROR_BUSY;
        return @call(.auto, start_fn, args);
    }

    pub fn set_srp_host_name(
        self: *JoinGate,
        host: anytype,
        comptime api: type,
        instance: ?*api.otInstance,
        name: [*c]const u8,
    ) api.otError {
        // The CLI sets the name twice, first to check it and then from its persistent buffer.
        if (has_srp_host_name(api, instance)) return api.otSrpClientSetHostName(instance, name);
        return self.start(host, api, api.otSrpClientSetHostName, .{ instance, name });
    }

    pub fn resume_if_done(
        self: *JoinGate,
        host: anytype,
        comptime api: type,
        joiner: api.otJoinerState,
        commissioner: api.otCommissionerState,
        srp_has_name: bool,
    ) !void {
        // JOINED still has the Entrust response in flight. Finish or Stop returns to IDLE.
        if (!self.paused or host.connection != null or
            joiner != api.OT_JOINER_STATE_IDLE or commissioner != api.OT_COMMISSIONER_STATE_DISABLED or
            srp_has_name) return;
        try resume_advertising(host);
        self.paused = false;
    }
};

pub fn has_srp_host_name(comptime api: type, instance: ?*api.otInstance) bool {
    return api.otSrpClientGetHostInfo(instance).*.mName != null;
}

pub fn resume_advertising(host: anytype) !void {
    host.resume_advertising() catch |err| {
        // The controller may accept a new connection before the command returns.
        if (err != error.Busy or host.connection == null) return err;
    };
}

const std = @import("std");
const FakeApi = struct {
    const otInstance = FakeThread;
    const otSrpClientGetHostInfo = FakeThread.get_host_info;
    const otSrpClientSetHostName = FakeThread.set_host_name;

    const otJoinerState = enum { idle, entrust, joined };
    const OT_JOINER_STATE_IDLE: otJoinerState = .idle;
    const otCommissionerState = enum { disabled, petition, active };
    const OT_COMMISSIONER_STATE_DISABLED: otCommissionerState = .disabled;
    const otError = enum { none, busy, failed };
    const OT_ERROR_BUSY: otError = .busy;
    const OT_ERROR_FAILED: otError = .failed;
};

const FakeHost = struct {
    connection: ?u16 = null,
    advertising: bool = true,
    connect_on_stop: bool = false,
    fail_stop: bool = false,
    connect_on_resume: bool = false,

    fn stop_advertising(self: *FakeHost) !void {
        if (self.fail_stop) return error.CommandFailed;
        self.advertising = false;
        if (self.connect_on_stop) self.connection = 1;
    }

    fn resume_advertising(self: *FakeHost) !void {
        if (self.connect_on_resume) {
            self.connection = 1;
            return error.Busy;
        }
        self.advertising = true;
    }
};

test "an open or racing BLE connection defers the join" {
    var gate: JoinGate = .{};
    var host: FakeHost = .{ .connection = 1 };
    try std.testing.expect(!try gate.begin(&host));
    try std.testing.expect(host.advertising);
    host.connection = null;
    host.connect_on_stop = true;
    try std.testing.expect(!try gate.begin(&host));
    try gate.resume_if_done(&host, FakeApi, .idle, .disabled, false);
    try std.testing.expect(!host.advertising);
    host.connection = null;
    try gate.resume_if_done(&host, FakeApi, .idle, .disabled, false);
    try std.testing.expect(host.advertising);
    host.connect_on_stop = false;
    try std.testing.expect(try gate.begin(&host));
}

test "a join holds BLE admission until success, failure or cancellation" {
    var gate: JoinGate = .{};
    var host: FakeHost = .{};
    try std.testing.expect(try gate.begin(&host));
    try std.testing.expect(!try gate.begin(&host));
    try gate.resume_if_done(&host, FakeApi, .entrust, .disabled, false);
    try std.testing.expect(!host.advertising);
    try gate.resume_if_done(&host, FakeApi, .idle, .disabled, false);
    try std.testing.expect(host.advertising);
    try std.testing.expect(!gate.paused);
    host.fail_stop = true;
    try std.testing.expectError(error.CommandFailed, gate.begin(&host));
    try std.testing.expect(!gate.paused);
}

test "a connection racing advertising resumption releases join admission" {
    var gate: JoinGate = .{};
    var host: FakeHost = .{ .connect_on_resume = true };
    try std.testing.expect(try gate.begin(&host));
    try gate.resume_if_done(&host, FakeApi, .idle, .disabled, false);
    try std.testing.expect(!gate.paused);
    try std.testing.expectEqual(@as(?u16, 1), host.connection);
    try std.testing.expect(!try gate.begin(&host));
}

test "the Entrust response must finish before BLE advertising resumes" {
    var gate: JoinGate = .{};
    var host: FakeHost = .{};
    try std.testing.expect(try gate.begin(&host));
    try gate.resume_if_done(&host, FakeApi, .entrust, .disabled, false);
    try std.testing.expect(!host.advertising);
    try gate.resume_if_done(&host, FakeApi, .joined, .disabled, false);
    try std.testing.expect(!host.advertising);
    try gate.resume_if_done(&host, FakeApi, .idle, .disabled, false);
    try std.testing.expect(host.advertising);
}

const FakeThread = struct {
    joiner: FakeApi.otJoinerState = .idle,
    commissioner: FakeApi.otCommissionerState = .disabled,
    attached: bool = true,
    host_info: HostInfo = .{},

    const HostInfo = struct { mName: [*c]const u8 = null };

    fn get_host_info(instance: ?*FakeThread) *const HostInfo {
        return &instance.?.host_info;
    }

    fn set_host_name(instance: ?*FakeThread, name: [*c]const u8) FakeApi.otError {
        if (name == null) return .failed;
        instance.?.host_info.mName = name;
        return .none;
    }

    fn start_joiner(self: *FakeThread) FakeApi.otError {
        self.joiner = .entrust;
        return .none;
    }

    fn start_commissioner(self: *FakeThread) FakeApi.otError {
        if (!self.attached) return .failed;
        self.commissioner = .petition;
        return .none;
    }
};

test "commissioner start is refused with an open BLE connection" {
    var gate: JoinGate = .{};
    var host: FakeHost = .{ .connection = 1 };
    var thread: FakeThread = .{};
    try std.testing.expectEqual(.busy, gate.start(&host, FakeApi, FakeThread.start_commissioner, .{&thread}));
    try std.testing.expectEqual(.disabled, thread.commissioner);
    try std.testing.expect(!gate.paused);
}

test "joiner, commissioner and SRP holders exclude each other" {
    var gate: JoinGate = .{};
    var host: FakeHost = .{};
    var thread: FakeThread = .{};
    try std.testing.expectEqual(.none, gate.start(&host, FakeApi, FakeThread.start_joiner, .{&thread}));
    try std.testing.expectEqual(.busy, gate.start(&host, FakeApi, FakeThread.start_commissioner, .{&thread}));
    try std.testing.expectEqual(.disabled, thread.commissioner);
    try std.testing.expectEqual(.busy, gate.set_srp_host_name(&host, FakeApi, &thread, "host"));
    try std.testing.expect(!has_srp_host_name(FakeApi, &thread));
    thread.joiner = .idle;
    try gate.resume_if_done(&host, FakeApi, thread.joiner, thread.commissioner, false);
    try std.testing.expectEqual(.none, gate.start(&host, FakeApi, FakeThread.start_commissioner, .{&thread}));
    try std.testing.expectEqual(.busy, gate.start(&host, FakeApi, FakeThread.start_joiner, .{&thread}));
    try std.testing.expectEqual(.idle, thread.joiner);
    try std.testing.expectEqual(.busy, gate.set_srp_host_name(&host, FakeApi, &thread, "host"));
    try std.testing.expect(!has_srp_host_name(FakeApi, &thread));
    thread.commissioner = .disabled;
    try gate.resume_if_done(&host, FakeApi, thread.joiner, thread.commissioner, false);
    try std.testing.expectEqual(.none, gate.set_srp_host_name(&host, FakeApi, &thread, "host"));
    try std.testing.expectEqual(.busy, gate.start(&host, FakeApi, FakeThread.start_joiner, .{&thread}));
    try std.testing.expectEqual(.busy, gate.start(&host, FakeApi, FakeThread.start_commissioner, .{&thread}));
    try std.testing.expectEqual(.idle, thread.joiner);
    try std.testing.expectEqual(.disabled, thread.commissioner);
}

test "commissioner holds admission through petition and active until disabled" {
    var gate: JoinGate = .{};
    var host: FakeHost = .{};
    var thread: FakeThread = .{};
    try std.testing.expectEqual(.none, gate.start(&host, FakeApi, FakeThread.start_commissioner, .{&thread}));
    try gate.resume_if_done(&host, FakeApi, thread.joiner, thread.commissioner, false);
    try std.testing.expect(!host.advertising);
    try gate.resume_if_done(&host, FakeApi, .idle, .active, false);
    try std.testing.expect(!host.advertising);
    try gate.resume_if_done(&host, FakeApi, .idle, .disabled, false);
    try std.testing.expect(host.advertising);
    try std.testing.expect(!gate.paused);
}

test "failed commissioner start releases admission on the next poll" {
    var gate: JoinGate = .{};
    var host: FakeHost = .{};
    var thread: FakeThread = .{ .attached = false };
    try std.testing.expectEqual(.failed, gate.start(&host, FakeApi, FakeThread.start_commissioner, .{&thread}));
    try std.testing.expect(!host.advertising);
    try gate.resume_if_done(&host, FakeApi, thread.joiner, thread.commissioner, false);
    try std.testing.expect(host.advertising);
    try std.testing.expect(!gate.paused);
}

test "rejected commissioner petition releases admission without a stop command" {
    var gate: JoinGate = .{};
    var host: FakeHost = .{};
    var thread: FakeThread = .{};
    try std.testing.expectEqual(.none, gate.start(&host, FakeApi, FakeThread.start_commissioner, .{&thread}));
    try gate.resume_if_done(&host, FakeApi, thread.joiner, thread.commissioner, false);
    try std.testing.expect(gate.paused);
    thread.commissioner = .disabled;
    try gate.resume_if_done(&host, FakeApi, thread.joiner, thread.commissioner, false);
    try std.testing.expect(host.advertising);
    try std.testing.expect(!gate.paused);
}

test "SRP refuses an open or racing link and leaves the name null" {
    var gate: JoinGate = .{};
    var host: FakeHost = .{ .connection = 1 };
    var thread: FakeThread = .{};
    try std.testing.expectEqual(.busy, gate.set_srp_host_name(&host, FakeApi, &thread, "host"));
    try std.testing.expect(!has_srp_host_name(FakeApi, &thread));
    try std.testing.expect(!gate.paused);

    host.connection = null;
    host.connect_on_stop = true;
    try std.testing.expectEqual(.busy, gate.set_srp_host_name(&host, FakeApi, &thread, "host"));
    try std.testing.expect(!has_srp_host_name(FakeApi, &thread));
    try gate.resume_if_done(&host, FakeApi, .idle, .disabled, false);
    try std.testing.expect(gate.paused);
    try std.testing.expect(!host.advertising);

    host.connection = null;
    try gate.resume_if_done(&host, FakeApi, .idle, .disabled, false);
    try std.testing.expect(host.advertising);
    try std.testing.expect(!gate.paused);
}

test "first SRP set stops advertising and the second set passes through" {
    var gate: JoinGate = .{};
    var host: FakeHost = .{};
    var thread: FakeThread = .{};
    try std.testing.expectEqual(.none, gate.set_srp_host_name(&host, FakeApi, &thread, "host"));
    try std.testing.expect(gate.paused);
    try std.testing.expect(!host.advertising);

    const persisted_name: [:0]const u8 = "persisted";
    try std.testing.expectEqual(.none, gate.set_srp_host_name(&host, FakeApi, &thread, persisted_name.ptr));
    try std.testing.expectEqual(@as([*c]const u8, persisted_name.ptr), thread.host_info.mName);
    try gate.resume_if_done(&host, FakeApi, .idle, .disabled, has_srp_host_name(FakeApi, &thread));
    try std.testing.expect(gate.paused);
    try std.testing.expect(!host.advertising);
}

test "host clear, completed removal and immediate removal all release the SRP hold" {
    const Exit = enum { clear, completed_removal, never_registered };
    inline for (std.enums.values(Exit)) |exit| {
        var gate: JoinGate = .{};
        var host: FakeHost = .{};
        var thread: FakeThread = .{};
        try std.testing.expectEqual(.none, gate.set_srp_host_name(&host, FakeApi, &thread, "host"));
        if (exit == .completed_removal) {
            // The name remains set while the signed removal is in flight.
            try gate.resume_if_done(&host, FakeApi, .idle, .disabled, has_srp_host_name(FakeApi, &thread));
            try std.testing.expect(!host.advertising);
        }
        // All three upstream exits clear the same name field.
        thread.host_info.mName = null;
        try gate.resume_if_done(&host, FakeApi, .entrust, .disabled, has_srp_host_name(FakeApi, &thread));
        try std.testing.expect(!host.advertising);
        try gate.resume_if_done(&host, FakeApi, .idle, .active, has_srp_host_name(FakeApi, &thread));
        try std.testing.expect(!host.advertising);
        try gate.resume_if_done(&host, FakeApi, .idle, .disabled, has_srp_host_name(FakeApi, &thread));
        try std.testing.expect(host.advertising);
        try std.testing.expect(!gate.paused);
    }
}

test "failed first SRP set releases admission on the next poll" {
    var gate: JoinGate = .{};
    var host: FakeHost = .{};
    var thread: FakeThread = .{};
    try std.testing.expectEqual(.failed, gate.set_srp_host_name(&host, FakeApi, &thread, null));
    try std.testing.expect(gate.paused);
    try std.testing.expect(!host.advertising);
    try std.testing.expect(!has_srp_host_name(FakeApi, &thread));
    try gate.resume_if_done(&host, FakeApi, .idle, .disabled, has_srp_host_name(FakeApi, &thread));
    try std.testing.expect(host.advertising);
    try std.testing.expect(!gate.paused);
}
