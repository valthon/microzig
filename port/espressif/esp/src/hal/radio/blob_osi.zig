//! Context-free allocation and task callbacks shared by the radio blobs.
const std = @import("std");
const microzig = @import("microzig");
const rtos = @import("../rtos.zig");
const shared_heap = @import("shared_heap.zig");
const heap_record = @import("heap_record.zig");
const builtin = @import("builtin");
const coex_enabled = microzig.options.hal.radio.radios.coexistence();
const log = std.log.scoped(.esp_radio_osi);

/// The allocator of the blob-facing C callbacks in this file. The blobs
/// call `malloc(size_t)` and `free(void *)` by symbol, and the adapter
/// table's `void *(*_malloc)(size_t size)` and `void (*_free)(void *p)`
/// (esp-wifi-sys `c/include/esp_private/wifi_os_adapter.h:73-74`) carry no
/// context argument, so these callbacks cannot be handed an allocator.
///
/// Read by those callbacks (`malloc`, `calloc`, `free`, the semaphore,
/// mutex, queue and task create and delete slots, `timer_setfn` and
/// `timer_done`) and by the Zig code that frees what they allocated: the
/// Wi-Fi PP task, the eloop reservation, the radio timer worker and nodes.
///
/// A coexistence image keeps no allocator here: this reads the route
/// `radio.attach_shared_heap` writes once (`shared_heap.zig`), and returns
/// `Allocator.failing` until then. A single-radio image returns `gpa`,
/// which the first owner's `radio.init` writes in a critical section,
/// wrapped in the recording allocator (`heap_record.zig`) unless it
/// already records.
pub inline fn callback_allocator() std.mem.Allocator {
    return if (coex_enabled) shared_heap.callback_allocator() else heap_record.over(&gpa);
}

/// Single-radio images only; see `callback_allocator`.
pub var gpa: if (coex_enabled) void else std.mem.Allocator = if (coex_enabled) {} else undefined;

pub fn __assert_func(
    file: ?[*:0]const u8,
    line: u32,
    func: ?[*:0]const u8,
    failed_expr: ?[*:0]const u8,
) callconv(.c) void {
    switch (builtin.mode) {
        .Debug, .ReleaseSafe => {
            log.err("assertion failed: `{s}` in file {s}, line {}, function {s}", .{
                failed_expr orelse "",
                file orelse "",
                line,
                func orelse "",
            });
            @panic("assertion failed");
        },
        .ReleaseSmall, .ReleaseFast => @panic("assertion failed"),
    }
}

pub const allocation_alignment: std.mem.Alignment = .@"8";
const prefix_size = allocation_alignment.toByteUnits();

pub inline fn prefixed_len(len: usize) ?usize {
    if (len == 0) return null;
    return std.math.add(usize, prefix_size, len) catch null;
}

pub inline fn store_prefix(buf: [*]u8, len: usize) *anyopaque {
    const stored_len: *usize = @ptrCast(@alignCast(buf));
    stored_len.* = len;
    return @ptrFromInt(@intFromPtr(buf) + prefix_size);
}

pub fn malloc(len: usize) callconv(.c) ?*anyopaque {
    return malloc_at(len, @returnAddress());
}

/// `malloc` for a slot that passes its own return address, the blob's call
/// site, as `caller`. A failure is in the exhaustion record; a task logs it
/// once per episode and an ISR never does.
pub fn malloc_at(len: usize, caller: usize) ?*anyopaque {
    log.debug("malloc {}", .{len});

    const alloc_len = prefixed_len(len) orelse return null;
    heap_record.fault_site(.blob_malloc);
    const result = callback_allocator().rawAlloc(alloc_len, allocation_alignment, caller);
    heap_record.fault_site_done(.blob_malloc);
    const buf = result orelse {
        if (heap_record.claim_log()) log.warn("failed to allocate memory: {}", .{len});
        heap_record.slot_failed();
        return null;
    };
    return store_prefix(buf, len);
}

pub fn calloc(number: usize, size: usize) callconv(.c) ?*anyopaque {
    const total_size = std.math.mul(usize, number, size) catch return null;
    if (malloc_at(total_size, @returnAddress())) |ptr| {
        @memset(@as([*]u8, @ptrCast(ptr))[0..total_size], 0);
        return ptr;
    }
    return null;
}

pub inline fn prefixed_buffer(ptr: *anyopaque) []u8 {
    const buf_ptr: [*]u8 = @ptrFromInt(@intFromPtr(ptr) - prefix_size);
    const buf_len: *usize = @ptrCast(@alignCast(buf_ptr));
    return buf_ptr[0 .. prefix_size + buf_len.*];
}

