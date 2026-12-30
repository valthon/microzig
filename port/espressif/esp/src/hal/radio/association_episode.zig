//! Association state under the shared admission mask. The timer carries
//! only the episode identity, so observations never pin a stale handle.

pub const hold_us = 75_000_000;
pub const clear_settle_us = 1_000;

pub inline fn before(a: u64, b: u64) bool {
    return @as(i64, @bitCast(a -% b)) < 0;
}

pub inline fn observes(kind: u32, mask: u32) bool {
    return kind == 0 and mask & 0x2 != 0;
}

pub const Phase = enum { available, entering, paused, resuming, fault_cleanup, expired };
pub const Outcome = enum { cleared, connect_failed, stopped, expired, client_retired, fault, shared };
pub const Release = struct { sequence: u64, outcome: Outcome, at_us: u64 };
pub const Episode = struct {
    session: u64,
    sequence: u64,
    set_us: u64,

    pub inline fn deadline(self: Episode) u64 {
        return self.set_us +% hold_us;
    }

    pub inline fn matches(self: Episode, other: Episode) bool {
        return self.sequence == other.sequence and self.session == other.session;
    }
};

pub const Deadline = struct {
    episode: Episode,
    at_us: u64,

    pub inline fn matches(self: Deadline, other: Deadline) bool {
        return self.episode.matches(other.episode) and self.at_us == other.at_us;
    }
};

pub const Status = struct {
    phase: Phase = .available,
    episode: ?Episode = null,
    claimed_us: ?u64 = null,
    quiet_us: ?u64 = null,
    reopened_us: ?u64 = null,
    last_release: ?Release = null,
};

/// Bench-only evidence. StaConnected and every release update this trace
/// under the admission mask, so intermediate reopens survive later claims.
pub const Trace = struct {
    active: bool = false,
    connected_us: ?u64 = null,
    disconnected_us: ?u64 = null,
    tracking_claim: bool = false,
    request_us: ?u64 = null,
    set_us: ?u64 = null,
    claim_us: ?u64 = null,
    quiet_us: ?u64 = null,
    reopens: u32 = 0,
    faulted: bool = false,
    recovered: bool = false,

    fn frozen(self: Trace) bool {
        return self.connected_us != null or self.disconnected_us != null;
    }

    pub fn station_event(self: *Trace, connected: bool, at: u64) void {
        if (!self.active or self.frozen()) return;
        if (connected) self.connected_us = at else self.disconnected_us = at;
    }

    pub fn continuous_quiet(self: Trace) bool {
        return self.connected_us != null and self.quiet_us != null and self.reopens == 0 and !self.faulted;
    }
};

pub const trace_enabled = @import("builtin").is_test or @hasDecl(@import("root"), "esp_ieee802154_coex_bench");

const Observations = struct {
    clear_started: ?u64 = null,
    cleared: ?u64 = null,
    stopped: ?u64 = null,
    connect_failed: ?u64 = null,
    expired: ?u64 = null,

    fn winner(self: Observations, sequence: u64) ?Release {
        // Order implements the documented precedence on a tie.
        var result: ?Release = null;
        inline for (.{ Outcome.expired, Outcome.stopped, Outcome.connect_failed, Outcome.cleared }) |outcome| {
            if (@field(self, @tagName(outcome))) |at| {
                if (result == null or before(at, result.?.at_us))
                    result = .{ .sequence = sequence, .outcome = outcome, .at_us = at };
            }
        }
        return result;
    }
};

