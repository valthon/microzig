//! Board-only all-register probes; no compiler FP allocation can hide damage.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const rtos = hal.rtos;
const irq = microzig.cpu.interrupt;
const source = hal.system.CPU_Interrupt.cpu_interrupt_3;
pub var peer_level_failures = std.atomic.Value(u32).init(0);
pub var peer_sends = std.atomic.Value(u32).init(0);
pub var peer_send_failures = std.atomic.Value(u32).init(0);
var failures = std.atomic.Value(u32).init(0);
var completed = std.atomic.Value(u32).init(0);
var isr_count = std.atomic.Value(u32).init(0);

pub fn interrupt_handler(_: *microzig.cpu.TrapFrame) linksection(".ram_text") callconv(.c) void {
    source.set_pending(false);
    // The CLIC C entry preserves caller-saved FP registers and fcsr.
    asm volatile (
        \\fmv.w.x f0, zero
        \\fmv.w.x f1, zero
        \\fmv.w.x f2, zero
        \\fmv.w.x f3, zero
        \\fmv.w.x f4, zero
        \\fmv.w.x f5, zero
        \\fmv.w.x f6, zero
        \\fmv.w.x f7, zero
        \\fmv.w.x f10, zero
        \\fmv.w.x f11, zero
        \\fmv.w.x f12, zero
        \\fmv.w.x f13, zero
        \\fmv.w.x f14, zero
        \\fmv.w.x f15, zero
        \\fmv.w.x f16, zero
        \\fmv.w.x f17, zero
        \\fmv.w.x f28, zero
        \\fmv.w.x f29, zero
        \\fmv.w.x f30, zero
        \\fmv.w.x f31, zero
        \\fscsr zero
        ::: .{
            .f0 = true,
            .f1 = true,
            .f2 = true,
            .f3 = true,
            .f4 = true,
            .f5 = true,
            .f6 = true,
            .f7 = true,
            .f10 = true,
            .f11 = true,
            .f12 = true,
            .f13 = true,
            .f14 = true,
            .f15 = true,
            .f16 = true,
            .f17 = true,
            .f28 = true,
            .f29 = true,
            .f30 = true,
            .f31 = true,
        });
    _ = isr_count.fetchAdd(1, .release);
}

fn cooperate() callconv(.c) void {
    rtos.yield(.reschedule);
}
fn block() callconv(.c) void {
    rtos.sleep(.from_ms(2));
}
fn preempt() callconv(.c) void {
    // An interrupt with FP instructions nests above the dispatch level.
    source.set_pending(true);
    const multicore = hal.system.multicore;
    if (multicore.state() == .ready) {
        _ = peer_sends.fetchAdd(1, .release);
        if (irq.current_level() != 0)
            _ = peer_level_failures.fetchAdd(1, .release);
        multicore.notify_peer(8) catch {
            _ = peer_send_failures.fetchAdd(1, .release);
            _ = failures.fetchAdd(1, .monotonic);
        };
    }
    hal.time.sleep_us(3000);
}

// These callbacks contain integer operations only between setting FS and
// checking it. In particular, Off must be enabled again before probe_asm
// reads fcsr or examines a floating-point register.
fn FsAction(comptime mode: u2, comptime forced: bool) type {
    return struct {
        fn run() callconv(.c) void {
            const fs_mask: u32 = 3 << 13;
            const expected: u32 = @as(u32, mode) << 13;
            asm volatile (
                \\csrc mstatus, %[mask]
                \\csrs mstatus, %[expected]
                :
                : [mask] "r" (fs_mask),
                  [expected] "r" (expected),
                : .{ .memory = true });
            if (forced) {
                // Equal-priority tick dispatch occurs during this integer
                // spin; no FP ISR is explicitly pended in the Off scenario.
                hal.time.sleep_us(3000);
            } else {
                rtos.yield(.reschedule);
            }
            const resumed = asm volatile (
                \\csrr %[status], mstatus
                : [status] "=r" (-> u32),
                :
                : .{ .memory = true });
            // Check before any FP instruction, then restore normal ownership.
            if (resumed & fs_mask != expected)
                _ = failures.fetchAdd(1, .monotonic);
            asm volatile (
                \\li t0, 0x6000
                \\csrs mstatus, t0
                ::: .{ .x5 = true, .memory = true });
        }
    };
}

// a0 = action, a1 = pattern seed, a2 = rounding/exception flags.
// Preserve the caller's complete FP bank and callee-saved integer registers.
// Keep our expected values in s0-s2 across the action's C ABI call.
const probe: *const fn (*const fn () callconv(.c) void, u32, u32) callconv(.c) u32 = @ptrCast(&probe_asm);

