//! IDF v6.1.1 NPL ABI backed by hal.rtos. NPL time units are milliseconds.
//! Blob objects contain one opaque pointer, as in nimble_npl_os.h.
const std = @import("std");
const microzig = @import("microzig");
const Cutoff = @import("../coex_cutoff.zig").Cutoff;
const rtos = @import("../../rtos.zig");
const os_mempool = @import("os_mempool.zig");
const systimer = @import("../../systimer.zig");
const ticks_per_ms = 1000 * systimer.ticks_per_us();
const callbacks = @import("../callback_context.zig");
const fatal = @import("../fatal.zig");
const heap_record = @import("../heap_record.zig");
const cs_enter = microzig.interrupt.enter_critical_section;
const Handle = extern struct { ptr: ?*anyopaque };
const Callback = *const fn (*Handle) callconv(.c) void;
// IDF v6.1.1 nimble_npl.h ble_npl_error and npl_os_freertos.c.
const no_memory: c_int = 1;
const invalid_param: c_int = 3;
const bad_mutex: c_int = 5;
const timed_out: c_int = 6;
const max_sem_count = 128; // npl_freertos_sem_init xSemaphoreCreateCounting
const Event = struct {
    callback: Callback,
    arg: ?*anyopaque,
    handle: *Handle,
    next: ?*Event = null,
    queue: ?*EventQueue = null,
    allocation_next: ?*Event = null,
};
const EventQueue = struct {
    head: ?*Event = null,
    tail: ?*Event = null,
    wake: rtos.Semaphore = .init(0, 1),
};
const Callout = struct {
    handle: *Handle,
    event: Handle,
    queue: ?*Handle,
    deadline: ?u64 = null,
    next: ?*Callout = null,
    running: bool = false,
    destroy_pending: bool = false,
};
const Mutex = struct {
    base: rtos.Mutex = .{},
    owner: ?*rtos.Task = null,
    depth: u32 = 0,
};

/// Kept at a stable address by the controller for its entire boot lifetime.
/// All NPL allocations use the allocator explicitly passed to start(),
/// through `allocator()`, which records exhaustion. Build it in place with
/// `init_in_place`: `recording` points at `backing`.
pub const State = struct {
    /// The allocator passed to the controller's start, exactly as received.
    backing: std.mem.Allocator,
    /// A recording allocator over `backing`.
    recording: heap_record.Recording,
    hook_allocator: ?std.mem.Allocator = null,
    callouts: ?*Callout = null,
    events: ?*Event = null,
    event_pool: os_mempool.Mempool = std.mem.zeroes(os_mempool.Mempool),
    event_blocks: []Event = &.{},
    clock: u64 = 0,

    pub fn init_in_place(self: *State, backing: std.mem.Allocator) void {
        self.* = .{ .backing = backing, .recording = .{ .backing = &self.backing } };
    }

    /// The NPL allocator: `recording`, or `backing` itself when it already
    /// records, so a failure is counted once.
    pub inline fn allocator(self: *const State) std.mem.Allocator {
        return if (heap_record.records(self.backing)) self.backing else self.recording.allocator();
    }

    /// The backing storage stays with the boot-lifetime controller once registered.
    pub fn init_event_pool(self: *State, count: u16) std.mem.Allocator.Error!void {
        const blocks = try self.allocator().alloc(Event, count);
        const buffer = if (blocks.len == 0) null else blocks.ptr;
        if (os_mempool.init(&self.event_pool, count, @sizeOf(Event), buffer, "ble_npl_event") != 0)
            unreachable; // The allocator supplies Event alignment and the pool has fixed-size blocks.
        self.event_blocks = blocks;
    }

    pub fn deinit_event_pool(self: *State) void {
        std.debug.assert(self.event_pool.num_free == self.event_pool.num_blocks);
        {
            const cs = cs_enter();
            defer cs.leave();
            _ = os_mempool.unregister(&self.event_pool);
        }
        self.allocator().free(self.event_blocks);
    }

    // The worker samples even with no armed callouts, so each observation
    // is less than one native counter period after the previous one.
    fn observe_clock(self: *State, raw: u52) linksection(".ram_text") u64 {
        self.clock +%= raw -% @as(u52, @truncate(self.clock));
        return self.clock;
    }

    pub fn prepare_worker(self: *State, priority: rtos.Priority, comptime between_polls: fn (*State) void) std.mem.Allocator.Error!*rtos.Task {
        const Worker = struct {
            fn run(state: *State) void {
                service(state, between_polls);
            }
        };
        return @import("../task_prepare.zig").prepare_task(self.allocator(), Worker.run, .{self}, .{
            .name = "ble_callout",
            .priority = priority,
            .stack_size = 2048,
        }, @returnAddress());
    }

    pub fn start_prepared(self: *State, task: *rtos.Task) void {
        if (pair_selected) retirement = .{ .task = task };
        active = self;
        rtos.start_prepared(task);
    }

    pub fn start(self: *State, priority: rtos.Priority, comptime between_polls: fn (*State) void) std.mem.Allocator.Error!void {
        const task = try self.prepare_worker(priority, between_polls);
        self.start_prepared(task);
    }

    pub inline fn begin_retirement(_: *State) void {
        const cs = cs_enter();
        defer cs.leave();
        retirement.open = false;
    }

    pub fn wake_retirement_worker(_: *State) void {
        retirement.wake.give();
    }

    pub fn worker_quiet(_: *State) bool {
        const cs = cs_enter();
        defer cs.leave();
        return retirement.running_calls == 0;
    }

    pub fn finish_retirement(self: *State, cutoff: Cutoff, keep_pool: bool) bool {
        const task = retirement.task orelse return false;
        {
            const cs = cs_enter();
            defer cs.leave();
            if (self.events != null or self.callouts != null or task.state != .exited) return false;
            const now = Park.lifecycle_now() catch fail("BLE NPL retirement clock unavailable");
            if (!now.before(cutoff)) return false;
            retirement.task = null;
        }
        if (self.event_pool.num_free != self.event_pool.num_blocks)
            fail("BLE NPL event pool still owns live events after retirement");
        if (!keep_pool) self.deinit_event_pool();
        rtos.free_exited_task(self.allocator(), task);
        return true;
    }
};
// The controller blob is a process-wide singleton; only ABI trampolines use this.
var active: *State = undefined;
inline fn callback_allocator() std.mem.Allocator {
    return active.hook_allocator orelse active.allocator();
}

