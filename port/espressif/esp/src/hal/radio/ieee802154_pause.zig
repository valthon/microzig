//! Resident Wi-Fi status ingress and the common-lifetime admission task.
const std = @import("std");
const microzig = @import("microzig");
const rtos = @import("../rtos.zig");
const admission = @import("ieee802154_admission.zig");
const episode = @import("association_episode.zig");
const wiring = @import("association_wiring.zig");
const timer = @import("timer.zig");
const fatal = @import("fatal.zig");
const sleep_status = @import("coex_sleep_status.zig");
const host_test = @import("callback_context.zig").host_test;
const Radio = if (host_test) TestRadio else @import("ieee802154/portable.zig").Radio;
const enhanced = if (host_test) false else @import("ieee802154/portable_enhanced.zig").enabled;
const builtin = @import("builtin");

pub const selected = @import("radios.zig").association_pause_selected;
pub const shared = selected and microzig.options.hal.radio.wifi_connect_pause == .shared;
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
var status: sleep_status.State = .{};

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
    state.shared = shared;
    state.install();
}

pub fn remove_locked() void {
    if (!state.installed) return;
    state.remove(if (state.held()) live_clock() else 0);
    status.retire_wifi();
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

pub inline fn handshake_started_locked(now: u64, end: u64) void {
    if (!running or !state.installed) return;
    state.wait = .{ .event = now, .end = end };
    signal_locked();
}

pub inline fn handshake_ended_locked() void {
    if (state.wait == null) return;
    state.wait = null;
    signal_locked();
}

pub fn key_frame() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const wait = state.wait orelse return;
    const now = ingress_clock_locked() orelse return;
    if (!episode.before(now, wait.end)) return;
    state.wait.?.event = now;
    signal_locked();
}

pub fn observe_status(set: bool, kind: u32, mask: u32) linksection(".iram1.esp154") void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (comptime releases_status) {
        if (status.record_wifi(set, kind, mask, timer.PauseDeadline.now)) signal_locked();
    }
    if (!episode.observes(kind, mask)) return;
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

/// Whether this image releases the 802.15.4 status in Sleep.
pub const releases_status = (selected or host_test) and Radio.sleep_release_us != null;

/// The client lifecycle task publishes the status that it has set, or withdraws it before it
/// clears it.
pub fn status_enrolled(enrolled: bool) void {
    if (comptime !releases_status) return;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    status.target = if (enrolled) .held else .none;
}

/// The end of a driver service, in any context.
pub inline fn record_activity_locked(activity: sleep_status.Activity) void {
    if (comptime !releases_status) return;
    if (status.record(activity, timer.PauseDeadline.now)) signal_locked();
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
        while (task == null or (running and !pending)) {
            if (wait_locked()) |target| return .{ .status = target };
        }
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

    /// Wait for the next wake, or return the status to change to. Not inlined: the driver's Sleep
    /// and resume run on this task's stack below `run`, whose frame therefore has to stay small.
    noinline fn wait_locked() ?sleep_status.Target {
        switch (if (task == null) .idle else next_status_locked()) {
            .change => |target| {
                // The lock is free, so this does not wait. `change_status` gives it up.
                admission.rf_transition.lock();
                status.target = target;
                return target;
            },
            .wait => |us| wake.wait(.from_us_at_least(@intCast(us))),
            .idle => wake.wait(null),
        }
        return null;
    }

    fn next_status_locked() sleep_status.Next {
        if (comptime !releases_status) return .idle;
        const mac = Radio.pause_incumbent_locked() orelse return .idle;
        // A clock fault can turn the MAC off without a service.
        _ = status.record(mac.pause_activity_locked(), timer.PauseDeadline.now);
        const next = status.next(timer.PauseDeadline.now(), Radio.sleep_release_us.?);
        // Whatever blocks a change signals its end.
        if (next == .change and (pinned != null or client_turns != 0 or
            !admission.pause_transition_available_locked())) return .idle;
        return next;
    }

    pub noinline fn change_status(target: sleep_status.Target) void {
        defer admission.unlock_rf_transition();
        if (comptime !releases_status) unreachable;
        switch (target) {
            .held => Vendor.status_enable(),
            .released => Vendor.status_disable(),
            .none => unreachable,
        }
    }

    pub fn cleaned_locked(handle: *Radio) void {
        wiring.complete_cleanup_locked(&state, &pinned, handle);
        var higher = false;
        cleanup_waiters.wake_all(&higher);
        rtos.reschedule_if_needed(higher, false);
        signal_locked();
    }
};

