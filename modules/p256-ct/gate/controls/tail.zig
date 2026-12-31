// G1 positive controls, appended by g1.py to a copy of src/ct.zig, so they are core functions
// built like the real ones. Each must fail for its named reason. The plain-Zig controls are
// code the compiler emits; the asm ones break one rule of the object analyzer each, a rule G1
// claims for compiler output. Hand-written asm in the real core is the source check's to refuse,
// not the analyzer's (docs/design/esp-ecc-blinding.md, Gate G1).

const thumb = @import("builtin").cpu.arch.isThumb();

/// A call through a function pointer loaded from a table: indirect_jumps.
pub noinline fn control_indirect(x: *const [32]u8) u32 {
    return control_fns[x[0] & 1](x[1]);
}

fn control_add1(x: u32) u32 {
    return x +% 1;
}

fn control_mul3(x: u32) u32 {
    return x *% 3;
}

var control_fns = [_]*const fn (u32) u32{ &control_add1, &control_mul3 };

/// A switch on a data byte: a table load (indexed_memory) or, where the optimizer promotes the
/// pointer argument to the byte it points at, an argument register used as data
/// (pointer_as_data).
pub noinline fn control_switch(x: *const [32]u8) u32 {
    return switch (x[0] & 7) {
        0 => 11,
        1 => 23,
        2 => 37,
        3 => 41,
        4 => 53,
        5 => 67,
        6 => 71,
        else => 89,
    };
}

/// A stack array indexed by a data byte: indexed_memory.
pub noinline fn control_stack(x: *const [32]u8, out: *[32]u8) void {
    var t: [8]u32 = undefined;
    inline for (0..8) |i| t[i] = @as(u32, x[i + 8]) | (@as(u32, x[i + 16]) << 8);
    const v: *volatile [8]u32 = &t;
    out[0] = @truncate(v[x[0] & 7]);
}

/// A call to a function the object does not define: foreign_refs.
pub noinline fn control_extern(x: *const [32]u8) u32 {
    return g1_control_external(x);
}

extern fn g1_control_external(x: *const [32]u8) u32;

/// sp moved by a register, an adjustment G1 cannot size: unparsed. The object is never run.
pub noinline fn control_add_sp(x: *const [32]u8) u32 {
    _ = x;
    asm volatile (if (thumb) "add.w sp, sp, r12" else "add sp, sp, t0");
    return 0;
}

/// sp lowered through a register copy, an adjustment G1 cannot size: unparsed. The object is
/// never run.
pub noinline fn control_sp_copy(x: *const [32]u8) u32 {
    _ = x;
    asm volatile (if (thumb)
            \\sub.w r12, sp, r12
            \\mov sp, r12
        else
            \\sub t0, sp, t0
            \\mv sp, t0
    );
    return 0;
}

/// RV32 sp set from another register plus a constant: unparsed. g1.py builds it on RV32 only.
/// The object is never run.
pub noinline fn control_addi_sp(x: *const [32]u8) u32 {
    _ = x;
    asm volatile ("addi sp, t0, 16");
    return 0;
}

/// A return through lr or ra loaded from data: indirect_jumps. The object is never run.
pub noinline fn control_ret_reg(x: *const [32]u8) u32 {
    _ = x;
    asm volatile (if (thumb)
            \\ldr r1, [r0]
            \\mov lr, r1
            \\bx lr
        else
            \\lw t0, 0(a0)
            \\mv ra, t0
            \\ret
    );
    return 0;
}