// The ABI dispatches one controller's NPL work at a time. This state is
// cleared only when a new controller acquires that route.
var retirement: struct {
    task: ?*rtos.Task = null,
    open: bool = true,
    running_calls: usize = 0,
    wake: rtos.Semaphore = .init(0, 1),
} = .{};
// IDF v6.1.1 builds the NPL callbacks the controller reaches from its IRAM code with
// `IRAM_ATTR` (porting/npl/freertos/src/npl_os_freertos.c), so they and their helpers here
// are in `.ram_text`; the init and deinit callbacks IDF leaves in flash stay there.
// Events use a pool so the RAM callbacks only leave RAM through `fail` on a fatal
// error. `zig build test-ram-placement -Doptimize=ReleaseSmall` in
// examples/espressif/esp checks linked images for any other path to flash.

/// Stops through the radio fail-stop in every image, from RAM, with the
/// message in RAM.
noinline fn fail(comptime message: [:0]const u8) linksection(".ram_text") noreturn {
    @branchHint(.cold);
    fatal.stop(message);
}
/// Runs from flash: it calls the application's allocator. `caller` is the
/// slot's return address, the blob's call site.
noinline fn alloc(comptime T: type, caller: usize) *T {
    return callback_allocator().createAdvancedWithRetAddr(T, null, caller) catch fail(fatal.npl_alloc);
}
fn object(comptime T: type, h: *Handle) linksection(".ram_text") *T {
    return optional_object(T, h) orelse
        fail("BLE NPL object not initialized");
}
fn optional_object(comptime T: type, h: *Handle) linksection(".ram_text") ?*T {
    return @ptrCast(@alignCast(h.ptr));
}
fn duration_ms(ms: u32) linksection(".ram_text") rtos.Duration {
    return .from_ms_at_least(ms);
}

fn timeout(ms: u32) linksection(".ram_text") rtos.Timeout {
    return switch (ms) {
        0 => .non_blocking,
        0xffffffff => .never,
        else => .{ .after = duration_ms(ms) },
    };
}
fn started() linksection(".ram_text") callconv(.c) bool {
    return rtos.is_initialized();
}
pub fn current_task() linksection(".ram_text") callconv(.c) ?*anyopaque {
    const task = rtos.get_current_task();
    return task.ble.handle orelse task;
}
fn eventq_init(h: *Handle) callconv(.c) void {
    heap_record.fault_site(.npl_eventq_init);
    const q = alloc(EventQueue, @returnAddress());
    heap_record.fault_site_done(.npl_eventq_init);
    q.* = .{};
    h.ptr = q;
}
fn eventq_deinit(h: *Handle) callconv(.c) void {
    const q = object(EventQueue, h);
    const cs = cs_enter();
    defer cs.leave();
    while (q.head) |ev| {
        q.head = ev.next;
        ev.queue = null;
        ev.next = null;
    }
    callback_allocator().destroy(q);
    h.ptr = null;
}
fn eventq_get(h: *Handle, ms: u32) linksection(".ram_text") callconv(.c) ?*Handle {
    if (ms != 0 and rtos.in_isr()) fail("RTOS operation requires task context");
    const q = object(EventQueue, h);
    const cs = cs_enter();
    defer cs.leave();
    const backstop = if (pair_selected) npl_backstop("shared radio BLE NPL event wait passed the reset backstop") else {};
    return eventq_get_until(q, @call(.never_inline, rtos.ResolvedTimeout.init, .{timeout(ms)}), rtos.Semaphore.take_until, backstop);
}

/// `backstop` is void, or an optional deadline that bounds only a blocking
/// wait on an empty queue: a queued event is taken without consulting it.
fn eventq_get_until(
    q: *EventQueue,
    deadline: rtos.ResolvedTimeout,
    comptime wait: fn (*rtos.Semaphore, rtos.ResolvedTimeout) rtos.TimeoutError!void,
    backstop: anytype,
) linksection(".ram_text") ?*Handle {
    while (true) {
        if (q.head) |ev| {
            q.head = ev.next;
            if (q.head == null) q.tail = null;
            ev.next = null;
            ev.queue = null;
            return ev.handle;
        }
        if (deadline == .non_blocking) return null;
        if (@TypeOf(backstop) != void and backstop != null) {
            @call(.never_inline, rtos.take_before, .{ &q.wake, deadline, backstop.? }) catch return null;
        } else {
            @call(.never_inline, wait, .{ &q.wake, deadline }) catch return null;
        }
        // The wake may have succeeded before expiry, and time can advance
        // before the queue retries its predicate.
        _ = deadline.tick() catch {
            if (q.head != null) {
                // This waiter took the notification but leaves its event queued.
                var hptw = false;
                @call(.never_inline, rtos.Semaphore.give_from_isr, .{ &q.wake, &hptw });
                if (hptw) @call(.never_inline, rtos.yield_from_isr, .{});
            }
            return null;
        };
    }
}

