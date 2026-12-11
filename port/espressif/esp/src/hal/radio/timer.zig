const Cutoff = @import("ieee802154_coex.zig").Cutoff;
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

pub const Timer = struct {
    callback: CallbackFn,
    arg: ?*anyopaque,
    deadline: ?time.Absolute = null,
    periodic: ?time.Duration = null,
    dispatched_generation: u64 = 0,
    node: std.SinglyLinkedList.Node = .{},
};

// ESP-IDF v6.1.1 esp_timer/src/ets_timer_legacy.c:29-36 stores the handle
// in timer_arg (priv) and the cookie in timer_expire (expire). Use the unused
// period word to invalidate handles at final release without reading blob storage.
const initialized_cookie = 0x12121212;
var generation: u32 = 1;
var registrations: std.SinglyLinkedList = .{};
var mutex: if (host_test) microzig.radio_test.Mutex else rtos.Mutex = .{};
// The worker cursor points to the next unvisited registration.
var cursor: ?*std.SinglyLinkedList.Node = null;
var dispatch_generation: u64 = 1;

var timer_task: ?*rtos.Task = null;
var exit_flag: std.atomic.Value(bool) = .init(false);
var reload_semaphore: rtos.Semaphore = .init(0, 1);
const enter_critical_section = microzig.interrupt.enter_critical_section;

const Deadlines = @import("coex_timer_wait.zig").Deadlines;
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
const fatal = @import("coex_fatal.zig");