pub const State = struct {
    shared: bool = false,
    wait: ?struct { event: u64, end: u64 } = null,

    installed: bool = false,
    session: u64 = 0,
    sequence: u64 = 0,
    latest: ?Episode = null,
    connect_request: ?u64 = null,
    live: bool = false,
    connecting_asserted: bool = false,
    status: Status = .{},
    observations: Observations = .{},
    // A CONNECTING clear for latest while an earlier claim owns the MAC.
    successor_clear_started: ?u64 = null,
    restore_idle: bool = false,
    trace: if (trace_enabled) Trace else void = if (trace_enabled) .{} else {},

    const key_quiet_us = 150_000;
    const share_period_us = 105_000;
    const share_open_us = 50_000;
    const Gate = struct { open: bool = false, next: ?u64 = null };

    fn gate(self: *const State, now: u64) Gate {
        if (!self.shared) return .{};
        if (!self.connecting_asserted) return .{ .open = true };
        const wait = self.wait orelse return .{};
        if (!before(now, wait.end)) return .{};
        const first = wait.event +% key_quiet_us;
        if (before(now, first)) return .{ .next = if (before(first, wait.end)) first else null };
        const offset = (now -% first) % share_period_us;
        const open = offset < share_open_us;
        const next = now +% (@as(u64, if (open) share_open_us else share_period_us) - offset);
        return .{ .open = open, .next = if (before(next, wait.end)) next else wait.end };
    }

    pub fn worker_deadline(self: *const State, now: u64) ?Deadline {
        var target = self.next_deadline() orelse return null;
        if (self.gate(now).next) |change| {
            if (before(change, target.at_us)) target.at_us = change;
        }
        return target;
    }

    pub inline fn install(self: *State) void {
        self.session +%= 1;
        self.installed = true;
        self.wait = null;
        self.connect_request = null;
        self.live = false;
        self.connecting_asserted = false;
        self.successor_clear_started = null;
    }

    pub inline fn held(self: *const State) bool {
        return switch (self.status.phase) {
            .entering, .paused, .resuming => true,
            else => false,
        };
    }

    pub inline fn can_request_connect(self: *const State, station_idle: bool, connect_pending: bool) bool {
        return self.installed and station_idle and !connect_pending and !self.live;
    }

    /// Correlates an immediate API error even if a scheme set supersedes the
    /// episode before the vendor returns. A later API request has its own key.
    pub fn request_connect(self: *State, at: u64, station_idle: bool, connect_pending: bool) ?u64 {
        if (!self.can_request_connect(station_idle, connect_pending)) return null;
        self.wait = null;
        self.begin_episode(at);
        self.connecting_asserted = false;
        self.connect_request = self.sequence;
        if (trace_enabled and self.trace.active and !self.trace.frozen() and self.trace.request_us == null)
            self.trace.request_us = at;
        return self.sequence;
    }

    pub fn fail_connect(self: *State, at: u64, request: ?u64) void {
        if (!self.installed) return;
        if (request) |key| if (self.connect_request != key) return;
        self.wait = null;
        self.connect_request = null;
        self.live = false;
        self.successor_clear_started = null;
        if (self.status.phase == .expired) self.status.phase = .available;
        if (!self.held() or !self.status.episode.?.matches(self.latest orelse return)) return;
        if (self.observations.connect_failed == null) self.observations.connect_failed = at;
    }

    pub inline fn station_connected(self: *State) bool {
        const requested = self.connect_request != null or self.wait != null;
        self.wait = null;
        self.connect_request = null;
        return requested;
    }

    pub inline fn set(self: *State, at: u64) void {
        if (!self.installed) return;
        self.begin_episode(at);
        self.connecting_asserted = true;
        if (trace_enabled and self.trace.active and !self.trace.frozen() and self.trace.set_us == null)
            self.trace.set_us = at;
    }

    inline fn begin_episode(self: *State, at: u64) void {
        self.sequence +%= 1;
        const episode: Episode = .{ .session = self.session, .sequence = self.sequence, .set_us = at };
        self.latest = episode;
        self.live = true;
        self.successor_clear_started = null;
        if (self.held() and self.status.episode.?.session == self.session and
            self.observations.stopped == null and self.observations.connect_failed == null)
        {
            self.status.episode = episode;
            self.observations = .{};
            self.record_claim(at);
        } else if (self.status.phase == .expired) self.status.phase = .available;
    }

    pub inline fn can_clear(self: *const State) bool {
        return self.installed and self.connecting_asserted;
    }

    pub inline fn clear(self: *State, at: u64) void {
        if (!self.can_clear()) return;
        const was_live = self.live;
        self.live = false;
        if (self.status.phase == .expired) self.status.phase = .available;
        if (!self.held()) return;
        if (self.status.episode.?.matches(self.latest.?)) {
            if (self.observations.clear_started == null) self.observations.clear_started = at;
        } else if (was_live) {
            self.successor_clear_started = at;
        }
    }

    pub inline fn stop(self: *State, at: u64) void {
        self.wait = null;
        self.connect_request = null;
        self.live = false;
        self.successor_clear_started = null;
        if (self.status.phase == .expired) self.status.phase = .available;
        if (self.held() and self.status.episode.?.session == self.session and self.observations.stopped == null)
            self.observations.stopped = at;
    }

    pub inline fn remove(self: *State, at: u64) void {
        self.stop(at);
        self.installed = false;
    }

    pub fn claim(self: *State, now: u64, eligible: bool, idle: bool) bool {
        if (!self.live or self.status.phase != .available) return false;
        const episode = self.latest.?;
        if (self.expire(episode, now)) return false;
        if (!eligible or self.gate(now).open) return false;
        self.status = .{
            .phase = .entering,
            .episode = episode,
            .claimed_us = now,
            .last_release = self.status.last_release,
        };
        self.observations = .{};
        self.restore_idle = idle;
        self.record_claim(now);
        return true;
    }

    inline fn record_claim(self: *State, now: u64) void {
        if (trace_enabled and self.trace.active and !self.trace.frozen()) {
            self.trace.tracking_claim = true;
            if (self.trace.claim_us == null) self.trace.claim_us = now;
            if (self.status.phase == .paused and self.trace.quiet_us == null)
                self.trace.quiet_us = now;
        }
    }

    pub inline fn expire(self: *State, episode: Episode, now: u64) bool {
        if (before(now, episode.deadline())) return false;
        if (self.held()) {
            if (!self.status.episode.?.matches(episode)) return false;
            if (self.observations.expired == null) self.observations.expired = now;
            return true;
        }
        if (!self.live or self.status.phase != .available or !self.latest.?.matches(episode)) return false;
        // Publish the alarm's observation now. A clear or stop can leave
        // Expired before the worker runs, but preserves this release record.
        self.status = .{
            .phase = .expired,
            .episode = episode,
            .last_release = .{ .sequence = episode.sequence, .outcome = .expired, .at_us = now },
        };
        return true;
    }

    inline fn clear_target(self: *const State) ?u64 {
        // cnx_auth_done clears CONNECTING before posting StaConnected.
        // Keep expiry armed while the station owes an outcome for our request.
        if (self.connect_request != null) return null;
        if (self.observations.cleared != null) return null;
        return (self.observations.clear_started orelse return null) +% clear_settle_us;
    }

    pub inline fn next_deadline(self: *const State) ?Deadline {
        if (self.held()) {
            const episode = self.status.episode.?;
            const expiry = episode.deadline();
            if (self.clear_target()) |target| {
                if (self.observations.expired != null or before(target, expiry))
                    return .{ .episode = episode, .at_us = target };
            }
            if (self.observations.expired == null) return .{ .episode = episode, .at_us = expiry };
        } else if (self.live and self.status.phase == .available) {
            const episode = self.latest.?;
            return .{ .episode = episode, .at_us = episode.deadline() };
        }
        return null;
    }

    inline fn observe_due(self: *State, episode: Episode, now: u64) void {
        _ = self.expire(episode, now);
        if (self.held()) {
            if (self.clear_target()) |target| {
                if (!before(now, target)) self.observations.cleared = now;
            }
        }
    }

    /// Return true when the check consumes this alarm or finds it stale.
    pub inline fn alarm(self: *State, key: Deadline, now: u64) bool {
        if (self.held()) {
            if (!self.status.episode.?.matches(key.episode)) return true;
            // A clear can publish an earlier target before the worker gets
            // to rearm. The old expiry still belongs to this hold.
            if (key.at_us != key.episode.deadline() and self.clear_target() != key.at_us)
                return !self.shared or !before(now, key.at_us);
        } else {
            if (!self.live or self.status.phase != .available or !self.latest.?.matches(key.episode)) return true;
            // A late share alarm leaves expiry to the worker.
            if (self.shared and key.at_us != key.episode.deadline()) return !before(now, key.at_us);
        }
        if (before(now, key.at_us)) return false;
        self.observe_due(key.episode, now);
        return true;
    }

    /// Hand the quiet MAC to the successor while it is live or settling its
    /// clear. Retain idle RX intent across the handoff.
    pub fn release_due(self: *State, now: u64) ?Release {
        if (!self.held()) return null;
        const episode = self.status.episode.?;
        self.observe_due(episode, now);
        const result = self.observations.winner(episode.sequence) orelse {
            if (!self.gate(now).open) return null;
            return .{ .sequence = episode.sequence, .outcome = .shared, .at_us = now };
        };
        if ((self.live or self.successor_clear_started != null) and !episode.matches(self.latest.?)) {
            self.status.last_release = result;
            self.status.episode = self.latest;
            self.observations = .{ .clear_started = self.successor_clear_started };
            self.successor_clear_started = null;
            self.record_claim(now);
            return null;
        }
        return result;
    }

    pub inline fn quiet(self: *State, now: u64) void {
        self.status.phase = .paused;
        self.status.quiet_us = now;
        if (trace_enabled and self.trace.tracking_claim and !self.trace.frozen() and self.trace.quiet_us == null)
            self.trace.quiet_us = now;
    }

    pub fn finish(self: *State, result: Release, now: u64) void {
        const current = self.live and self.status.episode.?.matches(self.latest.?);
        self.status.phase = if (current and result.outcome == .expired) .expired else .available;
        if (current and result.outcome == .client_retired) self.live = false;
        self.status.last_release = result;
        self.status.reopened_us = now;
        self.successor_clear_started = null;
        self.restore_idle = false;
        if (trace_enabled and self.trace.tracking_claim) {
            if (self.trace.connected_us != null) {
                self.trace.recovered = result.outcome == .cleared;
            } else if (!self.trace.frozen()) self.trace.reopens +|= 1;
            self.trace.tracking_claim = false;
        }
    }

    /// A TX that the pause's Sleep ended asked for idle RX after it
    /// (docs/design/esp-openthread.md proposal 15).
    pub inline fn owe_idle(self: *State) void {
        self.restore_idle = true;
    }

    pub inline fn withdraw_idle(self: *State) void {
        self.restore_idle = false;
    }

    pub inline fn fault(self: *State, now: u64) void {
        const episode = self.status.episode.?;
        self.status.phase = .fault_cleanup;
        if (trace_enabled and self.trace.tracking_claim) {
            if (!self.trace.frozen()) self.trace.faulted = true;
            self.trace.tracking_claim = false;
        }
        self.status.last_release = .{ .sequence = episode.sequence, .outcome = .fault, .at_us = now };
        if (self.live and episode.matches(self.latest.?)) self.live = false;
        self.successor_clear_started = null;
        self.restore_idle = false;
    }
};

