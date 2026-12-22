const std = @import("std");
pub const names = [_][]const u8{ "join", "unicast", "group_broadcast", "custom", "write_report", "get_set", "parent_loss", "factory_reset", "unicast_after_loss", "group_id", "broadcast_endpoint", "wildcard_profile", "on_off_endpoints" };
pub const Results = struct {
    pass: [names.len]bool = @splat(false),
    pub fn count(self: Results) usize {
        var n: usize = 0;
        for (self.pass) |ok| n += @intFromBool(ok);
        return n;
    }
};
pub fn due(elapsed: u32, seconds: u32) bool {
    return elapsed >= seconds * 1000;
}
pub fn outage(elapsed: u32) bool {
    for ([_]u32{ 60, 140, 220 }) |s| if (due(elapsed, s) and !due(elapsed, s + 20)) return true;
    return false;
}
test "all three outages have twenty second windows and sixty second recovery gaps" {
    for ([_]u32{ 60, 140, 220 }) |s| {
        try std.testing.expect(!outage(s * 1000 - 1));
        try std.testing.expect(outage(s * 1000));
        try std.testing.expect(outage((s + 20) * 1000 - 1));
        try std.testing.expect(!outage((s + 20) * 1000));
    }
    try std.testing.expect(!outage(480000));
}
test "verdict totals include every failure and do not double count repeated evidence" {
    var r: Results = .{};
    try std.testing.expectEqual(@as(usize, 0), r.count());
    r.pass[0] = true;
    r.pass[0] = true;
    try std.testing.expectEqual(@as(usize, 1), r.count());
    r.pass = @splat(true);
    try std.testing.expectEqual(names.len, r.count());
}

/// The coordinator's unicast Toggles go at 8, 14, 270 and 278 s on its own
/// clock, and each window ends when the next stimulus that can change the
/// sleepy's On/Off goes out: 14, 20 (the sleepy's group Toggle changes the
/// coordinator only), 278, and 286, which closes the last window early, before
/// the 0xffff broadcast at `broadcast_at`.
pub const unicast_ends = [_]u16{ 14, 20, 278, 286 };

/// The sleepy's change count after each unicast Toggle, judged on the
/// coordinator's clock alone. Toggle i's window opens at its successful
/// Default Response, which the sleepy sends after it toggled, and closes at
/// `unicast_ends[i]`, before the coordinator sends the next Toggle. Every
/// evidence response received in it must count i + 1 changes, and at least
/// one must arrive. The sleepy's own clock, set from the first probe it
/// received, runs a second or two behind, so its stamp cannot place a
/// response before or after a Toggle.
pub const UnicastCounts = struct {
    open: ?usize = null,
    seen: [unicast_ends.len]bool = @splat(false),
    wrong: [unicast_ends.len]bool = @splat(false),
    pub fn acknowledged(self: *UnicastCounts, index: usize, seconds: u16) void {
        if (seconds < unicast_ends[index]) self.open = index;
    }
    pub fn observe(self: *UnicastCounts, changes: u8, seconds: u16) void {
        const i = self.open orelse return;
        if (seconds >= unicast_ends[i]) {
            self.open = null;
            return;
        }
        self.seen[i] = true;
        if (changes != i + 1) self.wrong[i] = true;
    }
    pub fn passed(self: UnicastCounts, index: usize) bool {
        return self.seen[index] and !self.wrong[index];
    }
    pub fn all(self: UnicastCounts) [unicast_ends.len]bool {
        var out: [unicast_ends.len]bool = undefined;
        for (&out, 0..) |*ok, i| ok.* = self.passed(i);
        return out;
    }
};
test "the second bench run's first unicast passes on the coordinator's clock" {
    // Default Response at 8 s; evidence at 9 to 13 s counts one change. The
    // sleepy stamped the response after the 14 s Toggle 13, which put it in
    // Toggle 0's window on the sleepy's clock.
    var counts: UnicastCounts = .{};
    counts.acknowledged(0, 8);
    for (9..14) |s| counts.observe(1, @intCast(s));
    counts.observe(2, 14);
    counts.acknowledged(1, 14);
    for (15..20) |s| counts.observe(2, @intCast(s));
    counts.observe(2, 21);
    try std.testing.expect(counts.passed(0));
    try std.testing.expect(counts.passed(1));
    try std.testing.expect(!counts.passed(2));
}
test "a unicast count fails on a wrong count, no evidence, or a late Default Response" {
    var wrong: UnicastCounts = .{};
    wrong.acknowledged(0, 8);
    wrong.observe(1, 9);
    wrong.observe(0, 10);
    try std.testing.expect(!wrong.passed(0));

    var none: UnicastCounts = .{};
    none.acknowledged(2, 270);
    none.observe(3, 278);
    try std.testing.expect(!none.passed(2));

    // A response before the Default Response is not evidence.
    var early: UnicastCounts = .{};
    early.observe(0, 9);
    early.acknowledged(3, 286);
    early.observe(4, 287);
    try std.testing.expect(!early.passed(0));
    try std.testing.expect(!early.passed(3));
}

