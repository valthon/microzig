//! Connection-scoped MPSL measurements for the pairing gate.
const std = @import("std");

// nRF BLE design, Timing budget: one RTC1 tick plus conversion rounding.
const reading_bound_us = 32;
pub const max_gap_us = 2_000 - reading_bound_us;
pub const max_step_us = 1_000 - reading_bound_us;
pub const min_control_gap_us = 100_000 + reading_bound_us;
pub const min_hold_us = 200_000 + reading_bound_us;
pub const disconnect_opcode = 0x0406;

// Core v6.2 Vol 1 Part F §2.62 and Vol 6 Part B §4.5.2.
const establishment_failed = 0x3e;

pub const RunAttempts = struct {
    pub const max_voids = 3;

    attempted: u8 = 0,
    repetitions: u8 = 0,
    voids: u8 = 0,

    /// Returns false when the run has exhausted its replacements.
    pub fn record(self: *RunAttempts, is_void: bool) bool {
        self.attempted += 1;
        if (is_void) {
            self.voids += 1;
        } else {
            self.repetitions += 1;
        }
        return self.voids <= max_voids;
    }
};

pub const Traffic = struct {
    pub const Phase = enum { pairing, hold };

    pairing: u32 = 0,
    hold: u32 = 0,

    pub fn record(self: *Traffic, phase: Phase, central: bool, handle: u16, pdu: []const u8) void {
        // Core v6.2 Vol 3 Part F §§3.4.5, 3.4.7. Both peer payloads
        // carry a four-byte counter. Match the opcode and value handle.
        const expected_opcode: u8 = if (central) 0x1b else 0x52;
        if (pdu.len != 7 or pdu[0] != expected_opcode or handle == 0 or
            std.mem.readInt(u16, pdu[1..3], .little) != handle)
            return;
        switch (phase) {
            .pairing => self.pairing +|= 1,
            .hold => self.hold +|= 1,
        }
    }

    pub fn passes(self: Traffic, hold_started: bool) bool {
        return self.pairing != 0 and (!hold_started or self.hold != 0);
    }
};

pub const Snapshot = struct {
    at_us: u64,
    longest_gap_us: u64,
    pends: u64,

    pub fn read(source: anytype) Snapshot {
        const stats = source.low_priority_stats();
        return .{
            .at_us = source.now_us(),
            .longest_gap_us = stats.longest_gap_us,
            .pends = stats.handled,
        };
    }
};

pub const Checkpoint = struct {
    snapshot: Snapshot,
    handled: u64,

    pub fn continue_to(self: Checkpoint, end: Snapshot) Snapshot {
        // Add the serviced pends before the checkpoint. An outstanding pend
        // counted there is already counted as outstanding or serviced at end.
        return .{
            .at_us = end.at_us,
            .longest_gap_us = @max(self.snapshot.longest_gap_us, end.longest_gap_us),
            .pends = self.handled +| end.pends,
        };
    }
};

pub const Window = struct {
    before: ?Snapshot = null,
    after: ?Snapshot = null,

    pub fn open(self: *Window, source: anytype) void {
        std.debug.assert(self.before == null);
        self.before = .read(source);
    }

    pub fn close(self: *Window, source: anytype) void {
        self.close_at(.read(source));
    }

    pub fn close_at(self: *Window, end: Snapshot) void {
        std.debug.assert(self.before != null and self.after == null);
        self.after = end;
    }

    pub fn duration_us(self: Window) ?u64 {
        const end = self.after orelse return null;
        return end.at_us - self.before.?.at_us;
    }

    pub fn passes(self: Window, control: bool) bool {
        const end = self.after orelse return false;
        if (end.pends == 0) return false;
        return if (control) end.longest_gap_us >= min_control_gap_us else end.longest_gap_us <= max_gap_us;
    }
};

// Core v6.2 Vol 4 Part E §§7.7.65.1, 7.7.65.3, 7.7.65.10 and 7.7.5.
pub const Parameters = struct {
    interval: u16,
    latency: u16,
    timeout: u16,

    pub const required: Parameters = .{ .interval = 6, .latency = 0, .timeout = 10 };

    fn read(data: *const [6]u8) Parameters {
        return .{ .interval = read16(data[0..2]), .latency = read16(data[2..4]), .timeout = read16(data[4..6]) };
    }

    fn read16(data: *const [2]u8) u16 {
        return std.mem.readInt(u16, data, .little);
    }
};