inline fn lock_mutation() void {
    if (pair_selected and !host_test) {
        if (coex_clock.parked_cutoff()) |cutoff| {
            coex_clock.lock_before(&mutex, cutoff) catch fatal.panic("shared radio timer mutation lock timed out");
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
    require_lifecycle_context();
    {
        lock_mutation();
        defer mutex.unlock();
        const existing = blk: {
            const cs = enter_critical_section();
            defer cs.leave();
            const timer = find(ets_timer) orelse break :blk false;
            timer.callback = callback;
            timer.arg = arg;
            timer.deadline = null;
            break :blk true;
        };
        if (!existing) insert(try gpa.create(Timer), ets_timer, callback, arg);
    }
    if (!host_test) reload_semaphore.give();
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
    insert(node, ets_timer, undefined, null);
}

fn insert(timer: *Timer, key: *c.ets_timer, callback: CallbackFn, arg: ?*anyopaque) void {
    comptime {
        if (@sizeOf(usize) == 4 and (@sizeOf(c.ets_timer) != 20 or @offsetOf(c.ets_timer, "priv") != 16))
            @compileError("legacy ETSTimer no longer matches the vendor RV32 layout");
    }
    timer.* = .{ .callback = callback, .arg = arg };
    registrations.prepend(&timer.node);
    const cs = enter_critical_section();
    defer cs.leave();
    key.priv = timer;
    key.period = generation;
    key.expire = initialized_cookie;
}

fn find(key: *const c.ets_timer) ?*Timer {
    if (key.expire != initialized_cookie or key.period != generation) return null;
    return @ptrCast(@alignCast(key.priv));
}

var test_reload = false;
var test_arm_clock: if (host_test) ?*const fn () time.Absolute else void =
    if (host_test) null else {};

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
    const now: time.Absolute = if (host_test)
        if (test_arm_clock) |clock| clock() else .from_us(0)
    else if (pair_selected)
        hal_time.get_time_for_paired_timer()
    else
        get_time_since_boot();
    tim.deadline = hal_time.deadline_from(now, dispatch_interval(interval)).timeout;
    tim.periodic = if (repeat) interval else null;
    if (!host_test or test_reload) {
        // Publish the deadline and its reload together so the worker
        // can validate a deadline rescan before committing to sleep.
        var hptw = false;
        reload_semaphore.give_from_isr(&hptw);
        rtos.reschedule_if_needed(hptw, enabled);
    }
}

// ESP-IDF v6.1.1 ets_timer_legacy.c allows disarm/done on an uninitialized timer.
pub fn disarm(ets_timer: *c.ets_timer) linksection(if (pair_selected) ".iram1.esp154" else ".text.hal.radio.timer.disarm") void {
    const cs = enter_critical_section();
    defer cs.leave();

    const found = if (pair_selected) @call(.always_inline, find, .{ets_timer}) else find(ets_timer);
    if (found) |tim| tim.deadline = null;
}

pub fn done(gpa: std.mem.Allocator, ets_timer: *c.ets_timer) void {
    require_lifecycle_context();
    const timer = blk: {
        lock_mutation();
        defer mutex.unlock();
        const node = unpublish(ets_timer) orelse break :blk null;
        if (cursor == &node.node) cursor = node.node.next;
        registrations.remove(&node.node);
        break :blk node;
    };
    if (timer) |node| gpa.destroy(node) else if (!pair_selected) log.warn("done: timer not found based on ets_timer", .{});
}

fn unpublish(key: *c.ets_timer) ?*Timer {
    const cs = enter_critical_section();
    defer cs.leave();
    const timer = find(key) orelse return null;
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
    while (!exit_flag.load(.monotonic))
        run_scan(get_time_since_boot, WorkerWait{}, rtos.Duration.tick_hz);
}

fn run_scan(comptime clock: fn () time.Absolute, signal: anytype, tick_hz: u32) void {
    {
        mutex.lock();
        defer mutex.unlock();
        cursor = registrations.first;
        while (!exit_flag.load(.monotonic)) {
            const node = cursor orelse break;
            cursor = node.next;
            const timer = timer_from_node(node);
            if (timer.dispatched_generation == dispatch_generation) continue;
            const callback = blk: {
                const cs = enter_critical_section();
                defer cs.leave();
                if (pair_selected and exit_flag.load(.monotonic)) break :blk null;
                const deadline = timer.deadline orelse break :blk null;
                const now = clock();
                if (deadline.to_us() > now.to_us()) break :blk null;
                advance(timer, deadline, now);
                timer.dispatched_generation = dispatch_generation;
                break :blk .{ timer.callback, timer.arg };
            };
            if (callback) |selected| {
                mutex.unlock();
                {
                    const scope = callback_context.Scope.enter();
                    defer scope.leave();
                    selected[0](selected[1]);
                }
                mutex.lock();
            }
        }
    }

    // Retry one stale snapshot. Repeated reloads must let the worker
    // block even if interrupts keep invalidating the collected deadlines.
    for (0..2) |attempt| {
        if (exit_flag.load(.monotonic)) return;
        _ = signal.take_reload();
        const next = collect_deadlines();
        const cs = enter_critical_section();
        defer cs.leave();
        if (exit_flag.load(.monotonic)) return;
        // Due work that has not run in this generation goes to a rescan
        // first, whatever reloads arrived during the collection.
        if (next.pending) |pending| if (pending <= clock().to_us()) return;
        if (signal.take_reload()) {
            if (attempt == 0) continue;
            signal.sleep_one_tick();
        } else if (!next.wait(signal, clock().to_us(), signal.now_ticks(), tick_hz)) {
            return;
        }
        dispatch_generation += 1;
        return;
    }
}

fn collect_deadlines() Deadlines {
    mutex.lock();
    defer mutex.unlock();
    var next: Deadlines = .{};
    var it = registrations.first;
    while (it) |node| : (it = node.next) {
        const timer = timer_from_node(node);
        const cs = enter_critical_section();
        defer cs.leave();
        if (timer.deadline) |deadline|
            next.include(deadline.to_us(), timer.dispatched_generation == dispatch_generation);
    }
    return next;
}

fn timer_from_node(node: *std.SinglyLinkedList.Node) *Timer {
    return @alignCast(@fieldParentPtr("node", node));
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
    run_scan(TestScheduler.clock, &scheduler, 1000);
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
            run_scan(TestScheduler.clock, &scheduler, 1000);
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
        run_scan(TestScheduler.clock, &scheduler, 1000);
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

test "timer setfn panics when allocation fails" {
    if (!@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    const noop = struct {
        fn run(_: ?*anyopaque) callconv(.c) void {}
    }.run;
    var route: @import("shared_heap.zig").TestRoute = .{};
    route.install(.failing);
    defer route.restore();
    var key: c.ets_timer = std.mem.zeroes(c.ets_timer);
    @import("osi.zig").timer_setfn(&key, @ptrCast(@constCast(&noop)), null);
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
        run_scan(TestScheduler.clock, &scheduler, 1000);
        try std.testing.expectEqual(27 / interval * interval + interval, timer.deadline.?.to_us());
    }
}

const TestScheduler = struct {
    var now: u64 = 0;
    const tick_us = 1000;

    sleeps: usize = 0,
    waits: usize = 0,
    deadline: rtos.ResolvedTimeout = .never,
    reload_checks: usize = 0,
    continuous_reloads: bool = false,

    fn clock() time.Absolute {
        return .from_us(now);
    }

    pub fn take_reload(self: *@This()) bool {
        if (self.continuous_reloads) {
            self.reload_checks += 1;
            // Model an ISR posting a reload after each collection starts.
            return self.reload_checks % 2 == 0;
        }
        return test_reload and reload_semaphore.take_from_isr();
    }

    pub fn sleep_one_tick(self: *@This()) void {
        self.sleeps += 1;
        now += tick_us;
    }

    pub fn now_ticks(_: *@This()) u64 {
        return now / tick_us;
    }

    pub fn resolve_at(_: *@This(), tick: u64, delay: u32) rtos.ResolvedTimeout {
        return .after_at(tick, .from_ticks(delay));
    }

    pub fn take_until(self: *@This(), deadline: rtos.ResolvedTimeout) rtos.TimeoutError!void {
        // Model a pending reload: a semaphore take alone would not block.
        self.waits += 1;
        self.deadline = deadline;
    }
};

test "timer worker rescans when a deadline passes during the walk" {
    const Callbacks = struct {
        var count: usize = 0;
        fn one_shot(_: ?*anyopaque) callconv(.c) void {
            count += 1;
        }
    };
    const SlowClock = struct {
        // Each sample is later than the last, as if the walk took 600 us.
        fn clock() time.Absolute {
            const sample = TestScheduler.now;
            TestScheduler.now += 600;
            return .from_us(sample);
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    var key = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &key, Callbacks.one_shot, null);
    const timer = find(&key).?;
    timer.deadline = .from_us(500);

    var scheduler: TestScheduler = .{};
    TestScheduler.now = 0;
    Callbacks.count = 0;
    run_scan(SlowClock.clock, &scheduler, 1000);
    // The deadline passed during the walk, so the worker returns to scan
    // again instead of blocking until a later tick.
    try std.testing.expectEqual(@as(usize, 0), scheduler.waits);
    try std.testing.expectEqual(@as(usize, 0), scheduler.sleeps);
    run_scan(SlowClock.clock, &scheduler, 1000);
    try std.testing.expectEqual(@as(usize, 1), Callbacks.count);
}

test "timer worker rescans due one-shots and blocks between overdue repeats" {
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
            run_scan(Scheduler.clock, &scheduler, 1_000_000 / Scheduler.tick_us);
            try std.testing.expectEqual(1, @backingInt(scheduler.deadline));
            scheduler.waits = 0;
        }
        Scheduler.now = @max(period, 1);
        run_scan(Scheduler.clock, &scheduler, 1_000_000 / Scheduler.tick_us);
        // The one-shot became due during the repeat and must trigger a rescan.
        try std.testing.expectEqual(1, Callbacks.count);
        try std.testing.expectEqual(0, scheduler.sleeps);
        try std.testing.expectEqual(0, scheduler.waits);

        run_scan(Scheduler.clock, &scheduler, 1_000_000 / Scheduler.tick_us);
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
    var callbacks: Callbacks = .{ .rearms_left = rearms };
    var repeat_key: c.ets_timer = std.mem.zeroes(c.ets_timer);
    try setfn(gpa, &repeat_key, Callbacks.repeat, &callbacks);
    arm(&repeat_key, .from_us(TestScheduler.tick_us), true);
    try setfn(gpa, &callbacks.one_shot_key, Callbacks.slow_one_shot, &callbacks);
    arm(&callbacks.one_shot_key, .from_us(0), false);
    var scheduler: TestScheduler = .{};
    TestScheduler.now = 0;

    run_scan(TestScheduler.clock, &scheduler, 1_000_000 / TestScheduler.tick_us);
    try std.testing.expectEqual(@as(?u64, 2 * TestScheduler.tick_us), callbacks.repeat_at);
    try std.testing.expectEqual(1, callbacks.one_shot_runs);
    try std.testing.expectEqual(@as(usize, @intFromBool(rearms > 0)), scheduler.sleeps);

    if (rearms > 0) {
        run_scan(TestScheduler.clock, &scheduler, 1_000_000 / TestScheduler.tick_us);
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
    const Source = enum { behind_cursor, isr, prepend };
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
        var callbacks: Callbacks = .{ .source = source };
        var repeat_key = std.mem.zeroes(c.ets_timer);
        try setfn(gpa, &repeat_key, Callbacks.repeat, &callbacks);
        if (source != .prepend) try setfn(gpa, &callbacks.target, Callbacks.one_shot, &callbacks);
        arm(&repeat_key, .from_us(1), true);
        reload_semaphore = .init(0, 1);
        defer reload_semaphore = .init(0, 1);
        test_reload = true;
        defer test_reload = false;
        TestScheduler.now = 1;
        var scheduler: TestScheduler = .{};

        run_scan(TestScheduler.clock, &scheduler, 1000);
        try std.testing.expectEqual(1, callbacks.repeats);
        try std.testing.expectEqual(0, callbacks.one_shots);
        try std.testing.expectEqual(0, scheduler.sleeps);
        try std.testing.expectEqual(0, scheduler.waits);

        run_scan(TestScheduler.clock, &scheduler, 1000);
        try std.testing.expectEqual(1, callbacks.one_shots);
        try std.testing.expectEqual(1, callbacks.repeats);
        try std.testing.expectEqual(1, scheduler.sleeps);
        try std.testing.expectEqual(0, scheduler.waits);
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
    var first: OneShot = undefined;
    var second: OneShot = .{ .peer = &first.key };
    var third: OneShot = .{ .peer = &second.key };
    first = .{ .peer = &third.key };
    // List order is A, B, C. Dispatch follows A to C to B to A.
    try setfn(gpa, &third.key, OneShot.run, &third);
    try setfn(gpa, &second.key, OneShot.run, &second);
    try setfn(gpa, &first.key, OneShot.run, &first);
    reload_semaphore = .init(0, 1);
    defer reload_semaphore = .init(0, 1);
    test_reload = true;
    defer test_reload = false;
    arm(&first.key, .from_us(0), false);
    TestScheduler.now = 0;

    var scheduler: TestScheduler = .{};
    for (1..4) |pass| {
        const before = TestScheduler.now;
        run_scan(TestScheduler.clock, &scheduler, 1000);
        try std.testing.expectEqual(pass, first.calls);
        try std.testing.expectEqual(pass, third.calls);
        try std.testing.expectEqual(pass - 1, second.calls);
        try std.testing.expectEqual(before, TestScheduler.now);

        run_scan(TestScheduler.clock, &scheduler, 1000);
        try std.testing.expectEqual(pass, first.calls);
        try std.testing.expectEqual(pass, second.calls);
        try std.testing.expectEqual(pass, scheduler.sleeps);
        try std.testing.expectEqual(before + TestScheduler.tick_us, TestScheduler.now);
    }
    try std.testing.expectEqual(0, scheduler.waits);
}

test "timer worker bounds consecutive deadline collection retries under ISR reloads" {
    var scheduler: TestScheduler = .{ .continuous_reloads = true };
    TestScheduler.now = 0;
    run_scan(TestScheduler.clock, &scheduler, 1000);
    try std.testing.expectEqual(4, scheduler.reload_checks);
    try std.testing.expectEqual(1, scheduler.sleeps);
    try std.testing.expectEqual(0, scheduler.waits);
    try std.testing.expectEqual(TestScheduler.tick_us, TestScheduler.now);
}

test "timer worker claims a due one-shot behind its cursor before reload retries" {
    const Timers = struct {
        var one_shot: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var repeat: c.ets_timer = std.mem.zeroes(c.ets_timer);
        var one_shot_calls: usize = 0;
        var repeat_calls: usize = 0;

        fn fire_one_shot(_: ?*anyopaque) callconv(.c) void {
            one_shot_calls += 1;
        }

        fn fire_repeat(_: ?*anyopaque) callconv(.c) void {
            repeat_calls += 1;
            // Arm a timer the walk has already passed.
            arm(&one_shot, .from_us(0), false);
        }
    };
    const gpa = std.testing.allocator;
    defer deinit(gpa);
    Timers.one_shot = std.mem.zeroes(c.ets_timer);
    Timers.repeat = std.mem.zeroes(c.ets_timer);
    Timers.one_shot_calls = 0;
    Timers.repeat_calls = 0;
    // Registration prepends: the list order is one_shot, then repeat.
    try setfn(gpa, &Timers.repeat, Timers.fire_repeat, null);
    try setfn(gpa, &Timers.one_shot, Timers.fire_one_shot, null);
    TestScheduler.now = 0;
    // Due at the first scan; after it the repeat is due again one period later.
    arm(&Timers.repeat, .from_us(1), true);
    TestScheduler.now = 5;

    // An ISR posts reloads during both deadline collections.
    var scheduler: TestScheduler = .{ .continuous_reloads = true };
    run_scan(TestScheduler.clock, &scheduler, 1000);
    try std.testing.expectEqual(1, Timers.repeat_calls);
    try std.testing.expectEqual(0, Timers.one_shot_calls);
    try std.testing.expectEqual(0, scheduler.sleeps);

    // The rescan keeps the generation: the one-shot runs before the
    // overdue repeat can run a second time, although it is due again.
    TestScheduler.now = 6;
    run_scan(TestScheduler.clock, &scheduler, 1000);
    try std.testing.expectEqual(1, Timers.one_shot_calls);
    try std.testing.expectEqual(1, Timers.repeat_calls);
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
    arm(&later_key, .from_us(0), false);
    try setfn(gpa, &exit_key, Callbacks.request_exit, null);
    arm(&exit_key, .from_us(0), false);
    var scheduler: TestScheduler = .{};
    TestScheduler.now = 0;

    run_scan(TestScheduler.clock, &scheduler, 1_000_000 / TestScheduler.tick_us);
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
    test_reload = true;
    defer test_reload = false;
    defer rtos.TestScheduler.switch_pending = false;

    const outer = enter_critical_section();
    defer outer.leave();
    arm(&key, .from_us(10), false);
    try std.testing.expectEqual(&caller, rtos.get_current_task());
    try std.testing.expectEqual(.ready, worker.state);
    try std.testing.expect(rtos.TestScheduler.switch_pending);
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
    for ([_]*c.ets_timer{ &last, &callbacks.next, &callbacks.first }) |key|
        arm(key, .from_us(0), false);
    TestScheduler.now = 0;
    var scheduler: TestScheduler = .{};
    run_scan(TestScheduler.clock, &scheduler, 1000);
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

pub fn join_for_pair_retirement(cutoff: Cutoff) void {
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
                if (exited) fatal.panic("common release cutoff expired");
                if (@import("../radio.zig").bench_fault == .join and injected_expiry)
                    root.esp_coex_fault_reached = true;
                fatal.panic(fatal.join_timeout);
            }
            if (exited) return;
        }
        rtos.sleep(.from_ticks(1));
    }
}

pub fn reclaim_retired_pair(gpa: Allocator, cutoff: Cutoff) void {
    if (host_test) {
        mutex.lock();
    } else coex_clock.lock_for_release(&mutex, cutoff, "common release timer lock timed out");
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
    }
    cursor = null;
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
    run_scan(TestScheduler.clock, &scheduler, 1000);
    run_scan(TestScheduler.clock, &scheduler, 1000);
    try std.testing.expectEqual(1, Fixture.calls);
    try std.testing.expect(find(&second).?.deadline != null);
}