test "association pause deadline covers three connect cycles under the scan coexistence term" {
    const t = @import("std").testing;
    // 14 channels × (360 ms dwell + 30 ms switch), at Wi-Fi's half share.
    const scan_us = 14 * (360 + 30) * 1000 * 2;
    try t.expectEqual(10_920_000, scan_us);
    // Authentication, association and the WPA-Personal timeout.
    const cycle_us = scan_us + 1_000_000 + 1_000_000 + 10_000_000;
    // A failed cycle adds timeout dispatch, departure and return to scan.
    const failed_cycle_us = cycle_us + 1_000_000;
    try t.expectEqual(70_760_000, 2 * failed_cycle_us + cycle_us);
    try t.expect(2 * failed_cycle_us + cycle_us < hold_us);
    try t.expectEqual(75_000_000, hold_us);
}

test "association pause closes before claim and transfers a held episode without another Sleep" {
    const t = @import("std").testing;
    var state: State = .{};
    state.set(0);
    try t.expect(!state.claim(0, true, true));
    state.install();
    state.set(1);
    state.clear(2);
    try t.expect(!state.claim(3, true, true));
    state.set(4);
    try t.expect(!state.claim(5, false, false));
    try t.expect(state.claim(6, true, true));
    const stale = state.status.episode.?;
    state.clear(7);
    state.set(8);
    try t.expectEqual(Phase.entering, state.status.phase);
    try t.expect(state.restore_idle);
    try t.expect(!state.expire(stale, stale.deadline()));
    state.quiet(9);
    state.set(10);
    try t.expectEqual(@as(?u64, 9), state.status.quiet_us);
    try t.expect(state.release_due(11) == null);
}