pub const Event = struct {
    handle: u16,
    detail: union(enum) {
        connected: Parameters,
        updated: Parameters,
        disconnected: u8,
    },

    pub fn parse(data: []const u8) ?Event {
        if (data.len < 2 or data[1] != data.len - 2) return null;
        switch (data[0]) {
            0x05 => {
                if (data.len != 6 or data[2] != 0) return null;
                return .{ .handle = Parameters.read16(data[3..5]), .detail = .{ .disconnected = data[5] } };
            },
            0x3e => {
                if (data.len < 6 or data[3] != 0) return null;
                const detail: @FieldType(Event, "detail") = switch (data[2]) {
                    1, 0x0a => conn: {
                        if (data.len != (if (data[2] == 1) @as(usize, 21) else 33)) return null;
                        break :conn .{ .connected = .read(data[data.len - 7 ..][0..6]) };
                    },
                    3 => update: {
                        if (data.len != 12) return null;
                        break :update .{ .updated = .read(data[6..12]) };
                    },
                    else => return null,
                };
                return .{ .handle = Parameters.read16(data[4..6]), .detail = detail };
            },
            else => return null,
        }
    }
};

pub const HostLink = struct {
    handle: ?u16,
    epoch: u32,
};

pub const Trial = struct {
    const Connection = struct { handle: u16, epoch: u32, initial: Parameters };
    pub const End = struct { reason: u8, own_disconnect: bool };
    pub const Change = enum { none, opened, closed };

    connection: ?Connection = null,
    bad_parameters: ?Parameters = null,
    end: ?End = null,
    disconnect_command: enum { idle, sent, accepted, refused } = .idle,
    extra_connection: bool = false,
    smp_started: bool = false,

    pub fn active(self: Trial, link: HostLink) bool {
        const connection = self.connection orelse return false;
        return self.end == null and link.handle == connection.handle and link.epoch == connection.epoch;
    }

    pub fn observe_acl(self: *Trial, packet: []const u8, link: HostLink) void {
        if (self.smp_started or !self.active(link) or packet.len < 8) return;
        // Core v6.2 Vol 4 Part E §5.4.2 and Vol 3 Part A §2.1. The
        // first fragment identifies the SMP channel even before reassembly.
        const flags = Parameters.read16(packet[0..2]);
        const pb = (flags >> 12) & 3;
        if (flags & 0x0fff != link.handle.? or flags & 0xc000 != 0 or pb == 1 or pb == 3) return;
        const acl_len = Parameters.read16(packet[2..4]);
        const l2cap_len = Parameters.read16(packet[4..6]);
        const cid = Parameters.read16(packet[6..8]);
        if (acl_len == packet.len - 4 and l2cap_len != 0 and l2cap_len >= packet.len - 8 and cid == 6)
            self.smp_started = true;
    }

    /// The nRF transport delivers the command reply before queued events.
    /// Validate the status for this epoch's app-owned Disconnect.
    pub fn observe_command_status(self: *Trial, packet: []const u8, link: HostLink) void {
        // Core v6.2 Vol 4 Part E §§7.1.6 and 7.7.15.
        if (self.disconnect_command != .sent or !self.active(link) or packet.len != 6 or
            packet[0] != 0x0f or packet[1] != 4 or Parameters.read16(packet[4..6]) != disconnect_opcode)
            return;
        self.disconnect_command = if (packet[2] == 0) .accepted else .refused;
    }

    fn check(self: *Trial, tuple: Parameters) void {
        if (self.bad_parameters == null and !std.meta.eql(tuple, Parameters.required))
            self.bad_parameters = tuple;
    }

    /// Accept only events that the host applied to this connection epoch.
    pub fn observe(self: *Trial, event: Event, before: HostLink, after: HostLink) Change {
        switch (event.detail) {
            .connected => |tuple| {
                if (before.handle != null or after.handle != event.handle or before.epoch != after.epoch) return .none;
                if (self.connection != null) {
                    self.extra_connection = true;
                    return .none;
                }
                self.connection = .{ .handle = event.handle, .epoch = after.epoch, .initial = tuple };
                self.check(tuple);
                return .opened;
            },
            .updated => |tuple| {
                if (event.handle == before.handle and self.active(before) and self.active(after)) self.check(tuple);
            },
            .disconnected => |reason| {
                if (event.handle != before.handle or !self.active(before) or after.handle != null or after.epoch != before.epoch +% 1)
                    return .none;
                // Core v6.2 Vol 1 Part F §2.22 assigns 0x16 to the local host.
                self.end = .{ .reason = reason, .own_disconnect = self.disconnect_command == .accepted and reason == 0x16 };
                return .closed;
            },
        }
        return .none;
    }

    pub fn passes(self: Trial, control: bool) bool {
        const end = self.end orelse return false;
        return end.reason != establishment_failed and self.bad_parameters == null and
            !self.extra_connection and (control or end.own_disconnect);
    }

    pub fn is_establishment_void(self: Trial) bool {
        const end = self.end orelse return false;
        return end.reason == establishment_failed and !self.smp_started and
            self.bad_parameters == null and !self.extra_connection;
    }
};

