const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const c = @import("esp-wifi-driver");
const microzig = @import("microzig");
const time = microzig.drivers.time;

const rtos = @import("../rtos.zig");
const hal_time = @import("../time.zig");
const get_time_since_boot = hal_time.get_time_since_boot;

const log = std.log.scoped(.esp_radio_timer);

pub const CallbackFn = *const fn (?*anyopaque) callconv(.c) void;

/// Where the worker keeps a node. Worker lists are guarded by the timer mutex
/// alone and never read under the interrupt guard.
const Place = enum(u2) { none, ordered, deferred };

pub const Timer = struct {
    callback: CallbackFn,
    arg: ?*anyopaque,
    // Interrupt guard: arm, disarm, setfn on an existing node, worker selection.
    deadline: ?time.Absolute = null,
    periodic: ?time.Duration = null,
    // Interrupt guard: arm sets and links, the drain clears.
    queued: bool = false,
    pending_next: ?*Timer = null,
    // Timer mutex.
    dispatched_generation: u64 = 0,
    place: Place = .none,
    order_key: u64 = 0,
    order_link: std.DoublyLinkedList.Node = .{},
    node: std.SinglyLinkedList.Node = .{},
};

// ESP-IDF v6.1.1 esp_timer/src/ets_timer_legacy.c:29-36 stores the handle
// in timer_arg (priv) and the cookie in timer_expire (expire). Use the unused
// period word to invalidate handles at final release without reading blob storage.
const initialized_cookie = 0x12121212;
var generation: u32 = 1;
var registrations: std.SinglyLinkedList = .{};
var mutex: if (host_test) microzig.radio_test.Mutex else rtos.Mutex = .{};

// Interrupt guard. Arm pushes onto the pending stack (LIFO); the worker
// detaches it whole. The worker publishes that it waits on its committed tick
// and the earliest instant that tick can begin; arm clears the flag when it gives.
var pending: ?*Timer = null;
var worker_waiting: bool = false;
var committed_floor_us: u64 = std.math.maxInt(u64);

// Timer mutex. `ordered` is ascending by key; equal keys keep arm order.
// `deferred` holds nodes already dispatched in this generation and due again.
var ordered: std.DoublyLinkedList = .{};
var deferred: std.DoublyLinkedList = .{};
var dispatch_generation: u64 = 1;
var empty_commits: u1 = 0;

var timer_task: ?*rtos.Task = null;
var exit_flag: std.atomic.Value(bool) = .init(false);
var reload_semaphore: rtos.Semaphore = .init(0, 1);
const enter_critical_section = microzig.interrupt.enter_critical_section;

const wait_policy = @import("coex_timer_wait.zig");
const coex_enabled = @import("../radio.zig").coex_enabled;
const callback_context = @import("callback_context.zig");
const host_test = callback_context.host_test;

// IDF v5.5.1 esp_system/include/esp_task.h:46 runs the esp_timer task at MAX-3.
// NPL callouts use that task (bt/porting/npl/freertos/src/npl_os_freertos.c:656-668).
pub fn coex_task_priority() rtos.Priority {
    return @fromBackingInt(@max(1, @backingInt(rtos.Priority.highest) -| 2));
}

pub fn init(gpa: Allocator) Allocator.Error!void {
    exit_flag.store(false, .monotonic);

    assert(timer_task == null);
    timer_task = try rtos.spawn(gpa, task_fn, .{}, .{
        .name = "radio_timer",
        .priority = if (coex_enabled) coex_task_priority() else .lowest,
        .stack_size = 4096,
    });
}

pub fn deinit(gpa: Allocator) void {
    if (timer_task != null and timer_task == callback_context.current_task())
        @panic("radio timer worker cannot release its own final reference");

    // Host tests have no scheduler and start no worker (radio.zig's
    // HostResources stands in); they run only the drain below.
    if (!host_test) {
        rtos.require_reap_context();
        exit_flag.store(true, .monotonic);
        reload_semaphore.give();

        if (timer_task) |task| {
            rtos.wait_and_free(gpa, task);
            timer_task = null;
        }
    }

    var retired = blk: {
        mutex.lock();
        defer mutex.unlock();
        break :blk detach_timers();
    };
    while (retired.popFirst()) |node|
        gpa.destroy(timer_from_node(node));
}

const pair_selected = @import("ieee802154_admission.zig").selected;
const coex_clock = @import("ieee802154_coex.zig");
const fatal = @import("fatal.zig");

inline fn lock_mutation() void {
    if (pair_selected and !host_test) {
        if (coex_clock.parked_backstop()) |backstop| {
            coex_clock.lock_before(&mutex, backstop) catch fatal.panic("shared radio timer mutation lock timed out");
            return;
        }
    }
    mutex.lock();
}

pub fn setfn(
    gpa: std.mem.Allocator,
    ets_timer: *c.ets_timer,
    callback: CallbackFn,
    arg: ?*anyopaque,
) !void {
    return setfn_at(gpa, ets_timer, callback, arg, @returnAddress());
}

/// `setfn` for a blob slot: the node allocation records `caller`, the
/// blob's call site.
pub fn setfn_at(
    gpa: std.mem.Allocator,
    ets_timer: *c.ets_timer,
    callback: CallbackFn,
    arg: ?*anyopaque,
    caller: usize,
) !void {
    require_lifecycle_context();
    lock_mutation();
    defer mutex.unlock();
    const existing = blk: {
        const cs = enter_critical_section();
        defer cs.leave();
        const timer = find(ets_timer) orelse break :blk false;
        Handshake.register(timer, callback);
        timer.callback = callback;
        timer.arg = arg;
        // A disarmed node needs no worker pass: its ordered entry is
        // dropped as stale at selection.
        timer.deadline = null;
        break :blk true;
    };
    if (!existing) {
        const node = gpa.createAdvancedWithRetAddr(Timer, null, caller);
        insert(try node, ets_timer, callback, arg);
    }
}

pub fn require_lifecycle_context() void {
    if (callback_context.in_isr()) @panic("radio timer registration and deletion require task context");
}

pub fn setfn_coex_reserved(reservation: anytype, ets_timer: *c.ets_timer, callback: CallbackFn, arg: ?*anyopaque) void {
    require_lifecycle_context();
    lock_mutation();
    defer mutex.unlock();
    // Pre-init runs once per timer worker. The new timer is disarmed.
    insert(reservation.take_timer(), ets_timer, callback, arg);
}

pub fn setfn_reserved(node: *Timer, ets_timer: *c.ets_timer, callback: CallbackFn, arg: ?*anyopaque) void {
    require_lifecycle_context();
    lock_mutation();
    defer mutex.unlock();
    insert(node, ets_timer, callback, arg);
}

/// Host tests: put `node` on the list as `setfn_reserved` does, without its
/// context check. The new timer is disarmed.
pub fn insert_for_test(node: *Timer, ets_timer: *c.ets_timer) void {
    comptime assert(host_test);
    insert(node, ets_timer, test_unused_callback, null);
}

fn test_unused_callback(_: ?*anyopaque) callconv(.c) void {}

fn insert(timer: *Timer, key: *c.ets_timer, callback: CallbackFn, arg: ?*anyopaque) void {
    comptime {
        if (@sizeOf(usize) == 4 and (@sizeOf(c.ets_timer) != 20 or @offsetOf(c.ets_timer, "priv") != 16))
            @compileError("legacy ETSTimer no longer matches the vendor RV32 layout");
    }
    timer.* = .{ .callback = callback, .arg = arg };
    registrations.prepend(&timer.node);
    const cs = enter_critical_section();
    defer cs.leave();
    Handshake.register(timer, callback);
    key.priv = timer;
    key.period = generation;
    key.expire = initialized_cookie;
}

fn find(key: *const c.ets_timer) ?*Timer {
    if (key.expire != initialized_cookie or key.period != generation) return null;
    return @ptrCast(@alignCast(key.priv));
}

var test_arm_clock: if (host_test) ?*const fn () time.Absolute else void =
    if (host_test) null else {};

/// Host tests: node visits under the interrupt guard, to show that masked
/// work per operation does not grow with the number of registrations.
var test_masked_visits: if (host_test) usize else void = if (host_test) 0 else {};

inline fn visit_masked() void {
    if (host_test) test_masked_visits += 1;
}

/// Constant work under the guard: one node update, one push, and at most one
/// give. The give wakes the worker only while it waits on its committed tick,
/// and only for a deadline already due or ahead of that tick.
pub fn arm(
    ets_timer: *c.ets_timer,
    duration: time.Duration,
    repeat: bool,
) linksection(if (pair_selected) ".iram1.esp154" else ".text.hal.radio.timer.arm") void {
    const interval: time.Duration = if (repeat) .from_us(@max(duration.to_us(), 1)) else duration;
    const enabled = rtos.interrupts_enabled();
    const cs = enter_critical_section();
    defer cs.leave();

    const found = if (pair_selected) @call(.always_inline, find, .{ets_timer}) else find(ets_timer);
    const tim = found orelse {
        return;
    };
    visit_masked();
    const now: time.Absolute = if (host_test)
        if (test_arm_clock) |clock| clock() else .from_us(0)
    else if (pair_selected)
        hal_time.get_time_for_paired_timer()
    else
        get_time_since_boot();
    const deadline = hal_time.deadline_from(now, dispatch_interval(interval)).timeout;
    tim.deadline = deadline;
    if (Handshake.enabled and Handshake.node == tim)
        Handshake.pause.handshake_started_locked(now.to_us(), deadline.to_us());
    tim.periodic = if (repeat) interval else null;
    if (!tim.queued) {
        tim.queued = true;
        tim.pending_next = pending;
        pending = tim;
    }
    if (worker_waiting and (deadline.to_us() <= now.to_us() or deadline.to_us() < committed_floor_us)) {
        worker_waiting = false;
        var hptw = false;
        reload_semaphore.give_from_isr(&hptw);
        rtos.reschedule_if_needed(hptw, enabled);
    }
}