fn probe_asm() callconv(.naked) void {
    asm volatile (
        \\addi sp, sp, -160
        \\sw ra, 128(sp)
        \\sw s0, 132(sp)
        \\sw s1, 136(sp)
        \\sw s2, 140(sp)
        \\frcsr t0
        \\sw t0, 144(sp)
        \\mv s0, a0
        \\mv s1, a1
        \\mv s2, a2
        \\fsw f0, 0(sp)
        \\fsw f1, 4(sp)
        \\fsw f2, 8(sp)
        \\fsw f3, 12(sp)
        \\fsw f4, 16(sp)
        \\fsw f5, 20(sp)
        \\fsw f6, 24(sp)
        \\fsw f7, 28(sp)
        \\fsw f8, 32(sp)
        \\fsw f9, 36(sp)
        \\fsw f10, 40(sp)
        \\fsw f11, 44(sp)
        \\fsw f12, 48(sp)
        \\fsw f13, 52(sp)
        \\fsw f14, 56(sp)
        \\fsw f15, 60(sp)
        \\fsw f16, 64(sp)
        \\fsw f17, 68(sp)
        \\fsw f18, 72(sp)
        \\fsw f19, 76(sp)
        \\fsw f20, 80(sp)
        \\fsw f21, 84(sp)
        \\fsw f22, 88(sp)
        \\fsw f23, 92(sp)
        \\fsw f24, 96(sp)
        \\fsw f25, 100(sp)
        \\fsw f26, 104(sp)
        \\fsw f27, 108(sp)
        \\fsw f28, 112(sp)
        \\fsw f29, 116(sp)
        \\fsw f30, 120(sp)
        \\fsw f31, 124(sp)
        \\addi t0, s1, 0
        \\fmv.w.x f0, t0
        \\addi t0, s1, 1
        \\fmv.w.x f1, t0
        \\addi t0, s1, 2
        \\fmv.w.x f2, t0
        \\addi t0, s1, 3
        \\fmv.w.x f3, t0
        \\addi t0, s1, 4
        \\fmv.w.x f4, t0
        \\addi t0, s1, 5
        \\fmv.w.x f5, t0
        \\addi t0, s1, 6
        \\fmv.w.x f6, t0
        \\addi t0, s1, 7
        \\fmv.w.x f7, t0
        \\addi t0, s1, 8
        \\fmv.w.x f8, t0
        \\addi t0, s1, 9
        \\fmv.w.x f9, t0
        \\addi t0, s1, 10
        \\fmv.w.x f10, t0
        \\addi t0, s1, 11
        \\fmv.w.x f11, t0
        \\addi t0, s1, 12
        \\fmv.w.x f12, t0
        \\addi t0, s1, 13
        \\fmv.w.x f13, t0
        \\addi t0, s1, 14
        \\fmv.w.x f14, t0
        \\addi t0, s1, 15
        \\fmv.w.x f15, t0
        \\addi t0, s1, 16
        \\fmv.w.x f16, t0
        \\addi t0, s1, 17
        \\fmv.w.x f17, t0
        \\addi t0, s1, 18
        \\fmv.w.x f18, t0
        \\addi t0, s1, 19
        \\fmv.w.x f19, t0
        \\addi t0, s1, 20
        \\fmv.w.x f20, t0
        \\addi t0, s1, 21
        \\fmv.w.x f21, t0
        \\addi t0, s1, 22
        \\fmv.w.x f22, t0
        \\addi t0, s1, 23
        \\fmv.w.x f23, t0
        \\addi t0, s1, 24
        \\fmv.w.x f24, t0
        \\addi t0, s1, 25
        \\fmv.w.x f25, t0
        \\addi t0, s1, 26
        \\fmv.w.x f26, t0
        \\addi t0, s1, 27
        \\fmv.w.x f27, t0
        \\addi t0, s1, 28
        \\fmv.w.x f28, t0
        \\addi t0, s1, 29
        \\fmv.w.x f29, t0
        \\addi t0, s1, 30
        \\fmv.w.x f30, t0
        \\addi t0, s1, 31
        \\fmv.w.x f31, t0
        \\fscsr s2
        \\jalr ra, s0, 0
        \\li a0, 0
        \\frcsr t0
        \\bne t0, s2, 1f
        \\fmv.x.w t0, f0
        \\addi t1, s1, 0
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f1
        \\addi t1, s1, 1
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f2
        \\addi t1, s1, 2
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f3
        \\addi t1, s1, 3
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f4
        \\addi t1, s1, 4
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f5
        \\addi t1, s1, 5
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f6
        \\addi t1, s1, 6
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f7
        \\addi t1, s1, 7
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f8
        \\addi t1, s1, 8
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f9
        \\addi t1, s1, 9
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f10
        \\addi t1, s1, 10
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f11
        \\addi t1, s1, 11
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f12
        \\addi t1, s1, 12
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f13
        \\addi t1, s1, 13
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f14
        \\addi t1, s1, 14
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f15
        \\addi t1, s1, 15
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f16
        \\addi t1, s1, 16
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f17
        \\addi t1, s1, 17
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f18
        \\addi t1, s1, 18
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f19
        \\addi t1, s1, 19
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f20
        \\addi t1, s1, 20
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f21
        \\addi t1, s1, 21
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f22
        \\addi t1, s1, 22
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f23
        \\addi t1, s1, 23
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f24
        \\addi t1, s1, 24
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f25
        \\addi t1, s1, 25
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f26
        \\addi t1, s1, 26
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f27
        \\addi t1, s1, 27
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f28
        \\addi t1, s1, 28
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f29
        \\addi t1, s1, 29
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f30
        \\addi t1, s1, 30
        \\bne t0, t1, 1f
        \\fmv.x.w t0, f31
        \\addi t1, s1, 31
        \\bne t0, t1, 1f
        \\j 2f
        \\1:
        \\li a0, 1
        \\2:
        \\flw f0, 0(sp)
        \\flw f1, 4(sp)
        \\flw f2, 8(sp)
        \\flw f3, 12(sp)
        \\flw f4, 16(sp)
        \\flw f5, 20(sp)
        \\flw f6, 24(sp)
        \\flw f7, 28(sp)
        \\flw f8, 32(sp)
        \\flw f9, 36(sp)
        \\flw f10, 40(sp)
        \\flw f11, 44(sp)
        \\flw f12, 48(sp)
        \\flw f13, 52(sp)
        \\flw f14, 56(sp)
        \\flw f15, 60(sp)
        \\flw f16, 64(sp)
        \\flw f17, 68(sp)
        \\flw f18, 72(sp)
        \\flw f19, 76(sp)
        \\flw f20, 80(sp)
        \\flw f21, 84(sp)
        \\flw f22, 88(sp)
        \\flw f23, 92(sp)
        \\flw f24, 96(sp)
        \\flw f25, 100(sp)
        \\flw f26, 104(sp)
        \\flw f27, 108(sp)
        \\flw f28, 112(sp)
        \\flw f29, 116(sp)
        \\flw f30, 120(sp)
        \\flw f31, 124(sp)
        \\lw t0, 144(sp)
        \\fscsr t0
        \\lw ra, 128(sp)
        \\lw s0, 132(sp)
        \\lw s1, 136(sp)
        \\lw s2, 140(sp)
        \\addi sp, sp, 160
        \\ret
    );
}

