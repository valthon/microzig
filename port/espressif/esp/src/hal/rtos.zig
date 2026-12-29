const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.rtos);

const microzig = @import("microzig");
const host_test = @import("radio/callback_context.zig").host_test;
const host_scheduler = host_test or @hasDecl(microzig, "rtos_host_probe");
const rtos_options = microzig.options.hal.rtos;
const radios = microzig.options.hal.radio.radios;
const coex_enabled = if (s31_fp) false else radios.coexistence();
/// `hal.radio.fail_stop_on_allocation_failure`. A CLIC chip's radio options
/// have no such field.
pub const radio_fail_stop = blk: {
    const radio_options = microzig.options.hal.radio;
    // A host test root can give the options as a namespace.
    const present = if (@TypeOf(radio_options) == type)
        @hasDecl(radio_options, "fail_stop_on_allocation_failure")
    else
        @hasField(@TypeOf(radio_options), "fail_stop_on_allocation_failure");
    break :blk present and radio_options.fail_stop_on_allocation_failure;
};

const system = if (s31_fp) @import("system/esp32_s31.zig") else @import("system.zig");
const systimer = @import("systimer.zig");
const guard_enabled = @import("systimer_guard_config.zig").enabled;
const guard = @import("systimer_guard.zig");

const s31_fp = @hasDecl(microzig, "config") and !host_scheduler and @import("compatibility.zig").chip == .esp32_s31;

inline fn require_core0() void {
    if (@inComptime()) return;
    if (comptime s31_fp) {
        if (@import("system/esp32_s31.zig").core_id() != 0)
            @import("system/esp32_s31.zig").multicore.secondary_fault(.rtos_wrong_core);
        // Keep scheduler loads as well as stores behind the ownership branch.
        asm volatile ("" ::: .{ .memory = true });
    }
}

const fp_context = @import("rtos_fp_s31.zig");

fn wrong_core_interrupt() callconv(.c) noreturn {
    @import("system/esp32_s31.zig").multicore.secondary_fault(.rtos_wrong_core);
}

// How it works?
//
// For task to task context switches, only required registers are
// saved through the use of inline assembly clobbers. If a higher priority task
// becomes ready during the handling of an interrupt, a task switch is forced
// by saving the entire state of the task on the stack. What is interesting is
// that the two context switches are compatible. Voluntary yield can resume a
// task that was interrupted by force and vice versa. Because of the forced
// yield, tasks are required to have a minimum stack size available at all
// times.
//
// `hptw` stands for "high priority task woken".

// TODO: reimplement TypeErasedQueue to store item_len
// TODO: low power mode where tick interrupt is only triggered when necessary
// TODO: investigate tick interrupt assembly and improve generated code
// TODO: stack overflow detection
// TODO: implement std.Io
// TODO: use @stackUpperBound when implemented
// TODO: support SMP for other esp32 chips with multicore (far future)

const task_prepare = @import("radio/task_prepare.zig");
const STACK_ALIGN = task_prepare.STACK_ALIGN;
const EXTRA_STACK_SIZE = task_prepare.EXTRA_STACK_SIZE;

// Match the ESP CPU interrupt barriers while keeping the scheduler independent of
// the out-of-line core helpers. MSTATUS.MIE is bit 3.
const CriticalSection = struct {
    enable_on_leave: bool,

    pub inline fn leave(cs: CriticalSection) void {
        if (comptime s31_fp) require_core0();
        if (!cs.enable_on_leave) return;
        asm volatile (
            \\fence
            \\csrsi mstatus, 8
            ::: .{ .memory = true });
    }
};

pub inline fn enter_critical_section() if (host_scheduler) @TypeOf(microzig.interrupt.enter_critical_section()) else CriticalSection {
    if (comptime s31_fp) require_core0();
    if (host_scheduler) return microzig.interrupt.enter_critical_section();
    const previous = asm volatile (
        \\csrrci %[previous], mstatus, 8
        \\fence
        : [previous] "=r" (-> u32),
        :
        : .{ .memory = true });
    return .{ .enable_on_leave = previous & 8 != 0 };
}

inline fn set_dispatch_pending(pending: bool) void {
    if (comptime s31_fp) require_core0();
    if (host_scheduler) {
        rtos_options.cpu_interrupt.set_pending(pending);
    } else {
        @call(.always_inline, system.CPU_Interrupt.set_pending, .{ rtos_options.cpu_interrupt, pending });
    }
}

const paired_radio = @import("radio/radios.zig").ieee802154_coex_selected;

noinline fn fail(comptime message: []const u8) noreturn {
    @branchHint(.cold);
    if (comptime paired_radio) @import("radio/fatal.zig").stop(message);
    @panic(message);
}

pub const TickFrequency = enum(u32) {
    _,

    pub fn from_hz(v: u32) linksection(".ram_text") TickFrequency {
        if (comptime s31_fp) require_core0();
        if (v == 0 or v >= 100_000) fail("RTOS tick frequency must be between 1 and 99999 Hz");
        return @fromBackingInt(v);
    }

    pub fn from_khz(v: u32) linksection(".ram_text") TickFrequency {
        if (comptime s31_fp) require_core0();
        return .from_hz(v *| 1_000);
    }
};

pub const Options = struct {
    enable: bool = false,

    /// How many bits to be used for priority. Highly recommended to be kept
    /// less than or equal to 5 to benefit from the use of buckets for the
    /// ready task queue.
    priority_bits: u5 = 3,

    interrupt: microzig.cpu.Interrupt = .interrupt31,
    tick_freq: TickFrequency = .from_khz(1),
    systimer_alarm: systimer.Alarm = .alarm0,
    cpu_interrupt: system.CPU_Interrupt = if (s31_fp) .cpu_interrupt_2 else .cpu_interrupt_0,

    preempt_same_priority_tasks_on_tick: bool = false,

    paint_stack_byte: ?u8 = null,

    /// Disable the use of buckets (one linked list per priority) for the ready
    /// queue. Buckets use a maximum of 260 bytes, but offer a massive speedup.
    /// Buckets are disabled automatically if there are more than 32 priorities
    /// (the priority enum has a tag type bigger than u5).
    ready_queue_force_no_buckets: bool = false,
};

const portable_phy = if (host_test) @hasDecl(microzig, "portable_phy_test") and microzig.portable_phy_test else @hasDecl(microzig, "hal") and @hasDecl(microzig.hal, "Portable") and microzig.hal.Portable;
const cache_off = @import("rtos_cache_off.zig").cache_off;

pub const Priority = enum(@Int(.unsigned, if (portable_phy) @as(u6, rtos_options.priority_bits) + 1 else rtos_options.priority_bits)) {
    idle = 0,
    lowest = 1,
    _,

    pub const highest: @This() = @fromBackingInt(std.math.maxInt(if (portable_phy)
        @Int(.unsigned, rtos_options.priority_bits)
    else
        @typeInfo(@This()).@"enum".tag_type));
};

const ready_queue_use_buckets = !rtos_options.ready_queue_force_no_buckets and @bitSizeOf(@typeInfo(Priority).@"enum".tag_type) <= 5;

var main_task: Task = .{
    .name = "main",
    .context = undefined,
    .priority = .lowest,
    .stack = &.{},
};
var idle_stack: [STACK_ALIGN.forward(EXTRA_STACK_SIZE)]u8 align(STACK_ALIGN.toByteUnits()) = undefined;
const idle_name: [4]u8 linksection(".dram1.rtos") = "idle".*;
var idle_task: Task = .{
    .name = &idle_name,
    .context = .{
        .pc = if (host_test) null else &idle,
        .sp = idle_stack[idle_stack.len..].ptr,
        .fp = null,
    },
    .priority = .idle,
    .stack = &idle_stack,
};

var rtos_state: RTOS_State = undefined;
var initialized: bool = false;
pub const RTOS_State = struct {
    ready_queue: ReadyPriorityQueue = .{},
    sleep_queues: [2]DoublyLinkedList = @splat(.{}),

    current_sleep_queue: *DoublyLinkedList,
    overflow_sleep_queue: *DoublyLinkedList,

    /// The task in .running state. Safe to access outside of critical section
    /// as it is always the same for the currently executing task.
    current_task: *Task,

    current_ticks: u32 = 0,
    overflow_count: u32 = 0,
    last_tick_target: u52 = 0,
    last_watchdog_move: if (guard_enabled) u32 else void = if (guard_enabled) 0 else {},

    just_switched_tasks_cooperatively: bool = false,

    /// Remove another task inside a critical section.
    pub fn detach_task(state: *RTOS_State, task: *Task) void {
        if (comptime s31_fp) require_core0();
        require_task_context();
        assert_in_cs();
        if (task.state == .reaped or task == state.current_task or
            (task.joiner != null and task.joiner != state.current_task))
        {
            @panic("detach_task: the task is reaped, running or joined by another task");
        }
        require_unowned_task(task);
        if (task.state == .exited) return;

        clear_wait(task);
        switch (task.state) {
            .ready => state.ready_queue.remove(task),
            .sleep_queue_0 => state.sleep_queues[0].remove(&task.node),
            .sleep_queue_1 => state.sleep_queues[1].remove(&task.node),
            .suspended, .none => {},
            .running, .exited, .reaped => unreachable,
        }
        task.state = .exited;
    }
};

// System Timer features: ESP32-C3 TRM §10.2, ESP32-C6 TRM §13.2,
// ESP32-H2 TRM §12.2. Round in counter ticks, not microseconds.
const tick_counter: systimer.Unit = .unit1;
const systimer_hz = systimer.ticks_per_us() * 1_000_000;
const alarm_period = rounded_alarm_period(Duration.tick_hz);
const systimer_ticks_per_day: u64 = @as(u64, systimer_hz) * 86_400;
const timeline_refresh_ticks = refresh_interval(alarm_period);

fn rounded_alarm_period(tick_hz: u32) u26 {
    return @intCast((systimer_hz + tick_hz / 2) / tick_hz);
}

fn refresh_interval(period: u26) u64 {
    return @as(u64, 1) << std.math.log2_int(u64, systimer_ticks_per_day / period);
}

/// Starts the RTOS and reserves its configured software interrupt. HAL startup
/// calls this automatically when enabled. Applications may also call it explicitly.
pub fn init() void {
    if (comptime s31_fp) require_task_context();
    comptime {
        if (s31_fp and microzig.options.hal.multicore.enable) {
            if (rtos_options.cpu_interrupt == .cpu_interrupt_0 or rtos_options.cpu_interrupt == .cpu_interrupt_1)
                @compileError("multicore reserves FROM_CPU_0 and FROM_CPU_1 for doorbells");
            if (rtos_options.interrupt == .interrupt30)
                @compileError("multicore reserves interrupt30 for doorbells");
        }
        if (@import("usb_serial_jtag.zig").interrupt_slot != null and
            microzig.options.hal.usb_serial_jtag_log_pend == rtos_options.cpu_interrupt)
            @compileError("usb_serial_jtag_log_pend conflicts with the scheduler software interrupt");
        if (!microzig.options.cpu.interrupt_stack.enable)
            @compileError("rtos requires the interrupt stack cpu option to be enabled");
        microzig.cpu.interrupt.expect_handler(rtos_options.interrupt, interrupt_handler);
    }

    const cs = enter_critical_section();
    defer cs.leave();

    if (comptime s31_fp) fp_context.enter_thread();
    init_scheduler(&main_task);
    if (rtos_options.paint_stack_byte) |paint_byte| {
        @memset(&idle_stack, paint_byte);
    }

    var _hptw = false;
    make_ready(&idle_task, &_hptw);

    // ESP-IDF v6.1.1 freertos/port_systick.c:vSystimerSetup starts the
    // periodic alarm on its own zero-based counter. Unit 0 serves hal.time.
    microzig.cpu.interrupt.disable(rtos_options.interrupt);
    set_dispatch_pending(false);
    const alarm = rtos_options.systimer_alarm;
    alarm.set_interrupt_enabled(false);
    alarm.set_enabled(false);
    tick_counter.apply(.disabled);
    tick_counter.write(0);
    alarm.set_unit(tick_counter);
    alarm.set_mode(.target);
    if (comptime guard_enabled) {
        systimer.Unit.unit0.apply(.enabled);
        tick_counter.apply(.enabled);
        rtos_state.last_tick_target = guard.start();
        alarm.set_target(rtos_state.last_tick_target +% alarm_period);
        microzig.cpu.interrupt.map(guard.source, rtos_options.interrupt);
    } else {
        alarm.set_target(0);
        alarm.set_period(alarm_period);
        alarm.set_mode(.period);
    }
    alarm.clear_interrupt();
    alarm.set_enabled(true);
    alarm.set_interrupt_enabled(true);
    if (comptime !guard_enabled) tick_counter.apply(.enabled);

    microzig.cpu.interrupt.map(rtos_options.cpu_interrupt.source(), rtos_options.interrupt);
    microzig.cpu.interrupt.map(rtos_options.systimer_alarm.interrupt_source(), rtos_options.interrupt);

    microzig.cpu.interrupt.set_type(rtos_options.interrupt, .level);
    microzig.cpu.interrupt.set_priority(rtos_options.interrupt, microzig.cpu.interrupt.dispatch_priority);
    initialized = true;
    microzig.cpu.interrupt.enable(rtos_options.interrupt);
}

/// Also covers applications that start the scheduler explicitly with init().
pub fn is_initialized() linksection(".ram_text") bool {
    if (comptime s31_fp) require_core0();
    return initialized;
}

fn init_scheduler(caller: *Task) void {
    assert_in_cs();
    caller.state = .running;
    rtos_state = .{
        .current_task = caller,
        .current_sleep_queue = &rtos_state.sleep_queues[0],
        .overflow_sleep_queue = &rtos_state.sleep_queues[1],
    };
}

/// Host tests drive the real ready and sleep queues without switching stacks.
pub const TestScheduler = struct {
    const SwitchHook = struct {
        context: *anyopaque,
        run: *const fn (*anyopaque, YieldAction) void,
    };
    pub var on_switch: ?SwitchHook = null;
    var counter: u52 = 0;
    pub var switch_pending = false;

    fn switch_tasks(action: YieldAction) void {
        const hook = on_switch orelse @panic("host RTOS cannot switch stacks");
        const caller, _ = yield_inner(action);
        hook.run(hook.context, action);
        assert(get_current_task() == caller);
    }

    const InterruptScope = struct {
        previous: bool,

        pub fn leave(self: InterruptScope) void {
            if (comptime s31_fp) require_core0();
            microzig.radio_test.in_isr = self.previous;
        }
    };

    pub fn enter_isr() InterruptScope {
        if (comptime s31_fp) require_core0();
        comptime assert(host_test);
        const previous = microzig.radio_test.in_isr;
        microzig.radio_test.in_isr = true;
        return .{ .previous = previous };
    }

    pub fn timer_ticks() u52 {
        if (comptime s31_fp) require_core0();
        comptime assert(host_test);
        return counter;
    }

    pub fn tick() void {
        if (comptime s31_fp) require_core0();
        tick_at(rtos_state.last_tick_target +% alarm_period);
    }

    pub fn advance(ticks: u52) void {
        if (comptime s31_fp) require_core0();
        tick_at(rtos_state.last_tick_target +% (ticks *% alarm_period));
    }

    fn tick_at(sample: u52) void {
        const isr = enter_isr();
        defer isr.leave();
        counter = sample;
        _ = service_tick_alarm();
    }

    pub fn swap_initialized(value: bool) bool {
        if (comptime s31_fp) require_core0();
        comptime assert(host_test);
        const previous = initialized;
        initialized = value;
        return previous;
    }

    pub fn init(caller: *Task) void {
        if (comptime s31_fp) require_core0();
        comptime assert(host_test);
        counter = 0;
        switch_pending = false;
        init_scheduler(caller);
    }

    pub fn park(queue: *PriorityWaitQueue, waiter: *PriorityWaitQueue.Waiter) void {
        if (comptime s31_fp) require_core0();
        park_on(queue, waiter, null, .{ .sleep = .from_ticks(1) });
    }

    pub fn park_mutex(mutex: *MutexState, waiter: *PriorityWaitQueue.Waiter, action: YieldAction) void {
        if (comptime s31_fp) require_core0();
        park_on(&mutex.wait_queue, waiter, mutex, action);
    }

    fn park_on(queue: *PriorityWaitQueue, waiter: *PriorityWaitQueue.Waiter, mutex: ?*MutexState, action: YieldAction) void {
        comptime assert(host_test);
        const task = waiter.task;
        assert(task.state == .ready);
        const caller = rtos_state.current_task;

        rtos_state.ready_queue.remove(task);
        caller.state = .ready;
        rtos_state.ready_queue.put(caller);
        rtos_state.current_task = task;
        task.state = .running;

        queue.enqueue(waiter, mutex);
        _ = yield_inner(action);
        assert(rtos_state.current_task == caller);
    }

    pub fn register_waiter(queue: *PriorityWaitQueue, waiter: *PriorityWaitQueue.Waiter) void {
        if (comptime s31_fp) require_core0();
        comptime assert(host_test);
        assert(waiter.task.state == .suspended or waiter.task.state == .sleep_queue_0 or waiter.task.state == .sleep_queue_1);
        queue.enqueue(waiter, null);
    }

    pub fn has_sleepers() bool {
        if (comptime s31_fp) require_core0();
        comptime assert(host_test);
        return rtos_state.sleep_queues[0].first != null or rtos_state.sleep_queues[1].first != null;
    }

    pub fn yield_current(action: YieldAction) void {
        if (comptime s31_fp) require_core0();
        comptime assert(host_test);
        _ = yield_inner(action);
    }
};

// Private task entry: only local MIE and WFI, with no scheduler/MMIO access.
fn idle() linksection(".ram_text") callconv(.naked) void {
    // interrupts are initially disabled in new tasks
    asm volatile (
        \\csrsi mstatus, 8
        \\1:
        \\wfi
        \\j 1b
    );
}

pub fn get_current_task() linksection(".ram_text") *Task {
    if (comptime s31_fp) require_core0();
    return rtos_state.current_task;
}

pub const SpawnOptions = struct {
    name: ?[]const u8 = null,
    stack_size: usize = 4096,
    priority: Priority = .lowest,
};

pub fn spawn(
    gpa: std.mem.Allocator,
    comptime function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
    options: SpawnOptions,
) !*Task {
    const task = try spawn_with(gpa, function, args, options, null);
    return task;
}

/// `spawn` with the return address the allocator receives as `caller`, for
/// the radio adapters that create a task on a blob's behalf.
pub inline fn spawn_at(
    gpa: std.mem.Allocator,
    comptime function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
    options: SpawnOptions,
    caller: usize,
) !*Task {
    return spawn_with(gpa, function, args, options, caller);
}

/// `null` keeps the allocator's own return address, as `spawn` always had.
inline fn spawn_with(
    gpa: std.mem.Allocator,
    comptime function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
    options: SpawnOptions,
    caller: ?usize,
) !*Task {
    if (comptime s31_fp) require_core0();
    require_task_context();
    assert(options.priority != .idle);
    if (comptime portable_phy) require_application_priority(options.priority);
    const task = try task_prepare.prepare_task(gpa, function, args, options, caller);
    if (comptime paired_radio or portable_phy) {
        start_prepared(task);
        return task;
    }

    // Keep publication in the ordinary spawn path.
    const enabled = interrupts_enabled();
    const cs = enter_critical_section();
    defer cs.leave();

    var hptw = false;
    make_ready(task, &hptw);
    reschedule_if_needed(hptw, enabled);

    return task;
}

/// Publish a task previously allocated with task_prepare.
pub fn start_prepared(task: *Task) linksection(".ram_text") void {
    if (comptime s31_fp) require_core0();
    require_task_context();
    assert(task.state == .none and task.priority != .idle);
    if (comptime portable_phy) require_application_priority(task.priority);
    const enabled = interrupts_enabled();
    const cs = enter_critical_section();
    defer cs.leave();

    var hptw = false;
    make_ready(task, &hptw);
    reschedule_if_needed(hptw, enabled);
}

/// Wait for a task to finish and free its memory. The allocator must be the
/// same as the one used for spawning.
pub fn wait_and_free(gpa: std.mem.Allocator, task: *Task) void {
    if (comptime s31_fp) require_core0();
    require_reap_context();
    join(task);
    free_exited_task(gpa, task);
}

/// Wait for a task to finish and claim the right to free it. The caller must
/// keep the handle alive through the join. Only the claimant can reap it.
pub fn join(task: *Task) void {
    if (comptime s31_fp) require_core0();
    require_task_context();
    const cs = enter_critical_section();
    defer cs.leave();

    const caller = get_current_task();
    if (task == caller or task.state == .reaped or (task.joiner != null and task.joiner != caller))
        fail("join: the task is self, reaped or already claimed");
    if (task.joiner == null) {
        caller.claims_held += 1;
        task.joiner = caller;
    }
    while (task.state != .exited) {
        caller.wait = .{ .join = task };
        yield_from_cs(.wait);
    }
}

/// Delete another task, dropping any wake already granted to it.
pub fn detach_task(task: *Task) void {
    if (comptime s31_fp) require_core0();
    require_task_context();
    const enabled = interrupts_enabled();
    const cs = enter_critical_section();
    defer cs.leave();
    const caller = get_current_task();
    const previous_priority = caller.priority;
    rtos_state.detach_task(task);
    reschedule_if_needed(@backingInt(caller.priority) < @backingInt(previous_priority) and higher_priority_ready(), enabled);
}

/// Reap a task from foreground code with interrupts enabled.
pub fn free_exited_task(gpa: std.mem.Allocator, task: *Task) void {
    if (comptime s31_fp) require_core0();
    require_reap_context();
    const memory, const alignment = blk: {
        const cs = enter_critical_section();
        defer cs.leave();
        if (task.state != .exited or (task.joiner != null and task.joiner != get_current_task()))
            fail("free_exited_task: the task has not exited or belongs to another joiner");

        require_unowned_task(task);
        if (task.joiner) |claimant| {
            assert(claimant.claims_held > 0);
            claimant.claims_held -= 1;
            task.joiner = null;
        }
        task.state = .reaped;
        const len = @intFromPtr(task.stack[task.stack.len..].ptr) - @intFromPtr(task);
        break :blk .{ @as([*]u8, @ptrCast(task))[0..len], task.allocation_alignment };
    };
    gpa.rawFree(memory, alignment, @returnAddress());
}

/// Require foreground task context before an operation that can block or
/// change task ownership. A C ISR may run with interrupts enabled.
pub inline fn require_task_context() void {
    if (comptime s31_fp) require_core0();
    if (in_isr()) fail("RTOS operation requires task context");
}