// ESP-IDF v6.1.1 ets_timer_legacy.c allows disarm/done on an uninitialized timer.
// Disarm never wakes the worker: a stale ordered entry costs at most one early wake.
pub fn disarm(ets_timer: *c.ets_timer) linksection(if (pair_selected) ".iram1.esp154" else ".text.hal.radio.timer.disarm") void {
    const cs = enter_critical_section();
    defer cs.leave();

    const found = if (pair_selected) @call(.always_inline, find, .{ets_timer}) else find(ets_timer);
    if (found) |tim| {
        visit_masked();
        if (Handshake.enabled and Handshake.node == tim) Handshake.pause.handshake_ended_locked();
        tim.deadline = null;
    }
}

pub fn done(gpa: std.mem.Allocator, ets_timer: *c.ets_timer) void {
    require_lifecycle_context();
    const timer = blk: {
        lock_mutation();
        defer mutex.unlock();
        const node = unpublish(ets_timer) orelse break :blk null;
        // No arm can find the node now. Take it off the pending stack and the
        // worker lists before the free.
        drain();
        unplace(node);
        registrations.remove(&node.node);
        break :blk node;
    };
    if (timer) |node| gpa.destroy(node) else if (!pair_selected) log.warn("done: timer not found based on ets_timer", .{});
}

fn unpublish(key: *c.ets_timer) ?*Timer {
    const cs = enter_critical_section();
    defer cs.leave();
    const timer = find(key) orelse return null;
    Handshake.forget(timer);
    key.expire = 0;
    key.priv = null;
    return timer;
}

const WorkerWait = struct {
    pub fn take_reload(_: WorkerWait) bool {
        return reload_semaphore.take_from_isr();
    }

    pub fn sleep_one_tick(_: WorkerWait) void {
        rtos.sleep(.from_ticks(1));
    }

    pub fn now_ticks(_: WorkerWait) u64 {
        return rtos.now_ticks();
    }

    pub fn resolve_at(_: WorkerWait, tick: u64, delay: u32) rtos.ResolvedTimeout {
        return .after_at(tick, .from_ticks(delay));
    }

    pub fn take_until(_: WorkerWait, deadline: rtos.ResolvedTimeout) rtos.TimeoutError!void {
        return reload_semaphore.take_until(deadline);
    }
};

fn dispatch_interval(interval: time.Duration) time.Duration {
    // The coexistence worker also runs the C6 BLE PHY tracking timer.
    // Cover the phase of the truncated microsecond snapshot on every arm.
    if (comptime !host_test and microzig.options.hal.radio.radios.ble)
        if (interval.to_us() != 0) return .from_us(interval.to_us() +| 1);
    return interval;
}

fn task_fn() void {
    while (run_pass(get_time_since_boot, WorkerWait{}, rtos.Duration.tick_hz)) {}
}

/// Host tests: run at each worker phase, to inject events there.
const TestPhase = enum { draining, selecting, committing };
var test_phase_hook: if (host_test) ?*const fn (TestPhase) void else void = if (host_test) null else {};

inline fn at_phase(phase: TestPhase) void {
    if (host_test) if (test_phase_hook) |hook| hook(phase);
}

/// One worker pass: drain, select and dispatch, then commit, until the
/// worker waits, sleeps one tick or exits. Returns false when it exits.
/// The mutex is held from the start of the pass until the commit releases it
/// inside the interrupt guard that also blocks.
fn run_pass(comptime clock: fn () time.Absolute, signal: anytype, tick_hz: u32) bool {
    mutex.lock();
    var drain_next = true;
    while (true) {
        if (drain_next) drain();
        switch (select(clock)) {
            .exit => {
                mutex.unlock();
                return false;
            },
            .dispatched => {
                drain_next = true;
                continue;
            },
            .idle => {},
        }

        at_phase(.committing);
        const head_key: ?u64 = if (ordered.first) |link| timer_from_link(link).order_key else null;
        const any_deferred = deferred.first != null;
        // One guard, held through the block, with the mutex still held.
        const cs = enter_critical_section();
        if (exit_flag.load(.monotonic)) {
            mutex.unlock();
            cs.leave();
            return false;
        }
        const now = clock().to_us();
        // The head became due since selection: never sleep on known due work.
        if (head_key) |key| if (key <= now) {
            cs.leave();
            drain_next = false;
            continue;
        };
        const pushed = pending != null;
        if (pushed and empty_commits == 0) {
            empty_commits = 1;
            cs.leave();
            drain_next = true;
            continue;
        }
        if (pushed or any_deferred) {
            // A second non-empty commit with nothing dispatched between, or
            // only nodes already dispatched in this generation are due.
            mutex.unlock();
            signal.sleep_one_tick();
            cs.leave();
            mutex.lock();
            dispatch_generation += 1;
            empty_commits = 0;
            while (deferred.popFirst()) |link| {
                const timer = timer_from_link(link);
                timer.place = .none;
                place(timer, timer.order_key);
            }
            mutex.unlock();
            return true;
        }
        _ = signal.take_reload();
        const ticks = signal.now_ticks();
        const wait = wait_policy.round(head_key, now, tick_hz);
        committed_floor_us = wait.floor_us;
        worker_waiting = true;
        mutex.unlock();
        signal.take_until(if (wait.delay_ticks) |delay| signal.resolve_at(ticks, delay) else .never) catch {};
        worker_waiting = false;
        cs.leave();
        mutex.lock();
        dispatch_generation += 1;
        empty_commits = 0;
        mutex.unlock();
        return true;
    }
}

/// Move the pending stack into `ordered`, in arm order. Per node, one short
/// guard reads the deadline and clears `queued`; the insert runs unguarded.
fn drain() void {
    var stack = blk: {
        const cs = enter_critical_section();
        defer cs.leave();
        const head = pending;
        pending = null;
        break :blk head;
    };
    at_phase(.draining);
    // Detached nodes stay queued, so no arm writes their links: reverse the
    // stack to arm order without the guard.
    var fifo: ?*Timer = null;
    while (stack) |timer| {
        stack = timer.pending_next;
        timer.pending_next = fifo;
        fifo = timer;
    }
    while (fifo) |timer| {
        const next, const deadline = blk: {
            const cs = enter_critical_section();
            defer cs.leave();
            visit_masked();
            const next = timer.pending_next;
            timer.pending_next = null;
            timer.queued = false;
            break :blk .{ next, timer.deadline };
        };
        fifo = next;
        place(timer, if (deadline) |value| value.to_us() else null);
    }
}

fn unplace(timer: *Timer) void {
    switch (timer.place) {
        .none => {},
        .ordered => ordered.remove(&timer.order_link),
        .deferred => deferred.remove(&timer.order_link),
    }
    timer.place = .none;
}

/// Insert by key after every equal key, or leave the node out for no deadline.
fn place(timer: *Timer, key: ?u64) void {
    unplace(timer);
    timer.order_key = key orelse return;
    timer.place = .ordered;
    var it = ordered.last;
    while (it) |link| : (it = link.prev) {
        if (timer_from_link(link).order_key <= timer.order_key) {
            ordered.insertAfter(link, &timer.order_link);
            return;
        }
    }
    ordered.prepend(&timer.order_link);
}

const Selection = enum { exit, dispatched, idle };

/// Take the head of `ordered`, one short guard per step. Returns after one
/// callback, at exit, or when the head is not due.
fn select(comptime clock: fn () time.Absolute) Selection {
    while (true) {
        at_phase(.selecting);
        const head = if (ordered.first) |link| timer_from_link(link) else null;
        const Step = union(enum) {
            exit,
            idle,
            stale: ?u64,
            deferred,
            claim: struct { CallbackFn, ?*anyopaque, ?u64 },
        };
        const step: Step = blk: {
            const cs = enter_critical_section();
            defer cs.leave();
            if (exit_flag.load(.monotonic)) break :blk .exit;
            const timer = head orelse break :blk .idle;
            visit_masked();
            const deadline = timer.deadline orelse break :blk .{ .stale = null };
            if (deadline.to_us() != timer.order_key) break :blk .{ .stale = deadline.to_us() };
            const now = clock();
            if (deadline.to_us() > now.to_us()) break :blk .idle;
            if (timer.dispatched_generation == dispatch_generation) break :blk .deferred;
            advance(timer, deadline, now);
            timer.dispatched_generation = dispatch_generation;
            break :blk .{ .claim = .{ timer.callback, timer.arg, if (timer.deadline) |next| next.to_us() else null } };
        };
        switch (step) {
            .exit => return .exit,
            .idle => return .idle,
            .stale => |key| place(head.?, key),
            .deferred => {
                const timer = head.?;
                unplace(timer);
                timer.place = .deferred;
                deferred.append(&timer.order_link);
            },
            .claim => |claim| {
                // Re-key a repeat, unlink a one-shot. The worker does not touch
                // the claimed node after the unlock: `done` may free it.
                place(head.?, claim[2]);
                empty_commits = 0;
                mutex.unlock();
                {
                    const scope = callback_context.Scope.enter();
                    defer scope.leave();
                    claim[0](claim[1]);
                }
                mutex.lock();
                return .dispatched;
            },
        }
    }
}