/// The coordinator's Toggle to the API's default broadcast (`.broadcast =
/// .{}`, 0xffff) goes at `broadcast_at` on its clock, after the last unicast
/// window and before the sleepy's factory reset at 300 s. It is recorded, not
/// counted, until a bench run shows what a sleepy child receives.
pub const broadcast_at: u16 = 290;
pub const broadcast_end: u16 = 298;
/// The sleepy samples its change count at these seconds on its own clock,
/// which runs a second or two behind the coordinator's.
pub const broadcast_sleepy_before: u16 = 287;
pub const broadcast_sleepy_after: u16 = 299;

/// The coordinator's record of its 0xffff Toggle: the sleepy's change count in
/// the last evidence response before the send and the last one in the window,
/// the coordinator's own On/Off changes across the window, and any Default
/// Response from the sleepy in it.
pub const BroadcastRecord = struct {
    sent: bool = false,
    peer_before: ?u8 = null,
    peer_after: ?u8 = null,
    responses: u8 = 0,
    own_before: u8 = 0,
    own_after: ?u8 = null,
    defaults: u8 = 0,
    pub fn send(self: *BroadcastRecord, own_changes: u8) void {
        self.sent = true;
        self.own_before = own_changes;
    }
    pub fn observe(self: *BroadcastRecord, changes: u8, seconds: u16) void {
        if (!self.sent) {
            self.peer_before = changes;
        } else if (seconds < broadcast_end) {
            self.peer_after = changes;
            self.responses +|= 1;
        }
    }
    pub fn default_response(self: *BroadcastRecord, seconds: u16) void {
        if (self.sent and seconds < broadcast_end) self.defaults +|= 1;
    }
    /// Called once at `broadcast_end`.
    pub fn close(self: *BroadcastRecord, own_changes: u8) void {
        self.own_after = own_changes;
    }
    /// Whether the sleepy toggled: null without evidence on both sides.
    pub fn peer_saw(self: BroadcastRecord) ?bool {
        const before = self.peer_before orelse return null;
        const after = self.peer_after orelse return null;
        return after != before;
    }
};
test "the 0xffff record compares the sleepy's counts across the send" {
    var r: BroadcastRecord = .{};
    r.observe(4, 288);
    r.observe(4, 290);
    try std.testing.expectEqual(@as(?bool, null), r.peer_saw());
    r.send(2);
    r.observe(5, 291);
    r.observe(5, 297);
    r.observe(6, 298);
    r.default_response(292);
    r.default_response(298);
    r.close(2);
    try std.testing.expectEqual(@as(?bool, true), r.peer_saw());
    try std.testing.expectEqual(@as(u8, 2), r.responses);
    try std.testing.expectEqual(@as(u8, 1), r.defaults);
    try std.testing.expectEqual(@as(?u8, 2), r.own_after);

    var unseen: BroadcastRecord = .{};
    unseen.observe(4, 289);
    unseen.send(2);
    unseen.observe(4, 293);
    try std.testing.expectEqual(@as(?bool, false), unseen.peer_saw());
    // A Default Response after the window, or before the send, is not the
    // broadcast's.
    unseen.default_response(299);
    var early: BroadcastRecord = .{};
    early.default_response(291);
    try std.testing.expectEqual(@as(u8, 0), early.defaults + unseen.defaults);
}