/// The control deliberately stays in one foreground call without servicing MPSL.
pub fn step_job(provider: anytype, control: bool) @TypeOf(provider.unit()) {
    while (true) {
        const result = try provider.unit();
        if (result != null or !control) return result;
    }
}

const FakeMpsl = struct {
    time: u64 = 0,
    pending_at: ?u64 = null,
    injections: u32 = 0,
    reads: u32 = 0,

    fn pend_swi5(self: *FakeMpsl) void {
        self.injections += 1;
        if (self.pending_at == null) self.pending_at = self.time;
    }

    fn now_us(self: *const FakeMpsl) u64 {
        return self.time;
    }

    fn low_priority_stats(self: *FakeMpsl) struct { longest_gap_us: u64, handled: u64 } {
        self.reads += 1;
        if (self.pending_at) |at| return .{ .longest_gap_us = self.time - at, .handled = 1 };
        return .{ .longest_gap_us = 0, .handled = 0 };
    }
};

const FakeProvider = struct {
    mpsl: *FakeMpsl,
    unit_us: u64,
    remaining: u32,

    fn unit(self: *FakeProvider) error{CryptoFailed}!?bool {
        self.mpsl.pend_swi5();
        self.mpsl.time += self.unit_us;
        self.remaining -= 1;
        return if (self.remaining == 0) true else null;
    }
};

test "ble_gate: a pend in the last step before disconnect counts in the repetition's window" {
    var mpsl: FakeMpsl = .{};
    var provider: FakeProvider = .{ .mpsl = &mpsl, .unit_us = 500, .remaining = 2 };
    var window: Window = .{};
    window.open(&mpsl);
    try std.testing.expectEqual(@as(?bool, null), try step_job(&provider, false));
    window.close(&mpsl);

    try std.testing.expectEqual(@as(u32, 1), mpsl.injections);
    try std.testing.expectEqual(@as(u32, 2), mpsl.reads);
    try std.testing.expectEqual(@as(u64, 0), window.before.?.pends);
    try std.testing.expectEqual(@as(u64, 1), window.after.?.pends);
    try std.testing.expectEqual(@as(u64, 500), window.after.?.longest_gap_us);
    try std.testing.expect(window.passes(false));
}

test "ble_gate: the control's whole-job step shows a gap at least the step's length" {
    var mpsl: FakeMpsl = .{};
    var provider: FakeProvider = .{ .mpsl = &mpsl, .unit_us = 40_000, .remaining = 3 };
    var window: Window = .{};
    window.open(&mpsl);
    const start = mpsl.now_us();
    try std.testing.expectEqual(@as(?bool, true), try step_job(&provider, true));
    const elapsed = mpsl.now_us() - start;
    window.close(&mpsl);

    try std.testing.expectEqual(@as(u32, 3), mpsl.injections);
    try std.testing.expectEqual(@as(u32, 2), mpsl.reads);
    try std.testing.expectEqual(@as(u64, 1), window.after.?.pends);
    try std.testing.expectEqual(@as(u64, 120_000), elapsed);
    try std.testing.expect(window.after.?.longest_gap_us >= elapsed);
    try std.testing.expect(window.passes(true));
    try std.testing.expect(!window.passes(false));
}

