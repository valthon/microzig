//! Each scenario gives the ledger and the reducer fixture the same stimuli.
const std = @import("std");
const Radio = @import("drivers").base.IEEE802154_Radio;
const reference = @import("reference_model.zig");
const fixture = @import("portable_fixture.zig");
const core = @import("portable_core.zig");
const lifecycle = @import("portable_lifecycle.zig");
const rf_binding = @import("portable_rf_binding.zig");
const Control = @import("portable_rx_control.zig").Control;

test {
    _ = @import("portable_trace.zig");
}

const Phase = reference.Phase;
const Call = reference.Call;
const Input = reference.Injection;
const Point = reference.Point;
const Stimulus = reference.Stimulus;
const Latch = reference.Latch;

const data = [_]u8{ 1, 8, 7, 0x34, 0x12, 1, 0 };
const requesting = [_]u8{ 0x21, 8, 7, 0x34, 0x12, 1, 0 };
const data_request = [_]u8{ 0x63, 0x88, 7, 0x34, 0x12, 1, 0, 2, 0, 4 };
const ack = [_]u8{ 2, 0, 7 };
const pending_ack = [_]u8{ 0x12, 0, 7 };

fn at(point: Point, input: Stimulus) Input {
    return .{ .at = point, .stimulus = input };
}

fn latch(point: Point, which: Latch) Input {
    return at(point, .{ .visible = .{ .latch = which } });
}

fn reason(point: Point, which: Latch, value: u8) Input {
    return at(point, .{ .visible = .{ .latch = which, .reason = value } });
}

fn packet(point: Point, bytes: []const u8, channel: u8) Input {
    return at(point, .{ .rx_end = .{ .bytes = bytes, .channel = channel } });
}

fn peer(point: Point, bytes: []const u8, channel: u8) Input {
    return at(point, .{ .peer_end = .{ .bytes = bytes, .channel = channel } });
}

fn tx(bytes: []const u8, channel: u8, cca: bool, backoffs: u8) Call {
    return .{ .tx = .{ .bytes = bytes, .channel = channel, .csma_ca = cca, .max_csma_backoffs = backoffs, .max_frame_retries = 0 } };
}

const Scenario = struct {
    ideal: reference.Model = .{},
    mac: fixture.Mac = .{},
    /// The record was full after the previous step.
    recorded: bool = false,

    fn setup(self: *Scenario, phase: Phase) !void {
        try self.step(.{ .init = true }, &.{});
        try self.step(.{ .setting = .{ .pan = 0x1234 } }, &.{});
        try self.step(.{ .setting = .{ .short = 1 } }, &.{});
        if (phase != .D) try self.step(.{ .enable = true }, &.{});
        switch (phase) {
            .D, .I => {},
            .R => try self.step(.{ .receive = 11 }, &.{}),
            .B => try self.step(tx(&requesting, 11, true, 2), &.{}),
            .A => {
                try self.step(.{ .receive = 11 }, &.{});
                try self.step(null, &.{ packet(.read, &requesting, 11), latch(.read, .rx_end) });
            },
            .C => try self.step(tx(&requesting, 11, true, 0), &.{}),
            .T, .W => {
                try self.step(tx(&requesting, 11, false, 0), &.{});
                if (phase == .W) try self.step(null, &.{ at(.read, .{ .time = 800 }), at(.read, .tx_end), latch(.read, .tx_end) });
            },
            .M => try self.step(.{ .scan = .{ .channel = 11, .duration = 500 } }, &.{}),
        }
        try std.testing.expectEqual(phase, self.ideal.phase());
    }

    fn step(self: *Scenario, call: ?Call, script: []const Input) !void {
        _ = try self.dispatch(call, script);
    }

    fn dispatch(self: *Scenario, call: ?Call, script: []const Input) !reference.Reply {
        const before = if (core.enhanced) self.ideal else {};
        const expected = self.ideal.dispatch(call, script) catch |err| {
            std.debug.print("model step {d} {s} at injection {d}\n", .{ self.mac.calls + 1, call_name(call), self.ideal.cursor });
            return err;
        };
        if (core.enhanced) try self.check_other_arms(&before, call, script, expected);
        self.mac.expected = self.ideal.actions();
        self.mac.checkpoints = self.ideal.checkpoints[0..self.ideal.checkpoint_count];
        const actual = try self.mac.dispatch(call, script);
        self.compare(expected, actual) catch |err| {
            std.debug.print("step {d} {s}, model phase {s}, reducer phase {s}\n", .{
                self.mac.calls, call_name(call), @tagName(self.ideal.phase()), @tagName(self.mac.state.phase),
            });
            return err;
        };
        return actual;
    }

    /// The stale-arm test finds an arm that serves no window only in a
    /// service on behalf of a Close, or after `receive_after` applied. That
    /// Close then leaves what it leaves when it stops the arm itself
    /// (esp-openthread.md proposal 15).
    fn check_other_arms(self: *const Scenario, before: *const reference.Model, call: ?Call, script: []const Input, reply: reference.Reply) !void {
        const model = &self.ideal;
        if (!model.retired_other_arm or model.receive_after_applied) return;
        switch (call orelse return error.StaleArm) {
            .sleep, .disable, .deinit => {},
            else => return error.StaleArm,
        }
        var base = before.*;
        base.window_arms_only = true;
        try std.testing.expectEqualDeep(try base.dispatch(call, script), reply);
        try std.testing.expect(!base.retired_other_arm);
        try std.testing.expectEqual(base.phase(), model.phase());
        try std.testing.expectEqualDeep(base.ledger(), model.ledger());
        inline for (.{
            "settings",     "channel", "request", "window",  "reception", "sender",   "deadline",    "tokens",           "leases",
            "idle_started", "sticky",  "queued",  "current", "next",      "borrowed", "tx_dma_live", "own_ack_dma_live", "quarantined",
        }) |field| try std.testing.expectEqualDeep(@field(base, field), @field(model, field));
    }

    fn compare(self: *Scenario, expected: reference.Reply, actual: reference.Reply) !void {
        if (@as(std.meta.Tag(reference.Reply), expected) != @as(std.meta.Tag(reference.Reply), actual)) return error.CallTag;
        try std.testing.expectEqualDeep(expected, actual);
        const model = &self.ideal;
        const state = &self.mac.state;
        try std.testing.expectEqualStrings(@tagName(model.phase()), @tagName(state.phase));
        try std.testing.expectEqual(model.installed, state.installed);
        try std.testing.expectEqual(model.tx_dma_live, state.tx_dma_live);
        try std.testing.expectEqual(model.own_ack_dma_live, state.own_ack_dma_live);
        try std.testing.expectEqual(model.channel, state.channel);
        const settings = state.settings();
        try std.testing.expectEqual(model.settings.pan, settings.filter.pan);
        try std.testing.expectEqual(model.settings.short, settings.filter.short);
        try std.testing.expectEqual(model.settings.extended, settings.filter.extended);
        try std.testing.expectEqual(model.settings.coordinator, settings.filter.coordinator);
        if (comptime core.enhanced)
            try std.testing.expectEqual(model.settings.accept_unaddressed, settings.filter.accept_unaddressed);
        try std.testing.expectEqual(model.settings.promiscuous, settings.filter.promiscuous);
        try std.testing.expectEqual(model.settings.idle, settings.idle);
        try std.testing.expectEqual(model.settings.power, settings.power);
        try std.testing.expectEqual(model.settings.threshold, settings.threshold);
        try std.testing.expectEqual(model.settings.match_enabled, settings.match_enabled);
        for (model.settings.entries[0..16], settings.short) |expected_entry, observed_entry|
            try std.testing.expectEqual(if (expected_entry) |addr| @as(?u16, addr.short) else null, observed_entry);
        for (model.settings.entries[16..], settings.extended_addresses()) |expected_entry, observed_entry|
            try std.testing.expectEqual(if (expected_entry) |addr| @as(?[8]u8, addr.extended) else null, observed_entry);
        try std.testing.expectEqual(model.request == null, state.explicit == null);
        if (model.request) |request| {
            try std.testing.expectEqual(request.channel, state.explicit.?.channel);
            try std.testing.expectEqual(request.id, state.explicit.?.sequence);
        }
        try std.testing.expectEqual(if (model.window) |window| @as(?u8, window.channel) else null, state.response);
        try std.testing.expectEqual(model.settings.idle and model.idle_started, settings.idle and state.idle_requested);
        try std.testing.expectEqual(model.reception == null, state.data == null);
        if (model.reception) |reception| {
            try std.testing.expectEqual(reception.channel, state.data.?.channel);
            try std.testing.expectEqualStrings(@tagName(reception.origin), @tagName(state.data.?.origin));
        }
        if (model.len != state.queue.len) return error.FifoLength;
        try std.testing.expectEqual(model.credits(), state.queue.used(state.data != null));
        try std.testing.expectEqual(model.tokens.values, state.queue.credits);
        try std.testing.expectEqual(model.overruns, state.queue.overrun_count);
        try std.testing.expectEqual(model.overrun, if (state.queue.overrun_position) |position| @as(?usize, position) else null);
        try std.testing.expectEqual(model.sticky, state.queue.fault);
        if (core.recording) try self.compare_record(actual);
        for (model.ledger(), 0..) |item, i| {
            const descriptor = &state.queue.fifo[state.queue.index(i)];
            var result = item.event;
            if (@as(std.meta.Tag(Radio.Event), result) != @as(std.meta.Tag(Radio.Event), descriptor.event))
                return error.FifoOrder;
            // FCS is supplied at the public poll boundary.
            switch (result) {
                .rx => |*frame| frame.fcs = .{ 0, 0 },
                .tx_done => |*done| if (done.ack) |*frame| {
                    frame.fcs = .{ 0, 0 };
                },
                else => {},
            }
            try std.testing.expectEqualDeep(result, descriptor.event);
            try std.testing.expectEqual(item.lease, descriptor.slot);
        }
        try std.testing.expectEqual(model.borrowed, state.queue.borrowed);
        try std.testing.expectEqual(model.quarantined, state.quarantined);
        for (model.leases, state.queue.slots, 0..) |wanted, slot, i| {
            const lease: reference.Lease = switch (slot) {
                .free => .free,
                .active => if (state.phase == .A and state.data.?.slot == i) .ack else .armed,
                .borrowed => .borrowed,
                .queued => .queued,
                .quarantined => .quarantined,
            };
            try std.testing.expectEqual(wanted, lease);
        }
        if (model.ack_count != self.mac.ack_count) return error.AckCount;
        for (model.acks[0..model.ack_count], self.mac.acks[0..self.mac.ack_count]) |wanted, observed| {
            try std.testing.expectEqual(wanted.arm, observed.arm);
            try std.testing.expectEqual(wanted.lease, observed.slot);
            try std.testing.expectEqual(wanted.frame.autonomous, observed.autonomous);
            try std.testing.expectEqual(wanted.power, observed.power);
            try std.testing.expectEqualSlices(u8, wanted.frame.bytes[0..wanted.frame.len], observed.bytes[0..observed.len]);
            try std.testing.expectEqual(wanted.air_done, observed.done);
            if (wanted.disposition == .verified or wanted.disposition == .lost)
                try std.testing.expectEqual(wanted.disposition == .verified, observed.done and !observed.lost);
        }
        if (comptime core.enhanced) {
            try std.testing.expectEqualStrings(@tagName(model.column()), @tagName(core_column(state)));
            try std.testing.expectEqual(model.armed_deadline, state.extension().timed.armed);
            const timed = &state.extension().timed;
            for (model.windows(), [2]?core.Window{ timed.current, timed.next }) |wanted, observed| {
                try std.testing.expectEqual(wanted == null, observed == null);
                if (wanted) |window| {
                    try std.testing.expectEqual(window.channel, observed.?.channel);
                    try std.testing.expectEqual(window.start, observed.?.start);
                    try std.testing.expectEqual(window.end, observed.?.end);
                }
            }
            try std.testing.expectEqual(model.launch_route, self.mac.launch_routed);
            try std.testing.expectEqual(model.launch_route, timed.route);
        }
        try self.compare_actions(true);
    }

    /// Every sticky fault has a record, and the record a step fills holds
    /// the reason the sticky fault reports, from a named site. A poll can
    /// fill the record and drain the fault in one step. A step without a
    /// fault, such as a timed launch that ends `missed`, fills none.
    fn compare_record(self: *Scenario, actual: reference.Reply) !void {
        const state = &self.mac.state;
        const sticky = self.ideal.sticky;
        const record = state.peek_fault_record();
        if (sticky.pending and record == null) return error.FaultWithoutRecord;
        if (record) |held| {
            try std.testing.expect(std.enums.tagName(core.fault_record.FaultSite, held.site) != null);
            const held_reason = held.fault_reason() orelse return error.RecordReason;
            if (!self.recorded) {
                const reported = if (sticky.pending) sticky.reason else switch (actual) {
                    .event => |event| if (event) |polled| switch (polled) {
                        .fault => |fault| fault.reason,
                        else => return error.RecordWithoutFault,
                    } else return error.RecordWithoutFault,
                    else => return error.RecordWithoutFault,
                };
                try std.testing.expectEqual(reported, held_reason);
            }
        }
        self.recorded = record != null;
    }

    fn compare_actions(self: *const Scenario, diagnose: bool) !void {
        const actual = self.mac.trace[0..self.mac.trace_len];
        var next: usize = 0;
        for (self.ideal.actions()) |expected| {
            const obligation = reference.register_obligation(expected) orelse continue;
            if (next >= actual.len) {
                if (diagnose) std.debug.print("obligation {d} missing: {any}\n", .{ next, obligation });
                return error.MissingObligation;
            }
            if (!std.meta.eql(obligation, actual[next])) {
                if (diagnose) std.debug.print("obligation {d}: expected {any}, observed {any}\n", .{ next, obligation, actual[next] });
                return error.ObligationOrder;
            }
            next += 1;
        }
        if (next < actual.len) {
            if (diagnose) std.debug.print("unexpected obligation {d}: {any}\n", .{ next, actual[next] });
            return error.ExtraObligation;
        }
    }
};

/// The design tables' column of the reducer (esp-openthread.md tables 3, 4).
fn core_column(state: *const core.State) reference.Column {
    if (state.phase == .D) return .D;
    if (state.extension().timed.queued != null) return .Q;
    if (state.phase == .R and state.window_arm()) return .Rw;
    return switch (state.phase) {
        inline else => |tag| @field(reference.Column, @tagName(tag)),
    };
}

fn call_name(call: ?Call) []const u8 {
    return if (call) |c| @tagName(c) else "irq";
}

const Event = enum { rx_sfd, rx_end, tx_sfd, tx_end, our_ack, peer_ack, rx_abort, tx_abort, ed_end, deadline, watchdog, boundary, wake };

fn event_case(which: Event, phase: Phase) !void {
    var scenario: Scenario = .{};
    if (which == .deadline and (phase == .R or phase == .A)) {
        try start_response(&scenario);
        if (phase == .A) try scenario.step(null, &.{ packet(.read, &requesting, 12), latch(.read, .rx_end) });
    } else try scenario.setup(phase);
    switch (which) {
        .rx_sfd => switch (phase) {
            .R, .B => try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) }),
            .C, .T, .W => try scenario.step(null, &.{latch(.read, .peer_sfd)}),
            else => try scenario.step(null, &.{latch(.mask, .rx_sfd)}),
        },
        .rx_end => if (phase == .R or phase == .B)
            try scenario.step(null, &.{ packet(.read, &data, 11), latch(.read, .rx_end) })
        else
            try scenario.step(null, &.{latch(.mask, .rx_end)}),
        .tx_sfd => if (phase == .C or phase == .T)
            try scenario.step(null, &.{ at(.read, .tx_sfd), latch(.read, .tx_sfd) })
        else
            try scenario.step(null, &.{latch(.mask, .tx_sfd)}),
        .tx_end => if (phase == .C or phase == .T)
            try scenario.step(null, &.{ at(.read, .tx_end), latch(.read, .tx_end) })
        else
            try scenario.step(null, &.{latch(.mask, .tx_end)}),
        .our_ack => switch (phase) {
            .R, .B => try scenario.step(null, &.{
                packet(.read, &requesting, 11), latch(.read, .rx_end), at(.read, .own_ack), latch(.read, .our_ack),
            }),
            .A => try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) }),
            else => try scenario.step(null, &.{latch(.mask, .our_ack)}),
        },
        .peer_ack => switch (phase) {
            .C, .T => try scenario.step(null, &.{
                at(.read, .tx_end), latch(.read, .tx_end), peer(.read, &ack, 11), latch(.read, .peer_ack),
            }),
            .W => try scenario.step(null, &.{ peer(.read, &ack, 11), latch(.read, .peer_ack) }),
            else => try scenario.step(null, &.{latch(.mask, .peer_ack)}),
        },
        .rx_abort => {
            const value: u8 = switch (phase) {
                .A => 16,
                .M => 24,
                else => 2,
            };
            try scenario.step(null, &.{reason(.mask, .rx_abort, value)});
        },
        .tx_abort => {
            const value: u8 = switch (phase) {
                .C => 25,
                .W => 16,
                else => 17,
            };
            try scenario.step(null, &.{reason(.mask, .tx_abort, value)});
        },
        .ed_end => try scenario.step(null, &.{
            at(.mask, .{ .measurement = .{ .peak = -28, .clear = true } }), latch(.mask, .ed_end),
        }),
        .deadline => try scenario.step(null, &.{latch(.mask, .deadline)}),
        .watchdog => {
            if (phase == .R or phase == .B) try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
            try scenario.step(null, &.{latch(.mask, .watchdog)});
        },
        .boundary => try boundary_case(&scenario, phase),
        .wake => {
            try scenario.step(.{ .notify = 1 }, &.{});
            try scenario.step(null, &.{latch(.mask, .wake)});
        },
    }
}

fn boundary_case(scenario: *Scenario, phase: Phase) !void {
    switch (phase) {
        .D => try scenario.step(.disable, &.{latch(.mask, .ed_end)}),
        .I => try scenario.step(.{ .receive = 11 }, &.{}),
        .R, .B => try scenario.step(.sleep, &.{
            packet(.status, &requesting, 11),  latch(.status, .rx_end),
            at(.status, .own_ack),             latch(.status, .our_ack),
            latch(.after_snapshot, .rx_abort),
        }),
        .A => try scenario.step(.sleep, &.{ at(.status, .own_ack), latch(.status, .our_ack) }),
        .C, .T => try scenario.step(.sleep, &.{
            at(.status, .tx_end),              latch(.status, .tx_end),
            peer(.status, &ack, 11),           latch(.status, .peer_ack),
            latch(.after_snapshot, .tx_abort),
        }),
        .W => try scenario.step(.disable, &.{ peer(.status, &ack, 11), latch(.status, .peer_ack), latch(.after_snapshot, .tx_abort) }),
        .M => try scenario.step(.sleep, &.{
            at(.status, .{ .measurement = .{ .peak = -30, .clear = true } }),
            latch(.status, .ed_end),
            latch(.after_snapshot, .rx_abort),
        }),
    }
}

const Entry = enum { init, deinit, view, enable, disable, sleep, receive, receive_at, tx, scan, cca, rssi, obs, fault, poll, notify, settings, match, bad_fcs, wrap };

fn entry_calls(which: Entry) []const Call {
    return switch (which) {
        .init => &.{.{ .init = true }},
        .deinit => &.{.deinit},
        .view => &.{.view},
        .enable => &.{.{ .enable = true }},
        .disable => &.{.disable},
        .sleep => &.{.sleep},
        .receive => &.{ .{ .receive = 11 }, .{ .receive = 12 }, .{ .receive = 27 } },
        .receive_at => &.{.{ .receive_at = .{} }},
        .tx => &.{tx(&data, 12, false, 0)},
        .scan => &.{.{ .scan = .{ .channel = 13, .duration = 400 } }},
        .cca => &.{.cca},
        .rssi => &.{.rssi},
        .obs => &.{ .capabilities, .now_us, .state, .sensitivity, .get_promiscuous, .get_power, .get_threshold },
        .fault => &.{.fault_pending},
        .poll => &.{ .{ .poll = .drain }, .{ .poll = .preserve_fault } },
        .notify => &.{ .{ .notify = 1 }, .{ .notify = null } },
        .settings => &.{
            .{ .setting = .{ .pan = 0x4321 } },            .{ .setting = .{ .short = 2 } },
            .{ .setting = .{ .extended = @splat(0x33) } }, .{ .setting = .{ .coordinator = true } },
            .{ .setting = .{ .promiscuous = true } },      .{ .setting = .{ .power = 5 } },
            .{ .setting = .{ .threshold = -80 } },         .{ .setting = .{ .idle = false } },
            .{ .setting = .{ .idle = true } },
        },
        .match => &.{
            .{ .setting = .{ .match_enabled = true } },     .{ .setting = .{ .add = .{ .short = 1 } } },
            .{ .setting = .{ .remove = .{ .short = 2 } } }, .{ .setting = .{ .clear = .extended } },
        },
        .bad_fcs => &.{.bad_fcs},
        .wrap => &.{},
    };
}

fn entry_case(which: Entry, phase: Phase) !void {
    if (which == .wrap) return wrapper_cases(phase);
    for (entry_calls(which)) |call| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        const script: []const Input = if (phase == .A and (call == .sleep or call == .disable or call == .deinit))
            &.{ at(.status, .own_ack), latch(.status, .our_ack) }
        else if (call == .rssi and (phase == .R or phase == .B))
            &.{at(.read, .{ .rssi = -69 })}
        else
            &.{};
        try scenario.step(call, script);
    }
}

test "E/rx_sfd/D" {
    try event_case(.rx_sfd, .D);
}

test "E/rx_sfd/I" {
    try event_case(.rx_sfd, .I);
}

test "E/rx_sfd/R" {
    try event_case(.rx_sfd, .R);
}

test "E/rx_sfd/B" {
    try event_case(.rx_sfd, .B);
}

test "E/rx_sfd/A" {
    try event_case(.rx_sfd, .A);
}

test "E/rx_sfd/C" {
    try event_case(.rx_sfd, .C);
}

test "E/rx_sfd/T" {
    try event_case(.rx_sfd, .T);
}

test "E/rx_sfd/W" {
    try event_case(.rx_sfd, .W);
}

test "E/rx_sfd/M" {
    try event_case(.rx_sfd, .M);
}

test "E/rx_end/D" {
    try event_case(.rx_end, .D);
}

test "E/rx_end/I" {
    try event_case(.rx_end, .I);
}

test "E/rx_end/R" {
    try event_case(.rx_end, .R);
}

test "E/rx_end/B" {
    try event_case(.rx_end, .B);
}

test "E/rx_end/A" {
    try event_case(.rx_end, .A);
}

test "E/rx_end/C" {
    try event_case(.rx_end, .C);
}

test "E/rx_end/T" {
    try event_case(.rx_end, .T);
}

test "E/rx_end/W" {
    try event_case(.rx_end, .W);
}

test "E/rx_end/M" {
    try event_case(.rx_end, .M);
}

test "E/tx_sfd/D" {
    try event_case(.tx_sfd, .D);
}

test "E/tx_sfd/I" {
    try event_case(.tx_sfd, .I);
}

test "E/tx_sfd/R" {
    try event_case(.tx_sfd, .R);
}

test "E/tx_sfd/B" {
    try event_case(.tx_sfd, .B);
}

test "E/tx_sfd/A" {
    try event_case(.tx_sfd, .A);
}

test "E/tx_sfd/C" {
    try event_case(.tx_sfd, .C);
}

test "E/tx_sfd/T" {
    try event_case(.tx_sfd, .T);
}

test "E/tx_sfd/W" {
    try event_case(.tx_sfd, .W);
}

test "E/tx_sfd/M" {
    try event_case(.tx_sfd, .M);
}

test "E/tx_end/D" {
    try event_case(.tx_end, .D);
}

test "E/tx_end/I" {
    try event_case(.tx_end, .I);
}

test "E/tx_end/R" {
    try event_case(.tx_end, .R);
}

test "E/tx_end/B" {
    try event_case(.tx_end, .B);
}

test "E/tx_end/A" {
    try event_case(.tx_end, .A);
}

test "E/tx_end/C" {
    try event_case(.tx_end, .C);
}

test "E/tx_end/T" {
    try event_case(.tx_end, .T);
}

test "E/tx_end/W" {
    try event_case(.tx_end, .W);
}

test "E/tx_end/M" {
    try event_case(.tx_end, .M);
}

test "E/our_ack/D" {
    try event_case(.our_ack, .D);
}

test "E/our_ack/I" {
    try event_case(.our_ack, .I);
}

test "E/our_ack/R" {
    try event_case(.our_ack, .R);
}

test "E/our_ack/B" {
    try event_case(.our_ack, .B);
}

test "E/our_ack/A" {
    try event_case(.our_ack, .A);
}

test "E/our_ack/C" {
    try event_case(.our_ack, .C);
}

test "E/our_ack/T" {
    try event_case(.our_ack, .T);
}

test "E/our_ack/W" {
    try event_case(.our_ack, .W);
}

test "E/our_ack/M" {
    try event_case(.our_ack, .M);
}

test "E/peer_ack/D" {
    try event_case(.peer_ack, .D);
}

test "E/peer_ack/I" {
    try event_case(.peer_ack, .I);
}

test "E/peer_ack/R" {
    try event_case(.peer_ack, .R);
}

test "E/peer_ack/B" {
    try event_case(.peer_ack, .B);
}

test "E/peer_ack/A" {
    try event_case(.peer_ack, .A);
}

test "E/peer_ack/C" {
    try event_case(.peer_ack, .C);
}

test "E/peer_ack/T" {
    try event_case(.peer_ack, .T);
}

test "E/peer_ack/W" {
    try event_case(.peer_ack, .W);
}

test "E/peer_ack/M" {
    try event_case(.peer_ack, .M);
}

test "E/rx_abort/D" {
    try event_case(.rx_abort, .D);
}

test "E/rx_abort/I" {
    try event_case(.rx_abort, .I);
}

test "E/rx_abort/R" {
    try event_case(.rx_abort, .R);
}

test "E/rx_abort/B" {
    try event_case(.rx_abort, .B);
}

test "E/rx_abort/A" {
    try event_case(.rx_abort, .A);
}

test "E/rx_abort/C" {
    try event_case(.rx_abort, .C);
}

test "E/rx_abort/T" {
    try event_case(.rx_abort, .T);
}

test "E/rx_abort/W" {
    try event_case(.rx_abort, .W);
}

test "E/rx_abort/M" {
    try event_case(.rx_abort, .M);
}

test "E/tx_abort/D" {
    try event_case(.tx_abort, .D);
}

test "E/tx_abort/I" {
    try event_case(.tx_abort, .I);
}

test "E/tx_abort/R" {
    try event_case(.tx_abort, .R);
}

test "E/tx_abort/B" {
    try event_case(.tx_abort, .B);
}

test "E/tx_abort/A" {
    try event_case(.tx_abort, .A);
}

test "E/tx_abort/C" {
    try event_case(.tx_abort, .C);
}

test "E/tx_abort/T" {
    try event_case(.tx_abort, .T);
}

test "E/tx_abort/W" {
    try event_case(.tx_abort, .W);
}

test "E/tx_abort/M" {
    try event_case(.tx_abort, .M);
}

test "E/ed_end/D" {
    try event_case(.ed_end, .D);
}

test "E/ed_end/I" {
    try event_case(.ed_end, .I);
}

test "E/ed_end/R" {
    try event_case(.ed_end, .R);
}

test "E/ed_end/B" {
    try event_case(.ed_end, .B);
}

test "E/ed_end/A" {
    try event_case(.ed_end, .A);
}

test "E/ed_end/C" {
    try event_case(.ed_end, .C);
}

test "E/ed_end/T" {
    try event_case(.ed_end, .T);
}

test "E/ed_end/W" {
    try event_case(.ed_end, .W);
}

test "E/ed_end/M" {
    try event_case(.ed_end, .M);
}

test "E/deadline/D" {
    try event_case(.deadline, .D);
}

test "E/deadline/I" {
    try event_case(.deadline, .I);
}

test "E/deadline/R" {
    try event_case(.deadline, .R);
}

test "E/deadline/B" {
    try event_case(.deadline, .B);
}

test "E/deadline/A" {
    try event_case(.deadline, .A);
}

test "E/deadline/C" {
    try event_case(.deadline, .C);
}

test "E/deadline/T" {
    try event_case(.deadline, .T);
}

test "E/deadline/W" {
    try event_case(.deadline, .W);
}

test "E/deadline/M" {
    try event_case(.deadline, .M);
}

test "E/watchdog/D" {
    try event_case(.watchdog, .D);
}

test "E/watchdog/I" {
    try event_case(.watchdog, .I);
}

test "E/watchdog/R" {
    try event_case(.watchdog, .R);
}

test "E/watchdog/B" {
    try event_case(.watchdog, .B);
}

test "E/watchdog/A" {
    try event_case(.watchdog, .A);
}

test "E/watchdog/C" {
    try event_case(.watchdog, .C);
}

test "E/watchdog/T" {
    try event_case(.watchdog, .T);
}

test "E/watchdog/W" {
    try event_case(.watchdog, .W);
}

test "E/watchdog/M" {
    try event_case(.watchdog, .M);
}

test "E/boundary/D" {
    try event_case(.boundary, .D);
}

test "E/boundary/I" {
    try event_case(.boundary, .I);
}

test "E/boundary/R" {
    try event_case(.boundary, .R);
}

test "E/boundary/B" {
    try event_case(.boundary, .B);
}

test "E/boundary/A" {
    try event_case(.boundary, .A);
}

test "E/boundary/C" {
    try event_case(.boundary, .C);
}

test "E/boundary/T" {
    try event_case(.boundary, .T);
}

test "E/boundary/W" {
    try event_case(.boundary, .W);
}

test "E/boundary/M" {
    try event_case(.boundary, .M);
}

test "E/wake/D" {
    try event_case(.wake, .D);
}

test "E/wake/I" {
    try event_case(.wake, .I);
}

test "E/wake/R" {
    try event_case(.wake, .R);
}

test "E/wake/B" {
    try event_case(.wake, .B);
}

test "E/wake/A" {
    try event_case(.wake, .A);
}

test "E/wake/C" {
    try event_case(.wake, .C);
}

test "E/wake/T" {
    try event_case(.wake, .T);
}

test "E/wake/W" {
    try event_case(.wake, .W);
}

test "E/wake/M" {
    try event_case(.wake, .M);
}

test "F/init/D" {
    try entry_case(.init, .D);
}

test "F/init/I" {
    try entry_case(.init, .I);
}

test "F/init/R" {
    try entry_case(.init, .R);
}

test "F/init/B" {
    try entry_case(.init, .B);
}

test "F/init/A" {
    try entry_case(.init, .A);
}

test "F/init/C" {
    try entry_case(.init, .C);
}

test "F/init/T" {
    try entry_case(.init, .T);
}

test "F/init/W" {
    try entry_case(.init, .W);
}

test "F/init/M" {
    try entry_case(.init, .M);
}

test "F/deinit/D" {
    try entry_case(.deinit, .D);
}

test "F/deinit/I" {
    try entry_case(.deinit, .I);
}

test "F/deinit/R" {
    try entry_case(.deinit, .R);
}

test "F/deinit/B" {
    try entry_case(.deinit, .B);
}

test "F/deinit/A" {
    try entry_case(.deinit, .A);
}

test "F/deinit/C" {
    try entry_case(.deinit, .C);
}

test "F/deinit/T" {
    try entry_case(.deinit, .T);
}

test "F/deinit/W" {
    try entry_case(.deinit, .W);
}

test "F/deinit/M" {
    try entry_case(.deinit, .M);
}

test "F/view/D" {
    try entry_case(.view, .D);
}

test "F/view/I" {
    try entry_case(.view, .I);
}

test "F/view/R" {
    try entry_case(.view, .R);
}

test "F/view/B" {
    try entry_case(.view, .B);
}

test "F/view/A" {
    try entry_case(.view, .A);
}

test "F/view/C" {
    try entry_case(.view, .C);
}

test "F/view/T" {
    try entry_case(.view, .T);
}

test "F/view/W" {
    try entry_case(.view, .W);
}

test "F/view/M" {
    try entry_case(.view, .M);
}

test "F/enable/D" {
    try entry_case(.enable, .D);
}

test "F/enable/I" {
    try entry_case(.enable, .I);
}

test "F/enable/R" {
    try entry_case(.enable, .R);
}

test "F/enable/B" {
    try entry_case(.enable, .B);
}

test "F/enable/A" {
    try entry_case(.enable, .A);
}

test "F/enable/C" {
    try entry_case(.enable, .C);
}

test "F/enable/T" {
    try entry_case(.enable, .T);
}

test "F/enable/W" {
    try entry_case(.enable, .W);
}

test "F/enable/M" {
    try entry_case(.enable, .M);
}

test "F/disable/D" {
    try entry_case(.disable, .D);
}

test "F/disable/I" {
    try entry_case(.disable, .I);
}

test "F/disable/R" {
    try entry_case(.disable, .R);
}

test "F/disable/B" {
    try entry_case(.disable, .B);
}

test "F/disable/A" {
    try entry_case(.disable, .A);
}

test "F/disable/C" {
    try entry_case(.disable, .C);
}

test "F/disable/T" {
    try entry_case(.disable, .T);
}

test "F/disable/W" {
    try entry_case(.disable, .W);
}

test "F/disable/M" {
    try entry_case(.disable, .M);
}

test "F/sleep/D" {
    try entry_case(.sleep, .D);
}

test "F/sleep/I" {
    try entry_case(.sleep, .I);
}

test "F/sleep/R" {
    try entry_case(.sleep, .R);
}

test "F/sleep/B" {
    try entry_case(.sleep, .B);
}

test "F/sleep/A" {
    try entry_case(.sleep, .A);
}

test "F/sleep/C" {
    try entry_case(.sleep, .C);
}

test "F/sleep/T" {
    try entry_case(.sleep, .T);
}

test "F/sleep/W" {
    try entry_case(.sleep, .W);
}

test "F/sleep/M" {
    try entry_case(.sleep, .M);
}

test "F/receive/D" {
    try entry_case(.receive, .D);
}

test "F/receive/I" {
    try entry_case(.receive, .I);
}

test "F/receive/R" {
    try entry_case(.receive, .R);
}

test "F/receive/B" {
    try entry_case(.receive, .B);
}

test "F/receive/A" {
    try entry_case(.receive, .A);
}

test "F/receive/C" {
    try entry_case(.receive, .C);
}

test "F/receive/T" {
    try entry_case(.receive, .T);
}

test "F/receive/W" {
    try entry_case(.receive, .W);
}

test "F/receive/M" {
    try entry_case(.receive, .M);
}

test "F/receive_at/D" {
    try entry_case(.receive_at, .D);
}

test "F/receive_at/I" {
    try entry_case(.receive_at, .I);
}

test "F/receive_at/R" {
    try entry_case(.receive_at, .R);
}

test "F/receive_at/B" {
    try entry_case(.receive_at, .B);
}

test "F/receive_at/A" {
    try entry_case(.receive_at, .A);
}

test "F/receive_at/C" {
    try entry_case(.receive_at, .C);
}

test "F/receive_at/T" {
    try entry_case(.receive_at, .T);
}

test "F/receive_at/W" {
    try entry_case(.receive_at, .W);
}

test "F/receive_at/M" {
    try entry_case(.receive_at, .M);
}

test "F/tx/D" {
    try entry_case(.tx, .D);
}

test "F/tx/I" {
    try entry_case(.tx, .I);
}

test "F/tx/R" {
    try entry_case(.tx, .R);
}

test "F/tx/B" {
    try entry_case(.tx, .B);
}

test "F/tx/A" {
    try entry_case(.tx, .A);
}

test "F/tx/C" {
    try entry_case(.tx, .C);
}

test "F/tx/T" {
    try entry_case(.tx, .T);
}

test "F/tx/W" {
    try entry_case(.tx, .W);
}

test "F/tx/M" {
    try entry_case(.tx, .M);
}

test "F/scan/D" {
    try entry_case(.scan, .D);
}

test "F/scan/I" {
    try entry_case(.scan, .I);
}

test "F/scan/R" {
    try entry_case(.scan, .R);
}

test "F/scan/B" {
    try entry_case(.scan, .B);
}

test "F/scan/A" {
    try entry_case(.scan, .A);
}

test "F/scan/C" {
    try entry_case(.scan, .C);
}

test "F/scan/T" {
    try entry_case(.scan, .T);
}

test "F/scan/W" {
    try entry_case(.scan, .W);
}

test "F/scan/M" {
    try entry_case(.scan, .M);
}

test "F/cca/D" {
    try entry_case(.cca, .D);
}

test "F/cca/I" {
    try entry_case(.cca, .I);
}

test "F/cca/R" {
    try entry_case(.cca, .R);
}

test "F/cca/B" {
    try entry_case(.cca, .B);
}

test "F/cca/A" {
    try entry_case(.cca, .A);
}

test "F/cca/C" {
    try entry_case(.cca, .C);
}

test "F/cca/T" {
    try entry_case(.cca, .T);
}

test "F/cca/W" {
    try entry_case(.cca, .W);
}

test "F/cca/M" {
    try entry_case(.cca, .M);
}

test "F/rssi/D" {
    try entry_case(.rssi, .D);
}

test "F/rssi/I" {
    try entry_case(.rssi, .I);
}

test "F/rssi/R" {
    try entry_case(.rssi, .R);
}