/// The sleepy's parent-loss evidence. The core raises `parent_lost` at every
/// failed keep-alive through an outage and nothing when the parent answers
/// again, so a run of them up to the next command from the coordinator is
/// one outage, and that command is its recovery.
pub const Losses = struct {
    events: u8 = 0,
    outages: u8 = 0,
    recoveries: u8 = 0,
    pending: bool = false,
    pub fn lost(self: *Losses) void {
        self.events +|= 1;
        if (self.pending) return;
        self.outages +|= 1;
        self.pending = true;
    }
    pub fn heard(self: *Losses) void {
        if (!self.pending) return;
        self.recoveries +|= 1;
        self.pending = false;
    }
    /// The coordinator goes off the air three times.
    pub fn passed(self: Losses) bool {
        return self.outages == 3 and self.recoveries == 3;
    }
};
test "a run of parent_lost up to the next command is one outage" {
    // The second bench run: ten or eleven events per 20 s outage, one per
    // 1 s keep-alive, and a command from the coordinator after each.
    var losses: Losses = .{};
    for ([_]u8{ 10, 10, 11 }) |run| {
        for (0..run) |_| losses.lost();
        losses.heard();
        losses.heard();
    }
    try std.testing.expectEqual(@as(u8, 31), losses.events);
    try std.testing.expect(losses.passed());
}
test "parent loss fails without a recovery, with too few outages, or with two merged" {
    var fourth: Losses = .{};
    for (0..3) |_| {
        fourth.lost();
        fourth.heard();
    }
    fourth.lost();
    try std.testing.expect(!fourth.passed());

    var last_open: Losses = .{};
    for (0..3) |i| {
        last_open.lost();
        if (i < 2) last_open.heard();
    }
    try std.testing.expect(!last_open.passed());

    // Two outages with no command between them count as one.
    var merged: Losses = .{};
    for (0..20) |_| merged.lost();
    merged.heard();
    merged.lost();
    merged.heard();
    try std.testing.expectEqual(@as(u8, 2), merged.outages);
    try std.testing.expect(!merged.passed());

    // A command with no loss before it is no recovery.
    var quiet: Losses = .{};
    quiet.heard();
    try std.testing.expectEqual(@as(u8, 0), quiet.recoveries);
}