test "ble_gate: checks legacy and enhanced connection parameters and latches a bad update" {
    const legacy = [_]u8{ 0x3e, 19, 1, 0, 1, 0, 0, 0 } ++ @as([6]u8, @splat(0)) ++ [_]u8{ 6, 0, 0, 0, 10, 0, 0 };
    const enhanced = [_]u8{ 0x3e, 31, 0x0a, 0, 1, 0, 1, 0 } ++ @as([18]u8, @splat(0)) ++ [_]u8{ 6, 0, 1, 0, 11, 0, 0 };
    const idle: HostLink = .{ .handle = null, .epoch = 100 };
    const active: HostLink = .{ .handle = 1, .epoch = 100 };
    const ended: HostLink = .{ .handle = null, .epoch = 101 };

    var trial: Trial = .{};
    try std.testing.expectEqual(.opened, trial.observe(Event.parse(&legacy).?, idle, active));
    try std.testing.expectEqual(Parameters.required, trial.connection.?.initial);
    const unrelated = [_]u8{ 0x3e, 10, 3, 0, 2, 0, 7, 0, 0, 0, 10, 0 };
    _ = trial.observe(Event.parse(&unrelated).?, active, active);
    try std.testing.expectEqual(null, trial.bad_parameters);

    const bad = [_]u8{ 0x3e, 10, 3, 0, 1, 0, 7, 0, 0, 0, 10, 0 };
    const restored = [_]u8{ 0x3e, 10, 3, 0, 1, 0, 6, 0, 0, 0, 10, 0 };
    _ = trial.observe(Event.parse(&bad).?, active, active);
    _ = trial.observe(Event.parse(&restored).?, active, active);
    try std.testing.expectEqual(@as(u16, 7), trial.bad_parameters.?.interval);
    trial.disconnect_command = .sent;
    try std.testing.expectEqual(.closed, trial.observe(Event.parse(&.{ 5, 4, 0, 1, 0, 0x16 }).?, active, ended));
    try std.testing.expect(!trial.passes(false));
    try std.testing.expect(!trial.passes(true));

    trial = .{};
    try std.testing.expectEqual(.opened, trial.observe(Event.parse(&enhanced).?, idle, active));
    _ = trial.observe(Event.parse(&restored).?, active, active);
    try std.testing.expectEqual(Parameters{ .interval = 6, .latency = 1, .timeout = 11 }, trial.bad_parameters.?);
}

test "ble_gate: only a matching Disconnection Complete can close a trial" {
    const idle: HostLink = .{ .handle = null, .epoch = 100 };
    const active: HostLink = .{ .handle = 1, .epoch = 100 };
    const ended: HostLink = .{ .handle = null, .epoch = 101 };
    const old: HostLink = .{ .handle = 1, .epoch = 99 };
    const connected: Event = .{ .handle = 1, .detail = .{ .connected = .required } };
    const remote = Event.parse(&.{ 5, 4, 0, 1, 0, 8 }).?;
    const local = Event.parse(&.{ 5, 4, 0, 1, 0, 0x16 }).?;
    const accepted: []const u8 = &.{ 0x0f, 4, 0, 1, 6, 4 };
    const refused: []const u8 = &.{ 0x0f, 4, 2, 1, 6, 4 };
    var trial: Trial = .{};

    try std.testing.expectEqual(.none, trial.observe(local, old, idle));
    try std.testing.expectEqual(null, trial.end);
    try std.testing.expectEqual(.opened, trial.observe(connected, idle, active));
    // An accepted send followed by a timeout or reset has no terminal event.
    trial.disconnect_command = .sent;
    try std.testing.expect(!trial.passes(true));
    try std.testing.expectEqual(null, Event.parse(&.{ 5, 4, 1, 1, 0, 8 }));
    try std.testing.expectEqual(.none, trial.observe(remote, old, idle));
    try std.testing.expectEqual(.none, trial.observe(remote, active, active));
    try std.testing.expectEqual(.closed, trial.observe(remote, active, ended));
    try std.testing.expectEqual(Trial.End{ .reason = 8, .own_disconnect = false }, trial.end.?);
    try std.testing.expect(trial.passes(true));
    try std.testing.expect(!trial.passes(false));

    trial = .{};
    try std.testing.expectEqual(.opened, trial.observe(connected, idle, active));
    trial.disconnect_command = .sent;
    trial.observe_command_status(refused, active);
    try std.testing.expectEqual(.closed, trial.observe(local, active, ended));
    try std.testing.expect(trial.passes(true));
    try std.testing.expect(!trial.passes(false));

    trial = .{};
    try std.testing.expectEqual(.opened, trial.observe(connected, idle, active));
    trial.disconnect_command = .sent;
    trial.observe_command_status(accepted, active);
    try std.testing.expectEqual(.closed, trial.observe(local, active, ended));
    try std.testing.expect(trial.passes(false));
}