inline fn require_timeout_context(timeout: Timeout) void {
    if (timeout != .non_blocking) require_task_context();
}

/// Validate a join-and-reap sequence before publishing its claim.
pub inline fn require_reap_context() void {
    if (comptime s31_fp) require_core0();
    require_task_context();
    if (!interrupts_enabled())
        fail("RTOS reaping requires interrupts enabled");
}

/// Inside a critical section. Check before removing a task or its radio handle.
pub fn require_unowned_task(task: *const Task) linksection(".ram_text") void {
    if (comptime s31_fp) require_core0();
    assert_in_cs();
    if (task.owned_mutexes != null or task.claims_held != 0)
        fail("RTOS task still owns a mutex or join claim");
}

inline fn assert_in_cs() void {
    if (comptime s31_fp) require_core0();
    if (!host_scheduler) assert(!interrupts_enabled());
}

/// Clear the registration inside a critical section. A join claim is
/// independent of the registration and survives a wake.
fn clear_wait(task: *Task) linksection(".ram_text") void {
    assert_in_cs();
    if (task.wait == .queue) {
        const wait = task.wait.queue;
        task.wait = .none;
        wait.queue.list.remove(&wait.waiter.node);
        if (wait.mutex) |mutex| {
            if (mutex.owner) |owner| recompute_effective_priority(owner);
        }
    } else if (task.wait == .signal) {
        const slot = task.wait.signal;
        assert(slot.* == task);
        slot.* = null;
    }
    task.wait = .none;
}

/// Must execute inside a critical section.
pub fn make_ready(task: *Task, hptw: *bool) linksection(".ram_text") void {
    if (comptime s31_fp) require_core0();
    assert_in_cs();
    const state = task.state;
    if (state == .ready or state == .running or state == .exited or state == .reaped) return;
    if (state == .sleep_queue_0) rtos_state.sleep_queues[0].remove(&task.node);
    if (state == .sleep_queue_1) rtos_state.sleep_queues[1].remove(&task.node);

    const caller = get_current_task();
    const previous_priority = caller.priority;
    clear_wait(task);
    task.state = .ready;
    rtos_state.ready_queue.put(task);
    hptw.* |= @backingInt(task.priority) > @backingInt(caller.priority) or
        (@backingInt(caller.priority) < @backingInt(previous_priority) and higher_priority_ready());
}

pub fn change_priority(task: *Task, new_priority: Priority) void {
    if (comptime s31_fp) require_core0();
    if (comptime portable_phy) require_application_priority(new_priority);
    const enabled = interrupts_enabled();
    const cs = enter_critical_section();
    defer cs.leave();
    set_base_priority(task, new_priority);
    reschedule_if_needed(higher_priority_ready(), enabled);
}

/// Inside a critical section. The portable PHY may set a reserved priority.
fn set_base_priority(task: *Task, new_priority: Priority) void {
    assert_in_cs();
    switch (task.state) {
        .reaped => fail("change_priority: the task is reaped"),
        .exited => return,
        else => {},
    }

    task.base_priority = new_priority;
    recompute_effective_priority(task);
}

inline fn waiting_on_owner(task: *const Task) ?*Task {
    if (task.wait == .queue) {
        if (task.wait.queue.mutex) |mutex| return mutex.owner;
    }
    return null;
}

fn wait_cycle_entry(start: *Task) linksection(".ram_text") ?*Task {
    var slow = start;
    var fast = start;
    while (true) {
        fast = waiting_on_owner(waiting_on_owner(fast) orelse return null) orelse return null;
        slow = waiting_on_owner(slow).?;
        if (slow == fast) break;
    }
    slow = start;
    while (slow != fast) {
        slow = waiting_on_owner(slow).?;
        fast = waiting_on_owner(fast).?;
    }
    return slow;
}

fn inherited_priority(task: *const Task, excluding: ?*const Task) linksection(".ram_text") Priority {
    var priority = task.base_priority orelse task.priority;
    if (comptime priority_floor_enabled) if (priority_floor) |floor| {
        if (floor.task == task)
            priority = @fromBackingInt(@max(@backingInt(priority), @backingInt(floor.minimum)));
    };
    var held = task.owned_mutexes;
    while (held) |mutex| : (held = mutex.next_owned) {
        if (mutex.wait_queue.first_priority(excluding)) |donation| {
            priority = @fromBackingInt(@max(@backingInt(priority), @backingInt(donation)));
        }
    }
    return priority;
}

/// Recompute under the scheduler guard, following the only outgoing mutex
/// wait edge of each changed task. A deadlocked cycle can still lose donors
/// through timeouts or wakes. Its common priority comes from outside the
/// cycle and from its members' bases, so its old priority cannot feed itself.
fn recompute_effective_priority(start: *Task) linksection(".ram_text") void {
    assert_in_cs();
    const cycle = wait_cycle_entry(start);
    var task = start;
    while (task != cycle) {
        const priority = inherited_priority(task, null);
        if (task.priority == priority) return;
        set_effective_priority(task, priority);
        task = waiting_on_owner(task) orelse return;
    }

    var priority: Priority = .idle;
    var donor = task;
    while (true) {
        const owner = waiting_on_owner(donor).?;
        const local = inherited_priority(owner, donor);
        priority = @fromBackingInt(@max(@backingInt(priority), @backingInt(local)));
        donor = owner;
        if (donor == task) break;
    }
    while (true) {
        set_effective_priority(donor, priority);
        donor = waiting_on_owner(donor).?;
        if (donor == task) break;
    }
}

/// Update the effective priority and preserve ready and wait queue ordering.
fn set_effective_priority(task: *Task, priority: Priority) linksection(".ram_text") void {
    if (task.priority == priority) return;
    if (task.state == .ready) rtos_state.ready_queue.remove(task);
    if (task.base_priority == null) task.base_priority = task.priority;
    task.priority = priority;
    if (task.state == .ready) rtos_state.ready_queue.put(task);

    if (task.wait == .queue) {
        const wait = task.wait.queue;
        wait.queue.list.remove(&wait.waiter.node);
        wait.queue.insert(wait.waiter);
    }
}

inline fn higher_priority_ready() bool {
    assert_in_cs();
    const priority = rtos_state.ready_queue.max_ready_priority() orelse return false;
    return @backingInt(priority) > @backingInt(get_current_task().priority);
}

/// Capture before entering the operation's critical section.
pub inline fn interrupts_enabled() bool {
    if (comptime s31_fp) require_core0();
    if (host_scheduler)
        return !@hasDecl(microzig.interrupt, "globally_enabled") or microzig.interrupt.globally_enabled();
    return microzig.cpu.csr.mstatus.read_raw() & 8 != 0;
}

/// Inside the operation's critical section. A caller's outer guard keeps
/// the software interrupt pending until interrupts are restored.
pub inline fn reschedule_if_needed(needed: bool, enabled: bool) void {
    if (comptime s31_fp) require_core0();
    if (!needed) return;
    if (!enabled or in_isr()) yield_from_isr() else yield_from_cs(.reschedule);
}

/// Acquire either kind of mutex inside a critical section.
pub fn acquire_mutex(mutex: *MutexState, timeout: ResolvedTimeout, enabled: bool) linksection(".ram_text") TimeoutError!void {
    if (comptime s31_fp) require_core0();
    return acquire_mutex_before(mutex, timeout, enabled, {});
}

inline fn acquire_mutex_before(mutex: *MutexState, timeout: ResolvedTimeout, enabled: bool, cutoff: anytype) TimeoutError!void {
    require_task_context();
    assert_in_cs();
    const caller = get_current_task();
    var remaining = if (@TypeOf(cutoff) == void) timeout.remaining() else wait_budget(timeout, cutoff, mutex.owner == null);
    if (@TypeOf(cutoff) != void and mutex.owner == null) {
        _ = try cutoff.remaining_ticks();
    }
    while (mutex.owner != null) {
        if (remaining == .expired) return error.Timeout;
        mutex.wait_queue.wait_on(remaining, mutex, 1);
        remaining = if (@TypeOf(cutoff) == void) timeout.remaining() else wait_budget(timeout, cutoff, mutex.owner == null);
        if (remaining == .expired) {
            if (mutex.owner == null) {
                var hptw = false;
                mutex.wait_queue.wake_one(&hptw);
                reschedule_if_needed(hptw, enabled);
            }
            return error.Timeout;
        }
    }
    mutex.owner = caller;
    mutex.next_owned = caller.owned_mutexes;
    caller.owned_mutexes = mutex;
    recompute_effective_priority(caller);
}

/// Release the final acquisition of either kind of mutex inside a critical section.
pub fn release_mutex(mutex: *MutexState, enabled: bool) linksection(".ram_text") void {
    if (comptime s31_fp) require_core0();
    require_task_context();
    assert_in_cs();
    const holder = mutex.owner.?;
    assert(holder == get_current_task());

    var link = &holder.owned_mutexes;
    while (link.*.? != mutex) link = &link.*.?.next_owned;
    link.* = mutex.next_owned;
    mutex.next_owned = null;
    mutex.owner = null;
    recompute_effective_priority(holder);

    var hptw = false;
    mutex.wait_queue.wake_one(&hptw);
    reschedule_if_needed(higher_priority_ready(), enabled);
}

pub const YieldAction = union(enum) {
    reschedule,
    sleep: Duration,
    wait,
    exit,
};

pub inline fn yield(action: YieldAction) void {
    if (comptime s31_fp) require_core0();
    const cs = enter_critical_section();
    defer cs.leave();
    yield_from_cs(action);
}

pub inline fn yield_from_cs(action: YieldAction) void {
    if (comptime s31_fp) require_core0();
    require_task_context();
    if (host_test) return TestScheduler.switch_tasks(action);
    if (host_scheduler) fail("host RTOS cannot switch stacks");
    if (comptime portable_phy) {
        // Only the cache owner can restore flash.
        if (cache_off()) {
            if (action != .reschedule) @trap();
            return;
        }
    }
    const current_task, const next_task = yield_inner(action);
    context_switch(&current_task.context, &next_task.context);
}

inline fn yield_inner(action: YieldAction) TaskSwitch {
    const ticks = if (action == .sleep) action.sleep.to_slice_ticks() else 0;
    return select_next(action, ticks);
}

const TaskSwitch = struct { *Task, *Task };

fn select_next(action: std.meta.Tag(YieldAction), sleep_ticks: u32) linksection(".ram_text") TaskSwitch {
    assert_in_cs();
    require_task_context();

    const current_task = rtos_state.current_task;
    if (action == .sleep) assert(current_task != &idle_task);
    if (sleep_ticks != 0) {
        const expire_ticks = rtos_state.current_ticks +% sleep_ticks;
        const sleep_queue = if (expire_ticks >= rtos_state.current_ticks)
            rtos_state.current_sleep_queue
        else
            rtos_state.overflow_sleep_queue;

        current_task.ticks = expire_ticks;
        current_task.state = if (sleep_queue == &rtos_state.sleep_queues[0])
            .sleep_queue_0
        else
            .sleep_queue_1;

        var it = sleep_queue.first;
        while (it) |node| : (it = node.next) {
            const task: *Task = @alignCast(@fieldParentPtr("node", node));
            if (expire_ticks < task.ticks) {
                sleep_queue.insert_before(&task.node, &current_task.node);
                break;
            }
        } else {
            sleep_queue.append(&current_task.node);
        }
    } else if (action == .wait) {
        assert(current_task != &idle_task);
        current_task.state = .suspended;
    } else if (action == .exit) {
        assert(current_task != &idle_task and current_task != &main_task);
        require_unowned_task(current_task);
        current_task.state = .exited;

        if (current_task.joiner) |joiner| {
            if (joiner.wait == .join and joiner.wait.join == current_task) {
                var hptw = false;
                make_ready(joiner, &hptw);
            }
        }
    } else {
        current_task.state = .ready;
        rtos_state.ready_queue.put(current_task);
    }

    const next_task: *Task = rtos_state.ready_queue.pop_matching(.idle, false).?;
    next_task.state = .running;

    rtos_state.current_task = next_task;

    if (rtos_options.preempt_same_priority_tasks_on_tick) {
        // Set flag that we already yielded. Don't preempt to an equal priority
        // task on the next tick.
        rtos_state.just_switched_tasks_cooperatively = true;
    }

    return .{ current_task, next_task };
}

pub fn sleep(duration: Duration) linksection(".ram_text") void {
    if (comptime s31_fp) require_core0();
    require_task_context();
    const cs = enter_critical_section();
    defer cs.leave();

    if (duration.to_ticks() == 0) return yield_from_cs(.reschedule);
    const deadline: ResolvedTimeout = .init(.{ .after = duration });
    while (true) {
        const remaining = deadline.remaining();
        if (remaining == .expired) return;
        yield_from_cs(.{ .sleep = remaining.duration().? });
    }
}

inline fn context_switch(prev_context: *SwitchContext, next_context: *SwitchContext) void {
    if (comptime s31_fp) require_core0();
    // Clobber all registers (except sp) to restore them after the context
    // switch.
    const integer_asm =
        \\la a2, 1f
        \\sw a2, 0(a0)      # save return pc
        \\sw sp, 4(a0)      # save prev stack pointer
        \\sw s0, 8(a0)      # save prev frame pointer
        \\
        \\lw a2, 0(a1)      # load next pc
        \\lw sp, 4(a1)      # load next stack pointer
        \\lw s0, 8(a1)      # load next frame pointer
        \\
        \\jr a2             # jump to next task
        \\1:
        \\
    ;
    asm volatile (if (s31_fp) fp_context.cooperative(integer_asm) else integer_asm
        :
        : [prev_context] "{a0}" (prev_context),
          [next_context] "{a1}" (next_context),
        : .{
          .x1 = true, // ra
          .x3 = true,
          .x4 = true,
          .x5 = true,
          .x6 = true,
          .x7 = true,
          .x8 = true,
          .x9 = true,
          .x10 = true,
          .x11 = true,
          .x12 = true,
          .x13 = true,
          .x14 = true,
          .x15 = true,
          .x16 = true,
          .x17 = true,
          .x18 = true,
          .x19 = true,
          .x20 = true,
          .x21 = true,
          .x22 = true,
          .x23 = true,
          .x24 = true,
          .x25 = true,
          .x26 = true,
          .x27 = true,
          .x28 = true,
          .x29 = true,
          .x30 = true,
          .x31 = true,
          .memory = true,
        });
}

pub fn yield_from_isr() linksection(".ram_text") void {
    if (comptime s31_fp) require_core0();
    const root = @import("root");
    if (@import("builtin").is_test and @hasDecl(root, "stop_panic_runner")) {
        root.isr_yield_requests += 1;
        return;
    }
    if (host_test) {
        TestScheduler.switch_pending = true;
        return;
    }
    set_dispatch_pending(true);
}

pub const interrupt_handler: microzig.cpu.InterruptHandler = .{
    .naked = struct {
        pub fn handler_fn() linksection(".ram_vectors") callconv(.naked) void {
            if (comptime s31_fp) asm volatile (fp_context.entry_guard
                :
                : [wrong_core] "i" (&wrong_core_interrupt),
            );
            comptime {
                assert(@sizeOf(SwitchContext) == (if (s31_fp) @sizeOf(fp_context.Frame) else 3 * @sizeOf(usize)));
                if (s31_fp) {
                    for (.{ "float", "fcsr", "mstatus", "mcause", "mtval" }) |field|
                        assert(@offsetOf(SwitchContext, field) == @offsetOf(fp_context.Frame, field));
                }
            }

            const integer_asm =
                \\
                \\addi sp, sp, -32*4
                \\
                \\sw ra, 0*4(sp)
                \\sw t0, 1*4(sp)
                \\sw t1, 2*4(sp)
                \\sw t2, 3*4(sp)
                \\sw t3, 4*4(sp)
                \\sw t4, 5*4(sp)
                \\sw t5, 6*4(sp)
                \\sw t6, 7*4(sp)
                \\sw a0, 8*4(sp)
                \\sw a1, 9*4(sp)
                \\sw a2, 10*4(sp)
                \\sw a3, 11*4(sp)
                \\sw a4, 12*4(sp)
                \\sw a5, 13*4(sp)
                \\sw a6, 14*4(sp)
                \\sw a7, 15*4(sp)
                // s0 is saved in context
                \\sw s1, 16*4(sp)
                \\sw s2, 17*4(sp)
                \\sw s3, 18*4(sp)
                \\sw s4, 19*4(sp)
                \\sw s5, 20*4(sp)
                \\sw s6, 21*4(sp)
                \\sw s7, 22*4(sp)
                \\sw s8, 23*4(sp)
                \\sw s9, 24*4(sp)
                \\sw s10, 25*4(sp)
                \\sw s11, 26*4(sp)
                \\sw gp, 27*4(sp)
                \\sw tp, 28*4(sp)
                \\
                \\csrr a0, mepc
                \\sw a0, 29*4(sp)
                \\
                \\csrr a1, mstatus
                \\sw a1, 30*4(sp)
                \\
                // save sp for later
                \\mv a2, sp
                \\
                // use the interrupt stack in this call to minimize task stack size
                // NOTE: mscratch doesn't need to be zeroed because this can't be
                // interrupted by a higher priority interrupt
                \\.local esp_rtos_interrupt_stack_setup
                \\esp_rtos_interrupt_stack_setup:
                \\la sp, %[interrupt_stack_top]
                \\
                // allocate `Context` struct and save context
                \\addi sp, sp, -16
                \\la a1, 1f
                \\sw a1, 0(sp)
                \\sw a2, 4(sp)
                \\sw s0, 8(sp)
                \\
                // first parameter is a pointer to context
                \\mv a0, sp
                \\jal %[interrupt_handler_c]
                \\
                // load next task context
                \\lw a1, 0(sp)
                \\lw a2, 4(sp)
                \\lw s0, 8(sp)
                // change sp to the new task
                \\mv sp, a2
                \\
                // if the next task program counter is equal to 1f's location
                // just jump to it (ie. the task forcefully yielded).
                \\la a0, 1f
                \\beq a1, a0, 1f
                \\
                // ensure interrupts are disabled after mret (when a normal
                // context switch occurred)
                \\li a2, 0x80
                \\csrc mstatus, a2
                \\
                // jump to new task
                \\csrw mepc, a1
                \\mret
                \\
                \\1:
                \\
                \\lw a1, 30*4(sp)
                \\csrw mstatus, a1
                \\
                \\lw a0, 29*4(sp)
                \\csrw mepc, a0
                \\
                \\lw ra, 0*4(sp)
                \\lw t0, 1*4(sp)
                \\lw t1, 2*4(sp)
                \\lw t2, 3*4(sp)
                \\lw t3, 4*4(sp)
                \\lw t4, 5*4(sp)
                \\lw t5, 6*4(sp)
                \\lw t6, 7*4(sp)
                \\lw a0, 8*4(sp)
                \\lw a1, 9*4(sp)
                \\lw a2, 10*4(sp)
                \\lw a3, 11*4(sp)
                \\lw a4, 12*4(sp)
                \\lw a5, 13*4(sp)
                \\lw a6, 14*4(sp)
                \\lw a7, 15*4(sp)
                \\lw s1, 16*4(sp)
                \\lw s2, 17*4(sp)
                \\lw s3, 18*4(sp)
                \\lw s4, 19*4(sp)
                \\lw s5, 20*4(sp)
                \\lw s6, 21*4(sp)
                \\lw s7, 22*4(sp)
                \\lw s8, 23*4(sp)
                \\lw s9, 24*4(sp)
                \\lw s10, 25*4(sp)
                \\lw s11, 26*4(sp)
                \\lw gp, 27*4(sp)
                \\lw tp, 28*4(sp)
                \\
                \\addi sp, sp, 32*4
                \\mret
            ;
            asm volatile (if (s31_fp) fp_context.forced(integer_asm) else integer_asm
                :
                : [interrupt_handler_c] "i" (&interrupt_handler_c),
                  [interrupt_stack_top] "i" (microzig.cpu.interrupt_stack[microzig.cpu.interrupt_stack.len..].ptr),
            );
        }
    }.handler_fn,
};

// The trap entry masks interrupts before handing off to the scheduler.
fn interrupt_handler_c(context: *SwitchContext) linksection(".ram_vectors") callconv(.c) void {
    if (comptime s31_fp) require_core0();
    assert_in_cs();
    const status: microzig.cpu.interrupt.Status = .init_resident();
    const tick_pending = status.is_set(rtos_options.systimer_alarm.interrupt_source());
    const tick_serviced = if (comptime guard_enabled)
        service_guarded_tick(tick_pending, status.is_set(guard.source) and guard.watchdog_pending())
    else
        tick_pending and service_tick_alarm();

    if (status.is_set(rtos_options.cpu_interrupt.source())) {
        set_dispatch_pending(false);
    }

    dispatch_from_interrupt(context, tick_serviced);
}

/// Select and install an interrupted context inside a critical section.
fn dispatch_from_interrupt(context: *SwitchContext, tick_serviced: bool) linksection(".ram_text") void {
    if (comptime s31_fp) require_core0();
    assert_in_cs();
    const current_task = rtos_state.current_task;

    // Service the tick while flash is inaccessible and leave ready tasks queued.
    if (comptime portable_phy and !host_test) {
        if (cache_off()) return;
    }

    // if there is a higher priority task ready switch to it
    var strictly_higher = true;
    if (rtos_options.preempt_same_priority_tasks_on_tick and tick_serviced) {
        if (!rtos_state.just_switched_tasks_cooperatively)
            strictly_higher = false;
        rtos_state.just_switched_tasks_cooperatively = false;
    }

    const ready_task = rtos_state.ready_queue.pop_matching(current_task.priority, strictly_higher) orelse return;

    // swap contexts
    current_task.context = context.*;
    context.* = ready_task.context;

    current_task.state = .ready;
    rtos_state.ready_queue.put(current_task);

    ready_task.state = .running;
    rtos_state.current_task = ready_task;
}

/// Serviced scheduler ticks. Inside a critical section.
pub inline fn now_ticks() u64 {
    if (comptime s31_fp) require_core0();
    assert_in_cs();
    return (@as(u64, rtos_state.overflow_count) << 32) | rtos_state.current_ticks;
}

// ESP-IDF v6.1.1 freertos/port_systick.c:SysTickIsrHandler clears the
// periodic alarm before reading the counter so a later match stays pending.
fn service_tick_alarm() linksection(".ram_text") bool {
    const counter = if (host_test) TestScheduler.counter else blk: {
        rtos_options.systimer_alarm.clear_interrupt();
        break :blk tick_counter.try_read() catch @trap();
    };
    return service_ticks(counter);
}