const Vendor = if (host_test) TestVendor else struct {
    const coex = @import("ieee802154_coex.zig");
    const status_enable = coex.esp_coex_ieee802154_status_enable;
    const status_disable = coex.esp_coex_ieee802154_status_disable;
};

// Not inlined: the stack depth check starts at this symbol.
noinline fn run() void {
    while (wiring.worker_step(Worker)) {}
}

fn service_locked() void {
    const mac = Radio.pause_incumbent_locked();
    const blocked = client_turns != 0 or !admission.pause_transition_available_locked();
    var sampled: u64 = 0;
    if (pinned != null or (state.live and state.status.phase == .available)) {
        const now = timer.PauseDeadline.now() orelse {
            if (pinned != null) fatal.panic("association pause service clock failed");
            state.live = false;
            timer.PauseDeadline.disarm_locked();
            return;
        };
        sampled = now;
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
            sampled = live_clock();
            if (state.release_due(sampled)) |result| {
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
                // A successor can already be in its scan or an open share.
                if (state.shared) signal_locked();
            }
        }
    }

    if (state.worker_deadline(sampled)) |target| timer.PauseDeadline.arm_locked(target) else timer.PauseDeadline.disarm_locked();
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
    activity: sleep_status.Activity = .awake,

    const sleep_release_us: ?u32 = 10_000;

    fn pause_activity_locked(self: *const TestRadio) sleep_status.Activity {
        return self.activity;
    }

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
        self.activity = .asleep;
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
        if (idle) self.activity = .awake;
    }

    pub fn pause_cleanup_rf(_: *TestRadio) void {
        std.debug.assert(state.status.phase == .fault_cleanup);
    }
};

const TestVendor = struct {
    var calls: std.ArrayList(sleep_status.Target) = .empty;
    var storage: [8]sleep_status.Target = undefined;
    var during: ?*const fn () void = null;

    fn reset() void {
        calls = .initBuffer(&storage);
        during = null;
    }

    fn status_enable() void {
        call(.held);
    }

    fn status_disable() void {
        call(.released);
    }

    fn call(target: sleep_status.Target) void {
        std.debug.assert(!admission.rf_transition.is_idle());
        calls.appendAssumeCapacity(target);
        if (during) |hook| hook();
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
        status = .{};
        TestVendor.reset();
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
        status = .{};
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

    /// Run the worker until it would wait. Returns how long it would.
    fn run_status(self: *TestWorker, now_us: u64, activity: sleep_status.Activity) !sleep_status.Next {
        set_time(now_us);
        self.mac.activity = activity;
        record_activity_locked(activity);
        return run_until_wait();
    }

    fn run_until_wait() !sleep_status.Next {
        for (0..16) |_| {
            const next = Worker.next_status_locked();
            if (!pending and next != .change) return next;
            try std.testing.expect(wiring.worker_step(Worker));
        }
        return error.WorkerSpins;
    }

    fn expect_calls(expected: []const sleep_status.Target) !void {
        try std.testing.expectEqualSlices(sleep_status.Target, expected, TestVendor.calls.items);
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

test "a sleeping MAC releases its status after the delay and takes it back when it wakes" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    var worker: TestWorker = .{};
    worker.init();
    defer worker.deinit();

    // Enable leaves the MAC asleep, and the end of the client's turn wakes the task.
    begin_client();
    worker.mac.activity = .asleep;
    TestWorker.set_time(1_000);
    status_enrolled(true);
    end_client();
    try t.expectEqual(sleep_status.Next{ .wait = 10_000 }, try TestWorker.run_until_wait());
    try TestWorker.expect_calls(&.{});
    try t.expectEqual(.idle, try worker.run_status(11_000, .asleep));
    try TestWorker.expect_calls(&.{.released});
    try t.expectEqual(.idle, try worker.run_status(12_000, .awake));
    try TestWorker.expect_calls(&.{ .released, .held });
    // A short Sleep changes nothing.
    try t.expectEqual(sleep_status.Next{ .wait = 10_000 }, try worker.run_status(13_000, .asleep));
    try t.expectEqual(.idle, try worker.run_status(22_999, .awake));
    try t.expectEqual(.idle, try worker.run_status(50_000, .awake));
    try TestWorker.expect_calls(&.{ .released, .held });
}

test "a change of activity during a status call starts the opposite call" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    const Fixture = struct {
        var mac: *TestRadio = undefined;

        fn turn() void {
            const activity: sleep_status.Activity = switch (TestVendor.calls.items.len) {
                // Awake in the clear call, and in the set call asleep again.
                1 => .awake,
                2 => .asleep,
                else => return,
            };
            mac.activity = activity;
            record_activity_locked(activity);
        }
    };
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    var worker: TestWorker = .{};
    worker.init();
    defer worker.deinit();
    Fixture.mac = &worker.mac;
    TestVendor.during = Fixture.turn;
    status_enrolled(true);
    _ = try worker.run_status(0, .asleep);
    try t.expectEqual(sleep_status.Next{ .wait = 10_000 }, try worker.run_status(10_000, .asleep));
    try TestWorker.expect_calls(&.{ .released, .held });
    try t.expectEqual(.idle, try worker.run_status(20_000, .asleep));
    try TestWorker.expect_calls(&.{ .released, .held, .released });
}

test "a MAC that is turned off after a release gets no status back" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    for ([_]bool{ true, false }) |recorded| {
        var worker: TestWorker = .{};
        worker.init();
        defer worker.deinit();
        status_enrolled(true);
        _ = try worker.run_status(0, .asleep);
        _ = try worker.run_status(10_000, .asleep);
        // A restore waits for the lock when the MAC faults, with or without a service to record it.
        admission.rf_transition.lock();
        _ = try worker.run_status(10_100, .awake);
        worker.mac.activity = .off;
        if (recorded) record_activity_locked(.off);
        admission.unlock_rf_transition();
        try t.expectEqual(.idle, try TestWorker.run_until_wait());
        try TestWorker.expect_calls(&.{.released});
        status_enrolled(false);
        try t.expectEqual(sleep_status.Target.none, status.target);
    }
}

