//! ESP32-S31 machine-mode boundary for Sv32 user contexts.
const std = @import("std");
const microzig = @import("microzig");
pub const sv32 = @import("riscv32-common").sv32;
pub const AddressSpace = sv32.AddressSpace(sv32.Identity);

pub const Context = extern struct {
    /// Integer registers in architectural order. x0 is ignored.
    x: [32]u32,
    /// Single-precision registers as raw bits.
    f: [32]u32,
    pc: u32,
    fcsr: u32,
    kernel_sp: u32,
    cause: u32,
    value: u32,
    trap_status: u32,
    /// Compressed jump table base, CSR 0x017.
    jvt: u32,
    /// Extended floating-point control, CSR 0x800. fcsr overrides the bits they share.
    fxcr: u32,

    pub fn init(entry: u32, user_stack_top: u32) Context {
        var ctx = std.mem.zeroes(Context);
        ctx.pc = entry;
        ctx.x[2] = user_stack_top;
        return ctx;
    }

    pub fn skip_ecall(self: *Context) void {
        self.pc +%= 4;
    }
};

pub const Fault = struct { access: sv32.Access, address: u32 };
pub const Trap = union(enum) {
    ecall,
    breakpoint,
    illegal_instruction,
    misaligned: Fault,
    access_fault: Fault,
    page_fault: Fault,
    interrupt,
    other: u32,
};

pub fn decode_trap(cause: u32, address: u32) Trap {
    if (cause >> 31 != 0) return .interrupt;
    // ESP CLIC design, mcause behavior: EXCCODE occupies bits 11:0.
    return switch (@as(u12, @truncate(cause))) {
        0 => .{ .misaligned = .{ .access = .fetch, .address = address } },
        1 => .{ .access_fault = .{ .access = .fetch, .address = address } },
        2 => .illegal_instruction,
        3 => .breakpoint,
        4 => .{ .misaligned = .{ .access = .load, .address = address } },
        5 => .{ .access_fault = .{ .access = .load, .address = address } },
        6 => .{ .misaligned = .{ .access = .store, .address = address } },
        7 => .{ .access_fault = .{ .access = .store, .address = address } },
        8 => .ecall,
        12 => .{ .page_fault = .{ .access = .fetch, .address = address } },
        13 => .{ .page_fault = .{ .access = .load, .address = address } },
        15 => .{ .page_fault = .{ .access = .store, .address = address } },
        else => .{ .other = cause },
    };
}

/// Call once on core 0 before the first run on either core.
pub fn init() void {
    // Sv32 design, Memory and caches. Board check: flash_access.
    microzig.chip.peripherals.CPU_APM.FUNC_CTRL.write_raw(0);
    asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
}

pub fn run(space: *const AddressSpace, context: *Context) error{InterruptsMasked}!Trap {
    if (microzig.cpu.interrupt.dispatch_masked()) return error.InterruptsMasked;
    comptime {
        @export(&enter, .{ .name = "s31_mmu_enter" });
    }
    asm volatile (
        \\mv a0,%[context]
        \\mv a1,%[satp]
        \\call s31_mmu_enter
        :
        : [context] "r" (context),
          [satp] "r" (@as(u32, @bitCast(space.satp()))),
        : .{
          .ra = true,
          .x5 = true,
          .x6 = true,
          .x7 = true,
          .x10 = true,
          .x11 = true,
          .x12 = true,
          .x13 = true,
          .x14 = true,
          .x15 = true,
          .x16 = true,
          .x17 = true,
          .x28 = true,
          .x29 = true,
          .x30 = true,
          .x31 = true,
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
          .memory = true,
        });
    if (@as(u2, @truncate(context.trap_status >> 11)) != 0) @panic("machine trap in hal.mmu.run");
    return decode_trap(context.cause, context.value);
}

// Restore sp after the other integer registers have been loaded from it.
const kernel_x = [_]u5{ 1, 3, 4, 8, 9, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 2 };
const kernel_f = [_]u5{ 8, 9, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27 };