pub fn free(ptr: ?*anyopaque) callconv(.c) void {
    log.debug("free {?}", .{ptr});

    // The Wi-Fi driver sometimes frees null.
    if (ptr == null) return;
    callback_allocator().rawFree(prefixed_buffer(ptr.?), allocation_alignment, @returnAddress());
}

pub inline fn malloc_from(allocator: std.mem.Allocator, len: usize, caller: usize) ?*anyopaque {
    const alloc_len = prefixed_len(len) orelse return null;
    const buf = allocator.rawAlloc(alloc_len, allocation_alignment, caller) orelse {
        heap_record.slot_failed();
        return null;
    };
    return store_prefix(buf, len);
}

pub inline fn free_to(allocator: std.mem.Allocator, ptr: *anyopaque, caller: usize) void {
    allocator.rawFree(prefixed_buffer(ptr), allocation_alignment, caller);
}

fn task_wrapper(
    task_entry: *const fn (param: ?*anyopaque) callconv(.c) noreturn,
    param: ?*anyopaque,
) noreturn {
    task_entry(param);
}

pub fn spawn_task(
    task_func: ?*anyopaque,
    name: [*c]const u8,
    stack_depth: u32,
    param: ?*anyopaque,
    prio: u32,
    comptime start_suspended: bool,
    caller: usize,
) ?*rtos.Task {
    return spawn_task_from(callback_allocator(), task_func, name, stack_depth, param, prio, start_suspended, caller);
}

pub inline fn spawn_task_from(
    allocator: std.mem.Allocator,
    task_func: ?*anyopaque,
    name: [*c]const u8,
    stack_depth: u32,
    param: ?*anyopaque,
    prio: u32,
    comptime start_suspended: bool,
    caller: usize,
) ?*rtos.Task {
    if (stack_depth == 0) return null;
    const debug_stack_extra = if (builtin.mode == .debug) 6000 else 0;
    const stack_size = std.math.add(u32, stack_depth, debug_stack_extra) catch return null;
    const task_entry: *const fn (param: ?*anyopaque) callconv(.c) noreturn = @ptrCast(@alignCast(task_func));
    const priority: rtos.Priority = @fromBackingInt(@truncate(prio));
    const schedule = if (start_suspended) @import("task_prepare.zig").prepare_task else rtos.spawn_at;
    const task: *rtos.Task = schedule(allocator, task_wrapper, .{ task_entry, param }, .{
        .name = std.mem.span(name),
        .priority = if (start_suspended and priority == .idle) .lowest else priority,
        .stack_size = stack_size,
    }, caller) catch {
        log.warn("failed to create task", .{});
        heap_record.slot_failed();
        return null;
    };

    return task;
}

pub fn delete_blob_task(
    handle: ?*anyopaque,
    current: *rtos.Task,
    retained_worker: ?*rtos.Task,
    comptime delete_other: anytype,
    comptime yield: anytype,
) void {
    rtos.require_task_context();
    const task: *rtos.Task = @ptrCast(@alignCast(handle orelse return yield(.exit)));
    if (task == current) return yield(.exit);
    if (task != retained_worker) rtos.require_reap_context();
    delete_other(task);
    if (task != retained_worker) rtos.free_exited_task(callback_allocator(), task);
}

/// Host tests: route the callback allocator to a test allocator in either
/// image class, through `shared_heap.zig:TestRoute` in coexistence and
/// through `gpa` in a single-radio image. Restore with `restore`.
pub const TestCallbackRoute = struct {
    shared: if (coex_enabled) shared_heap.TestRoute else void = if (coex_enabled) .{} else {},
    previous: if (coex_enabled) void else std.mem.Allocator = undefined,

    pub fn install(self: *TestCallbackRoute, a: std.mem.Allocator) void {
        comptime std.debug.assert(builtin.is_test);
        if (coex_enabled) self.shared.install(a) else {
            self.previous = gpa;
            gpa = a;
        }
    }

    pub fn reroute(self: *TestCallbackRoute, a: std.mem.Allocator) void {
        if (coex_enabled) self.shared.reroute(a) else gpa = a;
    }

    pub fn restore(self: *TestCallbackRoute) void {
        if (coex_enabled) self.shared.restore() else gpa = self.previous;
    }
};

