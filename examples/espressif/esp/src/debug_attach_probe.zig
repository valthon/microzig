//! Diagnostic for issue #92. Run the firmware before connecting OpenOCD.
//! Loops A and B keep the UNIT0_OP address in a register. Loop C does the
//! same for a RAM word. Loop D reads UNIT0_OP through the HAL accessor and
//! counts samples that differ from the latched VALUE_VALID word. Loops E
//! and F hold a sentinel in a0 across RAM loads and across UNIT0_OP loads
//! based on a1, to tell whether a0 is hit regardless of the base register.
//! After a corruption, loops A and B keep loading from the corrupted base
//! (0x20000000, the latched UNIT0_OP word) until their count ends; on the
//! C3 and C6 that address reads as 0 without a fault.
//!
//! Build with `zig build -Doptimize=ReleaseSmall -Dexample=debug_attach_probe`.
//! Find the address of `probe_stats` with `llvm-nm` on the matching ELF.
//! In OpenOCD, run `halt`, then `mdw <probe_stats address> 16`. The words
//! follow Stats field order, starting with 0x92920001. Run `resume` before
//! disconnecting and reattaching. Compare bad counters between reads, and
//! check rounds to confirm the firmware is still making progress.
const microzig = @import("microzig");
const systimer = microzig.hal.systimer;
const SYSTIMER = microzig.chip.peripherals.SYSTIMER;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = microzig.hal.usb_serial_jtag.logger.log });

comptime {
    _ = microzig.export_startup();
}

const Stats = extern struct {
    magic: u32 = 0x9292_0001,
    rounds: u32 = 0,
    bad_a: u32 = 0, // loop A: lw a1, 0(a0) from UNIT0_OP; a0 changed
    last_a: u32 = 0,
    bad_b: u32 = 0, // loop B: lw t2, 0(a0) from UNIT0_OP, a1 = 0x11111111 marker; a0 changed
    last_b: u32 = 0,
    bad_b_a1: u32 = 0, // loop B: a1 marker changed
    last_b_a1: u32 = 0,
    bad_c: u32 = 0, // loop C: lw a3, 0(a2) from RAM; a2 changed
    last_c: u32 = 0,
    bad_d: u32 = 0, // loop D: the hardened UNIT0_OP read differed from VALUE_VALID
    last_d: u32 = 0,
    bad_e: u32 = 0, // loop E: a0 sentinel changed during RAM loads (lw a3, 0(a2))
    last_e: u32 = 0,
    bad_f: u32 = 0, // loop F: a0 sentinel changed during UNIT0_OP loads with base a1 (lw t2, 0(a1))
    last_f: u32 = 0,
};

const sentinel: u32 = 0x0e0e_0e0e;

export var probe_stats: Stats = .{};
// ram_words[0] holds the address of ram_words[1], so a load-value-into-base
// corruption still points at readable RAM and is distinguishable.
export var ram_words: [2]u32 = .{ 0, 0x5a5a_1234 };

fn loop_a(addr: u32) u32 {
    return asm volatile (
        \\ li t0, 4096
        \\ 1: lw a1, 0(a0)
        \\ addi t0, t0, -1
        \\ bnez t0, 1b
        : [ret] "={a0}" (-> u32),
        : [addr] "{a0}" (addr),
        : .{ .x5 = true, .x11 = true, .memory = true });
}

fn loop_b(addr: u32, marker_out: *u32) u32 {
    var marker: u32 = undefined;
    const base = asm volatile (
        \\ li a1, 0x11111111
        \\ li t0, 4096
        \\ 1: lw t2, 0(a0)
        \\ addi t0, t0, -1
        \\ bnez t0, 1b
        : [ret] "={a0}" (-> u32),
          [m] "={a1}" (marker),
        : [addr] "{a0}" (addr),
        : .{ .x5 = true, .x7 = true, .memory = true });
    marker_out.* = marker;
    return base;
}

fn loop_c(addr: u32) u32 {
    return asm volatile (
        \\ li t0, 4096
        \\ 1: lw a3, 0(a2)
        \\ addi t0, t0, -1
        \\ bnez t0, 1b
        : [ret] "={a2}" (-> u32),
        : [addr] "{a2}" (addr),
        : .{ .x5 = true, .x13 = true, .memory = true });
}

fn loop_e(addr: u32) u32 {
    return asm volatile (
        \\ li a0, %[sentinel]
        \\ li t0, 4096
        \\ 1: lw a3, 0(a2)
        \\ addi t0, t0, -1
        \\ bnez t0, 1b
        : [ret] "={a0}" (-> u32),
        : [addr] "{a2}" (addr),
          [sentinel] "i" (sentinel),
        : .{ .x5 = true, .x13 = true, .memory = true });
}

fn loop_f(addr: u32) u32 {
    return asm volatile (
        \\ li a0, %[sentinel]
        \\ li t0, 4096
        \\ 1: lw t2, 0(a1)
        \\ addi t0, t0, -1
        \\ bnez t0, 1b
        : [ret] "={a0}" (-> u32),
        : [addr] "{a1}" (addr),
          [sentinel] "i" (sentinel),
        : .{ .x5 = true, .x7 = true, .memory = true });
}

pub fn main() void {
    const timer = systimer.unit(0);
    timer.apply(.enabled);
    // Latch once and wait for VALUE_VALID before entering the load loops.
    _ = timer.try_read() catch @panic("SYSTIMER unit 0 did not latch");
    const counter: systimer.Counter(.unit0) = .{};
    const latched: @TypeOf(SYSTIMER.UNIT0_OP).underlying_type = .{ .TIMER_UNIT0_VALUE_VALID = 1 };
    const expected_op: u32 = @bitCast(latched);
    const op: u32 = @intFromPtr(&SYSTIMER.UNIT0_OP);
    ram_words[0] = @intFromPtr(&ram_words[1]);
    const ram: u32 = @intFromPtr(&ram_words[0]);
    const stats: *volatile Stats = &probe_stats;
    while (true) {
        const a = loop_a(op);
        if (a != op) {
            stats.bad_a +%= 1;
            stats.last_a = a;
        }
        var marker: u32 = 0;
        const b = loop_b(op, &marker);
        if (b != op) {
            stats.bad_b +%= 1;
            stats.last_b = b;
        }
        if (marker != 0x1111_1111) {
            stats.bad_b_a1 +%= 1;
            stats.last_b_a1 = marker;
        }
        const c = loop_c(ram);
        if (c != ram) {
            stats.bad_c +%= 1;
            stats.last_c = c;
        }
        for (0..4096) |_| {
            const value: u32 = @bitCast(counter.read_op());
            if (value != expected_op) {
                stats.bad_d +%= 1;
                stats.last_d = value;
            }
        }
        const e = loop_e(ram);
        if (e != sentinel) {
            stats.bad_e +%= 1;
            stats.last_e = e;
        }
        const f = loop_f(op);
        if (f != sentinel) {
            stats.bad_f +%= 1;
            stats.last_f = f;
        }
        stats.rounds +%= 1;
    }
}