const Frame = extern struct {
    x: [kernel_x.len]u32,
    f: [kernel_f.len]u32,
    mstatus: u32,
    mtvec: u32,
    mtvt: u32,
    fxcr: u32,
    hwlp: u32,
    pie: u32,
    reservation: u32,
    fcsr: u32,
    jvt: u32,
};
// The psABI keeps sp aligned to 16 bytes.
const frame_size = std.mem.alignForward(usize, @sizeOf(Frame), 16);

fn slot(comptime T: type, comptime field: []const u8, comptime base: []const u8) []const u8 {
    return std.fmt.comptimePrint("{d}({s})", .{ @offsetOf(T, field), base });
}

fn transfer(comptime op: []const u8, comptime reg: u8, comptime first: usize, comptime start: usize, comptime base: []const u8, comptime skip: u32) []const u8 {
    comptime {
        var code: []const u8 = "";
        for (first..32) |i| {
            if (skip & (@as(u32, 1) << @as(u5, @intCast(i))) != 0) continue;
            code = code ++ std.fmt.comptimePrint("{s} {c}{d},{d}({s})\n", .{ op, reg, i, start + i * 4, base });
        }
        return code;
    }
}

fn kernel_transfer(comptime op: []const u8, comptime reg: u8, comptime field: []const u8, comptime regs: []const u5) []const u8 {
    comptime {
        var assembly: []const u8 = "";
        for (regs, 0..) |number, i| {
            assembly = assembly ++ std.fmt.comptimePrint("{s} {c}{d},{d}(sp)\n", .{
                op, reg, number, @offsetOf(Frame, field) + i * 4,
            });
        }
        return assembly;
    }
}

fn save_csr(comptime name: []const u8, comptime T: type, comptime field: []const u8, comptime base: []const u8) []const u8 {
    return "csrr t0," ++ name ++ "\nsw t0," ++ slot(T, field, base) ++ "\n";
}

fn load_csr(comptime name: []const u8, comptime T: type, comptime field: []const u8, comptime base: []const u8) []const u8 {
    return "lw t0," ++ slot(T, field, base) ++ "\ncsrw " ++ name ++ ",t0\n";
}