test "spawn_task_from passes its caller to a running task's allocation" {
    heap_record.reset_for_test();
    var current: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    rtos.TestScheduler.init(&current);
    const failing: std.mem.Allocator = .failing;
    const recording: heap_record.Recording = .{ .backing = &failing };
    var memory: @import("ble/startup_memory.zig").StartupMemory = .{ .backing = recording.allocator() };
    memory.publish();
    const Entry = struct {
        fn run(_: ?*anyopaque) callconv(.c) noreturn {
            unreachable; // The allocation fails before the task exists.
        }
    };
    const entry: *anyopaque = @ptrCast(@constCast(&Entry.run));
    const caller: usize = 0x4038_1234;
    try std.testing.expectEqual(null, spawn_task_from(memory.allocator(), entry, "ble", 512, null, 1, false, caller));
    try std.testing.expectEqual(1, heap_record.snapshot().count);
    try std.testing.expectEqual(caller, heap_record.snapshot().last_return_address);
}

fn fail_stop_probe() bool {
    return heap_record.fail_stop and @hasDecl(@import("root"), "stop_panic_runner");
}

test "the fail-stop option stops on the first failed blob slot allocation" {
    if (!fail_stop_probe()) return error.SkipZigTest;
    heap_record.reset_for_test();
    var route: TestCallbackRoute = .{};
    route.install(.failing);
    _ = malloc(8);
}

test "the fail-stop option stops on a slot failure in an ISR that interrupted a marked task" {
    if (!fail_stop_probe()) return error.SkipZigTest;
    heap_record.reset_for_test();
    var route: TestCallbackRoute = .{};
    route.install(.failing);
    _ = heap_record.begin_reported();
    _ = rtos.TestScheduler.enter_isr();
    _ = malloc(8);
}

test "the fail-stop option stops on another task's slot failure during a marked call" {
    if (!fail_stop_probe()) return error.SkipZigTest;
    const callbacks = @import("callback_context.zig");
    heap_record.reset_for_test();
    var route: TestCallbackRoute = .{};
    route.install(.failing);
    var marked: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    var other: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    callbacks.host_current = &marked;
    _ = heap_record.begin_reported();
    callbacks.host_current = &other;
    _ = malloc(8);
}

test "the bench fault at blob malloc takes the fail-stop option's stop" {
    if (!fail_stop_probe()) return error.SkipZigTest;
    heap_record.reset_for_test();
    var route: TestCallbackRoute = .{};
    route.install(std.testing.allocator);
    heap_record.test_fault_site = .blob_malloc;
    _ = malloc(8);
}

test "the bench blob_malloc fault does not arm inside a reported blob call" {
    if (comptime !fail_stop_probe()) return error.SkipZigTest;
    const root = @import("root");
    heap_record.reset_for_test();
    root.esp_coex_fault_reached = false;
    var route: TestCallbackRoute = .{};
    route.install(std.testing.allocator);
    defer route.restore();
    heap_record.test_fault_site = .blob_malloc;
    defer heap_record.test_fault_site = null;
    const saved = heap_record.begin_reported();
    free(malloc(8) orelse return error.OutOfMemory);
    heap_record.end_reported(saved);
    try std.testing.expect(!root.esp_coex_fault_reached);
}

test "blob malloc returns null, sets the record and logs once per episode" {
    const root = @import("root");
    if (!@hasDecl(root, "stop_panic_runner")) return error.SkipZigTest;
    heap_record.reset_for_test();
    var route: TestCallbackRoute = .{};
    route.install(std.testing.allocator);
    defer route.restore();

    // A successful call's own debug lines, the baseline for each failure.
    var logs = root.osi_logs;
    const block = malloc(8) orelse return error.OutOfMemory;
    const quiet = root.osi_logs - logs;
    free(block);

    route.reroute(.failing);
    for ([_]usize{ 1, 0, 0 }) |expected| {
        logs = root.osi_logs;
        try std.testing.expectEqual(null, malloc(24));
        try std.testing.expectEqual(quiet + expected, root.osi_logs - logs);
    }
    try std.testing.expectEqual(3, heap_record.snapshot().count);
    try std.testing.expectEqual(prefixed_len(24).?, heap_record.snapshot().last_size);

    // A success closes the episode; the next failure logs once more.
    route.reroute(std.testing.allocator);
    free(malloc(8) orelse return error.OutOfMemory);
    route.reroute(.failing);
    logs = root.osi_logs;
    try std.testing.expectEqual(null, calloc(2, 8));
    try std.testing.expectEqual(quiet + 1, root.osi_logs - logs);
    try std.testing.expectEqual(4, heap_record.snapshot().count);
}