noinline fn service_guarded_tick(tick_pending: bool, watchdog_pending: bool) linksection(".ram_text") bool {
    if (!tick_pending and !watchdog_pending) return false;
    const root = @import("root");
    const bench = if (@hasDecl(root, "esp_systimer_guard_bench")) root.esp_systimer_guard_bench else null;
    const started = if (@TypeOf(bench) != @TypeOf(null)) bench.cycles() else {};
    defer if (@TypeOf(bench) != @TypeOf(null)) bench.service(started);
    const alarm = rtos_options.systimer_alarm;
    if (tick_pending) alarm.clear_interrupt();
    if (watchdog_pending) guard.acknowledge();
    const checked = guard.check();
    const serviced = service_checked_ticks(checked);
    @call(.always_inline, systimer.Alarm.set_target, .{ alarm, rtos_state.last_tick_target +% alarm_period });

    const move_interval = @max(1, Duration.from_ms(8).to_ticks());
    const now = rtos_state.current_ticks;
    if (watchdog_pending or now -% rtos_state.last_watchdog_move >= move_interval) {
        guard.arm_watchdog();
        rtos_state.last_watchdog_move = now;
    }
    return serviced;
}

inline fn service_checked_ticks(checked: guard.Result) bool {
    if (checked.unit1 == guard.missing_sample) @trap();
    return service_ticks(@truncate(checked.unit1));
}

fn service_ticks(counter: u52) linksection(".ram_text") bool {
    assert_in_cs();
    const distance = counter -% rtos_state.last_tick_target;
    if (distance < alarm_period or distance >= 1 << 51) return false;
    const elapsed, const fraction = divide_tick_distance(distance);
    rtos_state.last_tick_target = counter -% fraction;
    const previous = now_ticks();
    const ticks = previous +% elapsed;
    const epoch: u32 = @truncate(ticks >> 32);
    const wraps = epoch -% rtos_state.overflow_count;
    if (wraps != 0) {
        // Sleep registrations span at most one wrap. Drain the old epoch
        // before changing roles so equal-priority wakes keep deadline order.
        expire_sleepers(std.math.maxInt(u32));
        std.mem.swap(*DoublyLinkedList, &rtos_state.current_sleep_queue, &rtos_state.overflow_sleep_queue);
        if (wraps > 1) expire_sleepers(std.math.maxInt(u32));
        rtos_state.overflow_count = epoch;
    }
    rtos_state.current_ticks = @truncate(ticks);
    expire_sleepers(rtos_state.current_ticks);
    if (ticks / timeline_refresh_ticks != previous / timeline_refresh_ticks)
        systimer.Unit.unit0.refresh_timeline();
    return true;
}

/// RV32's native division keeps catch-up in RAM on cache-off images.
inline fn divide_tick_distance(distance: u52) struct { u52, u32 } {
    const period: u32 = alarm_period;
    if (distance <= std.math.maxInt(u32)) {
        const value: u32 = @intCast(distance);
        return .{ value / period, value % period };
    }
    const high: u32 = @intCast(distance >> 32);
    var quotient: u52 = high / period;
    var remainder: u32 = high % period;
    // The largest period is 16,000,000 ticks (1 Hz). A remainder and the
    // next byte fit in one u32, regardless of how long the IRQ was masked.
    inline for (0..4) |byte| {
        const shift = (3 - byte) * 8;
        const digit: u8 = @truncate(distance >> shift);
        const value = (remainder << 8) | digit;
        quotient = (quotient << 8) | (value / period);
        remainder = value % period;
    }
    return .{ quotient, remainder };
}

fn expire_sleepers(through: u32) linksection(".ram_text") void {
    while (rtos_state.current_sleep_queue.first) |node| {
        const task: *Task = @alignCast(@fieldParentPtr("node", node));
        if (task.ticks > through) {
            break;
        }
        var hptw = false;
        make_ready(task, &hptw);
    }
}

/// The stack scan and the log write run with interrupts enabled, so `task` must not be freed
/// before this returns.
pub fn log_task_info(task: *Task) void {
    if (comptime s31_fp) require_core0();
    const priority, const state = info: {
        const cs = enter_critical_section();
        defer cs.leave();
        break :info .{ task.priority, task.state };
    };

    if (rtos_options.paint_stack_byte) |paint_byte| {
        log.debug("task {?s} with prio {} in state {t} uses {} bytes out of {} for stack", .{
            task.name,
            @backingInt(priority),
            state,
            stack_usage(task.stack, paint_byte),
            task.stack.len,
        });
    } else {
        log.debug("task {?s} with prio {} in state {t}", .{
            task.name,
            @backingInt(priority),
            state,
        });
    }
}

/// The most of a painted stack that has been in use.
fn stack_usage(stack: []const u8, paint_byte: u8) usize {
    const unused = std.mem.indexOfNone(u8, stack, &.{paint_byte}) orelse stack.len;
    return stack.len - unused;
}

pub inline fn in_isr() bool {
    if (comptime s31_fp) require_core0();
    return if (host_test) microzig.radio_test.in_isr else microzig.cpu.csr.mscratch.read_raw() != 0;
}

pub const Task = struct {
    name: ?[]const u8 = null,

    context: SwitchContext,
    stack: []u8,
    priority: Priority,
    /// Null until the base is explicitly set or the first donation changes priority.
    base_priority: ?Priority = null,
    owned_mutexes: ?*MutexState = null,
    claims_held: usize = 0,

    in_radio_callback: if (coex_enabled) bool else void = if (coex_enabled) false else {},
    wait: WaitRegistration = .none,
    allocation_alignment: std.mem.Alignment = STACK_ALIGN,
    ble: if (radios.ble) Ble else void = if (radios.ble) .{} else {},
    /// Set inside a blob call whose allocation failure the radio HAL reports
    /// as a Zig error (`hal.radio.fail_stop_on_allocation_failure`).
    reports_allocation_failure: if (radio_fail_stop) bool else void = if (radio_fail_stop) false else {},

    /// What is the deal with this task right now?
    state: State = .none,

    /// Node used for rtos internal lists.
    node: DoublyLinkedList.Node = .{},

    /// Ticks for when the task will wake.
    ticks: u32 = 0,

    /// The task that owns the right to reap this task.
    joiner: ?*Task = null,

    /// Task specific semaphore (required by the wifi driver)
    semaphore: Semaphore = .init(0, 1),

    const Ble = struct {
        handle: ?*anyopaque = null,
        next: ?*Task = null,
    };

    pub const State = enum {
        none,
        ready,
        running,
        sleep_queue_0,
        sleep_queue_1,
        suspended,
        exited,
        reaped,
    };
};

pub const WaitRegistration = union(enum) {
    none,
    queue: struct {
        queue: *PriorityWaitQueue,
        waiter: *PriorityWaitQueue.Waiter,
        mutex: ?*MutexState = null,
    },
    signal: *?*Task,
    join: *Task,
};

const SwitchContext = if (s31_fp) S31_Context else Context;

const S31_Context = extern struct {
    pc: ?*const anyopaque,
    sp: ?*const anyopaque,
    fp: ?*const anyopaque,
    float: [32]u32 = @splat(0),
    fcsr: u32 = 0,
    mstatus: u32 = 0x2800,
    mcause: u32 = 0x80000000,
    mtval: u32 = 0,

    pub fn format(
        self: S31_Context,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        if (comptime s31_fp) require_core0();
        try writer.print(".{{ .pc = 0x{x}, .sp = 0x{x}, .fp = 0x{x} }}", .{
            @intFromPtr(self.pc),
            @intFromPtr(self.sp),
            @intFromPtr(self.fp),
        });
    }
};

pub const Context = extern struct {
    pc: ?*const anyopaque,
    sp: ?*const anyopaque,
    fp: ?*const anyopaque,

    pub fn format(
        self: Context,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        if (comptime s31_fp) require_core0();
        try writer.print(".{{ .pc = 0x{x}, .sp = 0x{x}, .fp = 0x{x} }}", .{
            @intFromPtr(self.pc),
            @intFromPtr(self.sp),
            @intFromPtr(self.fp),
        });
    }
};

pub const ReadyTaskConstraint = union(enum) {
    none,
    at_least_prio: Priority,
    more_than_prio: Priority,

    pub fn check(constraint: ReadyTaskConstraint, prio: Priority) linksection(".ram_text") bool {
        if (comptime s31_fp) require_core0();
        switch (constraint) {
            .none => {},
            inline else => |constraint_priority, tag| {
                if ((tag == .at_least_prio and @backingInt(prio) < @backingInt(constraint_priority)) or
                    (tag == .more_than_prio and @backingInt(prio) <= @backingInt(constraint_priority)))
                {
                    return false;
                }
            },
        }
        return true;
    }
};

pub const ReadyPriorityQueue = if (ready_queue_use_buckets) struct {
    const ReadySet = std.EnumSet(Priority);

    ready: ReadySet = .empty,
    lists: std.EnumArray(Priority, DoublyLinkedList) = .initFill(.{}),

    pub fn max_ready_priority(pq: *ReadyPriorityQueue) linksection(".ram_text") ?Priority {
        if (comptime s31_fp) require_core0();
        const raw_prio = pq.ready.bits.findLastSet() orelse return null;
        return ReadySet.Indexer.keyForIndex(raw_prio);
    }

    pub fn pop(pq: *ReadyPriorityQueue, constraint: ReadyTaskConstraint) linksection(".ram_text") ?*Task {
        if (comptime s31_fp) require_core0();
        return switch (constraint) {
            .none => pq.pop_matching(.idle, false),
            .at_least_prio => |priority| pq.pop_matching(priority, false),
            .more_than_prio => |priority| pq.pop_matching(priority, true),
        };
    }

    fn pop_matching(pq: *ReadyPriorityQueue, minimum: Priority, strict: bool) linksection(".ram_text") ?*Task {
        const prio = pq.max_ready_priority() orelse return null;
        if (@backingInt(prio) < @backingInt(minimum) or (strict and prio == minimum))
            return null;

        const bucket = pq.lists.getPtr(prio);

        // We know there is at least one task ready.
        const task: *Task = @alignCast(@fieldParentPtr("node", bucket.pop_first().?));

        // If there aren't any more tasks inside the current bucket, unset the
        // ready bit.
        if (bucket.first == null) {
            pq.ready.remove(prio);
        }

        return task;
    }

    pub fn put(pq: *ReadyPriorityQueue, new_task: *Task) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        pq.lists.getPtr(new_task.priority).append(&new_task.node);
        pq.ready.setPresent(new_task.priority, true);
    }

    pub fn remove(pq: *ReadyPriorityQueue, task: *Task) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        const bucket = pq.lists.getPtr(task.priority);
        bucket.remove(&task.node);
        if (bucket.first == null) {
            pq.ready.remove(task.priority);
        }
    }
} else struct {
    inner: DoublyLinkedList = .{},

    fn peek_top(pq: *ReadyPriorityQueue) linksection(".ram_text") ?*Task {
        if (pq.inner.first) |first_node| {
            return @alignCast(@fieldParentPtr("node", first_node));
        } else {
            return null;
        }
    }

    pub inline fn max_ready_priority(pq: *ReadyPriorityQueue) ?Priority {
        if (comptime s31_fp) require_core0();
        return if (pq.peek_top()) |task|
            task.priority
        else
            null;
    }

    pub fn pop(pq: *ReadyPriorityQueue, constraint: ReadyTaskConstraint) linksection(".ram_text") ?*Task {
        if (comptime s31_fp) require_core0();
        return switch (constraint) {
            .none => pq.pop_matching(.idle, false),
            .at_least_prio => |priority| pq.pop_matching(priority, false),
            .more_than_prio => |priority| pq.pop_matching(priority, true),
        };
    }

    fn pop_matching(pq: *ReadyPriorityQueue, minimum: Priority, strict: bool) linksection(".ram_text") ?*Task {
        if (pq.peek_top()) |task| {
            if (@backingInt(task.priority) < @backingInt(minimum) or (strict and task.priority == minimum))
                return null;
            pq.inner.remove(&task.node);
            return task;
        }
        return null;
    }

    pub fn put(pq: *ReadyPriorityQueue, new_task: *Task) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        var maybe_node = pq.inner.first;
        while (maybe_node) |node| : (maybe_node = node.next) {
            const task: *Task = @alignCast(@fieldParentPtr("node", node));
            if (@backingInt(new_task.priority) > @backingInt(task.priority)) {
                pq.inner.insert_before(node, &new_task.node);
                break;
            }
        } else {
            pq.inner.append(&new_task.node);
        }
    }

    pub fn remove(pq: *ReadyPriorityQueue, task: *Task) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        pq.inner.remove(&task.node);
    }
};

pub const Duration = enum(u64) {
    _,

    pub const tick_hz = @backingInt(rtos_options.tick_freq);

    pub fn from_s(v: u32) linksection(".ram_text") Duration {
        if (comptime s31_fp) require_core0();
        return .from_ticks(@as(u64, v) * tick_hz);
    }

    pub fn from_us(v: u32) linksection(".ram_text") Duration {
        if (comptime s31_fp) require_core0();
        return from_units(v, tick_hz, 1_000_000, false);
    }

    pub fn from_ms(v: u32) linksection(".ram_text") Duration {
        if (comptime s31_fp) require_core0();
        return from_units(v, tick_hz, 1_000, false);
    }

    /// Round up and pad one tick for phase. Zero stays nonblocking.
    pub fn from_ms_at_least(ms: u32) linksection(".ram_text") Duration {
        if (comptime s31_fp) require_core0();
        return from_units(ms, tick_hz, 1_000, true);
    }

    /// Round up and pad one tick for phase. Zero stays nonblocking.
    pub fn from_us_at_least(us: u32) linksection(".ram_text") Duration {
        if (comptime s31_fp) require_core0();
        return from_units(us, tick_hz, 1_000_000, true);
    }

    fn from_units(value: u32, hz: u32, units_per_second: u32, at_least: bool) linksection(".ram_text") Duration {
        if (value == 0) return .from_ticks(0);
        const scaled = @as(u64, value) * hz;
        const ticks = if (at_least)
            (scaled - 1) / units_per_second + 2
        else
            scaled / units_per_second;
        return .from_ticks(ticks);
    }

    pub fn from_ticks(v: u64) linksection(".ram_text") Duration {
        if (comptime s31_fp) require_core0();
        return @fromBackingInt(v);
    }

    pub fn to_ticks(duration: Duration) linksection(".ram_text") u64 {
        if (comptime s31_fp) require_core0();
        return @backingInt(duration);
    }

    pub inline fn to_slice_ticks(duration: Duration) u32 {
        if (comptime s31_fp) require_core0();
        return @intCast(@min(duration.to_ticks(), std.math.maxInt(u32)));
    }
};

pub const PriorityWaitQueue = struct {
    list: DoublyLinkedList = .{},

    pub const Waiter = struct {
        task: *Task,
        min_progress: usize = 1,
        node: DoublyLinkedList.Node = .{},
    };

    /// Wakes one waiting task. Must execute inside a critical section.
    pub fn wake_one(q: *PriorityWaitQueue, hptw: *bool) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        assert_in_cs();
        if (q.list.first) |first_node| {
            const waiter: *Waiter = @alignCast(@fieldParentPtr("node", first_node));
            make_ready(waiter.task, hptw);
        }
    }

    /// Wakes all waiting tasks. Must execute inside a critical section.
    pub fn wake_all(q: *PriorityWaitQueue, hptw: *bool) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        assert_in_cs();
        while (q.list.first) |current_node| {
            const current_waiter: *Waiter = @alignCast(@fieldParentPtr("node", current_node));
            make_ready(current_waiter.task, hptw);
        }
    }

    /// Wake the highest-priority waiter that can use this much progress.
    /// Must execute inside a critical section.
    fn wake_fitting(q: *PriorityWaitQueue, available: usize, hptw: *bool) linksection(".ram_text") void {
        assert_in_cs();
        if (available == 0) return;
        var it = q.list.first;
        while (it) |node| : (it = node.next) {
            const waiter: *Waiter = @alignCast(@fieldParentPtr("node", node));
            if (waiter.min_progress <= available) {
                make_ready(waiter.task, hptw);
                return;
            }
        }
    }

    /// Waits for a wake or at most one sleep slice of a finite timeout.
    /// Must execute inside a critical section.
    pub fn wait(q: *PriorityWaitQueue, maybe_timeout_duration: ?Duration) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        q.wait_on(if (maybe_timeout_duration) |duration| .from_duration(duration) else .forever, null, 1);
    }

    fn wait_on(q: *PriorityWaitQueue, remaining: RemainingWait, mutex: ?*MutexState, min_progress: usize) linksection(".ram_text") void {
        assert_in_cs();
        require_task_context();
        assert(remaining != .expired);
        if (remaining == RemainingWait.from_duration(.from_ticks(0))) return yield_from_cs(.reschedule);

        const task = get_current_task();
        var waiter: Waiter = .{
            .task = task,
            .min_progress = min_progress,
        };

        q.enqueue(&waiter, mutex);
        if (remaining.duration()) |duration| {
            yield_from_cs(.{ .sleep = duration });
        } else {
            yield_from_cs(.wait);
        }
    }

    fn enqueue(q: *PriorityWaitQueue, waiter: *Waiter, mutex: ?*MutexState) linksection(".ram_text") void {
        assert_in_cs();
        assert(waiter.task.wait == .none);
        q.insert(waiter);
        waiter.task.wait = .{ .queue = .{ .queue = q, .waiter = waiter, .mutex = mutex } };
        if (mutex) |state| {
            if (state.owner) |owner| recompute_effective_priority(owner);
        }
    }

    fn first_priority(q: *const PriorityWaitQueue, excluding: ?*const Task) linksection(".ram_text") ?Priority {
        const node = q.list.first orelse return null;
        const waiter: *const Waiter = @alignCast(@fieldParentPtr("node", node));
        if (waiter.task != excluding) return waiter.task.priority;
        const next: *const Waiter = @alignCast(@fieldParentPtr("node", node.next orelse return null));
        return next.task.priority;
    }

    fn insert(q: *PriorityWaitQueue, waiter: *Waiter) linksection(".ram_text") void {
        assert_in_cs();
        var it = q.list.first;
        while (it) |current_node| : (it = current_node.next) {
            const current_waiter: *Waiter = @alignCast(@fieldParentPtr("node", current_node));
            if (@backingInt(waiter.task.priority) > @backingInt(current_waiter.task.priority)) {
                q.list.insert_before(&current_waiter.node, &waiter.node);
                break;
            }
        } else {
            q.list.append(&waiter.node);
        }
    }
};

pub const TimeoutError = error{Timeout};

/// A timed operation may try its predicate on entry. Once it parks or yields
/// during the wait, it must observe the deadline before trying again.
pub const Timeout = union(enum) {
    never,
    after: Duration,
    non_blocking,
};

/// Must be used only from a critical section.
pub const ResolvedTimeout = enum(u64) {
    non_blocking = std.math.maxInt(u64) - 1,
    never = std.math.maxInt(u64),
    _,

    pub fn init(timeout: Timeout) linksection(".ram_text") ResolvedTimeout {
        if (comptime s31_fp) require_core0();
        assert_in_cs();
        return switch (timeout) {
            .non_blocking => .non_blocking,
            .never => .never,
            .after => |duration| after_at(now_ticks(), duration),
        };
    }

    /// Interpret a relative delay at an already sampled scheduler tick.
    pub fn after_at(ticks: u64, duration: Duration) linksection(".ram_text") ResolvedTimeout {
        if (comptime s31_fp) require_core0();
        return @fromBackingInt(@min(ticks +| duration.to_ticks(), @backingInt(ResolvedTimeout.non_blocking) - 1));
    }

    pub inline fn tick(resolved_timeout: ResolvedTimeout) TimeoutError!?Duration {
        if (comptime s31_fp) require_core0();
        const wait = resolved_timeout.remaining();
        if (wait == .expired) return error.Timeout;
        return wait.duration();
    }

    fn remaining(resolved_timeout: ResolvedTimeout) linksection(".ram_text") RemainingWait {
        assert_in_cs();
        if (resolved_timeout == .non_blocking) return .expired;
        if (resolved_timeout == .never) return .forever;
        const ticks_left = @backingInt(resolved_timeout) -| now_ticks();
        if (ticks_left == 0) return .expired;
        return .from_duration(.from_ticks(ticks_left));
    }
};

// Keep the wait result in registers across a park. An error union wrapping an
// optional duration can cause LLVM to load the return value from flash.
const RemainingWait = enum(u64) {
    expired = @as(u64, std.math.maxInt(u32)) + 1,
    forever,
    _,

    inline fn from_duration(delay: Duration) RemainingWait {
        return @fromBackingInt(delay.to_slice_ticks());
    }

    inline fn duration(wait: RemainingWait) ?Duration {
        assert(wait != .expired);
        return if (wait == .forever) null else .from_ticks(@backingInt(wait));
    }
};

/// Task ownership shared by plain and recursive mutexes. Keep its address
/// stable while it is owned or has registered waiters.
pub const MutexState = struct {
    owner: ?*Task = null,
    next_owned: ?*MutexState = null,
    wait_queue: PriorityWaitQueue = .{},

    /// Inside a critical section. Callers must end all use before freeing.
    pub fn is_idle(mutex: *const MutexState) linksection(".ram_text") bool {
        if (comptime s31_fp) require_core0();
        assert_in_cs();
        return mutex.owner == null and mutex.wait_queue.list.first == null;
    }
};

pub const Mutex = struct {
    state: MutexState = .{},
    interrupt_owner: ?u32 = null,

    /// Inside a critical section. Callers must end all use before freeing.
    pub fn is_idle(mutex: *const Mutex) linksection(".ram_text") bool {
        if (comptime s31_fp) require_core0();
        assert_in_cs();
        return mutex.interrupt_owner == null and mutex.state.is_idle();
    }

    pub fn lock(mutex: *Mutex) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        require_task_context();
        const enabled = interrupts_enabled();
        const cs = enter_critical_section();
        defer cs.leave();
        mutex.lock_task(.never, enabled) catch unreachable;
    }

    pub fn lock_with_timeout(mutex: *Mutex, timeout: Timeout) linksection(".ram_text") TimeoutError!void {
        if (comptime s31_fp) require_core0();
        require_timeout_context(timeout);
        const enabled = interrupts_enabled();
        const cs = enter_critical_section();
        defer cs.leave();

        if (interrupt_identity()) |source| {
            if (mutex.state.owner != null or mutex.interrupt_owner != null) return error.Timeout;
            mutex.interrupt_owner = source;
            return;
        }
        return mutex.lock_task(.init(timeout), enabled);
    }

    fn lock_task(mutex: *Mutex, deadline: ResolvedTimeout, enabled: bool) linksection(".ram_text") TimeoutError!void {
        if (mutex.interrupt_owner != null) fail("Mutex was left locked by an ISR");
        if (mutex.state.owner == get_current_task()) fail("Mutex cannot be locked recursively");
        return acquire_mutex(&mutex.state, deadline, enabled);
    }

    pub fn unlock(mutex: *Mutex) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        if (in_isr()) {
            if (!mutex.try_unlock_from_isr()) fail("Mutex is not owned by this ISR");
            return;
        }
        const enabled = interrupts_enabled();
        const cs = enter_critical_section();
        defer cs.leave();
        if (mutex.interrupt_owner != null) fail("Mutex was left locked by an ISR");
        release_mutex(&mutex.state, enabled);
    }

    /// Release only a lock acquired by this interrupt, never a task's lock.
    /// A handler must release its lock before returning.
    pub fn try_unlock_from_isr(mutex: *Mutex) linksection(".ram_text") bool {
        if (comptime s31_fp) require_core0();
        const source = interrupt_identity() orelse return false;
        const cs = enter_critical_section();
        defer cs.leave();
        if (mutex.interrupt_owner != source) return false;
        mutex.interrupt_owner = null;
        var hptw = false;
        mutex.state.wait_queue.wake_one(&hptw);
        if (hptw) yield_from_isr();
        return true;
    }
};