test "ble_gate: only 0x3e before SMP traffic is an establishment void" {
    const idle: HostLink = .{ .handle = null, .epoch = 100 };
    const active: HostLink = .{ .handle = 1, .epoch = 100 };
    const ended: HostLink = .{ .handle = null, .epoch = 101 };
    const connected: Event = .{ .handle = 1, .detail = .{ .connected = .required } };
    const att: []const u8 = &.{ 1, 0x20, 7, 0, 3, 0, 4, 0, 2, 23, 0 };
    const pairing_request: []const u8 = &.{ 1, 0x20, 11, 0, 7, 0, 6, 0, 1, 3, 0, 8, 16, 0, 0 };
    const Case = struct { reason: u8, packet: []const u8, want_void: bool };
    for ([_]Case{
        .{ .reason = 0x3e, .packet = att, .want_void = true },
        .{ .reason = 0x3e, .packet = pairing_request, .want_void = false },
        .{ .reason = 0x08, .packet = &.{}, .want_void = false },
    }) |case| {
        var trial: Trial = .{};
        try std.testing.expectEqual(.opened, trial.observe(connected, idle, active));
        trial.observe_acl(case.packet, active);
        const disconnect = Event.parse(&.{ 5, 4, 0, 1, 0, case.reason }).?;
        try std.testing.expectEqual(.closed, trial.observe(disconnect, active, ended));
        try std.testing.expectEqual(case.want_void, trial.is_establishment_void());
        try std.testing.expect(!trial.passes(false));
        if (case.reason == 0x3e) try std.testing.expect(!trial.passes(true));
    }
}

test "ble_gate: sliced and control attempts share the void replacement budget" {
    var attempts: RunAttempts = .{};
    try std.testing.expect(attempts.record(true));
    try std.testing.expect(attempts.record(true));
    for (0..10) |_| try std.testing.expect(attempts.record(false));
    // The control uses the last replacement and then exhausts the budget.
    try std.testing.expect(attempts.record(true));
    try std.testing.expectEqual(@as(u8, 10), attempts.repetitions);
    try std.testing.expect(!attempts.record(true));
    try std.testing.expectEqual(RunAttempts{ .attempted = 14, .repetitions = 10, .voids = 4 }, attempts);
}

test "ble_gate: a remote end after a disconnect request counts a pending SWI5 once" {
    const checkpoint: Checkpoint = .{
        .snapshot = .{ .at_us = 103_000, .longest_gap_us = 102_000, .pends = 2 },
        .handled = 1,
    };
    const end: Snapshot = .{ .at_us = 105_000, .longest_gap_us = 104_000, .pends = 3 };
    try std.testing.expectEqual(
        Snapshot{ .at_us = 105_000, .longest_gap_us = 104_000, .pends = 4 },
        checkpoint.continue_to(end),
    );
}

test "ble_gate: each applicable phase needs the peer's expected ATT traffic" {
    const value_handle = 6;
    const notify_handle = 8;
    const write: []const u8 = &.{ 0x52, value_handle, 0, 0, 0, 0, 0 };
    const notification: []const u8 = &.{ 0x1b, notify_handle, 0, 0, 0, 0, 0 };
    var peripheral: Traffic = .{};
    peripheral.record(.pairing, false, value_handle, notification);
    peripheral.record(.pairing, false, value_handle, &.{ 0x52, notify_handle, 0, 0, 0, 0, 0 });
    peripheral.record(.pairing, false, value_handle, &.{ 0x52, value_handle, 0 });
    try std.testing.expect(!peripheral.passes(false));
    peripheral.record(.pairing, false, value_handle, write);
    try std.testing.expect(peripheral.passes(false));
    try std.testing.expect(!peripheral.passes(true));
    peripheral.record(.hold, false, value_handle, write);
    try std.testing.expect(peripheral.passes(true));

    var central: Traffic = .{};
    central.record(.hold, true, notify_handle, notification);
    try std.testing.expect(!central.passes(true));
    central.record(.pairing, true, notify_handle, &.{ 0x1d, notify_handle, 0, 0, 0, 0, 0 });
    try std.testing.expect(!central.passes(true));
    central.record(.pairing, true, notify_handle, notification);
    try std.testing.expect(central.passes(true));
}
