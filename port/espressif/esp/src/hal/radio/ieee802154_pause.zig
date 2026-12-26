//! Resident Wi-Fi status ingress and the common-lifetime admission task.
const std = @import("std");
const microzig = @import("microzig");
const rtos = @import("../rtos.zig");
const admission = @import("ieee802154_admission.zig");
const episode = @import("association_episode.zig");
const wiring = @import("association_wiring.zig");
const timer = @import("timer.zig");
const fatal = @import("fatal.zig");
const host_test = @import("callback_context.zig").host_test;
const Radio = if (host_test) TestRadio else @import("ieee802154/portable.zig").Radio;
const enhanced = if (host_test) false else @import("ieee802154/portable_enhanced.zig").enabled;
const builtin = @import("builtin");

pub const selected = @import("radios.zig").association_pause_selected;
pub const Status = episode.Status;
pub const Trace = episode.Trace;
pub const trace_enabled = episode.trace_enabled;

pub fn bench_trace_begin_locked() void {
    state.trace = .{ .active = true };
}

pub fn bench_station_event_locked(connected: bool) void {
    if (comptime trace_enabled) {
        if (state.trace.active)
            state.trace.station_event(connected, @import("../time.zig").get_time_since_boot().to_us());
    }
}

pub fn bench_trace_locked() Trace {
    return state.trace;
}

pub fn bench_trace_take_recovery_locked() ?bool {
    if (!state.trace.active) return null;
    const recovered = state.trace.recovered;
    state.trace = .{};
    return recovered;
}

var state: episode.State = .{};
var task: ?*rtos.Task = null;
var running = false;
var pinned: ?*Radio = null;
var pending = false;
var wake: rtos.PriorityWaitQueue = .{};
var cleanup_waiters: rtos.PriorityWaitQueue = .{};
var client_turns: usize = 0;
var clock_failed = false;

pub fn init(gpa: std.mem.Allocator) !void {
    if (builtin.mode == .debug and !host_test)
        @compileError("Wi-Fi with IEEE 802.15.4 does not fit the ESP32-C6 in Debug; select a release mode");
    timer.PauseDeadline.reserve();
    errdefer timer.PauseDeadline.close_locked();
    const worker = try rtos.spawn(gpa, run, .{}, .{
        .name = "radio_admission",
        .stack_size = comptime @import("ieee802154/stacks.zig").admission_task(enhanced, builtin.mode),
    });
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    task = worker;
    running = true;
    rtos.reserve_admission_priority(worker);
    signal_locked();
}

pub fn close_locked() void {
    if (task == null) return;
    if (pinned != null) fatal.panic("association admission still pins the MAC at final release");
    running = false;
    pending = false;
    timer.PauseDeadline.close_locked();
    wake_worker_locked();
}

pub fn join(gpa: std.mem.Allocator) void {
    const worker = task orelse return;
    rtos.wait_and_free(gpa, worker);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    task = null;
    state = .{};
    clock_failed = false;
}

pub inline fn install_locked() void {
    state.install();
}

pub fn remove_locked() void {
    if (!state.installed) return;
    state.remove(if (state.held()) live_clock() else 0);
    signal_locked();
}

pub fn connect_requested_locked(station_idle: bool, connect_pending: bool) ?u64 {
    if (!state.can_request_connect(station_idle, connect_pending)) return null;
    const now = ingress_clock_locked() orelse return null;
    const request = state.request_connect(now, station_idle, connect_pending);
    signal_locked();
    return request;
}

/// A null request denotes StaDisconnected from the installed Wi-Fi session.
pub fn connect_failed_locked(request: ?u64) void {
    if (!running or !state.installed) return;
    if (request) |key| if (state.connect_request != key) return;
    state.fail_connect(if (state.held()) live_clock() else 0, request);
    signal_locked();
}

pub fn station_connected_locked() void {
    bench_station_event_locked(true);
    if (state.station_connected()) signal_locked();
}

pub fn observe_status(set: bool, kind: u32, mask: u32) linksection(".iram1.esp154") void {
    if (!episode.observes(kind, mask)) return;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (!set and !state.can_clear()) return;
    const now = ingress_clock_locked() orelse return;
    if (set) state.set(now) else state.clear(now);
    signal_locked();
}