inline fn interrupt_identity() ?u32 {
    if (!in_isr()) return null;
    // Nested C handlers run at strictly increasing interrupt priorities,
    // so the current CPU interrupt number distinguishes their ownership.
    if (host_scheduler) return 0;
    return @intCast(microzig.cpu.csr.mcause.read().code);
}

pub const Semaphore = struct {
    current_value: u32,
    max_value: u32,
    wait_queue: PriorityWaitQueue = .{},

    pub fn init(initial_value: u32, max_value: u32) linksection(".ram_text") Semaphore {
        if (comptime s31_fp) require_core0();
        assert(initial_value <= max_value);
        assert(max_value > 0);

        return .{
            .current_value = initial_value,
            .max_value = max_value,
        };
    }

    pub fn take(sem: *Semaphore) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        sem.take_until(.never) catch unreachable;
    }

    pub fn take_with_timeout(sem: *Semaphore, timeout: Timeout) linksection(".ram_text") TimeoutError!void {
        if (comptime s31_fp) require_core0();
        require_timeout_context(timeout);
        if (timeout == .non_blocking) {
            if (!sem.take_from_isr()) return error.Timeout;
            return;
        }
        const enabled = interrupts_enabled();
        const cs = enter_critical_section();
        defer cs.leave();

        return sem.take_resolved(.init(timeout), enabled, true);
    }

    /// Use an existing absolute deadline. An expired deadline is checked
    /// before taking even when a token is already available.
    pub fn take_until(sem: *Semaphore, deadline: ResolvedTimeout) linksection(".ram_text") TimeoutError!void {
        if (comptime s31_fp) require_core0();
        if (deadline == .non_blocking) {
            if (!sem.take_from_isr()) return error.Timeout;
            return;
        }
        require_task_context();
        const enabled = interrupts_enabled();
        const cs = enter_critical_section();
        defer cs.leave();
        return sem.take_resolved(deadline, enabled, false);
    }

    fn take_resolved(sem: *Semaphore, resolved_timeout: ResolvedTimeout, enabled: bool, comptime allow_immediate: bool) linksection(".ram_text") TimeoutError!void {
        return sem.take_resolved_before(resolved_timeout, enabled, allow_immediate, {});
    }

    inline fn take_resolved_before(sem: *Semaphore, resolved_timeout: ResolvedTimeout, enabled: bool, comptime allow_immediate: bool, cutoff: anytype) TimeoutError!void {
        var remaining = if (@TypeOf(cutoff) == void) resolved_timeout.remaining() else wait_budget(resolved_timeout, cutoff, sem.current_value != 0);
        if (!allow_immediate and remaining == .expired) return error.Timeout;
        while (sem.current_value == 0) {
            if (remaining == .expired) return error.Timeout;
            sem.wait_queue.wait_on(remaining, null, 1);
            remaining = if (@TypeOf(cutoff) == void) resolved_timeout.remaining() else wait_budget(resolved_timeout, cutoff, sem.current_value != 0);
            if (remaining == .expired) {
                if (sem.current_value != 0) {
                    var hptw = false;
                    sem.wait_queue.wake_one(&hptw);
                    reschedule_if_needed(hptw, enabled);
                }
                return error.Timeout;
            }
        }

        sem.current_value -= 1;
    }

    /// Try once under the guard without registering or switching stacks.
    pub fn take_from_isr(sem: *Semaphore) linksection(".ram_text") bool {
        if (comptime s31_fp) require_core0();
        const cs = enter_critical_section();
        defer cs.leave();
        if (sem.current_value == 0) return false;
        sem.current_value -= 1;
        return true;
    }

    pub fn give(sem: *Semaphore) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        require_task_context();
        _ = sem.try_give();
    }

    /// Give without waiting, requesting deferred dispatch when called from an ISR.
    pub fn try_give(sem: *Semaphore) linksection(".ram_text") bool {
        if (comptime s31_fp) require_core0();
        const enabled = interrupts_enabled();
        const cs = enter_critical_section();
        defer cs.leave();

        var hptw = false;
        const given = sem.give_impl(&hptw);
        reschedule_if_needed(hptw, enabled);
        return given;
    }

    pub fn give_from_isr(sem: *Semaphore, hptw: *bool) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        const cs = enter_critical_section();
        defer cs.leave();

        _ = sem.give_impl(hptw);
    }

    fn give_impl(sem: *Semaphore, hptw: *bool) linksection(".ram_text") bool {
        assert_in_cs();
        if (sem.current_value == sem.max_value) return false;
        sem.current_value += 1;
        sem.wait_queue.wake_one(hptw);
        return true;
    }
};

pub const TypeErasedQueue = struct {
    buffer: []u8,
    start: usize = 0,
    len: usize = 0,

    putters: PriorityWaitQueue = .{},
    getters: PriorityWaitQueue = .{},

    pub fn init(buffer: []u8) linksection(".ram_text") TypeErasedQueue {
        if (comptime s31_fp) require_core0();
        assert(buffer.len != 0); // buffer len must be greater than 0
        return .{
            .buffer = buffer,
        };
    }

    pub fn put(
        q: *TypeErasedQueue,
        elements: []const u8,
        min: usize,
        timeout: Timeout,
    ) linksection(".ram_text") usize {
        if (comptime s31_fp) require_core0();
        require_timeout_context(timeout);
        assert(elements.len >= min);
        if (elements.len == 0) return 0;

        const enabled = interrupts_enabled();
        const cs = enter_critical_section();
        defer cs.leave();

        const resolved_timeout: ResolvedTimeout = .init(timeout);

        var n: usize = 0;
        var waited = false;
        var hptw = false;
        var remaining = resolved_timeout.remaining();
        while (true) {
            n += q.put_non_blocking_from_cs(elements[n..], &hptw);
            if (n >= min) break;
            if (remaining == .expired) break;
            if (hptw and enabled) {
                yield_from_cs(.reschedule);
            } else {
                if (hptw) yield_from_isr();
                q.putters.wait_on(remaining, null, 1);
                waited = true;
            }
            hptw = false;
            remaining = resolved_timeout.remaining();
            if (remaining == .expired) break;
        }

        if (waited) q.wake_putter(&hptw);
        reschedule_if_needed(hptw, enabled);
        return n;
    }

    pub fn put_from_isr(q: *TypeErasedQueue, elements: []const u8, hptw: *bool) linksection(".ram_text") usize {
        if (comptime s31_fp) require_core0();
        const cs = enter_critical_section();
        defer cs.leave();
        return q.put_non_blocking_from_cs(elements, hptw);
    }

    pub fn put_front(q: *TypeErasedQueue, elements: []const u8, timeout: Timeout) linksection(".ram_text") bool {
        if (comptime s31_fp) require_core0();
        require_timeout_context(timeout);
        assert(elements.len <= q.buffer.len);
        if (elements.len == 0) return true;

        const enabled = interrupts_enabled();
        const cs = enter_critical_section();
        defer cs.leave();

        const resolved_timeout: ResolvedTimeout = .init(timeout);

        var waited = false;
        var hptw = false;
        var remaining = resolved_timeout.remaining();
        while (q.buffer.len - q.len < elements.len) {
            if (remaining == .expired) return false;
            if (waited) {
                q.wake_putter(&hptw);
                if (hptw and !enabled) yield_from_isr();
            }
            q.putters.wait_on(remaining, null, elements.len);
            waited = true;
            hptw = false; // Parking already dispatches the woken task.
            remaining = resolved_timeout.remaining();
            if (remaining == .expired) {
                q.wake_putter(&hptw);
                reschedule_if_needed(hptw, enabled);
                return false;
            }
        }

        // Move the start back, wrapping around the end of the buffer.
        q.start = if (q.start >= elements.len)
            q.start - elements.len
        else
            q.start + q.buffer.len - elements.len;
        q.len += elements.len;

        const first_len = @min(elements.len, q.buffer.len - q.start);
        @memcpy(q.buffer[q.start..][0..first_len], elements[0..first_len]);
        @memcpy(q.buffer[0 .. elements.len - first_len], elements[first_len..]);

        q.getters.wake_one(&hptw);
        if (waited) q.wake_putter(&hptw);
        reschedule_if_needed(hptw, enabled);
        return true;
    }

    fn put_non_blocking_from_cs(q: *TypeErasedQueue, elements: []const u8, hptw: *bool) linksection(".ram_text") usize {
        assert_in_cs();
        if (elements.len == 0) return 0;
        var n: usize = 0;
        while (q.puttable_slice()) |slice| {
            const copy_len = @min(slice.len, elements.len - n);
            assert(copy_len > 0);
            @memcpy(slice[0..copy_len], elements[n..][0..copy_len]);
            q.len += copy_len;
            n += copy_len;
            if (n == elements.len) break;
        }
        if (n > 0) q.getters.wake_one(hptw);
        return n;
    }

    fn puttable_slice(q: *const TypeErasedQueue) linksection(".ram_text") ?[]u8 {
        const unwrapped_index = q.start + q.len;
        const wrapped_index, const overflow = @subWithOverflow(unwrapped_index, q.buffer.len);
        const slice = switch (overflow) {
            1 => q.buffer[unwrapped_index..],
            0 => q.buffer[wrapped_index..q.start],
        };
        return if (slice.len > 0) slice else null;
    }

    pub fn get(
        q: *TypeErasedQueue,
        buffer: []u8,
        min: usize,
        timeout: Timeout,
    ) linksection(".ram_text") usize {
        if (comptime s31_fp) require_core0();
        require_timeout_context(timeout);
        assert(buffer.len >= min);
        if (buffer.len == 0) return 0;

        const enabled = interrupts_enabled();
        const cs = enter_critical_section();
        defer cs.leave();

        const resolved_timeout: ResolvedTimeout = .init(timeout);

        var n: usize = 0;
        var waited = false;
        var hptw = false;
        var remaining = resolved_timeout.remaining();
        while (true) {
            n += q.get_non_blocking_from_cs(buffer[n..], &hptw);
            if (n >= min) break;
            if (remaining == .expired) break;
            if (hptw and enabled) {
                yield_from_cs(.reschedule);
            } else {
                if (hptw) yield_from_isr();
                q.getters.wait_on(remaining, null, 1);
                waited = true;
            }
            hptw = false;
            remaining = resolved_timeout.remaining();
            if (remaining == .expired) break;
        }

        if (waited) q.getters.wake_fitting(q.len, &hptw);
        reschedule_if_needed(hptw, enabled);
        return n;
    }

    fn get_non_blocking_from_cs(q: *TypeErasedQueue, buffer: []u8, hptw: *bool) linksection(".ram_text") usize {
        assert_in_cs();
        var n: usize = 0;
        while (q.gettable_slice()) |slice| {
            const copy_len = @min(slice.len, buffer.len - n);
            assert(copy_len > 0);
            @memcpy(buffer[n..][0..copy_len], slice[0..copy_len]);
            q.start += copy_len;
            if (q.buffer.len - q.start == 0) q.start = 0;
            q.len -= copy_len;
            n += copy_len;
            if (n == buffer.len) break;
        }
        if (n > 0) q.wake_putter(hptw);
        return n;
    }

    fn wake_putter(q: *TypeErasedQueue, hptw: *bool) linksection(".ram_text") void {
        q.putters.wake_fitting(q.buffer.len - q.len, hptw);
    }

    fn gettable_slice(q: *const TypeErasedQueue) linksection(".ram_text") ?[]const u8 {
        const overlong_slice = q.buffer[q.start..];
        const slice = overlong_slice[0..@min(overlong_slice.len, q.len)];
        return if (slice.len > 0) slice else null;
    }
};

pub fn Queue(Elem: type) type {
    return struct {
        const Self = @This();

        type_erased: TypeErasedQueue,

        pub fn init(buffer: []Elem) linksection(".ram_text") Self {
            if (comptime s31_fp) require_core0();
            return .{ .type_erased = .init(@ptrCast(buffer)) };
        }

        pub fn put(q: *Self, elements: []const Elem, min: usize, timeout: Timeout) linksection(".ram_text") usize {
            if (comptime s31_fp) require_core0();
            return @divExact(q.type_erased.put(@ptrCast(elements), min * @sizeOf(Elem), timeout), @sizeOf(Elem));
        }

        pub fn put_from_isr(q: *Self, elements: []const Elem, hptw: *bool) linksection(".ram_text") usize {
            if (comptime s31_fp) require_core0();
            return @divExact(q.type_erased.put_from_isr(@ptrCast(elements), hptw), @sizeOf(Elem));
        }

        pub fn put_all(q: *Self, elements: []const Elem, timeout: Timeout) linksection(".ram_text") TimeoutError!void {
            if (comptime s31_fp) require_core0();
            if (q.put(elements, elements.len, timeout) != elements.len)
                return error.Timeout;
        }

        pub fn put_one(q: *Self, item: Elem, timeout: Timeout) linksection(".ram_text") TimeoutError!void {
            if (comptime s31_fp) require_core0();
            if (q.put(&.{item}, 1, timeout) != 1)
                return error.Timeout;
        }

        pub fn put_one_from_isr(q: *Self, item: Elem, hptw: *bool) linksection(".ram_text") bool {
            if (comptime s31_fp) require_core0();
            return q.put_from_isr(&.{item}, hptw) == 1;
        }

        pub fn get(q: *Self, buffer: []Elem, target: usize, timeout: Timeout) linksection(".ram_text") usize {
            if (comptime s31_fp) require_core0();
            return @divExact(q.type_erased.get(@ptrCast(buffer), target * @sizeOf(Elem), timeout), @sizeOf(Elem));
        }

        pub fn get_one(q: *Self, timeout: Timeout) linksection(".ram_text") TimeoutError!Elem {
            if (comptime s31_fp) require_core0();
            var buf: [1]Elem = undefined;
            if (q.get(&buf, 1, timeout) != 1)
                return error.Timeout;
            return buf[0];
        }

        pub fn capacity(q: *const Self) linksection(".ram_text") usize {
            if (comptime s31_fp) require_core0();
            return @divExact(q.type_erased.buffer.len, @sizeOf(Elem));
        }
    };
}

pub fn Signal(T: type) type {
    return struct {
        const Self = @This();

        value: ?T = null,
        awaiter: ?*Task = null,

        pub fn put(s: *Self, value: T) linksection(".ram_text") void {
            if (comptime s31_fp) require_core0();
            require_task_context();
            const enabled = interrupts_enabled();
            const cs = enter_critical_section();
            defer cs.leave();

            var hptw = false;
            s.put_impl(value, &hptw);
            reschedule_if_needed(hptw, enabled);
        }

        pub fn put_from_isr(s: *Self, value: T, hptw: *bool) linksection(".ram_text") void {
            if (comptime s31_fp) require_core0();
            const cs = enter_critical_section();
            defer cs.leave();

            s.put_impl(value, hptw);
        }

        fn put_impl(s: *Self, value: T, hptw: *bool) linksection(".ram_text") void {
            assert_in_cs();
            s.value = value;
            if (s.awaiter) |awaiter| {
                make_ready(awaiter, hptw);
            }
        }

        pub fn clear(s: *Self) linksection(".ram_text") void {
            if (comptime s31_fp) require_core0();
            const cs = enter_critical_section();
            defer cs.leave();
            s.value = null;
        }

        pub fn wait(s: *Self) linksection(".ram_text") T {
            if (comptime s31_fp) require_core0();
            require_task_context();
            const cs = enter_critical_section();
            defer cs.leave();
            return s.wait_resolved(.never) catch unreachable;
        }

        pub fn wait_with_timeout(s: *Self, timeout: Timeout) linksection(".ram_text") TimeoutError!T {
            if (comptime s31_fp) require_core0();
            require_timeout_context(timeout);
            const cs = enter_critical_section();
            defer cs.leave();

            return s.wait_resolved(.init(timeout));
        }

        fn wait_resolved(s: *Self, deadline: ResolvedTimeout) linksection(".ram_text") TimeoutError!T {
            var remaining = deadline.remaining();
            while (true) {
                if (s.value) |value| {
                    s.value = null;
                    return value;
                }
                if (remaining == .expired) return error.Timeout;
                if (s.awaiter != null) fail("Signal already has a waiter");
                const task = get_current_task();
                s.awaiter = task;
                task.wait = .{ .signal = &s.awaiter };
                if (remaining.duration()) |remaining_duration| {
                    yield_from_cs(.{ .sleep = remaining_duration });
                } else {
                    yield_from_cs(.wait);
                }
                remaining = deadline.remaining();
                if (remaining == .expired) return error.Timeout;
            }
        }
    };
}

pub const DoublyLinkedList = struct {
    first: ?*Node = null,
    last: ?*Node = null,

    pub const Node = struct {
        prev: ?*Node = null,
        next: ?*Node = null,
    };

    pub fn append(ll: *DoublyLinkedList, node: *Node) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        node.prev = ll.last;
        node.next = null;
        if (ll.last) |last| {
            last.next = node;
            ll.last = node;
        } else {
            ll.first = node;
            ll.last = node;
        }
    }

    pub fn prepend(ll: *DoublyLinkedList, node: *Node) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        node.prev = null;
        if (ll.first) |first| {
            first.prev = node;
        }
        node.next = ll.first;
        if (ll.first == null) {
            ll.last = node;
        }
        ll.first = node;
    }

    pub fn pop_first(ll: *DoublyLinkedList) linksection(".ram_text") ?*Node {
        if (comptime s31_fp) require_core0();
        if (ll.first) |first| {
            ll.first = first.next;
            if (ll.last == first) {
                ll.last = null;
            }
            if (ll.first) |new_first| {
                new_first.prev = null;
            }
            return first;
        } else return null;
    }

    pub fn insert_before(ll: *DoublyLinkedList, existing_node: *Node, new_node: *Node) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        new_node.next = existing_node;
        if (existing_node.prev) |prev_node| {
            // Intermediate node.
            new_node.prev = prev_node;
            prev_node.next = new_node;
        } else {
            // First element of the list.
            new_node.prev = null;
            ll.first = new_node;
        }
        existing_node.prev = new_node;
    }

    pub fn remove(ll: *DoublyLinkedList, node: *Node) linksection(".ram_text") void {
        if (comptime s31_fp) require_core0();
        if (node.prev) |prev_node| {
            // Intermediate node.
            prev_node.next = node.next;
        } else {
            // First element of the list.
            ll.first = node.next;
        }

        if (node.next) |next_node| {
            // Intermediate node.
            next_node.prev = node.prev;
        } else {
            // Last element of the list.
            ll.last = node.prev;
        }
    }
};

test "LinkedList.doubly_linked" {
    const expect = std.testing.expect;
    const TestNode = struct {
        data: i32,
        node: DoublyLinkedList.Node = .{},
    };

    var list: DoublyLinkedList = .{};

    var n1: TestNode = .{ .data = 10 };
    var n2: TestNode = .{ .data = 20 };
    var n3: TestNode = .{ .data = 30 };
    var n4: TestNode = .{ .data = 40 };

    // 1. Build List
    list.append(&n1.node);
    list.append(&n2.node);
    list.append(&n3.node);

    // State: [10, 20, 30]
    try expect(list.first == &n1.node);
    try expect(list.last == &n3.node);
    try expect(n1.node.next == &n2.node);
    try expect(n2.node.prev == &n1.node); // Backward link check

    // 2. Remove Middle Node
    list.remove(&n2.node);

    // State: [10, 30]
    try expect(n1.node.next == &n3.node); // 10 -> 30
    try expect(n3.node.prev == &n1.node); // 30 <- 10
    try expect(list.first == &n1.node);
    try expect(list.last == &n3.node);

    // 3. Insert Before Head
    list.insert_before(&n1.node, &n4.node);

    // State: [40, 10, 30]
    try expect(list.first == &n4.node);
    try expect(n4.node.next == &n1.node); // 40 -> 10
    try expect(n1.node.prev == &n4.node); // 10 <- 40

    // 4. Remove Tail
    list.remove(&n3.node);

    // State: [40, 10]
    try expect(list.last == &n1.node);
    try expect(n1.node.next == null);
    try expect(list.first == &n4.node);

    const n4_popped = list.pop_first().?;
    try expect(n1.node.prev == null);
    try expect(n1.node.next == null);
    try expect(list.first == &n1.node);
    try expect(list.last == &n1.node);

    list.insert_before(&n1.node, n4_popped);

    try expect(list.first == &n4.node);

    // 5. Check Parent Pointer
    if (list.first) |node_ptr| {
        const head_struct: *TestNode = @fieldParentPtr("node", node_ptr);
        try expect(head_struct.data == 40);
    }
}

const TestTasks = struct {
    const middle: Priority = @fromBackingInt(2);
    const high: Priority = @fromBackingInt(3);

    fn task(priority: Priority) Task {
        return .{ .context = undefined, .stack = &.{}, .priority = priority };
    }

    fn ready(target: *Task) void {
        var hptw = false;
        make_ready(target, &hptw);
    }

    fn run(target: *Task) void {
        const caller = get_current_task();
        if (caller == target) return;
        assert(target.state == .ready);
        rtos_state.ready_queue.remove(target);
        caller.state = .ready;
        rtos_state.ready_queue.put(caller);
        target.state = .running;
        rtos_state.current_task = target;
    }

    fn block(target: *Task, action: YieldAction) void {
        ready(target);
        run(target);
        TestScheduler.yield_current(action);
    }

    fn check_ready_once(target: *Task) !void {
        try std.testing.expectEqual(.ready, target.state);
        try std.testing.expectEqual(target, rtos_state.ready_queue.pop(.none).?);
        try std.testing.expectEqual(null, rtos_state.ready_queue.pop(.none));
    }
};