test "association pause latches the first observation and orders ties at release" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    state.set(1);
    try t.expect(state.claim(2, true, false));
    const episode = state.status.episode.?;
    const due = episode.deadline();
    const low = due - clear_settle_us - 1;
    state.clear(low);
    state.clear(low + 1);
    try t.expectEqual(low, state.observations.clear_started.?);
    try t.expect(state.alarm(state.next_deadline().?, due - 1));
    try t.expect(state.expire(episode, due));
    try t.expect(state.expire(episode, due + 3));
    state.stop(due);
    state.stop(due + 2);
    try t.expectEqual(due, state.observations.expired.?);
    try t.expectEqual(due, state.observations.stopped.?);
    try t.expectEqual(Outcome.cleared, state.release_due(due + 3).?.outcome);
    state.observations.cleared = due;
    try t.expectEqual(Outcome.expired, state.release_due(due + 4).?.outcome);
    state.observations.expired = due + 1;
    try t.expectEqual(Outcome.stopped, state.release_due(due + 4).?.outcome);
}

test "association pause warm stop and removal settle the old claim on handoff" {
    const t = @import("std").testing;
    inline for (.{ false, true }) |remove| {
        var state: State = .{};
        state.install();
        state.set(1);
        try t.expect(state.claim(2, true, true));
        const old = state.status.episode.?;
        if (remove) {
            state.remove(3);
            state.install();
        } else state.stop(3);
        state.set(4);
        try t.expect(state.release_due(5) == null);
        const result = state.status.last_release.?;
        try t.expectEqual(old.sequence, result.sequence);
        try t.expectEqual(Outcome.stopped, result.outcome);
        try t.expect(!old.matches(state.status.episode.?));
    }
}

test "association pause expiry spans clock wrap and cannot claim a stuck sequence twice" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    const start = @import("std").math.maxInt(u64) - 20;
    state.set(start);
    try t.expect(state.claim(start + 1, true, false));
    const episode = state.status.episode.?;
    try t.expect(state.release_due(episode.deadline() - 1) == null);
    const result = state.release_due(episode.deadline()).?;
    state.finish(result, episode.deadline());
    try t.expectEqual(Phase.expired, state.status.phase);
    try t.expect(!state.claim(episode.deadline() + 1, true, true));
    state.clear(episode.deadline() + 1);
    try t.expectEqual(Phase.available, state.status.phase);
}

test "association pause client Sleep withdraws idle restoration and Disable retires the episode" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    state.set(1);
    try t.expect(state.claim(2, true, true));
    state.withdraw_idle();
    state.set(3);
    state.quiet(4);
    try t.expect(!state.restore_idle);
    state.finish(.{ .sequence = state.status.episode.?.sequence, .outcome = .client_retired, .at_us = 5 }, 5);
    try t.expect(!state.claim(6, true, true));
}

test "association pause fault supersedes release observations and drops idle intent" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    state.set(1);
    try t.expect(state.claim(2, true, true));
    state.quiet(3);
    state.clear(4);
    state.fault(5);
    try t.expectEqual(Phase.fault_cleanup, state.status.phase);
    try t.expectEqual(Outcome.fault, state.status.last_release.?.outcome);
    try t.expect(state.release_due(6) == null);
    try t.expect(!state.restore_idle);
}

test "association quiet trace retains a reopen across a fresh claim and freezes at StaConnected" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    state.trace.active = true;
    state.set(10);
    try t.expect(state.claim(12, true, true));
    state.quiet(13);
    state.clear(15);
    state.finish(state.release_due(15 + clear_settle_us).?, 15 + clear_settle_us);
    const second = 17 + clear_settle_us;
    state.set(second);
    try t.expect(state.claim(second + 1, true, true));
    state.quiet(second + 2);
    state.trace.station_event(true, second + 3);
    state.clear(second + 3);
    state.finish(state.release_due(second + 3 + clear_settle_us).?, second + 3 + clear_settle_us);
    try t.expectEqual(@as(u32, 1), state.trace.reopens);
    try t.expectEqual(@as(?u64, 12), state.trace.claim_us);
    try t.expect(!state.trace.continuous_quiet());
    try t.expect(state.trace.recovered);
}

