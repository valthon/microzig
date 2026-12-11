//! Context-free allocation and task callbacks shared by the radio blobs.
const std = @import("std");
const microzig = @import("microzig");
const rtos = @import("../rtos.zig");
const shared_heap = @import("shared_heap.zig");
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
/// `Allocator.failing` until then. A single-radio image returns
/// `gpa`, which the first owner's `radio.init` writes in a critical section.
pub inline fn callback_allocator() std.mem.Allocator {
    return if (coex_enabled) shared_heap.callback_allocator() else gpa;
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
    log.debug("malloc {}", .{len});

    const alloc_len = prefixed_len(len) orelse return null;
    const buf = callback_allocator().rawAlloc(alloc_len, allocation_alignment, @returnAddress()) orelse {
        log.warn("failed to allocate memory: {}", .{len});
        return null;
    };
    return store_prefix(buf, len);
}

pub fn calloc(number: usize, size: usize) callconv(.c) ?*anyopaque {
    const total_size = std.math.mul(usize, number, size) catch return null;
    if (malloc(total_size)) |ptr| {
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
    const buf = allocator.rawAlloc(alloc_len, allocation_alignment, caller) orelse return null;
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
) ?*rtos.Task {
    return spawn_task_from(callback_allocator(), task_func, name, stack_depth, param, prio, start_suspended);
}

pub inline fn spawn_task_from(
    allocator: std.mem.Allocator,
    task_func: ?*anyopaque,
    name: [*c]const u8,
    stack_depth: u32,
    param: ?*anyopaque,
    prio: u32,
    comptime start_suspended: bool,
) ?*rtos.Task {
    if (stack_depth == 0) return null;
    const debug_stack_extra = if (builtin.mode == .debug) 6000 else 0;
    const stack_size = std.math.add(u32, stack_depth, debug_stack_extra) catch return null;
    const task_entry: *const fn (param: ?*anyopaque) callconv(.c) noreturn = @ptrCast(@alignCast(task_func));
    const priority: rtos.Priority = @fromBackingInt(@truncate(prio));
    const schedule = if (start_suspended) @import("task_prepare.zig").prepare_task else rtos.spawn;
    const task: *rtos.Task = schedule(allocator, task_wrapper, .{ task_entry, param }, .{
        .name = std.mem.span(name),
        .priority = if (start_suspended and priority == .idle) .lowest else priority,
        .stack_size = stack_size,
    }) catch {
        log.warn("failed to create task", .{});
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