inline fn ingress_clock_locked() ?u64 {
    if (!running or !state.installed) return null;
    return timer.PauseDeadline.now() orelse {
        clock_failed = clock_failed or state.held();
        state.live = false;
        signal_locked();
        return null;
    };
}

/// Commit the stop after verification and after dropping the RF lock.
pub fn verified_stop() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    wait_for_cleanup_locked();
    station_stopped_locked();
}

/// StaStop also covers station removal by a mode change.
pub fn station_stopped_locked() void {
    if (!state.installed) return;
    state.stop(if (state.held()) live_clock() else 0);
    signal_locked();
}

pub fn wait_for_cleanup() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    wait_for_cleanup_locked();
}

pub fn wait_for_cleanup_locked() void {
    while (state.status.phase == .fault_cleanup) cleanup_waiters.wait(null);
}

pub fn signal_locked() linksection(".iram1.esp154") void {
    if (!running) return;
    pending = true;
    wake_worker_locked();
}

inline fn wake_worker_locked() void {
    var higher = false;
    wake.wake_one(&higher);
    rtos.reschedule_if_needed(higher, false);
}

pub inline fn signal_transition_finished_locked() void {
    if (selected or (host_test and task != null)) signal_locked();
}

const AlarmHooks = struct {
    pub const incumbent_locked = Radio.pause_incumbent_locked;
    pub const signal = signal_locked;
};

pub fn deadline_prompt_locked(key: episode.Deadline, now: ?u64) linksection(".iram1.esp154") bool {
    return wiring.service_alarm_locked(&state, &clock_failed, key, now, AlarmHooks);
}

pub fn begin_client() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    client_turns += 1;
}

pub fn end_client() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    client_turns -= 1;
    signal_locked();
}

pub inline fn held_locked(self: *const Radio) bool {
    return pinned == self and state.held();
}

pub inline fn held_state_locked(self: *const Radio) ?*episode.State {
    return if (held_locked(self)) &state else null;
}

pub inline fn cleanup_owned_locked(self: *const Radio) bool {
    return pinned == self and state.status.phase == .fault_cleanup;
}

pub fn status_locked(self: *const Radio) Status {
    if (Radio.pause_incumbent_locked() != self) return .{};
    return state.status;
}

pub fn retire_client_locked(self: *Radio) void {
    if (!held_locked(self)) return;
    const now = live_clock();
    timer.PauseDeadline.disarm_locked();
    release_claim_locked(self, .{
        .sequence = state.status.episode.?.sequence,
        .outcome = .client_retired,
        .at_us = now,
    }, now);
}

fn release_claim_locked(handle: *Radio, result: episode.Release, now: u64) void {
    state.finish(result, now);
    pinned = null;
    handle.pause_notify_locked();
    // A set after verified stop may already be pending.
    signal_locked();
}

const FaultHooks = struct {
    pub const disarm = timer.PauseDeadline.disarm_locked;
    pub const signal = signal_locked;
};

pub fn fault_locked(self: *Radio) linksection(".iram1.esp154") void {
    if (!held_locked(self)) return;
    const now = timer.PauseDeadline.now() orelse fatal.panic("association pause fault clock failed");
    wiring.publish_fault_locked(&state, now, self, FaultHooks);
}

fn live_clock() u64 {
    return timer.PauseDeadline.now() orelse fatal.panic("association pause settlement clock failed");
}

const Worker = struct {
    pub const enter = microzig.interrupt.enter_critical_section;

    pub fn next_locked() wiring.WorkerWork(Radio) {
        while (task == null or (running and !pending)) wake.wait(null);
        if (!running) return .stop;
        pending = false;
        if (clock_failed) fatal.panic("association pause deadline clock failed");
        const incumbent = Radio.pause_incumbent_locked();
        if (incumbent) |mac| mac.pause_begin_service_locked();
        defer if (incumbent) |mac| mac.pause_end_service_locked();
        if (state.status.phase != .fault_cleanup) service_locked();
        if (state.status.phase == .fault_cleanup) return .{ .cleanup = pinned.? };
        return .idle;
    }

    pub fn cleaned_locked(handle: *Radio) void {
        wiring.complete_cleanup_locked(&state, &pinned, handle);
        var higher = false;
        cleanup_waiters.wake_all(&higher);
        rtos.reschedule_if_needed(higher, false);
        signal_locked();
    }
};