fn timer_from_node(node: *std.SinglyLinkedList.Node) *Timer {
    return @alignCast(@fieldParentPtr("node", node));
}

fn timer_from_link(link: *std.DoublyLinkedList.Node) *Timer {
    return @alignCast(@fieldParentPtr("order_link", link));
}

fn advance(timer: *Timer, deadline: time.Absolute, now: time.Absolute) void {
    timer.deadline = if (timer.periodic) |interval| blk: {
        // Keep the original phase and coalesce periods already missed.
        const period = interval.to_us();
        const late = now.to_us() - deadline.to_us();
        break :blk .from_us(now.to_us() +| (period - late % period));
    } else null;
}

test "deinit returns every node to the allocator it is given" {
    var accounting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var keys: [3]c.ets_timer = @splat(std.mem.zeroes(c.ets_timer));
    for (&keys) |*key| {
        const node = try accounting.allocator().create(Timer);
        insert(node, key, undefined, null);
    }
    deinit(accounting.allocator());
    try std.testing.expect(registrations.first == null);
    try std.testing.expect(accounting.allocations == 3 and accounting.allocated_bytes == accounting.freed_bytes);
}

test "timer handles from a released worker stay invalid after reuse" {
    const noop = struct {
        fn run(_: ?*anyopaque) callconv(.c) void {}
    }.run;
    const gpa = std.testing.allocator;
    var key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &key, noop, null);
    arm(&key, .from_us(1), false);
    deinit(gpa);
    arm(&key, .from_us(1), false);
    try std.testing.expect(registrations.first == null);
    try setfn(gpa, &key, noop, null);
    defer done(gpa, &key);
    arm(&key, .from_us(1), false);
    try std.testing.expect(find(&key).?.deadline != null);
}

test "radio timers have no armed slot ceiling" {
    const noop = struct {
        fn run(_: ?*anyopaque) callconv(.c) void {}
    }.run;
    const gpa = std.testing.allocator;
    var keys: [32]c.ets_timer = @splat(std.mem.zeroes(c.ets_timer));
    defer deinit(gpa);
    for (&keys, 0..) |*key, i| {
        try setfn(gpa, key, noop, null);
        arm(key, .from_us(keys.len - i), false);
    }
    var scheduler: TestScheduler = .{};
    TestScheduler.now = keys.len;
    _ = run_pass(TestScheduler.clock, &scheduler, 1000);
    for (&keys) |*key| try std.testing.expectEqual(null, find(key).?.deadline);
}

test "legacy millisecond and microsecond rearm replace the alarm before pending dispatch" {
    if (!host_test or !@hasDecl(microzig.radio_test, "on_unmask")) return error.SkipZigTest;
    const osi = @import("osi.zig");
    const Interleave = struct {
        var attempted: bool = false;
        var selected: bool = false;
        var sampled_with_interrupts_masked: bool = false;

        fn sample() time.Absolute {
            sampled_with_interrupts_masked = !microzig.interrupt.globally_enabled();
            if (sampled_with_interrupts_masked) {
                microzig.radio_test.on_unmask = dispatch;
            } else {
                dispatch();
            }
            return .from_us(50);
        }

        fn dispatch() void {
            microzig.radio_test.on_unmask = null;
            attempted = true;
            TestScheduler.now = 60;
            var scheduler: TestScheduler = .{};
            _ = run_pass(TestScheduler.clock, &scheduler, 1000);
        }

        fn dispatch_callback(_: ?*anyopaque) callconv(.c) void {
            selected = true;
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer microzig.radio_test.on_unmask = null;
    for ([_]bool{ false, true }) |microseconds| {
        Interleave.attempted = false;
        Interleave.selected = false;
        Interleave.sampled_with_interrupts_masked = false;
        var key = std.mem.zeroes(c.ets_timer);
        try setfn(gpa, &key, Interleave.dispatch_callback, null);
        defer done(gpa, &key);
        arm(&key, .from_us(10), false);
        test_arm_clock = Interleave.sample;
        defer test_arm_clock = null;
        if (microseconds) osi.timer_arm_us(&key, 1000, false) else osi.timer_arm(&key, 1, false);
        try std.testing.expect(Interleave.attempted and Interleave.sampled_with_interrupts_masked);
        try std.testing.expect(!Interleave.selected);
        try std.testing.expectEqual(1050, find(&key).?.deadline.?.to_us());
        TestScheduler.now = 1050;
        var scheduler: TestScheduler = .{};
        _ = run_pass(TestScheduler.clock, &scheduler, 1000);
        try std.testing.expect(Interleave.selected);
    }
}

test "timer arm preserves the full millisecond ABI range" {
    const osi = @import("osi.zig");
    const noop = struct {
        fn run(_: ?*anyopaque) callconv(.c) void {}
    }.run;
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    var key: c.ets_timer = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &key, noop, null);
    const ms = std.math.maxInt(u32);
    osi.timer_arm(&key, ms, true);
    const node = find(&key).?;
    try std.testing.expectEqual(@as(u64, 4_294_967_295_000), node.deadline.?.to_us());
    try std.testing.expectEqual(node.deadline.?.to_us(), node.periodic.?.to_us());
}

test "radio timer millisecond arms keep their phase across SYSTIMER rollover" {
    if (!host_test) return error.SkipZigTest;
    const systimer = @import("../systimer.zig");
    const timeline = systimer.TestTimeline;
    timeline.reset();
    defer timeline.reset();
    test_arm_clock = get_time_since_boot;
    defer test_arm_clock = null;
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    const noop = struct {
        fn run(_: ?*anyopaque) callconv(.c) void {}
    }.run;
    var key: c.ets_timer = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &key, noop, null);
    defer done(gpa, &key);

    const wrap: u64 = 1 << 52;
    const wrap_us = wrap / systimer.ticks_per_us();
    timeline.set_samples(@intCast(wrap - systimer.ticks_per_us() - 1), 1);
    @import("osi.zig").timer_arm(&key, 1, false);
    const before = find(&key).?.deadline.?.to_us();
    try std.testing.expectEqual(wrap_us + 999, before);
    timeline.set_samples(0, systimer.ticks_per_us());
    @import("osi.zig").timer_arm(&key, 1, false);
    try std.testing.expectEqual(before + 2, find(&key).?.deadline.?.to_us());
}

test "legacy ISR timer slots reuse the registered handle until deregistration" {
    const osi = @import("osi.zig");
    const noop = struct {
        fn run(_: ?*anyopaque) callconv(.c) void {}
    }.run;
    var accounting = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    const gpa = accounting.allocator();
    defer deinit(gpa);
    var key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &key, noop, null);
    const node = find(&key).?;
    try std.testing.expectEqual(@as(?*anyopaque, node), key.priv);
    try std.testing.expectEqual(1, accounting.allocations);

    {
        const isr = rtos.TestScheduler.enter_isr();
        defer isr.leave();
        osi.timer_arm(&key, 1, false);
        try std.testing.expectEqual(1000, node.deadline.?.to_us());
        osi.timer_arm_us(&key, 20, true);
        try std.testing.expectEqual(20, node.periodic.?.to_us());
        osi.timer_disarm(&key);
        try std.testing.expectEqual(null, node.deadline);
    }
    try std.testing.expectEqual(@as(?*anyopaque, node), key.priv);
    try std.testing.expectEqual(1, accounting.allocations);
    try std.testing.expectEqual(0, accounting.deallocations);

    done(gpa, &key);
    try std.testing.expectEqual(null, key.priv);
    try std.testing.expectEqual(null, find(&key));
    try std.testing.expectEqual(1, accounting.deallocations);
    try std.testing.expectEqual(accounting.allocated_bytes, accounting.freed_bytes);
}

test "legacy ISR timer slots reject registration and deletion" {
    const root = @import("root");
    if (!@hasDecl(root, "stop_panic_runner")) return error.SkipZigTest;
    const osi = @import("osi.zig");
    const noop = struct {
        fn run(_: ?*anyopaque) callconv(.c) void {}
    }.run;
    var route: @import("shared_heap.zig").TestRoute = .{};
    route.install(std.testing.allocator);
    defer route.restore();
    var key: c.ets_timer = std.mem.zeroes(c.ets_timer);
    const isr = rtos.TestScheduler.enter_isr();
    defer isr.leave();
    if (std.mem.eql(u8, root.scenario, "setfn")) {
        osi.timer_setfn(&key, @ptrCast(@constCast(&noop)), null);
    } else {
        osi.timer_done(&key);
    }
}

/// Registers one timer through `slot` with memory and one without, which stops.
fn stop_in_timer_slot(comptime slot: anytype, route: anytype) void {
    const root = @import("root");
    const record = @import("heap_record.zig");
    record.reset_for_test();
    var task: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    rtos.TestScheduler.init(&task);
    const noop = struct {
        fn run(_: ?*anyopaque) callconv(.c) void {}
    }.run;
    route.install(std.testing.allocator);
    var keys: [2]c.ets_timer = @splat(std.mem.zeroes(c.ets_timer));
    for (&keys, 0..) |*key, pass| {
        if (pass == 1) route.reroute(.failing);
        root.slot_call.before = record.here();
        slot(key, @ptrCast(@constCast(&noop)), null);
        root.slot_call.after = record.here();
    }
}