/// A return through the saved return address's slot, overwritten with data before the restore:
/// indirect_jumps. The object is never run.
pub noinline fn control_ret_slot(x: *const [32]u8) u32 {
    _ = x;
    asm volatile (if (thumb)
            \\push {r7, lr}
            \\ldr r1, [r0]
            \\str r1, [sp, #4]
            \\pop {r7, pc}
        else
            \\addi sp, sp, -16
            \\sw ra, 12(sp)
            \\lw t0, 0(a0)
            \\sw t0, 12(sp)
            \\lw ra, 12(sp)
            \\addi sp, sp, 16
            \\ret
    );
    return 0;
}

/// Thumb jumps through a register as data processing and as a load: indirect_jumps, one form
/// each. g1.py builds them on Thumb only. The object is never run.
pub noinline fn control_add_pc(x: *const [32]u8) u32 {
    _ = x;
    asm volatile ("add pc, r0");
    return 0;
}

pub noinline fn control_mov_pc(x: *const [32]u8) u32 {
    _ = x;
    asm volatile ("mov pc, r0");
    return 0;
}

pub noinline fn control_ldr_pc(x: *const [32]u8) u32 {
    _ = x;
    asm volatile ("ldr pc, [r0]");
    return 0;
}

/// The borrow of a 64-bit difference of data words, as a stack-table index: on Thumb the borrow
/// travels through the carry flag (`subs`, then `sbc` of constants), so only flag taint sees it;
/// on RV32 through `sltu`. indexed_memory. Plain Zig, as the compiler emits it.
pub noinline fn control_borrow(x: *const [32]u8, out: *[32]u8) void {
    var t: [2]u32 = .{ 0x1111, 0x2222 };
    const tv: *volatile [2]u32 = &t;
    const a = @as(u32, x[0]) | @as(u32, x[1]) << 8 | @as(u32, x[2]) << 16 | @as(u32, x[3]) << 24;
    const b = @as(u32, x[4]) | @as(u32, x[5]) << 8 | @as(u32, x[6]) << 16 | @as(u32, x[7]) << 24;
    const d = @as(u64, a) -% @as(u64, b);
    out[0] = @truncate(tv[@intCast((d >> 32) & 1)]);
}

/// The target of control_tail, exported under a fixed name so the asm reaches it in every image
/// mode (a ReleaseSmall image names the core's other symbols `.Lct.*`).
fn control_tail_target(x: *const [32]u8) callconv(.c) u32 {
    return x[0];
}

comptime {
    @export(&control_tail_target, .{ .name = "ct.g1_tail_target" });
}

/// A tail call after lr or ra was replaced with data: indirect_jumps. The object is never run.
pub noinline fn control_tail(x: *const [32]u8) u32 {
    _ = x;
    asm volatile (if (thumb)
            \\ldr r1, [r0]
            \\mov lr, r1
            \\b.w ct.g1_tail_target
        else
            \\lw t0, 0(a0)
            \\mv ra, t0
            \\tail ct.g1_tail_target
    );
    return 0;
}

/// Thumb's DSP extension, which the Cortex-M4 target has and the Cortex-M33 target does not.
const dsp = thumb and @import("builtin").cpu.has(.arm, .dsp);

/// Thumb: a long multiply whose second destination (RdHi) is lr, then a return through it:
/// indirect_jumps. `smlalbb` where the target has DSP, `umlal` otherwise. g1.py builds it on
/// Thumb only. The object is never run.
pub noinline fn control_rdhi_lr(x: *const [32]u8) u32 {
    _ = x;
    asm volatile ("ldr r1, [r0]\n" ++
            (if (dsp) "smlalbb" else "umlal") ++ " r2, lr, r1, r1\n" ++
            "bx lr");
    return 0;
}

/// Thumb: data in a long multiply's second destination, used as an index: indexed_memory.
pub noinline fn control_rdhi_index(x: *const [32]u8) u32 {
    _ = x;
    return asm volatile ("ldr r1, [r0]\nmovs r2, #0\n" ++
            (if (dsp) "smlalbb" else "umlal") ++ " r3, r2, r1, r1\n" ++
            "ldr r0, [r0, r2]"
        : [ret] "={r0}" (-> u32),
    );
}

/// Thumb: `vmov Rt, Rt2, Sm, Sm1` writing data into lr as Rt2, then a return through it:
/// indirect_jumps.
pub noinline fn control_vmov_lr(x: *const [32]u8) u32 {
    _ = x;
    asm volatile (
        \\ldr r1, [r0]
        \\vmov s0, r1
        \\vmov s1, r1
        \\vmov r2, lr, s0, s1
        \\bx lr
    );
    return 0;
}

/// A store of data at the entry sp, outside the frame: every return-address slot is unmarked,
/// so the return through the saved slot is not provably the entry one: indirect_jumps.
pub noinline fn control_store_above(x: *const [32]u8) u32 {
    _ = x;
    asm volatile (if (thumb)
            \\push {r7, lr}
            \\ldr r1, [r0]
            \\str r1, [sp, #8]
            \\pop {r7, pc}
        else
            \\addi sp, sp, -16
            \\sw ra, 12(sp)
            \\lw t0, 0(a0)
            \\sw t0, 16(sp)
            \\lw ra, 12(sp)
            \\addi sp, sp, 16
            \\ret
    );
    return 0;
}

/// A misaligned word store of data overlapping the saved return-address slot: indirect_jumps.
pub noinline fn control_misaligned(x: *const [32]u8) u32 {
    _ = x;
    asm volatile (if (thumb)
            \\push {r7, lr}
            \\ldr r1, [r0]
            \\str r1, [sp, #2]
            \\pop {r7, pc}
        else
            \\addi sp, sp, -16
            \\sw ra, 12(sp)
            \\lw t0, 0(a0)
            \\sw t0, 10(sp)
            \\lw ra, 12(sp)
            \\addi sp, sp, 16
            \\ret
    );
    return 0;
}

/// A halfword store of data crossing a slot boundary into the saved return-address slot:
/// indirect_jumps.
pub noinline fn control_straddle(x: *const [32]u8) u32 {
    _ = x;
    asm volatile (if (thumb)
            \\push {r7, lr}
            \\ldr r1, [r0]
            \\strh r1, [sp, #3]
            \\pop {r7, pc}
        else
            \\addi sp, sp, -16
            \\sw ra, 12(sp)
            \\lw t0, 0(a0)
            \\sh t0, 11(sp)
            \\lw ra, 12(sp)
            \\addi sp, sp, 16
            \\ret
    );
    return 0;
}

/// A store the analyzer cannot place, through clean registers (no indexed_memory): on Thumb an
/// argument pointer with a register offset, on RV32 a constant address. Every return-address
/// slot is unmarked: indirect_jumps.
pub noinline fn control_store_unplaced(x: *const [32]u8) u32 {
    _ = x;
    asm volatile (if (thumb)
            \\push {r7, lr}
            \\movs r2, #4
            \\ldr r1, [r0]
            \\str r1, [r0, r2]
            \\pop {r7, pc}
        else
            \\addi sp, sp, -16
            \\sw ra, 12(sp)
            \\lw t0, 0(a0)
            \\li t1, 0x1000
            \\sw t0, 0(t1)
            \\lw ra, 12(sp)
            \\addi sp, sp, 16
            \\ret
    );
    return 0;
}

/// Thumb: `msr control` switching the active stack pointer: unparsed (msr of anything but the
/// APSR is not in the table). The value comes from a `mov`, so the `msr` is the only line that
/// can fail the row.
pub noinline fn control_msr(x: *const [32]u8) u32 {
    _ = x;
    asm volatile (
        \\mov.w r12, #2
        \\msr control, r12
        ::: .{ .r12 = true });
    return 0;
}

/// Thumb: `mrs` of the CONTROL register on its own: unparsed (mrs of anything but the APSR is not
/// in the table).
pub noinline fn control_mrs(x: *const [32]u8) u32 {
    _ = x;
    return asm volatile (
        \\mrs %[r], control
        : [r] "=r" (-> u32),
    );
}

/// A pointer argument the optimizer promotes to the limb it points at, the borrow of that limb
/// minus 5 indexing a two-entry volatile stack table. On Thumb the argument register is the
/// source of a flag-setting `subs`, and the borrow reaches the index through the carry flag:
/// pointer_as_data. Plain Zig, as the compiler emits it.
noinline fn control_promoted_inner(v: *const L) u32 {
    var t: [2]u32 = .{ 0x1111, 0x2222 };
    const tv: *volatile [2]u32 = &t;
    const d = @as(u64, barrier(v[7])) -% 5;
    return tv[@intCast((d >> 32) & 1)];
}

pub noinline fn control_promoted(x: *const [32]u8) u32 {
    var l: L = undefined;
    _ = N.from_bytes(x, &l);
    return control_promoted_inner(&l);
}

/// Thumb: a flag-setting copy of an argument register (`movs`). Where the target has DSP the
/// flags are read back through `mrs` as an index, every other flag first made clean by `msr`;
/// elsewhere the copy alone. pointer_as_data. g1.py builds it on Thumb only. The object is
/// never run.
pub noinline fn control_movs_flags(x: *const [32]u8) u32 {
    _ = x;
    return asm volatile ("movs r3, #0\n" ++
            (if (dsp) "msr apsr_nzcvqg, r3\n" else "msr apsr_nzcvq, r3\n") ++
            "movs r1, r0\n" ++
            (if (dsp) "mrs r2, apsr\nlsrs r2, r2, #28\n" else "movs r2, #0\n") ++
            "ldr r0, [r0, r2]"
        : [ret] "={r0}" (-> u32),
    );
}

/// Volatile reads, so that the optimizer passes the pointers and not the values they point at.
noinline fn control_dirty_arg_inner(v: *const L) u32 {
    const vv: *const volatile L = v;
    return vv[0];
}

/// A pointer into a stack table, indexed by a data byte, passed to another core function, which
/// loads through it: indexed_memory, at the call. Plain Zig.
pub noinline fn control_dirty_arg(x: *const [32]u8, out: *[32]u8) void {
    const xv: *const volatile [32]u8 = x;
    var t: [2]L = .{ @splat(0x1111), @splat(0x2222) };
    const tv: *volatile [2]L = &t;
    out[0] = @truncate(control_dirty_arg_inner(@volatileCast(&tv[xv[0] & 1])));
}

var control_table: [2]L = .{ @splat(1), @splat(2) };

noinline fn control_dirty_tail_inner(v: *const L) u32 {
    const vv: *const volatile L = v;
    return vv[0] ^ vv[1];
}

/// A pointer into a table, indexed by a data byte, passed to another core function as a tail
/// call where the compiler emits one: indexed_memory, at the call. Plain Zig.
pub noinline fn control_dirty_tail(x: *const [32]u8) u32 {
    const xv: *const volatile [32]u8 = x;
    const tv: *volatile [2]L = &control_table;
    return control_dirty_tail_inner(@volatileCast(&tv[xv[0] & 1]));
}