// Not inlined: the stack depth check starts at this symbol.
noinline fn run() void {
    while (wiring.worker_step(Worker)) {}
}

fn service_locked() void {
    const mac = Radio.pause_incumbent_locked();
    const blocked = client_turns != 0 or !admission.pause_transition_available_locked();
    if (pinned != null or (state.live and state.status.phase == .available)) {
        const now = timer.PauseDeadline.now() orelse {
            if (pinned != null) fatal.panic("association pause service clock failed");
            state.live = false;
            timer.PauseDeadline.disarm_locked();
            return;
        };
        const eligible = if (mac) |handle| !blocked and handle.pause_eligible_locked() else false;
        if (wiring.claim_locked(&state, now, eligible, mac)) {
            const handle = mac.?;
            pinned = handle;
            handle.pause_notify_locked();
            handle.pause_sleep_locked();
            if (state.status.phase == .fault_cleanup) return;
            if (comptime Radio.pause_can_owe_idle) if (handle.pause_idle_owed_locked()) state.owe_idle();
            state.quiet(live_clock());
            handle.pause_notify_locked();
        }
        if (pinned) |handle| {
            const previous = state.status.episode.?;
            if (state.release_due(live_clock())) |result| {
                if (!blocked) {
                    state.status.phase = .resuming;
                    timer.PauseDeadline.disarm_locked();
                    handle.pause_resume_locked(state.restore_idle);
                    if (state.status.phase == .fault_cleanup) return;
                    release_claim_locked(handle, result, live_clock());
                    return;
                }
            } else if (!state.status.episode.?.matches(previous)) {
                handle.pause_notify_locked();
            }
        }
    }

    if (state.next_deadline()) |target| timer.PauseDeadline.arm_locked(target) else timer.PauseDeadline.disarm_locked();
}

// Stand in for the MAC hardware. The test runs the production admission
// worker, wait queue, transition predicates and deadline bookkeeping.
const TestRadio = struct {
    var incumbent: ?*TestRadio = null;
    /// Idle RX at the claim, and owed by a TX that the pause's Sleep ended.
    idle: bool = true,
    owes_idle: bool = false,
    sleeps: usize = 0,
    resumes: usize = 0,
    restored_idle: ?bool = null,
    /// Services that the worker started, in all and before each sampling call.
    services: usize = 0,
    sampled_in: [2]?usize = .{ null, null },
    ended_after: [3]usize = @splat(0),
    /// How long Sleep takes.
    sleep_us: u64 = 0,

    pub fn pause_begin_service_locked(self: *TestRadio) void {
        self.services += 1;
    }

    /// What the worker had done when its service ended.
    pub fn pause_end_service_locked(self: *TestRadio) void {
        self.ended_after = .{ self.services, self.sleeps, self.resumes };
    }

    fn pause_incumbent_locked() ?*TestRadio {
        return incumbent;
    }

    fn pause_eligible_locked(_: *const TestRadio) bool {
        return true;
    }

    pub fn pause_idle_locked(self: *const TestRadio) bool {
        return self.idle;
    }

    pub fn pause_notify_locked(_: *const TestRadio) void {}

    fn pause_sleep_locked(self: *TestRadio) void {
        self.sleeps += 1;
        self.sampled_in[0] = self.services;
        if (self.sleep_us != 0) TestWorker.set_time(live_clock() + self.sleep_us);
    }

    const pause_can_owe_idle = true;

    fn pause_idle_owed_locked(self: *const TestRadio) bool {
        return self.sleeps != 0 and self.owes_idle;
    }

    fn pause_resume_locked(self: *TestRadio, idle: bool) void {
        self.resumes += 1;
        self.sampled_in[1] = self.services;
        self.restored_idle = idle;
    }

    pub fn pause_cleanup_rf(_: *TestRadio) void {
        unreachable;
    }
};