test "F/rssi/B" {
    try entry_case(.rssi, .B);
}

test "F/rssi/A" {
    try entry_case(.rssi, .A);
}

test "F/rssi/C" {
    try entry_case(.rssi, .C);
}

test "F/rssi/T" {
    try entry_case(.rssi, .T);
}

test "F/rssi/W" {
    try entry_case(.rssi, .W);
}

test "F/rssi/M" {
    try entry_case(.rssi, .M);
}

test "F/obs/D" {
    try entry_case(.obs, .D);
}

test "F/obs/I" {
    try entry_case(.obs, .I);
}

test "F/obs/R" {
    try entry_case(.obs, .R);
}

test "F/obs/B" {
    try entry_case(.obs, .B);
}

test "F/obs/A" {
    try entry_case(.obs, .A);
}

test "F/obs/C" {
    try entry_case(.obs, .C);
}

test "F/obs/T" {
    try entry_case(.obs, .T);
}

test "F/obs/W" {
    try entry_case(.obs, .W);
}

test "F/obs/M" {
    try entry_case(.obs, .M);
}

test "F/fault/D" {
    try entry_case(.fault, .D);
}

test "F/fault/I" {
    try entry_case(.fault, .I);
}

test "F/fault/R" {
    try entry_case(.fault, .R);
}

test "F/fault/B" {
    try entry_case(.fault, .B);
}

test "F/fault/A" {
    try entry_case(.fault, .A);
}

test "F/fault/C" {
    try entry_case(.fault, .C);
}

test "F/fault/T" {
    try entry_case(.fault, .T);
}

test "F/fault/W" {
    try entry_case(.fault, .W);
}

test "F/fault/M" {
    try entry_case(.fault, .M);
}

test "F/poll/D" {
    try entry_case(.poll, .D);
}

test "F/poll/I" {
    try entry_case(.poll, .I);
}

test "F/poll/R" {
    try entry_case(.poll, .R);
}

test "F/poll/B" {
    try entry_case(.poll, .B);
}

test "F/poll/A" {
    try entry_case(.poll, .A);
}

test "F/poll/C" {
    try entry_case(.poll, .C);
}

test "F/poll/T" {
    try entry_case(.poll, .T);
}

test "F/poll/W" {
    try entry_case(.poll, .W);
}

test "F/poll/M" {
    try entry_case(.poll, .M);
}

test "F/notify/D" {
    try entry_case(.notify, .D);
}

test "F/notify/I" {
    try entry_case(.notify, .I);
}

test "F/notify/R" {
    try entry_case(.notify, .R);
}

test "F/notify/B" {
    try entry_case(.notify, .B);
}

test "F/notify/A" {
    try entry_case(.notify, .A);
}

test "F/notify/C" {
    try entry_case(.notify, .C);
}

test "F/notify/T" {
    try entry_case(.notify, .T);
}

test "F/notify/W" {
    try entry_case(.notify, .W);
}

test "F/notify/M" {
    try entry_case(.notify, .M);
}

test "F/settings/D" {
    try entry_case(.settings, .D);
}

test "F/settings/I" {
    try entry_case(.settings, .I);
}

test "F/settings/R" {
    try entry_case(.settings, .R);
}

test "F/settings/B" {
    try entry_case(.settings, .B);
}

test "F/settings/A" {
    try entry_case(.settings, .A);
}

test "F/settings/C" {
    try entry_case(.settings, .C);
}

test "F/settings/T" {
    try entry_case(.settings, .T);
}

test "F/settings/W" {
    try entry_case(.settings, .W);
}

test "F/settings/M" {
    try entry_case(.settings, .M);
}

test "F/match/D" {
    try entry_case(.match, .D);
}

test "F/match/I" {
    try entry_case(.match, .I);
}

test "F/match/R" {
    try entry_case(.match, .R);
}

test "F/match/B" {
    try entry_case(.match, .B);
}

test "F/match/A" {
    try entry_case(.match, .A);
}

test "F/match/C" {
    try entry_case(.match, .C);
}

test "F/match/T" {
    try entry_case(.match, .T);
}

test "F/match/W" {
    try entry_case(.match, .W);
}

test "F/match/M" {
    try entry_case(.match, .M);
}

test "F/bad_fcs/D" {
    try entry_case(.bad_fcs, .D);
}

test "F/bad_fcs/I" {
    try entry_case(.bad_fcs, .I);
}

test "F/bad_fcs/R" {
    try entry_case(.bad_fcs, .R);
}

test "F/bad_fcs/B" {
    try entry_case(.bad_fcs, .B);
}

test "F/bad_fcs/A" {
    try entry_case(.bad_fcs, .A);
}

test "F/bad_fcs/C" {
    try entry_case(.bad_fcs, .C);
}

test "F/bad_fcs/T" {
    try entry_case(.bad_fcs, .T);
}

test "F/bad_fcs/W" {
    try entry_case(.bad_fcs, .W);
}

test "F/bad_fcs/M" {
    try entry_case(.bad_fcs, .M);
}

test "F/wrap/D" {
    try entry_case(.wrap, .D);
}

test "F/wrap/I" {
    try entry_case(.wrap, .I);
}

test "F/wrap/R" {
    try entry_case(.wrap, .R);
}

test "F/wrap/B" {
    try entry_case(.wrap, .B);
}

test "F/wrap/A" {
    try entry_case(.wrap, .A);
}

test "F/wrap/C" {
    try entry_case(.wrap, .C);
}

test "F/wrap/T" {
    try entry_case(.wrap, .T);
}

test "F/wrap/W" {
    try entry_case(.wrap, .W);
}

test "F/wrap/M" {
    try entry_case(.wrap, .M);
}

const Blocking = struct {
    case: *Scenario,
    failure: ?anyerror = null,
    clock_reads: usize = 0,
    polls: usize = 0,
    first_poll: []const Input = &.{},

    fn self(ptr: *anyopaque) *Blocking {
        return @ptrCast(@alignCast(ptr));
    }

    fn invoke(adapter: *Blocking, call: Call, script: []const Input) Radio.Error!reference.Reply {
        const reply = adapter.case.dispatch(call, script) catch |err| {
            adapter.failure = err;
            return error.Aborted;
        };
        return if (reply == .failure) reply.failure else reply;
    }

    fn now(ptr: *anyopaque) u64 {
        const adapter = self(ptr);
        adapter.clock_reads += 1;
        const reply = adapter.invoke(.now_us, &.{at(.mask, .{ .time = adapter.case.ideal.now + 100 })}) catch return 0;
        return reply.time;
    }

    fn state(ptr: *anyopaque) Radio.State {
        const reply = self(ptr).invoke(.state, &.{}) catch return .disabled;
        return reply.state;
    }

    fn fault(ptr: *anyopaque) Radio.FaultPending {
        const reply = self(ptr).invoke(.fault_pending, &.{}) catch return .{};
        return reply.fault;
    }

    fn receive(ptr: *anyopaque, channel: u8) Radio.Error!void {
        _ = try self(ptr).invoke(.{ .receive = channel }, &.{});
    }

    fn send(ptr: *anyopaque, request: *const Radio.TxRequest) Radio.Error!void {
        _ = try self(ptr).invoke(.{ .tx = request.* }, &.{});
    }

    fn scan(ptr: *anyopaque, channel: u8, duration: u32) Radio.Error!void {
        _ = try self(ptr).invoke(.{ .scan = .{ .channel = channel, .duration = duration } }, &.{});
    }

    fn cca(ptr: *anyopaque) Radio.Error!void {
        _ = try self(ptr).invoke(.cca, &.{});
    }

    fn poll(ptr: *anyopaque, mode: Radio.PollMode) ?Radio.Event {
        const adapter = self(ptr);
        adapter.polls += 1;
        const script = if (adapter.polls == 1) adapter.first_poll else &.{};
        const reply = adapter.invoke(.{ .poll = mode }, script) catch return null;
        return reply.event;
    }

    fn capabilities(_: *anyopaque) Radio.Capabilities {
        return .{};
    }

    fn unsupported(_: *anyopaque) Radio.Error!void {
        return error.Unsupported;
    }

    fn sample(_: *anyopaque) Radio.Error!i8 {
        return error.Unsupported;
    }

    fn value(_: *anyopaque) i8 {
        return 0;
    }

    fn set_value(_: *anyopaque, _: i8) Radio.Error!void {
        return error.Unsupported;
    }

    fn address(_: *anyopaque, _: u16) void {}
    fn extended(_: *anyopaque, _: [8]u8) void {}
    fn set_flag(_: *anyopaque, _: bool) void {}
    fn flag(_: *anyopaque) bool {
        return false;
    }
    fn notify(_: *anyopaque, _: ?Radio.Notify) void {}

    const vtable: Radio.VTable = .{
        .capabilities = capabilities,
        .now_us = now,
        .state = state,
        .receive_sensitivity = value,
        .enable = unsupported,
        .disable = unsupported,
        .sleep = unsupported,
        .receive = receive,
        .transmit = send,
        .energy_scan = scan,
        .cca = cca,
        .rssi = sample,
        .poll = poll,
        .fault_pending = fault,
        .set_notify = notify,
        .set_pan_id = address,
        .set_short_address = address,
        .set_extended_address = extended,
        .set_pan_coordinator = set_flag,
        .set_promiscuous = set_flag,
        .get_promiscuous = flag,
        .set_tx_power = set_value,
        .get_tx_power = value,
        .set_cca_threshold = set_value,
        .get_cca_threshold = sample,
    };
};

fn wrapper_cases(phase: Phase) !void {
    const Wrapper = enum { rx, tx, scan, cca };
    const fault_cases: []const bool = if (phase == .D) &.{ false, true } else &.{false};
    for (fault_cases) |faulted| for (std.enums.values(Wrapper)) |wrapper| {
        var scenario: Scenario = .{};
        try scenario.setup(if (faulted) .I else phase);
        if (faulted) try scenario.step(null, &.{at(.read, .{ .fault = .producer_revocation })});
        var adapter = Blocking{ .case = &scenario };
        const radio = Radio{ .ptr = &adapter, .vtable = &Blocking.vtable };
        const expected: Radio.Error = if (scenario.ideal.sticky.pending)
            error.Aborted
        else if (scenario.ideal.phase() == .D)
            error.InvalidState
        else
            error.Timeout;
        switch (wrapper) {
            .rx => try std.testing.expectError(expected, radio.receive_blocking(500, null)),
            .tx => try std.testing.expectError(expected, radio.transmit_blocking(&tx(&data, 11, false, 0).tx, 500, null)),
            .scan => try std.testing.expectError(expected, radio.energy_scan_blocking(11, 500, 500, null)),
            .cca => try std.testing.expectError(expected, radio.cca_blocking(500, null)),
        }
        if (adapter.failure) |err| return err;
        if (phase == .D) {
            try std.testing.expectEqual(@as(usize, 0), adapter.clock_reads);
            try std.testing.expectEqual(@as(usize, 0), adapter.polls);
        }
    };
}

fn start_response(scenario: *Scenario) !void {
    try scenario.setup(.R);
    try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
    try scenario.step(.{ .receive = 11 }, &.{});
    try scenario.step(tx(&data_request, 12, false, 0), &.{});
    try scenario.step(null, &.{
        at(.read, .{ .time = 500 }),   at(.read, .tx_end),      latch(.read, .tx_end),
        peer(.read, &pending_ack, 12), latch(.read, .peer_ack),
    });
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
}

test "wire/peak_cca_rssi" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(.rssi, &.{at(.read, .{ .rssi = -68 })});
    try scenario.step(.cca, &.{});
    try scenario.step(null, &.{ at(.read, .{ .measurement = .{ .peak = -78, .clear = false } }), latch(.read, .ed_end) });
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.{ .scan = .{ .channel = 18, .duration = 256 } }, &.{});
    try scenario.step(null, &.{ at(.read, .{ .measurement = .{ .peak = -53, .clear = true } }), latch(.read, .ed_end) });
    try scenario.step(.{ .poll = .drain }, &.{});
}

test "interleave/frame_conservation" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    var frames: [16][data.len]u8 = @splat(data);
    for (&frames, 0..) |*bytes, i| {
        bytes[2] = @intCast(i);
        try scenario.step(null, &.{ packet(.mask, bytes, 11), latch(.mask, .rx_end) });
    }
    try scenario.step(null, &.{reason(.mask, .rx_abort, 2)});
    while (scenario.ideal.len != 0 or scenario.ideal.overrun != null)
        try scenario.step(.{ .poll = .drain }, &.{});
}

test "interleave/response_cutoff_late_sfd" {
    var scenario: Scenario = .{};
    try start_response(&scenario);
    try scenario.step(.{ .receive = 12 }, &.{});
    try scenario.step(null, &.{
        at(.read, .rx_sfd),             latch(.read, .deadline), latch(.read, .rx_sfd),
        packet(.read, &requesting, 12), latch(.read, .rx_end),   at(.read, .own_ack),
        latch(.read, .our_ack),
    });
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
}

test "interleave/window_renewal" {
    for ([_]Call{ .{ .receive = 13 }, .cca, .{ .scan = .{ .channel = 14, .duration = 700 } }, tx(&data, 15, false, 0) }) |call| {
        var scenario: Scenario = .{};
        try start_response(&scenario);
        try scenario.step(.{ .receive = 12 }, &.{});
        try scenario.step(call, &.{});
        try scenario.step(null, &.{latch(.mask, .deadline)});
    }
}

test "interleave/assessment_channel" {
    for ([_]bool{ false, true }) |expiry| for ([_]bool{ false, true }) |renewal| {
        var scenario: Scenario = .{};
        try start_response(&scenario);
        if (renewal) try scenario.step(.{ .receive = 12 }, &.{});
        try scenario.step(.cca, if (expiry) &.{latch(.mask, .deadline)} else &.{});
    };
}

test "interleave/peer_ack_before_tx_done_service" {
    for ([_]Phase{ .C, .T }) |phase| for ([_]bool{ false, true }) |stop| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        const point: Point = if (stop) .status else .read;
        try scenario.step(if (stop) .sleep else null, &.{
            at(point, .{ .time = 750 }), at(point, .tx_sfd),      latch(point, .tx_sfd),
            at(point, .tx_end),          latch(point, .tx_end),   latch(point, .peer_sfd),
            peer(point, &ack, 11),       latch(point, .peer_ack),
        });
    };
}

test "interleave/peer_ack_before_tx_done_service retains the first SFD sample" {
    var scenario: Scenario = .{};
    try scenario.setup(.T);
    try scenario.step(null, &.{ at(.read, .{ .time = 700 }), latch(.read, .peer_sfd) });
    try scenario.step(null, &.{
        at(.read, .{ .time = 800 }), at(.read, .tx_end),      latch(.read, .tx_end),
        peer(.read, &ack, 11),       latch(.read, .peer_ack),
    });
}

test "interleave/attempt_order" {
    for ([_]Phase{ .C, .T }) |phase| for ([_]bool{ false, true }) |verified| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(.sleep, &.{
            at(.status, .{ .time = 1800 }), at(.status, .{ .stop_verified = verified }), at(.status, .tx_sfd),
        });
        try scenario.step(.{ .poll = .drain }, &.{});
    };
}

test "interleave/missing_tx_sfd_keeps_the_earned_peer_result" {
    for ([_]Phase{ .C, .T }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(.disable, &.{
            at(.status, .{ .time = 1700 }), at(.status, .tx_end),      latch(.status, .tx_end),
            peer(.status, &ack, 11),        latch(.status, .peer_ack), at(.status, .{ .stop_verified = false }),
        });
    }
}

test "interleave/ack_ownership" {
    for ([_]Phase{ .R, .B }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(.sleep, &.{ at(.stop, .rx_sfd), latch(.stop, .rx_sfd), reason(.status, .rx_abort, 1) });
    }
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(tx(&data, 11, false, 0), &.{ packet(.guard, &requesting, 11), latch(.guard, .rx_end) });
    try scenario.step(.disable, &.{ at(.status, .own_ack), latch(.status, .our_ack) });
}

test "interleave/source_match_settings_generation_and_pending" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(.{ .setting = .{ .match_enabled = true } }, &.{});
    try scenario.step(.{ .setting = .{ .add = .{ .short = 2 } } }, &.{});
    try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
    try scenario.step(.{ .setting = .{ .remove = .{ .short = 2 } } }, &.{});
    try scenario.step(.{ .setting = .{ .power = 7 } }, &.{});
    try scenario.step(null, &.{ packet(.read, &data_request, 11), latch(.read, .rx_end) });
    try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
    try scenario.step(null, &.{ packet(.read, &data_request, 11), latch(.read, .rx_end) });
    try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
}

test "interleave/legacy_autonomous_ack_covers_versions_addresses_and_crc" {
    for ([_]u8{ 0, 0x10 }) |version| for ([_]bool{ false, true }) |extended| for ([_]bool{ false, true }) |crc| {
        var scenario: Scenario = .{};
        try scenario.setup(.R);
        const address = [8]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
        try scenario.step(.{ .setting = .{ .extended = address } }, &.{});
        var bytes = [13]u8{ 0x21, version | @as(u8, if (extended) 12 else 8), 7, 0xff, 0xff, 1, 0, 0, 0, 0, 0, 0, 0 };
        if (extended) bytes[5..13].* = address;
        try scenario.step(null, &.{
            at(.read, .{ .rx_end = .{ .bytes = bytes[0..if (extended) @as(usize, 13) else 7], .crc = crc } }),
            latch(.read, .rx_end),
        });
        if (crc) try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
    };
}

test "interleave/repeated_enable_fault" {
    for (std.enums.values(Phase)) |phase| {
        if (phase == .D) continue;
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(.{ .enable = true }, &.{at(.read, .{ .fault = .producer_revocation })});
    }
}

test "interleave/missing_terminal" {
    for ([_]Phase{ .R, .B, .A, .C, .T, .W, .M }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        if (phase == .R or phase == .B) try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
        try scenario.step(null, &.{ latch(.mask, .watchdog), at(.mask, .{ .reset_verified = false }) });
        try scenario.step(.{ .poll = .preserve_fault }, &.{});
        try scenario.step(.{ .poll = .drain }, &.{});
        try scenario.step(.{ .enable = true }, &.{});
    }
}

test "interleave/sticky_fault" {
    try wrapper_cases(.D);
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    try scenario.step(null, &.{at(.read, .{ .fault = .radio_timeout })});
    try scenario.step(.{ .enable = true }, &.{});
    try scenario.step(null, &.{at(.read, .{ .fault = .producer_revocation })});
    try scenario.step(.fault_pending, &.{});
    try scenario.step(.{ .poll = .preserve_fault }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
}

test "interleave/credits" {
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    try scenario.step(tx(&requesting, 11, false, 0), &.{});
    try scenario.step(null, &.{ at(.read, .tx_end), latch(.read, .tx_end), peer(.read, &ack, 11), latch(.read, .peer_ack) });
    try scenario.step(tx(&requesting, 11, false, 0), &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(tx(&requesting, 11, false, 0), &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(tx(&requesting, 11, false, 0), &.{});
    try scenario.step(null, &.{ at(.read, .tx_end), latch(.read, .tx_end), peer(.read, &ack, 11), latch(.read, .peer_ack) });
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
}

test "interleave/immediate_arm_fault_aborts_receive_and_idle_policy" {
    for ([_]bool{ false, true }) |idle| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(.{ .setting = .{ .idle = idle } }, if (idle) &.{at(.arm, .{ .fault = .producer_revocation })} else &.{});
        if (!idle) try scenario.step(.{ .setting = .{ .idle = true } }, &.{at(.arm, .{ .fault = .producer_revocation })});
    }
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(.{ .setting = .{ .idle = true } }, &.{});
}

/// Requests idle RX while its policy is already true, then repeats the
/// request, which must change nothing.
fn request_idle(scenario: *Scenario) !void {
    try std.testing.expect(scenario.mac.state.settings().idle and !scenario.mac.state.idle_requested);
    const deadline = scenario.mac.state.timers[@backingInt(core.Timer.continuation)];
    try scenario.step(.{ .setting = .{ .idle = true } }, &.{});
    try std.testing.expect(scenario.mac.state.idle_requested);
    try std.testing.expectEqual(deadline, scenario.mac.state.timers[@backingInt(core.Timer.continuation)]);
    const arm = scenario.mac.state.arm;
    try scenario.step(.{ .setting = .{ .idle = true } }, &.{});
    try std.testing.expectEqual(arm, scenario.mac.state.arm);
    try std.testing.expectEqual(@as(usize, 0), scenario.mac.trace_len);
}

/// Ends the CSMA TX or measurement of a scenario after its RX and ACK.
fn finish_operation(scenario: *Scenario) !void {
    if (scenario.ideal.phase() == .A)
        try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
    if (scenario.ideal.phase() == .B) {
        const slot = scenario.mac.state.timers[@backingInt(core.Timer.continuation)].target;
        try scenario.step(null, &.{ at(.read, .{ .time = slot }), latch(.read, .deadline) });
        try std.testing.expectEqual(Phase.C, scenario.ideal.phase());
    }
    switch (scenario.ideal.phase()) {
        .C, .T, .W => try scenario.step(null, &.{
            at(.read, .tx_end), latch(.read, .tx_end), peer(.read, &ack, 11), latch(.read, .peer_ack),
        }),
        .M => try scenario.step(null, &.{
            at(.read, .{ .measurement = .{ .peak = -28, .clear = true } }), latch(.read, .ed_end),
        }),
        else => {},
    }
}

test "an explicit idle RX request takes effect in every phase while the policy is already true" {
    const Case = enum { I, B, B_frame, A, C, T, W, M };
    for ([_]bool{ false, true }) |slept| for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("{s}, slept {}\n", .{ @tagName(case), slept });
        for ([_]bool{ false, true }) |request| {
            var scenario: Scenario = .{};
            // Enable and Sleep both leave the policy true and idle RX not requested.
            if (slept) {
                try scenario.setup(.R);
                try scenario.step(.sleep, &.{});
            } else try scenario.setup(.I);
            const chained = tx(&requesting, 11, true, 2);
            switch (case) {
                .I => {},
                .B, .B_frame, .A => try scenario.step(chained, &.{}),
                .C => try scenario.step(tx(&requesting, 11, true, 0), &.{}),
                .T, .W => try scenario.step(tx(&requesting, 11, false, 0), &.{}),
                .M => try scenario.step(.{ .scan = .{ .channel = 11, .duration = 500 } }, &.{}),
            }
            switch (case) {
                .B_frame => try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) }),
                .A => try scenario.step(null, &.{ packet(.read, &requesting, 11), latch(.read, .rx_end) }),
                .W => try scenario.step(null, &.{ at(.read, .tx_end), latch(.read, .tx_end) }),
                else => {},
            }
            const phase: Phase = switch (case) {
                .B_frame => .B,
                inline else => |tag| @field(Phase, @tagName(tag)),
            };
            try std.testing.expectEqual(phase, scenario.ideal.phase());
            // An admitted TX has requested idle RX already.
            const sends = case != .I and case != .M;
            if (request and !sends) try request_idle(&scenario);
            if (case == .B_frame)
                try scenario.step(null, &.{ packet(.read, &data, 11), latch(.read, .rx_end) });
            try finish_operation(&scenario);
            try std.testing.expectEqual(if (request or sends) Phase.R else Phase.I, scenario.ideal.phase());
        }
    };
}

test "interleave/replacement_arm_fault_leaves_every_settings_generation_uncommitted" {
    for ([_]Call{
        .{ .setting = .{ .short = 2 } },            .{ .setting = .{ .power = 5 } },
        .{ .setting = .{ .match_enabled = true } }, .{ .setting = .{ .add = .{ .short = 2 } } },
    }) |call| {
        var scenario: Scenario = .{};
        try scenario.setup(.R);
        try scenario.step(call, &.{at(.arm, .{ .fault = .producer_revocation })});
        try scenario.step(.get_power, &.{});
        try scenario.step(.{ .poll = .drain }, &.{});
    }
}

test "interleave/unowned_observations_return_defaults_after_deinit" {
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    try scenario.step(.{ .setting = .{ .power = 5 } }, &.{});
    try scenario.step(.deinit, &.{});
    for ([_]Call{ .view, .state, .now_us, .get_power, .get_threshold, .fault_pending, .get_promiscuous, .capabilities }) |call|
        try scenario.step(call, &.{});
}

test "interleave/deinit_backlog_guard_precedes_reads_and_empty_entry_seals" {
    var scenario: Scenario = .{};
    try scenario.setup(.T);
    try scenario.step(.deinit, &.{ at(.status, .tx_end), latch(.status, .tx_end) });
    try scenario.step(.deinit, &.{latch(.mask, .rx_end)});
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.deinit, &.{});
}

test "interleave/verified_recovery_allows_enable_with_diagnostics_and_fifo" {
    var scenario: Scenario = .{};
    try scenario.setup(.W);
    try scenario.step(null, &.{latch(.mask, .watchdog)});
    try scenario.step(.{ .enable = true }, &.{});
    try scenario.step(.fault_pending, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
}

test "verified reset after a final sender fault leaves no producer to stop" {
    for ([_]Phase{ .C, .T, .W }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try std.testing.expectEqual(reference.Reply{ .failure = error.Aborted }, try scenario.dispatch(.sleep, &.{
            reason(.snapshot, .rx_abort, 1),
        }));
        try std.testing.expectEqual(Radio.FaultReason.producer_revocation, scenario.ideal.sticky.reason);
        try std.testing.expectEqual(core.Phase.D, scenario.mac.state.phase);
        try std.testing.expect(!scenario.mac.state.quarantined);
        try std.testing.expectEqual(null, scenario.ideal.retirement);
        try std.testing.expectEqual(null, scenario.mac.state.retiring);
        try std.testing.expectEqual(if (phase == .W) Radio.TxStatus.no_ack else .failed, scenario.ideal.ledger()[@intFromBool(phase == .W)].event.tx_done.status);

        try scenario.step(.{ .enable = true }, &.{});
        try scenario.step(null, &.{});
        for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| {
            try std.testing.expect(action != .stop);
        }
        // A TX terminal retains its admission credit until it is dequeued.
        for (0..3) |_| try scenario.step(.{ .poll = .drain }, &.{});
        try std.testing.expectEqual(reference.Reply.ok, try scenario.dispatch(tx(&data, 11, false, 0), &.{}));
        try scenario.step(null, &.{ at(.read, .tx_end), latch(.read, .tx_end) });
        const ledger = scenario.ideal.ledger();
        try std.testing.expectEqual(Radio.TxStatus.sent, ledger[ledger.len - 1].event.tx_done.status);
    }
}

test "interleave/ack_watchdog_precedes_notify_and_resolved_rx_is_never_armed" {
    const enhanced = [_]u8{ 0x21, 0x28, 7, 0x34, 0x12, 1, 0 };
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(null, &.{ packet(.read, &enhanced, 11), latch(.read, .rx_end) });
    try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
    try scenario.step(null, &.{ packet(.read, &requesting, 11), latch(.read, .rx_end), latch(.read, .rx_sfd) });
}

test "own ACK watchdog bench observations leave the timer available for ISR proof" {
    var scenario: Scenario = .{};
    try scenario.setup(.A);
    const target = scenario.mac.state.timers[@backingInt(core.Timer.terminal)].target;
    try scenario.step(.fault_pending, &.{at(.mask, .{ .time = target })});
    try scenario.step(.now_us, &.{});
    try std.testing.expectEqual(core.Phase.A, scenario.mac.state.phase);
    try std.testing.expect(!scenario.ideal.sticky.pending);
    try scenario.step(null, &.{latch(.mask, .watchdog)});
    try std.testing.expectEqual(core.Phase.D, scenario.mac.state.phase);
    try std.testing.expectEqual(Radio.FaultReason.radio_timeout, scenario.ideal.sticky.reason);

    var polled: Scenario = .{};
    try polled.setup(.A);
    const polled_target = polled.mac.state.timers[@backingInt(core.Timer.terminal)].target;
    try polled.step(.{ .poll = .preserve_fault }, &.{at(.mask, .{ .time = polled_target })});
    try std.testing.expectEqual(Radio.FaultReason.radio_timeout, polled.ideal.sticky.reason);
}

test "precedence/data_reject" {
    for ([_]Phase{ .R, .B }) |phase| for (2..10) |code| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(null, &.{
            packet(.read, &data, 11),                 latch(.read, .rx_end), latch(.read, .our_ack),
            reason(.read, .rx_abort, @intCast(code)),
        });
        try scenario.step(null, &.{ packet(.read, &data, 11), latch(.read, .rx_end) });
    };
}

test "precedence/data_stop_end" {
    for ([_]Phase{ .R, .B }) |phase| for ([_]bool{ false, true }) |verified| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(.sleep, &.{
            packet(.status, &data, 11),                  latch(.status, .rx_end), reason(.status, .rx_abort, 1),
            at(.status, .{ .stop_verified = verified }),
        });
    };
}

test "precedence/data_fault" {
    for ([_]Phase{ .R, .B }) |phase| for ([_]u8{ 10, 19, 255 }) |code| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
        try scenario.step(null, &.{reason(.read, .rx_abort, code)});
    };
}

test "live data RX_STOP rejects malformed reception and rearms" {
    for ([_]Phase{ .R, .B }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
        try scenario.step(null, &.{ reason(.read, .rx_abort, 1), at(.read, .{ .quiescent = false }) });
        try std.testing.expectEqual(phase, scenario.ideal.phase());
        try std.testing.expectEqual(@as(usize, 0), scenario.ideal.ledger().len);
        try scenario.step(null, &.{ packet(.read, &data, 11), latch(.read, .rx_end) });
        try std.testing.expectEqualSlices(u8, &data, scenario.ideal.ledger()[0].event.rx.bytes);
        try std.testing.expectEqual(@as(?Radio.FaultReason, null), scenario.ideal.sticky.reason);
    }
}

test "a retiring data reject faults on an ambiguous earlier completion" {
    const Terminal = enum { rx_end, ack_done, both };
    for ([_]Phase{ .R, .B }) |phase| for (1..10) |code| for (std.enums.values(Terminal)) |terminal| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
        const completion: []const Input = switch (terminal) {
            .rx_end => &.{latch(.read, .rx_end)},
            .ack_done => &.{ at(.read, .own_ack), latch(.read, .our_ack) },
            .both => &.{ latch(.read, .rx_end), at(.read, .own_ack), latch(.read, .our_ack) },
        };
        var script: [7]Input = undefined;
        script[0] = packet(.read, &requesting, 11);
        @memcpy(script[1..][0..completion.len], completion);
        script[1 + completion.len ..][0..3].* = .{
            at(.read, .rx_sfd), latch(.read, .rx_sfd), reason(.read, .rx_abort, @intCast(code)),
        };
        try scenario.step(null, script[0 .. completion.len + 4]);
        try std.testing.expectEqual(Phase.D, scenario.ideal.phase());
        try std.testing.expectEqual(Radio.FaultReason.radio_timeout, scenario.ideal.sticky.reason);
        try std.testing.expectEqual(Radio.RxError.aborted, scenario.ideal.ledger()[0].event.rx_error);
        for (scenario.ideal.ledger()) |result| try std.testing.expect(result.event != .rx);
    };
}

test "live RX_STOP cannot settle an owed ACK" {
    var scenario: Scenario = .{};
    try scenario.setup(.A);
    try scenario.step(null, &.{reason(.read, .rx_abort, 1)});
    try std.testing.expectEqual(Radio.FaultReason.producer_revocation, scenario.ideal.sticky.reason);
}

test "precedence/own_ack_reject" {
    for ([_]Phase{ .R, .B }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(null, &.{
            at(.read, .{ .rx_end = .{ .bytes = &requesting, .crc = false } }),
            latch(.read, .rx_end),
            latch(.read, .our_ack),
            reason(.read, .rx_abort, 2),
        });
    }
}

test "precedence/own_ack_abort" {
    for ([_]Phase{ .R, .B, .A }) |phase| for ([_]u8{ 16, 18 }) |code| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        if (phase == .A) {
            try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack), reason(.read, .rx_abort, code) });
        } else {
            try scenario.step(null, &.{
                packet(.read, &requesting, 11), latch(.read, .rx_end),
                at(.read, .own_ack),            latch(.read, .our_ack),
                reason(.read, .rx_abort, code),
            });
        }
    };
}

test "entropy draw stops at an occupied IRQ route even if it appears during calibration" {
    const entropy = @import("portable_entropy.zig");
    const Source = struct {
        endpoint: *H2_Endpoint,
        enable_calls: usize = 0,

        pub fn fill_from_sar(_: @This(), output: []u8) []u8 {
            return output;
        }

        pub fn enable_entropy_rf(self: *@This()) entropy.EnableError!void {
            self.enable_calls += 1;
            // Bound the regression on the old code, which would keep retrying.
            if (self.enable_calls > 1) return error.HardwareFault;
            H2_Endpoint.Adapter.enable_checked(self.endpoint) catch |err| switch (err) {
                error.Busy, error.RouteOccupied => |enable_error| return enable_error,
                else => return error.HardwareFault,
            };
        }

        pub fn disable_entropy_rf(self: @This()) bool {
            H2_Endpoint.Adapter.disable(self.endpoint) catch return false;
            return true;
        }

        pub fn arm_status(_: @This(), _: bool) error{Busy}!?entropy.End {
            return .complete;
        }

        pub fn wait_busy(_: *@This()) bool {
            return true;
        }
        pub fn read_arm_word(_: @This()) ?u32 {
            return null;
        }
    };

    for ([_]bool{ false, true }) |during_calibration| {
        var endpoint: H2_Endpoint = .{};
        try endpoint.setup();
        endpoint.hardware.route_occupied = !during_calibration;
        endpoint.hardware.occupy_on_calibration = during_calibration;
        var source: Source = .{ .endpoint = &endpoint };
        var output: [4]u8 = @splat(0);
        try std.testing.expect(!entropy.fill(&source, &output, true));
        try std.testing.expectEqual(1, source.enable_calls);
        try std.testing.expectEqual(.D, endpoint.state.phase);
        try std.testing.expect(!endpoint.tracker and !endpoint.rf.enabled);
        try std.testing.expectEqual(@as(u32, 0x1237), endpoint.hardware.TEE.M4_MODE_CTRL.raw);
    }
}

test "precedence/own_ack_stop_verified" {
    for ([_]Phase{ .R, .B }) |phase| for ([_]bool{ false, true }) |verified| {
        for ([_]u8{ 1, 17 }) |code| {
            var scenario: Scenario = .{};
            try scenario.setup(phase);
            try scenario.step(.disable, &.{
                packet(.status, &requesting, 11), latch(.status, .rx_end),
                at(.status, .own_ack),            latch(.status, .our_ack),
                reason(.status, .rx_abort, code), at(.status, .{ .stop_verified = verified }),
            });
            try std.testing.expect(scenario.ideal.ledger()[0].event.rx.ack_sent);
        }
    };
}

test "precedence/own_ack_fault" {
    for ([_]Phase{ .A, .R, .B }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        if (phase != .A) try scenario.step(null, &.{ packet(.read, &requesting, 11), latch(.read, .rx_end) });
        try scenario.step(null, &.{reason(.read, .rx_abort, 19)});
    }
}

test "precedence/tx_cca_abort" {
    for ([_]u8{ 24, 25 }) |code| for ([_]bool{ false, true }) |sfd| {
        var scenario: Scenario = .{};
        try scenario.setup(.C);
        const script = [_]Input{
            reason(.read, .tx_abort, code), at(.read, .tx_sfd), latch(.read, .tx_sfd),
        };
        try scenario.step(null, script[0..if (sfd) @as(usize, 3) else 1]);
    };
}

test "precedence/tx_stop_end" {
    for ([_]bool{ false, true }) |cca| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(tx(&data, 11, cca, 0), &.{});
        try scenario.step(.sleep, &.{ at(.status, .tx_end), latch(.status, .tx_end), reason(.status, .tx_abort, 17) });
    }
}

test "precedence/tx_fault" {
    for ([_]Phase{ .C, .T }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(null, &.{ at(.read, .tx_sfd), latch(.read, .tx_sfd), reason(.read, .tx_abort, 26) });
    }
}

fn peer_precedence(which: enum { active, ended, timeout, stop, fault }) !void {
    for ([_]Phase{ .C, .T, .W }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        const point: Point = if (which == .stop) .status else .read;
        const code: u8 = switch (which) {
            .active, .ended => 4,
            .timeout => 16,
            .stop => 1,
            .fault => 20,
        };
        const script = [_]Input{
            at(point, .tx_end),                             latch(point, .tx_end),
            peer(point, &ack, 11),                          latch(point, .peer_ack),
            at(point, .{ .peer_active = which != .ended }), reason(point, .tx_abort, code),
        };
        try scenario.step(if (which == .stop) .sleep else null, script[if (phase == .W) @as(usize, 2) else 0..]);
        if (which == .active or which == .ended) {
            try std.testing.expectEqual(Phase.W, scenario.ideal.phase());
            try scenario.step(null, &.{ peer(.read, &ack, 11), latch(.read, .peer_ack) });
            try std.testing.expectEqual(Radio.TxStatus.acked, scenario.ideal.ledger()[1].event.tx_done.status);
        }
    }
}

test "precedence/peer_reject_active" {
    try peer_precedence(.active);
}

test "precedence/peer_reject_inactive_sample" {
    try peer_precedence(.ended);
}

test "precedence/peer_timeout_done" {
    try peer_precedence(.timeout);
}