test "RTOS tick expiry unlinks the first of two semaphore waiters before ISR gives" {
    if (!host_test) return error.SkipZigTest;
    var caller = TestTasks.task(TestTasks.high);
    var first = TestTasks.task(TestTasks.middle);
    var second = TestTasks.task(.lowest);
    TestScheduler.init(&caller);
    var sem: Semaphore = .init(0, 2);
    var first_waiter: PriorityWaitQueue.Waiter = .{ .task = &first };
    var second_waiter: PriorityWaitQueue.Waiter = .{ .task = &second };

    TestTasks.block(&first, .{ .sleep = .from_ticks(1) });
    TestTasks.block(&second, .wait);
    TestScheduler.register_waiter(&sem.wait_queue, &first_waiter);
    TestScheduler.register_waiter(&sem.wait_queue, &second_waiter);

    TestScheduler.tick();
    try std.testing.expectEqual(.none, first.wait);
    const isr = TestScheduler.enter_isr();
    defer isr.leave();
    var woke = false;
    sem.give_from_isr(&woke);
    try std.testing.expectEqual(.ready, second.state);
    sem.give_from_isr(&woke);
    try std.testing.expectEqual(null, sem.wait_queue.list.first);
    try std.testing.expectEqual(2, sem.current_value);
    try std.testing.expectEqual(&first, rtos_state.ready_queue.pop(.none).?);
    try std.testing.expectEqual(&second, rtos_state.ready_queue.pop(.none).?);
    try std.testing.expectEqual(null, rtos_state.ready_queue.pop(.none));
}

test "RTOS Signal timeout clears the slot before ISR put and retry" {
    if (!host_test) return error.SkipZigTest;
    var caller = TestTasks.task(TestTasks.middle);
    var driver = TestTasks.task(.lowest);
    TestScheduler.init(&caller);
    TestTasks.ready(&driver);
    var signal: Signal(u8) = .{};
    const Interleave = struct {
        fn run(context: *anyopaque, action: YieldAction) void {
            const s: *Signal(u8) = @ptrCast(@alignCast(context));
            assert(action == .sleep and s.awaiter != null);
            const waiter = s.awaiter.?;
            TestScheduler.tick();
            assert(s.awaiter == null and waiter.wait == .none);
            const isr = TestScheduler.enter_isr();
            defer isr.leave();
            var woke = false;
            s.put_from_isr(42, &woke);
            assert(!woke and s.awaiter == null);
            const queued = rtos_state.ready_queue.pop(.none);
            const duplicate = rtos_state.ready_queue.pop(.none);
            assert(queued == waiter and duplicate == null);
            rtos_state.ready_queue.put(waiter);
            TestTasks.run(waiter);
        }
    };
    TestScheduler.on_switch = .{ .context = &signal, .run = Interleave.run };
    defer TestScheduler.on_switch = null;

    try std.testing.expectError(error.Timeout, signal.wait_with_timeout(.{ .after = .from_ticks(1) }));
    try std.testing.expectEqual(42, try signal.wait_with_timeout(.non_blocking));
    try std.testing.expectError(error.Timeout, signal.wait_with_timeout(.non_blocking));
    try std.testing.expectEqual(null, signal.awaiter);
}

test "RTOS make_ready and priority change cover all scheduler states" {
    if (!host_test) return error.SkipZigTest;
    for (std.enums.values(Task.State)) |initial| {
        if (initial == .reaped) continue; // Priority changes on a reaped task are probed separately.
        var caller = TestTasks.task(TestTasks.high);
        var target = TestTasks.task(.lowest);
        TestScheduler.init(&caller);

        switch (initial) {
            .none => {},
            .ready => TestTasks.ready(&target),
            .running => {
                TestTasks.ready(&target);
                TestTasks.run(&target);
            },
            .sleep_queue_0 => TestTasks.block(&target, .{ .sleep = .from_ticks(3) }),
            .sleep_queue_1 => {
                rtos_state.current_ticks = std.math.maxInt(u32) - 1;
                TestTasks.block(&target, .{ .sleep = .from_ticks(3) });
            },
            .suspended => TestTasks.block(&target, .wait),
            .exited => detach_task(&target),
            .reaped => unreachable,
        }
        try std.testing.expectEqual(initial, target.state);

        const Resume = struct {
            fn run(context: *anyopaque, action: YieldAction) void {
                const task: *Task = @ptrCast(@alignCast(context));
                assert(action == .reschedule);
                assert(get_current_task() != task);
                TestScheduler.tick();
                TestTasks.run(task);
            }
        };
        TestScheduler.on_switch = .{ .context = &target, .run = Resume.run };
        defer TestScheduler.on_switch = null;

        change_priority(&target, TestTasks.middle);
        try std.testing.expectEqual(if (initial == .exited) .lowest else TestTasks.middle, target.priority);
        try std.testing.expectEqual(initial, target.state);
        TestScheduler.tick();
        TestTasks.ready(&target);
        TestTasks.ready(&target);
        switch (initial) {
            .running, .exited => try std.testing.expectEqual(initial, target.state),
            else => try TestTasks.check_ready_once(&target),
        }
        try std.testing.expect(!TestScheduler.has_sleepers());
    }

    var caller = TestTasks.task(.lowest);
    var reaped = TestTasks.task(.lowest);
    TestScheduler.init(&caller);
    reaped.state = .reaped;
    TestTasks.ready(&reaped);
    TestScheduler.tick();
    try std.testing.expectEqual(.reaped, reaped.state);
    try std.testing.expectEqual(null, rtos_state.ready_queue.pop(.none));
}

test "RTOS task info is logged with interrupts enabled" {
    const root = @import("root");
    if (!@hasDecl(root, "on_rtos_log")) return error.SkipZigTest;
    const Log = struct {
        var enabled = false;

        fn line() void {
            enabled = microzig.interrupt.globally_enabled();
        }
    };
    root.on_rtos_log = Log.line;
    defer root.on_rtos_log = null;
    var task = TestTasks.task(.lowest);
    TestScheduler.init(&task);
    log_task_info(&task);
    try std.testing.expectEqual(1, root.rtos_logs);
    try std.testing.expect(Log.enabled);
}

test "RTOS priority change rebuckets a sleeper before a pending tick can ready it" {
    if (comptime !host_test or !@hasDecl(microzig.radio_test, "on_unmask")) return error.SkipZigTest;
    const PendingTick = struct {
        var delivered: bool = false;
        fn run() void {
            microzig.radio_test.on_unmask = null;
            TestScheduler.tick();
            delivered = true;
        }
    };
    var caller = TestTasks.task(TestTasks.high);
    var sleeper = TestTasks.task(.lowest);
    TestScheduler.init(&caller);
    TestTasks.block(&sleeper, .{ .sleep = .from_ticks(1) });

    PendingTick.delivered = false;
    microzig.radio_test.on_unmask = PendingTick.run;
    defer microzig.radio_test.on_unmask = null;
    change_priority(&sleeper, TestTasks.middle);
    try std.testing.expect(PendingTick.delivered);
    try std.testing.expectEqual(TestTasks.middle, rtos_state.ready_queue.max_ready_priority());
    try TestTasks.check_ready_once(&sleeper);
}

test "RTOS wait queues and Signal clear sleeping and suspended registrations on wake" {
    if (!host_test) return error.SkipZigTest;
    const actions: []const YieldAction = &.{ .{ .sleep = .from_ticks(2) }, .wait };
    for (actions) |action| {
        var caller = TestTasks.task(TestTasks.high);
        var first = TestTasks.task(TestTasks.middle);
        var second = TestTasks.task(.lowest);
        TestScheduler.init(&caller);
        TestTasks.block(&first, action);
        TestTasks.block(&second, action);
        var queue: PriorityWaitQueue = .{};
        var first_waiter: PriorityWaitQueue.Waiter = .{ .task = &first };
        var second_waiter: PriorityWaitQueue.Waiter = .{ .task = &second };
        TestScheduler.register_waiter(&queue, &second_waiter);
        TestScheduler.register_waiter(&queue, &first_waiter);

        var woke = false;
        TestScheduler.tick();
        queue.wake_one(&woke);
        try std.testing.expectEqual(.none, first.wait);
        try std.testing.expectEqual(&second_waiter.node, queue.list.first);
        queue.wake_all(&woke);
        try std.testing.expectEqual(.none, second.wait);
        try std.testing.expectEqual(null, queue.list.first);
        try std.testing.expect(!TestScheduler.has_sleepers());

        TestTasks.run(&second);
        var signal: Signal(u8) = .{ .awaiter = &second };
        second.wait = .{ .signal = &signal.awaiter };
        TestScheduler.yield_current(action);
        TestScheduler.tick();
        {
            const isr = TestScheduler.enter_isr();
            defer isr.leave();
            signal.put_from_isr(7, &woke);
        }
        try std.testing.expectEqual(.none, second.wait);
        try std.testing.expectEqual(null, signal.awaiter);
        TestTasks.run(&second);
        try std.testing.expectEqual(7, try signal.wait_with_timeout(.non_blocking));
    }
}

test "RTOS sleep rechecks its absolute deadline after an ISR wake across rollover" {
    if (!host_test) return error.SkipZigTest;
    const Wake = struct {
        sleeper: *Task,
        switches: u32 = 0,

        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.switches += 1;
            TestScheduler.tick();
            if (self.switches == 1) {
                assert(action.sleep.to_ticks() == 3 and self.sleeper.state == .sleep_queue_1);
                TestTasks.ready(self.sleeper);
            } else {
                assert(action.sleep.to_ticks() == 2);
                TestScheduler.tick();
            }
            TestTasks.run(self.sleeper);
        }
    };
    var caller = TestTasks.task(TestTasks.middle);
    var driver = TestTasks.task(.lowest);
    TestScheduler.init(&caller);
    TestTasks.ready(&driver);
    rtos_state.current_ticks = std.math.maxInt(u32) - 1;
    var wake: Wake = .{ .sleeper = &caller };
    TestScheduler.on_switch = .{ .context = &wake, .run = Wake.run };
    defer TestScheduler.on_switch = null;
    sleep(.from_ticks(3));
    try std.testing.expectEqual(2, wake.switches);
    try std.testing.expectEqual(1, rtos_state.current_ticks);
    try std.testing.expect(!TestScheduler.has_sleepers());
}

test "RTOS catches up latched ticks across counter and sleep-queue rollover" {
    if (!host_test) return error.SkipZigTest;
    var caller = TestTasks.task(TestTasks.high);
    var first = TestTasks.task(.lowest);
    var second = TestTasks.task(.lowest);
    var later = TestTasks.task(.lowest);
    TestScheduler.init(&caller);
    rtos_state.current_ticks = std.math.maxInt(u32) - 2;
    const anchor: u52 = std.math.maxInt(u52) - @as(u52, alarm_period);
    rtos_state.last_tick_target = anchor;
    TestScheduler.counter = anchor;
    TestTasks.block(&first, .{ .sleep = .from_ticks(2) });
    TestTasks.block(&second, .{ .sleep = .from_ticks(4) });
    TestTasks.block(&later, .{ .sleep = .from_ticks(6) });

    const sample = anchor +% (5 * alarm_period + 1);
    TestScheduler.tick_at(sample);
    try std.testing.expectEqual(1, rtos_state.overflow_count);
    try std.testing.expectEqual(2, rtos_state.current_ticks);
    try std.testing.expectEqual(&first, rtos_state.ready_queue.pop(.none).?);
    try std.testing.expectEqual(&second, rtos_state.ready_queue.pop(.none).?);
    try std.testing.expectEqual(null, rtos_state.ready_queue.pop(.none));
    try std.testing.expect(TestScheduler.has_sleepers());

    TestScheduler.tick_at(sample);
    try std.testing.expectEqual(2, rtos_state.current_ticks);
    TestScheduler.tick_at(anchor +% (6 * alarm_period));
    try TestTasks.check_ready_once(&later);
    try std.testing.expect(!TestScheduler.has_sleepers());
}

test "RTOS leaves sleepers parked when a pending alarm samples a counter behind its last tick" {
    if (!host_test) return error.SkipZigTest;
    var caller = TestTasks.task(TestTasks.high);
    var sleeper = TestTasks.task(.lowest);
    TestScheduler.init(&caller);
    const anchor: u52 = 4 * alarm_period;
    rtos_state.last_tick_target = anchor;
    TestTasks.block(&sleeper, .{ .sleep = .from_ticks(1) });

    // A pending alarm can reach the ISR after the counter has lost bits.
    TestScheduler.tick_at(anchor - 1024);
    try std.testing.expectEqual(0, rtos_state.current_ticks);
    try std.testing.expectEqual(0, rtos_state.overflow_count);
    try std.testing.expectEqual(anchor, rtos_state.last_tick_target);
    try std.testing.expect(TestScheduler.has_sleepers());

    TestScheduler.tick_at(anchor + alarm_period);
    try std.testing.expectEqual(1, rtos_state.current_ticks);
    try TestTasks.check_ready_once(&sleeper);
}

test "guarded tick service keeps time during repeated unit 0 snapshot failures" {
    if (!host_test) return error.SkipZigTest;
    var caller = TestTasks.task(TestTasks.high);
    var sleeper = TestTasks.task(.lowest);
    TestScheduler.init(&caller);
    TestTasks.block(&sleeper, .{ .sleep = .from_ticks(3) });
    const isr = TestScheduler.enter_isr();
    defer isr.leave();
    for (1..4) |tick| {
        try std.testing.expect(service_checked_ticks(.{
            .unit0 = guard.missing_sample,
            .unit1 = @as(u52, @intCast(tick)) * alarm_period,
            .conclusive = false,
        }));
        try std.testing.expectEqual(tick, rtos_state.current_ticks);
        try std.testing.expectEqual(tick < 3, TestScheduler.has_sleepers());
    }
    try TestTasks.check_ready_once(&sleeper);
}

test "RTOS skips empty epochs when a tick gap spans multiple rollovers" {
    if (!host_test) return error.SkipZigTest;
    var caller = TestTasks.task(TestTasks.high);
    var sleeper = TestTasks.task(.lowest);
    TestScheduler.init(&caller);
    rtos_state.current_ticks = std.math.maxInt(u32) - 1;
    TestTasks.block(&sleeper, .{ .sleep = .from_ticks(3) });
    const gap: u52 = (@as(u52, 1) << 32) + 3;
    TestScheduler.tick_at(gap * alarm_period);
    try std.testing.expectEqual(2, rtos_state.overflow_count);
    try std.testing.expectEqual(1, rtos_state.current_ticks);
    try TestTasks.check_ready_once(&sleeper);
    try std.testing.expect(!TestScheduler.has_sleepers());
}

test "RTOS semaphore preserves an absolute deadline across a call boundary" {
    if (!host_test) return error.SkipZigTest;
    const Interleave = struct {
        waiter: *Task,

        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            assert(action == .sleep and action.sleep.to_ticks() == 1);
            assert(self.waiter.ticks == 2);
            TestScheduler.tick_at(2 * alarm_period);
            TestTasks.run(self.waiter);
        }
    };
    var caller = TestTasks.task(TestTasks.high);
    var driver = TestTasks.task(.lowest);
    TestScheduler.init(&caller);
    TestTasks.ready(&driver);
    var sem: Semaphore = .init(0, 1);
    var interleave: Interleave = .{ .waiter = &caller };
    TestScheduler.on_switch = .{ .context = &interleave, .run = Interleave.run };
    defer TestScheduler.on_switch = null;
    const deadline: ResolvedTimeout = .after_at(0, .from_ticks(2));
    TestScheduler.tick(); // Time advanced before the semaphore was called.
    try std.testing.expectError(error.Timeout, sem.take_until(deadline));
    sem.give();
    try std.testing.expectError(error.Timeout, sem.take_until(deadline));
    try std.testing.expect(sem.take_from_isr());
}

test "RTOS finite waits use serviced ticks while the alarm is pending" {
    if (!host_test) return error.SkipZigTest;
    const Interleave = struct {
        waiter: *Task,

        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            assert(action == .sleep and self.waiter.ticks == 2);
            assert(now_ticks() == 0);
            TestScheduler.tick_at(5 * alarm_period);
            assert(self.waiter.state == .ready and now_ticks() == 5);
            TestTasks.run(self.waiter);
        }
    };
    var caller = TestTasks.task(TestTasks.high);
    var driver = TestTasks.task(.lowest);
    TestScheduler.init(&caller);
    TestTasks.ready(&driver);
    TestScheduler.counter = 5 * alarm_period;
    var interleave: Interleave = .{ .waiter = &caller };
    TestScheduler.on_switch = .{ .context = &interleave, .run = Interleave.run };
    defer TestScheduler.on_switch = null;
    var sem: Semaphore = .init(0, 1);
    try std.testing.expectError(error.Timeout, sem.take_with_timeout(.{ .after = .from_ticks(2) }));
    try std.testing.expectEqual(.none, caller.wait);
}

test "RTOS durations use Hz with floor and phase padding" {
    for ([_]u32{ 400, 1_000, 2_000, 3_000 }, [_]u32{ 2, 5, 10, 15 }) |hz, five_ms| {
        for ([_]u32{ 1_000, 1_000_000 }) |units| {
            const five = units / 200;
            try std.testing.expectEqual(hz, Duration.from_units(units, hz, units, false).to_ticks());
            try std.testing.expectEqual(hz + 1, Duration.from_units(units, hz, units, true).to_ticks());
            try std.testing.expectEqual(five_ms, Duration.from_units(five, hz, units, false).to_ticks());
            try std.testing.expectEqual(five_ms + 1, Duration.from_units(five, hz, units, true).to_ticks());
            try std.testing.expectEqual(0, Duration.from_units(0, hz, units, false).to_ticks());
            try std.testing.expectEqual(0, Duration.from_units(0, hz, units, true).to_ticks());
        }
        try std.testing.expectEqual(0, Duration.from_units(1, hz, 1_000_000, false).to_ticks());
        try std.testing.expectEqual(2, Duration.from_units(1, hz, 1_000_000, true).to_ticks());
    }
}

test "RTOS single-shot waits cap durations that overlap the wait sentinels" {
    if (!host_test) return error.SkipZigTest;
    const slice = std.math.maxInt(u32);
    const Resume = struct {
        fn run(context: *anyopaque, action: YieldAction) void {
            const task: *Task = @ptrCast(@alignCast(context));
            assert(action == .sleep);
            assert(now_ticks() == 1 and task.ticks == 0 and task.state == .sleep_queue_1);
            TestScheduler.advance(slice - 1);
            assert(task.state == .sleep_queue_1);
            TestScheduler.tick();
            TestTasks.run(task);
        }
    };
    for ([_]u64{ slice + 1, slice + 2 }) |ticks| {
        for ([_]bool{ false, true }) |queue_wait| {
            var caller = TestTasks.task(TestTasks.high);
            var driver = TestTasks.task(.lowest);
            TestScheduler.init(&caller);
            TestTasks.ready(&driver);
            TestScheduler.tick();
            TestScheduler.on_switch = .{ .context = &caller, .run = Resume.run };
            defer TestScheduler.on_switch = null;

            if (queue_wait) {
                const cs = enter_critical_section();
                defer cs.leave();
                var queue: PriorityWaitQueue = .{};
                queue.wait(.from_ticks(ticks));
                try std.testing.expect(queue.list.first == null);
            } else {
                yield(.{ .sleep = .from_ticks(ticks) });
            }
            try std.testing.expect(!TestScheduler.has_sleepers());
        }
    }
}

test "RTOS long waits rearm slices across rollover and accept wakes in a later slice" {
    if (!host_test) return error.SkipZigTest;
    const slice = std.math.maxInt(u32);
    const start = slice - 1;
    const Operation = enum { sleep, semaphore, signal, signal_wake };
    const Resume = struct {
        task: *Task,
        operation: Operation,
        signal: *Signal(u8),
        calls: u32 = 0,

        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            assert(action == .sleep);
            const last_slice = 3;
            switch (self.calls) {
                0 => {
                    assert(now_ticks() == start and action.sleep.to_ticks() == slice);
                    TestScheduler.advance(slice - 1);
                    assert(self.task.state == .sleep_queue_1);
                    TestScheduler.tick();
                },
                1 => {
                    assert(now_ticks() == start + @as(u64, slice) and action.sleep.to_ticks() == last_slice);
                    if (self.operation == .signal_wake) {
                        TestScheduler.tick();
                        const isr = TestScheduler.enter_isr();
                        defer isr.leave();
                        var hptw = false;
                        self.signal.put_from_isr(42, &hptw);
                    } else {
                        TestScheduler.advance(@intCast(last_slice - 1));
                        assert(self.task.state == .sleep_queue_0);
                        TestScheduler.tick();
                    }
                },
                else => unreachable,
            }
            self.calls += 1;
            TestTasks.run(self.task);
        }
    };
    for (std.enums.values(Operation)) |operation| {
        var caller = TestTasks.task(TestTasks.high);
        var driver = TestTasks.task(.lowest);
        var sem: Semaphore = .init(0, 1);
        var signal: Signal(u8) = .{};
        TestScheduler.init(&caller);
        TestTasks.ready(&driver);
        rtos_state.current_ticks = start;
        const delay: u64 = slice + 3;
        const timeout: Timeout = .{ .after = .from_ticks(delay) };
        var driver_hook: Resume = .{ .task = &caller, .operation = operation, .signal = &signal };
        TestScheduler.on_switch = .{ .context = &driver_hook, .run = Resume.run };
        defer TestScheduler.on_switch = null;
        switch (operation) {
            .sleep => sleep(timeout.after),
            .semaphore => try std.testing.expectError(error.Timeout, sem.take_with_timeout(timeout)),
            .signal => try std.testing.expectError(error.Timeout, signal.wait_with_timeout(timeout)),
            .signal_wake => try std.testing.expectEqual(42, try signal.wait_with_timeout(timeout)),
        }
        const cs = enter_critical_section();
        defer cs.leave();
        const elapsed = if (operation == .signal_wake) slice + @as(u64, 1) else delay;
        try std.testing.expectEqual(start + elapsed, now_ticks());
        try std.testing.expectEqual(2, driver_hook.calls);
        try std.testing.expect(!TestScheduler.has_sleepers());
    }
}

test "RTOS finite deadline saturates below both sentinel values" {
    if (!host_test) return error.SkipZigTest;
    var caller = TestTasks.task(TestTasks.high);
    TestScheduler.init(&caller);
    const cs = enter_critical_section();
    defer cs.leave();
    const max = std.math.maxInt(u64);
    const deadline = ResolvedTimeout.after_at(max - 5, .from_ticks(10));
    try std.testing.expectEqual(max - 2, @backingInt(deadline));
    try std.testing.expectEqual(std.math.maxInt(u32), (try deadline.tick()).?.to_ticks());
}