pub const TestWorker = struct {
    const systimer = @import("../systimer.zig");
    var caller: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };

    mac: TestRadio = .{},
    worker: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .highest, .state = .suspended },

    pub fn init(self: *TestWorker) void {
        rtos.TestScheduler.init(&caller);
        systimer.TestTimeline.reset();
        timer.PauseDeadline.reserve();
        TestRadio.incumbent = &self.mac;
        task = &self.worker;
        state.install();
        running = true;
    }

    pub fn deinit(_: *TestWorker) void {
        timer.PauseDeadline.close_locked();
        TestRadio.incumbent = null;
        pinned = null;
        task = null;
        state = .{};
        running = false;
        pending = false;
        wake = .{};
        systimer.TestTimeline.reset();
        rtos.TestScheduler.init(&caller);
    }

    pub fn set_time(us: u64) void {
        systimer.TestTimeline.seed_ticks(us * systimer.ticks_per_us());
    }

    pub fn step() !void {
        try std.testing.expect(pending);
        try std.testing.expect(wiring.worker_step(Worker));
    }

    pub fn settle_stop() !void {
        try step();
        // A claim release prompts a follow-up check for successors.
        if (pending) try step();
        try expect_quiescent();
    }

    pub fn register_waiter(waiter: *rtos.PriorityWaitQueue.Waiter) void {
        std.debug.assert(!pending);
        rtos.TestScheduler.register_waiter(&wake, waiter);
    }

    pub fn active() bool {
        return task != null;
    }

    pub fn retire_mac(self: *TestWorker) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        retire_client_locked(&self.mac);
        TestRadio.incumbent = null;
    }

    pub fn close_if_last() void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (active() and TestRadio.incumbent == null) close_locked();
    }

    pub fn expect_quiescent() !void {
        const t = std.testing;
        try t.expectEqual(@as(?*Radio, null), pinned);
        try t.expectEqual(@as(?episode.Deadline, null), timer.PauseDeadline.TestAlarm.deadline());
        try t.expectEqual(false, timer.PauseDeadline.TestAlarm.enabled);
        try t.expectEqual(false, timer.PauseDeadline.TestAlarm.pending);
        try t.expectEqual(false, pending);
        try t.expect(wake.list.first == null and cleanup_waiters.list.first == null);
    }

    pub fn expect_exit() !void {
        try std.testing.expect(!wiring.worker_step(Worker));
        try std.testing.expect(!timer.PauseDeadline.TestAlarm.routed);
        try expect_quiescent();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        signal_transition_finished_locked();
        try expect_quiescent();
    }
};

test "association worker claims on client, RF or peer release without another Wi-Fi event" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    const Fixture = struct {
        const Turn = enum { client, rf, peer };

        fn end(turn: Turn) void {
            switch (turn) {
                .client => end_client(),
                .rf => admission.unlock_rf_transition(),
                .peer => admission.settle_peer(.idle),
            }
        }
    };
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    for ([_]Fixture.Turn{ .client, .rf, .peer }) |turn| {
        var worker: TestWorker = .{};
        worker.init();
        defer worker.deinit();

        switch (turn) {
            .client => begin_client(),
            .rf => admission.rf_transition.lock(),
            .peer => try admission.claim_live_peer_locked(),
        }
        var held = true;
        defer if (held) Fixture.end(turn);

        TestWorker.set_time(100);
        const request = connect_requested_locked(true, false).?;
        try TestWorker.step();
        try t.expectEqual(episode.Phase.available, state.status.phase);
        try t.expect(state.live);
        try t.expectEqual(@as(usize, 0), worker.mac.sleeps);

        var waiter: rtos.PriorityWaitQueue.Waiter = .{ .task = &worker.worker };
        TestWorker.register_waiter(&waiter);
        TestWorker.set_time(200);
        Fixture.end(turn);
        held = false;

        try t.expectEqual(.ready, worker.worker.state);
        try t.expect(rtos.TestScheduler.switch_pending);
        try TestWorker.step();
        try t.expectEqual(episode.Phase.paused, state.status.phase);
        try t.expectEqual(request, state.status.episode.?.sequence);
        try t.expectEqual(@as(?u64, 200), state.status.claimed_us);
        try t.expectEqual(@as(usize, 1), worker.mac.sleeps);
        try t.expect(state.restore_idle);
    }
}