/// No SendId dependency: a broadcast reply may have no matching send slot.
/// `from_peer` is from any of the peer's endpoints: both of the coordinator's
/// endpoints serve On/Off. The window closes when the sleepy's Toggle to the
/// broadcast endpoint, which draws the core's Default Responses, goes out.
pub fn forbidden_default(seconds: u16, from_peer: bool, endpoint: u8, cluster: u16, command: u8) bool {
    return seconds >= 20 and seconds < toggle_endpoint_at and from_peer and endpoint == 1 and cluster == 6 and command == 2;
}
/// The sends whose confirmations and responses the runner records.
pub const Tracked = enum {
    /// The coordinator's unicast Toggles, in `unicast_ends` order, its 0xffff
    /// Toggle and its dedicated custom transaction.
    unicast_0,
    unicast_1,
    unicast_2,
    unicast_3,
    broadcast,
    custom,
    /// The sleepy's report, its group and 0xfffd Toggles, its marks and its
    /// Toggle to the broadcast endpoint.
    report,
    group_toggle,
    broadcast_toggle,
    group_mark,
    second_group_mark,
    endpoint_mark,
    toggle_endpoint,
};
/// The `SendId` of each tracked send. `Application.init` restarts the
/// `SendId` counter, so an id names a send only in the session that issued
/// it: the runner calls `new_session` before each init, which forgets every
/// id and leaves the verdicts already recorded for them alone.
pub const SendIds = struct {
    ids: std.EnumArray(Tracked, ?u16) = .initFill(null),
    pub fn track(self: *SendIds, send: Tracked, id: ?u16) void {
        self.ids.set(send, id);
    }
    pub fn which(self: SendIds, id: ?u16) ?Tracked {
        const value = id orelse return null;
        for (std.enums.values(Tracked)) |send| if (self.ids.get(send) == value) return send;
        return null;
    }
    pub fn new_session(self: *SendIds) void {
        self.ids = .initFill(null);
    }
};
test "a SendId names a tracked send only in the session that issued it" {
    var sends: SendIds = .{};
    sends.track(.unicast_0, 0);
    sends.track(.unicast_1, 1);
    try std.testing.expectEqual(@as(?Tracked, .unicast_1), sends.which(1));
    try std.testing.expectEqual(@as(?Tracked, null), sends.which(null));
    // A refused send tracks nothing.
    sends.track(.broadcast, null);
    try std.testing.expectEqual(@as(?Tracked, null), sends.which(2));
    // The restarted coordinator's first sends reuse ids 0 and 1: the earlier
    // Toggles' ids name nothing now.
    sends.new_session();
    try std.testing.expectEqual(@as(?Tracked, null), sends.which(0));
    try std.testing.expectEqual(@as(?Tracked, null), sends.which(1));
    sends.track(.unicast_2, 0);
    try std.testing.expectEqual(@as(?Tracked, .unicast_2), sends.which(0));
}
/// The dedicated custom transaction: a response to it must arrive within 16 s.
pub const CustomCheck = struct {
    deadline: ?u16 = null,
    matched: bool = false,
    pub fn begin(self: *CustomCheck, seconds: u16) void {
        self.deadline = seconds + 16;
    }
    /// A response to the transaction (`SendIds.which` names it `custom`).
    pub fn observe(self: *CustomCheck, seconds: u16) void {
        const deadline = self.deadline orelse return;
        if (seconds < deadline) self.matched = true;
    }
};
test "unmatched broadcast Default Response is forbidden only in the peer Toggle window" {
    try std.testing.expect(forbidden_default(26, true, 1, 6, 2));
    try std.testing.expect(forbidden_default(toggle_endpoint_at - 1, true, 1, 6, 2));
    try std.testing.expect(!forbidden_default(19, true, 1, 6, 2));
    try std.testing.expect(!forbidden_default(toggle_endpoint_at, true, 1, 6, 2));
    try std.testing.expect(!forbidden_default(26, false, 1, 6, 2));
    try std.testing.expect(!forbidden_default(26, true, 2, 6, 2));
    try std.testing.expect(!forbidden_default(26, true, 1, 0xfc10, 2));
    try std.testing.expect(!forbidden_default(26, true, 1, 6, 0x40));
}
test "dedicated custom transaction accepts delayed original ID and rejects unrelated or expired replies" {
    var sends: SendIds = .{};
    var check: CustomCheck = .{};
    const observe = struct {
        fn f(s: SendIds, c: *CustomCheck, id: ?u16, seconds: u16) void {
            if (s.which(id) == .custom) c.observe(seconds);
        }
    }.f;
    observe(sends, &check, null, 40);
    check.observe(40);
    try std.testing.expect(!check.matched);
    sends.track(.custom, 123);
    check.begin(40);
    observe(sends, &check, 124, 41);
    observe(sends, &check, null, 42);
    try std.testing.expect(!check.matched);
    observe(sends, &check, 123, 55);
    try std.testing.expect(check.matched);
    var expired: CustomCheck = .{};
    expired.begin(40);
    expired.observe(56);
    try std.testing.expect(!expired.matched);
}

/// The groups both of the coordinator's endpoints are in. The sleepy's group
/// Toggle goes to the first; its group mark goes to each.
pub const test_group: u16 = 0x1234;
pub const second_group: u16 = 0x1235;
pub const groups = [_]u16{ test_group, second_group };
/// The sleepy's application commands to the coordinator, on its own clock:
/// the same group mark to each group, a mark to the broadcast endpoint, and a
/// mark to the broadcast endpoint with the wildcard profile 0xffff.
pub const group_mark_id: u8 = 0x42;
pub const endpoint_mark_id: u8 = 0x43;
pub const wildcard_mark_id: u8 = 0x44;
pub const group_mark_at = [groups.len]u16{ 22, 24 };
pub const endpoint_mark_at: u16 = 28;
pub const wildcard_mark_at: u16 = 30;
/// The sleepy's Toggle to the coordinator's broadcast endpoint, which the core
/// handles on both endpoints, and the end of the window in which the sleepy
/// records the Default Responses to it.
pub const toggle_endpoint_at: u16 = 34;
pub const toggle_endpoint_end: u16 = toggle_endpoint_at + 8;

/// Verdict bits exchanged in the `marks` field of the probe and evidence
/// payloads.
pub const group_bit: u8 = 1;
pub const endpoint_bit: u8 = 2;
pub const wildcard_bit: u8 = 4;
pub const on_off_bit: u8 = 8;

