//! Link-only coverage of the public scheduler API. Never installed as firmware.
const std = @import("std");
const microzig = @import("microzig");
const rtos = microzig.hal.rtos;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .interrupt31 = rtos.interrupt_handler },
    .hal = .{ .rtos = .{ .ready_queue_force_no_buckets = microzig.hal.compatibility.chip == .esp32_c3 } },
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 4096 } },
};

comptime {
    _ = microzig.export_startup();
    @export(&inline_entry_points, .{ .name = "hal.rtos.inline_entry_points" });
}

fn retain(comptime function: anytype) void {
    // An address operand retains the compiled function without calling it.
    asm volatile (""
        :
        : [function] "r" (&function),
    );
}

fn inline_entry_points(queue: *rtos.ReadyPriorityQueue) linksection(".ram_text") callconv(.c) void {
    if (queue.max_ready_priority()) |priority| {
        asm volatile (""
            :
            : [priority] "r" (@backingInt(priority)),
        );
    }
    rtos.require_task_context();
    rtos.require_reap_context();
    const enabled = rtos.interrupts_enabled();
    rtos.reschedule_if_needed(true, enabled);
    rtos.yield(.reschedule);

    const cs = rtos.enter_critical_section();
    defer cs.leave();
    const ticks = rtos.now_ticks();
    const isr = rtos.in_isr();
    asm volatile (""
        :
        : [ticks] "r" (@as(u32, @truncate(ticks))),
          [isr] "r" (@intFromBool(isr)),
    );
    const remaining = rtos.ResolvedTimeout.after_at(ticks, .from_ticks(1)).tick() catch unreachable;
    asm volatile (""
        :
        : [remaining] "r" (if (remaining) |value| value.to_slice_ticks() else 0),
    );
    rtos.yield_from_cs(.reschedule);
}

fn task_entry() void {}

fn spawn_task(allocator: std.mem.Allocator) std.mem.Allocator.Error!*rtos.Task {
    return rtos.spawn(allocator, task_entry, .{}, .{});
}

pub fn main() void {
    // Instantiate a concrete task entry point as well as the generic queue and signal.
    retain(spawn_task);

    inline for (.{
        rtos.init,           rtos.is_initialized,       rtos.get_current_task, rtos.join,
        rtos.detach_task,    rtos.free_exited_task,     rtos.wait_and_free,    rtos.change_priority,
        rtos.log_task_info,  rtos.require_unowned_task, rtos.make_ready,       rtos.sleep,
        rtos.yield_from_isr, rtos.acquire_mutex,        rtos.release_mutex,
    }) |function| retain(function);
    inline for (.{
        rtos.TickFrequency,      rtos.RTOS_State,       rtos.Context,     rtos.ReadyTaskConstraint,
        rtos.ReadyPriorityQueue, rtos.DoublyLinkedList, rtos.Duration,    rtos.PriorityWaitQueue,
        rtos.ResolvedTimeout,    rtos.MutexState,       rtos.Mutex,       rtos.Semaphore,
        rtos.TypeErasedQueue,    rtos.Queue(u32),       rtos.Signal(u32),
    }) |Container| {
        inline for (comptime std.meta.declarations(Container)) |decl| {
            const member = @field(Container, decl);
            switch (@typeInfo(@TypeOf(member))) {
                .@"fn" => |info| if (info.attrs.@"callconv" != .@"inline") retain(member),
                else => {},
            }
        }
    }
}