test "late TX_DONE leaves a full watchdog budget for peer ACK wait" {
    for ([_]bool{ false, true }) |hardware_timeout| {
        var scenario: Scenario = .{};
        try scenario.setup(.W); // TX_DONE sampled at 800 us.
        // The old launch-based compare was already due by this point.
        try scenario.step(null, &.{at(.read, .{ .time = 1800 })});
        try std.testing.expectEqual(Phase.W, scenario.ideal.phase());
        if (hardware_timeout) {
            try scenario.step(null, &.{ at(.read, .{ .time = 1880 }), reason(.read, .tx_abort, 16) });
        } else {
            try scenario.step(null, &.{at(.read, .{ .time = 1984 })});
        }
        try std.testing.expectEqual(Radio.TxStatus.no_ack, scenario.ideal.ledger()[1].event.tx_done.status);
        try std.testing.expectEqual(if (hardware_timeout) null else @as(?Radio.FaultReason, .radio_timeout), scenario.ideal.sticky.reason);
    }
}

test "software peer timeout settles one final snapshot before reusing DMA" {
    const End = enum { no_ack, retry, ack_at_stop, unverified_stop, cancel };
    for (std.enums.values(End)) |end| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        scenario.ideal.software_peer_timeout = true;
        scenario.mac.software_peer_timeout = true;
        var request = tx(&requesting, 11, false, 0);
        request.tx.max_frame_retries = @intFromBool(end == .retry or end == .cancel);
        try scenario.step(request, &.{});
        try scenario.step(null, &.{ at(.read, .{ .time = 800 }), at(.read, .tx_end), latch(.read, .tx_end) });
        const completed_in_window: []const Input = if (end == .ack_at_stop)
            &.{ at(.read, .{ .time = 1500 }), peer(.read, &ack, 11) }
        else
            &.{};
        const expiry = [_]Input{ at(.read, .{ .time = 1984 }), at(.read, .{ .quiescent = false }) };
        const final: []const Input = switch (end) {
            .ack_at_stop => &.{latch(.status, .peer_ack)},
            .unverified_stop => &.{at(.status, .{ .stop_verified = false })},
            else => &.{reason(.status, .tx_abort, 1)},
        };
        var script: [5]Input = undefined;
        @memcpy(script[0..completed_in_window.len], completed_in_window);
        script[completed_in_window.len..][0..2].* = expiry;
        const close_at = completed_in_window.len + 2;
        @memcpy(script[close_at..][0..final.len], final);
        try scenario.step(if (end == .cancel) .sleep else null, script[0 .. close_at + final.len]);
        if (end == .retry) {
            try std.testing.expectEqual(Phase.T, scenario.ideal.phase());
            try std.testing.expectEqual(@as(usize, 1), scenario.ideal.ledger().len);
            try scenario.step(null, &.{ at(.read, .tx_end), latch(.read, .tx_end), reason(.read, .tx_abort, 16) });
        }
        const results = scenario.ideal.ledger();
        try std.testing.expectEqual(if (end == .ack_at_stop) Radio.TxStatus.acked else .no_ack, results[results.len - 1].event.tx_done.status);
        try std.testing.expectEqual(if (end == .unverified_stop) @as(?Radio.FaultReason, .radio_timeout) else null, scenario.ideal.sticky.reason);
    }
}

test "software peer timeout settles TX_STOP as its STOP's abort, and an unverified STOP times out" {
    for ([_]bool{ true, false }) |verified| {
        var scenario: Scenario = .{};
        try scenario.setup(.W);
        scenario.ideal.software_peer_timeout = true;
        scenario.mac.software_peer_timeout = true;
        try scenario.step(null, &.{
            at(.read, .{ .time = 1984 }),
            at(.read, .{ .quiescent = false }),
            at(.status, .{ .stop_verified = verified }),
            reason(.status, .tx_abort, 17),
        });
        try std.testing.expectEqual(if (verified) null else @as(?Radio.FaultReason, .radio_timeout), scenario.ideal.sticky.reason);
        if (!verified) try std.testing.expectEqual(Radio.FaultReason.radio_timeout, scenario.mac.state.queue.fault.reason);
    }
}

test "Pending ACK at software peer expiry opens RX only after automatic verified STOP" {
    const ClosePath = enum { automatic, cancel, failed_stop };
    for (std.enums.values(ClosePath)) |path| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        scenario.ideal.software_peer_timeout = true;
        scenario.mac.software_peer_timeout = true;
        try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
        try scenario.step(tx(&data_request, 15, false, 0), &.{});
        try scenario.step(null, &.{ at(.read, .{ .time = 800 }), at(.read, .tx_end), latch(.read, .tx_end) });
        try scenario.step(if (path == .cancel) .sleep else null, &.{
            at(.read, .{ .time = 1500 }),                            peer(.read, &pending_ack, 15),
            at(.read, .{ .time = 1984 }),                            at(.read, .{ .quiescent = false }),
            at(.status, .{ .stop_verified = path != .failed_stop }), latch(.status, .peer_ack),
        });
        const done = scenario.ideal.ledger()[1].event.tx_done;
        try std.testing.expectEqual(Radio.TxStatus.acked, done.status);
        try std.testing.expectEqualSlices(u8, &pending_ack, done.ack.?.bytes);
        try std.testing.expectEqual(if (path == .failed_stop) @as(?Radio.FaultReason, .radio_timeout) else null, scenario.ideal.sticky.reason);
        if (path == .automatic) {
            try std.testing.expectEqual(Phase.R, scenario.ideal.phase());
            try std.testing.expectEqual(@as(u8, 15), scenario.ideal.window.?.channel);
            try std.testing.expectEqual(@as(u64, 101984), scenario.ideal.window.?.until);
            try scenario.step(null, &.{ at(.read, .{ .time = 101983 }), packet(.read, &data, 15), latch(.read, .rx_end) });
            try std.testing.expectEqualSlices(u8, &data, scenario.ideal.ledger()[2].event.rx.bytes);
            try scenario.step(null, &.{at(.read, .{ .time = 101984 })});
            try std.testing.expectEqual(Phase.I, scenario.ideal.phase());
            try scenario.step(.{ .poll = .drain }, &.{});
            try scenario.step(.{ .poll = .drain }, &.{});
            try std.testing.expectEqual(@as(?u64, 101984), scenario.mac.state.queue.observed.result.pending_until);
        }
        try std.testing.expectEqual(@as(?u8, null), scenario.mac.state.response);
        try std.testing.expect(scenario.mac.bindings.rx == null);
    }
}

test "a TX after Sleep restores the idle RX policy at every completion" {
    const End = enum { sent, acked, pending, no_ack, access_failure };
    for (std.enums.values(End)) |end| for ([_]bool{ true, false }) |idle| {
        var scenario: Scenario = .{};
        try scenario.setup(.R);
        if (!idle) try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
        try scenario.step(.sleep, &.{});
        const frame: []const u8 = switch (end) {
            .sent, .access_failure => &data,
            .acked, .no_ack => &requesting,
            .pending => &data_request,
        };
        try scenario.step(tx(frame, 11, end == .access_failure, 0), &.{});
        switch (end) {
            .sent => try scenario.step(null, &.{ at(.read, .tx_end), latch(.read, .tx_end) }),
            .access_failure => try scenario.step(null, &.{reason(.read, .tx_abort, 25)}),
            .no_ack => {
                try scenario.step(null, &.{ at(.read, .tx_end), latch(.read, .tx_end) });
                try scenario.step(null, &.{reason(.read, .tx_abort, 16)});
            },
            .acked, .pending => try scenario.step(null, &.{
                at(.read, .tx_end),                                           latch(.read, .tx_end),
                peer(.read, if (end == .pending) &pending_ack else &ack, 11), latch(.read, .peer_ack),
            }),
        }
        // Without the policy, only a pending response is listened for.
        try std.testing.expectEqual(if (idle or end == .pending) Phase.R else .I, scenario.ideal.phase());
        try std.testing.expectEqual(!idle and end == .pending, scenario.mac.state.response != null);
        if (!idle) continue;
        // The restored receiver acknowledges a frame to this node.
        const acks = scenario.mac.ack_count;
        try scenario.step(null, &.{packet(.read, &requesting, 11)});
        try std.testing.expectEqual(acks + 1, scenario.mac.ack_count);
    };
}

test "interop sniffer broadcasts do not rearm the previous responder" {
    const probe = [_]u8{ 0x41, 0x88, 0x80, 0x34, 0x12, 0xff, 0xff, 1, 0, 'H', '2' };
    const nrf = [_]u8{ 0x61, 0x88, 0x20, 0x34, 0x12, 1, 0, 3, 0, 'N', 'R', 'F' };
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    // The policy goes off first, or the broadcast would restore idle RX.
    try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
    try scenario.step(.sleep, &.{});
    try scenario.step(tx(&probe, 11, false, 0), &.{});
    try scenario.step(null, &.{ at(.read, .tx_end), latch(.read, .tx_end) });
    try std.testing.expectEqual(Phase.I, scenario.ideal.phase());
    try scenario.step(null, &.{packet(.read, &nrf, 11)});
    try std.testing.expectEqual(@as(usize, 0), scenario.mac.ack_count);
}

test "precedence/peer_stop_done" {
    try peer_precedence(.stop);
}

test "precedence/peer_fault" {
    try peer_precedence(.fault);
}

fn assessment_precedence(call: ?Call, code: u8) !void {
    for ([_]Call{ .cca, .{ .scan = .{ .channel = 11, .duration = 400 } } }) |submission| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(submission, &.{});
        const point: Point = if (call == null) .read else .status;
        try scenario.step(call, &.{
            at(point, .{ .measurement = .{ .peak = -21, .clear = false } }),
            latch(point, .ed_end),
            reason(point, .rx_abort, code),
        });
    }
}

test "precedence/ed_abort" {
    try assessment_precedence(null, 24);
    try assessment_precedence(null, 26);
}

test "precedence/ed_stop_done" {
    try assessment_precedence(.sleep, 25);
}

test "precedence/ed_fault" {
    try assessment_precedence(null, 25);
    try assessment_precedence(null, 255);
}

fn add_inputs(out: *[7]Input, point: Point, phase: Phase, event: Latch) []const Input {
    const live_data = phase == .R or phase == .B;
    const sending = phase == .C or phase == .T;
    const values: []const Input = switch (event) {
        .rx_sfd => if (live_data) &.{at(point, .rx_sfd)} else &.{},
        .rx_end => if (live_data) &.{packet(point, &data, 11)} else &.{},
        .tx_sfd => if (sending) &.{at(point, .tx_sfd)} else &.{},
        .tx_end => if (sending) &.{at(point, .tx_end)} else &.{},
        .our_ack => if (live_data)
            &.{ packet(point, &requesting, 11), latch(point, .rx_end), at(point, .own_ack) }
        else if (phase == .A)
            &.{at(point, .own_ack)}
        else
            &.{},
        .peer_sfd => &.{},
        .peer_ack => if (sending)
            &.{ at(point, .tx_end), latch(point, .tx_end), peer(point, &ack, 11) }
        else if (phase == .W)
            &.{peer(point, &ack, 11)}
        else
            &.{},
        .ed_end => &.{at(point, .{ .measurement = .{ .peak = -57, .clear = false } })},
        else => &.{},
    };
    @memcpy(out[0..values.len], values);
    out[values.len] = switch (event) {
        .rx_abort => reason(point, event, if (phase == .A) 16 else if (phase == .M) 24 else 2),
        .tx_abort => reason(point, event, if (phase == .C) 25 else if (phase == .W) 16 else 26),
        else => latch(point, event),
    };
    return out[0 .. values.len + 1];
}

fn reads_mac(call: ?Call, phase: Phase) bool {
    if (phase == .D) return false;
    const c = call orelse return true;
    return switch (c) {
        .init,
        .view,
        .capabilities,
        .now_us,
        .state,
        .sensitivity,
        .get_promiscuous,
        .get_power,
        .get_threshold,
        .fault_pending,
        .receive_at,
        .bad_fcs,
        => false,
        .deinit => phase != .W,
        // submit_tx refuses a TX while one holds the staging slot, before
        // it dispatches.
        .tx => phase != .B and phase != .C and phase != .T and phase != .W,
        else => true,
    };
}

test "interleave/live_latches_at_masked_handoff" {
    for (std.enums.values(Phase)) |phase| {
        for (std.enums.values(Entry)) |entry| {
            for (entry_calls(entry)) |call| {
                for (std.enums.values(Latch)) |event| {
                    // RX SFD and peer SFD share a MAC latch. The semantic role
                    // follows the physical producer associated with the injection.
                    if (event == .rx_sfd and (phase == .C or phase == .T or phase == .W)) continue;
                    if (event == .peer_sfd and phase != .C and phase != .T and phase != .W) continue;
                    const points: []const Point = if (reads_mac(call, phase))
                        &.{ .mask, .read, .after_read, .clear, .after_clear, .decision, .commit, .unmask }
                    else
                        &.{ .mask, .commit, .unmask };
                    for (points) |point| {
                        // Past return, a call may already have replaced this arm.
                        // Exercise those orders on calls that leave it in place.
                        if ((point == .commit or point == .unmask) and reads_mac(call, phase) and
                            (event == .our_ack or event == .rx_end or event == .peer_ack or event == .tx_end or event == .tx_sfd or event == .rx_sfd))
                            continue;
                        var scenario: Scenario = .{};
                        try scenario.setup(phase);
                        var inputs: [7]Input = undefined;
                        const script = add_inputs(&inputs, point, phase, event);
                        scenario.step(call, script) catch |err| {
                            std.debug.print("masked sweep {s}/{s}/{s}/{s}\n", .{
                                @tagName(phase), @tagName(entry), @tagName(event), @tagName(point),
                            });
                            return err;
                        };
                    }
                }
            }
        }
    }
}

test "interleave/arm_publication_and_w1c" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(.{ .receive = 12 }, &.{
        latch(.snapshot, .rx_abort),     reason(.snapshot, .rx_abort, 1),
        latch(.after_snapshot, .ed_end), latch(.after_clear, .tx_end),
        latch(.stale_clear, .peer_ack),  at(.arm, .rx_sfd),
        latch(.arm, .rx_sfd),
    });
    try scenario.step(null, &.{ packet(.read, &data, 12), latch(.read, .rx_end) });
}

test "interleave/preserve_poll_keeps_head_when_rearm_faults" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    var frames: [16][data.len]u8 = @splat(data);
    for (&frames, 0..) |*bytes, i| {
        bytes[2] = @intCast(i);
        try scenario.step(null, &.{ packet(.read, bytes, 11), latch(.read, .rx_end) });
    }
    try scenario.step(.{ .poll = .preserve_fault }, &.{at(.arm, .{ .fault = .producer_revocation })});
    try scenario.step(.{ .poll = .preserve_fault }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
}

test "interleave/fault_timestamps_apply_only_to_results_from_this_dispatch" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(null, &.{
        at(.read, .{ .time = 500 }), packet(.read, &data, 11), latch(.read, .rx_end),
    });
    try scenario.step(tx(&requesting, 11, false, 0), &.{});
    try scenario.step(null, &.{
        at(.read, .{ .time = 950 }),             at(.read, .tx_end),      latch(.read, .tx_end),
        peer(.read, &ack, 11),                   latch(.read, .peer_sfd), latch(.read, .peer_ack),
        at(.read, .{ .fault = .clock_stalled }),
    });
}

test "interleave/wake_reopen" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(.{ .notify = 1 }, &.{});
    try scenario.step(null, &.{latch(.read, .wake)});
    try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
    try scenario.step(.cca, &.{});
    try scenario.step(null, &.{reason(.read, .rx_abort, 2)});
    try scenario.step(null, &.{latch(.read, .wake)});
    try scenario.step(.cca, &.{});
}

test "interleave/wake_isolation_and_swap" {
    var scenario: Scenario = .{};
    try scenario.setup(.W);
    try scenario.step(.{ .notify = 1 }, &.{});
    try scenario.step(.{ .notify = 2 }, &.{});
    try scenario.step(.disable, &.{
        peer(.status, &ack, 11),       latch(.status, .peer_ack),
        latch(.after_snapshot, .wake),
    });
    try scenario.step(.{ .notify = null }, &.{});
    try scenario.step(.{ .notify = 3 }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
}

test "interleave/terminal_evidence_wins_watchdog_ties" {
    for ([_]Phase{ .R, .B, .A, .C, .T, .W, .M }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        const terminal: Latch = switch (phase) {
            .R, .B => .rx_end,
            .A => .our_ack,
            .C, .T => .peer_ack,
            .W => .peer_ack,
            .M => .ed_end,
            else => unreachable,
        };
        var buffer: [7]Input = undefined;
        buffer[0] = latch(.mask, .watchdog);
        var event_buffer: [7]Input = undefined;
        const event = add_inputs(&event_buffer, .mask, phase, terminal);
        @memcpy(buffer[1..][0..event.len], event);
        try scenario.step(null, buffer[0 .. event.len + 1]);
    }
}

test "interleave/ack_wait_lifecycle_reports_no_ack_or_earned_result" {
    for ([_]Phase{ .C, .T, .W }) |phase| for ([_]bool{ false, true }) |earned| {
        for ([_]?Call{ null, .disable }) |call| {
            var scenario: Scenario = .{};
            try scenario.setup(phase);
            const point: Point = if (call == null) .read else .status;
            const prefix = [_]Input{
                at(point, .tx_end),                            latch(point, .tx_end),
                peer(point, &ack, 11),                         latch(point, .peer_ack),
                at(point, .{ .fault = .producer_revocation }),
            };
            var inputs: [5]Input = undefined;
            var len: usize = 0;
            if (phase != .W) {
                inputs[0..2].* = prefix[0..2].*;
                len = 2;
            }
            if (earned) {
                inputs[len..][0..2].* = prefix[2..4].*;
                len += 2;
            }
            if (call == null) {
                inputs[len] = prefix[4];
                len += 1;
            }
            try scenario.step(call, inputs[0..len]);
        }
    };
}

test "interleave/synchronous_owed_ack_close_times_out_without_losing_frame" {
    for ([_]Call{ .sleep, .disable, .deinit }) |call| {
        var scenario: Scenario = .{};
        try scenario.setup(.A);
        try scenario.step(call, &.{at(.status, .{ .time = 10_000 })});
        try scenario.step(.{ .poll = .drain }, &.{});
        try scenario.step(.{ .poll = .drain }, &.{});
    }
}

test "interleave/verified_close_evidence_respects_arm_identity" {
    var scenario: Scenario = .{};
    try scenario.setup(.T);
    try scenario.step(.sleep, &.{
        at(.status, .{ .visible = .{ .latch = .tx_end, .arm = 0 } }),
        at(.status, .{ .visible = .{ .latch = .peer_ack, .arm = 0 } }),
    });
    try scenario.step(tx(&requesting, 11, false, 0), &.{});
    try scenario.step(null, &.{
        at(.read, .tx_end),    latch(.read, .tx_end),
        peer(.read, &ack, 11), latch(.read, .peer_ack),
    });
}

test "interleave/compare_wrap_and_stale_roles" {
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    try scenario.step(tx(&data, 11, true, 2), &.{at(.mask, .{ .time = std.math.maxInt(u64) - 200 })});
    try scenario.step(null, &.{at(.read, .{ .visible = .{ .latch = .deadline, .compare = 0 } })});
    try scenario.step(null, &.{at(.read, .{ .time = 120 })});
    try scenario.step(null, &.{
        at(.read, .{ .visible = .{ .latch = .watchdog, .compare = 0 } }),
        at(.read, .tx_end),
        latch(.read, .tx_end),
    });
}

test "interleave/public_clock_wrap" {
    var clock: core.PublicClock = .{};
    const modulus: u64 = @as(u64, 1) << 48;
    const first: u52 = @intCast((modulus - 2) * 16);
    try std.testing.expectEqual(modulus - 2, try clock.sample(first));
    try std.testing.expectEqual(modulus + 3, try clock.sample(48));
    try std.testing.expectError(error.AmbiguousSample, clock.sample(32));
    try std.testing.expectEqual(modulus + 4, try clock.sample(64));
}

test "public clock detects repeated stalled snapshots and accepts renewed progress" {
    var clock: core.PublicClock = .{};
    for (0..core.PublicClock.stall_reads) |_| {
        try std.testing.expectEqual(3, try clock.sample(48));
    }
    try std.testing.expectError(error.Stalled, clock.sample(48));
    try std.testing.expectError(error.Stalled, clock.sample(48));
    try std.testing.expectEqual(4, try clock.sample(64));
}

test "interleave/commit_settles_expiry_before_all_operation_admissions" {
    for ([_]Point{ .decision, .guard }) |point| for ([_]Call{
        .cca, .{ .scan = .{ .channel = 18, .duration = 400 } }, tx(&data, 14, false, 0),
    }) |call| {
        var scenario: Scenario = .{};
        try start_response(&scenario);
        try scenario.step(.{ .receive = 12 }, &.{});
        try scenario.step(call, &.{latch(point, .deadline)});
    };
}

test "interleave/commit_settles_sfd_before_receive_renewal" {
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
    try scenario.step(.{ .receive = 11 }, &.{});
    try scenario.step(.{ .receive = 11 }, &.{at(.decision, .rx_sfd)});
    try scenario.step(null, &.{ packet(.read, &data, 11), latch(.read, .rx_end) });
    try scenario.step(null, &.{ packet(.read, &data, 11), latch(.read, .rx_end) });
}

test "interleave/deinit_settlement_fault" {
    var scenario: Scenario = .{};
    try scenario.setup(.M);
    try scenario.step(.deinit, &.{
        at(.status, .{ .stop_verified = false }), at(.status, .{ .reset_verified = false }),
    });
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.deinit, &.{});
}

test "interleave/pre_arm_ack_done_is_stale_but_current_ack_needs_no_sfd" {
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    try scenario.step(tx(&requesting, 11, false, 0), &.{latch(.stale_clear, .peer_ack)});
    try scenario.step(null, &.{
        at(.read, .tx_end), latch(.read, .tx_end), peer(.read, &ack, 11), latch(.read, .peer_ack),
    });
}

test "interleave/wake_is_delivered_after_last_snapshot_seals" {
    var scenario: Scenario = .{};
    try scenario.setup(.A);
    try scenario.step(.{ .notify = 3 }, &.{});
    try scenario.step(.disable, &.{
        at(.status, .own_ack), latch(.status, .our_ack), at(.status, .{ .quiescent = false }),
        latch(.stop, .wake),
    });
    try scenario.step(.{ .poll = .drain }, &.{});
}

test "interleave/data_end_without_sfd_estimates_timestamp_in_r_b_and_stop" {
    for ([_]Phase{ .R, .B }) |phase| for ([_]bool{ false, true }) |stop| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        const point: Point = if (stop) .status else .read;
        try scenario.step(if (stop) .sleep else null, &.{
            at(point, .{ .time = 300 }), packet(point, &data, 11), latch(point, .rx_end),
        });
    };
}

test "interleave/commit_settles_fault_before_drain_and_wakes_once" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(.{ .notify = 3 }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{at(.decision, .{ .fault = .clock_stalled })});
    try scenario.step(.fault_pending, &.{});
}

test "interleave/settings_fault_keeps_committed_generation" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(.{ .setting = .{ .power = 5 } }, &.{});
    try scenario.step(.{ .setting = .{ .power = 7 } }, &.{at(.status, .{ .stop_verified = false })});
    try scenario.step(.get_power, &.{});
}

test "interleave/wake_reopen after quiet expiry and ACK completion" {
    var scenario: Scenario = .{};
    try start_response(&scenario);
    try scenario.step(.{ .notify = 1 }, &.{});
    try scenario.step(null, &.{latch(.read, .wake)});
    try scenario.step(null, &.{ packet(.read, &requesting, 12), latch(.read, .rx_end) });
    try scenario.step(.{ .receive = 13 }, &.{}); // Busy while the ACK is owed.
    try scenario.step(null, &.{ latch(.read, .deadline), at(.read, .own_ack), latch(.read, .our_ack) });
    try scenario.step(null, &.{latch(.read, .wake)});
    try scenario.step(.{ .receive = 13 }, &.{});
}

test "interleave/retune_rejects_an_exchange_at_the_final_guard" {
    for ([_]Call{
        .{ .receive = 13 }, .cca, .{ .scan = .{ .channel = 13, .duration = 500 } }, tx(&data, 13, false, 0),
    }) |call| {
        var scenario: Scenario = .{};
        try scenario.setup(.R);
        try scenario.step(call, &.{ at(.guard, .rx_sfd), latch(.guard, .rx_sfd) });
        try scenario.step(null, &.{ packet(.read, &data, 11), latch(.read, .rx_end) });
        try scenario.step(call, &.{});
    }
}

test "interleave/retire an autonomous ACK after software rejects RX DMA" {
    for ([_]bool{ true, false }) |verified| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(.{ .receive = 25 }, &.{});
        try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
        const retune = try scenario.dispatch(.{ .receive = 26 }, &.{});
        try std.testing.expectEqual(error.Busy, retune.failure);

        const frame = [_]u8{ 0x61, 0x88, 7, 0x34, 0x12, 1, 0, 3, 0, 'P', 'R' };
        const drain = try scenario.dispatch(.{ .poll = .drain }, &.{
            at(.read, .{ .rx_end = .{ .bytes = &frame, .rx_dma_bytes = &.{}, .channel = 25 } }),
            latch(.read, .rx_end),
            at(.read, .{ .quiescent = false }),
            at(.stop, .stop_abort),
            at(.status, .{ .quiescent = true }),
            at(.status, .{ .stop_verified = verified }),
        });
        if (!verified) {
            // The stopped ACK is this STOP's own abort. What failed is
            // verifying that the MAC retired.
            try std.testing.expect(drain.event != null and drain.event.? == .fault);
            try std.testing.expectEqual(Radio.FaultReason.radio_timeout, drain.event.?.fault.reason);
            try std.testing.expectEqual(@as(u32, 1), drain.event.?.fault.count);
            continue;
        }
        try std.testing.expectEqual(@as(?Radio.Event, null), drain.event);
        try std.testing.expectEqual(@as(usize, 1), scenario.mac.ack_count);
        try std.testing.expect(scenario.mac.acks[0].lost);
        try scenario.step(.{ .receive = 26 }, &.{});
    }
}

test "interleave/TX_ACK_STOP requires a classified auto-ACK RX_DONE, and an unverified STOP times out" {
    const Case = enum { reject_abort, promiscuous, unverified, successor, enhanced_unverified, enhanced_completed };
    const enhanced = [_]u8{ 0x21, 0x28, 7, 0x34, 0x12, 1, 0 };
    for ([_]Phase{ .R, .B }) |phase| for (std.enums.values(Case)) |case| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        if (case == .promiscuous) try scenario.step(.{ .setting = .{ .promiscuous = true } }, &.{});
        try scenario.step(if (phase == .R) .{ .receive = 11 } else tx(&requesting, 11, true, 2), &.{});
        const script: []const Input = switch (case) {
            .reject_abort => &.{ at(.read, .{ .quiescent = false }), reason(.read, .rx_abort, 5), reason(.snapshot, .rx_abort, 17) },
            .promiscuous => &.{
                at(.read, .{ .quiescent = false }), packet(.read, &requesting, 11), latch(.read, .rx_end),
                reason(.snapshot, .rx_abort, 17),
            },
            .unverified, .successor => blk: {
                break :blk &.{
                    at(.read, .{ .quiescent = false }),
                    at(.read, .{ .rx_end = .{ .bytes = &requesting, .rx_dma_bytes = &.{} } }),
                    latch(.read, .rx_end),
                    if (case == .unverified) at(.status, .{ .stop_verified = false }) else latch(.snapshot, .rx_sfd),
                    reason(.snapshot, .rx_abort, 17),
                };
            },
            .enhanced_unverified => &.{
                packet(.status, &enhanced, 11),           latch(.status, .rx_end),
                at(.status, .{ .stop_verified = false }), reason(.snapshot, .rx_abort, 17),
            },
            // ACK_TX_DONE for an enhanced ACK that software never launched.
            .enhanced_completed => &.{
                packet(.status, &enhanced, 11), latch(.status, .rx_end),
                latch(.status, .our_ack),       reason(.snapshot, .rx_abort, 17),
            },
        };
        try std.testing.expectEqual(reference.Reply{ .failure = error.Aborted }, try scenario.dispatch(.sleep, script));
        // Reason 17 is this STOP's own abort. An unverified STOP reports
        // the retirement it could not verify, not a revocation.
        const expected: Radio.FaultReason = switch (case) {
            .unverified, .enhanced_unverified => .radio_timeout,
            else => .producer_revocation,
        };
        try std.testing.expectEqual(expected, scenario.mac.state.queue.fault.reason);
        try std.testing.expectEqual(@as(u32, 1), scenario.mac.state.queue.fault.count);
    };
}

test "RX_RESTART preserves the listening arm and ACKs the successor" {
    for ([_]Phase{ .R, .B }) |phase| for ([_]bool{ false, true }) |coalesced| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        const arm = scenario.mac.state.arm;
        const slot = scenario.mac.state.data.?.slot;
        try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
        const completion = .{ packet(.read, &requesting, 11), latch(.read, .rx_end) };
        const restart = .{ at(.read, .{ .quiescent = false }), reason(.read, .rx_abort, 9) };
        if (coalesced) {
            try scenario.step(null, &(restart ++ completion));
        } else {
            try scenario.step(null, &restart);
            try std.testing.expectEqual(slot, scenario.mac.state.data.?.slot);
            try scenario.step(null, &completion);
        }
        try std.testing.expectEqual(arm, scenario.mac.state.arm);
        try std.testing.expectEqual(Phase.A, scenario.ideal.phase());
        for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| try std.testing.expect(action != .stop);
        try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
        const event = (try scenario.dispatch(.{ .poll = .drain }, &.{})).event.?;
        try std.testing.expectEqualSlices(u8, &requesting, event.rx.bytes);
        try std.testing.expect(event.rx.ack_sent);
    };
}

test "co-latched noise SFD and reject leave no RX watchdog or ownership" {
    for ([_]u8{ 2, 3, 4, 5, 6, 8, 9 }) |code| {
        var scenario: Scenario = .{};
        try scenario.setup(.R);
        const arm = scenario.mac.state.arm;
        try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
        const target = scenario.mac.state.timers[@backingInt(core.Timer.terminal)].target;
        try scenario.step(null, &.{
            at(.read, .{ .quiescent = false }), latch(.read, .rx_sfd),
            reason(.read, .rx_abort, code),
        });
        try std.testing.expectEqual(arm, scenario.mac.state.arm);
        try std.testing.expect(scenario.mac.state.timers[@backingInt(core.Timer.terminal)].role == null);
        for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| try std.testing.expect(action != .stop);
        try scenario.step(null, &.{at(.read, .{ .time = target + 1 })});
        try std.testing.expectEqual(@as(?Radio.FaultReason, null), scenario.ideal.sticky.reason);
        try scenario.step(null, &.{ packet(.read, &data, 11), latch(.read, .rx_end) });
        try std.testing.expectEqualSlices(u8, &data, scenario.ideal.ledger()[0].event.rx.bytes);
    }
}

test "reason 7 retires a rejected arm even if the successor ends before STOP" {
    for ([_]bool{ true, false }) |verified| {
        var scenario: Scenario = .{};
        try scenario.setup(.R);
        const arm = scenario.mac.state.arm;
        try scenario.step(null, &.{
            at(.read, .{ .quiescent = false }),  reason(.read, .rx_abort, 7),
            packet(.stop, &requesting, 11),      latch(.stop, .rx_end),
            at(.status, .{ .quiescent = true }), at(.status, .{ .stop_verified = verified }),
            reason(.snapshot, .rx_abort, 17),
        });
        try std.testing.expectEqual(if (verified) null else @as(?Radio.FaultReason, .radio_timeout), scenario.ideal.sticky.reason);
        if (!verified) try std.testing.expectEqual(Radio.FaultReason.radio_timeout, scenario.mac.state.queue.fault.reason);
        if (verified) {
            try std.testing.expect(scenario.mac.state.arm != arm);
            try std.testing.expectEqual(Phase.R, scenario.ideal.phase());
            try std.testing.expectEqual(@as(usize, 0), scenario.ideal.ledger().len);
        }
    }
}

test "reject releases an owned RX for settings, TX and sleep" {
    for ([_]Call{ .{ .setting = .{ .power = 7 } }, tx(&data, 11, false, 0), .sleep, .{ .receive = 12 } }) |call| {
        var scenario: Scenario = .{};
        try scenario.setup(.R);
        try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
        try std.testing.expectEqual(reference.Reply.ok, try scenario.dispatch(call, &.{
            at(.read, .{ .quiescent = false }), reason(.read, .rx_abort, 9),
            at(.stop, .stop_abort),
        }));
        var stops: usize = 0;
        for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| {
            if (action == .stop) stops += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), stops);
        switch (call) {
            .setting => try std.testing.expectEqual(@as(i8, 7), scenario.mac.state.settings().power),
            .tx => try std.testing.expectEqual(Phase.T, scenario.ideal.phase()),
            .sleep => try std.testing.expectEqual(Phase.I, scenario.ideal.phase()),
            .receive => try std.testing.expectEqual(@as(u8, 12), scenario.mac.channel),
            else => unreachable,
        }
    }
}

test "reject at the backoff deadline leaves the slot available for TX" {
    var scenario: Scenario = .{};
    try scenario.setup(.B);
    try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
    const slot = scenario.mac.state.timers[@backingInt(core.Timer.continuation)].target;
    try scenario.step(null, &.{
        at(.read, .{ .time = slot }), reason(.read, .rx_abort, 9),
        at(.stop, .stop_abort),
    });
    try std.testing.expectEqual(Phase.C, scenario.ideal.phase());
}

test "service handoff preserves a backoff slot consumed by its guard" {
    var scenario: Scenario = .{};
    try scenario.setup(.B);
    try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
    try scenario.step(.{ .setting = .{ .short = 2 } }, &.{});
    const slot = scenario.mac.state.timers[@backingInt(core.Timer.continuation)].target;
    try scenario.step(null, &.{
        reason(.read, .rx_abort, 9),
        at(.guard, .{ .time = slot }),
        reason(.guard, .rx_abort, 9),
        latch(.guard, .deadline),
        at(.stop, .stop_abort),
    });
    try scenario.step(null, &.{at(.read, .{ .time = slot +% 1 })});
    try std.testing.expectEqual(Phase.C, scenario.ideal.phase());
    try std.testing.expectEqual(@as(usize, 0), scenario.mac.software_busy_slots);
}

test "foreground settings handoff preserves a backoff slot consumed by its guard" {
    var scenario: Scenario = .{};
    try scenario.setup(.B);
    const slot = scenario.mac.state.timers[@backingInt(core.Timer.continuation)].target;
    try scenario.step(.{ .setting = .{ .short = 2 } }, &.{
        at(.guard, .{ .time = slot }),
        reason(.guard, .rx_abort, 9),
        latch(.guard, .deadline),
        at(.stop, .stop_abort),
    });
    try std.testing.expectEqual(@as(u16, 2), scenario.mac.filter.short);
    try scenario.step(null, &.{at(.read, .{ .time = slot +% 1 })});
    try std.testing.expectEqual(Phase.C, scenario.ideal.phase());
    try std.testing.expectEqual(@as(usize, 0), scenario.mac.software_busy_slots);
}

test "a backoff slot that falls due while its arm retires launches CCA without another RX" {
    for ([_]bool{ true, false }) |foreground| {
        var scenario: Scenario = .{};
        try scenario.setup(.B);
        const arm = scenario.mac.state.arm;
        const slot = scenario.mac.state.timers[@backingInt(core.Timer.continuation)].target;
        if (foreground) {
            try scenario.step(.{ .setting = .{ .short = 2 } }, &.{
                at(.stop, .stop_abort),
                at(.snapshot, .{ .time = slot }),
            });
            // Published at once. The next RX arm programs it.
            try std.testing.expectEqual(@as(u16, 2), scenario.mac.state.settings().filter.short);
        } else {
            try scenario.step(null, &.{
                at(.read, .{ .quiescent = false }), reason(.read, .rx_abort, 7),
                at(.stop, .stop_abort),             at(.snapshot, .{ .time = slot }),
            });
        }
        try std.testing.expectEqual(Phase.C, scenario.ideal.phase());
        try std.testing.expectEqual(arm + 1, scenario.mac.state.arm);
        for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| try std.testing.expect(action != .arm_rx);
        try std.testing.expectEqual(@as(usize, 0), scenario.mac.software_busy_slots);
    }
}

test "a frame that owns RX is charged once before the next slot is checked" {
    // Entropy 1 draws a later slot, 8 one that is due at once.
    for ([_]u32{ 1, 8 }) |entropy| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(tx(&data, 11, true, 3), &.{at(.mask, .{ .entropy = entropy })});
        if (scenario.ideal.phase() == .C) try scenario.step(null, &.{reason(.read, .tx_abort, 25)});
        const busy = scenario.mac.state.tx.?.csma;
        try std.testing.expectEqual(Phase.B, scenario.ideal.phase());
        try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd), latch(.read, .deadline) });
        try std.testing.expectEqual(@as(usize, 1), scenario.mac.software_busy_slots);
        try std.testing.expect(!std.meta.eql(busy, scenario.mac.state.tx.?.csma));
        const charged = scenario.mac.state.tx.?.csma;
        // The frame ends after the new slot, whose compare has not latched.
        const slot = scenario.mac.state.timers[@backingInt(core.Timer.continuation)].target;
        try scenario.step(null, &.{ packet(.read, &data, 11), latch(.read, .rx_end), at(.clear, .{ .time = slot }) });
        try std.testing.expectEqual(@as(usize, 1), scenario.mac.software_busy_slots);
        try std.testing.expectEqualDeep(charged, scenario.mac.state.tx.?.csma);
        try std.testing.expectEqual(Phase.C, scenario.ideal.phase());
        try std.testing.expectEqual(@as(usize, 1), scenario.ideal.ledger().len);
    }
}

