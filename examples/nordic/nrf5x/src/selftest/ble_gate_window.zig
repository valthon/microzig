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
    usb_voids: u8 = 0,

    /// Returns false when the run has exhausted its replacements.
    pub fn record(self: *RunAttempts, outcome: Trial.Outcome) bool {
        self.attempted += 1;
        if (outcome.is_void()) {
            self.voids += 1;
            if (outcome == .usb_void) self.usb_voids += 1;
        } else {
            self.repetitions += 1;
        }
        return self.voids <= max_voids;
    }
};

pub const Traffic = struct {
    pub const Phase = enum { pairing, hold };

    // One supervision timeout (Core v6.2 Vol 6 Part B §4.5.2) at the required
    // parameters, with the same RTC reading allowance as the window. Each peer
    // pauses its sends while its own pairing crypto runs in one step, for
    // tens of milliseconds, so a bound at a few connection intervals fails
    // on the peer's pause rather than on a stalled link.
    pub const max_gap_us: u64 = @as(u64, Parameters.required.timeout) * 10_000 - reading_bound_us;

    const Span = struct {
        last_us: ?u64 = null,
        longest_gap_us: u64 = 0,
        packets: u32 = 0,
        finished: bool = false,

        pub fn begin(self: *Span, now: u64) void {
            if (!self.finished and self.last_us == null) self.last_us = now;
        }

        fn sample_gap(self: *Span, now: u64) void {
            if (self.last_us) |last| self.longest_gap_us = @max(self.longest_gap_us, now -| last);
        }

        pub fn finish(self: *Span, now: u64) void {
            if (self.finished) return;
            self.sample_gap(now);
            self.finished = true;
        }

        pub fn exclude_blocked_time(self: *Span, elapsed_us: u64) void {
            if (self.finished) return;
            if (self.last_us) |last| self.last_us = last +| elapsed_us;
        }

        fn passes(self: Span) bool {
            return self.packets != 0 and self.longest_gap_us <= Traffic.max_gap_us;
        }
    };

    pairing: Span = .{},
    hold: Span = .{},

    pub fn freeze(self: *Traffic, now: u64) void {
        self.pairing.finish(now);
        self.hold.finish(now);
    }

    pub fn record(self: *Traffic, phase: Phase, now: u64, central: bool, handle: u16, pdu: []const u8) void {
        // Core v6.2 Vol 3 Part F §§3.4.5, 3.4.7. Both peer payloads
        // carry a four-byte counter. Match the opcode and value handle.
        const expected_opcode: u8 = if (central) 0x1b else 0x52;
        if (pdu.len != 7 or pdu[0] != expected_opcode or handle == 0 or
            std.mem.readInt(u16, pdu[1..3], .little) != handle)
            return;
        const span = switch (phase) {
            .pairing => &self.pairing,
            .hold => &self.hold,
        };
        const last = span.last_us orelse return;
        if (span.finished or now < last) return;
        span.sample_gap(now);
        span.last_us = now;
        span.packets +|= 1;
    }

    pub fn passes(self: Traffic) bool {
        return self.pairing.passes() and self.hold.passes();
    }
};