fn put(h: *Handle, eh: *Handle, front: bool) linksection(".ram_text") void {
    const q = object(EventQueue, h);
    const ev = object(Event, eh);
    const cs = cs_enter();
    defer cs.leave();
    if ((pair_selected and !retirement.open) or ev.queue != null) return;
    ev.queue = q;
    if (front) {
        ev.next = q.head;
        q.head = ev;
        if (q.tail == null) q.tail = ev;
    } else {
        ev.next = null;
        if (q.tail) |tail| tail.next = ev else q.head = ev;
        q.tail = ev;
    }
    var hptw = false;
    @call(.never_inline, rtos.Semaphore.give_from_isr, .{ &q.wake, &hptw });
    if (hptw) @call(.never_inline, rtos.yield_from_isr, .{});
}
fn eventq_put(h: *Handle, ev: *Handle) linksection(".ram_text") callconv(.c) void {
    put(h, ev, false);
}
fn eventq_front(h: *Handle, ev: *Handle) linksection(".ram_text") callconv(.c) void {
    put(h, ev, true);
}
fn eventq_remove(h: *Handle, eh: *Handle) linksection(".ram_text") callconv(.c) void {
    const q = object(EventQueue, h);
    const ev = object(Event, eh);
    const cs = cs_enter();
    defer cs.leave();
    if (ev.queue != q) return;
    var prev: ?*Event = null;
    var it = &q.head;
    while (it.*) |item| {
        if (item == ev) {
            it.* = ev.next;
            if (q.tail == ev) q.tail = prev;
            ev.next = null;
            ev.queue = null;
            return;
        }
        prev = item;
        it = &item.next;
    }
}
fn event_run(h: *Handle) linksection(".ram_text") callconv(.c) void {
    if (pair_selected) {
        const cs = cs_enter();
        defer cs.leave();
        if (!retirement.open) return;
        retirement.running_calls += 1;
    }
    defer if (pair_selected) {
        const cs = cs_enter();
        defer cs.leave();
        retirement.running_calls -= 1;
    };
    object(Event, h).callback(h);
}
fn eventq_empty(h: *Handle) linksection(".ram_text") callconv(.c) bool {
    const cs = cs_enter();
    defer cs.leave();
    return object(EventQueue, h).head == null;
}
fn event_init(h: *Handle, callback: Callback, arg: ?*anyopaque) linksection(".ram_text") callconv(.c) void {
    // The blob can initialize an event again, and can pass uninitialized
    // storage. Test ownership by the handle address, never its old contents.
    const cs = cs_enter();
    defer cs.leave();
    var it = active.events;
    while (it) |ev| : (it = ev.allocation_next) {
        if (ev.handle != h) continue;
        h.ptr = ev;
        event_reset(h);
        ev.callback = callback;
        ev.arg = arg;
        return;
    }
    const ev = take_event() orelse fail(fatal.npl_event_pool);
    install_event(ev, h, callback, arg);
}
fn take_event() linksection(".ram_text") ?*Event {
    return @ptrCast(@alignCast(os_mempool.memblock_get(&active.event_pool)));
}
fn install_event(ev: *Event, h: *Handle, callback: Callback, arg: ?*anyopaque) linksection(".ram_text") void {
    ev.* = .{ .callback = callback, .arg = arg, .handle = h, .allocation_next = active.events };
    active.events = ev;
    h.ptr = ev;
}
fn event_deinit(h: *Handle) linksection(".ram_text") callconv(.c) void {
    const cs = cs_enter();
    defer cs.leave();
    const ev = optional_object(Event, h) orelse return;
    event_reset(h);
    var it = &active.events;
    while (it.*) |item| {
        if (item == ev) {
            it.* = item.allocation_next;
            break;
        }
        it = &item.allocation_next;
    }
    if (os_mempool.memblock_put(&active.event_pool, ev) != 0) fail("invalid event returned to the NPL pool");
    h.ptr = null;
}
fn event_reset(h: *Handle) linksection(".ram_text") callconv(.c) void {
    const cs = cs_enter();
    defer cs.leave();
    const ev = object(Event, h);
    if (ev.queue) |q| {
        var qh: Handle = .{ .ptr = q };
        eventq_remove(&qh, h);
    }
}
fn event_queued(h: *Handle) linksection(".ram_text") callconv(.c) bool {
    const cs = cs_enter();
    defer cs.leave();
    return object(Event, h).queue != null;
}
fn event_arg(h: *Handle) linksection(".ram_text") callconv(.c) ?*anyopaque {
    const cs = cs_enter();
    defer cs.leave();
    return object(Event, h).arg;
}
fn event_set_arg(h: *Handle, arg: ?*anyopaque) linksection(".ram_text") callconv(.c) void {
    const cs = cs_enter();
    defer cs.leave();
    object(Event, h).arg = arg;
}
fn mutex_init(h: *Handle) callconv(.c) c_int {
    // npl_freertos_mutex_init reports INVALID_PARAM on object allocation failure.
    const m = callback_allocator().createAdvancedWithRetAddr(Mutex, null, @returnAddress()) catch {
        heap_record.slot_failed();
        return invalid_param;
    };
    m.* = .{};
    h.ptr = m;
    return 0;
}
fn mutex_deinit(h: *Handle) callconv(.c) c_int {
    const cs = cs_enter();
    defer cs.leave();
    const m = optional_object(Mutex, h) orelse return invalid_param;
    if (!m.base.is_idle()) return bad_mutex;
    callback_allocator().destroy(m);
    h.ptr = null;
    return 0;
}
fn mutex_pend(h: *Handle, ms: u32) linksection(".ram_text") callconv(.c) c_int {
    const m = optional_object(Mutex, h) orelse return invalid_param;
    if (rtos.in_isr()) {
        if (ms != 0) fail("BLE NPL blocking mutex pend in ISR");
        @call(.never_inline, rtos.Mutex.lock_with_timeout, .{ &m.base, timeout(0) }) catch return timed_out;
        return 0;
    }
    const task = rtos.get_current_task();
    {
        const cs = cs_enter();
        defer cs.leave();
        if (m.owner == task) {
            m.depth += 1;
            return 0;
        }
    }
    const backstop = if (pair_selected and ms != 0) npl_backstop("shared radio BLE NPL mutex pend passed the reset backstop") else null;
    if (backstop) |bound| {
        @call(.never_inline, rtos.lock_until, .{ &m.base, timeout(ms), bound }) catch return timed_out;
    } else @call(.never_inline, rtos.Mutex.lock_with_timeout, .{ &m.base, timeout(ms) }) catch return timed_out;
    const cs = cs_enter();
    defer cs.leave();
    m.owner = task;
    m.depth = 1;
    return 0;
}
fn mutex_release(h: *Handle) linksection(".ram_text") callconv(.c) c_int {
    const m = optional_object(Mutex, h) orelse return invalid_param;
    if (rtos.in_isr()) return if (@call(.never_inline, rtos.Mutex.try_unlock_from_isr, .{&m.base})) 0 else bad_mutex;
    const cs = cs_enter();
    defer cs.leave();
    if (m.owner != rtos.get_current_task() or m.depth == 0) return bad_mutex;
    m.depth -= 1;
    if (m.depth == 0) {
        m.owner = null;
        @call(.never_inline, rtos.Mutex.unlock, .{&m.base});
    }
    return 0;
}
fn sem_init(h: *Handle, n: u16) callconv(.c) c_int {
    // npl_freertos_sem_init reports INVALID_PARAM on object allocation
    // failure and asserts if the counting semaphore cannot be created.
    if (n > max_sem_count) @panic("BLE NPL semaphore initial count exceeds maximum");
    const s = callback_allocator().createAdvancedWithRetAddr(rtos.Semaphore, null, @returnAddress()) catch {
        heap_record.slot_failed();
        return invalid_param;
    };
    s.* = .init(n, max_sem_count);
    h.ptr = s;
    return 0;
}
fn sem_deinit(h: *Handle) callconv(.c) c_int {
    const s = optional_object(rtos.Semaphore, h) orelse return invalid_param;
    callback_allocator().destroy(s);
    h.ptr = null;
    return 0;
}
fn sem_pend(h: *Handle, ms: u32) linksection(".ram_text") callconv(.c) c_int {
    const s = optional_object(rtos.Semaphore, h) orelse return invalid_param;
    if (rtos.in_isr()) {
        if (ms != 0) fail("BLE NPL blocking semaphore pend in ISR");
        return if (@call(.never_inline, rtos.Semaphore.take_from_isr, .{s})) 0 else timed_out;
    }
    if (pair_selected and ms != 0) if (npl_backstop("shared radio BLE NPL semaphore pend passed the reset backstop")) |bound| {
        @call(.never_inline, rtos.take_with_cutoff, .{ s, timeout(ms), bound }) catch return timed_out;
        return 0;
    };
    @call(.never_inline, rtos.Semaphore.take_with_timeout, .{ s, timeout(ms) }) catch return timed_out;
    return 0;
}
fn sem_release(h: *Handle) linksection(".ram_text") callconv(.c) c_int {
    const s = optional_object(rtos.Semaphore, h) orelse return invalid_param;
    const cs = cs_enter();
    defer cs.leave();
    // npl_freertos_sem_release asserts on a failed give.
    if (s.current_value == s.max_value) fail("BLE NPL semaphore is full");
    var hptw = false;
    @call(.never_inline, rtos.Semaphore.give_from_isr, .{ s, &hptw });
    if (hptw) @call(.never_inline, rtos.yield_from_isr, .{});
    return 0;
}
fn sem_count(h: *Handle) linksection(".ram_text") callconv(.c) u16 {
    const cs = cs_enter();
    defer cs.leave();
    return @intCast(object(rtos.Semaphore, h).current_value);
}
const is_h2 = @import("../../compatibility.zig").chip == .esp32_h2;