test "a backoff slot that falls due after the check waits for its own service" {
    // At the earliest the compare latches before the new arm's stale clear,
    // which must leave it.
    var scenario: Scenario = .{};
    try scenario.setup(.B);
    const arm = scenario.mac.state.arm;
    const slot = scenario.mac.state.timers[@backingInt(core.Timer.continuation)].target;
    try scenario.step(null, &.{
        at(.read, .{ .quiescent = false }),  reason(.read, .rx_abort, 7),
        at(.stop, .stop_abort),              at(.after_stale_clear, .{ .time = slot - 1 }),
        at(.stale_clear, .{ .time = slot }), latch(.stale_clear, .deadline),
    });
    try std.testing.expect(scenario.mac.latched.deadline);
    try std.testing.expectEqual(Phase.B, scenario.ideal.phase());
    try std.testing.expectEqual(arm + 1, scenario.mac.state.arm);
    var starts: usize = 0;
    for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| starts += @intFromBool(action == .arm_rx);
    try std.testing.expectEqual(@as(usize, 1), starts);
    try scenario.step(null, &.{at(.stop, .stop_abort)});
    try std.testing.expectEqual(Phase.C, scenario.ideal.phase());
    var stops: usize = 0;
    var launches: usize = 0;
    for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| {
        stops += @intFromBool(action == .stop);
        launches += @intFromBool(action == .arm_tx);
        try std.testing.expect(action != .arm_rx);
    }
    try std.testing.expectEqual(@as(usize, 1), stops);
    try std.testing.expectEqual(@as(usize, 1), launches);
    try std.testing.expectEqual(@as(usize, 0), scenario.mac.software_busy_slots);
}

test "a backoff compare latched in the final STOP snapshot launches in the same dispatch" {
    var scenario: Scenario = .{};
    try scenario.setup(.B);
    const slot = scenario.mac.state.timers[@backingInt(core.Timer.continuation)].target;
    try scenario.step(.{ .setting = .{ .short = 2 } }, &.{
        at(.stop, .stop_abort),
        at(.snapshot, .{ .time = slot }),
        latch(.snapshot, .deadline),
    });
    try std.testing.expectEqual(Phase.C, scenario.ideal.phase());
    try std.testing.expect(!scenario.mac.latched.deadline);
    try scenario.step(null, &.{});
    try std.testing.expectEqual(Phase.C, scenario.ideal.phase());
}

test "reject releases an exhausted backoff waiting for frame ownership" {
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    try scenario.step(tx(&data, 11, true, 1), &.{});
    try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd), latch(.read, .deadline) });
    try scenario.step(null, &.{latch(.read, .deadline)});
    try std.testing.expectEqual(@as(usize, 2), scenario.mac.software_busy_slots);
    try scenario.step(null, &.{ reason(.read, .rx_abort, 9), at(.stop, .stop_abort) });
    const terminal = try scenario.dispatch(.{ .poll = .drain }, &.{});
    try std.testing.expectEqual(.channel_access_failure, terminal.event.?.tx_done.status);
    try std.testing.expectEqual(@as(usize, 2), scenario.mac.software_busy_slots);
}

test "settings deferred behind an owned RX take effect after reject" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    const arm = scenario.mac.state.arm;
    try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
    try scenario.step(.{ .setting = .{ .short = 2 } }, &.{});
    try std.testing.expectEqual(arm, scenario.mac.state.arm);
    try scenario.step(null, &.{ reason(.read, .rx_abort, 9), at(.stop, .stop_abort) });
    try std.testing.expect(scenario.mac.state.arm != arm);
    try scenario.step(null, &.{ packet(.read, &data, 11), latch(.read, .rx_end) });
    try std.testing.expectEqual(@as(usize, 0), scenario.ideal.ledger().len);
}

test "deferred settings apply when a quiet guard samples RX before its reject" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    const arm = scenario.mac.state.arm;
    try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
    try scenario.step(.{ .setting = .{ .short = 2 } }, &.{});
    try scenario.step(null, &.{
        reason(.read, .rx_abort, 9),
        at(.guard, .rx_sfd),
        latch(.guard, .rx_sfd),
        reason(.before_events, .rx_abort, 9),
        at(.stop, .stop_abort),
    });
    try std.testing.expect(scenario.mac.state.arm != arm);
    try std.testing.expectEqual(@as(u16, 2), scenario.mac.state.settings().filter.short);
    try std.testing.expectEqual(@as(u16, 2), scenario.mac.filter.short);
}

test "an expired response arm retires when its quiet guard consumes a reject" {
    var scenario: Scenario = .{};
    try start_response(&scenario);
    try scenario.step(.{ .receive = 11 }, &.{});
    const arm = scenario.mac.state.arm;
    const cutoff = scenario.mac.state.timers[@backingInt(core.Timer.continuation)].target;
    try scenario.step(null, &.{
        at(.read, .{ .time = cutoff }),
        latch(.read, .deadline),
        at(.guard, .rx_sfd),
        latch(.guard, .rx_sfd),
        reason(.before_events, .rx_abort, 9),
        at(.stop, .stop_abort),
    });
    try std.testing.expect(scenario.mac.state.arm != arm);
    try std.testing.expectEqual(.ordinary, scenario.mac.state.data.?.origin);
    try std.testing.expectEqual(@as(u8, 11), scenario.mac.channel);
}

test "an expired response arm retires when its last owned frame is rejected" {
    var scenario: Scenario = .{};
    try start_response(&scenario);
    try scenario.step(.{ .receive = 12 }, &.{});
    const arm = scenario.mac.state.arm;
    try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
    try scenario.step(null, &.{latch(.read, .deadline)});
    try std.testing.expectEqual(arm, scenario.mac.state.arm);
    try scenario.step(null, &.{ reason(.read, .rx_abort, 9), at(.stop, .stop_abort) });
    try std.testing.expect(scenario.mac.state.arm != arm);
    try std.testing.expect(scenario.mac.state.data.?.origin == .ordinary);
    try std.testing.expectEqual(@as(u8, 12), scenario.mac.state.data.?.channel);
}

test "restart does not credit a co-latched ACK to the next completed DMA" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    const arm = scenario.mac.state.arm;
    var next = requesting;
    next[2] +%= 1;
    try scenario.step(null, &.{
        at(.read, .{ .quiescent = false }),
        at(.read, .rx_sfd),
        latch(.read, .rx_sfd),
        packet(.read, &requesting, 11),
        latch(.read, .rx_end),
        at(.read, .own_ack),
        latch(.read, .our_ack),
        reason(.read, .rx_abort, 9),
        at(.read, .rx_sfd),
        latch(.read, .rx_sfd),
        packet(.read, &next, 11),
        latch(.read, .rx_end),
        at(.stop, .stop_abort),
    });
    try std.testing.expect(scenario.mac.state.arm != arm);
    try std.testing.expectEqual(@as(usize, 0), scenario.ideal.ledger().len);
    try std.testing.expect(scenario.mac.acks[0].done and !scenario.mac.acks[1].done);
    try std.testing.expectEqual(@as(?Radio.FaultReason, null), scenario.ideal.sticky.reason);
}

test "discarded restart END retires any outstanding ACK without credit" {
    for ([_]bool{ false, true }) |receiving| for ([_]u8{ 0, 16, 17, 18 }) |terminal| {
        var scenario: Scenario = .{};
        try scenario.setup(.R);
        const arm = scenario.mac.state.arm;
        var wrong_receiver = requesting;
        wrong_receiver[5] = 2;
        const overwritten = at(.read, .{ .rx_end = .{ .bytes = &requesting, .rx_dma_bytes = &wrong_receiver } });
        const overrun: []const Input = if (receiving) &.{at(.read, .rx_sfd)} else &.{};
        const ack_terminal: []const Input = if (terminal == 0)
            &.{ at(.status, .own_ack), latch(.status, .our_ack) }
        else
            &.{reason(.snapshot, .rx_abort, terminal)};
        var script: [7]Input = undefined;
        script[0..4].* = .{
            at(.read, .{ .quiescent = false }),
            if (receiving) packet(.read, &requesting, 11) else overwritten,
            latch(.read, .rx_end),
            reason(.read, .rx_abort, 9),
        };
        @memcpy(script[4..][0..overrun.len], overrun);
        @memcpy(script[4 + overrun.len ..][0..ack_terminal.len], ack_terminal);
        try scenario.step(null, script[0 .. 4 + overrun.len + ack_terminal.len]);
        try std.testing.expect(scenario.mac.state.arm != arm);
        try std.testing.expectEqual(@as(usize, 1), scenario.mac.ack_count);
        try std.testing.expectEqual(@as(usize, 0), scenario.ideal.ledger().len);
        try std.testing.expectEqual(@as(?Radio.FaultReason, null), scenario.ideal.sticky.reason);
    };
}

test "interleave/busy data rejects retain the hardware ACK retirement path" {
    const Terminal = enum { rx_end, ack_done, both };
    for ([_]Phase{ .R, .B }) |phase| for (1..10) |code| for (std.enums.values(Terminal)) |terminal| {
        // RX_RESTART with only RX_END is the delivering row of the co-latch table.
        if (code == 9 and terminal == .rx_end) continue;
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        const completion: []const Input = switch (terminal) {
            .rx_end => &.{latch(.read, .rx_end)},
            .ack_done => &.{ at(.read, .own_ack), latch(.read, .our_ack) },
            .both => &.{ latch(.read, .rx_end), at(.read, .own_ack), latch(.read, .our_ack) },
        };
        var script: [7]Input = undefined;
        script[0] = at(.read, .{ .quiescent = false });
        script[1] = packet(.read, &requesting, 11);
        @memcpy(script[2..][0..completion.len], completion);
        script[2 + completion.len ..][0..2].* = .{
            reason(.read, .rx_abort, @intCast(code)), reason(.snapshot, .rx_abort, 17),
        };
        try std.testing.expectEqual(reference.Reply.ok, try scenario.dispatch(.sleep, script[0 .. 4 + completion.len]));
        try std.testing.expectEqual(@as(?Radio.FaultReason, null), scenario.mac.state.queue.fault.reason);
        for (scenario.ideal.ledger()) |result|
            try std.testing.expect(result.event != .rx and result.event != .rx_error);
    };
}

test "interleave/C6 STOP retires an enhanced ACK wait before software notifies the MAC" {
    const probe = [_]u8{ 0x61, 0xa8, 0x8e, 0x34, 0x12, 1, 0, 3, 0, 'P', 'R' };
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
    try scenario.step(.sleep, &.{ packet(.stop, &probe, 11), latch(.stop, .rx_end), reason(.snapshot, .rx_abort, 17) });

    try std.testing.expectEqual(@as(?Radio.FaultReason, null), scenario.mac.state.queue.fault.reason);
    try std.testing.expectEqual(@as(usize, 0), scenario.mac.ack_count);
    const received = (try scenario.dispatch(.{ .poll = .drain }, &.{})).event.?.rx;
    try std.testing.expectEqualSlices(u8, &probe, received.bytes);
    try std.testing.expect(!received.ack_sent and !received.acked_with_frame_pending);
    try std.testing.expectEqual(@as(?Radio.Event, null), (try scenario.dispatch(.{ .poll = .drain }, &.{})).event);
    try scenario.step(.{ .receive = 11 }, &.{});
}

test "interleave/own-ACK aborts require RX_DONE even in the final snapshot" {
    for ([_]Phase{ .R, .B }) |phase| for ([_]u8{ 16, 17, 18, 19 }) |code| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try std.testing.expectEqual(reference.Reply{ .failure = error.Aborted }, try scenario.dispatch(.sleep, &.{
            reason(.snapshot, .rx_abort, code),
        }));
        try std.testing.expectEqual(Radio.FaultReason.producer_revocation, scenario.mac.state.queue.fault.reason);
    };
}

test "interleave/a successor SFD prevents TX_ACK_STOP from attributing RX DMA to the old frame" {
    for ([_]Phase{ .R, .B }) |phase| for ([_]bool{ false, true }) |final| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
        const script: []const Input = if (final) &.{
            packet(.status, &requesting, 11), latch(.status, .rx_end),
            latch(.status, .rx_sfd),          reason(.snapshot, .rx_abort, 17),
        } else &.{
            at(.read, .{ .quiescent = false }),
            at(.read, .{ .rx_end = .{ .bytes = &requesting, .rx_dma_bytes = &.{} } }),
            latch(.read, .rx_sfd),
            latch(.read, .rx_end),
        };
        try std.testing.expectEqual(reference.Reply{ .failure = error.Aborted }, try scenario.dispatch(.sleep, script));
        try std.testing.expectEqual(Radio.FaultReason.radio_timeout, scenario.mac.state.queue.fault.reason);
        try std.testing.expectEqual(Radio.RxError.aborted, scenario.ideal.ledger()[0].event.rx_error);
        for (scenario.ideal.ledger()) |result| try std.testing.expect(result.event != .rx);
    };
}

const H2_Startup = struct {
    const Register = extern struct {
        const Fields = packed struct(u32) { M4_MODE: u2, reserved: u30 };
        raw: u32 = 0x1237, // Reset REE2 in the low two bits. Keep unrelated bits.

        pub fn read(self: *Register) Fields {
            return @bitCast(self.raw);
        }

        pub fn write(self: *Register, fields: Fields) void {
            self.raw = @bitCast(fields);
        }
    };
    const Step = enum { clocks_on, clocks_off, modem_reset, calibrate, version, wake, baseband, reset, rssi, close };

    TEE: struct {
        M3_MODE_CTRL: Register = .{},
        M4_MODE_CTRL: Register = .{},
        M5_MODE_CTRL: Register = .{},
    } = .{},
    steps: [24]Step = undefined,
    len: usize = 0,
    fail_calibration: bool = false,
    route_occupied: bool = false,
    occupy_on_calibration: bool = false,

    pub fn peripherals(self: *H2_Startup) *H2_Startup {
        return self;
    }

    fn record(self: *H2_Startup, step: Step) void {
        self.steps[self.len] = step;
        self.len += 1;
    }

    pub fn set_clocks(self: *H2_Startup, enabled: bool) void {
        self.record(if (enabled) .clocks_on else .clocks_off);
    }

    pub fn reset_modem(self: *H2_Startup) void {
        self.record(.modem_reset);
    }

    pub fn calibrate(self: *H2_Startup) error{HardwareFault}!void {
        self.record(.calibrate);
        if (self.fail_calibration) return error.HardwareFault;
        if (self.occupy_on_calibration) self.route_occupied = true;
    }

    pub fn print_version(self: *H2_Startup) void {
        self.record(.version);
    }

    pub fn wake(self: *H2_Startup) void {
        self.record(.wake);
    }

    pub fn init_baseband(self: *H2_Startup) void {
        self.record(.baseband);
    }

    pub fn reset_mac(self: *H2_Startup) void {
        self.record(.reset);
    }

    pub fn rssi_compensation(self: *H2_Startup) i8 {
        self.record(.rssi);
        return 3;
    }

    pub fn close_rf(self: *H2_Startup) void {
        self.record(.close);
    }
};

const H2_Endpoint = struct {
    const Adapter = lifecycle.Adapter(H2_Endpoint, struct {
        pub const RfBinding = rf_binding.Binding(true, *H2_Startup, void);
        const CriticalSection = struct {
            pub fn leave(_: @This()) void {}
        };

        pub fn mask() CriticalSection {
            return .{};
        }

        pub fn route_busy(self: *H2_Endpoint) bool {
            return self.hardware.route_occupied;
        }

        pub fn routed(self: *H2_Endpoint) bool {
            return self.executor.producer != .D;
        }

        pub fn rf_hardware(self: *H2_Endpoint) RfBinding.Hardware {
            return &self.hardware;
        }

        pub fn rf_started(self: *H2_Endpoint, offset: i8) void {
            self.rssi_offset = offset;
            self.tracker = true;
        }

        pub fn configure_mac(self: *H2_Endpoint) void {
            self.configures += 1;
        }

        pub fn rf_stopping(self: *H2_Endpoint) void {
            self.tracker = false;
        }
    });

    state: core.State = .{},
    executor: fixture.Mac = .{},
    rf: Adapter.Rf = .{},
    hardware: H2_Startup = .{},
    tracker: bool = false,
    rssi_offset: i8 = 0,
    configures: usize = 0,

    fn setup(self: *H2_Endpoint) !void {
        self.executor.modem_dma_mode = &self.hardware.TEE.M4_MODE_CTRL.raw;
        try self.call(.{ .init = true });
    }

    fn call(self: *H2_Endpoint, input: core.Call) !void {
        self.executor.trace_len = 0;
        var event: ?Radio.Event = null;
        try std.testing.expectEqual(.ok, self.state.dispatch(&self.executor, &input, &event));
        try self.executor.validate_registers();
    }
};

test "H2 cold and warm enable grant M4 before the first RX and TX DMA installs" {
    var endpoint: H2_Endpoint = .{};
    try endpoint.setup();
    const hardware = &endpoint.hardware;
    try H2_Endpoint.Adapter.enable(&endpoint);
    try endpoint.call(.{ .receive = 11 });
    try std.testing.expect(endpoint.executor.bindings.rx != null);
    try std.testing.expectEqual(@as(i8, 3), endpoint.rssi_offset);
    try std.testing.expectEqual(@as(u32, 0x1234), hardware.TEE.M4_MODE_CTRL.raw);
    try H2_Endpoint.Adapter.enable(&endpoint);
    try std.testing.expectEqual(@as(usize, 1), endpoint.configures);
    try H2_Endpoint.Adapter.disable(&endpoint);
    try std.testing.expectEqual(@as(u32, 0x1237), hardware.TEE.M4_MODE_CTRL.raw);
    try std.testing.expect(!endpoint.tracker and !endpoint.rf.enabled);

    try H2_Endpoint.Adapter.enable(&endpoint);
    const len = try endpoint.state.copy_tx(&data);
    try endpoint.call(.{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } });
    try std.testing.expect(endpoint.executor.bindings.tx);
    try H2_Endpoint.Adapter.disable(&endpoint);
    try std.testing.expectEqual(@as(u32, 0x1237), hardware.TEE.M4_MODE_CTRL.raw);
    try std.testing.expectEqualSlices(H2_Startup.Step, &.{
        .clocks_on, .modem_reset, .calibrate, .version, .baseband, .reset, .rssi,       .close, .clocks_off,
        .clocks_on, .wake,        .baseband,  .reset,   .rssi,     .close, .clocks_off,
    }, hardware.steps[0..hardware.len]);
}

test "H2 calibration failure aborts enable and releases DMA access and clocks" {
    var endpoint: H2_Endpoint = .{};
    try endpoint.setup();
    const hardware = &endpoint.hardware;
    hardware.fail_calibration = true;
    try std.testing.expectError(error.HardwareFault, H2_Endpoint.Adapter.enable(&endpoint));
    try std.testing.expectEqual(.D, endpoint.state.phase);
    try std.testing.expectEqual(.D, endpoint.executor.producer);
    try std.testing.expectEqual(@as(usize, 0), endpoint.configures);
    try std.testing.expectEqual(@as(u32, 0x1237), hardware.TEE.M4_MODE_CTRL.raw);
    try std.testing.expectEqualSlices(H2_Startup.Step, &.{ .clocks_on, .modem_reset, .calibrate, .clocks_off }, hardware.steps[0..hardware.len]);
    try std.testing.expect(!endpoint.rf.lease.calibrated and !endpoint.rf.enabled);
}

test "H2 checked adapter rejects occupied IRQ routes before acquisition" {
    for ([_]bool{ false, true }) |during_calibration| {
        var endpoint: H2_Endpoint = .{};
        try std.testing.expectError(error.InvalidState, H2_Endpoint.Adapter.enable(&endpoint));
        try endpoint.setup();
        endpoint.hardware.route_occupied = !during_calibration;
        endpoint.hardware.occupy_on_calibration = during_calibration;
        try std.testing.expectError(error.Busy, H2_Endpoint.Adapter.enable(&endpoint));
        try std.testing.expectEqual(.D, endpoint.state.phase);
        try std.testing.expectEqual(.D, endpoint.executor.producer);
        try std.testing.expectEqual(@as(usize, 0), endpoint.configures);
        try std.testing.expectEqual(@as(u32, 0x1237), endpoint.hardware.TEE.M4_MODE_CTRL.raw);
        try std.testing.expect(!endpoint.tracker and !endpoint.rf.enabled);
        try std.testing.expectEqual(during_calibration, endpoint.hardware.len != 0);
    }
}

test "precedence/own_ack_stop_verified keeps flags if STOP readback fails later" {
    var scenario: Scenario = .{};
    try scenario.setup(.A);
    try scenario.step(.disable, &.{
        at(.status, .own_ack),                  latch(.status, .our_ack),                at(.status, .{ .quiescent = false }),
        at(.stop, .{ .stop_verified = false }), at(.stop, .{ .reset_verified = false }),
    });
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
}

test "interleave/air_oracle_requires_a_terminal_cause_and_preserves_earned_ack" {
    var scenario: Scenario = .{};
    try scenario.setup(.T);
    try scenario.step(null, &.{ at(.read, .tx_sfd), latch(.read, .tx_sfd) });
    try scenario.step(null, &.{at(.read, .{ .time = 400 })});
    try scenario.step(null, &.{
        at(.read, .tx_end),                      latch(.read, .tx_end), peer(.read, &ack, 11), latch(.read, .peer_ack),
        at(.read, .{ .fault = .clock_stalled }),
    });
}

test "CSMA admission launches an already-due slot without arming listening RX" {
    for ([_]u32{ 8, 1 }, [_]Phase{ .C, .B }) |entropy, expected| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(tx(&data, 11, true, 1), &.{at(.mask, .{ .entropy = entropy })});
        try std.testing.expectEqual(expected, scenario.ideal.phase());
        for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| {
            if (expected == .C) {
                try std.testing.expect(action != .arm_rx and action != .stop);
            } else {
                try std.testing.expect(action != .arm_tx);
            }
        }
        if (expected == .B) {
            try scenario.step(null, &.{latch(.read, .deadline)});
            try std.testing.expectEqual(.C, scenario.ideal.phase());
        }
    }
}

test "CSMA charges both software busy slots during one owned RX frame" {
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    try scenario.step(tx(&data, 11, true, 1), &.{});
    try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd), latch(.read, .deadline) });
    try std.testing.expectEqual(@as(usize, 1), scenario.mac.software_busy_slots);
    try scenario.step(null, &.{latch(.read, .deadline)});
    try std.testing.expectEqual(@as(usize, 2), scenario.mac.software_busy_slots);
    try scenario.step(null, &.{ packet(.read, &data, 11), latch(.read, .rx_end) });
    const frame = try scenario.dispatch(.{ .poll = .drain }, &.{});
    try std.testing.expect(frame.event.? == .rx);
    const terminal = try scenario.dispatch(.{ .poll = .drain }, &.{});
    try std.testing.expectEqual(.channel_access_failure, terminal.event.?.tx_done.status);
    try std.testing.expectEqual(@as(usize, 2), scenario.mac.software_busy_slots);
}

test "interleave/CSMA busy slots exhaust independently of a sender ACK retry" {
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    var request = tx(&requesting, 11, true, 2);
    request.tx.max_frame_retries = 1;
    try scenario.step(request, &.{});
    try scenario.step(null, &.{latch(.read, .deadline)});
    try scenario.step(null, &.{reason(.read, .tx_abort, 25)});
    try scenario.step(null, &.{latch(.read, .deadline)});
    try scenario.step(null, &.{ at(.read, .tx_end), latch(.read, .tx_end), reason(.read, .tx_abort, 16) });
    for (0..3) |_| {
        try scenario.step(null, &.{latch(.read, .deadline)});
        try scenario.step(null, &.{reason(.read, .tx_abort, 25)});
    }
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
}

test "interleave/unverified STOP rejects END without completed DMA" {
    var rx: Scenario = .{};
    try rx.setup(.R);
    try rx.step(.disable, &.{
        at(.status, .{ .stop_verified = false }), at(.status, .{ .reset_verified = false }),
        latch(.status, .rx_end),
    });

    var sender: Scenario = .{};
    try sender.setup(.W);
    try sender.step(.disable, &.{
        at(.status, .{ .stop_verified = false }), at(.status, .{ .reset_verified = false }),
        latch(.status, .peer_ack),
    });
}

test "interleave/missing TX SFD remains legal through full chained transmission" {
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    var maximum: [Radio.max_frame_len]u8 = @splat(0xff);
    maximum[0..data.len].* = data;
    try scenario.step(tx(&maximum, 11, true, 0), &.{});
    try scenario.step(null, &.{ at(.read, .{ .time = 2000 }), at(.read, .tx_sfd) });
    try scenario.step(null, &.{ at(.read, .{ .time = 4512 }), at(.read, .tx_end), latch(.read, .tx_end) });
}

test "interleave/guard-to-STOP distinguishes a committed frame from a late SFD" {
    for ([_]bool{ false, true }) |late| {
        var scenario: Scenario = .{};
        try scenario.setup(.R);
        const point: Point = if (late) .stop else .guard;
        try scenario.step(.{ .receive = 12 }, &.{ at(point, .rx_sfd), latch(point, .rx_sfd) });
    }
}

test "oracle rejects wrong call, lost start, reordered or duplicate FIFO, and unleased ACK" {
    var scenario: Scenario = .{};
    try scenario.setup(.W);
    try scenario.step(null, &.{ peer(.read, &ack, 11), latch(.read, .peer_ack) });
    try std.testing.expectError(error.CallTag, scenario.compare(.ok, .{ .failure = error.Busy }));

    const queue = &scenario.mac.state.queue;
    queue.len -= 1;
    try std.testing.expectError(error.FifoLength, scenario.compare(.ok, .ok));
    queue.len += 1;
    std.mem.swap(@TypeOf(queue.fifo[0]), &queue.fifo[queue.index(0)], &queue.fifo[queue.index(1)]);
    try std.testing.expectError(error.FifoOrder, scenario.compare(.ok, .ok));
    std.mem.swap(@TypeOf(queue.fifo[0]), &queue.fifo[queue.index(0)], &queue.fifo[queue.index(1)]);
    queue.len += 1;
    queue.fifo[queue.index(2)] = queue.fifo[queue.index(1)];
    try std.testing.expectError(error.FifoLength, scenario.compare(.ok, .ok));
    queue.len -= 1;

    scenario.mac.ack_count += 1;
    try std.testing.expectError(error.AckCount, scenario.compare(.ok, .ok));
    scenario.mac.ack_count -= 1;
    scenario.mac.waiting_for_retirement = true;
    scenario.mac.apply(&scenario.mac.state, &.{.{ .install_rx_dma = 0 }});
    try std.testing.expectError(error.PrematureReuse, scenario.mac.validate_registers());
}

test "interleave/co-latched legacy ACK reports only the Pending bit that was sent" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(null, &.{
        packet(.read, &data_request, 11), latch(.read, .rx_end),
        at(.read, .own_ack),              latch(.read, .our_ack),
    });
    try scenario.step(.{ .poll = .drain }, &.{});
}

test "interleave/each vendor abort reason through each entry point" {
    // ESP-IDF v6.1.1 ieee802154_common_ll.h RX and TX abort enums.
    const rx_codes = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 16, 17, 18, 19, 24, 25, 26, 255 };
    const tx_codes = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 16, 17, 18, 19, 24, 25, 255 };
    for (std.enums.values(Phase)) |phase| for (std.enums.values(Entry)) |entry| {
        for (entry_calls(entry)) |call| {
            for ([_]Latch{ .rx_abort, .tx_abort }) |bit| {
                const codes: []const u8 = if (bit == .rx_abort) &rx_codes else &tx_codes;
                for (codes) |code| {
                    var scenario: Scenario = .{};
                    try scenario.setup(phase);
                    scenario.step(call, &.{reason(.mask, bit, code)}) catch |err| {
                        std.debug.print("abort sweep {s}/{s}/{s}/{d}\n", .{
                            @tagName(phase), @tagName(entry), @tagName(bit), code,
                        });
                        return err;
                    };
                }
            }
        }
    };
}

test "interleave/foreground seals settle each producer's final boundary" {
    for ([_]Call{ .sleep, .disable, .deinit }) |call| for ([_]Phase{ .R, .B, .A, .C, .T, .W, .M }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        if (phase == .W and call == .deinit) try scenario.step(.{ .poll = .drain }, &.{});
        const script: []const Input = switch (phase) {
            .R, .B => &.{
                packet(.status, &requesting, 11),  latch(.status, .rx_end),
                at(.status, .own_ack),             latch(.status, .our_ack),
                latch(.after_snapshot, .rx_abort),
            },
            .A => &.{ at(.status, .own_ack), latch(.status, .our_ack) },
            .C, .T => &.{
                at(.status, .tx_sfd),    latch(.status, .tx_sfd),   at(.status, .tx_end),              latch(.status, .tx_end),
                peer(.status, &ack, 11), latch(.status, .peer_ack), latch(.after_snapshot, .tx_abort),
            },
            .W => &.{ peer(.status, &ack, 11), latch(.status, .peer_ack), latch(.after_snapshot, .tx_abort) },
            .M => &.{
                at(.status, .{ .measurement = .{ .peak = -19, .clear = true } }), latch(.status, .ed_end),
                latch(.after_snapshot, .rx_abort),
            },
            else => unreachable,
        };
        try scenario.step(call, script);
    };
}

fn retired_latch(point: Point, arm: u32, bit: Latch, code: u8) Input {
    return at(point, .{ .visible = .{ .latch = bit, .arm = arm, .reason = code } });
}

test "retirement keeps sent for finished TX without a requested ACK" {
    for ([_]bool{ false, true }) |chained| for ([_]bool{ false, true }) |requests_ack| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(tx(if (requests_ack) &requesting else &data, 11, chained, 0), &.{});
        try scenario.step(.disable, &.{
            at(.status, .{ .stop_verified = false }), at(.status, .tx_end), latch(.snapshot, .tx_end),
        });
        const results = scenario.ideal.ledger();
        try std.testing.expectEqual(@as(usize, 2), results.len);
        try std.testing.expectEqual(@as(?u64, null), results[0].event.tx_started.timestamp_us);
        try std.testing.expectEqual(if (requests_ack) Radio.TxStatus.no_ack else .sent, results[1].event.tx_done.status);
        try std.testing.expectEqual(Radio.FaultReason.radio_timeout, scenario.ideal.sticky.reason.?);
    };
}

test "RX publishes with the one-shot policy and settings pinned by its arm" {
    const Path = enum { direct, ack, stop, fault };
    for (std.enums.values(Path)) |path| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
        try scenario.step(.{ .receive = 11 }, &.{});
        try scenario.step(null, &.{at(.read, .rx_sfd)});
        try scenario.step(.{ .setting = .{ .idle = true } }, &.{});
        try scenario.step(.{ .setting = .{ .short = 2 } }, &.{});
        switch (path) {
            .direct => try scenario.step(null, &.{ packet(.read, &data, 11), latch(.read, .rx_end) }),
            .ack => {
                try scenario.step(null, &.{ packet(.read, &requesting, 11), latch(.read, .rx_end) });
                try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
            },
            .stop, .fault => try scenario.step(.sleep, &.{
                at(.status, .{ .stop_verified = path == .stop }), packet(.status, &data, 11), latch(.snapshot, .rx_end),
            }),
        }
        try std.testing.expectEqual(@as(usize, 1), scenario.ideal.ledger().len);
        try std.testing.expectEqualSlices(u8, if (path == .ack) &requesting else &data, scenario.ideal.ledger()[0].event.rx.bytes);
        try std.testing.expect(scenario.mac.state.explicit == null);
        if (scenario.mac.state.data) |arm| try std.testing.expect(arm.request == null);
    }
}

test "retirement keeps current evidence and reasons separate from retired producers" {
    for ([_]bool{ false, true }) |verified| {
        for ([_]Phase{ .R, .B, .C, .T, .W, .M }) |phase| {
            var scenario: Scenario = .{};
            try scenario.setup(phase);
            switch (phase) {
                .R, .B => for ([_]bool{ false, true }) |own_ack| {
                    var receive = scenario;
                    const former = receive.ideal.arm -% 1;
                    const older = former -% 1;
                    if (own_ack) {
                        try receive.step(.disable, &.{
                            at(.status, .{ .stop_verified = verified }),
                            packet(.status, &requesting, 11),
                            at(.status, .own_ack),
                            latch(.snapshot, .rx_end),
                            latch(.snapshot, .our_ack),
                            reason(.snapshot, .rx_abort, 1),
                            retired_latch(.snapshot, former, .rx_abort, 18),
                            retired_latch(.snapshot, older, .rx_abort, 3),
                        });
                    } else try receive.step(.disable, &.{
                        at(.status, .{ .stop_verified = verified }),    packet(.status, &data, 11),
                        latch(.snapshot, .rx_end),                      retired_latch(.snapshot, former, .rx_abort, 3),
                        retired_latch(.snapshot, older, .tx_abort, 25),
                    });
                },
                .C, .T => try scenario.step(.disable, &.{
                    at(.status, .{ .stop_verified = verified }), at(.status, .tx_end),        peer(.status, &ack, 11),
                    latch(.snapshot, .tx_end),                   latch(.snapshot, .peer_ack), reason(.snapshot, .tx_abort, 17),
                    retired_latch(.snapshot, 0, .tx_abort, 25),
                }),
                .W => try scenario.step(.disable, &.{
                    at(.status, .{ .stop_verified = verified }), peer(.status, &ack, 11),
                    latch(.snapshot, .peer_ack),                 reason(.snapshot, .tx_abort, 16),
                    retired_latch(.snapshot, 0, .tx_abort, 7),
                }),
                .M => try scenario.step(.disable, &.{
                    at(.status, .{ .stop_verified = verified }),
                    at(.status, .{ .measurement = .{ .peak = -37, .clear = true } }),
                    latch(.snapshot, .ed_end),
                    reason(.snapshot, .rx_abort, 25),
                    retired_latch(.snapshot, 0, .rx_abort, 24),
                }),
                else => unreachable,
            }
        }
    }
}

test "standalone CCA and drained incoming ACK use their own STOP orders" {
    for ([_]bool{ false, true }) |verified| for ([_]Call{ .sleep, .disable, .deinit }) |call| {
        var cca: Scenario = .{};
        try cca.setup(.I);
        try cca.step(.cca, &.{});
        try cca.step(call, &.{
            at(.status, .{ .stop_verified = verified }),
            at(.status, .{ .measurement = .{ .peak = -20, .clear = true } }),
            latch(.snapshot, .ed_end),
            retired_latch(.snapshot, 0, .rx_abort, 24),
            retired_latch(.after_snapshot, 0, .ed_end, 0),
        });

        var receive: Scenario = .{};
        try receive.setup(.A);
        try receive.step(call, &.{
            at(.status, .own_ack),                     at(.status, .{ .quiescent = false }),
            latch(.snapshot, .our_ack),                retired_latch(.snapshot, 0, .rx_abort, 18),
            at(.stop, .{ .stop_verified = verified }), retired_latch(.after_snapshot, 0, .our_ack, 0),
        });
    };
}

test "blocking wrappers return the model's completed operation after late evidence" {
    const Wrapper = enum { rx, tx, scan, cca };
    for (std.enums.values(Wrapper)) |kind| for ([_]Point{
        .mask, .read, .after_read, .clear, .after_clear, .decision, .commit, .unmask,
    }) |point| {
        var scenario: Scenario = .{};
        try scenario.setup(if (kind == .rx) .R else .I);
        var model = scenario.ideal;
        const submission: ?Call = switch (kind) {
            .rx => null,
            .tx => tx(&data, 11, false, 0),
            .scan => .{ .scan = .{ .channel = 11, .duration = 500 } },
            .cca => .cca,
        };
        if (submission) |call| {
            try std.testing.expectEqual(.ok, try model.dispatch(call, &.{at(.mask, .{ .time = 200 })}));
        }
        const scripts = [_][]const Input{
            &.{ packet(point, &data, 11), latch(point, .rx_end) },
            &.{ at(point, .tx_end), latch(point, .tx_end) },
            &.{ at(point, .{ .measurement = .{ .peak = -31, .clear = false } }), latch(point, .ed_end) },
        };
        const script = switch (kind) {
            .rx => scripts[0],
            .tx => scripts[1],
            .scan, .cca => scripts[2],
        };
        model.now = if (kind == .rx) 100 else 200;
        var expected: ?Radio.Event = null;
        for (0..3) |poll_index| {
            const clock = [_]Input{at(.mask, .{ .time = model.now + 100 })};
            _ = try model.dispatch(.now_us, &clock);
            const sampled = (try model.dispatch(.{ .poll = .preserve_fault }, if (poll_index == 0) script else &.{})).event;
            if (sampled) |event| {
                if (event == .tx_started) continue;
                expected = event;
                break;
            }
        }
        const result = expected orelse return error.MissingModelWrapperResult;
        var adapter = Blocking{ .case = &scenario, .first_poll = script };
        const radio = Radio{ .ptr = &adapter, .vtable = &Blocking.vtable };
        switch (kind) {
            .rx => {
                // Receive waits with the armed channel. The first wait sample
                // checks its original budget before polling.
                try std.testing.expectEqualDeep(result.rx, try radio.receive_blocking(500, null));
            },
            .tx => try std.testing.expectEqualDeep(result.tx_done, try radio.transmit_blocking(&submission.?.tx, 500, null)),
            .scan => try std.testing.expectEqual(result.energy_scan_done, try radio.energy_scan_blocking(11, 500, 500, null)),
            .cca => try std.testing.expectEqual(try result.cca_done, try radio.cca_blocking(500, null)),
        }
        if (adapter.failure) |err| return err;
    };
}