test "a blocked status change waits for the end of what blocks it" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    const Block = enum { client, rf, peer, wifi_rollback };
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    for (std.enums.values(Block)) |block| {
        errdefer std.debug.print("blocked by {t}\n", .{block});
        var worker: TestWorker = .{};
        worker.init();
        defer worker.deinit();
        status_enrolled(true);
        _ = try worker.run_status(0, .asleep);
        switch (block) {
            .client => begin_client(),
            .rf => admission.rf_transition.lock(),
            .peer, .wifi_rollback => try admission.claim_live_peer_locked(),
        }
        if (block == .wifi_rollback) admission.settle_peer(.wifi_rollback);
        // Due, but the wait has no timeout: a wait of zero would starve the task that blocks it.
        try t.expectEqual(.idle, try worker.run_status(20_000, .asleep));
        try TestWorker.expect_calls(&.{});
        switch (block) {
            .client => end_client(),
            .rf => admission.unlock_rf_transition(),
            .peer, .wifi_rollback => admission.settle_peer(.idle),
        }
        try t.expect(pending);
        try t.expectEqual(.idle, try TestWorker.run_until_wait());
        try TestWorker.expect_calls(&.{.released});
        // Awake and asleep again while the lock is held: nothing is left to restore.
        admission.rf_transition.lock();
        _ = try worker.run_status(20_100, .awake);
        _ = try worker.run_status(20_200, .asleep);
        admission.unlock_rf_transition();
        try t.expectEqual(.idle, try TestWorker.run_until_wait());
        try TestWorker.expect_calls(&.{.released});
    }
}

test "an association pause keeps the status that it found" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    for ([_]bool{ true, false }) |listening| {
        errdefer std.debug.print("listening {}\n", .{listening});
        var worker: TestWorker = .{ .mac = .{ .idle = listening } };
        worker.init();
        defer worker.deinit();
        status_enrolled(true);
        _ = try worker.run_status(100, if (listening) .awake else .asleep);
        const request = connect_requested_locked(true, false).?;
        try t.expectEqual(.idle, try worker_past_delay(&worker));
        try t.expectEqual(episode.Phase.paused, state.status.phase);
        try TestWorker.expect_calls(&.{});
        TestWorker.set_time(60_000);
        connect_failed_locked(request);
        try t.expectEqual(.idle, try TestWorker.run_until_wait());
        try t.expectEqual(@as(usize, 1), worker.mac.resumes);
        try TestWorker.expect_calls(if (listening) &.{} else &.{.released});
    }
}

fn worker_past_delay(worker: *TestWorker) !sleep_status.Next {
    _ = try TestWorker.run_until_wait();
    return worker.run_status(50_000, worker.mac.activity);
}