/// How a mark reached the coordinator: `zigbee.Origin` without the module.
pub const Seen = union(enum) {
    unicast: struct { broadcast_endpoint: bool },
    group: u16,
    broadcast,
};

/// The coordinator's record of the sleepy's marks as its two endpoints
/// received them. Each group mark must reach endpoints 1 and 2 once each, from
/// its group; the broadcast-endpoint mark and the wildcard-profile mark must
/// each reach endpoints 1 and 2 once, as a unicast to the broadcast endpoint.
pub const Marks = struct {
    group: [groups.len][2]u8 = @splat(@splat(0)),
    group_wrong: bool = false,
    endpoint: [2]u8 = @splat(0),
    endpoint_wrong: bool = false,
    wildcard: [2]u8 = @splat(0),
    wildcard_wrong: bool = false,
    pub fn observe(self: *Marks, command: u8, endpoint: u8, seen: Seen) void {
        switch (command) {
            group_mark_id => {
                if (endpoint < 1 or endpoint > 2 or seen != .group) {
                    self.group_wrong = true;
                    return;
                }
                const index = std.mem.indexOfScalar(u16, &groups, seen.group) orelse {
                    self.group_wrong = true;
                    return;
                };
                self.group[index][endpoint - 1] +|= 1;
            },
            endpoint_mark_id => count_unicast(&self.endpoint, &self.endpoint_wrong, endpoint, seen),
            wildcard_mark_id => count_unicast(&self.wildcard, &self.wildcard_wrong, endpoint, seen),
            else => {},
        }
    }
    fn count_unicast(counts: *[2]u8, wrong: *bool, endpoint: u8, seen: Seen) void {
        if (endpoint < 1 or endpoint > 2) {
            wrong.* = true;
            return;
        }
        counts[endpoint - 1] +|= 1;
        if (!(seen == .unicast and seen.unicast.broadcast_endpoint)) wrong.* = true;
    }
    pub fn group_passed(self: Marks) bool {
        if (self.group_wrong) return false;
        for (self.group) |per_endpoint| for (per_endpoint) |n| if (n != 1) return false;
        return true;
    }
    pub fn endpoint_passed(self: Marks) bool {
        return !self.endpoint_wrong and self.endpoint[0] == 1 and self.endpoint[1] == 1;
    }
    pub fn wildcard_passed(self: Marks) bool {
        return !self.wildcard_wrong and self.wildcard[0] == 1 and self.wildcard[1] == 1;
    }
    /// The verdict bits the coordinator sends the sleepy in its probes.
    pub fn bits(self: Marks) u8 {
        return (if (self.group_passed()) group_bit else 0) |
            (if (self.endpoint_passed()) endpoint_bit else 0) |
            (if (self.wildcard_passed()) wildcard_bit else 0);
    }
};

/// The sleepy's record of its marks and the coordinator's Default Responses
/// to them. Every mark requests one. A group frame draws none (table 6); a
/// unicast to the broadcast endpoint is a unicast, whatever its profile, so
/// each endpoint that takes it answers SUCCESS once: one from endpoint 1 and
/// one from endpoint 2.
pub const MarkSends = struct {
    /// The marks' APS confirmations, in this order.
    pub const Send = enum { group, second_group, endpoint, wildcard };
    pub const Verdict = enum { group, endpoint, wildcard };
    confirmed: [4]bool = @splat(false),
    group_defaults: u8 = 0,
    endpoint_defaults: [2]u8 = @splat(0),
    endpoint_wrong: bool = false,
    wildcard_defaults: [2]u8 = @splat(0),
    wildcard_wrong: bool = false,
    pub fn confirm(self: *MarkSends, send: Send, ok: bool) void {
        self.confirmed[@backingInt(send)] = ok;
    }
    pub fn default_response(self: *MarkSends, command: u8, source_endpoint: u8, success: bool) void {
        const defaults, const wrong = switch (command) {
            group_mark_id => {
                self.group_defaults +|= 1;
                return;
            },
            endpoint_mark_id => .{ &self.endpoint_defaults, &self.endpoint_wrong },
            wildcard_mark_id => .{ &self.wildcard_defaults, &self.wildcard_wrong },
            else => return,
        };
        if (!success or source_endpoint < 1 or source_endpoint > 2) {
            wrong.* = true;
            return;
        }
        defaults[source_endpoint - 1] +|= 1;
    }
    pub fn passed(self: MarkSends, verdict: Verdict) bool {
        return switch (verdict) {
            .group => self.confirmed[@backingInt(Send.group)] and self.confirmed[@backingInt(Send.second_group)] and self.group_defaults == 0,
            .endpoint => self.confirmed[@backingInt(Send.endpoint)] and !self.endpoint_wrong and self.endpoint_defaults[0] == 1 and self.endpoint_defaults[1] == 1,
            .wildcard => self.confirmed[@backingInt(Send.wildcard)] and !self.wildcard_wrong and self.wildcard_defaults[0] == 1 and self.wildcard_defaults[1] == 1,
        };
    }
    /// The verdict bits the sleepy sends the coordinator in its evidence.
    pub fn bits(self: MarkSends) u8 {
        return (if (self.passed(.group)) group_bit else 0) |
            (if (self.passed(.endpoint)) endpoint_bit else 0) |
            (if (self.passed(.wildcard)) wildcard_bit else 0);
    }
};