test "physical and stale latch orders at the final guard and DMA launch" {
    for ([_]Call{ .{ .receive = 12 }, tx(&data, 11, false, 0), .cca, .{ .scan = .{ .channel = 12, .duration = 500 } } }) |call| {
        for ([_]bool{ false, true }) |own_ack| {
            var scenario: Scenario = .{};
            try scenario.setup(.R);
            if (own_ack) {
                try scenario.step(call, &.{
                    packet(.guard, &requesting, 11),         latch(.guard, .rx_end),
                    at(.guard, .own_ack),                    latch(.guard, .our_ack),
                    retired_latch(.guard, 0, .rx_abort, 18),
                });
            } else try scenario.step(call, &.{
                packet(.guard, &data, 11),              latch(.guard, .rx_end),
                retired_latch(.guard, 0, .rx_abort, 3),
            });
        }
    }
    var rx: Scenario = .{};
    try rx.setup(.I);
    try rx.step(.{ .receive = 11 }, &.{
        retired_latch(.reserve, 0xffffffff, .rx_abort, 3),
        retired_latch(.dma, 0xffffffff, .tx_abort, 25),
        at(.arm, .{ .time = 400 }),
        packet(.arm, &data, 11),
        latch(.arm, .rx_end),
    });
    try rx.step(null, &.{});

    for ([_]bool{ false, true }) |chained| {
        var sender: Scenario = .{};
        try sender.setup(.I);
        try sender.step(tx(&requesting, 11, chained, 0), &.{
            retired_latch(.dma, 0xffffffff, .tx_abort, 25),
            at(.arm, .{ .time = 450 }),
            at(.arm, .tx_end),
            latch(.arm, .tx_end),
        });
        try sender.step(null, &.{ peer(.read, &ack, 11), latch(.read, .peer_ack) });
    }
}

test "fixture refuses final snapshot until the STOP status wait has returned" {
    var fixture_mac: fixture.Mac = .{};
    fixture_mac.apply(&fixture_mac.state, &.{.{ .stop = .{ .producer = .tx } }});
    const early = fixture_mac.read(&fixture_mac.state, .final);
    try std.testing.expectEqual(Radio.FaultReason.producer_revocation, early.failure.?);
    try std.testing.expectError(error.ReadDuringStop, fixture_mac.validate_registers());
}

test "peer SFD survives W1C in software without holding the level IRQ" {
    for ([_]Phase{ .C, .T }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(null, &.{
            at(.read, .{ .time = 500 }),         latch(.read, .peer_sfd),
            retired_latch(.read, 0, .rx_sfd, 0),
        });
        try std.testing.expect(!scenario.mac.latched.rx_sfd);
        var w1c = false;
        for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| {
            if (action == .clear and action.clear.contains(.rx_sfd)) w1c = true;
        }
        try std.testing.expect(w1c);
        try scenario.step(null, &.{
            at(.read, .{ .time = 750 }), at(.read, .tx_end),      latch(.read, .tx_end),
            peer(.read, &ack, 11),       latch(.read, .peer_ack),
        });
        try std.testing.expectEqual(@as(?u64, 500), scenario.ideal.ledger()[1].event.tx_done.ack.?.timestamp_us);
    }
}

test "the obligation comparison rejects wrong commands and reversed order" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(.{ .receive = 12 }, &.{
        retired_latch(.snapshot, 0, .rx_abort, 3),
    });
    const trace = scenario.mac.trace[0..scenario.mac.trace_len];
    var stop: ?usize = null;
    var fence: ?usize = null;
    for (trace, 0..) |action, index| {
        if (action == .stop) stop = index;
        if (action == .fence) fence = index;
    }
    const command = stop orelse return error.MissingStop;
    const barrier = fence orelse return error.MissingFence;
    trace[command] = .{ .stop = .tx };
    try std.testing.expectError(error.ObligationOrder, scenario.compare_actions(false));
    trace[command] = .{ .stop = .rx };
    std.mem.swap(reference.Obligation, &trace[command + 1], &trace[command + 2]);
    try std.testing.expectError(error.ObligationOrder, scenario.compare_actions(false));
    std.mem.swap(reference.Obligation, &trace[command + 1], &trace[command + 2]);
    std.mem.swap(reference.Obligation, &trace[barrier - 1], &trace[barrier]);
    try std.testing.expectError(error.ObligationOrder, scenario.compare_actions(false));
}

test "a completed immediate ACK retires its arm from every read and foreground call" {
    const calls = [_]Call{
        .sleep,                  .disable,                                         .deinit, .{ .receive = 12 }, .{ .setting = .{ .power = 7 } },
        tx(&data, 13, false, 0), .{ .scan = .{ .channel = 14, .duration = 600 } }, .cca,
    };
    for (calls) |call| for ([_]Point{ .read, .decision, .guard }) |point| for ([_]bool{ false, true }) |verified| {
        var scenario: Scenario = .{};
        try scenario.setup(if (point == .guard) .R else .A);
        var script: [7]Input = undefined;
        var len: usize = 0;
        if (point == .guard) {
            script[0..2].* = .{ packet(point, &requesting, 11), latch(point, .rx_end) };
            len = 2;
        }
        script[len..][0..5].* = .{
            at(point, .own_ack),                         latch(point, .our_ack),
            at(point, .{ .quiescent = false }),          at(.stop, .stop_abort),
            at(.status, .{ .stop_verified = verified }),
        };
        try scenario.step(call, script[0 .. len + 5]);
        var ack_stop = false;
        for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| if (action == .stop) {
            try std.testing.expectEqual(.own_ack, action.stop);
            ack_stop = true;
            break;
        };
        try std.testing.expect(ack_stop);
        try std.testing.expect(scenario.ideal.ledger()[0].event.rx.ack_sent);
        try std.testing.expectEqual(if (verified) null else @as(?Radio.FaultReason, .radio_timeout), scenario.ideal.sticky.reason);
    };
}

test "C6 interop trace retires RX with RX_STOP after ACK_TX_DONE" {
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
    try scenario.step(null, &.{ packet(.read, &requesting, 11), latch(.read, .rx_end) });
    for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| {
        if (action == .pending) break;
    } else return error.MissingLegacyPendingWrite;

    try scenario.step(null, &.{
        at(.read, .{ .quiescent = false }), at(.read, .own_ack), latch(.read, .our_ack),
        at(.stop, .stop_abort),
    });
    try std.testing.expectEqual(@as(u8, 1), scenario.mac.rx_reason);
    try std.testing.expectEqual(@as(?Radio.FaultReason, null), scenario.mac.state.queue.fault.reason);
    try std.testing.expectEqual(@as(usize, 1), scenario.ideal.ledger().len);
    try std.testing.expect(scenario.ideal.ledger()[0].event.rx.ack_sent);
}

test "our ACK retires with either commanded STOP reason" {
    for ([_]u8{ 1, 17 }) |code| for ([_]?u8{ null, 16, 18 }) |loss| {
        var scenario: Scenario = .{};
        try scenario.setup(.A);
        const script: []const Input = if (loss) |why| &.{
            at(.read, .{ .quiescent = false }), reason(.read, .rx_abort, why),
            reason(.snapshot, .rx_abort, code),
        } else &.{
            at(.read, .{ .quiescent = false }), at(.read, .own_ack), latch(.read, .our_ack),
            reason(.snapshot, .rx_abort, code),
        };
        try std.testing.expectEqual(.ok, try scenario.dispatch(.sleep, script));
        try std.testing.expectEqual(@as(?Radio.FaultReason, null), scenario.ideal.sticky.reason);
        try std.testing.expectEqual(@as(usize, 1), scenario.ideal.ledger().len);
        try std.testing.expectEqual(loss == null, scenario.ideal.ledger()[0].event.rx.ack_sent);
    };
}

test "successor RX evidence faults after preserving our ACK result" {
    for ([_]Point{ .read, .stop }) |point| for ([_]Latch{ .rx_sfd, .rx_end }) |bit| {
        for ([_]?u8{ null, 16, 18 }) |loss| {
            var scenario: Scenario = .{};
            try scenario.setup(.A);
            const terminal: []const Input = if (loss) |why| &.{reason(.read, .rx_abort, why)} else &.{ at(.read, .own_ack), latch(.read, .our_ack) };
            var script: [6]Input = undefined;
            script[0] = at(.read, .{ .quiescent = false });
            @memcpy(script[1..][0..terminal.len], terminal);
            const after = 1 + terminal.len;
            script[after..][0..2].* = .{
                if (bit == .rx_end) packet(point, &data, 11) else at(point, .rx_sfd),
                at(point, .{ .visible = .{ .latch = bit, .respect_mask = true } }),
            };
            const len = after + 2;
            if (point == .stop) script[len] = at(.stop, .stop_abort);
            try std.testing.expectEqual(reference.Reply{ .failure = error.Aborted }, try scenario.dispatch(
                .sleep,
                script[0 .. len + @intFromBool(point == .stop)],
            ));
            try std.testing.expectEqual(Radio.FaultReason.radio_timeout, scenario.ideal.sticky.reason);
            try std.testing.expectEqual(@as(usize, 1), scenario.ideal.ledger().len);
            try std.testing.expectEqual(loss == null and (point == .stop or bit == .rx_sfd), scenario.ideal.ledger()[0].event.rx.ack_sent);
        }
    };
}

test "a successor abort cannot replace the post-ACK timing fault" {
    for ([_]Point{ .read, .stop }) |point| {
        var scenario: Scenario = .{};
        try scenario.setup(.A);
        try std.testing.expectEqual(reference.Reply{ .failure = error.Aborted }, try scenario.dispatch(.sleep, &.{
            at(.read, .{ .quiescent = false }), at(.read, .own_ack),                                                    latch(.read, .our_ack),
            at(point, .rx_sfd),                 at(point, .{ .visible = .{ .latch = .rx_sfd, .respect_mask = true } }), reason(point, .rx_abort, 19),
        }));
        try std.testing.expectEqual(Radio.FaultReason.radio_timeout, scenario.ideal.sticky.reason);
        try std.testing.expect(scenario.ideal.ledger()[0].event.rx.ack_sent);
    }
}

test "ambiguous ACK terminals clear both flags on the successor timeout path" {
    for ([_]u8{ 16, 18 }) |loss| for ([_]bool{ false, true }) |first_completed| {
        for ([_]bool{ false, true }) |overwrite_loss| {
            var scenario: Scenario = .{};
            try scenario.setup(.R);
            try scenario.step(null, &.{ packet(.read, &data_request, 11), latch(.read, .rx_end) });
            try std.testing.expect(scenario.mac.acks[0].bytes[0] & 0x10 != 0);
            const lost = reason(.read, .rx_abort, loss);
            const done = [_]Input{ at(.read, .own_ack), latch(.read, .our_ack) };
            const successor = [_]Input{
                packet(.read, &requesting, 11),
                at(.read, .{ .visible = .{ .latch = .rx_end, .respect_mask = true } }),
            };
            const terminals = if (first_completed) done ++ successor ++ .{lost} else .{lost} ++ successor ++ done;
            const script = terminals ++ .{reason(.read, .rx_abort, 3)};
            try std.testing.expectEqual(reference.Reply{ .failure = error.Aborted }, try scenario.dispatch(
                .sleep,
                script[0 .. terminals.len + @intFromBool(overwrite_loss)],
            ));
            try std.testing.expectEqual(Radio.FaultReason.radio_timeout, scenario.ideal.sticky.reason);
            try std.testing.expectEqual(@as(usize, 2), scenario.mac.ack_count);
            try std.testing.expectEqual(first_completed, scenario.mac.acks[0].done);
            try std.testing.expectEqual(!first_completed, scenario.mac.acks[1].done);
            try std.testing.expectEqual(@as(usize, 1), scenario.ideal.ledger().len);
            const frame = scenario.ideal.ledger()[0].event.rx;
            try std.testing.expectEqualSlices(u8, &data_request, frame.bytes);
            try std.testing.expect(!frame.ack_sent and !frame.acked_with_frame_pending);
        }
    };
}

test "a new SFD before R or B settlement prevents publication of successor DMA" {
    for ([_]Phase{ .R, .B }) |phase| for ([_]bool{ false, true }) |successor_finished| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
        const script = [_]Input{
            packet(.read, &requesting, 11), latch(.read, .rx_end),
            at(.read, .own_ack),            latch(.read, .our_ack),
            at(.read, .rx_sfd),             at(.read, .{ .visible = .{ .latch = .rx_sfd, .respect_mask = true } }),
            packet(.read, &data, 11),       latch(.read, .rx_end),
        };
        try std.testing.expectEqual(reference.Reply{ .failure = error.Aborted }, try scenario.dispatch(
            .sleep,
            script[0..if (successor_finished) script.len else script.len - 2],
        ));
        try std.testing.expectEqual(Radio.FaultReason.radio_timeout, scenario.ideal.sticky.reason);
        try std.testing.expectEqual(Radio.RxError.aborted, scenario.ideal.ledger()[0].event.rx_error);
        for (scenario.ideal.ledger()) |result| try std.testing.expect(result.event != .rx);
    };
}

test "RX_STOP settles ACK-eligible RX_DONE after overwriting ACK loss" {
    for ([_]Phase{ .R, .B }) |phase| for ([_]u8{ 16, 18 }) |loss| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try std.testing.expectEqual(.ok, try scenario.dispatch(.sleep, &.{
            packet(.stop, &data_request, 11), latch(.stop, .rx_end),
            reason(.stop, .rx_abort, loss),   at(.stop, .stop_abort),
        }));
        try std.testing.expectEqual(@as(u8, 1), scenario.mac.rx_reason);
        try std.testing.expectEqual(@as(?Radio.FaultReason, null), scenario.ideal.sticky.reason);
        const frame = scenario.ideal.ledger()[0].event.rx;
        try std.testing.expectEqualSlices(u8, &data_request, frame.bytes);
        try std.testing.expect(!frame.ack_sent and !frame.acked_with_frame_pending);
    };
}

test "RX can launch autonomous ACK only between RX_START and retirement" {
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    try scenario.step(.{ .receive = 11 }, &.{packet(.dma, &requesting, 11)});
    try std.testing.expectEqual(@as(usize, 0), scenario.mac.ack_count);
    try scenario.step(.sleep, &.{packet(.snapshot, &requesting, 11)});
    try std.testing.expectEqual(@as(usize, 0), scenario.mac.ack_count);
    try scenario.step(.{ .receive = 11 }, &.{});
    try scenario.step(null, &.{
        at(.read, .{ .fault = .producer_revocation }),
        packet(.commit, &requesting, 11),
    });
    try std.testing.expectEqual(@as(usize, 0), scenario.mac.ack_count);
}

test "post-ACK STOP budget includes IRQ entry allowance and the command write" {
    for ([_]u64{ 127, 128 }) |elapsed| {
        var scenario: Scenario = .{};
        try scenario.setup(.A);
        const expected: reference.Reply = if (elapsed == 128) .{ .failure = error.Aborted } else .ok;
        try std.testing.expectEqual(expected, try scenario.dispatch(.sleep, &.{
            at(.read, .{ .quiescent = false }), at(.read, .own_ack),    latch(.read, .our_ack),
            at(.stop, .{ .time = elapsed }),    at(.stop, .stop_abort),
        }));
        try std.testing.expectEqual(if (elapsed == 128) @as(?Radio.FaultReason, .radio_timeout) else null, scenario.ideal.sticky.reason);
        try std.testing.expect(scenario.ideal.ledger()[0].event.rx.ack_sent);
    }
}

test "STOP abort follows the MAC producer at the command boundary" {
    const Case = enum { rx, ack_in_progress, chained_cca, chained_tx, direct_tx, peer_rx };
    for (std.enums.values(Case)) |substate| {
        var scenario: Scenario = .{};
        try scenario.setup(switch (substate) {
            .rx, .ack_in_progress => .R,
            .chained_cca, .chained_tx => .C,
            .direct_tx, .peer_rx => .T,
        });
        const script: []const Input = switch (substate) {
            .rx, .chained_cca, .direct_tx => &.{at(.stop, .stop_abort)},
            .ack_in_progress => &.{
                packet(.stop, &requesting, 11), latch(.stop, .rx_end), at(.stop, .stop_abort),
            },
            .chained_tx => &.{
                at(.stop, .tx_sfd), latch(.stop, .tx_sfd), at(.stop, .stop_abort),
            },
            .peer_rx => &.{
                at(.stop, .tx_end), at(.stop, .stop_abort), latch(.status, .tx_end),
            },
        };
        try scenario.step(.sleep, script);
        switch (substate) {
            .rx => try std.testing.expectEqual(@as(u8, 1), scenario.mac.rx_reason),
            .ack_in_progress => try std.testing.expectEqual(@as(u8, 17), scenario.mac.rx_reason),
            .chained_cca, .chained_tx, .direct_tx => try std.testing.expectEqual(@as(u8, 17), scenario.mac.tx_reason),
            .peer_rx => try std.testing.expectEqual(@as(u8, 1), scenario.mac.tx_reason),
        }
        try std.testing.expectEqual(@as(?Radio.FaultReason, null), scenario.ideal.sticky.reason);
        if (substate == .ack_in_progress)
            try std.testing.expect(!scenario.ideal.ledger()[0].event.rx.ack_sent);
    }
}

test "STOP rejects abort reasons for unproven producer transitions" {
    for ([_]Phase{ .A, .C, .T, .W }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        const script: []const Input = switch (phase) {
            .A => &.{
                at(.read, .{ .quiescent = false }), at(.read, .own_ack), latch(.read, .our_ack),
                reason(.snapshot, .rx_abort, 19),
            },
            .C, .T => &.{reason(.snapshot, .tx_abort, 1)},
            .W => &.{reason(.snapshot, .tx_abort, 17)},
            else => unreachable,
        };
        try scenario.step(.sleep, script);
        try std.testing.expectEqual(Radio.FaultReason.producer_revocation, scenario.ideal.sticky.reason);
        if (phase == .A) try std.testing.expect(scenario.ideal.ledger()[0].event.rx.ack_sent);
    }
}

test "a terminal between process and event reads retains its producer through final abort classification" {
    for ([_]Phase{ .R, .B, .A, .C, .T, .W, .M }) |phase| {
        var scenario: Scenario = .{};
        if (phase == .C or phase == .T) {
            try scenario.setup(.I);
            try scenario.step(tx(&data, 11, phase == .C, 0), &.{});
        } else try scenario.setup(phase);
        const point: Point = .before_events;
        const completion: [2]Input = switch (phase) {
            .R, .B => .{ packet(point, &data, 11), latch(point, .rx_end) },
            .A => .{ at(point, .own_ack), latch(point, .our_ack) },
            .C, .T => .{ at(point, .tx_end), latch(point, .tx_end) },
            .W => .{ peer(point, &ack, 11), latch(point, .peer_ack) },
            .M => .{
                at(point, .{ .measurement = .{ .peak = -22, .clear = true } }), latch(point, .ed_end),
            },
            else => unreachable,
        };
        try scenario.step(.disable, &.{
            at(if (phase == .A) .snapshot else .decision, .{ .quiescent = false }),
            at(point, .{ .quiescent = true }),
            completion[0],
            completion[1],
            // Move past the live read before injecting into the final one.
            at(.snapshot, .{ .quiescent = true }),
            reason(.before_events, .rx_abort, 31),
        });
        try std.testing.expectEqual(Radio.FaultReason.producer_revocation, scenario.ideal.sticky.reason);
        try std.testing.expect(scenario.ideal.ledger().len != 0);
    }
}

test "a rejected peer candidate uses the process sample taken before its latch" {
    const wrong_dsn = [_]u8{ 2, 0, 99 };
    for ([_]Phase{ .C, .T, .W }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        var script: [6]Input = undefined;
        script[0] = at(.read, .{ .peer_active = true });
        script[1] = at(.before_events, .{ .peer_active = false });
        var len: usize = 2;
        if (phase != .W) {
            script[len..][0..2].* = .{ at(.before_events, .tx_end), latch(.before_events, .tx_end) };
            len += 2;
        }
        script[len..][0..2].* = .{ peer(.before_events, &wrong_dsn, 11), latch(.before_events, .peer_ack) };
        try scenario.step(null, script[0 .. len + 2]);
        try std.testing.expectEqual(Phase.W, scenario.ideal.phase());
        try std.testing.expectEqual(@as(usize, 1), scenario.ideal.ledger().len);
        try scenario.step(null, &.{ peer(.before_events, &ack, 11), latch(.before_events, .peer_ack) });
        try std.testing.expectEqual(Radio.TxStatus.acked, scenario.ideal.ledger()[1].event.tx_done.status);
    }
}

test "renewing a response arm after cutoff keeps the wave on its original lease" {
    for ([_]bool{ false, true }) |ack_owned| {
        var scenario: Scenario = .{};
        try start_response(&scenario);
        const arm = scenario.ideal.arm;
        if (ack_owned) {
            try scenario.step(null, &.{ packet(.read, &requesting, 12), latch(.read, .rx_end) });
        } else try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });

        const renewed = try scenario.dispatch(.{ .receive = 12 }, &.{latch(.decision, .deadline)});
        try std.testing.expectEqual(.ok, renewed);
        try std.testing.expectEqual(arm, scenario.ideal.arm);
        try std.testing.expectEqual(@as(?u32, null), scenario.mac.state.data.?.request);
        if (ack_owned) {
            try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
        } else try scenario.step(null, &.{ packet(.read, &data, 12), latch(.read, .rx_end) });
        try std.testing.expectEqual(scenario.mac.state.explicit.?.sequence, scenario.mac.state.data.?.request.?);
    }
}

test "final snapshot classifies failed CCA, measurement STOP and invalid abort before timeout" {
    var chained: Scenario = .{};
    try chained.setup(.C);
    try chained.step(.sleep, &.{reason(.snapshot, .tx_abort, 24)});
    try std.testing.expectEqual(Radio.TxStatus.failed, chained.ideal.ledger()[0].event.tx_done.status);

    for ([_]Call{ .cca, .{ .scan = .{ .channel = 18, .duration = 240 } } }) |operation| {
        var measure: Scenario = .{};
        try measure.setup(.I);
        try measure.step(operation, &.{});
        try measure.step(.sleep, &.{reason(.snapshot, .rx_abort, 25)});
    }

    for ([_]Phase{ .R, .B, .A, .C, .T, .W, .M }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        if (phase == .A) {
            try scenario.step(.disable, &.{
                at(.read, .own_ack),                      latch(.read, .our_ack),            at(.read, .{ .quiescent = false }),
                at(.status, .{ .stop_verified = false }), reason(.snapshot, .rx_abort, 255),
            });
        } else {
            const bit: Latch = switch (phase) {
                .C, .T, .W => .tx_abort,
                else => .rx_abort,
            };
            try scenario.step(.disable, &.{ at(.status, .{ .stop_verified = false }), reason(.snapshot, bit, 255) });
        }
        try std.testing.expectEqual(Radio.FaultReason.producer_revocation, scenario.ideal.sticky.reason.?);
    }
}

test "reinstall initializes a fresh handle after nondefault settings and DMA history" {
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    try scenario.step(.{ .setting = .{ .power = 9 } }, &.{});
    try scenario.step(.{ .setting = .{ .threshold = -62 } }, &.{});
    try scenario.step(.{ .setting = .{ .match_enabled = true } }, &.{});
    try scenario.step(.{ .setting = .{ .add = .{ .short = 3 } } }, &.{});
    try scenario.step(.{ .receive = 19 }, &.{});
    try scenario.step(null, &.{ packet(.read, &requesting, 19), latch(.read, .rx_end) });
    try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.deinit, &.{});
    try scenario.step(.{ .init = true }, &.{});
    try scenario.step(.get_power, &.{});
    try scenario.step(.get_threshold, &.{});
    try scenario.step(.{ .enable = true }, &.{});
    try scenario.step(.{ .setting = .{ .idle = true } }, &.{});
    try std.testing.expectEqual(@as(u8, 11), scenario.ideal.channel);
    try std.testing.expectEqual(@as(u8, 0), scenario.mac.dma_rx.?);
}

test "operation reservation and both ACK DMA bindings are checked at their boundary" {
    for ([_]Call{ tx(&requesting, 18, false, 0), .cca, .{ .scan = .{ .channel = 20, .duration = 900 } } }) |call| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        if (call == .tx) {
            try scenario.step(call, &.{
                retired_latch(.reserve, 0xffffffff, .rx_abort, 3),
                retired_latch(.peer_dma, 0xffffffff, .peer_ack, 0),
            });
        } else try scenario.step(call, &.{retired_latch(.reserve, 0xffffffff, .ed_end, 0)});
    }
    const enhanced = [_]u8{ 0x21, 0x28, 7, 0x34, 0x12, 1, 0 };
    var incoming: Scenario = .{};
    try incoming.setup(.R);
    try incoming.step(null, &.{
        packet(.read, &enhanced, 11),                       latch(.read, .rx_end),
        retired_latch(.ack_dma, 0xffffffff, .rx_abort, 19),
    });
    try incoming.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
}

fn expect_tx_launch(scenario: *const Scenario, expected: reference.TxLaunch) !void {
    var launches: usize = 0;
    for (scenario.ideal.actions()) |action| {
        if (action != .arm_tx) continue;
        try std.testing.expectEqual(expected, action.arm_tx);
        launches += 1;
    }
    // Scenario also compares the reducer's programmed action with this obligation.
    try std.testing.expectEqual(@as(usize, 1), launches);
}

test "TX admission pins every launch field through backoff, reassessment and ACK retry" {
    const enhanced = [_]u8{ 0x21, 0x28, 7, 0x34, 0x12, 1, 0 };
    for ([_][]const u8{ &data, &requesting, &enhanced }, [_]u32{ 0, 864, 4512 }) |bytes, wait| {
        for ([_]bool{ false, true }) |chained| {
            var scenario: Scenario = .{};
            try scenario.setup(.I);
            try scenario.step(.{ .setting = .{ .threshold = -67 } }, &.{});
            try scenario.step(.{ .setting = .{ .power = 9 } }, &.{});
            var request = tx(bytes, 18, chained, if (chained) 2 else 0);
            request.tx.max_frame_retries = 1;
            if (wait == 4512) request.tx.tx_power = -3;
            const expected: reference.TxLaunch = .{
                .chained = chained,
                .channel = 18,
                .power = request.tx.tx_power orelse 9,
                .threshold = -67,
                .cca_mode = .energy,
                .ack_wait_us = wait,
            };
            try scenario.step(request, &.{});
            if (chained) {
                try scenario.step(.{ .setting = .{ .threshold = -80 } }, &.{});
                try scenario.step(.{ .setting = .{ .power = 3 } }, &.{});
                try scenario.step(null, &.{latch(.read, .deadline)});
            }
            try expect_tx_launch(&scenario, expected);
            if (chained) {
                try scenario.step(null, &.{reason(.read, .tx_abort, 25)});
                try scenario.step(.{ .setting = .{ .threshold = -84 } }, &.{});
                try scenario.step(.{ .setting = .{ .power = 6 } }, &.{});
                try scenario.step(null, &.{latch(.read, .deadline)});
                try expect_tx_launch(&scenario, expected);
            }
            if (wait != 0) {
                try scenario.step(.{ .setting = .{ .threshold = -90 } }, &.{});
                try scenario.step(null, &.{ at(.read, .tx_end), latch(.read, .tx_end), reason(.read, .tx_abort, 16) });
                if (chained) {
                    try scenario.step(.{ .setting = .{ .power = 0 } }, &.{});
                    try scenario.step(.{ .setting = .{ .threshold = -94 } }, &.{});
                    try scenario.step(null, &.{latch(.read, .deadline)});
                }
                try expect_tx_launch(&scenario, expected);
            }
        }
    }
}

test "the default power is lower on the C6's channel 26 until the application sets one" {
    const is_h2 = @import("portable-host-options").is_h2;
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    for ([_]u8{ 25, 26 }) |channel| {
        const power: i8 = if (channel == 26 and !is_h2) 15 else 20;
        try scenario.step(.{ .receive = channel }, &.{});
        const reply = try scenario.dispatch(.get_power, &.{});
        try std.testing.expectEqual(power, reply.sample);
        try scenario.step(null, &.{ packet(.read, &requesting, channel), latch(.read, .rx_end) });
        try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
        try std.testing.expectEqual(power, scenario.mac.acks[scenario.mac.ack_count - 1].power);
    }
    // An application's own value counts on every channel, the frame's before it.
    for ([_]?i8{ null, 20, 20 }, [_]?i8{ null, null, 18 }, [_]i8{ if (is_h2) 20 else 15, 20, 18 }) |set, frame, power| {
        var sender: Scenario = .{};
        try sender.setup(.I);
        if (set) |dbm| try sender.step(.{ .setting = .{ .power = dbm } }, &.{});
        var request = tx(&data, 26, false, 0);
        request.tx.tx_power = frame;
        try sender.step(request, &.{});
        try expect_tx_launch(&sender, .{
            .chained = false,
            .channel = 26,
            .power = power,
            .threshold = -75,
            .cca_mode = .energy,
            .ack_wait_us = 0,
        });
        // The radio still has its first channel for reception.
        const reply = try sender.dispatch(.get_power, &.{});
        try std.testing.expectEqual(set orelse power, reply.sample);
    }
}

test "mutation detection / removed event masks" {
    for ([_]Call{ .{ .receive = 12 }, tx(&requesting, 15, true, 0), .cca }) |call| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        scenario.mac.launch_mutation = .omit_event_masks;
        try std.testing.expectError(error.MissingEventRoute, scenario.dispatch(call, &.{}));
    }
}

fn reject_launch_mutation(mutation: fixture.LaunchMutation, call: Call) !void {
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    try scenario.step(.{ .setting = .{ .power = 9 } }, &.{});
    try scenario.step(.{ .setting = .{ .threshold = -67 } }, &.{});
    _ = try scenario.ideal.dispatch(call, &.{});
    scenario.mac.launch_mutation = mutation;
    _ = try scenario.mac.dispatch(call, &.{});
    try std.testing.expectError(error.ObligationOrder, scenario.compare_actions(false));
}

test "mutation detection / zero TX power" {
    try reject_launch_mutation(.zero_tx_power, tx(&requesting, 15, true, 0));
    var request = tx(&requesting, 16, false, 0);
    request.tx.tx_power = -5;
    try reject_launch_mutation(.zero_tx_power, request);
}

test "mutation detection / disabled peer ACK wait" {
    try reject_launch_mutation(.disable_ack_wait, tx(&requesting, 11, false, 0));
    const enhanced = [_]u8{ 0x21, 0x28, 7, 0x34, 0x12, 1, 0 };
    try reject_launch_mutation(.disable_ack_wait, tx(&enhanced, 12, true, 0));
}

test "mutation detection / one microsecond measurement without CCA or threshold" {
    try reject_launch_mutation(.corrupt_measurement, .cca);
    try reject_launch_mutation(.corrupt_measurement, .{ .scan = .{ .channel = 21, .duration = 1750 } });
}

test "fresh and stale completion orders after commit and unmask" {
    for ([_]Point{ .commit, .unmask }) |point| {
        for ([_]bool{ false, true }) |chained| {
            var scenario: Scenario = .{};
            try scenario.setup(.R);
            try scenario.step(tx(&requesting, 11, chained, 0), &.{
                retired_latch(point, 1, .tx_abort, 25),
                at(point, .tx_sfd),
                latch(point, .tx_sfd),
                at(point, .tx_end),
                latch(point, .tx_end),
                peer(point, &ack, 11),
                latch(point, .peer_ack),
            });
            try scenario.step(null, &.{});
        }
        for ([_]bool{ false, true }) |ack_requested| {
            var scenario: Scenario = .{};
            try scenario.setup(.R);
            try scenario.step(.{ .receive = 12 }, &.{
                retired_latch(point, 1, .rx_abort, 3),
                at(point, .rx_sfd),
                latch(point, .rx_sfd),
                packet(point, if (ack_requested) &requesting else &data, 12),
                latch(point, .rx_end),
            });
            try scenario.step(null, &.{});
            if (ack_requested) {
                try scenario.step(.{ .enable = true }, &.{ at(point, .own_ack), latch(point, .our_ack) });
                try scenario.step(null, &.{});
            }
        }
        for ([_]Call{ .cca, .{ .scan = .{ .channel = 18, .duration = 400 } } }) |measure| {
            var scenario: Scenario = .{};
            try scenario.setup(.R);
            try scenario.step(measure, &.{
                retired_latch(point, 1, .rx_abort, 24),
                at(point, .{ .measurement = .{ .peak = -34, .clear = true } }),
                latch(point, .ed_end),
            });
            try scenario.step(null, &.{});
        }
    }
}

test "only a peer DMA completion inside the configured ACK wait can match" {
    const enhanced_request = [_]u8{ 0x21, 0x28, 7, 0x34, 0x12, 1, 0 };
    const enhanced_reply = [_]u8{ 2, 0x20, 7 };
    for ([_]bool{ false, true }) |enhanced| for ([_]bool{ false, true }) |late| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(tx(if (enhanced) &enhanced_request else &requesting, 11, false, 0), &.{});
        try scenario.step(null, &.{
            at(.read, .{ .time = 450 }), at(.read, .tx_end), latch(.read, .tx_end),
        });
        const wait: u64 = if (enhanced) 4512 else 864;
        try scenario.step(null, &.{
            at(.read, .{ .time = 450 + wait + @intFromBool(late) }),
            peer(.read, if (enhanced) &enhanced_reply else &ack, 11),
            latch(.read, .peer_ack),
            reason(.read, .tx_abort, 16),
        });
        try std.testing.expectEqual(if (late) Radio.TxStatus.no_ack else .acked, scenario.ideal.ledger()[1].event.tx_done.status);
    };
}

test "busy C and T terminals retire the peer producer after co-latched TX_DONE" {
    const Outcome = enum { matching_ack, timeout, rejected_candidate };
    const wrong_dsn = [_]u8{ 2, 0, 99 };
    for ([_]Phase{ .C, .T }) |phase| for ([_]Point{ .read, .decision }) |point| {
        for ([_]Call{ .sleep, .disable, .deinit }) |call| for (std.enums.values(Outcome)) |outcome| {
            for ([_]bool{ false, true }) |verified| {
                var scenario: Scenario = .{};
                try scenario.setup(phase);
                const completion: []const Input = switch (outcome) {
                    .matching_ack => &.{ peer(point, &ack, 11), latch(point, .peer_ack) },
                    .timeout => &.{reason(point, .tx_abort, 16)},
                    .rejected_candidate => &.{
                        peer(point, &wrong_dsn, 11),          latch(point, .peer_ack),
                        at(point, .{ .peer_active = false }),
                    },
                };
                var script: [8]Input = undefined;
                script[0..3].* = .{
                    at(point, .tx_end), latch(point, .tx_end), at(point, .{ .quiescent = false }),
                };
                @memcpy(script[3..][0..completion.len], completion);
                const end = 3 + completion.len;
                script[end..][0..2].* = .{
                    at(.status, .{ .stop_verified = verified }),
                    reason(.snapshot, .tx_abort, 1), // Commanded RX_ACK_STOP.
                };
                const reply = try scenario.dispatch(call, script[0 .. end + 2]);
                const expected_status: Radio.TxStatus = if (outcome == .matching_ack) .acked else .no_ack;
                try std.testing.expectEqual(expected_status, scenario.ideal.ledger()[1].event.tx_done.status);
                try std.testing.expectEqual(if (verified) null else @as(?Radio.FaultReason, .radio_timeout), scenario.ideal.sticky.reason);
                const expected_reply: reference.Reply = if (verified)
                    if (call == .deinit) .{ .failure = error.Busy } else .ok
                else
                    .{ .failure = if (call == .sleep) error.Aborted else error.HardwareFault };
                try std.testing.expectEqual(expected_reply, reply);
                var stops: usize = 0;
                for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| {
                    if (action != .stop) continue;
                    try std.testing.expectEqual(reference.Stop.peer, action.stop);
                    stops += 1;
                }
                try std.testing.expectEqual(@as(usize, 1), stops);
            }
        };
    };
}

test "busy non-ACK TX and chained CCA retire their last actual producer" {
    for ([_]bool{ false, true }) |chained| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(tx(&data, 11, chained, 0), &.{});
        try scenario.step(.sleep, &.{
            at(.read, .tx_end),               latch(.read, .tx_end), at(.read, .{ .quiescent = false }),
            reason(.snapshot, .tx_abort, 17),
        });
        try std.testing.expectEqual(Radio.TxStatus.sent, scenario.ideal.ledger()[1].event.tx_done.status);
        for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| {
            if (action == .stop) try std.testing.expectEqual(reference.Stop.tx, action.stop);
        }
    }
    for ([_]u8{ 24, 25 }) |abort_reason| {
        var scenario: Scenario = .{};
        try scenario.setup(.C);
        try scenario.step(.sleep, &.{
            reason(.read, .tx_abort, abort_reason), at(.read, .{ .quiescent = false }),
        });
        for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| {
            if (action == .stop) try std.testing.expectEqual(reference.Stop.cca_tx, action.stop);
        }
    }
}

