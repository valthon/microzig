//! Exercise scheduler races with the periodic tick and a separate software IRQ.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const rtos = hal.rtos;
const irq = microzig.cpu.interrupt;
const tick_hz = @import("rtos_test_options").tick_hz;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log, .log_level = .info });
pub const microzig_options: microzig.Options = .{
    .interrupts = .{
        .interrupt1 = .{ .c = wake_interrupt },
        .interrupt31 = rtos.interrupt_handler,
    },
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 4096 } },
    .hal = .{ .rtos = .{ .tick_freq = .from_hz(tick_hz), .preempt_same_priority_tasks_on_tick = true } },
};

comptime {
    _ = microzig.export_startup();
}

const Semaphore = rtos.Semaphore;
const Signal = rtos.Signal(u8);
const Queue = rtos.Queue(u8);
const software: hal.system.CPU_Interrupt = .cpu_interrupt_1;
const high: rtos.Priority = @fromBackingInt(3);
const medium: rtos.Priority = @fromBackingInt(2);
const iterations = 32;

// System Timer features: C3 TRM §10.2, C6 TRM §13.2, H2 TRM §12.2.
const counter: hal.systimer.Unit = .unit0;
const systimer_hz = hal.systimer.ticks_per_us() * 1_000_000;
const period = (systimer_hz + tick_hz / 2) / tick_hz;

const Wake = union(enum) {
    semaphore: *Semaphore,
    signal: *Signal,
    queue: *Queue,
    sleeper: struct { task: *rtos.Task, woke_early: *bool },
    join: struct { joiner: *rtos.Task, finish: *Semaphore, ready_before_exit: *bool },
};

var pending: ?Wake = null;
var memory: [16 * 1024]u8 align(16) = undefined;

fn wake_interrupt(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    software.set_pending(false);
    irq.clear_pending(.interrupt1);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const action = pending orelse return;
    pending = null;

    var hptw = false;
    switch (action) {
        .semaphore => |sem| {
            sem.give_from_isr(&hptw);
            sem.give_from_isr(&hptw);
        },
        .signal => |signal| signal.put_from_isr(42, &hptw),
        .queue => |queue| _ = queue.put_from_isr(&.{ 11, 22 }, &hptw),
        .sleeper => |sleep| {
            const was_sleeping = sleep.task.state == .sleep_queue_0 or sleep.task.state == .sleep_queue_1;
            rtos.make_ready(sleep.task, &hptw);
            sleep.woke_early.* = was_sleeping and sleep.task.state == .ready and sleep.task.wait == .none;
        },
        .join => |join| {
            const was_waiting = join.joiner.wait == .join;
            rtos.make_ready(join.joiner, &hptw);
            join.ready_before_exit.* = was_waiting and join.joiner.state == .ready and join.joiner.wait == .none;
            join.finish.give_from_isr(&hptw);
        },
    }
    if (hptw) rtos.yield_from_isr();
}

fn send_interrupt(action: Wake) !void {
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        pending = action;
        software.set_pending(true);
    }

    const start = counter.read();
    while (counter.read() -% start < 4 * period) {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (pending == null) return;
    }

    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    pending = null;
    software.set_pending(false);
    return error.WakeInterruptMissing;
}

fn fail(comptime name: []const u8) noreturn {
    // Stop dispatch and keep the scenario's stack and arena live. Leave
    // USB service available until the failure report has drained.
    microzig.interrupt.disable_interrupts();
    irq.disable(.interrupt31);
    irq.disable(.interrupt1);
    microzig.interrupt.enable_interrupts();
    std.log.info("SELFTEST rtos {s}: FAIL", .{name});
    std.log.info("SELFTEST rtos: DONE fail=1", .{});
    const deadline = hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(150));
    hal.usb_serial_jtag.logger.flush(deadline) catch {};
    microzig.interrupt.disable_interrupts();
    while (true) asm volatile ("wfi");
}

fn expect(comptime name: []const u8, ok: bool) void {
    if (!ok) fail(name);
}