test "a MAC that wakes in a scan changes its status once until the scan ends" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    var worker: TestWorker = .{};
    worker.init();
    defer worker.deinit();
    status_enrolled(true);
    _ = try worker.run_status(0, .asleep);
    try t.expectEqual(.idle, try worker.run_status(10_000, .asleep));
    try TestWorker.expect_calls(&.{.released});
    var now: u64 = 20_000;
    for (0..3) |_| {
        // The library does this for each channel.
        TestWorker.set_time(now);
        observe_status(false, 0, 0xffff);
        observe_status(true, 0, 0x1);
        _ = try worker.run_status(now, .awake);
        _ = try worker.run_status(now + 1_000, .asleep);
        try t.expectEqual(.idle, try worker.run_status(now + 90_000, .asleep));
        try TestWorker.expect_calls(&.{ .released, .held });
        now += 100_000;
    }
    TestWorker.set_time(now);
    observe_status(false, 0, 0xffff);
    observe_status(true, 0, 0x4);
    try t.expect(pending);
    _ = try TestWorker.run_until_wait();
    try t.expectEqual(.idle, try worker.run_status(now + 1_000, .asleep));
    try TestWorker.expect_calls(&.{ .released, .held, .released });
}

test "the end of a Wi-Fi session ends the scan it was in" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    var worker: TestWorker = .{};
    worker.init();
    defer worker.deinit();
    status_enrolled(true);
    _ = try worker.run_status(0, .asleep);
    observe_status(true, 0, 0x1);
    try t.expectEqual(.idle, try worker.run_status(50_000, .asleep));
    try TestWorker.expect_calls(&.{});
    remove_locked();
    try t.expectEqual(.idle, try TestWorker.run_until_wait());
    try TestWorker.expect_calls(&.{.released});
}

fn expect_gate(at: u64, paused: bool, next: u64) !void {
    const t = std.testing;
    TestWorker.set_time(at);
    if (timer.PauseDeadline.TestAlarm.deadline()) |key| {
        if (at >= key.at_us) try t.expect(deadline_prompt_locked(key, at));
    }
    _ = try TestWorker.run_until_wait();
    try t.expectEqual(if (paused) episode.Phase.paused else episode.Phase.available, state.status.phase);
    const target = timer.PauseDeadline.TestAlarm.deadline() orelse return error.MissingAlarm;
    try t.expectEqual(next, target.at_us);
}

test "shared connect admits scans, holds through authentication and follows the association clock" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    var worker: TestWorker = .{};
    worker.init();
    defer worker.deinit();
    state.shared = true;
    _ = connect_requested_locked(true, false).?;
    observe_status(true, 0, 1);
    observe_status(false, 0, 3);
    try expect_gate(0, false, episode.hold_us);
    try t.expectEqual(0, worker.mac.sleeps);
    observe_status(true, 0, 2);
    try expect_gate(0, true, episode.hold_us);
    try expect_gate(300_000, true, episode.hold_us);
    try t.expectEqual(0, worker.mac.resumes);
    handshake_started_locked(300_000, 10_300_000);
    observe_status(false, 0, 2);
    observe_status(true, 0, 2);
    const seq = state.sequence;
    try expect_gate(300_000, true, 450_000);
    for (0..4) |i| {
        const start = 450_000 + i * 105_000;
        try expect_gate(start - 1, true, start);
        try expect_gate(start, false, start + 50_000);
        const release = status_locked(&worker.mac).last_release.?;
        try t.expectEqual(episode.Outcome.shared, release.outcome);
        try t.expectEqual(seq, release.sequence);
        try t.expect(state.live);
        try t.expectEqual(i == 0, worker.mac.restored_idle.?);
        worker.mac.idle = false;
        try expect_gate(start + 49_999, false, start + 50_000);
        try expect_gate(start + 50_000, true, start + 105_000);
    }
    begin_client();
    try expect_gate(870_000, true, 920_000);
    TestWorker.set_time(890_000);
    end_client();
    try expect_gate(890_000, false, 920_000);
    try expect_gate(1_044_000, true, 1_080_000);
}

test "key frames close a share immediately and restart quiet even just before opening" {
    if (!host_test) return error.SkipZigTest;
    var worker: TestWorker = .{};
    worker.init();
    defer worker.deinit();
    state.shared = true;
    observe_status(true, 0, 2);
    handshake_started_locked(0, 2_000_000);
    try expect_gate(0, true, 150_000);
    try expect_gate(150_000, false, 200_000);
    for ([_]u64{ 160_000, 309_999, 310_000 }) |at| {
        TestWorker.set_time(at);
        key_frame();
        try expect_gate(at, true, at + 150_000);
    }
    try expect_gate(460_000, false, 510_000);
}