test "association quiet trace excludes prior claims and ignores quiet published after connection" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    state.set(1);
    try t.expect(state.claim(2, true, false));
    state.quiet(3);
    state.trace.active = true;
    state.clear(4);
    state.finish(state.release_due(4 + clear_settle_us).?, 4 + clear_settle_us);
    const second = 6 + clear_settle_us;
    state.set(second);
    try t.expect(state.claim(second + 1, true, false));
    state.trace.station_event(true, second + 1);
    state.quiet(second + 2);
    state.clear(second + 3);
    state.finish(state.release_due(second + 3 + clear_settle_us).?, second + 3 + clear_settle_us);
    try t.expectEqual(@as(u32, 0), state.trace.reopens);
    try t.expect(!state.trace.continuous_quiet());
    try t.expect(state.trace.recovered);
}

test "station disconnect freezes qualification before admission resumes or connects again" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    state.trace.active = true;
    state.set(10);
    try t.expect(state.claim(11, true, true));
    state.quiet(12);

    state.trace.station_event(false, 13);
    state.fail_connect(13, null);
    state.finish(state.release_due(14).?, 14);
    state.set(15);
    try t.expect(state.claim(16, true, true));
    state.quiet(17);
    state.trace.station_event(true, 18);
    try t.expectEqual(@as(?u64, 13), state.trace.disconnected_us);
    try t.expectEqual(@as(?u64, null), state.trace.connected_us);
    try t.expectEqual(@as(?u64, 12), state.trace.quiet_us);
    try t.expectEqual(@as(u32, 0), state.trace.reopens);
    try t.expect(!state.trace.continuous_quiet());
    try t.expect(!state.trace.recovered);
}

test "unclaimed deadline preserves the alarm observation across a delayed worker and clear or stop" {
    const t = @import("std").testing;
    for ([_]bool{ false, true }) |stop| {
        var state: State = .{};
        state.install();
        state.set(1);
        const key = state.next_deadline().?;
        try t.expect(!state.claim(2, false, false));
        try t.expect(!state.alarm(key, key.at_us - 1));
        try t.expect(state.alarm(key, key.at_us + 10));
        try t.expectEqual(Phase.expired, state.status.phase);
        try t.expect(state.alarm(key, key.at_us + 20));
        if (stop) state.stop(key.at_us + 30) else state.clear(key.at_us + 30);
        try t.expect(!state.claim(key.at_us + 1_000, true, true));
        try t.expectEqual(Phase.available, state.status.phase);
        try t.expectEqual(Release{
            .sequence = key.episode.sequence,
            .outcome = .expired,
            .at_us = key.at_us + 10,
        }, state.status.last_release.?);
    }
}

test "blob scan and CONNECTING status writes preserve a single claim without a reopen" {
    const t = @import("std").testing;
    const Blob = struct {
        fn scheme(state: *State, set: bool, mask: u32, now: u64) void {
            if (!observes(0, mask)) return;
            if (set) state.set(now) else state.clear(now);
        }
    };
    var state: State = .{};
    state.install();
    state.trace.active = true;
    const request = state.request_connect(1, true, false).?;
    Blob.scheme(&state, false, 0xffff, 2);
    Blob.scheme(&state, true, 0x1, 3);
    try t.expect(state.claim(4, true, true));
    state.quiet(5);

    Blob.scheme(&state, false, 0xffff, 6);
    try t.expectEqual(1 + hold_us, state.next_deadline().?.at_us);
    try t.expect(state.release_due(6 + clear_settle_us) == null);
    try t.expectEqual(request, state.status.episode.?.sequence);
    Blob.scheme(&state, true, 0x2, 1_100);
    try t.expect(state.status.episode.?.sequence != request);
    try t.expectEqual(@as(?u64, 4), state.status.claimed_us);
    try t.expectEqual(@as(?u64, 5), state.status.quiet_us);
    try t.expect(!state.claim(1_101, true, true));

    for ([_]u64{ 2_000, 4_000 }) |low| {
        Blob.scheme(&state, false, 0xffff, low);
        const stale = state.next_deadline().?;
        try t.expectEqual(stale.episode.deadline(), stale.at_us);
        try t.expect(!state.alarm(stale, low + 1));
        try t.expect(state.release_due(low + 1) == null);
        Blob.scheme(&state, true, 2, low + 5);
        try t.expect(state.alarm(stale, low + clear_settle_us));
        try t.expect(state.release_due(low + clear_settle_us) == null);
        try t.expectEqual(Phase.paused, state.status.phase);
        try t.expect(state.restore_idle);
    }
    state.trace.station_event(true, 6_000);
    try t.expect(state.station_connected());
    try t.expect(state.trace.continuous_quiet());
    Blob.scheme(&state, false, 0xffff, 6_000);
    Blob.scheme(&state, true, 4, 6_005);
    const deadline = state.next_deadline().?;
    try t.expect(state.release_due(deadline.at_us - 1) == null);
    try t.expect(state.alarm(deadline, deadline.at_us));
    const release = state.release_due(deadline.at_us + 5).?;
    try t.expectEqual(Outcome.cleared, release.outcome);
    try t.expectEqual(deadline.at_us, release.at_us);
    state.finish(release, deadline.at_us + 5);
    try t.expectEqual(@as(u32, 0), state.trace.reopens);
    try t.expect(state.trace.recovered);
}