fn require(comptime name: []const u8, result: anytype) @typeInfo(@TypeOf(result)).error_union.payload {
    return result catch fail(name);
}

fn wait_until_ready(task: *rtos.Task) !void {
    // Call with a priority above the waiter so tick expiry cannot dispatch it.
    const start = counter.read();
    while (counter.read() -% start < 10 * period) {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (task.state == .ready) return;
    }
    return error.TickExpiryMissing;
}

fn take(sem: *Semaphore, ticks: u32) void {
    sem.take_with_timeout(.{ .after = .from_ticks(ticks) }) catch |err| switch (err) {
        error.Timeout => return,
    };
}

fn semaphore_tick_then_isr(comptime name: []const u8, gpa: std.mem.Allocator) void {
    var sem: Semaphore = .init(0, 2);
    {
        const first = require(name, rtos.spawn(gpa, take, .{ &sem, 4 }, .{ .priority = high }));
        defer rtos.wait_and_free(gpa, first);
        const second = require(name, rtos.spawn(gpa, take, .{ &sem, 16 }, .{ .priority = medium }));
        defer rtos.wait_and_free(gpa, second);
        const main_task = rtos.get_current_task();
        rtos.change_priority(main_task, .highest);
        defer rtos.change_priority(main_task, .lowest);

        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            expect(name, first.wait == .queue and second.wait == .queue);
        }
        require(name, wait_until_ready(first));
        require(name, send_interrupt(.{ .semaphore = &sem }));
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        expect(name, first.wait == .none and second.state == .ready and
            second.wait == .none and sem.wait_queue.list.first == null);
    }
    // Only the second waiter can consume one of the two late gives.
    require(name, sem.take_with_timeout(.non_blocking));
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    expect(name, sem.current_value == 0);
}

fn receive_signal(signal: *Signal, result: *?u8) void {
    result.* = signal.wait_with_timeout(.{ .after = .from_ticks(4) }) catch null;
}

fn signal_tick_then_isr(comptime name: []const u8, gpa: std.mem.Allocator) void {
    var signal: Signal = .{};
    var value: ?u8 = null;
    {
        const receiver = require(name, rtos.spawn(gpa, receive_signal, .{ &signal, &value }, .{ .priority = high }));
        defer rtos.wait_and_free(gpa, receiver);

        const main_task = rtos.get_current_task();
        rtos.change_priority(main_task, .highest);
        defer rtos.change_priority(main_task, .lowest);
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            expect(name, signal.awaiter == receiver and receiver.wait == .signal);
        }
        require(name, wait_until_ready(receiver));
        require(name, send_interrupt(.{ .signal = &signal }));
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        expect(name, signal.awaiter == null and receiver.wait == .none);
    }
    expect(name, value == null);
    expect(name, require(name, signal.wait_with_timeout(.non_blocking)) == 42);

    // A subsequent timed wait can return before the next IRQ.
    expect(name, (signal.wait_with_timeout(.{ .after = .from_ticks(1) }) catch null) == null);
    require(name, send_interrupt(.{ .signal = &signal }));
    expect(name, require(name, signal.wait_with_timeout(.non_blocking)) == 42);
}

const batch_timeout_ticks = 12;

fn receive_item(queue: *Queue, result: *?u8) void {
    result.* = queue.get_one(.{ .after = .from_ticks(batch_timeout_ticks) }) catch null;
}

fn batch_queue(comptime name: []const u8, gpa: std.mem.Allocator) void {
    var buffer: [2]u8 = undefined;
    var queue: Queue = .init(&buffer);
    var a: ?u8 = null;
    var b: ?u8 = null;
    const started = counter.read();
    {
        const first = require(name, rtos.spawn(gpa, receive_item, .{ &queue, &a }, .{ .priority = high }));
        defer rtos.wait_and_free(gpa, first);
        const second = require(name, rtos.spawn(gpa, receive_item, .{ &queue, &b }, .{ .priority = medium }));
        defer rtos.wait_and_free(gpa, second);
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            expect(name, first.wait == .queue and second.wait == .queue);
        }
        require(name, send_interrupt(.{ .queue = &queue }));
        // Check before joining either task. Allow only half the timeout,
        // leaving room for both tick phase and an already-pending tick.
        while (true) {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (counter.read() -% started >= (batch_timeout_ticks / 2) * period) fail(name);
            if (first.state == .exited and second.state == .exited) {
                expect(name, first.wait == .none and second.wait == .none and
                    queue.type_erased.getters.list.first == null and a == 11 and b == 22);
                return;
            }
        }
    }
}