test "RTOS timeline refresh fits one hardware day at every supported tick rate" {
    const counter_ticks_in_day = 24 * 60 * 60 * 1_000_000 * @as(u64, systimer.ticks_per_us());
    for (1..100_000) |rate| {
        const period = rounded_alarm_period(@intCast(rate));
        const interval = refresh_interval(period);
        const counter_ticks = interval * period;
        try std.testing.expect(std.math.isPowerOfTwo(interval));
        try std.testing.expect(counter_ticks <= counter_ticks_in_day);
        try std.testing.expect(counter_ticks * 2 > counter_ticks_in_day);
    }
}

test "RTOS timeline refresh samples once per crossing only when seeded and healthy" {
    if (!host_test) return error.SkipZigTest;
    const clock = @import("time.zig");
    const timeline = systimer.TestTimeline;
    const wrap: u64 = 1 << 52;
    const ticks_per_us = systimer.ticks_per_us();
    const first = (1 + @as(u64, std.math.maxInt(u32)) / timeline_refresh_ticks) * timeline_refresh_ticks;
    var caller = TestTasks.task(TestTasks.high);
    TestScheduler.init(&caller);
    timeline.reset();
    defer timeline.reset();
    rtos_state.overflow_count = @intCast((first - 1) >> 32);
    rtos_state.current_ticks = @truncate(first - 1);

    TestScheduler.tick();
    try std.testing.expectEqual(0, timeline.requests());
    timeline.set_samples(@intCast(wrap - ticks_per_us - 1), 1);
    try std.testing.expectEqual(wrap / ticks_per_us - 1, clock.get_time_since_boot().to_us());
    TestScheduler.advance(timeline_refresh_ticks - 1);
    try std.testing.expectEqual(2, timeline.requests());
    timeline.set_samples(0, ticks_per_us);
    TestScheduler.advance(2 * timeline_refresh_ticks + 1);
    try std.testing.expectEqual(4, timeline.requests());
    try std.testing.expectEqual(wrap / ticks_per_us + 3, clock.get_time_since_boot().to_us());

    timeline.set_stopped(true);
    const failed_requests = 6 + @import("systimer_read.zig").reissue_limit;
    TestScheduler.advance(timeline_refresh_ticks);
    try std.testing.expectEqual(failed_requests, timeline.requests());
    timeline.set_stopped(false);
    TestScheduler.tick();
    try std.testing.expectEqual(failed_requests, timeline.requests());
    TestScheduler.advance(timeline_refresh_ticks - 1);
    try std.testing.expectEqual(failed_requests + 2, timeline.requests());

    timeline.set_stopped(true);
    _ = clock.get_time_since_boot_for_panic();
    const requests = timeline.requests();
    timeline.set_stopped(false);
    TestScheduler.advance(timeline_refresh_ticks);
    try std.testing.expectEqual(requests, timeline.requests());
}

test "RTOS timeline refresh is armed only by an extended clock sample" {
    if (!host_test) return error.SkipZigTest;
    const clock = @import("time.zig");
    const timeline = systimer.TestTimeline;
    const unit = systimer.Unit.unit0;
    const Seed = enum { write, raw, resident, fallback };
    for (std.enums.values(Seed)) |seed| {
        var caller = TestTasks.task(TestTasks.high);
        TestScheduler.init(&caller);
        timeline.reset();
        defer timeline.reset();
        switch (seed) {
            .write => {
                unit.write(0);
                timeline.set_stopped(true);
            },
            .raw => _ = unit.read(),
            .resident => _ = unit.read_resident(),
            .fallback => _ = unit.read_or_fallback(),
        }
        const requests = timeline.requests();
        TestScheduler.advance(timeline_refresh_ticks);
        try std.testing.expectEqual(requests, timeline.requests());

        timeline.set_stopped(false);
        _ = clock.get_time_since_boot_for_panic();
        TestScheduler.advance(timeline_refresh_ticks);
        try std.testing.expectEqual(requests + 4, timeline.requests());
    }
}

test "RTOS batched queue progress passes to the next getter and putter" {
    if (!host_test) return error.SkipZigTest;
    const Interleave = struct {
        queue: *Queue(u8),
        waiter: *Task,
        putters: bool,

        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            assert(action == .wait);
            TestScheduler.tick();
            if (self.putters) {
                var out: [2]u8 = undefined;
                var woke = false;
                const count = self.queue.type_erased.get_non_blocking_from_cs(&out, &woke);
                assert(woke and count == 2 and std.mem.eql(u8, &out, &.{ 1, 2 }));
            } else {
                var woke = false;
                const isr = TestScheduler.enter_isr();
                defer isr.leave();
                const count = self.queue.put_from_isr(&.{ 1, 2 }, &woke);
                assert(woke and count == 2);
            }
            TestTasks.run(self.waiter);
        }
    };

    for ([_]bool{ false, true }) |putters| {
        var bytes: [2]u8 = undefined;
        var queue: Queue(u8) = .init(&bytes);
        var driver = TestTasks.task(.idle);
        var first = TestTasks.task(TestTasks.high);
        var second = TestTasks.task(TestTasks.middle);
        TestScheduler.init(&driver);
        TestTasks.block(&second, .wait);
        var waiter: PriorityWaitQueue.Waiter = .{ .task = &second };
        TestScheduler.register_waiter(if (putters) &queue.type_erased.putters else &queue.type_erased.getters, &waiter);
        if (putters) try queue.put_all(&.{ 1, 2 }, .non_blocking);
        TestTasks.ready(&first);
        TestTasks.run(&first);

        var interleave: Interleave = .{ .queue = &queue, .waiter = &first, .putters = putters };
        TestScheduler.on_switch = .{ .context = &interleave, .run = Interleave.run };
        defer TestScheduler.on_switch = null;
        if (putters) {
            try queue.put_one(3, .never);
        } else {
            try std.testing.expectEqual(1, try queue.get_one(.never));
        }
        try std.testing.expectEqual(.ready, second.state);

        TestTasks.run(&second);
        if (putters) {
            try queue.put_one(4, .non_blocking);
            var out: [2]u8 = undefined;
            try std.testing.expectEqual(2, queue.get(&out, 2, .non_blocking));
            try std.testing.expectEqualSlices(u8, &.{ 3, 4 }, &out);
        } else {
            try std.testing.expectEqual(2, try queue.get_one(.non_blocking));
        }
    }
}

test "RTOS join retries after a spurious wake and exit leaves a ready joiner queued once" {
    if (!host_test) return error.SkipZigTest;
    const Interleave = struct {
        target: *Task,
        caller: *Task,
        calls: usize = 0,

        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            assert(action == .wait);
            TestScheduler.tick();
            TestTasks.ready(self.caller);
            if (self.calls == 1) {
                TestTasks.run(self.caller);
                return;
            }
            TestTasks.ready(self.target);
            TestTasks.run(self.target);
            TestScheduler.yield_current(.exit);
        }
    };

    for ([_]Task.State{ .none, .ready, .sleep_queue_0, .suspended }) |state| {
        var caller = TestTasks.task(TestTasks.high);
        var target = TestTasks.task(TestTasks.middle);
        var driver = TestTasks.task(.lowest);
        TestScheduler.init(&caller);
        TestTasks.ready(&driver);
        switch (state) {
            .none => {},
            .ready => TestTasks.ready(&target),
            .sleep_queue_0 => TestTasks.block(&target, .{ .sleep = .from_ticks(1) }),
            .suspended => TestTasks.block(&target, .wait),
            else => unreachable,
        }

        var interleave: Interleave = .{ .target = &target, .caller = &caller };
        TestScheduler.on_switch = .{ .context = &interleave, .run = Interleave.run };
        defer TestScheduler.on_switch = null;
        join(&target);
        try std.testing.expectEqual(2, interleave.calls);
        join(&target);
        detach_task(&target);
        try std.testing.expectEqual(.exited, target.state);
        try std.testing.expectEqual(&caller, target.joiner);
        try std.testing.expectEqual(1, caller.claims_held);
        try std.testing.expectEqual(.none, caller.wait);
        try std.testing.expectEqual(&driver, rtos_state.ready_queue.pop(.none).?);
        try std.testing.expectEqual(null, rtos_state.ready_queue.pop(.none));
    }
}

test "RTOS target exit clears a suspended or sleeping join registration and retains the claim" {
    if (!host_test) return error.SkipZigTest;
    for ([_]YieldAction{ .wait, .{ .sleep = .from_ticks(2) } }) |action| {
        var target = TestTasks.task(TestTasks.high);
        var joiner = TestTasks.task(TestTasks.middle);
        var driver = TestTasks.task(.lowest);
        TestScheduler.init(&target);
        TestTasks.ready(&driver);
        target.joiner = &joiner;
        joiner.claims_held = 1;
        TestTasks.ready(&joiner);
        TestTasks.run(&joiner);
        joiner.wait = .{ .join = &target };
        TestScheduler.yield_current(action);
        TestScheduler.tick();
        TestScheduler.yield_current(.exit);
        try std.testing.expectEqual(.exited, target.state);
        try std.testing.expectEqual(&joiner, target.joiner);
        try std.testing.expectEqual(&joiner, get_current_task());
        try std.testing.expectEqual(.none, joiner.wait);
        try std.testing.expect(!TestScheduler.has_sleepers());
    }
}

test "RTOS detach clears unowned task registrations" {
    if (!host_test) return error.SkipZigTest;
    const Kind = enum { none, queue, signal };
    for ([_]YieldAction{ .wait, .{ .sleep = .from_ticks(3) } }) |action| {
        for (std.enums.values(Kind)) |kind| {
            var caller = TestTasks.task(TestTasks.high);
            var task = TestTasks.task(TestTasks.middle);
            var queue: PriorityWaitQueue = .{};
            var waiter: PriorityWaitQueue.Waiter = .{ .task = &task };
            var signal: Signal(u8) = .{};
            TestScheduler.init(&caller);
            TestTasks.ready(&task);
            TestTasks.run(&task);
            switch (kind) {
                .none => {},
                .queue => queue.enqueue(&waiter, null),
                .signal => {
                    signal.awaiter = &task;
                    task.wait = .{ .signal = &signal.awaiter };
                },
            }
            TestScheduler.yield_current(action);
            TestScheduler.tick();
            detach_task(&task);
            try std.testing.expectEqual(.exited, task.state);
            try std.testing.expectEqual(.none, task.wait);
            try std.testing.expectEqual(null, queue.list.first);
            try std.testing.expectEqual(null, signal.awaiter);
            try std.testing.expect(!TestScheduler.has_sleepers());
        }
    }

    var caller = TestTasks.task(TestTasks.high);
    var task = TestTasks.task(TestTasks.middle);
    TestScheduler.init(&caller);
    TestTasks.ready(&task);
    detach_task(&task);
    detach_task(&task);
    try std.testing.expectEqual(.exited, task.state);
    try std.testing.expectEqual(null, rtos_state.ready_queue.pop(.none));
}

const WakeKind = enum { wait_queue, broadcast, semaphore, mutex, queue_get, queue_put, signal };

test "RTOS detach drops an unconsumed synchronization wake" {
    if (!host_test) return error.SkipZigTest;
    for (std.enums.values(WakeKind)) |kind| try check_woken_task_removal(kind);
}

fn check_woken_task_removal(kind: WakeKind) !void {
    var caller = TestTasks.task(TestTasks.high);
    var first = TestTasks.task(TestTasks.middle);
    TestScheduler.init(&caller);

    var sem: Semaphore = .init(0, 1);
    var mutex: Mutex = .{};
    var buffer: [2]u8 = undefined;
    var queue: TypeErasedQueue = .init(&buffer);
    var standalone: PriorityWaitQueue = .{};
    var signal: Signal(u8) = .{};
    const wait_queue = switch (kind) {
        .wait_queue, .broadcast, .signal => &standalone,
        .semaphore => &sem.wait_queue,
        .mutex => &mutex.state.wait_queue,
        .queue_get => &queue.getters,
        .queue_put => &queue.putters,
    };
    if (kind == .mutex) mutex.lock();
    if (kind == .queue_put) try std.testing.expectEqual(2, queue.put(&.{ 1, 2 }, 2, .non_blocking));

    var first_waiter: PriorityWaitQueue.Waiter = .{ .task = &first };
    TestTasks.block(&first, .wait);
    if (kind == .signal) {
        signal.awaiter = &first;
        first.wait = .{ .signal = &signal.awaiter };
    } else {
        wait_queue.enqueue(&first_waiter, if (kind == .mutex) &mutex.state else null);
    }

    var item: [1]u8 = undefined;
    var hptw = false;
    switch (kind) {
        .wait_queue => standalone.wake_one(&hptw),
        .broadcast => standalone.wake_all(&hptw),
        .signal => signal.put(1),
        .semaphore => sem.give(),
        .mutex => mutex.unlock(),
        .queue_get => try std.testing.expectEqual(1, queue.put(&.{1}, 1, .non_blocking)),
        .queue_put => try std.testing.expectEqual(1, queue.get(&item, 1, .non_blocking)),
    }
    try std.testing.expectEqual(.ready, first.state);
    try std.testing.expectEqual(.none, first.wait);
    detach_task(&first);
    try std.testing.expectEqual(.exited, first.state);
    try std.testing.expectEqual(null, rtos_state.ready_queue.pop(.none));
}

test "RTOS detach leaves an unrelated semaphore waiter parked" {
    if (!host_test) return error.SkipZigTest;
    var caller = TestTasks.task(TestTasks.high);
    var first = TestTasks.task(TestTasks.middle);
    var second = TestTasks.task(.lowest);
    var sem: Semaphore = .init(0, 2);
    TestScheduler.init(&caller);
    TestTasks.block(&first, .wait);
    TestTasks.block(&second, .wait);
    var first_waiter: PriorityWaitQueue.Waiter = .{ .task = &first };
    var second_waiter: PriorityWaitQueue.Waiter = .{ .task = &second };
    sem.wait_queue.enqueue(&first_waiter, null);
    sem.wait_queue.enqueue(&second_waiter, null);

    sem.give();
    detach_task(&first);
    try std.testing.expectEqual(.suspended, second.state);
    try std.testing.expectEqual(1, sem.current_value);
    sem.give();
    try TestTasks.check_ready_once(&second);
}

fn park_mutex_waiter(mutex: *Mutex, waiter: *PriorityWaitQueue.Waiter, action: YieldAction) void {
    TestTasks.block(waiter.task, action);
    mutex.state.wait_queue.enqueue(waiter, &mutex.state);
}

test "RTOS exact inheritance retains an equal-priority waiter until detach and dispatches a peer" {
    if (!host_test) return error.SkipZigTest;
    var owner = TestTasks.task(TestTasks.high);
    var donor = TestTasks.task(TestTasks.high);
    var peer = TestTasks.task(TestTasks.middle);
    TestScheduler.init(&owner);
    var mutex: Mutex = .{};
    mutex.lock();
    var waiter: PriorityWaitQueue.Waiter = .{ .task = &donor };
    park_mutex_waiter(&mutex, &waiter, .wait);
    TestTasks.ready(&peer);

    const Dispatch = struct {
        owner: *Task,
        peer: *Task,
        ran: bool = false,

        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            assert(action == .reschedule and get_current_task() == self.peer);
            self.ran = true;
            TestTasks.run(self.owner);
        }
    };
    var dispatch: Dispatch = .{ .owner = &owner, .peer = &peer };
    TestScheduler.on_switch = .{ .context = &dispatch, .run = Dispatch.run };
    defer TestScheduler.on_switch = null;
    change_priority(&owner, .lowest);
    try std.testing.expectEqual(TestTasks.high, owner.priority);
    try std.testing.expect(!dispatch.ran);
    detach_task(&donor);
    try std.testing.expectEqual(.lowest, owner.priority);
    try std.testing.expect(dispatch.ran);
}

fn check_two_mutex_release_order(first_release: usize) !void {
    var owner = TestTasks.task(TestTasks.high);
    var donors = [_]Task{ TestTasks.task(TestTasks.high), TestTasks.task(TestTasks.middle) };
    var mutexes: [2]Mutex = @splat(.{});
    TestScheduler.init(&owner);
    for (&mutexes) |*mutex| mutex.lock();
    var waiters = [_]PriorityWaitQueue.Waiter{ .{ .task = &donors[0] }, .{ .task = &donors[1] } };
    for (&mutexes, &waiters) |*mutex, *waiter| park_mutex_waiter(mutex, waiter, .wait);

    change_priority(&owner, .lowest);
    try std.testing.expectEqual(TestTasks.high, owner.priority);
    // Defer dispatch so the host can inspect the old owner immediately after unlock.
    const cs = enter_critical_section();
    defer cs.leave();
    const last_release = 1 - first_release;
    mutexes[first_release].unlock();
    try std.testing.expectEqual(donors[last_release].priority, owner.priority);
    mutexes[last_release].unlock();
    try std.testing.expectEqual(.lowest, owner.priority);
    try std.testing.expect(TestScheduler.switch_pending);
}

test "RTOS exact inheritance releases the higher donation first" {
    if (!host_test) return error.SkipZigTest;
    try check_two_mutex_release_order(0);
}

test "RTOS exact inheritance releases the lower donation first" {
    if (!host_test) return error.SkipZigTest;
    try check_two_mutex_release_order(1);
}

fn check_two_mutex_waiter_departure(timeout: bool) !void {
    for ([_]bool{ false, true }) |departing_is_highest| {
        const departing_priority = if (departing_is_highest) TestTasks.high else TestTasks.middle;
        const staying_priority = if (departing_is_highest) TestTasks.middle else TestTasks.high;
        var owner = TestTasks.task(.lowest);
        var departing = TestTasks.task(.lowest);
        var staying = TestTasks.task(.lowest);
        var first: Mutex = .{};
        var second: Mutex = .{};
        TestScheduler.init(&owner);
        first.lock();
        second.lock();
        var first_waiter: PriorityWaitQueue.Waiter = .{ .task = &departing };
        var second_waiter: PriorityWaitQueue.Waiter = .{ .task = &staying };
        park_mutex_waiter(&first, &first_waiter, if (timeout) .{ .sleep = .from_ticks(1) } else .wait);
        park_mutex_waiter(&second, &second_waiter, .wait);
        change_priority(&departing, departing_priority);
        change_priority(&staying, staying_priority);
        try std.testing.expectEqual(TestTasks.high, owner.priority);
        if (timeout) TestScheduler.tick() else detach_task(&departing);
        try std.testing.expectEqual(.none, departing.wait);
        try std.testing.expectEqual(staying_priority, owner.priority);
    }
}

test "RTOS exact inheritance recomputes both locks after waiter timeout" {
    if (!host_test) return error.SkipZigTest;
    try check_two_mutex_waiter_departure(true);
}

test "RTOS exact inheritance recomputes both locks after waiter detach" {
    if (!host_test) return error.SkipZigTest;
    try check_two_mutex_waiter_departure(false);
}

test "RTOS exact inheritance propagates increases and decreases through a mutex chain" {
    if (!host_test) return error.SkipZigTest;
    var a = TestTasks.task(.lowest);
    var b = TestTasks.task(.lowest);
    var c = TestTasks.task(.lowest);
    var m1: Mutex = .{};
    var m2: Mutex = .{};
    var other: Mutex = .{};
    TestScheduler.init(&a);
    m1.lock();
    other.lock();
    TestTasks.ready(&b);
    TestTasks.run(&b);
    m2.lock();
    var bw: PriorityWaitQueue.Waiter = .{ .task = &b };
    var cw: PriorityWaitQueue.Waiter = .{ .task = &c };
    park_mutex_waiter(&m1, &bw, .wait);
    park_mutex_waiter(&m2, &cw, .wait);

    change_priority(&c, TestTasks.high);
    try std.testing.expectEqual(TestTasks.high, b.priority);
    try std.testing.expectEqual(TestTasks.high, a.priority);
    change_priority(&c, TestTasks.middle);
    try std.testing.expectEqual(TestTasks.middle, b.priority);
    try std.testing.expectEqual(TestTasks.middle, a.priority);
}

test "RTOS exact inheritance on acquisition includes waiters left queued by release" {
    if (!host_test) return error.SkipZigTest;
    var previous = TestTasks.task(.lowest);
    var highest = TestTasks.task(.lowest);
    var remaining = TestTasks.task(.lowest);
    var mutex: Mutex = .{};
    TestScheduler.init(&previous);
    mutex.lock();
    var highest_waiter: PriorityWaitQueue.Waiter = .{ .task = &highest };
    var remaining_waiter: PriorityWaitQueue.Waiter = .{ .task = &remaining };
    park_mutex_waiter(&mutex, &highest_waiter, .wait);
    park_mutex_waiter(&mutex, &remaining_waiter, .wait);
    change_priority(&highest, TestTasks.high);
    change_priority(&remaining, TestTasks.middle);

    const cs = enter_critical_section();
    defer cs.leave();
    mutex.unlock();
    try std.testing.expectEqual(.ready, highest.state);
    try std.testing.expectEqual(.suspended, remaining.state);
    mutex.lock();
    try std.testing.expectEqual(TestTasks.middle, previous.priority);
    mutex.unlock();
}

test "RTOS exact inheritance restores the donation after a temporary base increase" {
    if (!host_test) return error.SkipZigTest;
    var owner = TestTasks.task(.lowest);
    var donor = TestTasks.task(.lowest);
    var mutex: Mutex = .{};
    TestScheduler.init(&owner);
    mutex.lock();
    var waiter: PriorityWaitQueue.Waiter = .{ .task = &donor };
    park_mutex_waiter(&mutex, &waiter, .wait);
    change_priority(&donor, TestTasks.middle);
    try std.testing.expectEqual(TestTasks.middle, owner.priority);
    change_priority(&owner, TestTasks.high);
    try std.testing.expectEqual(TestTasks.high, owner.priority);
    change_priority(&owner, .lowest);
    try std.testing.expectEqual(TestTasks.middle, owner.priority);
}