/// The coordinator samples its two endpoints' On/Off at these seconds on its
/// own clock: after the sleepy's group Toggle (20 s), its Toggle to broadcast
/// address 0xfffd (26 s), and its Toggle to the broadcast endpoint
/// (`toggle_endpoint_at`), each sent a second or two earlier on the
/// coordinator's clock.
pub const on_off_checks = [_]u16{ 24, 31, 40 };

/// The coordinator's On/Off verdicts: at check i, both endpoints have changed
/// i + 1 times since boot, and the value each reads back is the one that many
/// Toggles from off leave.
pub const OnOff = struct {
    ok: [on_off_checks.len]bool = @splat(false),
    pub fn sample(self: *OnOff, index: usize, changes: [2]u8, values: [2]?bool) void {
        const want = index + 1;
        var ok = true;
        for (changes, values) |n, value| {
            const on = value orelse {
                ok = false;
                continue;
            };
            if (n != want or on != (want % 2 == 1)) ok = false;
        }
        self.ok[index] = ok;
    }
    pub fn passed(self: OnOff, index: usize) bool {
        return self.ok[index];
    }
};

/// The sleepy's record of the Default Responses to its Toggle to the
/// coordinator's broadcast endpoint: recorded, not counted. The ESP core
/// answers from each endpoint whose cluster it handles (zigbee-api.md R5).
pub const ToggleDefaults = struct {
    sent: bool = false,
    success: [2]u8 = @splat(0),
    failure: [2]u8 = @splat(0),
    other: u8 = 0,
    pub fn send(self: *ToggleDefaults) void {
        self.sent = true;
    }
    pub fn default_response(self: *ToggleDefaults, seconds: u16, source_endpoint: u8, success: bool) void {
        if (!self.sent or seconds < toggle_endpoint_at or seconds >= toggle_endpoint_end) return;
        if (source_endpoint < 1 or source_endpoint > 2) {
            self.other +|= 1;
            return;
        }
        if (success) self.success[source_endpoint - 1] +|= 1 else self.failure[source_endpoint - 1] +|= 1;
    }
};