fn join_target(gpa: std.mem.Allocator, target: *rtos.Task, joined: *bool) void {
    rtos.wait_and_free(gpa, target);
    joined.* = true;
}

fn join_ready_at_exit(comptime name: []const u8, gpa: std.mem.Allocator) void {
    var finish: Semaphore = .init(0, 1);
    var joined = false;
    const target = require(name, rtos.spawn(gpa, take, .{ &finish, 12 }, .{ .priority = high }));
    const joiner = require(name, rtos.spawn(gpa, join_target, .{ gpa, target, &joined }, .{ .priority = medium }));
    defer rtos.wait_and_free(gpa, joiner);
    var ready_before_exit = false;
    require(name, send_interrupt(.{ .join = .{
        .joiner = joiner,
        .finish = &finish,
        .ready_before_exit = &ready_before_exit,
    } }));
    rtos.join(joiner);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    expect(name, ready_before_exit and joined and finish.current_value == 0);
}

fn hold_join_claim(gpa: std.mem.Allocator, target: *rtos.Task, release: *Semaphore, reaped: *bool) void {
    rtos.join(target);
    release.take();
    rtos.free_exited_task(gpa, target);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    reaped.* = rtos.get_current_task().claims_held == 0;
}

fn join_claim_lifetime(comptime name: []const u8, gpa: std.mem.Allocator) void {
    var finish: Semaphore = .init(0, 1);
    var release: Semaphore = .init(0, 1);
    var reaped = false;
    const target = require(name, rtos.spawn(gpa, take, .{ &finish, 12 }, .{ .priority = high }));
    const joiner = require(name, rtos.spawn(gpa, hold_join_claim, .{ gpa, target, &release, &reaped }, .{ .priority = medium }));
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        expect(name, joiner.wait == .join and target.joiner == joiner and joiner.claims_held == 1);
    }
    finish.give();
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        expect(name, target.state == .exited and target.joiner == joiner and
            joiner.wait == .queue and joiner.claims_held == 1 and finish.current_value == 0);
    }
    release.give();
    rtos.wait_and_free(gpa, joiner);
    expect(name, reaped);
}

fn detach_registrations(comptime name: []const u8, gpa: std.mem.Allocator) void {
    var sem: Semaphore = .init(0, 2);
    const taker = require(name, rtos.spawn(gpa, take, .{ &sem, 16 }, .{ .priority = high }));
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        expect(name, taker.wait == .queue and sem.wait_queue.list.first != null);
        rtos.detach_task(taker);
        expect(name, taker.state == .exited and taker.wait == .none and
            sem.wait_queue.list.first == null);
    }
    rtos.free_exited_task(gpa, taker);
    require(name, send_interrupt(.{ .semaphore = &sem }));
    require(name, sem.take_with_timeout(.non_blocking));
    require(name, sem.take_with_timeout(.non_blocking));

    var signal: Signal = .{};
    var value: ?u8 = null;
    const receiver = require(name, rtos.spawn(gpa, receive_signal, .{ &signal, &value }, .{ .priority = high }));
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        expect(name, receiver.wait == .signal and signal.awaiter == receiver);
        rtos.detach_task(receiver);
        expect(name, receiver.state == .exited and receiver.wait == .none and signal.awaiter == null);
    }
    rtos.free_exited_task(gpa, receiver);
    require(name, send_interrupt(.{ .signal = &signal }));
    expect(name, require(name, signal.wait_with_timeout(.non_blocking)) == 42);

    var mutex: rtos.Mutex = .{};
    var timed_out = false;
    mutex.lock();
    defer mutex.unlock();
    const waiter = require(name, rtos.spawn(gpa, time_out_mutex, .{ &mutex, &timed_out }, .{ .priority = high }));
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        expect(name, waiter.wait == .queue and rtos.get_current_task().priority == high);
        rtos.detach_task(waiter);
        expect(name, waiter.state == .exited and waiter.wait == .none and
            mutex.state.wait_queue.list.first == null and !timed_out and
            rtos.get_current_task().priority == .lowest);
    }
    rtos.free_exited_task(gpa, waiter);
}