// ESP CLIC and the Sv32 design Phases table specify the vector alignment,
// mcause's mirrored MPP/MPIE fields, and the different mret for each trap.
fn enter() align(64) linksection(".ram_text") callconv(.naked) void {
    @setEvalBranchQuota(500_000);
    asm volatile (std.fmt.comptimePrint("csrrci t0,mstatus,8\naddi sp,sp,-{d}\n", .{frame_size}) ++
            "sw t0," ++ slot(Frame, "mstatus", "sp") ++ "\n" ++
            kernel_transfer("sw", 'x', "x", &kernel_x) ++
            save_csr("mtvec", Frame, "mtvec", "sp") ++
            save_csr("0x307", Frame, "mtvt", "sp") ++
            // Privileged ISA mstatus: enable FP before accessing FP state.
            \\li t0,0x6000
            \\csrs mstatus,t0
            \\
        ++ kernel_transfer("fsw", 'f', "f", &kernel_f) ++
            save_csr("0x800", Frame, "fxcr", "sp") ++
            save_csr("fcsr", Frame, "fcsr", "sp") ++
            save_csr("0x7f1", Frame, "hwlp", "sp") ++
            save_csr("0x7f2", Frame, "pie", "sp") ++
            save_csr("0x017", Frame, "jvt", "sp") ++
            // Sv32 design, User-visible registers. Reset user-only CSR state.
            \\csrw 0x7f1,zero
            \\csrw 0x7f2,zero
            \\csrw 0x000,zero
            \\csrw 0x005,zero
            \\csrw 0x007,zero
            \\csrw 0x040,zero
            \\csrw 0x041,zero
            \\csrw 0x042,zero
            \\csrw 0x047,zero
            \\csrw medeleg,zero
            \\csrw mideleg,zero
            \\
        ++ load_csr("0x017", Context, "jvt", "a0") ++
            load_csr("0x800", Context, "fxcr", "a0") ++
            load_csr("fcsr", Context, "fcsr", "a0") ++
            transfer("flw", 'f', 0, @offsetOf(Context, "f"), "a0", 0) ++
            "sw sp," ++ slot(Context, "kernel_sp", "a0") ++ "\n" ++
            std.fmt.comptimePrint("addi t0,sp,{d}\n", .{@offsetOf(Frame, "reservation")}) ++
            // Privileged ISA A extension: an SC clears the local reservation.
            \\sc.w zero,zero,(t0)
            \\csrw mscratch,a0
            \\la t0,s31_mmu_trap
            \\ori t0,t0,3
            \\csrw mtvec,t0
            \\la t0,s31_mmu_vectors
            \\csrw 0x307,t0
            \\csrw satp,a1
            \\.word 0x12000073
            \\
        ++ load_csr("mepc", Context, "pc", "a0") ++
            \\li t0,0x88000000
            \\csrw mcause,t0
            \\li t0,0x003e1800
            \\csrc mstatus,t0
            \\li t0,0x80
            \\csrs mstatus,t0
            \\
        ++ transfer("lw", 'x', 1, @offsetOf(Context, "x"), "a0", 1 << 10) ++
            "lw a0,40(a0)\nmret\n" ++
            \\.balign 64
            \\s31_mmu_trap:
            \\csrrw a0,mscratch,a0
            \\sw t0,20(a0)
            \\csrrw t0,mscratch,a0
            \\sw t0,40(a0)
            \\
        ++ save_csr("mstatus", Context, "trap_status", "a0") ++
            \\srli t0,t0,11
            \\andi t0,t0,3
            \\bnez t0,2f
            \\
        ++ transfer("sw", 'x', 1, @offsetOf(Context, "x"), "a0", (1 << 5) | (1 << 10)) ++
            save_csr("mepc", Context, "pc", "a0") ++
            save_csr("mtval", Context, "value", "a0") ++
            save_csr("fcsr", Context, "fcsr", "a0") ++
            save_csr("0x800", Context, "fxcr", "a0") ++
            save_csr("0x017", Context, "jvt", "a0") ++
            transfer("fsw", 'f', 0, @offsetOf(Context, "f"), "a0", 0) ++
            "2:\n" ++ save_csr("mcause", Context, "cause", "a0") ++
            "lw sp," ++ slot(Context, "kernel_sp", "a0") ++ "\n" ++
            \\csrw satp,zero
            \\csrw mscratch,zero
            \\
        ++ load_csr("mtvec", Frame, "mtvec", "sp") ++
            load_csr("0x307", Frame, "mtvt", "sp") ++
            kernel_transfer("flw", 'f', "f", &kernel_f) ++
            load_csr("0x800", Frame, "fxcr", "sp") ++
            load_csr("fcsr", Frame, "fcsr", "sp") ++
            load_csr("0x7f1", Frame, "hwlp", "sp") ++
            load_csr("0x7f2", Frame, "pie", "sp") ++
            load_csr("0x017", Frame, "jvt", "sp") ++
            \\la t0,1f
            \\csrw mepc,t0
            \\
        ++ "lw t0," ++ slot(Context, "cause", "a0") ++ "\n" ++
            \\srli t0,t0,31
            \\slli t0,t0,31
            \\li t1,0x30000000
            \\or t0,t0,t1
            \\csrw mcause,t0
            \\li t0,0x1800
            \\csrs mstatus,t0
            \\mret
            \\.balign 4
            \\1:
            \\
        ++ kernel_transfer("lw", 'x', "x", &kernel_x) ++
            "lw t0," ++ slot(Frame, "mstatus", "sp") ++ "\n" ++
            std.fmt.comptimePrint("addi sp,sp,{d}\n", .{frame_size}) ++
            // A level line stays pending until the normal ISR clears it.
            \\csrw mstatus,t0
            \\ret
            \\.balign 256
            \\s31_mmu_vectors:
            \\.rept 48
            \\.word s31_mmu_trap
            \\.endr
    );
}