test "timer_setfn fail-stops with the record when the timer node allocation fails" {
    if (!@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    var route: @import("blob_osi.zig").TestCallbackRoute = .{};
    stop_in_timer_slot(@import("osi.zig").timer_setfn, &route);
}

test "the Wi-Fi timer slot fail-stops with the record when the timer node allocation fails" {
    if (!@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    var route: @import("blob_osi.zig").TestCallbackRoute = .{};
    stop_in_timer_slot(@import("osi.zig").wifi_timer_setfn, &route);
}

test "the bench fault at timer_setfn skips a HAL registration and stops the blob's" {
    const root = @import("root");
    if (!@hasDecl(root, "stop_panic_runner")) return error.SkipZigTest;
    const heap_record = @import("heap_record.zig");
    const blob_osi = @import("blob_osi.zig");
    heap_record.reset_for_test();
    const noop = struct {
        fn run(_: ?*anyopaque) callconv(.c) void {}
    }.run;
    var route: blob_osi.TestCallbackRoute = .{};
    route.install(std.testing.allocator);
    heap_record.test_fault_site = .timer_setfn;
    // As the PHY tracking timer: the HAL returns this failure as an error.
    var hal_key: c.ets_timer = std.mem.zeroes(c.ets_timer);
    try setfn(blob_osi.callback_allocator(), &hal_key, noop, null);
    try std.testing.expect(!root.esp_coex_fault_reached);
    var blob_key: c.ets_timer = std.mem.zeroes(c.ets_timer);
    @import("osi.zig").timer_setfn(&blob_key, @ptrCast(@constCast(&noop)), null);
}

test "a late repeat advances to the next period on its original phase" {
    const noop = struct {
        fn run(_: ?*anyopaque) callconv(.c) void {}
    }.run;
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    var key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &key, noop, null);
    for ([_]u64{ 0, 10 }) |period| {
        const interval = @max(period, 1);
        arm(&key, .from_us(period), true);
        const timer = find(&key).?;
        try std.testing.expectEqual(interval, timer.deadline.?.to_us());
        TestScheduler.now = 27;
        var scheduler: TestScheduler = .{};
        _ = run_pass(TestScheduler.clock, &scheduler, 1000);
        try std.testing.expectEqual(27 / interval * interval + interval, timer.deadline.?.to_us());
    }
}

const TestScheduler = struct {
    var now: u64 = 0;
    const tick_us = 1000;

    sleeps: usize = 0,
    waits: usize = 0,
    reload_takes: usize = 0,
    deadline: rtos.ResolvedTimeout = .never,
    /// Run with the worker blocked: inside the wait, or inside the one-tick sleep.
    on_wait: ?*const fn () void = null,
    on_sleep: ?*const fn () void = null,
    /// End a wait at the start of its tick, as the scheduler would.
    wake_at_deadline: bool = false,

    fn clock() time.Absolute {
        return .from_us(now);
    }

    pub fn take_reload(self: *@This()) bool {
        self.reload_takes += 1;
        return reload_semaphore.take_from_isr();
    }

    pub fn sleep_one_tick(self: *@This()) void {
        self.sleeps += 1;
        if (self.on_sleep) |hook| hook();
        now = (now / tick_us + 1) * tick_us;
    }

    pub fn now_ticks(_: *@This()) u64 {
        return now / tick_us;
    }

    pub fn resolve_at(_: *@This(), tick: u64, delay: u32) rtos.ResolvedTimeout {
        return .after_at(tick, .from_ticks(delay));
    }

    pub fn take_until(self: *@This(), deadline: rtos.ResolvedTimeout) rtos.TimeoutError!void {
        self.waits += 1;
        self.deadline = deadline;
        if (self.on_wait) |hook| hook();
        if (self.wake_at_deadline and deadline != .never)
            now = @max(now, @backingInt(deadline) * tick_us);
    }
};

const TestCount = struct {
    var calls: usize = 0;
    var sleeps_at_call: usize = 0;
    var scheduler: ?*TestScheduler = null;

    fn run(_: ?*anyopaque) callconv(.c) void {
        calls += 1;
        if (scheduler) |s| sleeps_at_call = s.sleeps;
    }

    fn reset() void {
        calls = 0;
        sleeps_at_call = 0;
        scheduler = null;
    }
};

fn noop_callback(_: ?*anyopaque) callconv(.c) void {}

/// Return the worker globals that tests change to their idle values.
fn reset_worker_for_test() void {
    reload_semaphore = .init(0, 1);
    test_phase_hook = null;
    test_arm_clock = null;
    exit_flag.store(false, .monotonic);
    TestCount.reset();
}

test "timer worker dispatches a head that becomes due between selection and commit" {
    const SlowClock = struct {
        // Each sample is later than the last, as if each step took 600 us.
        fn clock() time.Absolute {
            const sample = TestScheduler.now;
            TestScheduler.now += 600;
            return .from_us(sample);
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    var key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &key, TestCount.run, null);
    TestScheduler.now = 0;
    arm(&key, .from_us(500), false);

    var scheduler: TestScheduler = .{};
    // Selection samples 0, the commit samples 600: the commit returns to
    // selection, which dispatches before any wait.
    try std.testing.expect(run_pass(SlowClock.clock, &scheduler, 1000));
    try std.testing.expectEqual(1, TestCount.calls);
    try std.testing.expectEqual(0, scheduler.sleeps);
    try std.testing.expectEqual(rtos.ResolvedTimeout.never, scheduler.deadline);
}

test "timer worker dispatches a one-shot due during a repeat and blocks between overdue repeats" {
    const Callbacks = struct {
        var count: usize = 0;
        fn slow_callback(_: ?*anyopaque) callconv(.c) void {
            count += 1;
            TestScheduler.now += 2 * TestScheduler.tick_us;
        }

        fn one_shot(_: ?*anyopaque) callconv(.c) void {
            count += 1;
        }
    };
    const Scheduler = TestScheduler;
    for ([_]u64{ 0, Scheduler.tick_us }) |period| {
        const gpa = std.testing.allocator;
        defer deinit(gpa);
        reset_worker_for_test();
        var repeat_key: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var once_key: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var scheduler: Scheduler = .{};
        Scheduler.now = 0;
        Callbacks.count = 0;

        try setfn(gpa, &repeat_key, Callbacks.slow_callback, null);
        arm(&repeat_key, .from_us(period), true);
        try setfn(gpa, &once_key, Callbacks.one_shot, null);
        arm(&once_key, .from_us(2 * Scheduler.tick_us), false);

        if (period == 0) {
            try std.testing.expect(run_pass(Scheduler.clock, &scheduler, 1_000_000 / Scheduler.tick_us));
            try std.testing.expectEqual(1, @backingInt(scheduler.deadline));
            scheduler.waits = 0;
        }
        Scheduler.now = @max(period, 1);
        try std.testing.expect(run_pass(Scheduler.clock, &scheduler, 1_000_000 / Scheduler.tick_us));
        // The one-shot became due during the repeat: it runs in the same
        // pass, and the overdue repeat then waits one tick for the next generation.
        try std.testing.expectEqual(2, Callbacks.count);
        try std.testing.expectEqual(1, scheduler.sleeps);
        try std.testing.expectEqual(0, scheduler.waits);
    }
}

fn check_repeat_after_one_shot(rearms: usize) !void {
    const Callbacks = struct {
        one_shot_key: c.ets_timer = std.mem.zeroes(c.ets_timer),
        rearms_left: usize,
        one_shot_runs: usize = 0,
        repeat_at: ?u64 = null,

        fn slow_one_shot(arg: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(arg.?));
            self.one_shot_runs += 1;
            if (self.rearms_left > 0) {
                self.rearms_left -= 1;
                // Host arm is relative to boot time zero. Make this arm
                // due after the current scan's clock sample.
                arm(&self.one_shot_key, .from_us(TestScheduler.now + 1), false);
            }
            TestScheduler.now += 2 * TestScheduler.tick_us;
        }

        fn repeat(arg: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(arg.?));
            self.repeat_at = TestScheduler.now;
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    reset_worker_for_test();
    var callbacks: Callbacks = .{ .rearms_left = rearms };
    var repeat_key: c.ets_timer = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &repeat_key, Callbacks.repeat, &callbacks);
    arm(&repeat_key, .from_us(TestScheduler.tick_us), true);
    try setfn(gpa, &callbacks.one_shot_key, Callbacks.slow_one_shot, &callbacks);
    arm(&callbacks.one_shot_key, .from_us(0), false);
    var scheduler: TestScheduler = .{};
    TestScheduler.now = 0;

    _ = run_pass(TestScheduler.clock, &scheduler, 1_000_000 / TestScheduler.tick_us);
    try std.testing.expectEqual(@as(?u64, 2 * TestScheduler.tick_us), callbacks.repeat_at);
    try std.testing.expectEqual(1, callbacks.one_shot_runs);
    try std.testing.expectEqual(@as(usize, @intFromBool(rearms > 0)), scheduler.sleeps);

    if (rearms > 0) {
        _ = run_pass(TestScheduler.clock, &scheduler, 1_000_000 / TestScheduler.tick_us);
        try std.testing.expectEqual(@as(?u64, 5 * TestScheduler.tick_us), callbacks.repeat_at);
        try std.testing.expectEqual(2, callbacks.one_shot_runs);
        try std.testing.expectEqual(2, scheduler.sleeps);
    }
}

test "timer worker dispatches a repeat due during a slow one-shot before waiting" {
    try check_repeat_after_one_shot(0);
}

test "timer worker dispatches repeats alongside a self-rearming one-shot" {
    try check_repeat_after_one_shot(3);
}

test "timer deadline rescan finds new due arms ahead of the fairness sleep" {
    const Source = enum { task, isr, prepend };
    const Callbacks = struct {
        source: Source,
        target: c.ets_timer = std.mem.zeroes(c.ets_timer),
        repeats: usize = 0,
        one_shots: usize = 0,

        fn one_shot(arg: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(arg.?));
            self.one_shots += 1;
        }

        fn repeat(arg: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(arg.?));
            self.repeats += 1;
            TestScheduler.now += 2 * TestScheduler.tick_us;
            if (self.repeats != 1) return;
            if (self.source == .prepend)
                setfn(std.testing.allocator, &self.target, one_shot, self) catch @panic("test timer allocation failed");
            if (self.source == .isr) {
                const isr = rtos.TestScheduler.enter_isr();
                defer isr.leave();
                arm(&self.target, .from_us(0), false);
            } else {
                arm(&self.target, .from_us(0), false);
            }
        }
    };

    const gpa = std.testing.allocator;
    for (std.enums.values(Source)) |source| {
        defer deinit(gpa);
        reset_worker_for_test();
        var callbacks: Callbacks = .{ .source = source };
        var repeat_key = std.mem.zeroes(c.ets_timer);
        try setfn(gpa, &repeat_key, Callbacks.repeat, &callbacks);
        if (source != .prepend) try setfn(gpa, &callbacks.target, Callbacks.one_shot, &callbacks);
        arm(&repeat_key, .from_us(1), true);
        TestScheduler.now = 1;
        var scheduler: TestScheduler = .{};

        // Arms made during a callback are drained and dispatched in the same
        // wake, ahead of the fairness sleep for the overdue repeat.
        _ = run_pass(TestScheduler.clock, &scheduler, 1000);
        try std.testing.expectEqual(1, callbacks.repeats);
        try std.testing.expectEqual(1, callbacks.one_shots);
        try std.testing.expectEqual(1, scheduler.sleeps);
        try std.testing.expectEqual(0, scheduler.waits);
        try std.testing.expectEqual(0, reload_semaphore.current_value);
    }
}