fn callout_init(h: *Handle, q: ?*Handle, cb: Callback, arg: ?*anyopaque) callconv(.c) c_int {
    const cs = cs_enter();
    defer cs.leave();
    var it = active.callouts;
    while (it) |co| : (it = co.next) {
        if (co.handle != h) continue;
        co.queue = q;
        event_init(&co.event, cb, arg);
        return 0;
    }
    // H2 uses the asserting pool paths in IDF v6.1.1 npl_os_freertos.c
    // lines 1014–1021 and 255–266. C6 returns BLE_NPL_ENOMEM (nimble_npl.h
    // line 36) for either allocation and rolls back the callout, where IDF
    // returns -1 for the callout and asserts on the nested event.
    const co = callback_allocator().createAdvancedWithRetAddr(Callout, null, @returnAddress()) catch {
        if (is_h2) fail(fatal.npl_alloc);
        heap_record.slot_failed();
        return no_memory;
    };
    co.* = .{ .handle = h, .event = .{ .ptr = null }, .queue = q };
    const ev = take_event() orelse {
        callback_allocator().destroy(co);
        if (is_h2) fail(fatal.npl_event_pool);
        return no_memory;
    };
    install_event(ev, &co.event, cb, arg);
    co.next = active.callouts;
    active.callouts = co;
    h.ptr = co;
    return 0;
}
fn callout_reset(h: *Handle, ms: u32) linksection(".ram_text") callconv(.c) c_int {
    return reset_callout(h, ms, clock_ticks);
}
fn reset_callout(h: *Handle, ms: u32, comptime now: anytype) linksection(".ram_text") c_int {
    // npl_freertos_callout_reset maps invalid timer arguments to INVALID_PARAM.
    // The 32-bit millisecond ABI queries use signed deltas.
    if (ms > 0x7fffffff) return invalid_param;
    const cs = cs_enter();
    defer cs.leave();
    if (pair_selected and !retirement.open) return invalid_param;
    const co = object(Callout, h);
    // IDF v6.1.1 npl_os_freertos.c:1154–1191 removes pending expiry on reset.
    event_reset(&co.event);
    // IDF's relative esp_timer uses microseconds. Keep the native timer
    // resolution for dispatch and cover one tick of snapshot quantization.
    co.deadline = active.observe_clock(now()) +% (@as(u64, @max(ms, 1)) * ticks_per_ms + 1);
    return 0;
}
fn callout_stop(h: *Handle) linksection(".ram_text") callconv(.c) void {
    const cs = cs_enter();
    defer cs.leave();
    if (h.ptr == null) return; // IDF permits stop on a zeroed callout.
    const co = object(Callout, h);
    // IDF v6.1.1 npl_os_freertos.c:1195–1221 cancels queued expiry on stop.
    event_reset(&co.event);
    co.deadline = null;
}
fn callout_deinit(h: *Handle) callconv(.c) void {
    if (h.ptr == null) return;
    const cs = cs_enter();
    defer cs.leave();
    const co = object(Callout, h);
    callout_stop(h);
    var it = &active.callouts;
    while (it.*) |item| {
        if (item == co) {
            it.* = item.next;
            break;
        }
        it = &item.next;
    }
    h.ptr = null;
    if (co.running) {
        co.destroy_pending = true;
    } else {
        event_deinit(&co.event);
        callback_allocator().destroy(co);
    }
}
fn callout_mem_reset(h: *Handle) linksection(".ram_text") callconv(.c) void {
    event_reset(&object(Callout, h).event);
}
fn callout_active(h: *Handle) linksection(".ram_text") callconv(.c) bool {
    const cs = cs_enter();
    defer cs.leave();
    return object(Callout, h).deadline != null;
}
fn callout_ticks(h: *Handle) linksection(".ram_text") callconv(.c) u32 {
    const cs = cs_enter();
    defer cs.leave();
    const end = object(Callout, h).deadline orelse return 0;
    return expiry_ms(end);
}
fn callout_remaining(h: *Handle, now: u32) linksection(".ram_text") callconv(.c) u32 {
    const cs = cs_enter();
    defer cs.leave();
    const end = object(Callout, h).deadline orelse return 0;
    const delta: i32 = @bitCast(expiry_ms(end) -% now);
    return if (delta > 0) @intCast(delta) else 0;
}
fn callout_arg(h: *Handle, arg: ?*anyopaque) linksection(".ram_text") callconv(.c) void {
    event_set_arg(&object(Callout, h).event, arg);
}
// The ABI reports the nominal expiry in milliseconds, as IDF v6.1.1
// npl_os_freertos.c:1239–1308 does. Dispatch uses the padded native deadline.
fn expiry_ms(end: u64) linksection(".ram_text") u32 {
    return @truncate((end -% 1) / ticks_per_ms);
}

fn callout_expired(now: u64, end: u64) bool {
    return @as(i64, @bitCast(now -% end)) >= 0;
}

/// Caller holds the interrupt mask across the hardware snapshot.
fn clock_ticks() linksection(".ram_text") u52 {
    if (callbacks.host_test) {
        if (@hasDecl(microzig, "ble_scheduler_test")) return microzig.radio_test.npl_clock_ticks;
        return 0;
    }
    if (pair_selected) return systimer.Unit.unit0.read_raw_resident(fail_clock);
    return systimer.Unit.unit0.read_resident();
}

fn fail_clock() linksection(".iram1.esp154") noreturn {
    fatal.panic("BLE NPL SYSTIMER snapshot failed");
}