const SleepRace = struct {
    first: enum { none, sleeper, peer } = .none,
    elapsed: u52 = 0,
    peer_ran: bool = false,

    fn sleeper(race: *SleepRace) void {
        const start = counter.read();
        rtos.sleep(.from_ticks(12));
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        race.elapsed = counter.read() -% start;
        if (race.first == .none) race.first = .sleeper;
    }

    fn peer(race: *SleepRace) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        race.peer_ran = true;
        if (race.first == .none) race.first = .peer;
    }
};

fn premature_wake_and_priority(comptime name: []const u8, gpa: std.mem.Allocator) void {
    const peer_priority: rtos.Priority = @fromBackingInt(4);
    const main_priority: rtos.Priority = @fromBackingInt(5);
    const raised_priority: rtos.Priority = @fromBackingInt(6);
    var race: SleepRace = .{};
    const sleeper = require(name, rtos.spawn(gpa, SleepRace.sleeper, .{&race}, .{ .priority = high }));
    defer rtos.wait_and_free(gpa, sleeper);
    var woke_early = false;
    require(name, send_interrupt(.{ .sleeper = .{ .task = sleeper, .woke_early = &woke_early } }));

    const repark_start = counter.read();
    while (true) {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        expect(name, woke_early and race.first == .none);
        if (sleeper.state == .sleep_queue_0 or sleeper.state == .sleep_queue_1) break;
        if (counter.read() -% repark_start >= 2 * period) fail(name);
    }

    const main_task = rtos.get_current_task();
    rtos.change_priority(main_task, main_priority);
    const peer = require(name, rtos.spawn(gpa, SleepRace.peer, .{&race}, .{ .priority = peer_priority }));
    defer rtos.wait_and_free(gpa, peer);
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        expect(name, woke_early and race.first == .none and peer.state == .ready);
        expect(name, sleeper.state == .sleep_queue_0 or sleeper.state == .sleep_queue_1);
        rtos.change_priority(sleeper, medium);
        expect(name, sleeper.priority == medium);
        rtos.change_priority(sleeper, raised_priority);
        expect(name, sleeper.priority == raised_priority);
    }

    // The peer is ready and main never yields. Only tick dispatch can run
    // the sleeper now, and it must run before the lower-priority peer.
    const start = counter.read();
    while (true) {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (race.first != .none) {
            expect(name, race.first == .sleeper and !race.peer_ran and
                sleeper.state == .exited and sleeper.priority == raised_priority and
                race.elapsed >= 11 * period);
            break;
        }
        if (counter.read() -% start >= 16 * period) fail(name);
    }

    rtos.change_priority(main_task, .lowest);
    rtos.join(peer);
    expect(name, race.peer_ran);
}

fn time_out_mutex(mutex: *rtos.Mutex, timed_out: *bool) void {
    mutex.lock_with_timeout(.{ .after = .from_ticks(4) }) catch {
        timed_out.* = true;
        return;
    };
    mutex.unlock();
}

fn inheritance_timeout(comptime name: []const u8, gpa: std.mem.Allocator) void {
    for ([_]bool{ false, true }) |nested| {
        var first: rtos.Mutex = .{};
        var second: rtos.Mutex = .{};
        var timed_out = false;
        const owner = rtos.get_current_task();
        first.lock();
        defer first.unlock();

        if (nested) second.lock();
        defer if (nested) second.unlock();

        const waiter = require(name, rtos.spawn(gpa, time_out_mutex, .{ &first, &timed_out }, .{ .priority = high }));
        defer rtos.wait_and_free(gpa, waiter);
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            expect(name, owner.priority == high and waiter.wait == .queue);
        }
        rtos.join(waiter);
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        expect(name, timed_out and waiter.wait == .none and first.state.wait_queue.list.first == null and
            owner.priority == .lowest);
    }
    expect(name, rtos.get_current_task().priority == .lowest);
}