test "RTOS exact inheritance drops external donations from a mutex wait cycle" {
    if (!host_test) return error.SkipZigTest;
    var driver = TestTasks.task(TestTasks.high);
    var a = TestTasks.task(.lowest);
    var b = TestTasks.task(TestTasks.middle);
    var donor = TestTasks.task(.lowest);
    var m1: Mutex = .{};
    var m2: Mutex = .{};
    TestScheduler.init(&driver);
    TestTasks.ready(&a);
    TestTasks.ready(&b);
    TestTasks.run(&a);
    m1.lock();
    TestTasks.run(&b);
    m2.lock();
    var bw: PriorityWaitQueue.Waiter = .{ .task = &b };
    var aw: PriorityWaitQueue.Waiter = .{ .task = &a };
    var dw: PriorityWaitQueue.Waiter = .{ .task = &donor };
    park_mutex_waiter(&m1, &bw, .wait);
    park_mutex_waiter(&m2, &aw, .wait);
    park_mutex_waiter(&m1, &dw, .{ .sleep = .from_ticks(1) });
    change_priority(&donor, TestTasks.high);
    try std.testing.expectEqual(TestTasks.high, a.priority);
    try std.testing.expectEqual(TestTasks.high, b.priority);
    TestScheduler.tick();
    try std.testing.expectEqual(TestTasks.middle, a.priority);
    try std.testing.expectEqual(TestTasks.middle, b.priority);
}

test "portable PHY exact inheritance keeps its reserved base through mutex handoff and release" {
    if (!host_test or !portable_phy) return error.SkipZigTest;
    var owner = TestTasks.task(.lowest);
    var phy = TestTasks.task(.lowest);
    var other = TestTasks.task(.lowest);
    var first: Mutex = .{};
    var second: Mutex = .{};
    TestScheduler.init(&owner);
    first.lock();
    second.lock();
    var phy_waiter: PriorityWaitQueue.Waiter = .{ .task = &phy };
    var other_waiter: PriorityWaitQueue.Waiter = .{ .task = &other };
    park_mutex_waiter(&first, &phy_waiter, .wait);
    park_mutex_waiter(&second, &other_waiter, .wait);
    change_priority(&other, TestTasks.middle);
    reserve_phy_priority(&phy);
    try std.testing.expectEqual(phy_priority, owner.priority);
    {
        const cs = enter_critical_section();
        defer cs.leave();
        first.unlock();
    }
    try std.testing.expectEqual(TestTasks.middle, owner.priority);
    TestTasks.run(&phy);
    first.lock();
    first.unlock();
    try std.testing.expectEqual(phy_priority, phy.priority);
}

test "RTOS a mutex waiter's priority change updates the owner's inherited priority" {
    if (!host_test) return error.SkipZigTest;
    var owner = TestTasks.task(.lowest);
    var waiter_task = TestTasks.task(TestTasks.middle);
    var mutex: Mutex = .{};
    TestScheduler.init(&owner);
    mutex.lock();
    TestTasks.block(&waiter_task, .wait);
    var waiter: PriorityWaitQueue.Waiter = .{ .task = &waiter_task };
    {
        const cs = enter_critical_section();
        defer cs.leave();
        mutex.state.wait_queue.enqueue(&waiter, &mutex.state);
    }
    try std.testing.expectEqual(TestTasks.middle, owner.priority);

    // Raised waiter: the owner inherits the new priority, so a task between
    // the old and the new priority cannot keep it from releasing the lock.
    change_priority(&waiter_task, TestTasks.high);
    try std.testing.expectEqual(TestTasks.high, owner.priority);
    try std.testing.expectEqual(Priority.lowest, owner.base_priority.?);

    // Lowered waiter: the owner gives the inheritance back.
    change_priority(&waiter_task, TestTasks.middle);
    try std.testing.expectEqual(TestTasks.middle, owner.priority);
    change_priority(&waiter_task, .lowest);
    try std.testing.expectEqual(Priority.lowest, owner.priority);

    detach_task(&waiter_task);
    mutex.unlock();
    try std.testing.expectEqual(Priority.lowest, owner.priority);
    try std.testing.expectEqual(null, owner.owned_mutexes);
}

test "RTOS contended mutex timeout and detach recompute to the remaining waiter and then base" {
    if (!host_test) return error.SkipZigTest;
    const Interleave = struct {
        owner: *Task,
        waiter: *Task,

        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            assert(action == .sleep and get_current_task() == self.owner);
            assert(self.owner.priority == TestTasks.high);
            TestScheduler.tick();
            assert(self.owner.priority == TestTasks.middle);
            TestTasks.run(self.waiter);
        }
    };

    var owner = TestTasks.task(.lowest);
    var other_waiter = TestTasks.task(TestTasks.middle);
    var timed_waiter = TestTasks.task(TestTasks.high);
    var mutex: Mutex = .{};
    TestScheduler.init(&owner);
    mutex.lock();
    var waiter: PriorityWaitQueue.Waiter = .{ .task = &other_waiter };
    park_mutex_waiter(&mutex, &waiter, .wait);
    TestTasks.ready(&timed_waiter);
    TestTasks.run(&timed_waiter);

    var interleave: Interleave = .{ .owner = &owner, .waiter = &timed_waiter };
    TestScheduler.on_switch = .{ .context = &interleave, .run = Interleave.run };
    defer TestScheduler.on_switch = null;
    try std.testing.expectError(error.Timeout, mutex.lock_with_timeout(.{ .after = .from_ticks(1) }));
    try std.testing.expectEqual(TestTasks.middle, owner.priority);

    TestScheduler.yield_current(.wait);
    change_priority(&owner, .lowest);
    try std.testing.expectEqual(TestTasks.middle, owner.priority);
    detach_task(&other_waiter);
    mutex.unlock();
    try std.testing.expectEqual(.lowest, owner.priority);
    try std.testing.expectEqual(null, owner.owned_mutexes);
}

test "RTOS reap publishes the terminal state before releasing allocation with recorded alignment" {
    if (!host_test) return error.SkipZigTest;
    const Reaper = struct {
        task: *Task,
        freed: bool = false,
        const vtable: std.mem.Allocator.VTable = .{
            .alloc = std.mem.Allocator.noAlloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        };

        fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            assert(microzig.interrupt.globally_enabled());
            assert(self.task.state == .reaped and self.task.joiner == null and alignment == .@"32");
            assert(get_current_task().claims_held == 0);
            TestScheduler.tick();
            std.testing.allocator.rawFree(memory, alignment, address);
            self.freed = true;
        }
    };

    for ([_]bool{ false, true }) |claimed| {
        var caller = TestTasks.task(.lowest);
        TestScheduler.init(&caller);
        const mem = try std.testing.allocator.alignedAlloc(u8, .@"32", @sizeOf(Task) + 32);
        const task: *Task = @ptrCast(mem.ptr);
        task.* = TestTasks.task(.lowest);
        task.stack = mem[@sizeOf(Task)..];
        task.allocation_alignment = .@"32";

        detach_task(task);
        var reaper: Reaper = .{ .task = task };
        const allocator: std.mem.Allocator = .{ .ptr = &reaper, .vtable = &Reaper.vtable };
        if (claimed) wait_and_free(allocator, task) else free_exited_task(allocator, task);
        try std.testing.expect(reaper.freed);
    }
}

test "RTOS invalid scheduler entry points panic" {
    const root = @import("root");
    if (!@hasDecl(root, "stop_panic_runner")) return error.SkipZigTest;
    const Call = enum {
        join,
        detach,
        free,
        wait_and_free,
        change_priority,
        signal,
        exit,
        sleep,
        mutex,
        semaphore,
        put,
        put_front,
        get,
        queue_wait,
    };
    var args = std.mem.splitScalar(u8, root.scenario, ':');
    const call = std.meta.stringToEnum(Call, args.next().?) orelse return error.InvalidTestScenario;
    const state = args.next().?;
    var caller = TestTasks.task(TestTasks.high);
    var other = TestTasks.task(TestTasks.middle);
    var target = TestTasks.task(.lowest);
    var signal: Signal(u8) = .{};
    TestScheduler.init(&caller);

    var subject = &target;
    if (std.mem.eql(u8, state, "isr") or std.mem.eql(u8, state, "masked")) {
        if (call != .detach) detach_task(&target);
    } else if (std.mem.eql(u8, state, "owns_mutex")) {
        TestTasks.ready(&target);
        TestTasks.run(&target);
        var mutex: Mutex = .{};
        mutex.lock();
        if (call == .detach) TestTasks.run(&caller);
    } else if (std.mem.startsWith(u8, state, "owns_claim")) {
        // The holder can be registered, woken but not resumed, or done
        // with join. All three keep the claim until the target is reaped.
        subject = &other;
        if (std.mem.eql(u8, state, "owns_claim_returned")) detach_task(&target);
        TestTasks.ready(&other);
        TestTasks.run(&other);
        if (target.state == .exited) {
            join(&target);
            if (call == .detach) TestTasks.run(&caller);
        } else {
            const Park = struct {
                fn detach_while_joining(context: *anyopaque, action: YieldAction) void {
                    const holder: *Task = @ptrCast(@alignCast(context));
                    assert(action == .wait);
                    TestScheduler.tick();
                    const wake = std.mem.eql(u8, @import("root").scenario, "detach:owns_claim_ready");
                    if (wake) TestTasks.ready(holder);
                    detach_task(holder);
                    TestTasks.run(holder);
                }
            };
            TestScheduler.on_switch = .{ .context = &other, .run = Park.detach_while_joining };
            join(&target);
            return error.JoinReturned;
        }
    } else if (std.mem.eql(u8, state, "claimed_wait")) {
        // The caller takes over while the first joiner is still registered.
        TestTasks.ready(&other);
        TestTasks.run(&other);
        target.joiner = &other;
        other.claims_held = 1;
        other.wait = .{ .join = &target };
        TestScheduler.yield_current(.wait);
    } else if (std.mem.eql(u8, state, "claimed_exit")) {
        detach_task(&target);
        TestTasks.ready(&other);
        TestTasks.run(&other);
        join(&target);
        TestTasks.run(&caller);
    } else switch (std.meta.stringToEnum(Task.State, state) orelse return error.InvalidTestScenario) {
        .none, .running => {},
        .ready => TestTasks.ready(&target),
        .sleep_queue_0 => TestTasks.block(&target, .{ .sleep = .from_ticks(2) }),
        .suspended => TestTasks.block(&target, .wait),
        .reaped => target.state = .reaped,
        else => return error.InvalidTestScenario,
    }
    if (call == .signal and !std.mem.eql(u8, state, "isr")) {
        signal.awaiter = &target;
        target.wait = .{ .signal = &signal.awaiter };
    }

    TestScheduler.tick();
    const task = if (std.mem.eql(u8, state, "running")) &caller else subject;
    if (std.mem.eql(u8, state, "isr")) microzig.radio_test.in_isr = true;
    const cs = if (std.mem.eql(u8, state, "masked")) enter_critical_section() else null;
    defer if (cs) |section| section.leave();
    var queue_buffer: [1]u8 = .{0};
    var queue: TypeErasedQueue = .init(&queue_buffer);
    var mutex: Mutex = .{};
    var semaphore: Semaphore = .init(1, 1);
    switch (call) {
        .join => join(task),
        .detach => detach_task(task),
        .free => free_exited_task(std.testing.allocator, task),
        .wait_and_free => wait_and_free(std.testing.allocator, task),
        .change_priority => change_priority(task, TestTasks.middle),
        .signal => _ = try signal.wait_with_timeout(.never),
        .exit => {
            if (in_isr()) yield(.exit) else TestScheduler.yield_current(.exit);
        },
        .sleep => sleep(.from_ticks(0)),
        .mutex => try mutex.lock_with_timeout(.never),
        .semaphore => try semaphore.take_with_timeout(.never),
        .put => _ = queue.put(&.{1}, 1, .never),
        .put_front => _ = queue.put_front(&.{1}, .never),
        .get => _ = queue.get(&queue_buffer, 1, .never),
        .queue_wait => {
            const wait_cs = enter_critical_section();
            defer wait_cs.leave();
            queue.getters.wait(.from_ticks(0));
        },
    }
}

test "RTOS public duration conversions follow the configured rate" {
    if (!@hasDecl(microzig, "rtos_test_tick_hz")) return error.SkipZigTest;
    const hz = microzig.rtos_test_tick_hz;
    try std.testing.expectEqual(hz, Duration.tick_hz);
    try std.testing.expectEqual(hz, Duration.from_s(1).to_ticks());
    try std.testing.expectEqual(hz, Duration.from_ms(1000).to_ticks());
    try std.testing.expectEqual(hz, Duration.from_us(1_000_000).to_ticks());
    try std.testing.expectEqual(hz + 1, Duration.from_ms_at_least(1000).to_ticks());
    try std.testing.expectEqual(hz + 1, Duration.from_us_at_least(1_000_000).to_ticks());
    try std.testing.expectEqual(0, Duration.from_ms(0).to_ticks());
    try std.testing.expectEqual(0, Duration.from_us(0).to_ticks());
    try std.testing.expectEqual(0, Duration.from_ms_at_least(0).to_ticks());
    try std.testing.expectEqual(0, Duration.from_us_at_least(0).to_ticks());
    const max_count = std.math.maxInt(u32);
    const scaled = @as(u64, max_count) * hz;
    try std.testing.expectEqual(scaled, Duration.from_s(max_count).to_ticks());
    try std.testing.expectEqual(scaled / 1_000, Duration.from_ms(max_count).to_ticks());
    try std.testing.expectEqual(scaled / 1_000_000, Duration.from_us(max_count).to_ticks());
    try std.testing.expectEqual((scaled - 1) / 1_000 + 2, Duration.from_ms_at_least(max_count).to_ticks());
    try std.testing.expectEqual((scaled - 1) / 1_000_000 + 2, Duration.from_us_at_least(max_count).to_ticks());
}

test "RTOS wait_and_free joins and reaps targets from each live state" {
    if (!host_test) return error.SkipZigTest;
    const Interleave = struct {
        target: *Task,
        fn task_entry() void {}
        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            assert(action == .wait);
            TestScheduler.tick();
            TestTasks.ready(self.target);
            TestTasks.run(self.target);
            TestScheduler.yield_current(.exit);
        }
    };

    for ([_]Task.State{ .none, .ready, .sleep_queue_0, .suspended }) |state| {
        var accounting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const allocator = accounting.allocator();
        var caller = TestTasks.task(TestTasks.high);
        var driver = TestTasks.task(.lowest);
        TestScheduler.init(&caller);
        TestTasks.ready(&driver);
        const target = try task_prepare.prepare_task(allocator, Interleave.task_entry, .{}, .{
            .priority = TestTasks.middle,
        }, @returnAddress());
        switch (state) {
            .none => {},
            .ready => TestTasks.ready(target),
            .sleep_queue_0 => TestTasks.block(target, .{ .sleep = .from_ticks(1) }),
            .suspended => TestTasks.block(target, .wait),
            else => unreachable,
        }
        var interleave: Interleave = .{ .target = target };
        TestScheduler.on_switch = .{ .context = &interleave, .run = Interleave.run };
        defer TestScheduler.on_switch = null;
        wait_and_free(allocator, target);
        try std.testing.expectEqual(1, accounting.deallocations);
        try std.testing.expectEqual(accounting.allocated_bytes, accounting.freed_bytes);
        try std.testing.expectEqual(0, caller.claims_held);
        try std.testing.expectEqual(.none, caller.wait);
    }
}

test "RTOS detach dispatches a ready task after lowering the running mutex owner" {
    if (!host_test) return error.SkipZigTest;
    var owner = TestTasks.task(.lowest);
    var next = TestTasks.task(TestTasks.middle);
    var blocked = TestTasks.task(TestTasks.high);
    var mutex: Mutex = .{};
    TestScheduler.init(&owner);
    mutex.lock();
    TestTasks.block(&blocked, .{ .sleep = .from_ticks(2) });
    var waiter: PriorityWaitQueue.Waiter = .{ .task = &blocked };
    mutex.state.wait_queue.enqueue(&waiter, &mutex.state);
    TestTasks.ready(&next);
    TestScheduler.tick();

    const Dispatch = struct {
        owner: *Task,
        expected: *Task,
        ran: bool = false,
        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            assert(action == .reschedule and get_current_task() == self.expected);
            self.ran = true;
            TestTasks.run(self.owner);
        }
    };
    var dispatch: Dispatch = .{ .owner = &owner, .expected = &next };
    TestScheduler.on_switch = .{ .context = &dispatch, .run = Dispatch.run };
    defer TestScheduler.on_switch = null;
    detach_task(&blocked);
    try std.testing.expect(dispatch.ran);
    try std.testing.expectEqual(.lowest, owner.priority);
    try std.testing.expectEqual(null, mutex.state.wait_queue.list.first);
    mutex.unlock();
}

test "RTOS queue partial transfers keep their minimum and deadline under an outer guard" {
    if (!host_test) return error.SkipZigTest;
    const Mode = enum { cooperative, masked_timeout, masked_success };
    const Peer = struct {
        queue: *TypeErasedQueue,
        caller: *Task,
        put: bool,
        mode: Mode,

        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            switch (self.mode) {
                .cooperative => assert(action == .reschedule and !TestScheduler.switch_pending),
                .masked_timeout => assert(action == .sleep and TestScheduler.switch_pending),
                .masked_success => assert(action == .wait and TestScheduler.switch_pending),
            }
            if (self.mode != .masked_success) TestScheduler.tick();
            if (self.put) {
                var data: [1]u8 = undefined;
                const n = self.queue.get(&data, 1, .non_blocking);
                assert(n == 1 and data[0] == 1);
            } else {
                var woke = false;
                const isr = TestScheduler.enter_isr();
                defer isr.leave();
                const n = self.queue.put_from_isr(&.{2}, &woke);
                assert(n == 1 and !woke);
            }
            TestTasks.run(self.caller);
        }
    };
    for (std.enums.values(Mode)) |mode| {
        for ([_]bool{ false, true }) |put| {
            var caller = TestTasks.task(.lowest);
            var peer = TestTasks.task(TestTasks.high);
            TestScheduler.init(&caller);
            var storage: [1]u8 = undefined;
            var queue: Queue(u8) = .init(&storage);
            if (!put) try queue.put_one(1, .non_blocking);
            TestTasks.block(&peer, .wait);
            var waiter: PriorityWaitQueue.Waiter = .{ .task = &peer };
            const raw = &queue.type_erased;
            TestScheduler.register_waiter(if (put) &raw.getters else &raw.putters, &waiter);
            var interleave: Peer = .{ .queue = raw, .caller = &caller, .put = put, .mode = mode };
            TestScheduler.on_switch = .{ .context = &interleave, .run = Peer.run };
            defer TestScheduler.on_switch = null;
            const outer = if (mode == .cooperative) null else enter_critical_section();
            defer if (outer) |section| section.leave();

            const deadline: Timeout = if (mode == .masked_success) .never else .{ .after = .from_ticks(1) };
            if (put) {
                if (mode == .masked_success) {
                    try queue.put_all(&.{ 1, 2 }, deadline);
                    try std.testing.expectEqual(2, try queue.get_one(.non_blocking));
                } else {
                    try std.testing.expectEqual(1, queue.put(&.{ 1, 2 }, 2, deadline));
                    try std.testing.expectEqual(0, raw.len);
                }
            } else {
                var out: [2]u8 = undefined;
                try std.testing.expectEqual(@as(usize, if (mode == .masked_success) 2 else 1), queue.get(&out, 2, deadline));
                try std.testing.expectEqual(1, out[0]);
                try std.testing.expectEqual(2, if (mode == .masked_success) out[1] else raw.gettable_slice().?[0]);
            }
        }
    }
}

test "RTOS mixed putters skip an oversized front waiter and hand off on repark" {
    if (!host_test) return error.SkipZigTest;
    const Peer = struct {
        queue: *TypeErasedQueue,
        front: *Task,
        small: *PriorityWaitQueue.Waiter,
        spurious: bool,
        masked: bool,
        calls: usize = 0,

        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            assert(action == .wait and self.front.wait.queue.waiter.min_progress == 2);
            self.calls += 1;
            assert(TestScheduler.switch_pending == (self.masked and self.calls == 2));
            if (self.masked and self.calls == 2) assert(get_current_task() == self.small.task);
            var data: [1]u8 = undefined;
            var woke = false;
            const n = self.queue.get_non_blocking_from_cs(&data, &woke);
            assert(n == 1);
            if (self.calls == 1 and self.spurious) {
                assert(!woke and self.front.state == .suspended);
                TestScheduler.register_waiter(&self.queue.putters, self.small);
                TestTasks.ready(self.front);
            } else {
                assert(self.small.task.wait == .none);
                if (self.calls == 1) {
                    assert(woke and self.front.state == .suspended);
                    const rest = self.queue.get_non_blocking_from_cs(&data, &woke);
                    assert(rest == 1);
                }
                assert(self.front.state == .ready);
            }
            TestTasks.run(self.front);
        }
    };
    for ([_]enum { ordinary, spurious, masked }{ .ordinary, .spurious, .masked }) |mode| {
        const spurious = mode != .ordinary;
        const masked = mode == .masked;
        var driver = TestTasks.task(.idle);
        var front = TestTasks.task(if (masked) TestTasks.middle else TestTasks.high);
        var small = TestTasks.task(if (masked) TestTasks.high else TestTasks.middle);
        TestScheduler.init(&driver);
        TestTasks.block(&small, .wait);
        var storage: [2]u8 = undefined;
        var queue: TypeErasedQueue = .init(&storage);
        try std.testing.expectEqual(2, queue.put(&.{ 1, 2 }, 2, .non_blocking));
        var waiter: PriorityWaitQueue.Waiter = .{ .task = &small };
        if (!spurious) TestScheduler.register_waiter(&queue.putters, &waiter);
        TestTasks.ready(&front);
        TestTasks.run(&front);
        var interleave: Peer = .{ .queue = &queue, .front = &front, .small = &waiter, .spurious = spurious, .masked = masked };
        TestScheduler.on_switch = .{ .context = &interleave, .run = Peer.run };
        defer TestScheduler.on_switch = null;
        const outer = if (masked) enter_critical_section() else null;
        defer if (outer) |section| section.leave();
        try std.testing.expect(queue.put_front(&.{ 3, 4 }, .never));
        try std.testing.expectEqual(if (spurious) @as(usize, 2) else 1, interleave.calls);
        try std.testing.expectEqual(.ready, small.state);
    }
}

test "RTOS an ISR wake reports disinheritance below an already-ready task" {
    if (!host_test) return error.SkipZigTest;
    for ([_]YieldAction{ .wait, .{ .sleep = .from_ticks(2) } }) |action| {
        const next_priority: Priority = @fromBackingInt(5);
        const retained: Priority = @fromBackingInt(4);
        var owner = TestTasks.task(.lowest);
        var donor = TestTasks.task(next_priority);
        var remaining = TestTasks.task(retained);
        var next = TestTasks.task(next_priority);
        TestScheduler.init(&owner);
        var mutex: Mutex = .{};
        mutex.lock();
        TestTasks.block(&donor, action);
        TestTasks.block(&remaining, .wait);
        var donor_waiter: PriorityWaitQueue.Waiter = .{ .task = &donor };
        var remaining_waiter: PriorityWaitQueue.Waiter = .{ .task = &remaining };
        mutex.state.wait_queue.enqueue(&donor_waiter, &mutex.state);
        mutex.state.wait_queue.enqueue(&remaining_waiter, &mutex.state);
        TestTasks.ready(&next);

        microzig.radio_test.in_isr = true;
        defer microzig.radio_test.in_isr = false;
        var hptw = false;
        make_ready(&donor, &hptw);
        try std.testing.expectEqual(retained, owner.priority);
        try std.testing.expect(hptw);
        try std.testing.expectEqual(&next, rtos_state.ready_queue.pop(.none).?);
    }
}