fn time_get() linksection(".ram_text") callconv(.c) u32 {
    const cs = cs_enter();
    defer cs.leave();
    return @truncate(active.observe_clock(clock_ticks()) / ticks_per_ms);
}
fn time_convert(n: u32, out: *u32) linksection(".ram_text") callconv(.c) c_int {
    out.* = n;
    return 0;
}
fn time_identity(n: u32) linksection(".ram_text") callconv(.c) u32 {
    return n;
}
fn time_delay(ms: u32) linksection(".ram_text") callconv(.c) void {
    const duration = duration_ms(ms);
    if (pair_selected) {
        const clock = Park;
        if (clock.parked_backstop()) |backstop| clock.require_delay_fits(backstop, duration.to_ticks());
    }
    @call(.never_inline, rtos.sleep, .{duration});
}
fn critical_enter() linksection(".ram_text") callconv(.c) u32 {
    const enabled = microzig.cpu.interrupt.globally_enabled();
    microzig.cpu.interrupt.disable_interrupts();
    return @intFromBool(enabled);
}
fn critical_exit(enabled: u32) linksection(".ram_text") callconv(.c) void {
    if (enabled != 0) microzig.cpu.interrupt.enable_interrupts();
}
fn time_forever() linksection(".ram_text") callconv(.c) u32 {
    return 0xffffffff;
}
fn in_critical() linksection(".ram_text") callconv(.c) u8 {
    return @intFromBool(!microzig.cpu.interrupt.globally_enabled());
}
// A positive delay lets other tasks run even when a tick exceeds 1 ms.
pub inline fn wait_for_next_poll(comptime sleep: fn (rtos.Duration) void) void {
    sleep(duration_ms(1));
}

fn service(state: *State, comptime between_polls: fn (*State) void) void {
    while (true) {
        between_polls(state);
        // Select one expired callout at a time. Queue insertion is done with the
        // same IRQ mask as stop/deinit, so cancellation cannot free it under us.
        while (true) {
            const direct = blk: {
                const cs = cs_enter();
                defer cs.leave();
                if (pair_selected and !retirement.open) return;
                const now = state.observe_clock(clock_ticks());
                var it = state.callouts;
                while (it) |co| : (it = co.next) {
                    const end = co.deadline orelse continue;
                    if (!callout_expired(now, end)) continue;
                    co.deadline = null;
                    if (co.queue) |q| {
                        eventq_put(q, &co.event);
                        break :blk @as(?*Callout, null);
                    }
                    co.running = true;
                    if (pair_selected) retirement.running_calls += 1;
                    break :blk @as(?*Callout, co);
                }
                break;
            };
            if (direct) |co| {
                event_run(&co.event);
                const cs = cs_enter();
                defer cs.leave();
                co.running = false;
                if (pair_selected) retirement.running_calls -= 1;
                if (co.destroy_pending) {
                    event_deinit(&co.event);
                    callback_allocator().destroy(co);
                }
            }
        }
        if (pair_selected) {
            // Stop can wake an idle worker immediately. A concurrent stop
            // before registration leaves the semaphore available.
            retirement.wake.take_with_timeout(.{ .after = .from_ticks(1) }) catch |err| switch (err) {
                error.Timeout => {},
            };
        } else wait_for_next_poll(rtos.sleep);
    }
}

// IDF v6.1.1 nimble_npl_os.h, struct npl_funcs_t.
pub const Funcs = extern struct {
    p_ble_npl_os_started: @TypeOf(&started) = &started,
    p_ble_npl_get_current_task_id: @TypeOf(&current_task) = &current_task,
    p_ble_npl_eventq_init: @TypeOf(&eventq_init) = &eventq_init,
    p_ble_npl_eventq_deinit: @TypeOf(&eventq_deinit) = &eventq_deinit,
    p_ble_npl_eventq_get: @TypeOf(&eventq_get) = &eventq_get,
    p_ble_npl_eventq_put: @TypeOf(&eventq_put) = &eventq_put,
    p_ble_npl_eventq_remove: @TypeOf(&eventq_remove) = &eventq_remove,
    p_ble_npl_event_run: @TypeOf(&event_run) = &event_run,
    p_ble_npl_eventq_is_empty: @TypeOf(&eventq_empty) = &eventq_empty,
    p_ble_npl_event_init: @TypeOf(&event_init) = &event_init,
    p_ble_npl_event_deinit: @TypeOf(&event_deinit) = &event_deinit,
    p_ble_npl_event_reset: @TypeOf(&event_reset) = &event_reset,
    p_ble_npl_event_is_queued: @TypeOf(&event_queued) = &event_queued,
    p_ble_npl_event_get_arg: @TypeOf(&event_arg) = &event_arg,
    p_ble_npl_event_set_arg: @TypeOf(&event_set_arg) = &event_set_arg,
    p_ble_npl_mutex_init: @TypeOf(&mutex_init) = &mutex_init,
    p_ble_npl_mutex_deinit: @TypeOf(&mutex_deinit) = &mutex_deinit,
    p_ble_npl_mutex_pend: @TypeOf(&mutex_pend) = &mutex_pend,
    p_ble_npl_mutex_release: @TypeOf(&mutex_release) = &mutex_release,
    p_ble_npl_sem_init: @TypeOf(&sem_init) = &sem_init,
    p_ble_npl_sem_deinit: @TypeOf(&sem_deinit) = &sem_deinit,
    p_ble_npl_sem_pend: @TypeOf(&sem_pend) = &sem_pend,
    p_ble_npl_sem_release: @TypeOf(&sem_release) = &sem_release,
    p_ble_npl_sem_get_count: @TypeOf(&sem_count) = &sem_count,
    p_ble_npl_callout_init: @TypeOf(&callout_init) = &callout_init,
    p_ble_npl_callout_reset: @TypeOf(&callout_reset) = &callout_reset,
    p_ble_npl_callout_stop: @TypeOf(&callout_stop) = &callout_stop,
    p_ble_npl_callout_deinit: @TypeOf(&callout_deinit) = &callout_deinit,
    p_ble_npl_callout_mem_reset: @TypeOf(&callout_mem_reset) = &callout_mem_reset,
    p_ble_npl_callout_is_active: @TypeOf(&callout_active) = &callout_active,
    p_ble_npl_callout_get_ticks: @TypeOf(&callout_ticks) = &callout_ticks,
    p_ble_npl_callout_remaining_ticks: @TypeOf(&callout_remaining) = &callout_remaining,
    p_ble_npl_callout_set_arg: @TypeOf(&callout_arg) = &callout_arg,
    p_ble_npl_time_get: @TypeOf(&time_get) = &time_get,
    p_ble_npl_time_ms_to_ticks: @TypeOf(&time_convert) = &time_convert,
    p_ble_npl_time_ticks_to_ms: @TypeOf(&time_convert) = &time_convert,
    p_ble_npl_time_ms_to_ticks32: @TypeOf(&time_identity) = &time_identity,
    p_ble_npl_time_ticks_to_ms32: @TypeOf(&time_identity) = &time_identity,
    p_ble_npl_time_delay: @TypeOf(&time_delay) = &time_delay,
    p_ble_npl_hw_set_isr: ?*const fn (c_int, u32) callconv(.c) void = null,
    p_ble_npl_hw_enter_critical: @TypeOf(&critical_enter) = &critical_enter,
    p_ble_npl_hw_exit_critical: @TypeOf(&critical_exit) = &critical_exit,
    p_ble_npl_get_time_forever: @TypeOf(&time_forever) = &time_forever,
    p_ble_npl_hw_is_in_critical: @TypeOf(&in_critical) = &in_critical,
    p_ble_npl_eventq_put_to_front: @TypeOf(&eventq_front) = &eventq_front,
};
/// The controller keeps this pointer and reads the table on every call, from IRAM code
/// included, so the table is in RAM: IDF v6.1.1 copies `npl_funcs_ro` into internal RAM
/// (`npl_freertos_funcs_init`). `.dram1` is IDF's `DRAM_ATTR` section.
pub const funcs: Funcs linksection(".dram1.ble_npl_funcs") = .{};