test "sender RX_ABORT precedes every companion in the phase event table" {
    const Companion = enum {
        tx_sfd,
        tx_end,
        tx_end_with_ack,
        peer_sfd,
        peer_ack,
        cca_failed,
        cca_busy,
        tx_stop,
        ack_timeout,
        rx_end,
        own_ack,
        ed_end,
        deadline,
        watchdog,
        wake,
    };
    for ([_]Phase{ .C, .T, .W }) |phase| for (std.enums.values(Companion)) |event| {
        // C/T include the automatic peer-receive routes. Even impossible
        // ordered pairs can be present together on a masked snapshot.
        for ([_]Point{ .read, .decision, .snapshot }) |point| {
            var scenario: Scenario = .{};
            if (phase != .W and event == .tx_end) {
                try scenario.setup(.I);
                try scenario.step(tx(&data, 11, phase == .C, 0), &.{});
            } else try scenario.setup(phase);
            const companion: []const Input = switch (event) {
                .tx_sfd => &.{ at(point, .tx_sfd), latch(point, .tx_sfd) },
                .tx_end, .tx_end_with_ack => &.{ at(point, .tx_end), latch(point, .tx_end) },
                .peer_sfd => &.{latch(point, .peer_sfd)},
                .peer_ack => &.{ peer(point, &ack, 11), latch(point, .peer_ack) },
                .cca_failed => &.{reason(point, .tx_abort, 24)},
                .cca_busy => &.{reason(point, .tx_abort, 25)},
                .tx_stop => &.{reason(point, .tx_abort, 17)},
                .ack_timeout => &.{reason(point, .tx_abort, 16)},
                .rx_end => &.{latch(point, .rx_end)},
                .own_ack => &.{latch(point, .our_ack)},
                .ed_end => &.{latch(point, .ed_end)},
                .deadline => &.{latch(point, .deadline)},
                .watchdog => &.{latch(point, .watchdog)},
                .wake => &.{latch(point, .wake)},
            };
            var inputs: [3]Input = undefined;
            @memcpy(inputs[0..companion.len], companion);
            inputs[companion.len] = reason(point, .rx_abort, 1);
            try scenario.step(if (point == .read) null else .sleep, inputs[0 .. companion.len + 1]);
            try std.testing.expectEqual(Radio.FaultReason.producer_revocation, scenario.ideal.sticky.reason);
            const ledger = scenario.ideal.ledger();
            const started = phase == .W or event == .tx_sfd or event == .tx_end or event == .tx_end_with_ack;
            if (started) try std.testing.expectEqual(.tx_started, std.meta.activeTag(ledger[0].event));
            try std.testing.expectEqual(if (phase == .W or event == .tx_end_with_ack) Radio.TxStatus.no_ack else .failed, ledger[@intFromBool(started)].event.tx_done.status);
        }
    };
}

test "final RX_ABORT faults against a retired sender while preserving published results" {
    for ([_]Phase{ .C, .T, .W }) |phase| for ([_]Point{ .read, .decision }) |point| {
        var scenario: Scenario = .{};
        switch (phase) {
            .T => {
                try scenario.setup(.I);
                try scenario.step(tx(&data, 11, false, 0), &.{});
            },
            else => try scenario.setup(phase),
        }
        const completion: [2]Input = switch (phase) {
            .C => .{ reason(point, .tx_abort, 24), at(point, .{ .quiescent = false }) },
            .T => .{ at(point, .tx_end), latch(point, .tx_end) },
            .W => .{ peer(point, &ack, 11), latch(point, .peer_ack) },
            else => unreachable,
        };
        const tx_abort: u8 = if (phase == .W) 1 else 17;
        const script = [_]Input{
            completion[0],                          completion[1],                   at(point, .{ .quiescent = false }),
            reason(.snapshot, .tx_abort, tx_abort), reason(.snapshot, .rx_abort, 1),
        };
        try scenario.step(.disable, &script);
        try std.testing.expectEqual(Radio.FaultReason.producer_revocation, scenario.ideal.sticky.reason);
        const expected: Radio.TxStatus = switch (phase) {
            .C => .failed,
            .T => .sent,
            .W => .acked,
            else => unreachable,
        };
        try std.testing.expectEqual(expected, scenario.ideal.ledger()[@intFromBool(phase != .C)].event.tx_done.status);
    };
}

test "final ED and CCA settlement precedes stale clear or fault recovery" {
    const Terminal = enum { absent, stop_abort, done, coex_abort };
    const scan: Call = .{ .scan = .{ .channel = 18, .duration = 450 } };
    for ([_]Call{ .cca, scan }) |operation| for ([_]Call{ .sleep, .disable, .deinit }) |call| {
        for (std.enums.values(Terminal)) |terminal| for ([_]bool{ false, true }) |verified| {
            var scenario: Scenario = .{};
            try scenario.setup(.I);
            try scenario.step(operation, &.{});
            var script: [5]Input = undefined;
            script[0] = at(.status, .{ .stop_verified = verified });
            var len: usize = 1;
            switch (terminal) {
                .absent => {},
                .stop_abort, .coex_abort => {
                    script[len] = reason(.snapshot, .rx_abort, if (terminal == .stop_abort) 25 else 26);
                    len += 1;
                },
                .done => {
                    script[len..][0..2].* = .{
                        at(.status, .{ .measurement = .{ .peak = -35, .clear = true } }),
                        latch(.snapshot, .ed_end),
                    };
                    len += 2;
                },
            }
            // A post-snapshot terminal is stale. In the verified path the
            // stale-clear checkpoint observes the result already published.
            script[len] = retired_latch(.after_snapshot, 0, .ed_end, 0);
            len += 1;
            if (verified) {
                script[len] = retired_latch(.stale_clear, 0, .rx_abort, 25);
                len += 1;
            }
            try scenario.step(call, script[0..len]);
            const result = scenario.ideal.ledger()[0].event;
            if (terminal == .done) {
                if (operation == .cca) try std.testing.expect(try result.cca_done) else try std.testing.expectEqual(@as(i8, -35), result.energy_scan_done);
            } else {
                if (operation == .cca) try std.testing.expectError(error.Aborted, result.cca_done) else try std.testing.expectEqual(error.Aborted, result.energy_scan_failed);
            }
            const trace = scenario.mac.trace[0..scenario.mac.trace_len];
            var published = false;
            for (trace) |action| switch (action) {
                .publish_result => published = true,
                .stale_clear, .reset, .isolate => try std.testing.expect(published),
                else => {},
            };
            try std.testing.expect(published);
        };
    };
}

test "STOP rejects a completed invalid frame without publishing an RX abort" {
    const invalid = [_]reference.Frame{
        .{ .bytes = &data, .channel = 11, .crc = false },
        .{ .bytes = &.{ 1, 8, 7, 0x34, 0x12, 2, 0 }, .channel = 11 },
        .{ .bytes = &.{ 1, 8, 7 }, .channel = 11 },
    };
    for ([_]Phase{ .R, .B }) |phase| for (invalid) |frame| {
        for ([_]bool{ false, true }) |verified| for ([_]bool{ false, true }) |unknown_abort| {
            var scenario: Scenario = .{};
            try scenario.setup(phase);
            try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
            var script = [_]Input{
                at(.status, .{ .stop_verified = verified }),
                at(.status, .{ .reset_verified = false }),
                at(.status, .{ .rx_end = frame }),
                latch(.snapshot, .rx_end),
                reason(.snapshot, .rx_abort, 255),
            };
            try scenario.step(.sleep, script[0 .. script.len - @intFromBool(!unknown_abort)]);
            for (scenario.ideal.ledger()) |result| {
                try std.testing.expect(result.event != .rx and result.event != .rx_error);
            }
            const fault: ?Radio.FaultReason = if (unknown_abort) .producer_revocation else if (!verified) .radio_timeout else null;
            try std.testing.expectEqual(fault, scenario.ideal.sticky.reason);
        };
    };
}

test "STOP publishes the sender terminal before stale clear or recovery" {
    const wrong_ack = [_]u8{ 2, 0, 99 };
    for ([_]Phase{ .C, .T, .W }) |phase| for ([_]bool{ false, true }) |verified| {
        for ([_]bool{ false, true }) |candidate| {
            var scenario: Scenario = .{};
            try scenario.setup(phase);
            var script: [7]Input = undefined;
            var len: usize = 0;
            script[len] = at(.status, .{ .stop_verified = verified });
            len += 1;
            if (phase != .W) {
                script[len..][0..2].* = .{ at(.status, .tx_end), latch(.status, .tx_end) };
                len += 2;
            }
            if (candidate) {
                script[len..][0..2].* = .{ peer(.status, &wrong_ack, 11), latch(.status, .peer_ack) };
                len += 2;
            }
            script[len] = retired_latch(.after_snapshot, 0, .tx_abort, 16);
            len += 1;
            if (verified) {
                script[len] = retired_latch(.stale_clear, 0, .peer_ack, 0);
                len += 1;
            }
            try scenario.step(.sleep, script[0..len]);
            try std.testing.expectEqual(Radio.TxStatus.no_ack, scenario.ideal.ledger()[1].event.tx_done.status);
            var published = false;
            for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| switch (action) {
                .publish_result => |which| published = published or which == .tx_done,
                .stale_clear, .reset, .isolate => try std.testing.expect(published),
                else => {},
            };
            try std.testing.expect(published);
        }
    };
}

test "chained CCA abort conflicts with current or remembered TX status" {
    for ([_]u8{ 24, 25 }) |code| for ([_]Point{ .read, .decision, .snapshot }) |point| {
        for ([_]bool{ false, true }) |remembered| for ([_]bool{ false, true }) |sfd| {
            var scenario: Scenario = .{};
            try scenario.setup(.C);
            if (remembered) try scenario.step(null, &.{at(.read, .tx_sfd)});
            const script = [_]Input{
                at(point, if (remembered) .tx_off_air else .tx_sfd),
                reason(point, .tx_abort, code),
                latch(point, .tx_sfd),
            };
            try scenario.step(if (point == .read) null else .sleep, script[0 .. script.len - @intFromBool(!sfd)]);
            try std.testing.expectEqual(Radio.FaultReason.producer_revocation, scenario.ideal.sticky.reason);
            try std.testing.expectEqual(Radio.TxStatus.failed, scenario.ideal.ledger()[1].event.tx_done.status);
        };
    };
}

test "CCA outcomes wait for the final evidence and verified retirement" {
    const Late = enum { none, tx_sfd, tx_end, peer_sfd, peer_ack, tx_status };
    for ([_]u8{ 24, 25 }) |code| for ([_]u8{ 0, 2 }) |backoffs| {
        for ([_]Point{ .read, .decision }) |first| for (std.enums.values(Late)) |late| {
            for ([_]bool{ true, false }) |verified| {
                var scenario: Scenario = .{};
                try scenario.setup(.I);
                try scenario.step(tx(&requesting, 11, true, backoffs), &.{});
                if (backoffs != 0) try scenario.step(null, &.{latch(.read, .deadline)});
                const evidence: []const Input = switch (late) {
                    .none => &.{},
                    .tx_sfd => &.{ at(.snapshot, .tx_sfd), latch(.snapshot, .tx_sfd) },
                    .tx_end => &.{ at(.snapshot, .tx_end), latch(.snapshot, .tx_end) },
                    .peer_sfd => &.{latch(.snapshot, .peer_sfd)},
                    .peer_ack => &.{latch(.snapshot, .peer_ack)},
                    .tx_status => &.{at(.snapshot, .tx_sfd)},
                };
                var inputs: [6]Input = undefined;
                inputs[0..4].* = .{
                    at(first, .{ .quiescent = false }),         reason(.before_events, .tx_abort, code),
                    at(.before_events, .{ .quiescent = true }), at(.status, .{ .stop_verified = verified }),
                };
                @memcpy(inputs[4..][0..evidence.len], evidence);
                try scenario.step(if (first == .read) null else .{ .setting = .{ .threshold = -78 } }, inputs[0 .. 4 + evidence.len]);

                var snapshot = false;
                for (scenario.ideal.actions()) |action| switch (action) {
                    .snapshot => snapshot = true,
                    .slot, .publish_result => try std.testing.expect(snapshot),
                    else => {},
                };
                try std.testing.expect(snapshot);
                const fault: ?Radio.FaultReason = if (late != .none) .producer_revocation else if (!verified) .radio_timeout else null;
                try std.testing.expectEqual(fault, scenario.ideal.sticky.reason);
                const starts = late == .tx_sfd or late == .tx_end or late == .tx_status;
                const ledger = scenario.ideal.ledger();
                if (starts) try std.testing.expectEqual(.tx_started, std.meta.activeTag(ledger[0].event));
                if (fault != null or code == 24 or backoffs == 0) {
                    const wanted: Radio.TxStatus = if (fault != null or code == 24) .failed else .channel_access_failure;
                    try std.testing.expectEqual(wanted, ledger[@intFromBool(starts)].event.tx_done.status);
                } else {
                    try std.testing.expectEqual(@as(usize, 0), ledger.len);
                    try std.testing.expectEqual(Phase.B, scenario.ideal.phase());
                }
            }
        };
    };
}

test "sender RX_ABORT preserves a start proven by current or saved status without latches" {
    for ([_]Phase{ .C, .T }) |phase| for ([_]bool{ false, true }) |remembered| {
        for ([_]Point{ .read, .decision }) |point| {
            var scenario: Scenario = .{};
            try scenario.setup(phase);
            if (remembered) {
                try scenario.step(null, &.{at(.read, .tx_sfd)});
                try std.testing.expectEqual(@as(usize, 0), scenario.ideal.ledger().len);
            }
            try scenario.step(if (point == .read) null else .sleep, &.{
                at(point, if (remembered) .tx_off_air else .tx_sfd),
                reason(point, .rx_abort, 1),
            });
            try std.testing.expectEqual(Radio.FaultReason.producer_revocation, scenario.ideal.sticky.reason);
            const ledger = scenario.ideal.ledger();
            try std.testing.expectEqual(@as(usize, 2), ledger.len);
            try std.testing.expect(ledger[0].event == .tx_started);
            try std.testing.expectEqual(Radio.TxStatus.failed, ledger[1].event.tx_done.status);
        }
    };
}

test "chained CCA rejects both abort reasons after peer SFD has been acknowledged" {
    for ([_]u8{ 24, 25 }) |code| for ([_]Point{ .read, .decision, .snapshot }) |point| {
        var scenario: Scenario = .{};
        try scenario.setup(.C);
        try scenario.step(null, &.{latch(.read, .peer_sfd)});
        try std.testing.expect(!scenario.mac.latched.rx_sfd);
        try scenario.step(if (point == .read) null else .sleep, &.{reason(point, .tx_abort, code)});
        try std.testing.expectEqual(Radio.FaultReason.producer_revocation, scenario.ideal.sticky.reason);
    };
}

test "lifecycle cancels listening backoff before clearing its retiring RX producer" {
    for ([_]Point{ .read, .decision, .snapshot }) |point| {
        var scenario: Scenario = .{};
        try scenario.setup(.B);
        try scenario.step(.sleep, &.{
            packet(if (point == .snapshot) .status else point, &data, 11), latch(point, .rx_end),
            at(point, .{ .quiescent = false }),                            retired_latch(.stale_clear, 0, .rx_end, 0),
        });
        try std.testing.expectEqual(Radio.TxStatus.aborted, scenario.ideal.ledger()[1].event.tx_done.status);
        var published = false;
        for (scenario.mac.trace[0..scenario.mac.trace_len]) |action| switch (action) {
            .publish_result => |which| published = published or which == .tx_done,
            .stale_clear => try std.testing.expect(published),
            else => {},
        };
        try std.testing.expect(published);
    }
}

test "STOP retires rejected data and the previous attempt's peer DMA independently" {
    for ([_]bool{ false, true }) |missed_ack| for ([_]bool{ false, true }) |wire_reject| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        // More cancellations than there are data DMA slots.
        for (0..20) |_| {
            var request = tx(&requesting, 11, true, 2);
            request.tx.max_frame_retries = 1;
            try scenario.step(request, &.{});
            try scenario.step(null, &.{latch(.read, .deadline)});
            if (missed_ack) {
                try scenario.step(null, &.{
                    at(.read, .tx_end),           latch(.read, .tx_end),
                    reason(.read, .tx_abort, 16),
                });
            } else {
                try scenario.step(null, &.{reason(.read, .tx_abort, 25)});
            }
            try std.testing.expectEqual(Phase.B, scenario.ideal.phase());
            if (wire_reject) {
                try scenario.step(.sleep, &.{
                    at(.status, .{ .rx_end = .{ .bytes = &data, .channel = 11, .crc = false } }),
                    latch(.snapshot, .rx_end),
                });
            } else {
                try scenario.step(.sleep, &.{reason(.snapshot, .rx_abort, 3)});
            }
            for (scenario.mac.state.queue.slots) |slot| try std.testing.expect(slot == .free);
            while (scenario.ideal.ledger().len != 0) try scenario.step(.{ .poll = .drain }, &.{});
        }
    };
}

test "sender phases retain live RX abort routing through the peer wait" {
    for ([_]Phase{ .C, .T, .W }) |phase| {
        var scenario: Scenario = .{};
        try scenario.setup(phase);
        try std.testing.expect(scenario.mac.event_mask.rx_abort);
        try scenario.step(null, &.{reason(.read, .rx_abort, 7)});
        try std.testing.expectEqual(Radio.FaultReason.producer_revocation, scenario.mac.state.queue.fault.reason);
    }
}

const step2_request = [_]u8{ 0x61, 0xa9, 0x34, 0x12, 1, 0, 2, 0 };
const step2_secured_request = [_]u8{ 0x69, 0xa9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 0, 0, 0, 0 };
const step2_keys: Radio.MacKeys = .{
    .index = 1,
    .previous = @splat(1),
    .current = @splat(2),
    .next = @splat(3),
    .frame_counter = 9,
};

test "step 2 ESP enhanced ACK IEs survive peer matching with and without security" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_][]const u8{ &step2_request, &step2_secured_request }) |request| {
        const secured = request[0] & 8 != 0;
        for (1..4) |ies| {
            var receiver: Scenario = .{};
            try receiver.setup(.I);
            const address = Radio.Peer{ .short = 2, .extended = @splat(0x22) };
            const security = &receiver.mac.state.extension().security;
            var expected_ies: [13]u8 = undefined;
            var len: usize = 0;
            if (ies & 1 != 0) {
                security.csl = .{ .period = 8, .peer = address };
                // With the fixture's clock and sample both at zero, the
                // ACK's first header symbol at 384 us leaves six CSL units.
                expected_ies[0..6].* = .{ 4, 0x0d, 6, 0, 8, 0 };
                len = 6;
            }
            if (ies & 2 != 0) {
                try security.set_probe(address, .{ .lqi = true, .link_margin = false, .rssi = false });
                expected_ies[len..][0..7].* = .{ 5, 0, 0x9b, 0xb8, 0xea, 0, 100 };
                len += 7;
            }
            receiver.mac.state.extension().rebuild_peers();
            receiver.ideal.settings.ack_ies = expected_ies[0..len];
            if (secured) {
                try security.keys.install(&step2_keys);
                receiver.ideal.settings.ack_security = .{ .key_index = 1, .counter = 9 };
            }
            try receiver.step(.{ .receive = 11 }, &.{});
            try receiver.step(null, &.{ packet(.read, request, 11), latch(.read, .rx_end) });
            const generated = &receiver.mac.acks[0];
            const bytes = generated.bytes[0..generated.len];
            try receiver.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
            const received = (try receiver.dispatch(.{ .poll = .drain }, &.{})).event.?.rx;
            try std.testing.expect(received.ack_sent);

            // Also accept the implicit end permitted for a header-only ACK
            // from a peer, including before an opaque MIC.
            const term = bytes.len - (if (secured) @as(usize, 6) else 2);
            var implicit: [reference.max_ack_frame_len]u8 = undefined;
            @memcpy(implicit[0..term], bytes[0..term]);
            @memcpy(implicit[term..][0 .. bytes.len - term - 2], bytes[term + 2 ..]);
            for ([_][]const u8{ bytes, implicit[0 .. bytes.len - 2] }) |reply| {
                var sender: Scenario = .{};
                try sender.setup(.I);
                try sender.step(tx(request, 11, false, 0), &.{});
                try sender.step(null, &.{ at(.read, .{ .time = 800 }), at(.read, .tx_end), latch(.read, .tx_end) });
                try sender.step(null, &.{ peer(.read, reply, 11), latch(.read, .peer_ack) });
                const started = (try sender.dispatch(.{ .poll = .drain }, &.{})).event.?;
                try std.testing.expect(started == .tx_started);
                const result = (try sender.dispatch(.{ .poll = .drain }, &.{})).event.?.tx_done;
                try std.testing.expectEqual(.acked, result.status);
                try std.testing.expectEqualSlices(u8, reply, result.ack.?.bytes);
            }
        }
    }
}

test "step 2 RX_ABORT 19 settles in R and B and preserves counters after Notify" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]Phase{ .R, .B }) |phase| {
        for ([_]bool{ false, true }) |notified| {
            var scenario: Scenario = .{};
            try scenario.setup(.I);
            try scenario.mac.state.extension().security.keys.install(&step2_keys);
            scenario.ideal.settings.ack_security = .{ .key_index = 1, .counter = 9 };
            if (phase == .B) {
                try scenario.step(tx(&requesting, 11, true, 2), &.{});
            } else {
                try scenario.step(.{ .receive = 11 }, &.{});
            }
            const end = [_]Input{ packet(.read, &step2_secured_request, 11), latch(.read, .rx_end) };
            const failed = [_]Input{reason(.read, .rx_abort, 19)};
            if (notified) {
                try scenario.step(null, &end);
                try scenario.step(null, &failed);
            } else {
                try scenario.step(null, &(end ++ failed));
            }
            const result = (try scenario.dispatch(.{ .poll = .drain }, &.{})).event.?.rx;
            try std.testing.expect(!result.ack_sent);
            try std.testing.expectEqual(if (notified) @as(?u32, 9) else null, if (result.ack_security) |seal| seal.frame_counter else null);
            try std.testing.expectEqual(@intFromBool(notified), scenario.mac.ack_count);
            try std.testing.expectEqual(if (notified) @as(u32, 10) else 9, scenario.mac.state.extension().security.keys.lookup(1).?.next);
        }
    }
}

test "step 2 the oracle withholds a secured enhanced ACK when no key is installed" {
    if (!core.enhanced) return error.SkipZigTest;
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    try scenario.step(null, &.{
        packet(.read, &step2_secured_request, 11), latch(.read, .rx_end),
    });
    const result = (try scenario.dispatch(.{ .poll = .drain }, &.{})).event.?.rx;
    try std.testing.expect(!result.ack_sent);
    try std.testing.expectEqual(null, result.ack_security);
    try std.testing.expectEqual(0, scenario.mac.ack_count);
}

test "step 2 reference matrix agrees on accept-unaddressed for data commands and beacons" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]bool{ false, true }) |accept| {
        for ([_]u16{ 0x1234, 0x4321, 0xffff }) |pan| {
            for ([_]u8{ 0, 1, 3 }) |kind| {
                var scenario: Scenario = .{};
                try scenario.setup(.I);
                try scenario.step(.{ .setting = .{ .coordinator = true } }, &.{});
                try scenario.step(.{ .setting = .{ .accept_unaddressed = accept } }, &.{});
                try scenario.step(.{ .receive = 11 }, &.{});
                try std.testing.expect(scenario.mac.filter.coordinator);
                // Legacy beacon and v2 data and command, all with source PAN
                // and address, and no destination address.
                const bytes = [_]u8{ kind, if (kind == 0) 0x80 else 0xa0, 9, @truncate(pan), @truncate(pan >> 8), 2, 0, 4 };
                try scenario.step(null, &.{ packet(.read, &bytes, 11), latch(.read, .rx_end) });
                const result = (try scenario.dispatch(.{ .poll = .drain }, &.{})).event;
                try std.testing.expectEqual(accept or pan == 0x1234, result != null);
                if (result) |event| try std.testing.expect(!event.rx.ack_sent);
            }
        }
    }
}

test "both destinationless settings open the MAC filter and a refused version 2 frame is not acknowledged" {
    const is_h2 = @import("portable-host-options").is_h2;
    for ([_]Call{
        .{ .setting = .{ .coordinator = true } },
        if (core.enhanced) .{ .setting = .{ .accept_unaddressed = true } } else .{ .setting = .{ .coordinator = true } },
    }) |setting| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(setting, &.{});
        try scenario.step(.{ .receive = 11 }, &.{});
        const control: Control = .init(is_h2, scenario.mac.auto_ack, scenario.mac.filter);
        try std.testing.expectEqual(1, control.PAN_COORDINATOR);
        try std.testing.expectEqual(@intFromBool(is_h2), control.FILTER_ENHANCE);
        // Another PAN, another short address, another extended address.
        for ([_][]const u8{
            &.{ 0x61, 0xa8, 9, 0x78, 0x56, 1, 0, 2, 0, 0xda },
            &.{ 0x61, 0xa8, 9, 0x34, 0x12, 5, 0, 2, 0, 0xda },
            &.{ 0x61, 0xac, 9, 0x34, 0x12, 9, 9, 9, 9, 9, 9, 9, 9, 2, 0, 0xda },
        }) |bytes| {
            try scenario.step(null, &.{ packet(.read, bytes, 11), latch(.read, .rx_end) });
            try std.testing.expectEqual(null, (try scenario.dispatch(.{ .poll = .drain }, &.{})).event);
            try std.testing.expectEqual(0, scenario.mac.ack_count);
        }
    }
}

test "round 5 the ESP ledger and wire filter agree on implicit secured CSL and level zero" {
    if (!core.enhanced) return error.SkipZigTest;
    const implicit = [_]u8{ 0x69, 0xaa, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 4, 0x0d, 5, 0, 8, 0, 0, 0, 0, 0 };
    for ([_]bool{ false, true }) |level_zero| {
        var request = implicit;
        if (level_zero) request[9] = 8;
        const wire_bytes = if (level_zero) request[0..21] else &request;
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.mac.state.extension().security.keys.install(&step2_keys);
        scenario.ideal.settings.ack_security = .{ .key_index = 1, .counter = 9 };
        try scenario.step(.{ .receive = 11 }, &.{});
        try scenario.step(null, &.{ packet(.read, wire_bytes, 11), latch(.read, .rx_end) });
        if (!level_zero) try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
        const event = (try scenario.dispatch(.{ .poll = .drain }, &.{})).event;
        try std.testing.expectEqual(!level_zero, event != null);
        if (event) |result| try std.testing.expect(result.rx.ack_sent);
        try std.testing.expectEqual(@intFromBool(!level_zero), scenario.mac.ack_count);
    }
}

// ---- step 3: Q, Rw, enhanced A and timed C/T (esp-openthread.md tables 3, 4, 7) ----

const Column = reference.Column;
const all_columns = [_]Column{ .D, .I, .R, .Rw, .Q, .B, .A, .C, .T, .W, .M };
/// A window due at once: its start is no further than the open lead away.
const window_lead = reference.window_lead_us;
const open_window: reference.ReceiveAt = .{ .channel = 15, .start = window_lead, .duration = 10_000 };
const queued_at: u64 = 50_000;
const stage_lead = reference.stage_lead_us;

/// The launch tick of a TX at `queued_at`, and its far stage.
fn tick_of(chained: bool) u64 {
    return queued_at - reference.launch_offset(chained);
}

fn far_of(chained: bool) u64 {
    return tick_of(chained) - stage_lead;
}

fn timed_tx(bytes: []const u8, channel: u8, cca: bool, at_us: u64) Call {
    return .{ .tx = .{
        .bytes = bytes,
        .channel = channel,
        .csma_ca = cca,
        .max_csma_backoffs = 0,
        .max_frame_retries = 0,
        .tx_at_us = at_us,
    } };
}

/// Rw: R serving an open window; Q: a timed TX queued over I.
fn setup_column(scenario: *Scenario, column: Column) !void {
    switch (column) {
        .Rw => {
            try scenario.setup(.I);
            try scenario.step(.{ .receive_at = open_window }, &.{});
        },
        .Q => {
            try scenario.setup(.I);
            try scenario.step(timed_tx(&data, 12, false, queued_at), &.{});
        },
        inline else => |tag| try scenario.setup(@field(Phase, @tagName(tag))),
    }
    try std.testing.expectEqual(column, scenario.ideal.column());
}

fn step3_entry(column: Column, call: Call) !void {
    var scenario: Scenario = .{};
    try setup_column(&scenario, column);
    const script: []const Input = if (column == .A and (call == .sleep or call == .disable or call == .deinit))
        &.{ at(.status, .own_ack), latch(.status, .our_ack) }
    else if (call == .rssi and (column == .R or column == .Rw or column == .B))
        &.{at(.read, .{ .rssi = -69 })}
    else
        &.{};
    scenario.step(call, script) catch |err| {
        std.debug.print("table 4: {s} in {s}\n", .{ call_name(call), @tagName(column) });
        return err;
    };
}

test "step 3 table 4 every entry point in Rw and Q" {
    if (!core.enhanced) return error.SkipZigTest;
    for (std.enums.values(Entry)) |which| {
        if (which != .wrap) for (entry_calls(which)) |call| {
            try step3_entry(.Rw, call);
            try step3_entry(.Q, call);
        };
    }
}

test "step 3 table 4 timed transmit and receive_at in every column" {
    if (!core.enhanced) return error.SkipZigTest;
    for (all_columns) |column| {
        try step3_entry(column, timed_tx(&data, 12, false, queued_at));
        try step3_entry(column, timed_tx(&requesting, 12, true, queued_at));
        try step3_entry(column, .{ .receive_at = open_window });
        try step3_entry(column, .{ .receive_at = .{ .channel = 16, .start = 30_000, .duration = 1_000 } });
        try step3_entry(column, .{ .receive_at = .{} });
    }
}

fn expect_tx(scenario: *Scenario, status: Radio.TxStatus) !void {
    while (true) {
        const reply = try scenario.dispatch(.{ .poll = .drain }, &.{});
        const event = switch (reply) {
            .event => |event| event,
            else => null,
        } orelse {
            std.debug.print("expected tx_done {s}, polled {any}\n", .{ @tagName(status), reply });
            return error.NoTxDone;
        };
        switch (event) {
            // A fault is reported ahead of the FIFO.
            .tx_started, .fault => {},
            .tx_done => |done| return std.testing.expectEqual(status, done.status),
            else => {
                std.debug.print("expected tx_done {s}, polled {any}\n", .{ @tagName(status), event });
                return error.NoTxDone;
            },
        }
    }
}

const direct_tick: u64 = tick_of(false);
const direct_far: u64 = far_of(false);
/// A window that stays open over the whole TX.
const long_window: reference.ReceiveAt = .{ .channel = 15, .start = window_lead, .duration = 200_000 };

/// Q over each base it can wait on: I, R, Rw (with a long window) and A.
const Base = enum { I, R, Rw, A };

fn setup_queued(scenario: *Scenario, base: Base, call: Call) !void {
    switch (base) {
        .I => try scenario.setup(.I),
        .R => try scenario.setup(.R),
        .A => try scenario.setup(.A),
        .Rw => {
            try scenario.setup(.I);
            try scenario.step(.{ .receive_at = long_window }, &.{});
        },
    }
    try scenario.step(call, &.{});
    try std.testing.expectEqual(Column.Q, scenario.ideal.column());
}

test "step 3 table 4 every entry point in Q over R, Rw and A" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]Base{ .R, .Rw, .A }) |base| {
        for (std.enums.values(Entry)) |which| {
            if (which != .wrap) for (entry_calls(which)) |call| {
                var scenario: Scenario = .{};
                try setup_queued(&scenario, base, timed_tx(&data, 12, false, queued_at));
                const script: []const Input = if (base == .A and (call == .sleep or call == .disable or call == .deinit))
                    &.{ at(.status, .own_ack), latch(.status, .our_ack) }
                else if (call == .rssi and base != .I)
                    &.{at(.read, .{ .rssi = -69 })}
                else
                    &.{};
                scenario.step(call, script) catch |err| {
                    std.debug.print("table 4: {s} in Q over {s}\n", .{ call_name(call), @tagName(base) });
                    return err;
                };
            };
        }
    }
}

fn finish_direct(scenario: *Scenario) !void {
    try scenario.step(null, &.{ at(.read, .tx_sfd), latch(.read, .tx_sfd) });
    try scenario.step(null, &.{ at(.read, .tx_end), latch(.read, .tx_end) });
}

test "step 3 table 3 far stage launches from Q over I, R and Rw" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]Base{ .I, .R, .Rw }) |base| {
        for ([_]bool{ false, true }) |chained| for ([_]bool{ false, true }) |idle| {
            // Turning the policy off would end R.
            if (base == .R and !idle) continue;
            var scenario: Scenario = .{};
            try setup_queued(&scenario, base, timed_tx(&data, 12, chained, queued_at));
            if (!idle) try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
            const far = far_of(chained);
            // One microsecond early: still queued.
            try scenario.step(null, &.{at(.mask, .{ .time = far - 1 })});
            try std.testing.expectEqual(Column.Q, scenario.ideal.column());
            try scenario.step(null, &.{at(.mask, .{ .time = far })});
            try std.testing.expectEqual(if (chained) Column.C else Column.T, scenario.ideal.column());
            if (chained) try scenario.step(null, &.{ at(.read, .{ .time = tick_of(true) }), at(.read, .{ .measurement = .{ .peak = -90, .clear = true } }) });
            try finish_direct(&scenario);
            // With the policy false, the open window resumes for what remains
            // (table 3, far stage).
            try std.testing.expectEqual(if (idle) Column.R else if (base == .Rw) Column.Rw else Column.I, scenario.ideal.column());
            try expect_tx(&scenario, .sent);
        };
    }
}

test "step 3 table 3 a launch refused within the margin, in the past, on the wrap and just inside the stage lead" {
    if (!core.enhanced) return error.SkipZigTest;
    // Refused in step 2: less than M ahead at the service.
    for ([_]u64{ reference.launch_margin_us - 1, 0 }) |ahead| {
        var scenario: Scenario = .{};
        try setup_queued(&scenario, .R, timed_tx(&data, 12, false, queued_at));
        try scenario.step(null, &.{at(.mask, .{ .time = direct_tick - ahead })});
        try std.testing.expectEqual(Column.R, scenario.ideal.column());
        try expect_tx(&scenario, .missed);
        try std.testing.expectEqual(@as(?u8, null), scenario.ideal.tokens.get(.tx));
    }
    // Exactly M ahead: armed.
    {
        var scenario: Scenario = .{};
        try setup_queued(&scenario, .I, timed_tx(&data, 12, false, queued_at));
        try scenario.step(null, &.{at(.mask, .{ .time = direct_tick - reference.launch_margin_us })});
        try std.testing.expectEqual(Column.T, scenario.ideal.column());
    }
    // Admitted in the past, and just inside the stage lead: the launch stage
    // runs in the call.
    const inside = reference.launch_offset(false) + stage_lead;
    for ([_]u64{ 10, inside - 1, inside, inside + 1 }) |lead| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(null, &.{at(.mask, .{ .time = 1_000 })});
        try scenario.step(timed_tx(&data, 12, false, 1_000 + lead), &.{});
        if (lead == inside + 1) {
            try std.testing.expectEqual(Column.Q, scenario.ideal.column());
        } else if (lead == 10) {
            try expect_tx(&scenario, .missed);
        } else {
            try std.testing.expectEqual(Column.T, scenario.ideal.column());
            try finish_direct(&scenario);
            try expect_tx(&scenario, .sent);
        }
    }
    // On the clock wrap.
    {
        var scenario: Scenario = .{};
        try scenario.setup(.R);
        const start: u64 = std.math.maxInt(u64) - 1_000;
        try scenario.step(null, &.{at(.mask, .{ .time = start })});
        try scenario.step(timed_tx(&data, 12, false, start +% 5_000), &.{});
        try std.testing.expectEqual(Column.Q, scenario.ideal.column());
        try scenario.step(null, &.{at(.mask, .{ .time = start +% 5_000 -% inside })});
        try std.testing.expectEqual(Column.T, scenario.ideal.column());
        try finish_direct(&scenario);
    }
    // Beyond the horizon.
    {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        const reply = try scenario.dispatch(timed_tx(&data, 12, false, (1 << 31) + 1_000), &.{});
        try std.testing.expectEqual(@as(anyerror, error.InvalidArgument), reply.failure);
    }
}

fn stop_after_launch(scenario: *const Scenario) bool {
    var launched = false;
    for (scenario.mac.trace[0..scenario.mac.trace_len]) |obligation| switch (obligation) {
        .timed_launch => launched = true,
        .stop => if (launched) return true,
        else => {},
    };
    return false;
}