test "only the handshake timer opens shares and every end prevents a stale wait on reconnect" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    const End = enum { disarm, done, connected, disconnect, stop, remove, timeout, failure };
    const other = struct {
        fn callback(_: ?*anyopaque) callconv(.c) void {}
    };
    for (std.enums.values(End)) |end| {
        var worker: TestWorker = .{};
        worker.init();
        defer worker.deinit();
        state.shared = true;
        const request = connect_requested_locked(true, false).?;
        observe_status(true, 0, 2);
        var key = std.mem.zeroes(@import("esp-wifi-driver").ets_timer);
        var unrelated = std.mem.zeroes(@import("esp-wifi-driver").ets_timer);
        try timer.setfn(t.allocator, &key, timer.Handshake.test_timeout, null);
        defer timer.done(t.allocator, &key);
        try timer.setfn(t.allocator, &unrelated, other.callback, null);
        defer timer.done(t.allocator, &unrelated);
        timer.arm(&unrelated, .from_ms(10), false);
        try t.expect(state.wait == null);
        timer.arm(&key, .from_ms(180), false);
        timer.disarm(&unrelated);
        try expect_gate(0, true, 150_000);
        try expect_gate(150_000, false, 180_000);
        switch (end) {
            .disarm => timer.disarm(&key),
            .done => {
                timer.done(t.allocator, &key);
                try t.expect(state.wait == null);
                try timer.setfn(t.allocator, &key, other.callback, null);
                timer.arm(&key, .from_ms(500), false);
            },
            .connected => station_connected_locked(),
            .disconnect => connect_failed_locked(null),
            .failure => connect_failed_locked(request),
            .stop => station_stopped_locked(),
            .remove => remove_locked(),
            .timeout => try expect_gate(180_000, true, episode.hold_us),
        }
        if (end != .timeout) try t.expect(state.wait == null);
        key_frame();
        if (end == .connected) try t.expect(state.wait == null);
        if (end == .timeout) try t.expectEqual(0, state.wait.?.event);
        if (end == .disarm or end == .done or end == .connected)
            try expect_gate(150_000, true, episode.hold_us);
        if (end == .remove) install_locked() else connect_failed_locked(null);
        state.shared = true;
        _ = connect_requested_locked(true, false).?;
        observe_status(true, 0, 2);
        _ = try TestWorker.run_until_wait();
        try t.expectEqual(episode.Phase.paused, state.status.phase);
        try t.expectEqual(state.latest.?.deadline(), timer.PauseDeadline.TestAlarm.deadline().?.at_us);
    }
}

test "a share keeps expiry and terminal outcomes precede an opening" {
    if (!host_test) return error.SkipZigTest;
    const t = std.testing;
    for ([_]episode.Outcome{ .cleared, .stopped, .connect_failed, .expired, .shared, .client_retired, .fault }) |outcome| {
        var worker: TestWorker = .{};
        worker.init();
        defer worker.deinit();
        state.shared = true;
        observe_status(true, 0, 2);
        try expect_gate(0, true, episode.hold_us);
        const open: u64 = episode.hold_us - @as(u64, if (outcome == .expired) 0 else 20_000);
        TestWorker.set_time(open - 150_000);
        handshake_started_locked(open - 150_000, open + 350_000);
        try expect_gate(open - 150_000, true, open);
        if (outcome == .cleared) {
            TestWorker.set_time(open - 1_000);
            observe_status(false, 0, 2);
        }
        TestWorker.set_time(open);
        switch (outcome) {
            .stopped => station_stopped_locked(),
            .connect_failed => connect_failed_locked(null),
            .client_retired => worker.retire_mac(),
            .fault => {
                fault_locked(&worker.mac);
                try TestWorker.step();
                try t.expectEqual(outcome, state.status.last_release.?.outcome);
                continue;
            },
            else => signal_locked(),
        }
        _ = try TestWorker.run_until_wait();
        try t.expectEqual(outcome, state.status.last_release.?.outcome);
        if (outcome == .shared) {
            try t.expectEqual(episode.hold_us, timer.PauseDeadline.TestAlarm.deadline().?.at_us);
            TestWorker.set_time(episode.hold_us);
            try t.expect(deadline_prompt_locked(timer.PauseDeadline.TestAlarm.deadline().?, episode.hold_us));
            _ = try TestWorker.run_until_wait();
            try t.expectEqual(episode.Phase.expired, state.status.phase);
        }
    }
}