test "a second ingress clock failure keeps the first failure's flag" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    const systimer = @import("../systimer.zig");
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    var worker: TestWorker = .{};
    worker.init();
    defer worker.deinit();
    begin_client();
    defer end_client();
    defer clock_failed = false;

    TestWorker.set_time(100);
    _ = connect_requested_locked(true, false).?;
    try TestWorker.step();
    TestWorker.set_time(200);
    try t.expect(!state.held());
    // Reach a held phase, where the first failure sets the flag.
    state.status.phase = .paused;
    systimer.TestTimeline.set_stopped(true);
    defer systimer.TestTimeline.set_stopped(false);
    observe_status(true, 0, 0x2);
    try t.expect(clock_failed);
    // A second failure with nothing held must not clear it.
    state.status.phase = .available;
    observe_status(true, 0, 0x2);
    try t.expect(clock_failed);
}

test "a failed deadline clock read keeps the first failure's flag" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    const systimer = @import("../systimer.zig");
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    var worker: TestWorker = .{};
    worker.init();
    defer worker.deinit();
    begin_client();
    defer end_client();
    defer clock_failed = false;

    TestWorker.set_time(100);
    _ = connect_requested_locked(true, false).?;
    try TestWorker.step();
    TestWorker.set_time(200);
    try t.expect(!state.held());
    // Reach a held phase, where the first failure sets the flag.
    state.status.phase = .paused;
    systimer.TestTimeline.set_stopped(true);
    defer systimer.TestTimeline.set_stopped(false);
    observe_status(true, 0, 0x2);
    try t.expect(clock_failed);
    // A failed deadline alarm read with nothing held must not clear it.
    state.status.phase = .available;
    try t.expect(deadline_prompt_locked(.{ .episode = .{ .session = 0, .sequence = 0, .set_us = 0 }, .at_us = 0 }, null));
    try t.expect(clock_failed);
}

test "a pause restores idle RX that a TX ended by its Sleep asked for" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    for ([_]bool{ false, true }) |idle| for ([_]bool{ false, true }) |owes_idle| for ([_]bool{ false, true }) |client_sleeps| {
        errdefer std.debug.print("idle {} owed {} client sleeps {}\n", .{ idle, owes_idle, client_sleeps });
        var worker: TestWorker = .{ .mac = .{ .idle = idle, .owes_idle = owes_idle } };
        worker.init();
        defer worker.deinit();
        TestWorker.set_time(100);
        const request = connect_requested_locked(true, false).?;
        try TestWorker.step();
        try t.expectEqual(episode.Phase.paused, state.status.phase);
        if (client_sleeps) held_state_locked(&worker.mac).?.withdraw_idle();
        TestWorker.set_time(200);
        connect_failed_locked(request);
        try TestWorker.settle_stop();
        try t.expectEqual(@as(usize, 1), worker.mac.resumes);
        try t.expectEqual(@as(?bool, (idle or owes_idle) and !client_sleeps), worker.mac.restored_idle);
    };
}

test "the worker's Sleep and resume in one turn share one service" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    var worker: TestWorker = .{ .mac = .{ .sleep_us = episode.hold_us } };
    worker.init();
    defer worker.deinit();
    TestWorker.set_time(100);
    _ = connect_requested_locked(true, false).?;
    // The episode ends while its Sleep runs, so the same turn resumes.
    try TestWorker.step();
    try t.expectEqual(@as(usize, 1), worker.mac.resumes);
    try t.expectEqual([2]?usize{ 1, 1 }, worker.mac.sampled_in);
    // And its end comes after both.
    try t.expectEqual([3]usize{ 1, 1, 1 }, worker.mac.ended_after);
}