fn no_op_event(_: *Handle) callconv(.c) void {}

test "BLE-only NPL worker allocation failure preserves the active route" {
    const Worker = struct {
        fn between_polls(_: *State) void {}
    };
    var incumbent: State = undefined;
    incumbent.init_in_place(std.testing.allocator);
    var rejected: State = undefined;
    rejected.init_in_place(.failing);
    const previous_context = active;
    active = &incumbent;
    defer active = previous_context;

    try std.testing.expectError(error.OutOfMemory, rejected.start(.lowest, Worker.between_polls));
    try std.testing.expectEqual(&incumbent, active);
}

test "BLE-only NPL event re-init finds the live handle and callout deinit returns its event" {
    var state: State = undefined;
    state.init_in_place(std.testing.allocator);
    try state.init_event_pool(1);
    defer state.deinit_event_pool();
    const previous_context = active;
    active = &state;
    defer active = previous_context;

    var event: Handle = undefined;
    var arg: u8 = 1;
    event_init(&event, no_op_event, null);
    const block = event.ptr;
    event.ptr = null;
    event_init(&event, no_op_event, &arg);
    try std.testing.expectEqual(block, event.ptr);
    try std.testing.expectEqual(@as(?*anyopaque, &arg), event_arg(&event));
    try std.testing.expectEqual(0, state.event_pool.num_free);
    event_deinit(&event);

    var callout: Handle = undefined;
    try std.testing.expectEqual(0, callout_init(&callout, null, no_op_event, null));
    try std.testing.expectEqual(block, object(Callout, &callout).event.ptr);
    callout_deinit(&callout);
    try std.testing.expectEqual(1, state.event_pool.num_free);
    try std.testing.expectEqual(0, state.event_pool.min_free);
}