test "the group marks pass once on each endpoint from each group, and fail otherwise" {
    var ok: Marks = .{};
    for (groups) |g| for ([_]u8{ 1, 2 }) |e| ok.observe(group_mark_id, e, .{ .group = g });
    try std.testing.expect(ok.group_passed());
    try std.testing.expectEqual(group_bit, ok.bits());

    // One group's mark missing from an endpoint, or one group never heard.
    var missing: Marks = .{};
    missing.observe(group_mark_id, 1, .{ .group = test_group });
    missing.observe(group_mark_id, 2, .{ .group = test_group });
    missing.observe(group_mark_id, 1, .{ .group = second_group });
    try std.testing.expect(!missing.group_passed());
    var one_group: Marks = .{};
    for (0..2) |_| for ([_]u8{ 1, 2 }) |e| one_group.observe(group_mark_id, e, .{ .group = test_group });
    try std.testing.expect(!one_group.group_passed());

    // The group lost, or another group.
    var lost = ok;
    lost.observe(group_mark_id, 1, .broadcast);
    try std.testing.expect(!lost.group_passed());
    var other = ok;
    other.observe(group_mark_id, 1, .{ .group = 0x4321 });
    try std.testing.expect(!other.group_passed());

    // Delivered twice, or to an endpoint we do not have.
    var twice = ok;
    twice.observe(group_mark_id, 2, .{ .group = second_group });
    try std.testing.expect(!twice.group_passed());
    var stray = ok;
    stray.observe(group_mark_id, 3, .{ .group = test_group });
    try std.testing.expect(!stray.group_passed());
    try std.testing.expect(!(Marks{}).group_passed());
}
test "the broadcast-endpoint and wildcard marks pass once on each endpoint as a unicast to the broadcast endpoint" {
    for ([_]u8{ endpoint_mark_id, wildcard_mark_id }) |command| {
        const passed = struct {
            fn f(marks: Marks, c: u8) bool {
                return if (c == endpoint_mark_id) marks.endpoint_passed() else marks.wildcard_passed();
            }
        }.f;
        const bit = if (command == endpoint_mark_id) endpoint_bit else wildcard_bit;
        var ok: Marks = .{};
        ok.observe(command, 1, .{ .unicast = .{ .broadcast_endpoint = true } });
        ok.observe(command, 2, .{ .unicast = .{ .broadcast_endpoint = true } });
        try std.testing.expect(passed(ok, command));
        try std.testing.expectEqual(bit, ok.bits());

        // Not flagged as sent to the broadcast endpoint, or taken for a broadcast.
        var plain: Marks = .{};
        plain.observe(command, 1, .{ .unicast = .{ .broadcast_endpoint = false } });
        plain.observe(command, 2, .{ .unicast = .{ .broadcast_endpoint = false } });
        try std.testing.expect(!passed(plain, command));
        var broadcast: Marks = .{};
        broadcast.observe(command, 1, .broadcast);
        broadcast.observe(command, 2, .broadcast);
        try std.testing.expect(!passed(broadcast, command));

        var one: Marks = .{};
        one.observe(command, 1, .{ .unicast = .{ .broadcast_endpoint = true } });
        try std.testing.expect(!passed(one, command));
        var doubled = ok;
        doubled.observe(command, 1, .{ .unicast = .{ .broadcast_endpoint = true } });
        doubled.observe(command, 2, .{ .unicast = .{ .broadcast_endpoint = true } });
        try std.testing.expect(!passed(doubled, command));
        var elsewhere = ok;
        elsewhere.observe(command, 3, .{ .unicast = .{ .broadcast_endpoint = true } });
        try std.testing.expect(!passed(elsewhere, command));
    }
    // The two marks are counted apart.
    var only_endpoint: Marks = .{};
    only_endpoint.observe(endpoint_mark_id, 1, .{ .unicast = .{ .broadcast_endpoint = true } });
    only_endpoint.observe(endpoint_mark_id, 2, .{ .unicast = .{ .broadcast_endpoint = true } });
    try std.testing.expect(!only_endpoint.wildcard_passed());
    try std.testing.expectEqual(endpoint_bit, only_endpoint.bits());
}
test "group marks draw no Default Response; the broadcast-endpoint marks one SUCCESS from each endpoint" {
    var sends: MarkSends = .{};
    try std.testing.expectEqual(@as(u8, 0), sends.bits());
    sends.confirmed = @splat(true);
    // Confirmed, and no Default Response yet: the group marks pass, the
    // broadcast-endpoint marks wait for their two each.
    try std.testing.expectEqual(group_bit, sends.bits());
    sends.default_response(endpoint_mark_id, 1, true);
    try std.testing.expect(!sends.passed(.endpoint));
    sends.default_response(endpoint_mark_id, 2, true);
    try std.testing.expectEqual(group_bit | endpoint_bit, sends.bits());
    sends.default_response(wildcard_mark_id, 2, true);
    sends.default_response(wildcard_mark_id, 1, true);
    try std.testing.expectEqual(group_bit | endpoint_bit | wildcard_bit, sends.bits());
    // Unrelated Default Responses change nothing.
    sends.default_response(0x40, 1, true);
    try std.testing.expectEqual(group_bit | endpoint_bit | wildcard_bit, sends.bits());

    // A Default Response to either group mark fails them.
    var answered = sends;
    answered.default_response(group_mark_id, 2, true);
    try std.testing.expect(!answered.passed(.group));
    try std.testing.expect(answered.passed(.endpoint));
    // Either group mark unconfirmed fails them.
    var unsent = sends;
    unsent.confirm(.second_group, false);
    try std.testing.expect(!unsent.passed(.group));

    for ([_]u8{ endpoint_mark_id, wildcard_mark_id }) |command| {
        const verdict: MarkSends.Verdict = if (command == endpoint_mark_id) .endpoint else .wildcard;
        // One endpoint answering twice, a failure status, or a third endpoint.
        var twice = sends;
        twice.default_response(command, 1, true);
        try std.testing.expect(!twice.passed(verdict));
        var failed: MarkSends = .{ .confirmed = @splat(true) };
        failed.default_response(command, 1, true);
        failed.default_response(command, 2, false);
        try std.testing.expect(!failed.passed(verdict));
        var third = sends;
        third.default_response(command, 3, true);
        try std.testing.expect(!third.passed(verdict));
    }

    // Unconfirmed sends never pass.
    var unconfirmed: MarkSends = .{};
    for ([_]u8{ endpoint_mark_id, wildcard_mark_id }) |command| {
        unconfirmed.default_response(command, 1, true);
        unconfirmed.default_response(command, 2, true);
    }
    try std.testing.expectEqual(@as(u8, 0), unconfirmed.bits());
}
test "the On/Off checks need both endpoints' counts and read-back values" {
    var on_off: OnOff = .{};
    on_off.sample(0, .{ 1, 1 }, .{ true, true });
    on_off.sample(1, .{ 2, 2 }, .{ false, false });
    on_off.sample(2, .{ 3, 3 }, .{ true, true });
    for (0..on_off_checks.len) |i| try std.testing.expect(on_off.passed(i));

    // The second endpoint missed the Toggle, or toggled twice.
    var missed: OnOff = .{};
    missed.sample(0, .{ 1, 0 }, .{ true, false });
    try std.testing.expect(!missed.passed(0));
    var doubled: OnOff = .{};
    doubled.sample(2, .{ 3, 4 }, .{ true, false });
    try std.testing.expect(!doubled.passed(2));
    // The counts agree but a value read back does not, or cannot be read.
    var stale: OnOff = .{};
    stale.sample(1, .{ 2, 2 }, .{ false, true });
    try std.testing.expect(!stale.passed(1));
    var unread: OnOff = .{};
    unread.sample(0, .{ 1, 1 }, .{ true, null });
    try std.testing.expect(!unread.passed(0));
    try std.testing.expect(!(OnOff{}).passed(0));
    // Each check follows its stimulus, sent up to two seconds earlier on the
    // coordinator's clock, and comes before the next one and the first outage.
    const stimuli = [_]u16{ 20, 26, toggle_endpoint_at };
    for (on_off_checks, stimuli, 0..) |check, stimulus, i| {
        try std.testing.expect(check > stimulus + 2);
        try std.testing.expect(check < if (i + 1 < stimuli.len) stimuli[i + 1] else 60);
    }
}
test "the Toggle to the broadcast endpoint records Default Responses in its window only" {
    var record: ToggleDefaults = .{};
    record.default_response(toggle_endpoint_at, 1, true);
    try std.testing.expectEqual(@as(u8, 0), record.success[0]);
    record.send();
    record.default_response(toggle_endpoint_at - 1, 1, true);
    record.default_response(toggle_endpoint_at, 1, true);
    record.default_response(toggle_endpoint_at + 1, 2, true);
    record.default_response(toggle_endpoint_at + 2, 2, false);
    record.default_response(toggle_endpoint_at + 3, 9, true);
    record.default_response(toggle_endpoint_end, 1, true);
    try std.testing.expectEqual([2]u8{ 1, 1 }, record.success);
    try std.testing.expectEqual([2]u8{ 0, 1 }, record.failure);
    try std.testing.expectEqual(@as(u8, 1), record.other);
}
test "the sleepy's stimuli do not overlap" {
    // Each mark and Toggle on the sleepy's clock has its own second, and the
    // group Toggle's no-Default-Response window covers the 0xfffd Toggle.
    const at = [_]u16{ 20, group_mark_at[0], group_mark_at[1], 26, endpoint_mark_at, wildcard_mark_at, toggle_endpoint_at };
    for (at[0 .. at.len - 1], at[1..]) |a, b| try std.testing.expect(a < b);
    try std.testing.expect(forbidden_default(26, true, 1, 6, 2));
}