pub const Snapshot = struct {
    at_us: u64,
    longest_gap_us: u64,
    pends: u64,
    usb_activity: bool = false,

    pub fn read(source: anytype) Snapshot {
        const stats = source.low_priority_stats();
        return .{
            .at_us = source.now_us(),
            .longest_gap_us = stats.longest_gap_us,
            .pends = stats.handled,
            .usb_activity = source.usb_activity(),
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
            .usb_activity = self.snapshot.usb_activity or end.usb_activity,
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

    /// Takes the end sample of a window that no accepted Disconnection Complete closed: a
    /// procedure error, or a Disconnect that timed out or was refused. Without it, USB activity
    /// latched after the opening sample would go unseen and a USB void would count as a failure.
    /// Call it at the end of every measured trial, before USB service resumes.
    pub fn settle(self: *Window, source: anytype, checkpoint: ?Checkpoint) void {
        if (self.before == null or self.after != null) return;
        const end: Snapshot = .read(source);
        self.close_at(if (checkpoint) |taken| taken.continue_to(end) else end);
    }

    pub fn classify(self: Window, outcome: Trial.Outcome) Trial.Outcome {
        const before = self.before orelse return outcome;
        // settle() ran: an opened window always has its end sample here.
        std.debug.assert(self.after != null);
        // An already-latched event is ambiguous. Keep it as evidence since
        // a second event of the same kind cannot change the latched bit.
        if (before.usb_activity or (self.after != null and self.after.?.usb_activity)) return .usb_void;
        return outcome;
    }

    pub fn duration_us(self: Window) ?u64 {
        const start = self.before orelse return null;
        const end = self.after orelse return null;
        return end.at_us -| start.at_us;
    }

    pub fn passes(self: Window, control: bool) bool {
        const start = self.before orelse return false;
        const end = self.after orelse return false;
        if (end.at_us < start.at_us or end.pends == 0) return false;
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

/// The reasons a Disconnection Complete gives the host that sent the Disconnect: 0x16,
/// Connection Terminated by Local Host (Core v6.2 Vol 1 Part F §2.22), or 0x22, LL Response
/// Timeout, when the termination ends on its timer because the peer's acknowledgement never
/// arrived (Vol 4 Part E §7.1.6).
pub fn local_termination(reason: u8) bool {
    return reason == 0x16 or reason == 0x22;
}

pub const HostLink = struct {
    handle: ?u16,
    epoch: u32,
};

pub const Trial = struct {
    const Connection = struct { handle: u16, epoch: u32, initial: Parameters };
    pub const End = struct { reason: u8, own_disconnect: bool };
    pub const Change = enum { none, opened, closed };
    pub const Termination = enum { completed, disconnected, local_error };
    pub const Outcome = enum {
        completed,
        establishment_void,
        usb_void,
        failed,

        pub fn is_void(self: Outcome) bool {
            return self == .establishment_void or self == .usb_void;
        }
    };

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
                self.end = .{ .reason = reason, .own_disconnect = self.disconnect_command == .accepted and local_termination(reason) };
                return .closed;
            },
        }
        return .none;
    }

    pub fn classify(self: Trial, termination: Termination, hold_started: bool) Outcome {
        const end = self.end orelse return .failed;
        if (self.bad_parameters != null or self.extra_connection) return .failed;
        switch (termination) {
            .completed => return if (hold_started and end.own_disconnect) .completed else .failed,
            .local_error => return .failed,
            .disconnected => {
                if (hold_started) return .failed;
                if (end.reason == establishment_failed and !self.smp_started) return .establishment_void;
                return .failed;
            },
        }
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
    ep0_datadone: bool = false,

    fn pend_swi5(self: *FakeMpsl) void {
        self.injections += 1;
        if (self.pending_at == null) self.pending_at = self.time;
    }

    fn usb_activity(self: *const FakeMpsl) bool {
        return self.ep0_datadone;
    }

    fn now_us(self: *const FakeMpsl) u64 {
        return self.time;
    }

    fn low_priority_stats(self: *FakeMpsl) struct { longest_gap_us: u64, handled: u64 } {
        self.reads += 1;
        if (self.pending_at) |at| return .{ .longest_gap_us = self.time -| at, .handled = 1 };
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
    const elapsed = mpsl.now_us() -| start;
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
    try std.testing.expectEqual(.failed, trial.classify(.completed, true));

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
    try std.testing.expectEqual(.failed, trial.classify(.disconnected, false));
    try std.testing.expectEqual(null, Event.parse(&.{ 5, 4, 1, 1, 0, 8 }));
    try std.testing.expectEqual(.none, trial.observe(remote, old, idle));
    try std.testing.expectEqual(.none, trial.observe(remote, active, active));
    try std.testing.expectEqual(.closed, trial.observe(remote, active, ended));
    try std.testing.expectEqual(Trial.End{ .reason = 8, .own_disconnect = false }, trial.end.?);
    try std.testing.expectEqual(.failed, trial.classify(.completed, true));

    trial = .{};
    try std.testing.expectEqual(.opened, trial.observe(connected, idle, active));
    trial.disconnect_command = .sent;
    trial.observe_command_status(refused, active);
    try std.testing.expectEqual(.closed, trial.observe(local, active, ended));
    try std.testing.expectEqual(.failed, trial.classify(.completed, true));

    trial = .{};
    try std.testing.expectEqual(.opened, trial.observe(connected, idle, active));
    trial.disconnect_command = .sent;
    trial.observe_command_status(accepted, active);
    try std.testing.expectEqual(.closed, trial.observe(local, active, ended));
    try std.testing.expectEqual(.completed, trial.classify(.completed, true));

    // The termination timer expired before the peer acknowledged the gate's own Disconnect.
    const unacknowledged = Event.parse(&.{ 5, 4, 0, 1, 0, 0x22 }).?;
    trial = .{};
    try std.testing.expectEqual(.opened, trial.observe(connected, idle, active));
    trial.disconnect_command = .sent;
    trial.observe_command_status(accepted, active);
    try std.testing.expectEqual(.closed, trial.observe(unacknowledged, active, ended));
    try std.testing.expectEqual(Trial.End{ .reason = 0x22, .own_disconnect = true }, trial.end.?);
    try std.testing.expectEqual(.completed, trial.classify(.completed, true));

    trial = .{};
    try std.testing.expectEqual(.opened, trial.observe(connected, idle, active));
    trial.disconnect_command = .sent;
    trial.observe_command_status(refused, active);
    try std.testing.expectEqual(.closed, trial.observe(unacknowledged, active, ended));
    try std.testing.expectEqual(.failed, trial.classify(.completed, true));

    trial = .{};
    try std.testing.expectEqual(.opened, trial.observe(connected, idle, active));
    trial.disconnect_command = .sent;
    try std.testing.expectEqual(.closed, trial.observe(unacknowledged, active, ended));
    try std.testing.expectEqual(.failed, trial.classify(.completed, true));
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
        const expected: Trial.Outcome = if (case.want_void) .establishment_void else .failed;
        try std.testing.expectEqual(expected, trial.classify(.disconnected, false));
        try std.testing.expectEqual(.failed, trial.classify(.local_error, false));
    }
}

test "ble_gate: a control 0x3e before SMP is void within the shared replacement budget" {
    var attempts: RunAttempts = .{};
    for (0..2) |_| try std.testing.expect(attempts.record(.establishment_void));
    for (0..10) |_| try std.testing.expect(attempts.record(.completed));
    // The control uses the last replacement and then exhausts the budget.
    const trial: Trial = .{ .end = .{ .reason = 0x3e, .own_disconnect = false } };
    const outcome = trial.classify(.disconnected, false);
    try std.testing.expectEqual(.establishment_void, outcome);
    try std.testing.expect(attempts.record(outcome));
    try std.testing.expectEqual(@as(u8, 10), attempts.repetitions);
    try std.testing.expect(!attempts.record(outcome));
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

test "ble_gate: only the peer's expected ATT traffic fills each phase" {
    const write: []const u8 = &.{ 0x52, 6, 0, 0, 0, 0, 0 };
    const notification: []const u8 = &.{ 0x1b, 8, 0, 0, 0, 0, 0 };

    var traffic: Traffic = .{};
    traffic.record(.pairing, 0, false, 6, write);
    traffic.pairing.begin(1);
    traffic.hold.begin(2);
    traffic.record(.hold, 3, true, 8, notification);
    traffic.record(.pairing, 2, false, 6, notification);
    traffic.record(.pairing, 2, false, 8, write);
    traffic.record(.pairing, 2, false, 6, write[0..3]);
    try std.testing.expect(!traffic.passes());
    traffic.record(.pairing, 2, false, 6, write);
    try std.testing.expect(traffic.passes());
}

test "ble_gate: packet gaps include both boundaries and the interval between packets in each phase" {
    const notification: []const u8 = &.{ 0x1b, 8, 0, 0, 0, 0, 0 };
    const limit = Traffic.max_gap_us;
    for ([_]Traffic.Phase{ .pairing, .hold }) |phase| {
        for ([_]enum { first, middle, last }{ .first, .middle, .last }) |gap| {
            for ([_]u64{ limit, limit + 1 }) |length| {
                var traffic: Traffic = .{};
                traffic.pairing.begin(0);
                traffic.hold.begin(0);
                traffic.record(.pairing, 0, true, 8, notification);
                traffic.record(.hold, 0, true, 8, notification);
                const span = if (phase == .pairing) &traffic.pairing else &traffic.hold;
                span.* = .{};
                span.begin(0);
                const first = if (gap == .first) length else 7_500;
                const second = first + if (gap == .middle) length else 7_500;
                traffic.record(phase, first, true, 8, notification);
                traffic.record(phase, second, true, 8, notification);
                span.finish(second + if (gap == .last) length else 7_500);
                try std.testing.expectEqual(length <= limit, traffic.passes());
            }
        }
    }
}

test "ble_gate: a first SMP fragment during Disconnect cannot open pairing traffic" {
    const idle: HostLink = .{ .handle = null, .epoch = 100 };
    const active: HostLink = .{ .handle = 1, .epoch = 100 };
    const connected: Event = .{ .handle = 1, .detail = .{ .connected = .required } };
    const pairing_request: []const u8 = &.{ 1, 0x20, 11, 0, 7, 0, 6, 0, 1, 3, 0, 8, 16, 0, 0 };
    var trial: Trial = .{};
    var traffic: Traffic = .{};
    try std.testing.expectEqual(.opened, trial.observe(connected, idle, active));
    traffic.freeze(1_000);
    const frozen = traffic;

    trial.observe_acl(pairing_request, active);
    try std.testing.expect(trial.smp_started);
    traffic.pairing.begin(2_000);
    traffic.freeze(1_000);
    try std.testing.expectEqual(frozen, traffic);
}

test "ble_gate: crypto steps and ATT packets cannot move a Disconnect cutoff" {
    const notification: []const u8 = &.{ 0x1b, 8, 0, 0, 0, 0, 0 };
    for ([_]Traffic.Phase{ .pairing, .hold }) |phase| {
        var traffic: Traffic = .{};
        const span = if (phase == .pairing) &traffic.pairing else &traffic.hold;
        span.begin(1_000);
        traffic.record(phase, 2_000, true, 8, notification);
        traffic.freeze(5_000);
        try std.testing.expectEqual(@as(u64, 3_000), span.longest_gap_us);
        const frozen = traffic;

        traffic.pairing.exclude_blocked_time(120_000);
        traffic.record(phase, 126_000, true, 8, notification);
        traffic.freeze(127_000);
        try std.testing.expectEqual(frozen, traffic);
    }
}

test "ble_gate: reversed time boundaries do not underflow" {
    const start: Snapshot = .{ .at_us = 2_000, .longest_gap_us = 0, .pends = 0 };
    const end: Snapshot = .{ .at_us = 1_000, .longest_gap_us = 0, .pends = 1 };
    const window: Window = .{ .before = start, .after = end };
    try std.testing.expectEqual(@as(?u64, 0), window.duration_us());
    try std.testing.expect(!window.passes(false));

    var traffic: Traffic = .{};
    traffic.pairing.begin(start.at_us);
    traffic.freeze(end.at_us);
    try std.testing.expectEqual(@as(u64, 0), traffic.pairing.longest_gap_us);
}

test "ble_gate: supervision loss during the control's first key-pair step fails" {
    const Provider = struct {
        inner: FakeProvider,
        pending_disconnect: ?Event = null,

        fn unit(self: *@This()) error{CryptoFailed}!?bool {
            const result = try self.inner.unit();
            if (result == null and self.pending_disconnect == null) {
                // Queue 0x08 during the step. Deliver it when foreground receive resumes.
                self.pending_disconnect = Event.parse(&.{ 5, 4, 0, 1, 0, 0x08 }).?;
            }
            return result;
        }
    };
    const idle: HostLink = .{ .handle = null, .epoch = 100 };
    const active: HostLink = .{ .handle = 1, .epoch = 100 };
    const ended: HostLink = .{ .handle = null, .epoch = 101 };
    var trial: Trial = .{};
    try std.testing.expectEqual(.opened, trial.observe(.{ .handle = 1, .detail = .{ .connected = .required } }, idle, active));
    trial.observe_acl(&.{ 1, 0x20, 11, 0, 7, 0, 6, 0, 1, 3, 0, 8, 16, 0, 0 }, active);
    try std.testing.expect(trial.smp_started);

    var mpsl: FakeMpsl = .{};
    var window: Window = .{};
    window.open(&mpsl);
    var provider: Provider = .{ .inner = .{ .mpsl = &mpsl, .unit_us = 60_000, .remaining = 2 } };
    try std.testing.expectEqual(@as(?bool, true), try step_job(&provider, true));
    try std.testing.expect(provider.pending_disconnect != null);
    try std.testing.expectEqual(.closed, trial.observe(provider.pending_disconnect.?, active, ended));
    window.close(&mpsl);
    try std.testing.expect(window.passes(true));
    try std.testing.expectEqual(.failed, trial.classify(.disconnected, false));
}

test "ble_gate: a hold interrupted by a local error fails even after our disconnect" {
    const trial: Trial = .{ .smp_started = true, .end = .{ .reason = 0x16, .own_disconnect = true } };
    try std.testing.expectEqual(.completed, trial.classify(.completed, true));
    try std.testing.expectEqual(.failed, trial.classify(.local_error, true));
    try std.testing.expectEqual(.failed, trial.classify(.completed, false));
}

pub fn usb_poll_allowed(measuring: bool) bool {
    return !measuring;
}

pub fn cdc_in_idle(cdc: anytype) bool {
    return cdc.tx_end == 0 and cdc.tx_ready.load(.seq_cst) and !cdc.tx_zlp_pending.load(.seq_cst);
}

test "a measured BLE trial never polls USB" {
    try std.testing.expect(usb_poll_allowed(false));
    try std.testing.expect(!usb_poll_allowed(true));
}

test "a BLE trial waits for the data packet and its terminating ZLP" {
    const CDC = struct {
        tx_end: usize = 0,
        tx_ready: std.atomic.Value(bool) = .init(true),
        tx_zlp_pending: std.atomic.Value(bool) = .init(false),
    };
    var cdc: CDC = .{};
    try std.testing.expect(cdc_in_idle(&cdc));
    cdc.tx_end = 64;
    try std.testing.expect(!cdc_in_idle(&cdc));
    cdc.tx_end = 0;
    cdc.tx_ready.store(false, .seq_cst);
    cdc.tx_zlp_pending.store(true, .seq_cst);
    try std.testing.expect(!cdc_in_idle(&cdc));
    cdc.tx_zlp_pending.store(false, .seq_cst);
    try std.testing.expect(!cdc_in_idle(&cdc));
    cdc.tx_ready.store(true, .seq_cst);
    try std.testing.expect(cdc_in_idle(&cdc));
}

const GateTest_IO = struct {
    const CDC = struct {
        tx_end: usize = 0,
        tx_ready: std.atomic.Value(bool) = .init(true),
        tx_zlp_pending: std.atomic.Value(bool) = .init(false),
        written: usize = 0,

        pub fn write(self: *@This(), bytes: []const u8) usize {
            self.written += bytes.len;
            return bytes.len;
        }

        pub fn flush(_: *@This()) bool {
            return true;
        }

        /// A session that data may flow in (`CDC.Runtime.Session.eligible`).
        pub fn session(_: *const @This()) struct {
            pub fn eligible(_: @This()) bool {
                return true;
            }
        } {
            return .{};
        }
    };
    const State = struct {
        lines: struct {
            connection: ?u64 = 1,
            fragment: []const u8 = "",

            pub fn sync(self: *@This(), current: ?u64) void {
                self.connection = current;
                self.clear();
            }

            pub fn clear(self: *@This()) void {
                self.fragment = "";
            }
        } = .{},
        report_offset: usize = 0,
        replay_at: u64 = 0,
        terminal_generation: ?u32 = null,
    };
    runtime: CDC = .{},
    generation: u32 = 1,
    polls: usize = 0,
    active: bool = false,

    pub fn poll_usb(self: *@This()) void {
        self.polls += 1;
        if (!self.runtime.tx_ready.load(.seq_cst) and !self.runtime.tx_zlp_pending.swap(false, .seq_cst))
            self.runtime.tx_ready.store(true, .seq_cst);
    }

    pub fn set_trial_active(self: *@This(), active: bool) void {
        self.active = active;
    }

    pub fn trial_active(self: *@This()) bool {
        return self.active;
    }

    pub fn cdc(self: *@This()) ?*CDC {
        return &self.runtime;
    }

    pub fn connection(_: *@This()) ?u64 {
        return 1;
    }

    pub fn terminal_generation(self: *@This()) ?u32 {
        return self.generation;
    }

    pub fn now_us(_: *@This()) u64 {
        return 1;
    }

    pub fn feed(_: *@This()) void {}
    pub fn service_radio(_: *@This()) void {}
};

test "the default BLE gate pump clears a command fragment and replays the prompt after DTR" {
    const gate = @import("ble_gate.zig");
    var transport: GateTest_IO = .{};
    var state: GateTest_IO.State = .{};
    const prompt = "BLE_GATE send central\r\n";
    gate.pump_console(&transport, &state, prompt);
    try std.testing.expectEqual(prompt.len, transport.runtime.written);
    state.lines.fragment = "c";
    transport.generation = 2;
    gate.pump_console(&transport, &state, prompt);
    try std.testing.expectEqualStrings("", state.lines.fragment);
    try std.testing.expectEqual(2 * prompt.len, transport.runtime.written);
}

test "the production BLE gate run drains a ZLP before a trial and its pump cannot poll in it" {
    const gate = @import("ble_gate.zig");
    const Result = struct {
        transport: *GateTest_IO,
        attempts: RunAttempts = .{},
        polls_at_entry: usize = 0,
        polls_in_trial: usize = 0,
        in_idle_at_entry: bool = false,
        measured: bool = false,

        pub fn begin(_: *@This(), _: gate.Role) bool {
            return true;
        }

        pub fn cdc_timeout(_: *@This(), _: gate.Role) void {
            unreachable;
        }

        pub fn measure(self: *@This(), _: gate.Role) void {
            self.in_idle_at_entry = cdc_in_idle(&self.transport.runtime);
            self.polls_at_entry = self.transport.polls;
            self.measured = self.transport.trial_active();
            var state: GateTest_IO.State = .{};
            gate.pump_console(self.transport, &state, "");
            self.polls_in_trial = self.transport.polls - self.polls_at_entry;
        }

        pub fn attempt(_: *@This(), _: gate.Role, _: void) bool {
            return false;
        }

        pub fn finish(_: *@This(), _: gate.Role) void {}
    };
    var transport: GateTest_IO = .{};
    transport.runtime.tx_ready.store(false, .seq_cst);
    transport.runtime.tx_zlp_pending.store(true, .seq_cst);
    var result: Result = .{ .transport = &transport };
    gate.run(.central, &transport, &result);
    try std.testing.expect(result.measured);
    try std.testing.expect(result.in_idle_at_entry);
    try std.testing.expectEqual(2, result.polls_at_entry);
    try std.testing.expectEqual(0, result.polls_in_trial);
    try std.testing.expect(!transport.active);
}

test "an EP0 data event latched inside the BLE window voids the trial" {
    var hardware: FakeMpsl = .{};
    var window: Window = .{};
    window.open(&hardware);
    hardware.ep0_datadone = true;
    window.close(&hardware);
    const outcome = window.classify(.completed);
    try std.testing.expectEqual(.usb_void, outcome);
    try std.testing.expect(hardware.ep0_datadone);

    var attempts: RunAttempts = .{};
    for (0..RunAttempts.max_voids) |_| try std.testing.expect(attempts.record(outcome));
    try std.testing.expect(!attempts.record(outcome));
    try std.testing.expectEqual(RunAttempts{ .attempted = 4, .voids = 4, .usb_voids = 4 }, attempts);
}

test "a window left open by a failed cleanup still samples USB activity and voids the trial" {
    // No accepted Disconnection Complete: the Disconnect timed out, or was never sent.
    for ([_]bool{ false, true }) |sent_disconnect| {
        var hardware: FakeMpsl = .{};
        var window: Window = .{};
        window.open(&hardware);
        hardware.time = 3_000;
        const checkpoint: ?Checkpoint = if (sent_disconnect) .{ .snapshot = .read(&hardware), .handled = 0 } else null;
        hardware.time = 5_000;
        hardware.ep0_datadone = true;
        window.settle(&hardware, checkpoint);
        try std.testing.expectEqual(@as(?u64, 5_000), window.duration_us());
        try std.testing.expectEqual(.usb_void, window.classify(.failed));
    }

    // Without USB activity the failure stands and is scored.
    var quiet: FakeMpsl = .{};
    var window: Window = .{};
    window.open(&quiet);
    quiet.time = 5_000;
    window.settle(&quiet, null);
    try std.testing.expectEqual(.failed, window.classify(.failed));
}

test "the production BLE gate settles the window after cleanup on every measure exit" {
    const source = @embedFile("ble_gate.zig");
    const start = std.mem.indexOf(u8, source, "fn measure(") orelse return error.MissingMeasure;
    const end = std.mem.indexOfPos(u8, source, start, "\n    }\n") orelse return error.MissingMeasureEnd;
    const body = source[start..end];
    const cleanup = std.mem.indexOf(u8, body, "disconnect() catch |err| break :cleanup err;") orelse return error.MissingCleanup;
    const settle = std.mem.indexOf(u8, body, "repetition.window.settle(source, repetition.disconnect_checkpoint);") orelse
        return error.MissingSettle;
    try std.testing.expect(cleanup < settle);
    // No return between the cleanup and the end sample.
    try std.testing.expect(std.mem.indexOf(u8, body[cleanup..settle], "return") == null);
}

test "settling keeps the end sample of a closed window and leaves an unopened one alone" {
    var hardware: FakeMpsl = .{};
    var window: Window = .{};
    window.settle(&hardware, null);
    try std.testing.expectEqual(Window{}, window);

    window.open(&hardware);
    hardware.time = 1_000;
    window.close(&hardware);
    const closed = window;
    hardware.time = 2_000;
    hardware.ep0_datadone = true;
    window.settle(&hardware, null);
    try std.testing.expectEqual(closed, window);
}

test "a pre-latched USB event cannot establish a clean window" {
    var hardware: FakeMpsl = .{ .ep0_datadone = true };
    var window: Window = .{};
    window.open(&hardware);
    window.close(&hardware);
    try std.testing.expectEqual(.usb_void, window.classify(.completed));
}