test "RTOS finite waits reject progress published after expiry before resume" {
    if (!host_test) return error.SkipZigTest;
    const Resource = enum { semaphore_isr, semaphore_task, mutex, put, put_front, get_isr, get_put, get_front, signal };
    const Peer = struct {
        caller: *Task,
        sem: *Semaphore,
        mutex: *Mutex,
        queue: *TypeErasedQueue,
        signal: *Signal(u8),
        resource: Resource,

        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            assert(action == .sleep);
            TestScheduler.tick();
            assert(self.caller.state == .ready and self.caller.wait == .none);
            var hptw = false;
            switch (self.resource) {
                .semaphore_isr => {
                    const isr = TestScheduler.enter_isr();
                    defer isr.leave();
                    self.sem.give_from_isr(&hptw);
                },
                .semaphore_task => self.sem.give(),
                .mutex => self.mutex.unlock(),
                .put, .put_front => {
                    var out: [1]u8 = undefined;
                    const n = self.queue.get(&out, 1, .non_blocking);
                    assert(n == 1);
                },
                .get_isr => {
                    const isr = TestScheduler.enter_isr();
                    defer isr.leave();
                    const n = self.queue.put_from_isr(&.{7}, &hptw);
                    assert(n == 1);
                },
                .get_put => {
                    const n = self.queue.put(&.{7}, 1, .non_blocking);
                    assert(n == 1);
                },
                .get_front => {
                    const sent = self.queue.put_front(&.{7}, .non_blocking);
                    assert(sent);
                },
                .signal => self.signal.put(7),
            }
            assert(!hptw);
            TestTasks.run(self.caller);
        }
    };
    for (std.enums.values(Resource)) |resource| {
        var driver = TestTasks.task(TestTasks.high);
        var caller = TestTasks.task(TestTasks.middle);
        TestScheduler.init(&driver);
        var sem: Semaphore = .init(0, 1);
        var mutex: Mutex = .{};
        var backing: [1]u8 = undefined;
        var queue: TypeErasedQueue = .init(&backing);
        var signal: Signal(u8) = .{};
        if (resource == .mutex) mutex.lock();
        if (resource == .put or resource == .put_front)
            try std.testing.expectEqual(1, queue.put(&.{7}, 1, .non_blocking));
        TestTasks.ready(&caller);
        TestTasks.run(&caller);
        var interleave: Peer = .{
            .caller = &caller,
            .sem = &sem,
            .mutex = &mutex,
            .queue = &queue,
            .signal = &signal,
            .resource = resource,
        };
        TestScheduler.on_switch = .{ .context = &interleave, .run = Peer.run };
        defer TestScheduler.on_switch = null;
        const timeout: Timeout = .{ .after = .from_ticks(1) };
        switch (resource) {
            .semaphore_isr, .semaphore_task => {
                try std.testing.expectError(error.Timeout, sem.take_with_timeout(timeout));
                try sem.take_with_timeout(.non_blocking);
            },
            .mutex => {
                try std.testing.expectError(error.Timeout, mutex.lock_with_timeout(timeout));
                try std.testing.expectEqual(null, mutex.state.owner);
            },
            .put => try std.testing.expectEqual(0, queue.put(&.{7}, 1, timeout)),
            .put_front => try std.testing.expect(!queue.put_front(&.{7}, timeout)),
            .get_isr, .get_put, .get_front => {
                var out: [1]u8 = undefined;
                try std.testing.expectEqual(0, queue.get(&out, 1, timeout));
                try std.testing.expectEqual(1, queue.len);
            },
            .signal => {
                try std.testing.expectError(error.Timeout, signal.wait_with_timeout(timeout));
                try std.testing.expectEqual(null, signal.awaiter);
                try std.testing.expectEqual(7, try signal.wait_with_timeout(.non_blocking));
            },
        }
    }
}

test "RTOS task wake and detach after expiry leave no stale registration" {
    if (!host_test) return error.SkipZigTest;
    for ([_]bool{ false, true }) |detach| {
        var caller = TestTasks.task(TestTasks.high);
        var target = TestTasks.task(TestTasks.middle);
        var peer = TestTasks.task(.lowest);
        TestScheduler.init(&caller);
        TestTasks.block(&target, .{ .sleep = .from_ticks(1) });
        TestTasks.block(&peer, .wait);
        var queue: PriorityWaitQueue = .{};
        var expired: PriorityWaitQueue.Waiter = .{ .task = &target };
        var remaining: PriorityWaitQueue.Waiter = .{ .task = &peer };
        TestScheduler.register_waiter(&queue, &expired);
        TestScheduler.register_waiter(&queue, &remaining);
        TestScheduler.tick();
        if (detach) detach_task(&target) else TestTasks.ready(&target);
        var hptw = false;
        queue.wake_one(&hptw);
        try std.testing.expectEqual(.none, target.wait);
        try std.testing.expectEqual(null, queue.list.first);
        if (!detach) try std.testing.expectEqual(&target, rtos_state.ready_queue.pop(.none).?);
        try TestTasks.check_ready_once(&peer);
    }
}

test "RTOS tick expiry dispatches a ready task after disinheriting the running owner" {
    if (!host_test) return error.SkipZigTest;
    const peer_priority: Priority = @fromBackingInt(5);
    const remaining_priority: Priority = @fromBackingInt(4);
    var owner = TestTasks.task(.lowest);
    var donor = TestTasks.task(peer_priority);
    var remaining = TestTasks.task(remaining_priority);
    var peer = TestTasks.task(peer_priority);
    const peer_context: Context = .{ .pc = &peer, .sp = null, .fp = null };
    peer.context = peer_context;
    TestScheduler.init(&owner);

    var mutex: Mutex = .{};
    mutex.lock();
    TestTasks.block(&donor, .{ .sleep = .from_ticks(1) });
    TestTasks.block(&remaining, .wait);
    var donor_waiter: PriorityWaitQueue.Waiter = .{ .task = &donor };
    var remaining_waiter: PriorityWaitQueue.Waiter = .{ .task = &remaining };
    mutex.state.wait_queue.enqueue(&donor_waiter, &mutex.state);
    mutex.state.wait_queue.enqueue(&remaining_waiter, &mutex.state);
    TestTasks.ready(&peer);

    var context: Context = .{ .pc = &owner, .sp = null, .fp = null };
    TestScheduler.tick();
    dispatch_from_interrupt(&context, true);
    try std.testing.expectEqual(remaining_priority, owner.priority);
    try std.testing.expectEqual(.none, donor.wait);
    try std.testing.expectEqual(.ready, owner.state);
    try std.testing.expectEqual(&peer, get_current_task());
    try std.testing.expectEqual(peer_context, context);
}

test "RTOS nonblocking ISR attempts can wake a peer without switching stacks" {
    if (!host_test) return error.SkipZigTest;
    for ([_]enum { put, front, get }{ .put, .front, .get }) |operation| {
        var caller = TestTasks.task(.lowest);
        var peer = TestTasks.task(TestTasks.high);
        TestScheduler.init(&caller);
        TestTasks.block(&peer, .wait);
        var storage: [1]u8 = undefined;
        var queue: TypeErasedQueue = .init(&storage);
        if (operation == .get) try std.testing.expectEqual(1, queue.put(&.{7}, 1, .non_blocking));
        var waiter: PriorityWaitQueue.Waiter = .{ .task = &peer };
        TestScheduler.register_waiter(if (operation == .get) &queue.putters else &queue.getters, &waiter);

        const isr = TestScheduler.enter_isr();
        defer isr.leave();
        switch (operation) {
            .put => try std.testing.expectEqual(1, queue.put(&.{7}, 1, .non_blocking)),
            .front => try std.testing.expect(queue.put_front(&.{7}, .non_blocking)),
            .get => {
                var out: [1]u8 = undefined;
                try std.testing.expectEqual(1, queue.get(&out, 1, .non_blocking));
                try std.testing.expectEqual(7, out[0]);
            },
        }
        try std.testing.expectEqual(&caller, get_current_task());
        try std.testing.expectEqual(.none, peer.wait);
        try TestTasks.check_ready_once(&peer);
        var signal: Signal(u8) = .{};
        var hptw = false;
        try std.testing.expectError(error.Timeout, signal.wait_with_timeout(.non_blocking));
        signal.put_from_isr(7, &hptw);
        try std.testing.expectEqual(7, try signal.wait_with_timeout(.non_blocking));
    }
}

test "RTOS equal-priority rotation and cooperative suppression require a serviced tick" {
    if (!host_test or !rtos_options.preempt_same_priority_tasks_on_tick) return error.SkipZigTest;
    var caller = TestTasks.task(.lowest);
    var equal = TestTasks.task(.lowest);
    var higher = TestTasks.task(TestTasks.high);
    equal.context = .{ .pc = &equal, .sp = null, .fp = null };
    var context: Context = .{ .pc = &caller, .sp = null, .fp = null };
    TestScheduler.init(&caller);
    TestTasks.block(&higher, .wait);
    TestTasks.ready(&equal);

    const outer = enter_critical_section();
    defer outer.leave();
    var sem: Semaphore = .init(0, 1);
    var waiter: PriorityWaitQueue.Waiter = .{ .task = &higher };
    TestScheduler.register_waiter(&sem.wait_queue, &waiter);
    sem.give();
    try std.testing.expect(TestScheduler.switch_pending);
    detach_task(&higher);

    dispatch_from_interrupt(&context, false);
    try std.testing.expectEqual(&caller, get_current_task());
    try std.testing.expect(rtos_state.just_switched_tasks_cooperatively);

    // An alarm already covered by catch-up must leave suppression intact.
    dispatch_from_interrupt(&context, service_tick_alarm());
    try std.testing.expectEqual(&caller, get_current_task());
    try std.testing.expect(rtos_state.just_switched_tasks_cooperatively);

    TestScheduler.counter = alarm_period;
    dispatch_from_interrupt(&context, service_tick_alarm());
    try std.testing.expectEqual(&caller, get_current_task());
    try std.testing.expect(!rtos_state.just_switched_tasks_cooperatively);

    dispatch_from_interrupt(&context, service_tick_alarm());
    try std.testing.expectEqual(&caller, get_current_task());

    TestScheduler.counter += alarm_period;
    dispatch_from_interrupt(&context, service_tick_alarm());
    try std.testing.expectEqual(&equal, get_current_task());
}

test "RTOS task wakes pend dispatch until the outer critical section leaves" {
    if (!host_test or !@hasDecl(microzig.radio_test, "on_unmask")) return error.SkipZigTest;
    const Dispatch = struct {
        var context: Context = undefined;

        fn after_unmask() void {
            if (!TestScheduler.switch_pending) return;
            TestScheduler.switch_pending = false;
            const cs = enter_critical_section();
            defer cs.leave();
            dispatch_from_interrupt(&context, false);
        }
    };
    const Operation = enum { semaphore, signal, mutex, put, front, get };
    for (std.enums.values(Operation)) |operation| {
        var caller = TestTasks.task(.lowest);
        var peer = TestTasks.task(TestTasks.high);
        peer.context = .{ .pc = &peer, .sp = null, .fp = null };
        Dispatch.context = .{ .pc = &caller, .sp = null, .fp = null };
        TestScheduler.init(&caller);
        TestTasks.block(&peer, .wait);
        var sem: Semaphore = .init(0, 1);
        var signal: Signal(u8) = .{};
        var mutex: Mutex = .{};
        var storage: [1]u8 = undefined;
        var queue: TypeErasedQueue = .init(&storage);
        var waiter: PriorityWaitQueue.Waiter = .{ .task = &peer };
        switch (operation) {
            .semaphore => TestScheduler.register_waiter(&sem.wait_queue, &waiter),
            .signal => {
                signal.awaiter = &peer;
                peer.wait = .{ .signal = &signal.awaiter };
            },
            .mutex => {
                mutex.lock();
                mutex.state.wait_queue.enqueue(&waiter, &mutex.state);
            },
            .put, .front => TestScheduler.register_waiter(&queue.getters, &waiter),
            .get => {
                try std.testing.expectEqual(1, queue.put(&.{7}, 1, .non_blocking));
                TestScheduler.register_waiter(&queue.putters, &waiter);
            },
        }
        microzig.radio_test.on_unmask = Dispatch.after_unmask;
        defer microzig.radio_test.on_unmask = null;
        {
            const outer = enter_critical_section();
            defer outer.leave();
            var out: [1]u8 = undefined;
            switch (operation) {
                .semaphore => sem.give(),
                .signal => signal.put(7),
                .mutex => mutex.unlock(),
                .put => try std.testing.expectEqual(1, queue.put(&.{7}, 1, .non_blocking)),
                .front => try std.testing.expect(queue.put_front(&.{7}, .non_blocking)),
                .get => try std.testing.expectEqual(1, queue.get(&out, 1, .non_blocking)),
            }
            try std.testing.expect(TestScheduler.switch_pending);
            try std.testing.expectEqual(&caller, get_current_task());
            try std.testing.expectEqual(.ready, peer.state);
        }
        try std.testing.expect(!TestScheduler.switch_pending);
        try std.testing.expectEqual(&peer, get_current_task());
        try std.testing.expectEqual(peer.context, Dispatch.context);
    }
}

const phy_priority: Priority = @fromBackingInt(@backingInt(Priority.highest) + 1);

// Inline: the check runs in the caller's RAM, and only a failure leaves it.
inline fn require_application_priority(priority: Priority) void {
    if (@backingInt(priority) > @backingInt(Priority.highest))
        fail("priority is reserved by the portable PHY scheduler");
}

pub fn reserve_phy_priority(task: *Task) void {
    if (comptime s31_fp) require_core0();
    const cs = enter_critical_section();
    defer cs.leave();
    set_base_priority(task, phy_priority);
    yield_from_isr();
}

pub fn reserve_admission_priority(task: *Task) void {
    if (comptime s31_fp) require_core0();
    const cs = enter_critical_section();
    defer cs.leave();
    set_base_priority(task, @fromBackingInt(@backingInt(phy_priority) + 1));
    yield_from_isr();
}

const priority_floor_enabled = host_test or (radios.ble and paired_radio);
var priority_floor: ?PriorityFloor = null;

const PriorityFloor = struct {
    task: *Task,
    minimum: Priority,
};

/// The serialized radio lifecycle contributes a floor alongside the task's
/// base and any donations from waiters on its mutexes.
pub fn begin_lifecycle_priority_floor() void {
    if (comptime s31_fp) require_core0();
    const cs = enter_critical_section();
    defer cs.leave();
    assert(priority_floor == null);
    const task = get_current_task();
    const minimum: Priority = @fromBackingInt(@backingInt(Priority.lowest) + @intFromBool(Priority.lowest != Priority.highest));
    priority_floor = .{ .task = task, .minimum = minimum };
    recompute_effective_priority(task);
}

pub fn end_lifecycle_priority_floor() void {
    if (comptime s31_fp) require_core0();
    const cs = enter_critical_section();
    defer cs.leave();
    const floor = priority_floor.?;
    assert(floor.task == get_current_task());
    priority_floor = null;
    recompute_effective_priority(floor.task);
}

test "a lifecycle priority floor preserves a mutex boost that arrives during restart" {
    var owner: Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    TestScheduler.init(&owner);
    var mutex: Mutex = .{};
    mutex.lock();
    begin_lifecycle_priority_floor();
    const minimum = owner.priority;
    try std.testing.expect(@backingInt(minimum) > @backingInt(Priority.lowest));
    var donor: Task = .{ .context = undefined, .stack = &.{}, .priority = Priority.highest };
    var waiter: PriorityWaitQueue.Waiter = .{ .task = &donor };
    {
        const cs = enter_critical_section();
        defer cs.leave();
        park_mutex_waiter(&mutex, &waiter, .wait);
    }
    end_lifecycle_priority_floor();
    try std.testing.expectEqual(Priority.highest, owner.priority);
    begin_lifecycle_priority_floor();
    {
        const cs = enter_critical_section();
        defer cs.leave();
        var wake = false;
        make_ready(&donor, &wake);
    }
    try std.testing.expectEqual(minimum, owner.priority);
    end_lifecycle_priority_floor();
    try std.testing.expectEqual(Priority.lowest, owner.priority);
    detach_task(&donor);
    mutex.unlock();
}

pub fn lock_until(mutex: *Mutex, timeout: Timeout, deadline: anytype) linksection(".ram_text") TimeoutError!void {
    if (comptime s31_fp) require_core0();
    const enabled = interrupts_enabled();
    const cs = enter_critical_section();
    defer cs.leave();
    if (mutex.interrupt_owner != null) fail("Mutex was left locked by an ISR");
    if (mutex.state.owner == get_current_task()) fail("Mutex cannot be locked recursively");
    try acquire_mutex_before(&mutex.state, .init(timeout), enabled, deadline);
}

pub fn take_with_cutoff(sem: *Semaphore, timeout: Timeout, deadline: anytype) linksection(".ram_text") TimeoutError!void {
    if (comptime s31_fp) require_core0();
    const enabled = interrupts_enabled();
    const cs = enter_critical_section();
    defer cs.leave();
    return take_until_guarded(sem, .init(timeout), deadline, enabled);
}

pub fn take_before(sem: *Semaphore, timeout: ResolvedTimeout, deadline: anytype) linksection(".ram_text") TimeoutError!void {
    if (comptime s31_fp) require_core0();
    const enabled = interrupts_enabled();
    const cs = enter_critical_section();
    defer cs.leave();
    return take_until_guarded(sem, timeout, deadline, enabled);
}

fn take_until_guarded(sem: *Semaphore, timeout: ResolvedTimeout, deadline: anytype, enabled: bool) linksection(".ram_text") TimeoutError!void {
    if (timeout == .non_blocking) {
        _ = try deadline.remaining_ticks();
        if (!sem.take_from_isr()) return error.Timeout;
        return;
    }
    require_task_context();
    return sem.take_resolved_before(timeout, enabled, false, deadline);
}

/// Bound each scheduler slice by the live radio cutoff without changing the
/// caller's resolved scheduler deadline.
inline fn wait_budget(timeout: ResolvedTimeout, cutoff: anytype, ready: bool) RemainingWait {
    const requested = timeout.remaining();
    if (@TypeOf(cutoff) == void or requested == .expired) return requested;
    const remaining = cutoff.remaining_ticks() catch return .expired;
    if (remaining == 0 and !ready) return .expired;
    const wait_slice = @max(1, Duration.from_ms(20).to_ticks());
    return @fromBackingInt(@min(@backingInt(requested), remaining, wait_slice));
}

test "absolute wait enrollment recomputes the budget after each wake" {
    const Cutoff = struct {
        ticks: ?u32,

        pub fn remaining_ticks(self: @This()) TimeoutError!u32 {
            if (comptime s31_fp) require_core0();
            return self.ticks orelse error.Timeout;
        }
    };
    var caller: Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    TestScheduler.init(&caller);
    const cs = enter_critical_section();
    defer cs.leave();
    try std.testing.expectEqual(@as(u64, 5), @backingInt(wait_budget(.never, Cutoff{ .ticks = 5 }, false)));
    try std.testing.expectEqual(@as(u64, 1), @backingInt(wait_budget(.never, Cutoff{ .ticks = 1 }, false)));
    try std.testing.expectEqual(RemainingWait.expired, wait_budget(.never, Cutoff{ .ticks = 0 }, false));
    try std.testing.expectEqual(RemainingWait.expired, wait_budget(.never, Cutoff{ .ticks = null }, true));
}

fn expect_park_wait_after_unit0_repair(comptime wait_on_mutex: bool) !void {
    const Cutoff = @import("radio/coex_cutoff.zig").Cutoff;
    const cutoff_ticks = 5;
    const baseline: u52 = 2 * 3_600 * 16_000_000;
    const lost_ticks: u52 = 3_600 * 16_000_000;
    const Interleave = struct {
        waiter: *Task,
        cutoff: Cutoff = @fromBackingInt(baseline + cutoff_ticks * alarm_period),
        first_sample: bool = true,

        pub fn remaining_ticks(self: *@This()) TimeoutError!u32 {
            const raw = baseline + TestScheduler.timer_ticks() -
                (if (self.first_sample) lost_ticks else 0);
            self.first_sample = false;
            const now: Cutoff = @fromBackingInt(raw);
            if (!now.before(self.cutoff)) return error.Timeout;
            return @intCast((@backingInt(self.cutoff) -% raw) / alarm_period);
        }

        fn run(context: *anyopaque, action: YieldAction) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            TestScheduler.advance(@intCast(action.sleep.to_ticks()));
            TestTasks.run(self.waiter);
        }
    };

    var caller = TestTasks.task(TestTasks.high);
    var owner = TestTasks.task(.lowest);
    var mutex: Mutex = .{};
    var sem: Semaphore = .init(0, 1);
    TestScheduler.init(&owner);
    if (wait_on_mutex) mutex.lock();
    TestTasks.ready(&caller);
    TestTasks.run(&caller);

    var interleave: Interleave = .{ .waiter = &caller };
    TestScheduler.on_switch = .{ .context = &interleave, .run = Interleave.run };
    defer TestScheduler.on_switch = null;

    const result = if (wait_on_mutex)
        lock_until(&mutex, .never, &interleave)
    else
        take_before(&sem, .never, &interleave);
    try std.testing.expectError(error.Timeout, result);
    const cs = enter_critical_section();
    defer cs.leave();
    const elapsed = now_ticks();
    const latest = cutoff_ticks + @max(1, Duration.from_ms(20).to_ticks());
    try std.testing.expect(elapsed >= cutoff_ticks);
    try std.testing.expectEqual(@min(latest, elapsed), elapsed);
}

test "park_wait_rechecks_cutoff_after_unit0_repair (held mutex)" {
    if (!host_test) return error.SkipZigTest;
    try expect_park_wait_after_unit0_repair(true);
}

test "park_wait_rechecks_cutoff_after_unit0_repair (empty semaphore)" {
    if (!host_test) return error.SkipZigTest;
    try expect_park_wait_after_unit0_repair(false);
}