test "a three-timer immediate rearm cycle blocks after dispatching each timer once" {
    const OneShot = struct {
        key: c.ets_timer = std.mem.zeroes(c.ets_timer),
        peer: *c.ets_timer,
        calls: usize = 0,

        fn run(arg: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(arg.?));
            self.calls += 1;
            arm(self.peer, .from_us(0), false);
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    reset_worker_for_test();
    var first: OneShot = undefined;
    var second: OneShot = .{ .peer = &first.key };
    var third: OneShot = .{ .peer = &second.key };
    first = .{ .peer = &third.key };
    // Dispatch follows A to C to B to A.
    try setfn(gpa, &third.key, OneShot.run, &third);
    try setfn(gpa, &second.key, OneShot.run, &second);
    try setfn(gpa, &first.key, OneShot.run, &first);
    arm(&first.key, .from_us(0), false);
    TestScheduler.now = 0;

    var scheduler: TestScheduler = .{};
    for (1..4) |pass| {
        const before = TestScheduler.now;
        _ = run_pass(TestScheduler.clock, &scheduler, 1000);
        try std.testing.expectEqual(pass, first.calls);
        try std.testing.expectEqual(pass, third.calls);
        try std.testing.expectEqual(pass, second.calls);
        try std.testing.expectEqual(pass, scheduler.sleeps);
        try std.testing.expectEqual(before + TestScheduler.tick_us, TestScheduler.now);
    }
    try std.testing.expectEqual(0, scheduler.waits);
}

test "timer worker sleeps once under an arm before every commit" {
    const Storm = struct {
        var key: c.ets_timer = std.mem.zeroes(c.ets_timer);
        fn push(phase: TestPhase) void {
            if (phase == .committing) arm(&key, .from_us(1_000_000), false);
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    Storm.key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &Storm.key, noop_callback, null);
    test_phase_hook = Storm.push;
    var scheduler: TestScheduler = .{};
    TestScheduler.now = 0;
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(0, scheduler.reload_takes);
    try std.testing.expectEqual(1, scheduler.sleeps);
    try std.testing.expectEqual(0, scheduler.waits);
    try std.testing.expectEqual(TestScheduler.tick_us, TestScheduler.now);
}

test "an arm storm dispatches every drained due node before its one sleep" {
    const Storm = struct {
        var key: c.ets_timer = std.mem.zeroes(c.ets_timer);
        fn push(phase: TestPhase) void {
            if (phase == .committing) arm(&key, .from_us(1_000_000), false);
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    Storm.key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &Storm.key, noop_callback, null);
    var keys: [3]c.ets_timer = @splat(std.mem.zeroes(c.ets_timer));
    var scheduler: TestScheduler = .{};
    TestCount.scheduler = &scheduler;
    for (&keys) |*key| {
        try setfn(gpa, key, TestCount.run, null);
        arm(key, .from_us(0), false);
    }
    test_phase_hook = Storm.push;
    TestScheduler.now = 0;
    const generation_before = dispatch_generation;
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(3, TestCount.calls);
    try std.testing.expectEqual(0, TestCount.sleeps_at_call);
    try std.testing.expectEqual(1, scheduler.sleeps);
    try std.testing.expectEqual(generation_before + 1, dispatch_generation);
    for (&keys) |*key| try std.testing.expectEqual(generation_before, find(key).?.dispatched_generation);
}

test "timer worker exits at the commit when exit is set after selection" {
    const Exit = struct {
        fn request(phase: TestPhase) void {
            if (phase == .committing) exit_flag.store(true, .monotonic);
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    var key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &key, TestCount.run, null);
    TestScheduler.now = 0;
    arm(&key, .from_us(5000), false);
    test_phase_hook = Exit.request;
    var scheduler: TestScheduler = .{};
    try std.testing.expect(!run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(0, scheduler.waits);
    try std.testing.expectEqual(0, scheduler.sleeps);
    try std.testing.expectEqual(0, TestCount.calls);
    try std.testing.expect(!worker_waiting);
}

test "a head due at a second non-empty commit dispatches without a sleep" {
    const Storm = struct {
        var key: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var commits: usize = 0;
        var empty_at_second: u1 = 0;
        fn push(phase: TestPhase) void {
            if (phase != .committing) return;
            commits += 1;
            arm(&key, .from_us(1_000_000), false);
            if (commits == 2) {
                empty_at_second = empty_commits;
                // The head's key passes between selection and this commit.
                TestScheduler.now = 600;
            }
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    Storm.key = std.mem.zeroes(c.ets_timer);
    Storm.commits = 0;
    try setfn(gpa, &Storm.key, noop_callback, null);
    var key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &key, TestCount.run, null);
    TestScheduler.now = 0;
    arm(&key, .from_us(500), false);
    var scheduler: TestScheduler = .{};
    TestCount.scheduler = &scheduler;
    test_phase_hook = Storm.push;
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(1, Storm.empty_at_second);
    try std.testing.expectEqual(1, TestCount.calls);
    try std.testing.expectEqual(0, TestCount.sleeps_at_call);
}

test "an arm in the committed tick gives nothing and dispatches at that tick" {
    const Late = struct {
        var key: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var value: u32 = 99;
        var waiting = false;
        fn arm_inside() void {
            // Committed key 5100 at n0 = 100: W = 5, floor 4100.
            arm(&key, .from_us(4500), false);
            value = reload_semaphore.current_value;
            waiting = worker_waiting;
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    test_arm_clock = TestScheduler.clock;
    var head = std.mem.zeroes(c.ets_timer);
    Late.key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &head, noop_callback, null);
    try setfn(gpa, &Late.key, TestCount.run, null);
    TestScheduler.now = 100;
    arm(&head, .from_us(5000), false);
    var scheduler: TestScheduler = .{ .on_wait = Late.arm_inside, .wake_at_deadline = true };
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(5, @backingInt(scheduler.deadline));
    try std.testing.expectEqual(4100, committed_floor_us);
    try std.testing.expectEqual(0, Late.value);
    try std.testing.expect(Late.waiting);
    // Served at tick W (5000 us), before the head's own key.
    scheduler.on_wait = null;
    scheduler.wake_at_deadline = false;
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(1, TestCount.calls);
    try std.testing.expectEqual(5000, TestScheduler.now);
}

test "an arm ahead of the committed tick gives once and a second arm gives nothing" {
    const Early = struct {
        var first: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var second: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var after_first: u32 = 99;
        var waiting_after_first = true;
        var after_second: u32 = 99;
        fn arm_inside() void {
            arm(&first, .from_us(1000), false);
            after_first = reload_semaphore.current_value;
            waiting_after_first = worker_waiting;
            arm(&second, .from_us(500), false);
            after_second = reload_semaphore.current_value;
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    test_arm_clock = TestScheduler.clock;
    var head = std.mem.zeroes(c.ets_timer);
    Early.first = std.mem.zeroes(c.ets_timer);
    Early.second = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &head, noop_callback, null);
    try setfn(gpa, &Early.first, noop_callback, null);
    try setfn(gpa, &Early.second, noop_callback, null);
    TestScheduler.now = 100;
    arm(&head, .from_us(5000), false);
    var scheduler: TestScheduler = .{ .on_wait = Early.arm_inside };
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(1, Early.after_first);
    try std.testing.expect(!Early.waiting_after_first);
    try std.testing.expectEqual(1, Early.after_second);
    // The next commit takes the stale give before it blocks again.
    scheduler.on_wait = null;
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(0, reload_semaphore.current_value);
}

test "a due arm wakes a worker whose committed head is overdue" {
    const Due = struct {
        var key: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var value: u32 = 99;
        fn arm_inside() void {
            // The committed head (5100) is already overdue.
            TestScheduler.now = 6000;
            arm(&key, .from_us(0), false);
            value = reload_semaphore.current_value;
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    test_arm_clock = TestScheduler.clock;
    var head = std.mem.zeroes(c.ets_timer);
    Due.key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &head, noop_callback, null);
    try setfn(gpa, &Due.key, noop_callback, null);
    TestScheduler.now = 100;
    arm(&head, .from_us(5000), false);
    var scheduler: TestScheduler = .{ .on_wait = Due.arm_inside };
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(1, Due.value);
}

test "arms while the worker drains, selects or runs a callback never give" {
    const Running = struct {
        var keys: [4]c.ets_timer = @splat(std.mem.zeroes(c.ets_timer));
        var armed: [4]bool = @splat(false);
        var gave = false;
        fn arm_once(i: usize) void {
            if (armed[i]) return;
            armed[i] = true;
            arm(&keys[i], .from_us(0), false);
            if (reload_semaphore.current_value != 0 or worker_waiting) gave = true;
        }
        fn at(phase: TestPhase) void {
            arm_once(@backingInt(phase));
        }
        fn callback(_: ?*anyopaque) callconv(.c) void {
            TestCount.calls += 1;
            arm_once(3);
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    Running.keys = @splat(std.mem.zeroes(c.ets_timer));
    Running.armed = @splat(false);
    Running.gave = false;
    // Phases draining, selecting and committing arm keys 0-2; the callback arms key 3.
    for (Running.keys[0..3]) |*key| try setfn(gpa, key, TestCount.run, null);
    try setfn(gpa, &Running.keys[3], TestCount.run, null);
    var trigger = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &trigger, Running.callback, null);
    // A committed wait from an earlier pass must not leak into these phases.
    worker_waiting = false;
    committed_floor_us = std.math.maxInt(u64);
    TestScheduler.now = 0;
    arm(&trigger, .from_us(0), false);
    test_phase_hook = Running.at;
    var scheduler: TestScheduler = .{};
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expect(!Running.gave);
    try std.testing.expectEqual(0, reload_semaphore.current_value);
    // Every arm is drained and dispatched in the same wake.
    try std.testing.expectEqual(5, TestCount.calls);
}

test "an arm during the fairness sleep gives nothing and dispatches after the tick" {
    const Sleeping = struct {
        var key: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var self_key: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var value: u32 = 99;
        fn arm_inside() void {
            arm(&key, .from_us(0), false);
            value = reload_semaphore.current_value;
        }
        fn rearm(_: ?*anyopaque) callconv(.c) void {
            arm(&self_key, .from_us(0), false);
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    Sleeping.key = std.mem.zeroes(c.ets_timer);
    Sleeping.self_key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &Sleeping.self_key, Sleeping.rearm, null);
    try setfn(gpa, &Sleeping.key, TestCount.run, null);
    TestScheduler.now = 0;
    arm(&Sleeping.self_key, .from_us(0), false);
    var scheduler: TestScheduler = .{ .on_sleep = Sleeping.arm_inside };
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(1, scheduler.sleeps);
    try std.testing.expectEqual(0, Sleeping.value);
    try std.testing.expectEqual(0, TestCount.calls);
    scheduler.on_sleep = null;
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(1, TestCount.calls);
}

test "a self-rearming immediate one-shot dispatches once per generation" {
    const SelfArm = struct {
        var key: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var calls: usize = 0;
        fn run(_: ?*anyopaque) callconv(.c) void {
            calls += 1;
            arm(&key, .from_us(0), false);
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    SelfArm.key = std.mem.zeroes(c.ets_timer);
    SelfArm.calls = 0;
    try setfn(gpa, &SelfArm.key, SelfArm.run, null);
    TestScheduler.now = 0;
    arm(&SelfArm.key, .from_us(0), false);
    var scheduler: TestScheduler = .{};
    for (1..4) |pass| {
        const generation_before = dispatch_generation;
        try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
        try std.testing.expectEqual(pass, SelfArm.calls);
        try std.testing.expectEqual(pass, scheduler.sleeps);
        try std.testing.expectEqual(generation_before + 1, dispatch_generation);
    }
    try std.testing.expectEqual(0, scheduler.waits);
}

test "disarming the committed head costs one early wake and no dispatch" {
    const Disarm = struct {
        var head: c.ets_timer = std.mem.zeroes(c.ets_timer);
        fn inside() void {
            disarm(&head);
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    test_arm_clock = TestScheduler.clock;
    Disarm.head = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &Disarm.head, TestCount.run, null);
    TestScheduler.now = 0;
    arm(&Disarm.head, .from_us(5000), false);
    var scheduler: TestScheduler = .{ .on_wait = Disarm.inside, .wake_at_deadline = true };
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(0, reload_semaphore.current_value);
    scheduler.on_wait = null;
    // The early wake drops the stale entry and waits with no deadline.
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(0, TestCount.calls);
    try std.testing.expectEqual(2, scheduler.waits);
    try std.testing.expectEqual(rtos.ResolvedTimeout.never, scheduler.deadline);
    try std.testing.expect(ordered.first == null);
}

test "a later rearm of the committed head gives nothing and costs one early wake" {
    const Rearm = struct {
        var head: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var value: u32 = 99;
        fn inside() void {
            arm(&head, .from_us(9000), false);
            value = reload_semaphore.current_value;
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    test_arm_clock = TestScheduler.clock;
    Rearm.head = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &Rearm.head, TestCount.run, null);
    TestScheduler.now = 0;
    arm(&Rearm.head, .from_us(5000), false);
    var scheduler: TestScheduler = .{ .on_wait = Rearm.inside, .wake_at_deadline = true };
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(0, Rearm.value);
    scheduler.on_wait = null;
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(0, TestCount.calls);
    try std.testing.expectEqual(9, @backingInt(scheduler.deadline));
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(1, TestCount.calls);
}

test "setfn and done run while the worker waits or sleeps, without a give" {
    const Lifecycle = struct {
        var existing: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var fresh: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var removed: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var gave = false;
        var waiting = false;
        fn inside() void {
            const waiting_before = worker_waiting;
            setfn(std.testing.allocator, &existing, noop_callback, null) catch unreachable;
            setfn(std.testing.allocator, &fresh, noop_callback, null) catch unreachable;
            done(std.testing.allocator, &removed);
            if (reload_semaphore.current_value != 0) gave = true;
            waiting = waiting_before and worker_waiting;
        }
    };
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |sleeping| {
        defer deinit(gpa);
        defer reset_worker_for_test();
        reset_worker_for_test();
        Lifecycle.existing = std.mem.zeroes(c.ets_timer);
        Lifecycle.fresh = std.mem.zeroes(c.ets_timer);
        Lifecycle.removed = std.mem.zeroes(c.ets_timer);
        Lifecycle.gave = false;
        test_arm_clock = TestScheduler.clock;
        try setfn(gpa, &Lifecycle.existing, TestCount.run, null);
        try setfn(gpa, &Lifecycle.removed, TestCount.run, null);
        TestScheduler.now = 0;
        arm(&Lifecycle.existing, .from_us(5000), false);
        // `removed` is queued on the pending stack when `done` runs.
        var self_key = std.mem.zeroes(c.ets_timer);
        const SelfArm = struct {
            var key: *c.ets_timer = undefined;
            fn run(_: ?*anyopaque) callconv(.c) void {
                arm(key, .from_us(0), false);
            }
        };
        SelfArm.key = &self_key;
        try setfn(gpa, &self_key, SelfArm.run, null);
        var scheduler: TestScheduler = .{};
        if (sleeping) {
            arm(&self_key, .from_us(0), false);
            scheduler.on_sleep = Lifecycle.inside;
        } else {
            arm(&Lifecycle.removed, .from_us(7000), false);
            scheduler.on_wait = Lifecycle.inside;
        }
        try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
        try std.testing.expectEqual(@as(usize, @intFromBool(sleeping)), scheduler.sleeps);
        try std.testing.expect(!Lifecycle.gave);
        try std.testing.expectEqual(!sleeping, Lifecycle.waiting);
        try std.testing.expectEqual(null, find(&Lifecycle.removed));
        try std.testing.expectEqual(null, find(&Lifecycle.existing).?.deadline);
        try std.testing.expect(find(&Lifecycle.fresh) != null);
        scheduler.on_wait = null;
        scheduler.on_sleep = null;
        disarm(&self_key);
        try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
        try std.testing.expectEqual(0, TestCount.calls);
        done(gpa, &Lifecycle.fresh);
    }
}

test "done takes a queued node off the pending stack before the free" {
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    var key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &key, TestCount.run, null);
    arm(&key, .from_us(0), false);
    try std.testing.expect(pending != null);
    done(gpa, &key);
    try std.testing.expectEqual(null, pending);
    try std.testing.expect(ordered.first == null);
    var scheduler: TestScheduler = .{};
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(0, TestCount.calls);
}

test "done on a deferred node during another node's callback" {
    const Deferred = struct {
        var self_key: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var placed: Place = .none;
        fn rearm(_: ?*anyopaque) callconv(.c) void {
            arm(&self_key, .from_us(0), false);
        }
        fn remove(_: ?*anyopaque) callconv(.c) void {
            placed = find(&self_key).?.place;
            done(std.testing.allocator, &self_key);
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    defer reset_worker_for_test();
    reset_worker_for_test();
    Deferred.self_key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &Deferred.self_key, Deferred.rearm, null);
    var remover = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &remover, Deferred.remove, null);
    TestScheduler.now = 0;
    arm(&Deferred.self_key, .from_us(0), false);
    // Due after the self-rearming node has gone to `deferred`.
    TestScheduler.now = 1;
    test_arm_clock = TestScheduler.clock;
    arm(&remover, .from_us(0), false);
    test_arm_clock = null;
    var scheduler: TestScheduler = .{};
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(Place.deferred, Deferred.placed);
    try std.testing.expect(deferred.first == null);
    try std.testing.expectEqual(0, scheduler.sleeps);
    try std.testing.expectEqual(null, find(&Deferred.self_key));
}

test "an arm after exit leaves nothing on the pending stack after reclaim" {
    const gpa = std.testing.allocator;
    defer reset_worker_for_test();
    reset_worker_for_test();
    var key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &key, TestCount.run, null);
    close_pair_locked();
    var scheduler: TestScheduler = .{};
    try std.testing.expect(!run_pass(TestScheduler.clock, &scheduler, 1000));
    arm(&key, .from_us(0), false);
    try std.testing.expect(pending != null);
    reclaim_retired_pair(gpa, undefined);
    try std.testing.expectEqual(null, pending);
    try std.testing.expectEqual(null, find(&key));
    // A new worker drains nothing: the freed node is unreachable.
    reopen_for_test();
    try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
    try std.testing.expectEqual(0, TestCount.calls);
}

test "masked work per timer operation does not grow with registrations" {
    const gpa = std.testing.allocator;
    const Costs = struct { arm: usize, disarm: usize, drain_step: usize, pass: usize };
    var reference: ?Costs = null;
    for ([_]usize{ 1, 8, 64 }) |count| {
        for ([_]enum { none, half, all }{ .none, .half, .all }) |armed| {
            defer deinit(gpa);
            defer reset_worker_for_test();
            reset_worker_for_test();
            const keys = try gpa.alloc(c.ets_timer, count + 1);
            defer gpa.free(keys);
            @memset(keys, std.mem.zeroes(c.ets_timer));
            for (keys) |*key| try setfn(gpa, key, TestCount.run, null);
            const armed_count = switch (armed) {
                .none => 0,
                .half => count / 2,
                .all => count,
            };
            TestScheduler.now = 0;
            for (keys[0..armed_count], 0..) |*key, i| arm(key, .from_us(1_000_000 + i), false);
            var scheduler: TestScheduler = .{};
            mutex.lock();
            drain();
            mutex.unlock();

            const probe = &keys[count];
            // The masked part of arm touches only the armed node.
            const snapshot = try gpa.alloc(Timer, count);
            defer gpa.free(snapshot);
            for (keys[0..count], snapshot) |*key, *copy| @memcpy(std.mem.asBytes(copy), std.mem.asBytes(find(key).?));
            var before = test_masked_visits;
            arm(probe, .from_us(500_000), false);
            const arm_cost = test_masked_visits - before;
            for (keys[0..count], snapshot) |*key, copy|
                try std.testing.expect(std.mem.eql(u8, std.mem.asBytes(find(key).?), std.mem.asBytes(&copy)));

            before = test_masked_visits;
            mutex.lock();
            drain();
            mutex.unlock();
            const drain_cost = test_masked_visits - before;

            before = test_masked_visits;
            disarm(probe);
            const disarm_cost = test_masked_visits - before;

            // One pass: one drained node, one selection step, the commit.
            arm(probe, .from_us(400_000), false);
            before = test_masked_visits;
            try std.testing.expect(run_pass(TestScheduler.clock, &scheduler, 1000));
            const pass_cost = test_masked_visits - before;

            const costs: Costs = .{ .arm = arm_cost, .disarm = disarm_cost, .drain_step = drain_cost, .pass = pass_cost };
            if (reference) |expected| try std.testing.expectEqual(expected, costs) else reference = costs;
            try std.testing.expectEqual(0, TestCount.calls);
        }
    }
}

test "timer worker stops between callbacks when exit is requested" {
    const Callbacks = struct {
        fn request_exit(_: ?*anyopaque) callconv(.c) void {
            exit_flag.store(true, .monotonic);
        }

        fn record(arg: ?*anyopaque) callconv(.c) void {
            const ran: *bool = @ptrCast(@alignCast(arg.?));
            ran.* = true;
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    exit_flag.store(false, .monotonic);
    defer exit_flag.store(false, .monotonic);
    var later_ran = false;
    var later_key: c.ets_timer = std.mem.zeroes(c.ets_timer);
    var exit_key: c.ets_timer = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &later_key, Callbacks.record, &later_ran);
    try setfn(gpa, &exit_key, Callbacks.request_exit, null);
    // Equal deadlines dispatch in arm order.
    arm(&exit_key, .from_us(0), false);
    arm(&later_key, .from_us(0), false);
    var scheduler: TestScheduler = .{};
    TestScheduler.now = 0;

    try std.testing.expect(!run_pass(TestScheduler.clock, &scheduler, 1_000_000 / TestScheduler.tick_us));
    try std.testing.expect(exit_flag.load(.monotonic));
    try std.testing.expect(!later_ran);
    try std.testing.expectEqual(0, scheduler.sleeps);
    try std.testing.expectEqual(0, scheduler.waits);
}

test "timer arm defers its reload wake while the caller masks interrupts" {
    const noop = struct {
        fn run(_: ?*anyopaque) callconv(.c) void {}
    }.run;
    const gpa = std.testing.allocator;
    var key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &key, noop, null);
    defer done(gpa, &key);

    var caller: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    var worker: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .highest };
    rtos.TestScheduler.init(&caller);
    var hptw = false;
    var waiter: rtos.PriorityWaitQueue.Waiter = .{ .task = &worker };
    reload_semaphore = .init(0, 1);
    defer reload_semaphore = .init(0, 1);
    rtos.make_ready(&worker, &hptw);
    rtos.TestScheduler.park(&reload_semaphore.wait_queue, &waiter);
    // The worker waits on a committed tick that begins after this deadline.
    worker_waiting = true;
    committed_floor_us = std.math.maxInt(u64);
    defer worker_waiting = false;
    defer rtos.TestScheduler.switch_pending = false;

    const outer = enter_critical_section();
    defer outer.leave();
    arm(&key, .from_us(10), false);
    try std.testing.expectEqual(&caller, rtos.get_current_task());
    try std.testing.expectEqual(.ready, worker.state);
    try std.testing.expect(rtos.TestScheduler.switch_pending);
    try std.testing.expect(!worker_waiting);
}

test "timer walk survives a callback deleting itself and the next registration" {
    const Callbacks = struct {
        first: c.ets_timer = std.mem.zeroes(c.ets_timer),
        next: c.ets_timer = std.mem.zeroes(c.ets_timer),
        ran: bool = false,

        fn remove(arg: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(arg.?));
            done(std.testing.allocator, &self.first);
            done(std.testing.allocator, &self.next);
        }

        fn unexpected(_: ?*anyopaque) callconv(.c) void {
            unreachable;
        }

        fn record(arg: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(arg.?));
            self.ran = true;
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    var callbacks: Callbacks = .{};
    var last = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &last, Callbacks.record, &callbacks);
    try setfn(gpa, &callbacks.next, Callbacks.unexpected, null);
    try setfn(gpa, &callbacks.first, Callbacks.remove, &callbacks);
    // Equal deadlines dispatch in arm order.
    for ([_]*c.ets_timer{ &callbacks.first, &callbacks.next, &last }) |key|
        arm(key, .from_us(0), false);
    TestScheduler.now = 0;
    var scheduler: TestScheduler = .{};
    _ = run_pass(TestScheduler.clock, &scheduler, 1000);
    try std.testing.expect(callbacks.ran);
    try std.testing.expectEqual(null, find(&callbacks.first));
    try std.testing.expectEqual(null, find(&callbacks.next));
}

test "timer worker cannot release its own final reference" {
    if (!@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    timer_task = callback_context.current_task();
    defer timer_task = null;
    deinit(std.testing.allocator);
}

// The exclusive portable C6 worker must run while the radio owner computes
// in the foreground. Keep the stock worker priority for legacy images.
pub fn prioritize_phy_worker() void {
    rtos.reserve_phy_priority(timer_task.?);
}

pub fn reopen_for_test() void {
    const cs = enter_critical_section();
    defer cs.leave();
    exit_flag.store(false, .monotonic);
}

pub fn close_pair_locked() void {
    exit_flag.store(true, .monotonic);
}

pub var test_pair_join_timeout = false;

pub fn join_for_pair_retirement(deadline: coex_clock.ReleaseDeadline) void {
    const cutoff = deadline.cutoff;
    const root = @import("root");
    const inject = @import("../radio.zig").bench_fault == .join and root.esp_coex_fault_armed;
    const test_stall = host_test and test_pair_join_timeout;
    const task = timer_task;
    if (task != null and task == callback_context.current_task())
        fatal.panic("radio timer worker cannot release its own final reference");
    // Leave the worker asleep for the bench. An already exited worker must
    // still be observed as exited.
    if (!host_test and !inject) reload_semaphore.give();
    if (task == null and !test_stall) return;
    while (true) {
        {
            const cs = enter_critical_section();
            defer cs.leave();
            const sampled = coex_clock.release_now();
            const exited = if (task) |worker| worker.state == .exited else false;
            const injected_expiry = (inject or test_stall) and !exited and sampled.before(cutoff);
            const now = if (injected_expiry) cutoff else sampled;
            if (!now.before(cutoff)) {
                if (exited) deadline.expired();
                if (@import("../radio.zig").bench_fault == .join and injected_expiry)
                    root.esp_coex_fault_reached = true;
                fatal.stop(fatal.join_timeout);
            }
            if (exited) return;
        }
        rtos.sleep(.from_ticks(1));
    }
}

pub fn reclaim_retired_pair(gpa: Allocator, deadline: coex_clock.ReleaseDeadline) void {
    if (host_test) {
        mutex.lock();
    } else coex_clock.lock_for_release(&mutex, deadline, "common release timer lock timed out");
    var retired = detach_timers();
    mutex.unlock();
    if (timer_task) |task| {
        rtos.free_exited_task(gpa, task);
        timer_task = null;
    }
    while (retired.popFirst()) |node|
        gpa.destroy(timer_from_node(node));
}

inline fn detach_timers() std.SinglyLinkedList {
    // Invalidate ISR lookups before freeing nodes. Blob keys may
    // have been reclaimed by their owners already.
    {
        const cs = enter_critical_section();
        defer cs.leave();
        generation += 1;
        if (Handshake.enabled) Handshake.node = null;
        // An arm after exit may have pushed a node that is freed next.
        pending = null;
        worker_waiting = false;
        committed_floor_us = std.math.maxInt(u64);
    }
    ordered = .{};
    deferred = .{};
    empty_commits = 0;
    const retired = registrations;
    registrations = .{};
    return retired;
}

test "paired final close lets only the selected worker callback finish" {
    if (!@import("radios.zig").host_pair_fixture) return error.SkipZigTest;
    const Fixture = struct {
        var calls: usize = 0;
        fn close(_: ?*anyopaque) callconv(.c) void {
            {
                const cs = enter_critical_section();
                defer cs.leave();
                close_pair_locked();
            }
            calls += 1;
        }

        fn second(_: ?*anyopaque) callconv(.c) void {
            calls += 1;
        }
    };
    var task: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    rtos.TestScheduler.init(&task);
    callback_context.host_current = &task;
    defer callback_context.host_current = null;
    reopen_for_test();
    defer reopen_for_test();
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    var first = std.mem.zeroes(c.ets_timer);
    var second = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &second, Fixture.second, null);
    try setfn(gpa, &first, Fixture.close, null);
    arm(&first, .from_us(1), false);
    arm(&second, .from_us(1), false);
    TestScheduler.now = 1;
    var scheduler: TestScheduler = .{};
    _ = run_pass(TestScheduler.clock, &scheduler, 1000);
    _ = run_pass(TestScheduler.clock, &scheduler, 1000);
    try std.testing.expectEqual(1, Fixture.calls);
    try std.testing.expect(find(&second).?.deadline != null);
}

/// The blob's handshake timer, which `cnx_sta_associated` registers and arms.
/// Every access holds the admission mask.
pub const Handshake = struct {
    const pause = @import("ieee802154_pause.zig");
    const enabled = host_test or pause.shared;
    extern fn cnx_handshake_timeout(arg: ?*anyopaque) callconv(.c) void;
    pub fn test_timeout(_: ?*anyopaque) callconv(.c) void {}
    var node: ?*Timer = null;

    inline fn register(timer: *Timer, callback: CallbackFn) void {
        if (!enabled) return;
        forget(timer);
        const timeout: CallbackFn = if (host_test) test_timeout else cnx_handshake_timeout;
        if (callback == timeout) node = timer;
    }

    inline fn forget(timer: *Timer) void {
        if (!enabled or node != timer) return;
        node = null;
        pause.handshake_ended_locked();
    }
};

/// Independent one-shot lane for association release. C6 TRM §13 provides
/// the 52-bit UNIT0 counter and target comparator. The queue above never
/// owns the compare, and a late IRQ carries only the checked episode key.
pub const PauseDeadline = struct {
    const episode = @import("association_episode.zig");
    const systimer = @import("../systimer.zig");
    const pause = @import("ieee802154_pause.zig");
    const irq = microzig.cpu.interrupt;
    const alarm: systimer.Alarm = .alarm1;
    const slot = microzig.options.hal.radio.wifi_connect_154_interrupt orelse .interrupt26;

    pub const handler: microzig.cpu.InterruptHandler = .{ .c = on_interrupt };
    var armed: ?episode.Deadline = null;

    pub const TestAlarm = struct {
        pub var enabled = false;
        pub var pending = false;
        pub var routed = false;

        pub fn deadline() ?episode.Deadline {
            return armed;
        }
    };

    pub fn reserve() void {
        if (host_test) {
            std.debug.assert(!TestAlarm.routed);
            disarm_locked();
            TestAlarm.routed = true;
            return;
        }
        comptime {
            const options = microzig.options.hal;
            if (slot == options.rtos.interrupt or slot == options.radio.interrupt or
                slot == .interrupt29 or (options.radio.radios.ble and slot == .interrupt28) or
                options.rtos.systimer_alarm == alarm or options.usb_serial_jtag_log_interrupt == slot)
                @compileError("association pause alarm resources collide");
            irq.expect_handler(slot, handler);
        }
        const cs = enter_critical_section();
        defer cs.leave();
        if (irq.is_enabled(slot) or irq.get_mapped_interrupt(alarm.interrupt_source()) != null)
            fatal.panic("association pause alarm route already claimed");
        disarm_locked();
        alarm.set_mode(.target);
        alarm.set_unit(.unit0);
        irq.map(alarm.interrupt_source(), slot);
        irq.set_type(slot, .level);
        irq.set_priority(slot, .highest);
        irq.enable(slot);
        alarm.set_interrupt_enabled(true);
    }

    pub fn close_locked() void {
        const cs = enter_critical_section();
        defer cs.leave();
        disarm_locked();
        if (host_test) {
            TestAlarm.routed = false;
            return;
        }
        alarm.set_interrupt_enabled(false);
        irq.disable(slot);
        irq.map(alarm.interrupt_source(), null);
    }

    pub fn now() linksection(".iram1.esp154") ?u64 {
        var ticks: u64 = 0;
        if (!systimer.Unit.unit0.try_read_extended_masked(null, &ticks)) return null;
        return ticks / comptime systimer.ticks_per_us();
    }

    pub fn arm_locked(key: episode.Deadline) void {
        if (armed != null and key.matches(armed.?)) return;
        disarm_locked();
        if (!host_test) {
            const ticks: u52 = @truncate(key.at_us *% systimer.ticks_per_us());
            alarm.set_target(ticks);
        }
        armed = key;
        if (host_test) TestAlarm.enabled = true else alarm.set_enabled(true);
        check_due_locked();
    }

    pub fn disarm_locked() linksection(".iram1.esp154") void {
        if (host_test) {
            TestAlarm.enabled = false;
            TestAlarm.pending = false;
        } else {
            @call(.always_inline, systimer.Alarm.set_enabled, .{ alarm, false });
            alarm.clear_interrupt();
        }
        armed = null;
    }

    fn check_due_locked() linksection(".iram1.esp154") void {
        const key = armed orelse return;
        if (pause.deadline_prompt_locked(key, now())) disarm_locked();
    }

    fn on_interrupt(_: *microzig.cpu.TrapFrame) linksection(".ram_text") callconv(.c) void {
        const cs = enter_critical_section();
        defer cs.leave();
        alarm.clear_interrupt();
        check_due_locked();
    }
};

test "timer setfn_at records the blob's call site when the node allocation fails" {
    const record = @import("heap_record.zig");
    record.reset_for_test();
    const noop = struct {
        fn run(_: ?*anyopaque) callconv(.c) void {}
    }.run;
    const failing: std.mem.Allocator = .failing;
    var key = std.mem.zeroes(c.ets_timer);
    try std.testing.expectError(error.OutOfMemory, setfn_at(record.over(&failing), &key, noop, null, 0x4038_1234));
    try std.testing.expectEqual(1, record.snapshot().count);
    try std.testing.expectEqual(0x4038_1234, record.snapshot().last_return_address);
    try std.testing.expectEqual(@sizeOf(Timer), record.snapshot().last_size);
}
