//! Recoverable core-1 probes and separately selected terminal startup scenarios.
const std = @import("std");
const microzig = @import("microzig");
const root = @import("root");
const csr = microzig.cpu.csr;
const multicore = microzig.hal.system.multicore;
const Word = std.atomic.Value(u32);
pub const Scenario = enum { normal, withheld_ack, delayed_acceptance, fault_before_acceptance, preempted_launch };
pub const scenario: Scenario = if (@hasDecl(root, "s31_startup_scenario")) root.s31_startup_scenario else .normal;
var expected: Word = .init(0); // Core 1 only, including its exception entry.
var observed: Word = .init(0);
pub var rejected_before_acceptance: Word = .init(0);
var reservation_probe_claimed: Word = .init(0);
pub var preempted_result: Word = .init(0);
extern const s31_secondary_null_instruction: u8;
extern const s31_secondary_null_resume: u8;
extern const s31_secondary_flash_instruction: u8;
extern const s31_secondary_flash_resume: u8;

export fn s31_probe_null() callconv(.naked) void {
    asm volatile (
        \\.option push
        \\.option norvc
        \\.globl s31_secondary_null_instruction
        \\s31_secondary_null_instruction:
        \\lw zero, 0(zero)
        \\.globl s31_secondary_null_resume
        \\s31_secondary_null_resume:
        \\ret
        \\.option pop
    );
}
export fn s31_probe_flash() align(4) callconv(.naked) void {
    asm volatile (
        \\.option push
        \\.option norvc
        \\la t0, s31_secondary_flash_instruction
        \\lw t1, 0(t0)
        \\.globl s31_secondary_flash_instruction
        \\s31_secondary_flash_instruction:
        \\sw t1, 0(t0)
        \\.globl s31_secondary_flash_resume
        \\s31_secondary_flash_resume:
        \\ret
        \\.option pop
    );
}
pub fn exception_handler(frame: *microzig.cpu.TrapFrame) callconv(.c) void {
    const cause = microzig.cpu.interrupt.current_line(frame);
    const pc = csr.mepc.read_raw();
    if (expected.load(.monotonic) == 5 and cause == 5 and pc == @intFromPtr(&s31_secondary_null_instruction)) {
        observed.store(cause, .monotonic);
        csr.mepc.write_raw(@intFromPtr(&s31_secondary_null_resume));
    } else if (expected.load(.monotonic) == 7 and cause == 7 and pc == @intFromPtr(&s31_secondary_flash_instruction)) {
        observed.store(cause, .monotonic);
        csr.mepc.write_raw(@intFromPtr(&s31_secondary_flash_resume));
    } else multicore.secondary_fault(.unhandled_trap);
}
pub fn secondary_protection_checks() bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    expected.store(5, .monotonic);
    observed.store(0, .monotonic);
    asm volatile ("jalr %[probe]"
        :
        : [probe] "r" (&s31_probe_null),
        : .{ .ra = true, .t0 = true, .t1 = true, .memory = true });
    const null_ok = observed.load(.monotonic) == 5;
    expected.store(7, .monotonic);
    observed.store(0, .monotonic);
    asm volatile ("jalr %[probe]"
        :
        : [probe] "r" (&s31_probe_flash),
        : .{ .ra = true, .t0 = true, .t1 = true, .memory = true });
    expected.store(0, .monotonic);
    return null_ok and observed.load(.monotonic) == 7;
}

pub const StartupProbe = struct {
    pub fn before_reserve() void {
        if (scenario == .preempted_launch and reservation_probe_claimed.swap(1, .acq_rel) == 0) {
            const accepted = root.s31_preempted_launch();
            preempted_result.store(if (accepted) 1 else 2, .release);
        }
    }
    pub fn before_ready() void {
        if (scenario == .withheld_ack) {
            // Caller scenario uses a 1 ms deadline; hold ack for at least
            // 100 ms even at the maximum configured 320 MHz clock.
            const start = csr.cycle.read_raw();
            while (csr.cycle.read_raw() -% start < 32_000_000) {}
        }
    }
    pub fn after_ack() void {
        if (scenario == .delayed_acceptance) {
            multicore.notify_peer(1) catch |err| {
                rejected_before_acceptance.store(if (err == error.NotReady) 1 else 2, .release);
                return;
            };
            rejected_before_acceptance.store(2, .release);
        } else if (scenario == .fault_before_acceptance) multicore.secondary_fault(.exception);
    }
    pub fn before_accept() void {
        const start = csr.cycle.read_raw();
        if (scenario == .delayed_acceptance) {
            while (rejected_before_acceptance.load(.acquire) == 0 and csr.cycle.read_raw() -% start < 32_000_000) {}
        } else if (scenario == .fault_before_acceptance) {
            while (multicore.fault_record() == null and csr.cycle.read_raw() -% start < 32_000_000) {}
        }
    }
};