test "verified stop releases a held episode before the clear settle interval" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    state.set(1);
    try t.expect(state.claim(2, true, true));
    state.quiet(3);
    state.clear(10);
    state.stop(12);
    const release = state.release_due(13).?;
    try t.expectEqual(Outcome.stopped, release.outcome);
    try t.expectEqual(@as(u64, 12), release.at_us);
}

test "an expiry alarm still observes its hold when a clear target is waiting to arm" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    state.set(1);
    try t.expect(state.claim(2, true, true));
    state.quiet(3);
    const expiry = state.next_deadline().?;
    state.clear(expiry.at_us - clear_settle_us - 1);
    try t.expectEqual(expiry.at_us - 1, state.next_deadline().?.at_us);
    try t.expect(state.alarm(expiry, expiry.at_us));
    try t.expectEqual(expiry.at_us, state.observations.expired.?);
    try t.expectEqual(expiry.at_us, state.observations.cleared.?);
    try t.expectEqual(Outcome.expired, state.release_due(expiry.at_us + 1).?.outcome);
}

test "connect request starts the pause before the vendor sets CONNECTING" {
    const t = @import("std").testing;
    var state: State = .{};
    try t.expect(state.request_connect(5, true, false) == null);
    state.install();
    state.trace.active = true;
    const request = state.request_connect(10, true, false).?;
    try t.expectEqual(@as(?u64, 10), state.trace.request_us);
    try t.expectEqual(@as(?u64, null), state.trace.set_us);
    try t.expect(state.claim(12, true, true));
    state.quiet(13);
    try t.expectEqual(request, state.status.episode.?.sequence);
    try t.expectEqual(10 + hold_us, state.next_deadline().?.at_us);
    try t.expectEqual(@as(?u64, 12), state.trace.claim_us);
}

test "connect error or station disconnect releases before any CONNECTING set" {
    const t = @import("std").testing;
    for ([_]bool{ false, true }) |reported_disconnect| {
        var state: State = .{};
        state.install();
        const request = state.request_connect(10, true, false).?;
        try t.expect(state.claim(12, true, true));
        state.quiet(13);
        state.fail_connect(14, if (reported_disconnect) null else request);
        state.fail_connect(15, null);
        const release = state.release_due(16).?;
        try t.expectEqual(Release{ .sequence = request, .outcome = .connect_failed, .at_us = 14 }, release);
        state.finish(release, 16);
        try t.expect(!state.claim(17, true, true));
    }
}

test "a pending connect clear still releases on failure, stop or expiry" {
    const t = @import("std").testing;
    const End = enum { connect_error, disconnect, stop, expiry };
    for ([_]End{ .connect_error, .disconnect, .stop, .expiry }) |end| {
        var state: State = .{};
        state.install();
        const request = state.request_connect(10, true, false).?;
        try t.expect(state.claim(11, true, true));
        state.quiet(12);
        state.set(20);
        state.clear(21);

        const deadline = state.next_deadline().?;
        try t.expectEqual(20 + hold_us, deadline.at_us);
        const at = if (end == .expiry) deadline.at_us else 21 + clear_settle_us + 1;
        const outcome: Outcome = switch (end) {
            .connect_error, .disconnect => failed: {
                state.fail_connect(at, if (end == .connect_error) request else null);
                break :failed .connect_failed;
            },
            .stop => stopped: {
                state.stop(at);
                break :stopped .stopped;
            },
            .expiry => expired: {
                try t.expect(state.alarm(deadline, at));
                break :expired .expired;
            },
        };
        const release = state.release_due(at).?;
        try t.expectEqual(outcome, release.outcome);
        try t.expectEqual(at, release.at_us);
        state.finish(release, at);
        try t.expect(!state.claim(at + 1, true, true));
    }
}

test "CONNECTING set supersedes a connect-request episode without reopening" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    state.trace.active = true;
    const request = state.request_connect(10, true, false).?;
    try t.expect(state.claim(12, true, true));
    state.quiet(13);
    const stale_alarm = state.next_deadline().?;
    state.clear(14);
    state.set(15);
    try t.expect(state.alarm(stale_alarm, 16));
    try t.expect(state.release_due(16) == null);
    try t.expectEqual(Phase.paused, state.status.phase);
    try t.expect(state.status.episode.?.sequence != request);
    try t.expectEqual(@as(?u64, 15), state.trace.set_us);
    try t.expectEqual(@as(?u64, 10), state.trace.request_us);
    try t.expectEqual(@as(?u64, 12), state.trace.claim_us);
    try t.expectEqual(@as(?u64, 13), state.trace.quiet_us);

    state.trace.station_event(true, 20);
    try t.expect(state.station_connected());
    state.clear(21);
    const release = state.release_due(21 + clear_settle_us).?;
    state.finish(release, 22 + clear_settle_us);
    try t.expect(state.trace.continuous_quiet());
    try t.expect(state.trace.recovered);
    try t.expectEqual(@as(u32, 0), state.trace.reopens);
}