test "step 3 proposal 6 skew check with the overflow latch clear and set, with and without SFD after the STOP" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]bool{ false, true }) |chained| {
        const far = far_of(chained);
        // Within S: armed.
        {
            var scenario: Scenario = .{};
            try setup_queued(&scenario, .R, timed_tx(&data, 12, chained, queued_at));
            try scenario.step(null, &.{ at(.mask, .{ .time = far }), at(.mask, .{ .launch_skew_ticks = reference.launch_skew_ticks }) });
            try std.testing.expectEqual(if (chained) Column.C else Column.T, scenario.ideal.column());
        }
        // Latch clear: stopped before the ramp, `missed`.
        {
            var scenario: Scenario = .{};
            try setup_queued(&scenario, .R, timed_tx(&data, 12, chained, queued_at));
            try scenario.step(null, &.{ at(.mask, .{ .time = far }), at(.mask, .{ .launch_skew_ticks = reference.launch_skew_ticks + 1 }) });
            try std.testing.expectEqual(Column.R, scenario.ideal.column());
            try std.testing.expect(!stop_after_launch(&scenario));
            try expect_tx(&scenario, .missed);
        }
        // Latch set: STOP through the handoff; `missed` without SFD evidence,
        // `failed` with it.
        // Over I, so the first STOP status read is the skew STOP's.
        for ([_]bool{ false, true }) |sfd| {
            var scenario: Scenario = .{};
            try setup_queued(&scenario, .I, timed_tx(&data, 12, chained, queued_at));
            const with_sfd = [_]Input{
                at(.mask, .{ .time = far }), at(.mask, .{ .launch_skew_ticks = reference.launch_skew_ticks + 1 }), at(.mask, .{ .launch_latch = true }),
                at(.status, .tx_sfd),        latch(.status, .tx_sfd),
            };
            try scenario.step(null, if (sfd) &with_sfd else with_sfd[0..3]);
            try std.testing.expectEqual(Column.R, scenario.ideal.column());
            // Reading c: after the call's own STOP, the retirement issues
            // STOP again through the normal handoff.
            try std.testing.expect(stop_after_launch(&scenario));
            try expect_tx(&scenario, if (sfd) .failed else .missed);
        }
    }
}

/// Ends the operation of a base column so the continuation runs.
fn finish_column(scenario: *Scenario, column: Column) !void {
    switch (column) {
        .A => try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) }),
        // The setups' C and T send `requesting`, which waits for an ACK.
        .T, .C => {
            if (column == .C) try scenario.step(null, &.{at(.read, .{ .measurement = .{ .peak = -90, .clear = true } })});
            try finish_direct(scenario);
            try scenario.step(null, &.{ peer(.read, &ack, 11), latch(.read, .peer_ack) });
        },
        .W => try scenario.step(null, &.{ peer(.read, &ack, 11), latch(.read, .peer_ack) }),
        .M => try scenario.step(null, &.{
            at(.read, .{ .measurement = .{ .peak = -28, .clear = true } }), latch(.read, .ed_end),
        }),
        .R => try scenario.step(.{ .setting = .{ .idle = false } }, &.{}),
        .Q => {
            try scenario.step(null, &.{at(.mask, .{ .time = direct_far })});
            try finish_direct(scenario);
        },
        else => {},
    }
}

test "step 3 table 3 window start and end in every column, and the continuation after each operation" {
    if (!core.enhanced) return error.SkipZigTest;
    for (all_columns) |column| for ([_]bool{ true, false }) |idle| {
        if (column == .D) continue;
        var scenario: Scenario = .{};
        try setup_column(&scenario, column);
        const t0 = scenario.ideal.now;
        // A window on another channel that falls due 50 µs from now.
        try scenario.step(.{ .receive_at = .{ .channel = 16, .start = t0 + window_lead + 50, .duration = 60_000 } }, &.{});
        try std.testing.expectEqual(column, scenario.ideal.column());
        try scenario.step(null, &.{at(.mask, .{ .time = t0 + 50 })});
        // I opens it; every other column records it as due (table 3), A only
        // when its terminal is serviced.
        try std.testing.expectEqual(if (column == .I) Column.Rw else column, scenario.ideal.column());
        try std.testing.expect((if (column == .A) scenario.ideal.next else scenario.ideal.current) != null);
        if (!idle) try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
        finish_column(&scenario, column) catch |err| {
            std.debug.print("window continuation after {s}\n", .{@tagName(column)});
            return err;
        };
        // B resumes CSMA. While the policy is true, A returns to the R whose
        // request it served, which keeps its intent, and a TX ends in idle
        // RX. Every other continuation opens the window (R's once idle RX is
        // off: table 3, window start in R).
        const after: Column = switch (column) {
            .B => .B,
            .A, .C, .T, .W, .Q => if (idle) .R else .Rw,
            else => .Rw,
        };
        std.testing.expectEqual(after, scenario.ideal.column()) catch |err| {
            std.debug.print("window continuation after {s}\n", .{@tagName(column)});
            return err;
        };
        // The window end closes it; the continuation serves I.
        try scenario.step(null, &.{at(.mask, .{ .time = t0 + window_lead + 50 + 60_000 })});
        try std.testing.expect(scenario.ideal.current == null);
    };
}

test "step 3 table 3 window end drops the record in every column" {
    if (!core.enhanced) return error.SkipZigTest;
    for (all_columns) |column| {
        if (column == .D) continue;
        var scenario: Scenario = .{};
        try setup_column(&scenario, column);
        const t0 = scenario.ideal.now;
        try scenario.step(.{ .receive_at = .{ .channel = 16, .start = t0 + 50, .duration = 40 } }, &.{});
        try scenario.step(null, &.{at(.mask, .{ .time = t0 + 50 })});
        try scenario.step(null, &.{at(.mask, .{ .time = t0 + 90 })});
        try std.testing.expectEqual(if (column == .Rw) Column.I else column, scenario.ideal.column());
        // Our ACK leaves the end to the service that finds its terminal.
        if (column == .A) {
            try std.testing.expect(scenario.ideal.current != null);
            try finish_column(&scenario, .A);
        }
        try std.testing.expect(scenario.ideal.current == null);
    }
}

test "step 3 table 4 an explicit idle RX request over a window arm outlives the window" {
    if (!core.enhanced) return error.SkipZigTest;
    // What the window arm holds when the request comes.
    const Held = enum { nothing, frame, ack };
    for ([_]bool{ false, true }) |slept| for ([_]bool{ false, true }) |queued| for (std.enums.values(Held)) |held| for ([_]bool{ false, true }) |request| {
        errdefer std.debug.print("{s}, slept {}, queued {}, request {}\n", .{ @tagName(held), slept, queued, request });
        var scenario: Scenario = .{};
        // Enable and Sleep both leave the policy true and idle RX not requested.
        if (slept) {
            try scenario.setup(.R);
            try scenario.step(.sleep, &.{});
        } else try scenario.setup(.I);
        try scenario.step(.{ .receive_at = long_window }, &.{});
        if (queued) try scenario.step(timed_tx(&data, 12, false, queued_at), &.{});
        switch (held) {
            .nothing => {},
            .frame => try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) }),
            .ack => try scenario.step(null, &.{ packet(.read, &requesting, long_window.channel), latch(.read, .rx_end) }),
        }
        const column: Column = if (queued) .Q else if (held == .ack) .A else .Rw;
        try std.testing.expectEqual(column, scenario.ideal.column());
        if (request) try request_idle(&scenario);
        switch (held) {
            .nothing => {},
            .frame => try scenario.step(null, &.{ packet(.read, &data, long_window.channel), latch(.read, .rx_end) }),
            .ack => try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) }),
        }
        if (queued) {
            try std.testing.expectEqual(Column.Q, scenario.ideal.column());
            try scenario.step(null, &.{at(.mask, .{ .time = direct_far })});
            try std.testing.expectEqual(Column.T, scenario.ideal.column());
            try finish_direct(&scenario);
        }
        // Idle RX wins over the open window, and stays when it ends. The
        // timed TX brings it back as the request does.
        const idle = request or queued;
        try std.testing.expectEqual(if (idle) Column.R else Column.Rw, scenario.ideal.column());
        try std.testing.expect(scenario.ideal.current != null);
        try scenario.step(null, &.{at(.mask, .{ .time = long_window.start + long_window.duration })});
        try std.testing.expect(scenario.ideal.current == null);
        try std.testing.expectEqual(if (idle) Column.R else Column.I, scenario.ideal.column());
    };
}

/// Every way a queued timed TX can end without a Close or a fault.
const TimedEnd = enum { sent, acked, pending, no_ack, busy_cca, refused, skew_missed, skew_stopped, blocked };

test "step 3 a timed TX after Sleep restores the idle RX policy at every end" {
    if (!core.enhanced) return error.SkipZigTest;
    for (std.enums.values(TimedEnd)) |end| for ([_]bool{ true, false }) |idle| for ([_]bool{ false, true }) |window| {
        errdefer std.debug.print("{s}, idle {}, window {}\n", .{ @tagName(end), idle, window });
        // Only a window can hold the radio in A while idle RX is off.
        if (end == .blocked and !window) continue;
        var scenario: Scenario = .{};
        try scenario.setup(.R);
        if (!idle) try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
        try scenario.step(.sleep, &.{});
        if (window) try scenario.step(.{ .receive_at = long_window }, &.{});
        const frame: []const u8 = switch (end) {
            .acked, .no_ack => &requesting,
            .pending => &data_request,
            else => &data,
        };
        const chained = end == .busy_cca;
        const far = far_of(chained);
        try scenario.step(timed_tx(frame, 12, chained, queued_at), &.{});
        // Q itself starts no RX.
        try std.testing.expectEqual(Column.Q, scenario.ideal.column());
        try std.testing.expectEqual(if (window) Phase.R else .I, scenario.ideal.phase());
        try std.testing.expect(!scenario.mac.state.idle_requested);
        const far_time = at(.mask, .{ .time = far });
        const skew = at(.mask, .{ .launch_skew_ticks = reference.launch_skew_ticks + 1 });
        switch (end) {
            .refused => try scenario.step(null, &.{at(.mask, .{ .time = tick_of(false) - reference.launch_margin_us + 1 })}),
            .skew_missed => try scenario.step(null, &.{ far_time, skew }),
            .skew_stopped => try scenario.step(null, &.{ far_time, skew, at(.mask, .{ .launch_latch = true }) }),
            .blocked => {
                try scenario.step(null, &.{at(.mask, .{ .time = far - 100 })});
                try scenario.step(null, &.{ packet(.read, &requesting, long_window.channel), latch(.read, .rx_end) });
                try std.testing.expectEqual(Phase.A, scenario.ideal.phase());
                try scenario.step(null, &.{far_time});
                try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
            },
            else => {
                try scenario.step(null, &.{far_time});
                if (chained)
                    try scenario.step(null, &.{reason(.read, .tx_abort, 25)})
                else
                    try finish_direct(&scenario);
            },
        }
        switch (end) {
            .acked, .pending => try scenario.step(null, &.{
                peer(.read, if (end == .pending) &pending_ack else &ack, 12), latch(.read, .peer_ack),
            }),
            .no_ack => try scenario.step(null, &.{reason(.read, .tx_abort, 16)}),
            else => {},
        }
        // Idle RX wins over an open window and a Pending response.
        const after: Column = if (idle or end == .pending) .R else if (window) .Rw else .I;
        try std.testing.expectEqual(after, scenario.ideal.column());
        try std.testing.expectEqual(idle, scenario.mac.state.idle_requested);
        try std.testing.expectEqual(!idle and end == .pending, scenario.mac.state.response != null);
        const status: Radio.TxStatus = switch (end) {
            .sent => .sent,
            .acked, .pending => .acked,
            .no_ack => .no_ack,
            .busy_cca => .channel_access_failure,
            .refused, .skew_missed, .skew_stopped, .blocked => .missed,
        };
        if (end == .blocked) {
            const received = (try scenario.dispatch(.{ .poll = .drain }, &.{})).event.?;
            try std.testing.expect(received == .rx);
        }
        try expect_tx(&scenario, status);
        // A Sleep after the TX ends idle RX again.
        try scenario.step(.sleep, &.{});
        try std.testing.expectEqual(Column.I, scenario.ideal.column());
    };
}

test "step 3 a Close, a false policy or a fault keeps idle RX off after a timed TX" {
    if (!core.enhanced) return error.SkipZigTest;
    const Off = enum { sleep, disable, policy, fault };
    for (std.enums.values(Off)) |off| for ([_]bool{ false, true }) |launched| {
        errdefer std.debug.print("{s}, launched {}\n", .{ @tagName(off), launched });
        var scenario: Scenario = .{};
        try scenario.setup(.R);
        try scenario.step(.sleep, &.{});
        try scenario.step(timed_tx(&data, 12, false, queued_at), &.{});
        if (launched) try scenario.step(null, &.{at(.mask, .{ .time = direct_far })});
        try std.testing.expectEqual(if (launched) Column.T else .Q, scenario.ideal.column());
        try std.testing.expectEqual(launched, scenario.mac.state.idle_requested);
        switch (off) {
            .sleep => try scenario.step(.sleep, &.{}),
            .disable => try scenario.step(.disable, &.{}),
            .fault => try scenario.step(null, &.{at(.read, .{ .fault = .radio_timeout })}),
            .policy => {
                try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
                if (!launched) try scenario.step(null, &.{at(.mask, .{ .time = direct_far })});
                try finish_direct(&scenario);
            },
        }
        const closed = off == .disable or off == .fault;
        try std.testing.expectEqual(if (closed) Column.D else .I, scenario.ideal.column());
        try std.testing.expect(!scenario.mac.state.idle_requested);
        try std.testing.expect(scenario.mac.state.extension().timed.queued == null);
    };
}

test "step 3 table 3 window boundaries after Disable are stale" {
    if (!core.enhanced) return error.SkipZigTest;
    var scenario: Scenario = .{};
    try setup_column(&scenario, .Rw);
    try scenario.step(.{ .receive_at = .{ .channel = 16, .start = 5_000, .duration = 100 } }, &.{});
    try scenario.step(timed_tx(&data, 12, false, queued_at), &.{});
    try scenario.step(.disable, &.{});
    try expect_tx(&scenario, .aborted);
    try scenario.step(null, &.{at(.mask, .{ .time = 5_000 - window_lead })});
    try scenario.step(null, &.{at(.mask, .{ .time = direct_far })});
    try std.testing.expectEqual(Column.D, scenario.ideal.column());
    try std.testing.expect(scenario.ideal.current == null and scenario.ideal.next == null);
}

test "step 3 table 3 Rw hands over to a successor at its open lead, and only within it" {
    if (!core.enhanced) return error.SkipZigTest;
    const end = open_window.start + open_window.duration;
    for ([_]u8{ 15, 16 }) |channel| {
        for ([_]u64{ 0, window_lead - 1, window_lead, window_lead + 1, 1_000 }) |gap| {
            errdefer std.debug.print("channel {d}, gap {d}\n", .{ channel, gap });
            var scenario: Scenario = .{};
            try setup_column(&scenario, .Rw);
            const start = end + gap;
            const due = start - window_lead;
            try scenario.step(.{ .receive_at = .{ .channel = channel, .start = start, .duration = 2_000 } }, &.{});
            const arm = scenario.mac.state.arm;
            if (due > end) {
                // The first window ends by itself, and nothing listens until
                // the second falls due.
                try scenario.step(null, &.{at(.mask, .{ .time = end })});
                try std.testing.expectEqual(Column.I, scenario.ideal.column());
            } else {
                try scenario.step(null, &.{at(.mask, .{ .time = due - 1 })});
                try std.testing.expectEqual(arm, scenario.mac.state.arm);
                try std.testing.expectEqual(@as(u8, 15), scenario.ideal.reception.?.channel);
            }
            try scenario.step(null, &.{at(.mask, .{ .time = due })});
            try std.testing.expectEqual(Column.Rw, scenario.ideal.column());
            try std.testing.expectEqual(core.Phase.R, scenario.mac.state.phase);
            try std.testing.expectEqual(channel, scenario.ideal.reception.?.channel);
            // On its own channel the successor keeps the arm.
            if (due < end) try std.testing.expectEqual(channel == 15, scenario.mac.state.arm == arm);
            try scenario.step(null, &.{at(.mask, .{ .time = start })});
            try std.testing.expectEqual(Column.Rw, scenario.ideal.column());
            try scenario.step(null, &.{at(.mask, .{ .time = start + 2_000 })});
            try std.testing.expectEqual(Column.I, scenario.ideal.column());
        }
    }
}

test "step 3 reading b: a successor that falls due during Q is recorded as current and stays closed until the TX ends" {
    if (!core.enhanced) return error.SkipZigTest;
    // Q over I: the window falls due, is recorded, stays closed.
    {
        var scenario: Scenario = .{};
        try setup_column(&scenario, .Q);
        try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
        try scenario.step(.{ .receive_at = .{ .channel = 16, .start = 20_000, .duration = 60_000 } }, &.{});
        try scenario.step(null, &.{at(.mask, .{ .time = 20_000 - window_lead })});
        try std.testing.expectEqual(Column.Q, scenario.ideal.column());
        try std.testing.expect(scenario.ideal.current != null);
        try std.testing.expectEqual(core.Phase.I, scenario.mac.state.phase);
        try finish_column(&scenario, .Q);
        try std.testing.expectEqual(Column.Rw, scenario.ideal.column());
    }
    // Q over Rw: the open window keeps its own end; a successor stays
    // closed while Q is set, and the open one's end does not open it.
    {
        var scenario: Scenario = .{};
        try setup_column(&scenario, .Rw);
        try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
        try scenario.step(timed_tx(&data, 12, false, queued_at), &.{});
        const end = open_window.start + open_window.duration;
        try scenario.step(.{ .receive_at = .{ .channel = 16, .start = end - 1_000, .duration = 60_000 } }, &.{});
        try scenario.step(null, &.{at(.mask, .{ .time = end - 1_000 - window_lead })});
        try std.testing.expectEqual(Column.Q, scenario.ideal.column());
        try std.testing.expectEqual(@as(u8, 15), scenario.ideal.current.?.channel);
        try scenario.step(null, &.{at(.mask, .{ .time = end })});
        try std.testing.expectEqual(@as(u8, 16), scenario.ideal.current.?.channel);
        try std.testing.expectEqual(core.Phase.I, scenario.mac.state.phase);
        try finish_column(&scenario, .Q);
        try std.testing.expectEqual(Column.Rw, scenario.ideal.column());
        try std.testing.expectEqual(@as(u8, 16), scenario.ideal.reception.?.channel);
    }
}

/// How a frame that owns the window arm ends: delivered with or without an
/// ACK, an RX_DONE that nothing delivers, an abort with or without RX_DONE,
/// or a stop.
const FrameEnd = union(enum) {
    deliver: []const u8,
    deliver_acked: []const u8,
    undelivered: struct { bytes: []const u8, crc: bool },
    abort: u8,
    abort_done: struct { reason: u8, bytes: []const u8 },
    stop: Call,
    launch,
};

const foreign = [_]u8{ 1, 8, 7, 0x34, 0x12, 2, 0 };

const frame_ends = blk: {
    var ends: []const FrameEnd = &.{
        .{ .deliver = &data },
        .{ .deliver_acked = &requesting },
        .{ .deliver_acked = &step2_request },
        .{ .undelivered = .{ .bytes = &foreign, .crc = true } },
        .{ .undelivered = .{ .bytes = &data, .crc = false } },
        .{ .abort = 1 },
        // An SFD after a rejected frame's RX_DONE restarts RX: the finished
        // frame settles by its own content.
        .{ .abort_done = .{ .reason = 9, .bytes = &data } },
        .{ .stop = .sleep },
        .{ .stop = .disable },
        .launch,
    };
    for (2..10) |code| ends = ends ++ [_]FrameEnd{
        .{ .abort = code },
        .{ .abort_done = .{ .reason = code, .bytes = &foreign } },
    };
    break :blk ends;
};

const Successor = enum { none, same_channel, other_channel };

/// Rw at `open_window`'s end with a frame on the arm whose SFD came before
/// it: latched and serviced, or found by the close's guard sample.
fn setup_owned_past_end(scenario: *Scenario, successor: Successor, by_guard: bool) !void {
    const end = open_window.start + open_window.duration;
    try setup_column(scenario, .Rw);
    // No idle RX: it would go before the successor after a TX.
    try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
    if (successor != .none) try scenario.step(.{ .receive_at = .{
        .channel = if (successor == .same_channel) 15 else 16,
        .start = end + 100,
        .duration = 2_000,
    } }, &.{});
    const sfd = [_]Input{ at(.guard, .rx_sfd), latch(.guard, .rx_sfd) };
    const due = if (successor == .none) end else end + 100 - window_lead;
    if (by_guard) {
        try scenario.step(null, &([_]Input{at(.mask, .{ .time = due })} ++ sfd));
    } else try scenario.step(null, &.{ at(.mask, .{ .time = due - 50 }), at(.read, .rx_sfd), latch(.read, .rx_sfd) });
    try scenario.step(null, &.{at(.mask, .{ .time = end })});
    // The frame owns the arm to its END and ACK (table 3, window end in Rw).
    try std.testing.expectEqual(Column.Rw, scenario.ideal.column());
    try std.testing.expectEqual(@as(u8, 15), scenario.ideal.reception.?.channel);
    try std.testing.expectEqual(successor != .none, scenario.ideal.current != null);
}

fn finish_frame(scenario: *Scenario, how: FrameEnd) !void {
    switch (how) {
        .deliver => |bytes| try scenario.step(null, &.{ packet(.read, bytes, 15), latch(.read, .rx_end) }),
        .deliver_acked => |bytes| {
            try scenario.step(null, &.{ packet(.read, bytes, 15), latch(.read, .rx_end) });
            try std.testing.expectEqual(Column.A, scenario.ideal.column());
            try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
        },
        .undelivered => |frame| try scenario.step(null, &.{
            at(.read, .{ .rx_end = .{ .bytes = frame.bytes, .channel = 15, .crc = frame.crc } }), latch(.read, .rx_end),
        }),
        .abort => |code| try scenario.step(null, &.{reason(.read, .rx_abort, code)}),
        .abort_done => |abort| try scenario.step(null, &.{ packet(.read, abort.bytes, 15), latch(.read, .rx_end), reason(.read, .rx_abort, abort.reason) }),
        .stop => |call| try scenario.step(call, &.{}),
        .launch => {
            const at_us = scenario.ideal.now + reference.launch_offset(false) + stage_lead;
            try scenario.step(timed_tx(&data, 12, false, at_us), &.{});
            try std.testing.expectEqual(Column.T, scenario.ideal.column());
            try finish_direct(scenario);
        },
    }
}

test "step 3 table 3 a frame that owns the arm past the window end ends first, then the arm closes" {
    if (!core.enhanced) return error.SkipZigTest;
    for (std.enums.values(Successor)) |successor| {
        for ([_]bool{ false, true }) |by_guard| {
            // On its own channel the successor keeps the arm: no close, no guard.
            if (by_guard and successor == .same_channel) continue;
            for (frame_ends) |how| {
                errdefer std.debug.print("successor {s}, SFD at the guard {}, frame end {any}\n", .{ @tagName(successor), by_guard, how });
                var scenario: Scenario = .{};
                try setup_owned_past_end(&scenario, successor, by_guard);
                try finish_frame(&scenario, how);
                if (how == .stop and how.stop == .disable) {
                    try std.testing.expectEqual(Column.D, scenario.ideal.column());
                    continue;
                }
                // The continuation serves the due window, or nothing listens.
                try std.testing.expectEqual(if (successor == .none) Column.I else Column.Rw, scenario.ideal.column());
                if (successor == .none) {
                    try std.testing.expect(scenario.ideal.reception == null);
                } else {
                    try std.testing.expectEqual(@as(u8, if (successor == .same_channel) 15 else 16), scenario.ideal.reception.?.channel);
                }
            }
        }
    }
}

test "step 3 table 4 a cancelled window's frame ends first, then the arm closes" {
    if (!core.enhanced) return error.SkipZigTest;
    for (frame_ends) |how| {
        errdefer std.debug.print("frame end {any}\n", .{how});
        var scenario: Scenario = .{};
        try setup_column(&scenario, .Rw);
        try scenario.step(.{ .setting = .{ .idle = false } }, &.{});
        try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
        try scenario.step(.{ .receive_at = .{} }, &.{});
        try std.testing.expectEqual(Column.Rw, scenario.ideal.column());
        try finish_frame(&scenario, how);
        try std.testing.expectEqual(if (how == .stop and how.stop == .disable) Column.D else Column.I, scenario.ideal.column());
    }
}

test "step 3 reading b: Q does not keep a successor that a frame of the ended window still holds back" {
    if (!core.enhanced) return error.SkipZigTest;
    // The successor falls due before or after the TX is queued.
    for ([_]bool{ false, true }) |due_in_q| {
        var scenario: Scenario = .{};
        const end = open_window.start + open_window.duration;
        try setup_owned_past_end(&scenario, if (due_in_q) .none else .other_channel, false);
        try scenario.step(timed_tx(&data, 12, false, queued_at), &.{});
        try std.testing.expectEqual(Column.Q, scenario.ideal.column());
        if (due_in_q) {
            try scenario.step(.{ .receive_at = .{ .channel = 16, .start = end + 600, .duration = 60_000 } }, &.{});
            try scenario.step(null, &.{at(.mask, .{ .time = end + 600 })});
        }
        try std.testing.expectEqual(@as(u8, 16), scenario.ideal.current.?.channel);
        try scenario.step(null, &.{reason(.read, .rx_abort, 6)});
        try std.testing.expectEqual(core.Phase.I, scenario.mac.state.phase);
        try finish_column(&scenario, .Q);
        try std.testing.expectEqual(if (due_in_q) Column.Rw else Column.I, scenario.ideal.column());
    }
}

test "step 3 reading a: sleep keeps a window whose start has not been reached" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]Column{ .I, .R, .Rw, .Q, .B, .A, .C, .T, .W, .M }) |column| {
        var scenario: Scenario = .{};
        try setup_column(&scenario, column);
        if (column == .Rw) try scenario.step(null, &.{at(.mask, .{ .time = open_window.start })});
        const t0 = scenario.ideal.now;
        try scenario.step(.{ .receive_at = .{ .channel = 16, .start = t0 + 5_000, .duration = 100 } }, &.{});
        const script: []const Input = if (column == .A) &.{ at(.status, .own_ack), latch(.status, .our_ack) } else &.{};
        try scenario.step(.sleep, script);
        // Kept: Rw's started window ends, the next one stays.
        try std.testing.expect(scenario.ideal.next != null);
        try std.testing.expect(scenario.ideal.current == null);
        try scenario.step(null, &.{at(.mask, .{ .time = t0 + 5_000 - window_lead })});
        try std.testing.expectEqual(Column.Rw, scenario.ideal.column());
    }
    // A due window whose start is still ahead stays due, and opens again.
    {
        var scenario: Scenario = .{};
        try setup_column(&scenario, .Rw);
        try scenario.step(.sleep, &.{});
        try std.testing.expectEqual(Column.Rw, scenario.ideal.column());
        try scenario.step(null, &.{at(.mask, .{ .time = open_window.start })});
        try std.testing.expectEqual(Column.Rw, scenario.ideal.column());
    }
    // So are both when a successor is recorded too, whatever the phase.
    for ([_]Column{ .I, .R, .Rw, .B, .A, .C, .T, .W, .M }) |column| {
        errdefer std.debug.print("two windows, sleep in {s}\n", .{@tagName(column)});
        var scenario: Scenario = .{};
        try setup_column(&scenario, if (column == .Rw) .I else column);
        const t0 = scenario.ideal.now;
        try scenario.step(.{ .receive_at = .{ .channel = 15, .start = t0 + window_lead, .duration = 100 } }, &.{});
        try scenario.step(.{ .receive_at = .{ .channel = 16, .start = t0 + 5_000, .duration = 100 } }, &.{});
        const script: []const Input = if (column == .A) &.{ at(.status, .own_ack), latch(.status, .our_ack) } else &.{};
        try scenario.step(.sleep, script);
        try scenario.step(null, &.{at(.mask, .{ .time = t0 + window_lead })});
        try std.testing.expectEqual(Column.Rw, scenario.ideal.column());
        try std.testing.expectEqual(@as(u8, 15), scenario.ideal.reception.?.channel);
        try scenario.step(null, &.{at(.mask, .{ .time = t0 + window_lead + 100 })});
        try std.testing.expectEqual(Column.I, scenario.ideal.column());
        try scenario.step(null, &.{at(.mask, .{ .time = t0 + 5_000 - window_lead })});
        try std.testing.expectEqual(@as(u8, 16), scenario.ideal.reception.?.channel);
    }
    // A successor that Q held closed past its start is not kept.
    {
        var scenario: Scenario = .{};
        try setup_column(&scenario, .Rw);
        try scenario.step(timed_tx(&data, 12, false, queued_at), &.{});
        try scenario.step(.{ .receive_at = .{ .channel = 16, .start = 5_000, .duration = 60_000 } }, &.{});
        try scenario.step(null, &.{at(.mask, .{ .time = 5_000 })});
        try std.testing.expect(scenario.ideal.next != null);
        try scenario.step(.sleep, &.{});
        try std.testing.expect(scenario.ideal.current == null and scenario.ideal.next == null);
    }
    // A window already started is not kept.
    var scenario: Scenario = .{};
    try setup_column(&scenario, .Rw);
    try scenario.step(null, &.{at(.mask, .{ .time = open_window.start })});
    try scenario.step(.sleep, &.{});
    try std.testing.expect(scenario.ideal.current == null and scenario.ideal.next == null);
}

test "step 3 reading d: a legacy ACK in Q goes through A, and the ACK finishes before the far stage" {
    if (!core.enhanced) return error.SkipZigTest;
    // Well before the far stage: A, then R with Q, then the launch.
    {
        var scenario: Scenario = .{};
        try setup_queued(&scenario, .R, timed_tx(&data, 12, false, queued_at));
        try scenario.step(null, &.{ at(.read, .{ .time = 10_000 }), packet(.read, &requesting, 11), latch(.read, .rx_end) });
        try std.testing.expectEqual(Column.Q, scenario.ideal.column());
        try std.testing.expectEqual(core.Phase.A, scenario.mac.state.phase);
        try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
        try std.testing.expectEqual(core.Phase.R, scenario.mac.state.phase);
        try scenario.step(null, &.{at(.mask, .{ .time = direct_far })});
        try std.testing.expectEqual(Column.T, scenario.ideal.column());
        try finish_direct(&scenario);
        try scenario.step(.{ .poll = .drain }, &.{});
        try expect_tx(&scenario, .sent);
    }
    // Inside the own-ACK air time of the far stage: a legacy ACK is still
    // sent through A (the hardware builds it), the far stage falls in A,
    // and the TX ends `missed` with nothing taken.
    {
        var scenario: Scenario = .{};
        try setup_queued(&scenario, .R, timed_tx(&data, 12, false, queued_at));
        try scenario.step(null, &.{ at(.read, .{ .time = direct_far - 100 }), packet(.read, &requesting, 11), latch(.read, .rx_end) });
        try std.testing.expectEqual(core.Phase.A, scenario.mac.state.phase);
        try scenario.step(null, &.{at(.mask, .{ .time = direct_far })});
        try std.testing.expectEqual(Column.Q, scenario.ideal.column());
        try std.testing.expectEqual(core.Phase.A, scenario.mac.state.phase);
        try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
        try std.testing.expectEqual(Column.R, scenario.ideal.column());
        try scenario.step(.{ .poll = .drain }, &.{});
        try expect_tx(&scenario, .missed);
        try std.testing.expectEqual(@as(?u8, null), scenario.ideal.tokens.get(.tx));
    }
}

test "step 3 table 3 RX_DONE version 2 in Q is ACKed only if the ACK ends before the far stage, and in Rw as R" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]u64{ direct_far - 192 - 4256 - 1, direct_far - 192 - 4256 }) |time| {
        var scenario: Scenario = .{};
        try setup_queued(&scenario, .R, timed_tx(&data, 12, false, queued_at));
        try scenario.step(null, &.{ at(.read, .{ .time = time }), packet(.read, &step2_request, 11), latch(.read, .rx_end) });
        const acked = time < direct_far - 192 - 4256;
        try std.testing.expectEqual(if (acked) core.Phase.A else core.Phase.R, scenario.mac.state.phase);
        if (acked) try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
        const received = (try scenario.dispatch(.{ .poll = .drain }, &.{})).event.?.rx;
        try std.testing.expectEqual(acked, received.ack_sent);
        try std.testing.expectEqual(Column.Q, scenario.ideal.column());
    }
    var scenario: Scenario = .{};
    try setup_column(&scenario, .Rw);
    try scenario.step(null, &.{ at(.read, .{ .time = open_window.start + 90 }), packet(.read, &step2_request, 15), latch(.read, .rx_end) });
    try std.testing.expectEqual(core.Phase.A, scenario.mac.state.phase);
    try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
    try std.testing.expectEqual(Column.Rw, scenario.ideal.column());
    try std.testing.expect((try scenario.dispatch(.{ .poll = .drain }, &.{})).event.?.rx.ack_sent);
}

/// The record a fault in a timed phase leaves: the phase the reducer was in,
/// and whether a timed TX was still queued.
fn expect_timed_record(scenario: *const Scenario, site: core.fault_record.FaultSite, phase: core.Phase, queued: bool) !void {
    if (comptime !core.recording) return;
    const held = scenario.mac.state.peek_fault_record() orelse return error.NoRecord;
    try std.testing.expectEqual(site, held.site);
    try std.testing.expectEqual(phase, held.capture_phase().?);
    try std.testing.expectEqual(queued, held.flags.tx_queued);
}

test "step 3 table 3 faults in Q, Rw and a timed C or T" {
    if (!core.enhanced) return error.SkipZigTest;
    // Q: the queued TX ends `failed` with no counter taken, then the base.
    for ([_]Base{ .I, .R, .Rw }) |base| {
        var scenario: Scenario = .{};
        try setup_queued(&scenario, base, timed_tx(&data, 12, false, queued_at));
        try scenario.step(.{ .notify = 1 }, &.{});
        try scenario.step(null, &.{at(.read, .{ .fault = .radio_timeout })});
        try expect_timed_record(&scenario, .snapshot_failure, if (base == .I) .I else .R, true);
        try std.testing.expect(scenario.ideal.queued == null);
        try std.testing.expect(scenario.ideal.current == null and scenario.ideal.next == null);
        try expect_tx(&scenario, .failed);
        try std.testing.expectEqual(@as(?u8, null), scenario.ideal.tokens.get(.tx));
    }
    // Rw: cancels both windows.
    {
        var scenario: Scenario = .{};
        try setup_column(&scenario, .Rw);
        try scenario.step(.{ .receive_at = .{ .channel = 16, .start = 20_000, .duration = 100 } }, &.{});
        try scenario.step(null, &.{at(.read, .{ .fault = .radio_timeout })});
        try expect_timed_record(&scenario, .snapshot_failure, .R, false);
        try std.testing.expect(scenario.ideal.current == null and scenario.ideal.next == null);
    }
    // Timed C or T after the TIMER0 start write, before TX SFD evidence.
    for ([_]bool{ false, true }) |chained| {
        var scenario: Scenario = .{};
        try setup_queued(&scenario, .I, timed_tx(&data, 12, chained, queued_at));
        try scenario.step(null, &.{at(.mask, .{ .time = far_of(chained) })});
        try scenario.step(null, &.{at(.read, .{ .fault = .radio_timeout })});
        try expect_timed_record(&scenario, .snapshot_failure, if (chained) .C else .T, false);
        try std.testing.expect(!scenario.ideal.launch_route);
        try scenario.step(.{ .notify = 1 }, &.{});
        try expect_tx(&scenario, .failed);
    }
}

test "step 3 table 4 Close of a timed C or T before TX SFD evidence ends it aborted with the counter spent" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]bool{ false, true }) |chained| {
        for ([_]Call{ .sleep, .disable, .deinit }) |call| {
            var scenario: Scenario = .{};
            try setup_queued(&scenario, .R, timed_tx(&data, 12, chained, queued_at));
            try scenario.step(.{ .receive_at = .{ .channel = 16, .start = 60_000, .duration = 100 } }, &.{});
            try scenario.step(null, &.{at(.mask, .{ .time = far_of(chained) })});
            try std.testing.expectEqual(if (chained) Column.C else Column.T, scenario.ideal.column());
            try scenario.step(call, &.{});
            try std.testing.expect(!scenario.ideal.launch_route);
            try std.testing.expectEqual(call == .sleep, scenario.ideal.next != null);
            if (call != .deinit) try expect_tx(&scenario, .aborted);
        }
    }
}

test "step 3 table 3 busy CCA of a timed C, its terminal watchdog and TIMER0 overflow" {
    if (!core.enhanced) return error.SkipZigTest;
    // Busy CCA: `channel_access_failure`, no backoff.
    {
        var scenario: Scenario = .{};
        try setup_queued(&scenario, .I, timed_tx(&data, 12, true, queued_at));
        try scenario.step(null, &.{at(.mask, .{ .time = far_of(true) })});
        try scenario.step(null, &.{ at(.read, .{ .time = tick_of(true) }), reason(.read, .tx_abort, 25) });
        try expect_tx(&scenario, .channel_access_failure);
        try std.testing.expectEqual(Column.R, scenario.ideal.column());
    }
    // The terminal watchdog of a timed T expires at its shifted budget.
    {
        var scenario: Scenario = .{};
        try setup_queued(&scenario, .I, timed_tx(&data, 12, false, queued_at));
        try scenario.step(null, &.{at(.mask, .{ .time = direct_far })});
        try std.testing.expectEqual(direct_tick + reference.terminal_lead(false) + (6 + data.len + 2) * 32 + 320, scenario.ideal.deadline.?);
        try scenario.step(null, &.{ at(.mask, .{ .time = scenario.ideal.deadline.? }), latch(.mask, .watchdog) });
        try expect_timed_record(&scenario, .terminal_watchdog, .T, false);
    }
    // TIMER0 overflow: the MAC started the TX; the SFD is awaited as untimed.
    {
        var scenario: Scenario = .{};
        try setup_queued(&scenario, .I, timed_tx(&data, 12, false, queued_at));
        try scenario.step(null, &.{at(.mask, .{ .time = direct_far })});
        try scenario.step(null, &.{at(.read, .{ .time = direct_tick })});
        try std.testing.expectEqual(Column.T, scenario.ideal.column());
        try finish_direct(&scenario);
        try expect_tx(&scenario, .sent);
    }
}

