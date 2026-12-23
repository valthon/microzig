//! Internal task allocation shared by the scheduler and the radio blob adapters.
const std = @import("std");
const microzig = @import("microzig");
const rtos = @import("../rtos.zig");
const host_test = @import("callback_context.zig").host_test;
const TrapFrame = if (host_test) void else microzig.cpu.TrapFrame;
const rtos_options = microzig.options.hal.rtos;
const s31 = @hasDecl(microzig, "config") and !host_test and @import("../compatibility.zig").chip == .esp32_s31;

pub const STACK_ALIGN: std.mem.Alignment = .@"16";
pub const EXTRA_STACK_SIZE = @max(@sizeOf(TrapFrame), 32 * @sizeOf(usize));
/// Allocate a task off the ready queue. The owner must make it ready or
/// detach and reclaim it. `caller` is the return address the allocator
/// receives: this function is inline, so it cannot read a useful one itself.
/// `null` keeps `alignedAlloc`, whose return address is inside its caller:
/// `rtos.spawn` passes it, so images without a radio keep their code.
pub inline fn prepare_task(
    gpa: std.mem.Allocator,
    comptime function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
    options: rtos.SpawnOptions,
    caller: ?usize,
) !*rtos.Task {
    if (comptime s31) rtos.require_task_context();
    const Args = @TypeOf(args);
    const args_align: std.mem.Alignment = comptime .fromByteUnits(@alignOf(Args));

    const result_type_info = @typeInfo(@typeInfo(@TypeOf(function)).@"fn".return_type.?);
    switch (result_type_info) {
        .noreturn, .void => {},
        else => @compileError("the return type of an rtos task must be noreturn or void"),
    }

    const TypeErased = struct {
        fn call() callconv(.c) void {
            if (comptime s31) rtos.require_task_context();
            // interrupts are initially disabled in new tasks
            microzig.cpu.interrupt.enable_interrupts();

            const context_ptr: *const Args =
                @ptrFromInt(args_align.forward(@intFromPtr(rtos.get_current_task()) + @sizeOf(rtos.Task)));

            @call(.auto, function, context_ptr.*);

            if (result_type_info != .noreturn) {
                rtos.yield(.exit);
                unreachable;
            }
        }
    };

    const alloc_align = comptime STACK_ALIGN.max(.of(rtos.Task)).max(args_align);

    const args_start = args_align.forward(@sizeOf(rtos.Task));
    const stack_start = STACK_ALIGN.forward(args_start + @sizeOf(Args));
    const stack_payload_end = std.math.add(usize, stack_start, options.stack_size) catch return error.OutOfMemory;
    const padding = STACK_ALIGN.toByteUnits() - 1;
    const padded_end = std.math.add(usize, stack_payload_end, EXTRA_STACK_SIZE + padding) catch return error.OutOfMemory;
    const stack_end = STACK_ALIGN.backward(padded_end);

    const alloc_size = stack_end;
    const raw_alloc = if (caller) |ret_addr|
        try gpa.allocAdvancedWithRetAddr(u8, alloc_align, alloc_size, ret_addr)
    else
        try gpa.alignedAlloc(u8, alloc_align, alloc_size);

    const task: *rtos.Task = @ptrCast(@alignCast(raw_alloc));

    const task_args: *Args = @ptrCast(@alignCast(raw_alloc[args_start..][0..@sizeOf(Args)]));
    task_args.* = args;

    const stack: []u8 = raw_alloc[stack_start..stack_end];
    if (!host_test) {
        if (rtos_options.paint_stack_byte) |paint_byte| @memset(stack, paint_byte);
    }

    task.* = .{
        .name = options.name,
        .context = .{
            .sp = stack[stack.len..].ptr,
            .pc = if (host_test) null else &TypeErased.call,
            .fp = null,
        },
        .stack = stack,
        .priority = options.priority,
        .allocation_alignment = alloc_align,
    };

    return task;
}