test "stale connect error leaves a newer request live and a matching error survives scheme supersession" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    const old = state.request_connect(10, true, false).?;
    state.fail_connect(11, old);
    const current = state.request_connect(12, true, false).?;
    state.fail_connect(12, old);
    try t.expect(state.claim(13, true, false));
    state.quiet(14);
    state.set(15);
    state.fail_connect(16, current);
    const release = state.release_due(17).?;
    try t.expectEqual(Outcome.connect_failed, release.outcome);
    try t.expectEqual(state.status.episode.?.sequence, release.sequence);
    state.finish(release, 18);
    const unclaimed = state.request_connect(19, true, false).?;
    state.fail_connect(20, unclaimed);
    try t.expect(!state.claim(21, true, false));
}

test "duplicate connect while connecting leaves the accepted request and hold intact" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    const accepted = state.request_connect(10, true, false).?;
    try t.expect(state.request_connect(11, true, false) == null);
    try t.expect(state.claim(12, true, true));
    state.quiet(13);
    const duplicate = state.request_connect(14, true, true);
    try t.expect(duplicate == null);
    if (duplicate) |key| state.fail_connect(15, key);
    try t.expectEqual(accepted, state.connect_request.?);
    try t.expectEqual(accepted, state.status.episode.?.sequence);
    try t.expect(state.release_due(16) == null);
    try t.expectEqual(Phase.paused, state.status.phase);
    try t.expect(state.status.last_release == null);
}

test "connect while connected publishes nothing even when no episode is live" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    try t.expect(state.request_connect(10, false, false) == null);
    try t.expect(!state.claim(11, true, true));
    try t.expect(state.latest == null);
    try t.expect(state.next_deadline() == null);
    try t.expect(state.status.last_release == null);
}

test "an in-flight vendor connect blocks a request even without a live episode" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    try t.expect(state.request_connect(10, true, true) == null);
    try t.expect(state.latest == null);
}

test "fresh connect queues while an ended association claim remains pinned" {
    const t = @import("std").testing;
    for ([_]enum { disconnect, stop, remove, clear }{ .disconnect, .stop, .remove, .clear }) |end| {
        var state: State = .{};
        state.install();
        state.set(1);
        try t.expect(state.claim(2, true, true));
        state.quiet(3);
        const old = state.status.episode.?;
        switch (end) {
            .disconnect => state.fail_connect(4, null),
            .stop => state.stop(4),
            .remove => {
                state.remove(4);
                state.install();
            },
            .clear => state.clear(4),
        }
        const now = 4 + clear_settle_us;
        try t.expectEqual(old.sequence, state.release_due(now).?.sequence);
        const request = state.request_connect(now + 1, true, false);
        try t.expectEqual(@as(?u64, old.sequence +% 1), request);
        try t.expect(state.release_due(now + 2) == null);
        try t.expectEqual(request.?, state.status.episode.?.sequence);
        try t.expect(state.restore_idle);
    }
}

test "successor connect inherits quiet before the worker can restore RX" {
    const t = @import("std").testing;
    const End = enum { disconnect, vendor_error, stop, remove, clear };
    for ([_]End{ .disconnect, .vendor_error, .stop, .remove, .clear }) |end| {
        var state: State = .{};
        state.install();
        state.trace.active = true;
        const first = state.request_connect(10, true, false).?;
        state.set(11);
        try t.expect(state.claim(12, true, true));
        state.quiet(13);
        const old = state.status.episode.?;
        const stale = state.next_deadline().?;
        switch (end) {
            .disconnect => state.fail_connect(14, null),
            .vendor_error => state.fail_connect(14, first),
            .stop => state.stop(14),
            .remove => {
                state.remove(14);
                state.install();
            },
            .clear => state.clear(14),
        }
        // The worker could not release the old pin during an RF transition.
        // The next Wi-Fi handler starts before that transition releases it.
        const successor = state.request_connect(15, true, false).?;
        // A release result here sends the worker through Enable and idle RX restore.
        try t.expectEqual(@as(?Release, null), state.release_due(16));
        try t.expectEqual(Phase.paused, state.status.phase);
        try t.expectEqual(successor, state.status.episode.?.sequence);
        try t.expectEqual(@as(?u64, 13), state.status.quiet_us);
        try t.expectEqual(@as(?u64, null), state.status.reopened_us);
        try t.expect(state.restore_idle);
        try t.expectEqual(@as(u32, 0), state.trace.reopens);
        try t.expect(state.alarm(stale, 16));
        try t.expectEqual(successor, state.next_deadline().?.episode.sequence);
        if (end != .clear) {
            try t.expectEqual(Release{
                .sequence = old.sequence,
                .outcome = if (end == .stop or end == .remove) .stopped else .connect_failed,
                .at_us = 14,
            }, state.status.last_release.?);
        }
        state.fail_connect(17, successor);
        const final = state.release_due(18).?;
        try t.expectEqual(successor, final.sequence);
        state.finish(final, 19);
        try t.expectEqual(Phase.available, state.status.phase);
        try t.expectEqual(@as(u32, 1), state.trace.reopens);
    }
}