fn take_and_record(sem: *Semaphore, ran: *bool) void {
    sem.take();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    ran.* = true;
}

fn deferred_dispatch_and_ticks(comptime name: []const u8, gpa: std.mem.Allocator) void {
    var sem: Semaphore = .init(0, 1);
    var ran = false;
    const waiter = require(name, rtos.spawn(gpa, take_and_record, .{ &sem, &ran }, .{ .priority = high }));
    const before = blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        expect(name, waiter.wait == .queue);
        const ticks = rtos.now_ticks();
        sem.give();
        const start = counter.read();
        while (counter.read() -% start < 4 * period) {}
        expect(name, !ran and waiter.state == .ready and rtos.now_ticks() == ticks);
        break :blk ticks;
    };

    const start = counter.read();
    while (counter.read() -% start < 4 * period) {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (ran and rtos.now_ticks() - before >= 4) break;
    } else fail(name);
    rtos.wait_and_free(gpa, waiter);
}

fn timing(comptime name: []const u8) void {
    // Work in counter ticks. The error allowance is half a counter tick
    // per RTOS tick, rounded up so the bound remains an integer.
    const tick_bound = (systimer_hz + tick_hz - 1) / tick_hz;
    const before = counter.read();
    rtos.sleep(.from_ms(1000));
    const floor_elapsed = counter.read() -% before;
    const floor_error = (tick_hz + 1) / 2;
    expect(name, floor_elapsed > systimer_hz - 2 * tick_bound - floor_error and floor_elapsed <= systimer_hz + floor_error);

    const padded_before = counter.read();
    rtos.sleep(.from_ms_at_least(1000));
    const padded_elapsed = counter.read() -% padded_before;
    const padded_error = (tick_hz + 2) / 2;
    expect(name, padded_elapsed >= systimer_hz - padded_error and padded_elapsed <= systimer_hz + 2 * tick_bound + padded_error);
}

fn run_repeated(comptime name: []const u8, comptime check: anytype) void {
    for (0..iterations) |i| {
        var arena: std.heap.FixedBufferAllocator = .init(&memory);
        // Vary the test's start phase relative to the free-running tick.
        hal.time.sleep_us(@intCast(i * 37));
        check(name, arena.allocator());
    }
    std.log.info("SELFTEST rtos {s}: PASS", .{name});
}

pub fn main() void {
    hal.time.sleep_ms(1500); // Let the host reopen USB after loading the image.
    rtos.init();
    software.set_pending(false);
    irq.map(software.source(), .interrupt1);
    irq.set_priority(.interrupt1, .highest);
    irq.set_type(.interrupt1, .edge);
    irq.clear_pending(.interrupt1);
    irq.enable(.interrupt1);

    run_repeated("semaphore_timeout_isr", semaphore_tick_then_isr);
    run_repeated("signal_timeout_isr", signal_tick_then_isr);
    run_repeated("queue_batch", batch_queue);
    run_repeated("join_exit", join_ready_at_exit);
    run_repeated("join_claim_lifetime", join_claim_lifetime);
    run_repeated("detach_registrations", detach_registrations);
    run_repeated("sleep_wake_priority", premature_wake_and_priority);
    run_repeated("inheritance_timeout", inheritance_timeout);
    run_repeated("deferred_dispatch_and_ticks", deferred_dispatch_and_ticks);
    const timing_name = if (tick_hz == 3000) "timing_3khz" else "timing_1khz";
    timing(timing_name);
    std.log.info("SELFTEST rtos {s}: PASS", .{timing_name});
    std.log.info("SELFTEST rtos: DONE fail=0", .{});
    while (true) rtos.sleep(.from_ms(1000));
}