fn task(seed: u32, flags: u32) void {
    for (0..16) |_| {
        _ = failures.fetchAdd(probe(cooperate, seed, flags), .monotonic);
        _ = failures.fetchAdd(probe(block, seed, flags), .monotonic);
        _ = failures.fetchAdd(probe(preempt, seed, flags), .monotonic);
        inline for (0..4) |mode| {
            _ = failures.fetchAdd(probe(FsAction(mode, false).run, seed, flags), .monotonic);
            _ = failures.fetchAdd(probe(FsAction(mode, true).run, seed, flags), .monotonic);
        }
    }
    _ = completed.fetchAdd(1, .release);
}

/// Called after ordinary timer/software-interrupt checks. RTOS must be enabled
/// with equal-priority tick preemption and alarm1, leaving unit0 as wall time.
pub fn run(allocator: std.mem.Allocator) !bool {
    failures.store(0, .release);
    completed.store(0, .release);
    isr_count.store(0, .release);
    source.set_pending(false);
    irq.map(source.source(), .interrupt29);
    irq.set_type(.interrupt29, .level);
    irq.set_priority(.interrupt29, @fromBackingInt(3));
    irq.enable(.interrupt29);
    defer irq.disable(.interrupt29);
    const first = try rtos.spawn(allocator, task, .{ @as(u32, 0x3f800000), @as(u32, 0x21) }, .{ .name = "fp-a" });
    defer rtos.wait_and_free(allocator, first);
    const second = try rtos.spawn(allocator, task, .{ @as(u32, 0xbf000000), @as(u32, 0x42) }, .{ .name = "fp-b" });
    rtos.wait_and_free(allocator, second);
    rtos.join(first);
    return failures.load(.acquire) == 0 and completed.load(.acquire) == 2 and isr_count.load(.acquire) != 0;
}