test "successor CONNECTING clear keeps its settle deadline across claim handoff" {
    const t = @import("std").testing;
    const End = enum { disconnect, vendor_error, stop, remove };
    for ([_]End{ .disconnect, .vendor_error, .stop, .remove }) |end| {
        for ([_]bool{ false, true }) |explicit_connect| {
            for ([_]enum { settle, set_before_handoff, set_after_handoff, cancel }{
                .settle, .set_before_handoff, .set_after_handoff, .cancel,
            }) |action| {
                var state: State = .{};
                state.install();
                const first = state.request_connect(10, true, false).?;
                state.set(11);
                try t.expect(state.claim(12, true, true));
                state.quiet(13);
                const old = state.status.episode.?;
                switch (end) {
                    .disconnect => state.fail_connect(14, null),
                    .vendor_error => state.fail_connect(14, first),
                    // StaStop and verified stop use this same reducer entry.
                    .stop => state.stop(14),
                    .remove => {
                        state.remove(14);
                        state.install();
                    },
                }
                if (explicit_connect) try t.expect(state.request_connect(15, true, false) != null);
                state.set(16);
                state.clear(17);
                state.clear(18);
                try t.expect(!state.live);
                try t.expect(state.status.episode.?.matches(old));
                if (action == .cancel) {
                    state.fail_connect(18, null);
                    state.clear(18);
                    try t.expectEqual(old.sequence, state.release_due(19).?.sequence);
                    continue;
                }
                if (action == .set_before_handoff) state.set(18);
                const successor = state.latest.?;

                // RF settlement delayed the worker beyond the low edge. A
                // release result here would reopen admission before settle.
                try t.expectEqual(@as(?Release, null), state.release_due(19));
                try t.expectEqual(Phase.paused, state.status.phase);
                try t.expect(state.status.episode.?.matches(successor));
                try t.expectEqual(@as(?u64, null), state.status.reopened_us);
                try t.expect(state.restore_idle);

                const settle = 17 + clear_settle_us;
                const alarm = state.next_deadline().?;
                const deadline = if (action == .set_before_handoff or explicit_connect) successor.deadline() else settle;
                try t.expectEqual(Deadline{ .episode = successor, .at_us = deadline }, alarm);
                try t.expect(state.release_due(settle - 1) == null);
                if (action == .set_before_handoff) {
                    try t.expect(state.release_due(settle) == null);
                    try t.expect(state.live);
                } else if (action == .set_after_handoff) {
                    state.set(settle - 1);
                    try t.expect(state.alarm(alarm, settle));
                    try t.expect(state.release_due(settle) == null);
                    try t.expect(state.live);
                    try t.expectEqual(Phase.paused, state.status.phase);
                } else {
                    if (explicit_connect) {
                        try t.expect(state.release_due(settle) == null);
                        try t.expect(state.station_connected());
                    } else {
                        try t.expect(state.alarm(alarm, settle));
                    }
                    try t.expectEqual(Release{
                        .sequence = successor.sequence,
                        .outcome = .cleared,
                        .at_us = settle,
                    }, state.release_due(settle).?);
                }
            }
        }
    }
}

test "qualification records inherited quiet after station stop and queued handoff" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    state.set(10);
    try t.expect(state.claim(11, true, true));
    state.quiet(12);
    state.stop(13);

    state.trace = .{ .active = true };
    const successor = state.request_connect(14, true, false).?;
    try t.expect(state.status.episode.?.sequence != successor);
    try t.expect(state.release_due(15) == null);
    try t.expectEqual(successor, state.status.episode.?.sequence);
    try t.expectEqual(@as(?u64, 12), state.status.quiet_us);
    state.trace.station_event(true, 16);
    try t.expect(state.station_connected());
    try t.expectEqual(@as(?u64, 15), state.trace.quiet_us);
    try t.expectEqual(@as(?u64, 15), state.trace.claim_us);
    try t.expect(state.trace.continuous_quiet());

    state.set(17);
    state.clear(18);
    const settle = 18 + clear_settle_us;
    state.finish(state.release_due(settle).?, settle);
    try t.expect(state.trace.recovered);
}

test "qualification records inherited quiet on immediate association transfer" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    state.set(10);
    try t.expect(state.claim(11, true, true));
    state.quiet(12);
    state.clear(13);

    state.trace = .{ .active = true };
    const successor = state.request_connect(14, true, false).?;
    try t.expectEqual(successor, state.status.episode.?.sequence);
    try t.expectEqual(@as(?u64, 12), state.status.quiet_us);
    state.set(15);
    state.trace.station_event(true, 16);
    try t.expect(state.station_connected());
    try t.expectEqual(@as(?u64, 14), state.trace.quiet_us);
    try t.expectEqual(@as(?u64, 14), state.trace.claim_us);
    try t.expect(state.trace.continuous_quiet());
}

test "qualification waits for Sleep when the transferred claim is still entering" {
    const t = @import("std").testing;
    var state: State = .{};
    state.install();
    state.set(10);
    try t.expect(state.claim(11, true, true));

    state.trace = .{ .active = true };
    state.set(12);
    try t.expectEqual(@as(?u64, 12), state.trace.claim_us);
    try t.expectEqual(@as(?u64, null), state.trace.quiet_us);
    state.quiet(13);
    state.trace.station_event(true, 14);
    try t.expectEqual(@as(?u64, 13), state.trace.quiet_us);
    try t.expect(state.trace.continuous_quiet());
}