test "BLE NPL event init fail-stops when the event pool is exhausted" {
    if (!@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    var state: State = undefined;
    state.init_in_place(std.testing.allocator);
    try state.init_event_pool(0);
    active = &state;
    var event: Handle = undefined;
    event_init(&event, no_op_event, null);
}

test "BLE-only NPL callout init handles event pool exhaustion" {
    if (is_h2 and !@hasDecl(@import("root"), "stop_panic_runner"))
        return error.SkipZigTest;
    var state: State = undefined;
    state.init_in_place(std.testing.allocator);
    try state.init_event_pool(0);
    defer state.deinit_event_pool();
    const previous_context = active;
    active = &state;
    defer active = previous_context;
    var handle: Handle = .{ .ptr = null };
    try std.testing.expectEqual(no_memory, callout_init(&handle, null, no_op_event, null));
    try std.testing.expectEqual(null, handle.ptr);
    try std.testing.expectEqual(null, state.callouts);
    try std.testing.expectEqual(null, state.events);
}

// H2 does not depend on the C6 reset coordinator.
const pair_selected = @import("../radios.zig").ieee802154_coex_selected;
const Park = if (pair_selected) microzig.hal.radio.bluetooth.NplPark else void;

/// The registered park backstop for a blocking wait of the parked lifecycle task.
fn npl_backstop(comptime fault: []const u8) if (pair_selected) ?Park.NplBackstop else ?void {
    if (!pair_selected) return null;
    const backstop = Park.parked_backstop() orelse return null;
    return .{ .backstop = backstop, .fault = fault };
}

// The name matches the BLE-only C6 host filter but not the H2 one.
test "C6 BLE-only and coexistence callout init returns ENOMEM when callout allocation fails" {
    if (is_h2) return error.SkipZigTest;
    heap_record.reset_for_test();
    var state: State = undefined;
    state.init_in_place(.failing);
    const previous_context = active;
    active = &state;
    defer active = previous_context;
    var handle: Handle = .{ .ptr = null };
    const before = heap_record.here();
    const result = callout_init(&handle, null, no_op_event, null);
    const after = heap_record.here();
    try std.testing.expectEqual(no_memory, result);
    try std.testing.expectEqual(null, handle.ptr);
    try heap_record.expect_failure_between(1, @sizeOf(Callout), before, after);
}

test "BLE NPL mutex and semaphore init return INVALID_PARAM and set the record" {
    heap_record.reset_for_test();
    var state: State = undefined;
    state.init_in_place(.failing);
    const previous_context = active;
    active = &state;
    defer active = previous_context;
    var handle: Handle = .{ .ptr = null };
    var before = heap_record.here();
    var result = mutex_init(&handle);
    var after = heap_record.here();
    try std.testing.expectEqual(invalid_param, result);
    try heap_record.expect_failure_between(1, @sizeOf(Mutex), before, after);
    before = heap_record.here();
    result = sem_init(&handle, 0);
    after = heap_record.here();
    try std.testing.expectEqual(invalid_param, result);
    try heap_record.expect_failure_between(2, @sizeOf(rtos.Semaphore), before, after);
    try std.testing.expectEqual(null, handle.ptr);
}

test "BLE NPL allocation through the coexistence hook allocator sets the record" {
    heap_record.reset_for_test();
    var state: State = undefined;
    state.init_in_place(.failing);
    var memory: @import("startup_memory.zig").StartupMemory = .{ .backing = state.allocator() };
    state.hook_allocator = memory.allocator();
    const previous_context = active;
    active = &state;
    defer active = previous_context;
    var handle: Handle = .{ .ptr = null };
    try std.testing.expectEqual(invalid_param, mutex_init(&handle));
    try std.testing.expectEqual(1, heap_record.snapshot().count);
}

test "the fail-stop option stops on a failed NPL mutex init" {
    if (!heap_record.fail_stop or !@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    heap_record.reset_for_test();
    var state: State = undefined;
    state.init_in_place(.failing);
    active = &state;
    var handle: Handle = .{ .ptr = null };
    _ = mutex_init(&handle);
}

test "BLE NPL eventq init fail-stops when its allocation fails" {
    if (!@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    const root = @import("root");
    heap_record.reset_for_test();
    var state: State = undefined;
    state.init_in_place(std.testing.allocator);
    active = &state;
    var queues: [2]Handle = @splat(.{ .ptr = null });
    for (&queues, 0..) |*queue, pass| {
        if (pass == 1) state.init_in_place(.failing);
        root.slot_call.before = heap_record.here();
        eventq_init(queue);
        root.slot_call.after = heap_record.here();
    }
}

test "the bench fault at NPL eventq init takes the NPL fail-stop" {
    if (!@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    heap_record.reset_for_test();
    var state: State = undefined;
    state.init_in_place(std.testing.allocator);
    active = &state;
    heap_record.test_fault_site = .npl_eventq_init;
    var queue: Handle = .{ .ptr = null };
    eventq_init(&queue);
}

test "H2 callout init fail-stops when the callout allocation fails" {
    if (!@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    const root = @import("root");
    heap_record.reset_for_test();
    var state: State = undefined;
    state.init_in_place(std.testing.allocator);
    try state.init_event_pool(1);
    active = &state;
    var handles: [2]Handle = @splat(.{ .ptr = null });
    for (&handles, 0..) |*handle, pass| {
        if (pass == 1) state.init_in_place(.failing);
        root.slot_call.before = heap_record.here();
        _ = callout_init(handle, null, no_op_event, null);
        root.slot_call.after = heap_record.here();
    }
}

fn check_queued_expiry(comptime reset: bool) !void {
    const expect = std.testing.expectEqual;
    var state: State = undefined;
    state.init_in_place(std.testing.allocator);
    try state.init_event_pool(1);
    defer state.deinit_event_pool();
    const previous_context = active;
    active = &state;
    defer active = previous_context;
    var caller: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    rtos.TestScheduler.init(&caller);

    var queue: Handle = .{ .ptr = null };
    eventq_init(&queue);
    defer eventq_deinit(&queue);
    var handle: Handle = .{ .ptr = null };
    try expect(0, callout_init(&handle, &queue, no_op_event, null));
    defer callout_deinit(&handle);
    const co = object(Callout, &handle);
    // The service loop clears the old deadline when it queues an expiry.
    eventq_put(&queue, &co.event);
    try expect(true, event_queued(&co.event));
    try expect(false, callout_active(&handle));

    if (reset) {
        const Clock = struct {
            fn now() u52 {
                return 100 * ticks_per_ms;
            }
        };
        try expect(0, reset_callout(&handle, 20, Clock.now));
        try expect(120, callout_ticks(&handle));
        try expect(true, callout_active(&handle));
    } else {
        callout_stop(&handle);
        try expect(false, callout_active(&handle));
    }
    try expect(false, event_queued(&co.event));
    try expect(null, eventq_get(&queue, 0));
}

test "BLE-only NPL event queue leaves a late event queued after a successful wake" {
    if (!@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
    const Model = struct {
        var queue: *EventQueue = undefined;
        var event: *Event = undefined;
        var expected: rtos.ResolvedTimeout = undefined;

        fn wait(_: *rtos.Semaphore, deadline: rtos.ResolvedTimeout) rtos.TimeoutError!void {
            std.debug.assert(deadline == expected);
            queue.head = event;
            queue.tail = event;
            event.queue = queue;
            rtos.TestScheduler.tick(); // The deadline passes on return from the wait.
        }
    };
    var caller: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    rtos.TestScheduler.init(&caller);
    var q: EventQueue = .{};
    var handle: Handle = .{ .ptr = null };
    var event: Event = .{ .handle = &handle, .callback = no_op_event, .arg = null };
    Model.queue = &q;
    Model.event = &event;
    Model.expected = .after_at(0, .from_ticks(1));

    const cs = cs_enter();
    defer cs.leave();
    try std.testing.expectEqual(null, eventq_get_until(&q, Model.expected, Model.wait, {}));
    try std.testing.expect(q.head == &event and q.tail == &event);
    try std.testing.expectEqual(&handle, eventq_get_until(&q, .non_blocking, Model.wait, {}).?);
}

test "BLE-only NPL event queue takes a queued event before consulting the backstop" {
    if (!@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
    const Passed = struct {
        pub fn remaining_ticks(_: @This()) rtos.TimeoutError!u32 {
            @panic("a queued event or a non-blocking get consulted the backstop");
        }
        fn wait(_: *rtos.Semaphore, _: rtos.ResolvedTimeout) rtos.TimeoutError!void {
            unreachable;
        }
    };
    var caller: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    rtos.TestScheduler.init(&caller);
    var q: EventQueue = .{};
    var handle: Handle = .{ .ptr = null };
    var event: Event = .{ .handle = &handle, .callback = no_op_event, .arg = null };
    q.head = &event;
    q.tail = &event;
    event.queue = &q;

    const cs = cs_enter();
    defer cs.leave();
    const backstop: ?Passed = .{};
    try std.testing.expectEqual(&handle, eventq_get_until(&q, .after_at(0, .from_ticks(1)), Passed.wait, backstop).?);
    try std.testing.expect(q.head == null and q.tail == null);
    try std.testing.expectEqual(null, eventq_get_until(&q, .non_blocking, Passed.wait, backstop));
}

test "BLE-only NPL reset after queued expiry cancels that event" {
    if (!@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
    try check_queued_expiry(true);
}

test "BLE-only NPL stop after queued expiry cancels that event" {
    if (!@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
    try check_queued_expiry(false);
}

test "H2 BLE-only NPL rounds positive delays and waits at 100 Hz" {
    if (!@hasDecl(microzig, "ble_scheduler_test") or !is_h2)
        return error.SkipZigTest;
    const expect = std.testing.expectEqual;
    try expect(100, rtos.Duration.tick_hz);
    try expect(.non_blocking, timeout(0));
    try expect(.never, timeout(0xffffffff));
    try expect(0, duration_ms(0).to_ticks());
    try expect(2, timeout(1).after.to_ticks());
    try expect(2, duration_ms(9).to_ticks());
    try expect(2, timeout(10).after.to_ticks());
    try expect(3, timeout(11).after.to_ticks());
    try expect(410_001, timeout(4_100_000).after.to_ticks());
    try expect(429_496_731, timeout(0xfffffffe).after.to_ticks());
    try expect(410_001, duration_ms(4_100_000).to_ticks());
    try expect(429_496_731, duration_ms(0xffffffff).to_ticks());

    const Sleep = struct {
        var ticks: u64 = 0;
        fn record(duration: rtos.Duration) void {
            ticks = duration.to_ticks();
        }
    };
    wait_for_next_poll(Sleep.record);
    try expect(2, Sleep.ticks);
}

test "BLE-only NPL callout waits the full interval across timer boundaries" {
    if (!@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
    const Fake = struct {
        var tick: u52 = 0;
        fn now() u52 {
            return tick;
        }
    };
    var state: State = undefined;
    state.init_in_place(std.testing.allocator);
    try state.init_event_pool(1);
    defer state.deinit_event_pool();
    const previous_context = active;
    active = &state;
    defer active = previous_context;
    var handle: Handle = .{ .ptr = null };
    try std.testing.expectEqual(0, callout_init(&handle, null, no_op_event, null));
    defer callout_deinit(&handle);

    for ([_]u52{ ticks_per_ms - 1, std.math.maxInt(u52) }) |start| {
        Fake.tick = start;
        try std.testing.expectEqual(0, reset_callout(&handle, 1, Fake.now));
        const end = object(Callout, &handle).deadline.?;
        try std.testing.expect(!callout_expired(state.observe_clock(start +% 1), end));
        try std.testing.expect(!callout_expired(state.observe_clock(start +% ticks_per_ms), end));
        try std.testing.expect(callout_expired(state.observe_clock(start +% (ticks_per_ms + 1)), end));
    }
}

test "BLE-only NPL callout queries use a continuous millisecond clock across timer rollover" {
    if (!@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
    const expect = std.testing.expectEqual;
    var state: State = undefined;
    state.init_in_place(std.testing.allocator);
    try state.init_event_pool(1);
    defer state.deinit_event_pool();
    active = &state;
    defer active = undefined;
    const clock = &microzig.radio_test.npl_clock_ticks;
    defer clock.* = 0;
    var handle: Handle = .{ .ptr = null };
    try expect(0, funcs.p_ble_npl_callout_init(&handle, null, no_op_event, null));
    defer funcs.p_ble_npl_callout_deinit(&handle);

    const wrap: u64 = 1 << 52;
    const start = wrap - ticks_per_ms / 2;
    const start_ms: u32 = @truncate(start / ticks_per_ms);
    const after_wrap_ms: u32 = @truncate(wrap / ticks_per_ms);
    clock.* = @truncate(start);
    try expect(start_ms, funcs.p_ble_npl_time_get());
    try expect(0, funcs.p_ble_npl_callout_reset(&handle, 1));
    try expect(start_ms +% 1, funcs.p_ble_npl_callout_get_ticks(&handle));
    try expect(1, funcs.p_ble_npl_callout_remaining_ticks(&handle, funcs.p_ble_npl_time_get()));

    clock.* = 0;
    try expect(after_wrap_ms, funcs.p_ble_npl_time_get());
    try expect(start_ms +% 1, funcs.p_ble_npl_callout_get_ticks(&handle));
    try expect(1, funcs.p_ble_npl_callout_remaining_ticks(&handle, funcs.p_ble_npl_time_get()));

    clock.* = ticks_per_ms;
    try expect(after_wrap_ms +% 1, funcs.p_ble_npl_time_get());
    try expect(start_ms +% 1, funcs.p_ble_npl_callout_get_ticks(&handle));
    try expect(0, funcs.p_ble_npl_callout_remaining_ticks(&handle, funcs.p_ble_npl_time_get()));
}

test "BLE-only NPL returns the FreeRTOS ABI values on failure" {
    if (!@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
    const expect = std.testing.expectEqual;
    var state: State = undefined;
    state.init_in_place(std.mem.Allocator.failing);
    active = &state;
    defer active = undefined;
    var caller: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    rtos.TestScheduler.init(&caller);
    var handle: Handle = .{ .ptr = null };
    try expect(3, mutex_init(&handle));
    try expect(3, mutex_deinit(&handle));
    try expect(3, mutex_pend(&handle, 0));
    try expect(3, mutex_release(&handle));
    try expect(3, sem_init(&handle, 0));
    try expect(3, sem_deinit(&handle));
    try expect(3, sem_pend(&handle, 0));
    try expect(3, sem_release(&handle));
    try expect(null, handle.ptr);

    var other: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    var mutex: Mutex = .{ .owner = &other, .depth = 1, .base = .{ .state = .{ .owner = &other } } };
    handle.ptr = &mutex;
    try expect(6, mutex_pend(&handle, 0));
    try expect(5, mutex_release(&handle));
    var sem: rtos.Semaphore = .init(0, 128);
    handle.ptr = &sem;
    try expect(6, sem_pend(&handle, 0));
    var queue: EventQueue = .{};
    handle.ptr = &queue;
    try expect(null, eventq_get(&handle, 0));
    const Clock = struct {
        fn now() u52 {
            unreachable; // An invalid timeout is rejected before reading time.
        }
    };
    try expect(3, reset_callout(&handle, 0x80000000, Clock.now));
}

test "BLE-only NPL ISR callbacks try available and occupied objects without switching" {
    var current: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    rtos.TestScheduler.init(&current);
    var semaphore: rtos.Semaphore = .init(1, 1);
    var sem_handle: Handle = .{ .ptr = &semaphore };
    var mutex: Mutex = .{};
    var mutex_handle: Handle = .{ .ptr = &mutex };
    var events: EventQueue = .{};
    var queue_handle: Handle = .{ .ptr = &events };
    var event_handle: Handle = undefined;
    var event: Event = .{ .handle = &event_handle, .arg = null, .callback = undefined };
    event_handle = .{ .ptr = &event };

    try std.testing.expectEqual(0, mutex_pend(&mutex_handle, 0));
    {
        const isr = rtos.TestScheduler.enter_isr();
        defer isr.leave();
        try std.testing.expectEqual(null, eventq_get(&queue_handle, 0));
        eventq_put(&queue_handle, &event_handle);
        try std.testing.expectEqual(&event_handle, eventq_get(&queue_handle, 0));
        try std.testing.expectEqual(null, eventq_get(&queue_handle, 0));
        try std.testing.expectEqual(0, sem_pend(&sem_handle, 0));
        try std.testing.expectEqual(timed_out, sem_pend(&sem_handle, 0));
        try std.testing.expectEqual(0, sem_release(&sem_handle));
        try std.testing.expectEqual(0, sem_pend(&sem_handle, 0));
        try std.testing.expectEqual(timed_out, mutex_pend(&mutex_handle, 0));
        try std.testing.expectEqual(bad_mutex, mutex_release(&mutex_handle));
    }
    try std.testing.expectEqual(0, mutex_release(&mutex_handle));
    {
        const isr = rtos.TestScheduler.enter_isr();
        defer isr.leave();
        try std.testing.expectEqual(0, mutex_pend(&mutex_handle, 0));
        try std.testing.expectEqual(timed_out, mutex_pend(&mutex_handle, 0));
        try std.testing.expectEqual(0, mutex_release(&mutex_handle));
    }
    try std.testing.expectEqual(null, current.owned_mutexes);
    try std.testing.expectEqual(null, mutex.base.state.owner);
    try std.testing.expectEqual(null, mutex.base.interrupt_owner);
    try std.testing.expectEqual(null, semaphore.wait_queue.list.first);
    try std.testing.expectEqual(&current, rtos.get_current_task());
}