test "step 3 table 3 a deadline latched at a foreground handoff is serviced before the call's commitment" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]Call{ tx(&data, 12, false, 0), .{ .receive = 11 }, .cca, .{ .scan = .{ .channel = 13, .duration = 400 } }, .sleep }) |call| {
        var scenario: Scenario = .{};
        try setup_queued(&scenario, .I, timed_tx(&data, 12, false, queued_at));
        try scenario.step(null, &.{at(.mask, .{ .time = direct_far - 1 })});
        const reply = scenario.dispatch(call, &.{at(.mask, .{ .time = direct_far })}) catch |err| {
            std.debug.print("handoff before {s}\n", .{call_name(call)});
            return err;
        };
        // An untimed TX in Q is refused before staging, with no handoff
        // (table 4: Busy in Q, as in T).
        if (call == .tx) {
            try std.testing.expectEqual(@as(anyerror, error.Busy), reply.failure);
            continue;
        }
        // A Close seals its handoff without a launch stage: the queued TX
        // ends `aborted` with nothing taken (table 4, sleep in Q).
        if (call == .sleep) {
            try std.testing.expect(scenario.ideal.queued == null);
            try expect_tx(&scenario, .aborted);
            continue;
        }
        // The launch happened before the call, which then saw T.
        var launched = false;
        for (scenario.mac.trace[0..scenario.mac.trace_len]) |obligation| launched = launched or obligation == .timed_launch;
        if (!launched or scenario.ideal.queued != null) {
            std.debug.print("handoff before {s}: launched {} queued {}\n", .{ call_name(call), launched, scenario.ideal.queued != null });
            return error.NoLaunch;
        }
    }
}

/// The next TX result, polled past its start and any fault.
fn next_tx_done(scenario: *Scenario) !Radio.TxDone {
    while (true) {
        const reply = try scenario.dispatch(.{ .poll = .drain }, &.{});
        const event = switch (reply) {
            .event => |event| event,
            else => null,
        } orelse return error.NoTxDone;
        switch (event) {
            .tx_started, .fault => {},
            .tx_done => |done| return done,
            else => return error.NoTxDone,
        }
    }
}

test "TX result timestamps: null on the fault path, zero before any SFD" {
    if (!core.enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    // Q ended by a fault that is not a clock fault, and by Close.
    for ([_]?Call{ null, .sleep, .disable }) |call| {
        var scenario: Scenario = .{};
        try setup_queued(&scenario, .I, timed_tx(&data, 12, false, queued_at));
        if (call) |close| {
            try scenario.step(close, &.{});
        } else try scenario.step(null, &.{at(.read, .{ .fault = .producer_revocation })});
        const done = try next_tx_done(&scenario);
        errdefer std.debug.print("Q ended by {s}\n", .{if (call) |close| call_name(close) else "fault"});
        try equal(if (call == null) Radio.TxStatus.failed else .aborted, done.status);
        try equal(if (call == null) null else @as(?u64, 0), done.timestamp_us);
    }
    // A timed TX in the past: missed, no attempt.
    {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(timed_tx(&data, 12, false, 1), &.{});
        const done = try next_tx_done(&scenario);
        try equal(Radio.TxStatus.missed, done.status);
        try equal(@as(?u64, 0), done.timestamp_us);
    }
}

/// A security abort after an on-air attempt whose SFD was not serviced
/// reports the end-based estimate.
fn expect_abort_estimate(scenario: *Scenario, len: u64) !void {
    const now = scenario.ideal.now + 900;
    try scenario.step(null, &.{ at(.read, .{ .time = now }), at(.read, .tx_end), latch(.read, .tx_end), reason(.read, .tx_abort, 19) });
    const done = try next_tx_done(scenario);
    try std.testing.expectEqual(Radio.TxStatus.failed, done.status);
    try std.testing.expectEqual(@as(?u64, now - (len + 3) * 32), done.timestamp_us);
}

test "TX result timestamps: the end-based estimate of an SFD that was not serviced" {
    if (!core.enhanced) return error.SkipZigTest;
    var scenario: Scenario = .{};
    try scenario.setup(.T);
    try expect_abort_estimate(&scenario, requesting.len);
}

test "TX result timestamps: the end-based estimate of a timed TX" {
    if (!core.enhanced) return error.SkipZigTest;
    var scenario: Scenario = .{};
    try setup_queued(&scenario, .I, timed_tx(&data, 12, false, queued_at));
    try scenario.step(null, &.{at(.mask, .{ .time = direct_far })});
    try std.testing.expectEqual(Column.T, scenario.ideal.column());
    try expect_abort_estimate(&scenario, data.len);
}

fn long_scan(duration: u32) Call {
    return .{ .scan = .{ .channel = 18, .duration = duration } };
}

/// The channel measurement that the last step armed, and its watchdog.
fn armed_measurement(scenario: *const Scenario) !struct { duration: u32, watchdog: u64 } {
    var watchdog: ?u64 = null;
    for (scenario.mac.trace[0..scenario.mac.trace_len]) |obligation| switch (obligation) {
        .watchdog => |deadline| watchdog = deadline,
        .arm_measurement => |arm| return .{ .duration = arm.duration, .watchdog = watchdog orelse return error.Unbounded },
        else => {},
    };
    return error.NoMeasurement;
}

test "an energy scan accepts the longest duration that OpenThread asks for" {
    const longest: u32 = if (core.enhanced) 65_535_000 else Radio.max_portable_scan_us;
    for ([_]u32{ 1, 65_535, 65_536, longest }) |duration| {
        if (duration > longest) continue;
        for ([_]bool{ true, false }) |completes| {
            var scenario: Scenario = .{};
            try scenario.setup(.I);
            const symbols: u64 = std.math.divCeil(u32, duration, 16) catch unreachable;
            const end = scenario.mac.now + 146 + symbols * 16;
            try std.testing.expectEqual(reference.Reply.ok, try scenario.dispatch(long_scan(duration), &.{}));
            var armed = try armed_measurement(&scenario);
            // RX ramp, whole symbols and the base guard.
            try std.testing.expectEqual(scenario.mac.now + 146 + armed.duration + 320, armed.watchdog);
            try std.testing.expectEqual(@min(symbols * 16, 63 * 16), armed.duration);
            if (completes) {
                while (true) {
                    // The clock skips what no test needs of the longest scan.
                    const ended = @max(armed.watchdog - 320, end -| 20_000);
                    try scenario.step(null, &.{
                        at(.read, .{ .time = ended }),
                        at(.read, .{ .measurement = .{ .peak = -61, .clear = false } }),
                        latch(.read, .ed_end),
                    });
                    if (scenario.mac.state.phase != .M) break;
                    armed = try armed_measurement(&scenario);
                    try std.testing.expectEqual(ended + 146 + armed.duration + 320, armed.watchdog);
                }
                try std.testing.expect(scenario.mac.now <= end and scenario.mac.now + 274 > end);
                try expect_scan_result(&scenario, -61);
            } else {
                try scenario.step(null, &.{ at(.read, .{ .time = armed.watchdog }), latch(.read, .watchdog) });
                const reply = try scenario.dispatch(.{ .poll = .drain }, &.{});
                try std.testing.expectEqual(Radio.FaultReason.radio_timeout, reply.event.?.fault.reason);
                try expect_scan_result(&scenario, error.Aborted);
            }
        }
    }
    for ([_]u32{ 0, longest + 1, std.math.maxInt(u32) }) |duration| {
        var scenario: Scenario = .{};
        try scenario.setup(.R);
        try std.testing.expectEqual(
            reference.Reply{ .failure = error.InvalidArgument },
            try scenario.dispatch(long_scan(duration), &.{}),
        );
        try std.testing.expectEqual(.R, scenario.mac.state.phase);
    }
}

// The fixture and the oracle have no coexistence hold, so reason 26 ends the
// scan here. The coex/scan_* reducer tests cover the hold.
test "without a coexistence hold an abort ends an energy scan early or late, once" {
    const duration: u32 = if (core.enhanced) 2_000_000 else Radio.max_portable_scan_us;
    for ([_]u8{ 24, 26 }) |code| for ([_]u32{ 0, 146 + 63 * 16 }) |elapsed| for ([_]u32{ 0, 3 }) |completed| {
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        try scenario.step(long_scan(duration), &.{});
        for (0..completed) |_| try scenario.step(null, &.{
            at(.read, .{ .time = scenario.mac.now + 146 + 63 * 16 }),
            at(.read, .{ .measurement = .{ .peak = -30, .clear = false } }),
            latch(.read, .ed_end),
        });
        try scenario.step(null, &.{
            at(.read, .{ .time = scenario.mac.now + elapsed }),
            // The peak so far does not cover the requested time.
            at(.read, .{ .measurement = .{ .peak = -40, .clear = false } }),
            reason(.read, .rx_abort, code),
        });
        try std.testing.expectEqual(.I, scenario.mac.state.phase);
        try expect_scan_result(&scenario, error.Aborted);
        try std.testing.expectEqual(null, (try scenario.dispatch(.{ .poll = .drain }, &.{})).event);
    };
}

fn expect_scan_result(scenario: *Scenario, expected: Radio.Error!i8) !void {
    const event = (try scenario.dispatch(.{ .poll = .drain }, &.{})).event orelse return error.NoResult;
    try std.testing.expectEqualDeep(if (expected) |peak|
        Radio.Event{ .energy_scan_done = peak }
    else |err|
        Radio.Event{ .energy_scan_failed = err }, event);
}

// ---- RX after a transmission (esp-openthread.md proposal 15) ----

/// The RX intent that a TX on channel 12 finds.
const Prior = enum { off, idle, explicit, window };

/// How that TX ends: untimed, timed, or by a fault.
const Ending = enum {
    sent,
    acked,
    acked_pending,
    no_ack,
    busy_cca,
    exhausted_backoff,
    timed_sent,
    timed_busy_cca,
    missed,
    skew_missed,
    skew_failed,
    fault,
    sent_then_fault,

    fn timed(self: Ending) bool {
        return switch (self) {
            .timed_sent, .timed_busy_cca, .missed, .skew_missed, .skew_failed => true,
            else => false,
        };
    }

    fn status(self: Ending) Radio.TxStatus {
        return switch (self) {
            .sent, .timed_sent, .sent_then_fault => .sent,
            .acked, .acked_pending => .acked,
            .no_ack => .no_ack,
            .busy_cca, .exhausted_backoff, .timed_busy_cca => .channel_access_failure,
            .missed, .skew_missed => .missed,
            .skew_failed, .fault => .failed,
        };
    }
};

fn setup_prior(scenario: *Scenario, prior: Prior) !void {
    try scenario.setup(.I);
    switch (prior) {
        .off, .explicit, .window => try scenario.step(.{ .setting = .{ .idle = false } }, &.{}),
        .idle => try scenario.step(.{ .receive = 11 }, &.{}),
    }
    if (prior == .explicit) try scenario.step(.{ .receive = 14 }, &.{});
    if (prior == .window) try scenario.step(.{ .receive_at = long_window }, &.{});
}

fn with_receive_after(call: Call) Call {
    var changed = call;
    changed.tx.receive_after = true;
    return changed;
}

fn start_ending(scenario: *Scenario, ending: Ending) !void {
    const call = switch (ending) {
        .sent, .fault, .sent_then_fault => tx(&data, 12, false, 0),
        .acked, .no_ack => tx(&requesting, 12, false, 0),
        .acked_pending => tx(&data_request, 12, false, 0),
        .busy_cca => tx(&data, 12, true, 0),
        .exhausted_backoff => tx(&data, 12, true, 1),
        .timed_sent, .missed, .skew_missed, .skew_failed => timed_tx(&data, 12, false, queued_at),
        .timed_busy_cca => timed_tx(&data, 12, true, queued_at),
    };
    try std.testing.expectEqual(reference.Reply.ok, try scenario.dispatch(with_receive_after(call), &.{}));
}

/// Ends the TX of `start_ending` without a call.
fn finish_ending(scenario: *Scenario, ending: Ending) !void {
    const start = scenario.ideal.now;
    switch (ending) {
        .sent => try finish_direct(scenario),
        .acked, .acked_pending => {
            try finish_direct(scenario);
            try scenario.step(null, &.{ peer(.read, if (ending == .acked) &ack else &pending_ack, 12), latch(.read, .peer_ack) });
        },
        .no_ack => {
            try finish_direct(scenario);
            try scenario.step(null, &.{reason(.read, .tx_abort, 16)});
        },
        .busy_cca => try scenario.step(null, &.{reason(.read, .tx_abort, 25)}),
        // A frame owns the backoff arm at both slots and ends after the last.
        .exhausted_backoff => {
            if (scenario.ideal.sender.?.slot == null) return error.NoSlot;
            try scenario.step(null, &.{ at(.read, .rx_sfd), latch(.read, .rx_sfd) });
            while (scenario.ideal.sender.?.slot) |slot|
                try scenario.step(null, &.{at(.mask, .{ .time = slot })});
            try std.testing.expectEqual(Column.B, scenario.ideal.column());
            try scenario.step(null, &.{ packet(.read, &data, 12), latch(.read, .rx_end) });
            const received = (try scenario.dispatch(.{ .poll = .drain }, &.{})).event orelse return error.NoFrame;
            try std.testing.expectEqual(@as(u8, 12), received.rx.channel);
        },
        .timed_sent => {
            try scenario.step(null, &.{at(.mask, .{ .time = direct_far })});
            try finish_direct(scenario);
        },
        .timed_busy_cca => {
            try scenario.step(null, &.{at(.mask, .{ .time = far_of(true) })});
            try scenario.step(null, &.{ at(.read, .{ .time = tick_of(true) }), reason(.read, .tx_abort, 25) });
        },
        .missed => try scenario.step(null, &.{at(.mask, .{ .time = direct_tick })}),
        .skew_missed, .skew_failed => {
            // Under a stopped arm the SFD would answer to its STOP.
            const late = [_]Input{
                at(.mask, .{ .time = direct_far }), at(.mask, .{ .launch_skew_ticks = reference.launch_skew_ticks + 1 }), at(.mask, .{ .launch_latch = ending == .skew_failed }),
                at(.status, .tx_sfd),               latch(.status, .tx_sfd),
            };
            try scenario.step(null, if (ending == .skew_failed) &late else late[0..3]);
        },
        .fault => try scenario.step(null, &.{at(.read, .{ .fault = .radio_timeout })}),
        .sent_then_fault => try scenario.step(null, &.{
            at(.read, .{ .time = start + 500 }), at(.read, .tx_end), latch(.read, .tx_end), at(.read, .{ .fault = .radio_timeout }),
        }),
    }
}

/// An ordinary arm on `channel` for idle RX, or no arm but a window's.
fn expect_listening(scenario: *const Scenario, channel: ?u8) !void {
    const state = &scenario.mac.state;
    if (channel) |wanted| {
        try std.testing.expectEqual(core.Phase.R, state.phase);
        try std.testing.expectEqual(wanted, state.data.?.channel);
        try std.testing.expectEqual(.ordinary, state.data.?.origin);
        try std.testing.expectEqual(Radio.State.receive, state.logical_state());
    } else if (state.data) |arm| {
        try std.testing.expectEqual(.window, arm.origin);
    } else {
        try std.testing.expectEqual(core.Phase.I, state.phase);
    }
}

test "receive after a TX starts idle RX on the TX channel at every terminal, whatever the RX intent was" {
    if (!core.enhanced) return error.SkipZigTest;
    for (std.enums.values(Prior)) |prior| for (std.enums.values(Ending)) |ending| {
        // The skew STOP under a listening arm is another STOP's evidence.
        if (ending == .skew_failed and prior != .off) continue;
        errdefer std.debug.print("{s} after {s}\n", .{ @tagName(ending), @tagName(prior) });
        var scenario: Scenario = .{};
        try setup_prior(&scenario, prior);
        try start_ending(&scenario, ending);
        try std.testing.expectEqual(prior == .idle, scenario.mac.state.settings().idle);
        try finish_ending(&scenario, ending);
        const state = &scenario.mac.state;
        if (ending == .fault or ending == .sent_then_fault) {
            // No RX survives a fault, and Enable starts none.
            try std.testing.expectEqual(core.Phase.D, state.phase);
            try std.testing.expectEqual(ending == .sent_then_fault or prior == .idle, state.settings().idle);
            try expect_tx(&scenario, ending.status());
            try scenario.step(.{ .enable = true }, &.{});
            try expect_listening(&scenario, null);
            continue;
        }
        try expect_listening(&scenario, 12);
        try std.testing.expect(state.settings().idle);
        try std.testing.expect(state.explicit == null and state.response == null);
        try expect_tx(&scenario, ending.status());
        // A receive window waits for idle RX to end.
        try std.testing.expectEqual(prior == .window, state.extension().timed.current != null);
        // It stays on: one frame does not end it.
        try scenario.step(null, &.{ packet(.read, &data, 12), latch(.read, .rx_end) });
        try expect_listening(&scenario, 12);
    };
}

test "a poll that finds a TX's end serves it and starts receive after it" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]Prior{ .off, .idle }) |prior| for ([_]Ending{ .sent, .no_ack }) |ending| {
        errdefer std.debug.print("{s} after {s}\n", .{ @tagName(ending), @tagName(prior) });
        var scenario: Scenario = .{};
        try setup_prior(&scenario, prior);
        try start_ending(&scenario, ending);
        try scenario.step(null, &.{ at(.read, .tx_sfd), latch(.read, .tx_sfd) });
        const started = (try scenario.dispatch(.{ .poll = .drain }, &.{})).event orelse return error.NoStart;
        try std.testing.expect(started == .tx_started);
        const end = [_]Input{ at(.read, .tx_end), latch(.read, .tx_end) };
        if (ending == .no_ack) try scenario.step(null, &end);
        // The interrupt has not run when the poll reads the MAC.
        const polled = try scenario.dispatch(.{ .poll = .drain }, if (ending == .no_ack) &.{reason(.read, .tx_abort, 16)} else &end);
        const event = polled.event orelse return error.NoTxDone;
        try std.testing.expectEqual(ending.status(), event.tx_done.status);
        try expect_listening(&scenario, 12);
    };
}

test "a call after the terminal finds ordinary idle RX" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]Call{ .sleep, .disable, .{ .setting = .{ .idle = false } }, .{ .setting = .{ .idle = true } }, .{ .receive = 14 }, tx(&data, 13, false, 0) }) |call| {
        for ([_]Prior{ .off, .window }) |prior| {
            errdefer std.debug.print("{s} after {s}\n", .{ call_name(call), @tagName(prior) });
            var scenario: Scenario = .{};
            try setup_prior(&scenario, prior);
            try start_ending(&scenario, .acked);
            try finish_ending(&scenario, .acked);
            try expect_tx(&scenario, .acked);
            try scenario.step(call, &.{});
            const state = &scenario.mac.state;
            switch (call) {
                .disable => try std.testing.expectEqual(core.Phase.D, state.phase),
                .sleep => try expect_listening(&scenario, null),
                .receive => try expect_listening(&scenario, 14),
                .tx => {
                    // This TX asks for nothing, and idle RX is still on.
                    try finish_direct(&scenario);
                    try expect_listening(&scenario, 12);
                },
                .setting => |setting| try expect_listening(&scenario, if (setting.idle) 12 else null),
                else => unreachable,
            }
        }
    }
}

test "sleep, disable and set_rx_on_when_idle supersede receive after a TX, other calls do not" {
    if (!core.enhanced) return error.SkipZigTest;
    const calls = [_]Call{
        .{ .setting = .{ .idle = false } },
        .{ .setting = .{ .idle = true } },
        .sleep,
        .disable,
        .{ .setting = .{ .power = 3 } },
        .{ .setting = .{ .pan = 0x1234 } },
        .{ .receive = 14 },
        .{ .receive_at = .{ .channel = 16, .start = 900_000, .duration = 1_000 } },
        .{ .poll = .drain },
    };
    for (calls) |call| for (std.enums.values(Prior)) |prior| for (std.enums.values(Ending)) |ending| {
        if (ending == .skew_failed and prior != .off) continue;
        if (ending == .fault or ending == .sent_then_fault) continue;
        errdefer std.debug.print("{s} before {s} after {s}\n", .{ call_name(call), @tagName(ending), @tagName(prior) });
        var scenario: Scenario = .{};
        try setup_prior(&scenario, prior);
        try start_ending(&scenario, ending);
        const reply = try scenario.dispatch(call, &.{});
        const state = &scenario.mac.state;
        switch (call) {
            .sleep, .disable => {
                // It ends the TX and leaves the policy.
                try std.testing.expectEqual(prior == .idle, state.settings().idle);
                if (call == .disable) {
                    try std.testing.expectEqual(core.Phase.D, state.phase);
                } else try expect_listening(&scenario, null);
                try expect_tx(&scenario, .aborted);
                continue;
            },
            .receive => try std.testing.expectEqual(reference.Reply{ .failure = error.Busy }, reply),
            .poll => {},
            else => try std.testing.expectEqual(reference.Reply.ok, reply),
        }
        try finish_ending(&scenario, ending);
        if (call != .setting or call.setting != .idle) {
            try expect_listening(&scenario, 12);
            try std.testing.expect(state.settings().idle);
            continue;
        }
        try std.testing.expectEqual(call.setting.idle, state.settings().idle);
        if (!call.setting.idle and ending == .acked_pending) {
            try std.testing.expectEqual(.response, state.data.?.origin);
            try std.testing.expectEqual(@as(?u8, 12), state.response);
        } else try expect_listening(&scenario, switch (prior) {
            // The policy was already false, so the call leaves an explicit
            // request as it leaves one without a TX.
            .explicit => 14,
            .off, .idle, .window => if (call.setting.idle) 11 else null,
        });
    };
}

test "a Close that settles an earned terminal applies no receive after it" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]Call{ .sleep, .disable, .deinit, .{ .setting = .{ .idle = false } }, .{ .setting = .{ .idle = true } } }) |call| {
        for ([_]Prior{ .off, .idle }) |prior| for ([_]bool{ false, true }) |waits| {
            errdefer std.debug.print("{s} after {s}, ACK wait {}\n", .{ call_name(call), @tagName(prior), waits });
            var scenario: Scenario = .{};
            try setup_prior(&scenario, prior);
            if (waits) {
                // W ends `no_ack` in the Close.
                try start_ending(&scenario, .no_ack);
                try finish_direct(&scenario);
                try std.testing.expectEqual(Column.W, scenario.ideal.column());
                try scenario.step(call, &.{});
            } else {
                // The hardware latched the end before the call.
                try start_ending(&scenario, .sent);
                try scenario.step(call, &.{ at(.read, .tx_end), latch(.read, .tx_end) });
            }
            const state = &scenario.mac.state;
            if (call == .setting) {
                try std.testing.expectEqual(call.setting.idle, state.settings().idle);
                if (!waits) try expect_listening(&scenario, if (call.setting.idle) 11 else null);
                continue;
            }
            try std.testing.expectEqual(prior == .idle, state.settings().idle);
            try std.testing.expect(state.data == null);
        };
    }
}

test "a retry and a backoff do not start receive after a TX" {
    if (!core.enhanced) return error.SkipZigTest;
    var scenario: Scenario = .{};
    try setup_prior(&scenario, .off);
    var call = with_receive_after(tx(&requesting, 12, true, 2));
    call.tx.max_frame_retries = 1;
    try scenario.step(call, &.{});
    const state = &scenario.mac.state;
    for ([_]bool{ true, false }) |busy| {
        try scenario.step(null, &.{latch(.read, .deadline)});
        if (busy) {
            // A busy assessment waits for another slot.
            try scenario.step(null, &.{reason(.read, .tx_abort, 25)});
            try std.testing.expectEqual(Column.B, scenario.ideal.column());
            try std.testing.expect(!state.settings().idle);
            try scenario.step(null, &.{latch(.read, .deadline)});
        }
        try std.testing.expectEqual(Column.C, scenario.ideal.column());
        try std.testing.expect(!state.settings().idle and !state.idle_requested);
        try scenario.step(null, &.{ at(.read, .tx_end), latch(.read, .tx_end), reason(.read, .tx_abort, 16) });
    }
    try expect_listening(&scenario, 12);
    try expect_tx(&scenario, .no_ack);
}

test "receive after a TX waits for a free RX slot and starts at the poll that frees it" {
    if (!core.enhanced) return error.SkipZigTest;
    var scenario: Scenario = .{};
    try scenario.setup(.R);
    while (scenario.ideal.len < 14)
        try scenario.step(null, &.{ packet(.read, &data, 11), latch(.read, .rx_end) });
    try start_ending(&scenario, .sent);
    try finish_ending(&scenario, .sent);
    const state = &scenario.mac.state;
    try std.testing.expect(state.data == null);
    try std.testing.expectEqual(core.Phase.R, state.phase);
    // The first poll lends a slot and returns none.
    try scenario.step(.{ .poll = .drain }, &.{});
    try scenario.step(.{ .poll = .drain }, &.{});
    try expect_listening(&scenario, 12);
}

/// The arm that a queued TX on channel 12 finds still listening.
const QuietArm = enum { idle, idle_same_channel, explicit, explicit_same_channel, window, window_same_channel, response, response_same_channel };

fn setup_quiet_arm(scenario: *Scenario, which: QuietArm) !void {
    const same = switch (which) {
        .idle_same_channel, .explicit_same_channel, .window_same_channel, .response_same_channel => true,
        else => false,
    };
    const channel: u8 = if (same) 12 else 15;
    switch (which) {
        .idle, .idle_same_channel => {
            try scenario.setup(.I);
            try scenario.step(.{ .receive = channel }, &.{});
        },
        .explicit, .explicit_same_channel => {
            try setup_prior(scenario, .off);
            try scenario.step(.{ .receive = channel }, &.{});
        },
        .window, .window_same_channel => {
            try setup_prior(scenario, .off);
            try scenario.step(.{ .receive_at = .{ .channel = channel, .start = window_lead, .duration = 200_000 } }, &.{});
        },
        .response, .response_same_channel => {
            try setup_prior(scenario, .off);
            try scenario.step(tx(&data_request, channel, false, 0), &.{});
            try finish_direct(scenario);
            try scenario.step(null, &.{ peer(.read, &pending_ack, channel), latch(.read, .peer_ack) });
            while ((try scenario.dispatch(.{ .poll = .drain }, &.{})).event != null) {}
            try std.testing.expectEqual(.response, scenario.mac.state.data.?.origin);
        },
    }
    try std.testing.expectEqual(channel, scenario.mac.state.data.?.channel);
    try scenario.step(with_receive_after(timed_tx(&data, 12, false, queued_at)), &.{});
    try std.testing.expectEqual(Column.Q, scenario.ideal.column());
}

/// The far stage passes under an arm that a park's restore started, so the
/// TX ends `missed` without the launch stage that would retire the arm.
fn miss_under_arm(scenario: *Scenario) !void {
    scenario.ideal.far_blocked = true;
    scenario.mac.state.extension().timed.far_blocked = true;
    try scenario.step(null, &.{at(.mask, .{ .time = direct_far })});
    try std.testing.expectEqual(null, scenario.ideal.queued);
}

test "a queued TX that is missed under a listening arm keeps only an ordinary arm on its channel" {
    if (!core.enhanced) return error.SkipZigTest;
    for (std.enums.values(QuietArm)) |which| {
        errdefer std.debug.print("quiet arm {s}\n", .{@tagName(which)});
        var scenario: Scenario = .{};
        try setup_quiet_arm(&scenario, which);
        const arm = scenario.mac.state.arm;
        try miss_under_arm(&scenario);
        try expect_listening(&scenario, 12);
        const kept = which == .idle_same_channel or which == .explicit_same_channel;
        try std.testing.expectEqual(kept, arm == scenario.mac.state.arm);
        try expect_tx(&scenario, .missed);
        // An explicit request does not end idle RX with its first frame.
        try scenario.step(null, &.{ packet(.read, &data, 12), latch(.read, .rx_end) });
        try expect_listening(&scenario, 12);
    }
}

test "a frame that owns the arm at a missed TX ends first, then idle RX starts on the TX channel" {
    if (!core.enhanced) return error.SkipZigTest;
    for (std.enums.values(QuietArm)) |which| {
        for ([_]enum { delivered, acked, rejected }{ .delivered, .acked, .rejected }) |end| {
            errdefer std.debug.print("owned arm {s}, frame {s}\n", .{ @tagName(which), @tagName(end) });
            var scenario: Scenario = .{};
            try setup_quiet_arm(&scenario, which);
            const channel = scenario.mac.state.data.?.channel;
            try scenario.step(null, &.{ at(.mask, .{ .time = direct_far - 50 }), at(.read, .rx_sfd), latch(.read, .rx_sfd) });
            try miss_under_arm(&scenario);
            try std.testing.expectEqual(channel, scenario.mac.state.data.?.channel);
            try std.testing.expect(scenario.mac.state.data.?.owned);
            const bytes: []const u8 = switch (end) {
                .delivered => &data,
                .acked => &requesting,
                .rejected => &foreign,
            };
            try scenario.step(null, &.{ packet(.read, bytes, channel), latch(.read, .rx_end) });
            if (end == .acked) {
                try std.testing.expectEqual(Column.A, scenario.ideal.column());
                try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) });
            }
            try expect_listening(&scenario, 12);
        }
    }
}

test "a Close finds the arm of a response window that ended in its own service or under a frame" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]Call{ .sleep, .disable, .deinit }) |call| for ([_]bool{ false, true }) |under_frame| {
        errdefer std.debug.print("{s}, under a frame {}\n", .{ call_name(call), under_frame });
        var scenario: Scenario = .{};
        try start_response(&scenario);
        while ((try scenario.dispatch(.{ .poll = .drain }, &.{})).event != null) {}
        const until = scenario.ideal.window.?.until;
        if (under_frame) {
            try scenario.step(null, &.{ at(.mask, .{ .time = until - 50 }), at(.read, .rx_sfd), latch(.read, .rx_sfd) });
            try scenario.step(null, &.{at(.mask, .{ .time = until })});
            try std.testing.expect(scenario.mac.state.data != null and scenario.mac.state.response == null);
            try scenario.step(call, &.{reason(.read, .rx_abort, 5)});
        } else try scenario.step(call, &.{at(.mask, .{ .time = until })});
        try std.testing.expect(scenario.ideal.retired_other_arm);
        try std.testing.expect(scenario.mac.state.data == null);
    };
}

/// The samples of one dispatch that can find a frame's END.
const EndSample = enum {
    service,
    decision,
    guard,

    fn point(sample: EndSample) Point {
        return switch (sample) {
            .service => .read,
            .decision => .decision,
            .guard => .guard,
        };
    }
};

/// A reception on channel 11, or in the window, for `column`.
fn open_receiver(scenario: *Scenario, column: Column) !void {
    switch (column) {
        .R => try scenario.step(.{ .receive = 11 }, &.{}),
        .Rw => try scenario.step(.{ .receive_at = open_window }, &.{}),
        .B => try scenario.step(tx(&data, 11, true, 2), &.{}),
        .Q => {
            try scenario.step(.{ .receive = 11 }, &.{});
            try scenario.step(timed_tx(&data, 12, false, queued_at), &.{});
        },
        else => unreachable,
    }
}

/// One END in `column`, `late` microseconds past the limit of its answer or
/// just within it, and `after`, which the MAC latches once the step is over.
fn ack_step_case(column: Column, sample: EndSample, bytes: []const u8, keyed: bool, late: u64, after: ?Input) !void {
    var scenario: Scenario = .{};
    try scenario.setup(.I);
    if (keyed) {
        try scenario.mac.state.extension().security.keys.install(&step2_keys);
        scenario.ideal.settings.ack_security = .{ .key_index = 1, .counter = 9 };
    }
    try open_receiver(&scenario, column);
    const point = sample.point();
    const legacy = bytes[1] >> 4 & 3 < 2;
    const secured = bytes[0] & 8 != 0;
    const answered = legacy or !secured or keyed;
    const now = scenario.ideal.now + 60;
    // The END is dated from the service's entry, or from the sample before.
    const limit = now + if (sample == .service) @as(u64, 128 - 64) else 128 - 8;
    var script: [8]Input = undefined;
    var len: usize = 0;
    const inputs = [_]?Input{
        at(.mask, .{ .time = now }),
        packet(point, bytes, if (column == .Rw) 15 else 11),
        latch(point, .rx_end),
        if (!answered) null else if (legacy) at(.after_read, .{ .time = limit + late }) else at(.ack_dma, .{ .time = limit + late }),
        after,
        if (sample == .service or (!legacy and (!answered or late != 0))) null else at(.status, .own_ack),
        if (sample == .service or (!legacy and (!answered or late != 0))) null else latch(.status, .our_ack),
    };
    for (inputs) |input| if (input) |one| {
        script[len] = one;
        len += 1;
    };
    const counter = scenario.mac.state.extension().security.keys.lookup(1);
    const next = if (counter) |key| key.next else 0;
    const clean = scenario.mac.witness.clean;
    try scenario.step(if (sample == .service) null else .sleep, script[0..len]);
    const notified = !legacy and answered and late == 0;
    try std.testing.expectEqual(@intFromBool(notified or legacy), scenario.mac.ack_count);
    if (notified) try std.testing.expect(scenario.mac.witness.clean > clean);
    if (sample == .service and (notified or legacy)) {
        try std.testing.expectEqual(core.Phase.A, scenario.mac.state.phase);
        // Whatever came after the step is still there for this service.
        if (after == null)
            try scenario.step(null, &.{ at(.read, .own_ack), latch(.read, .our_ack) })
        else
            try scenario.step(null, &.{});
    }
    const received = (try scenario.dispatch(.{ .poll = .drain }, &.{})).event.?.rx;
    try std.testing.expectEqual((notified or legacy) and after == null, received.ack_sent);
    if (!legacy and secured and keyed) {
        try std.testing.expectEqual(9, received.ack_security.?.frame_counter);
        try std.testing.expectEqual(next + 1, scenario.mac.state.extension().security.keys.lookup(1).?.next);
    } else try std.testing.expectEqual(null, received.ack_security);
}

test "proposal 17 the oracle and the reducer end every ACK alike, in each receiver and at each sample" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]Column{ .R, .Rw, .B, .Q }) |column| for (std.enums.values(EndSample)) |sample| for (0..4) |kind| for ([_]u64{ 0, 1 }) |late| {
        const bytes: []const u8 = switch (kind) {
            0 => &data_request,
            1 => &step2_request,
            else => &step2_secured_request,
        };
        const unanswered = kind == 3;
        if (unanswered and late != 0) continue;
        // The fixture has no boundary between the sample and a legacy
        // frame's check in a decision or a guard.
        if (kind == 0 and sample != .service) continue;
        errdefer std.debug.print("{t} {t} kind {d} late {d}\n", .{ column, sample, kind, late });
        try ack_step_case(column, sample, bytes, !unanswered, late, null);
        // A coexistence loss of the ACK between the step and the clear.
        if (sample == .service and kind != 0 and late == 0 and !unanswered)
            try ack_step_case(column, sample, bytes, true, 0, reason(.clear, .rx_abort, 18));
    };
}

test "proposal 17 the oracle and the reducer end a frame whose END already shows its ACK alike" {
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]Column{ .R, .Rw, .B, .Q }) |column| for (std.enums.values(EndSample)) |sample| for (0..4) |kind| {
        errdefer std.debug.print("{t} {t} kind {d}\n", .{ column, sample, kind });
        const legacy = kind == 0;
        const bytes: []const u8 = switch (kind) {
            0 => &data_request,
            1 => &step2_request,
            else => &step2_secured_request,
        };
        var scenario: Scenario = .{};
        try scenario.setup(.I);
        if (kind != 3) {
            try scenario.mac.state.extension().security.keys.install(&step2_keys);
            scenario.ideal.settings.ack_security = .{ .key_index = 1, .counter = 9 };
        }
        try open_receiver(&scenario, column);
        const point = sample.point();
        const script = [_]Input{
            packet(point, bytes, if (column == .Rw) 15 else 11),
            at(point, .own_ack),
            latch(point, .rx_end),
            latch(point, .our_ack),
        };
        try scenario.step(if (sample == .service) null else .sleep, if (legacy) &script else &.{ script[0], script[2], script[3] });
        // The MAC sends a legacy ACK by itself. Nobody has sent the other.
        var frame: ?Radio.RxFrame = null;
        var faulted = false;
        while ((try scenario.dispatch(.{ .poll = .drain }, &.{})).event) |event| switch (event) {
            .rx => |received| frame = received,
            .fault => faulted = true,
            else => {},
        };
        try std.testing.expectEqual(legacy, frame.?.ack_sent);
        try std.testing.expectEqual(null, frame.?.ack_security);
        try std.testing.expectEqual(!legacy, faulted);
    };
}
