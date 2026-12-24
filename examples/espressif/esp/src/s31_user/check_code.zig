//! Fixed-offset user instructions for the board walker and trap checks.
const std = @import("std");

pub const Op = enum {
    ecall,
    breakpoint,
    illegal,
    load,
    store,
    spin,
    wait,
    lr,
    sc,
    amo,
    parallel,
    hwlp,
    pie,
    csr_write,
    csr_read,
    float_write,
    overwrite,
    lrsc,
    refill,
    csr_cycle,
    csr_time,
    csr_instret,
    mask_spin,
    doorbell,
};
pub const barrier_timeout: u32 = 0xbadd_0001;

const instructions = [_][]const u8{
    "ecall",
    "ebreak",
    "csrr a0,satp",
    "lw a0,0(a0)\necall",
    "sw a1,0(a0)\necall",
    // The waiting programs set a0 last before they wait: proof that they got there.
    "li a0,1\n1: j 1b",
    "li a0,1\n1: wfi\nj 1b",
    "lr.w a0,(a0)\necall",
    "sc.w a0,a1,(a0)\necall",
    "amoadd.w a0,a1,(a0)\necall",
    "li t0,1\namoadd.w.aqrl zero,t0,(a0)\nli t0,2\n" ++
        "1: lw t1,0(a0)\nbeq t0,t1,2f\naddi a2,a2,-1\nbnez a2,1b\nmv a0,a3\necall\n" ++
        "2: fence r,r\nlw a0,0(a1)\necall",
    // ESP-IDF v6.1.1 riscv/csr_hwlp.h and csr_pie.h. Board checks: extension_gates.
    ".word 0x0125c02b\necall",
    ".word 0x0000021b\necall",
    "csrw 0x000,a0\ncsrw 0x005,a0\ncsrw 0x007,a0\nli t0,0x07800000\ncsrw 0x017,t0\ncsrw 0x040,a0\ncsrw 0x041,a0\ncsrw 0x042,a0\ncsrw 0x047,a0\ncsrw 0x800,a0\ncsrw fcsr,a1\ncsrr a3,0x017\ncsrr s0,0x800\necall",
    "csrr a0,0x000\ncsrr a1,0x005\ncsrr a2,0x007\ncsrr a3,0x017\ncsrr a4,0x040\ncsrr a5,0x041\ncsrr a6,0x042\ncsrr a7,0x047\ncsrr s0,0x800\ncsrr s1,fcsr\ncsrr s2,0x810\ncsrr s3,0x045\ncsrr s4,0x049\ncsrr s5,0x050\ncsrr s6,0x804\ncsrr s7,0xcb1\ncsrr s8,0x803\ncsrr s9,0x805\necall",
    register_fill(true) ++ "ecall",
    register_fill(false) ++ "ecall",
    "1: lr.w t0,(a0)\naddi t0,t0,1\nsc.w t1,t0,(a0)\nbnez t1,1b\nmv a0,t0\necall",
    "1: lw t0,0(a0)\nadd a0,a0,a1\naddi a2,a2,-1\nbnez a2,1b\necall",
    "rdcycle a0\necall",
    "rdtime a0\necall",
    "rdinstret a0\necall",
    "csrwi 0x000,0\nli t0,255\ncsrw 0x047,t0\nli a0,1\n1: j 1b",
    "li t0,1\namoswap.w.rl zero,t0,(a0)\n1: wfi\nj 1b",
};

fn register_fill(comptime float: bool) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var code: []const u8 = "";
        for (1..32) |i| {
            code = code ++ if (float)
                std.fmt.comptimePrint("li x5,{d}\nfmv.w.x f{d},x5\n", .{ i, i })
            else
                std.fmt.comptimePrint("li x{d},{d}\n", .{ i, i });
        }
        return if (float) code ++ "fmv.w.x f0,x5\n" else code;
    }
}

pub fn ram() align(4096) linksection(".ram_text") callconv(.naked) void {
    asm volatile (blk: {
            var code: []const u8 = ".option push\n.option norvc\n";
            for (instructions) |instruction| code = code ++ instruction ++ "\n.balign 256\n";
            break :blk code ++ ".balign 4096\n.option pop\n";
        });
}

pub fn flash() align(4096) linksection(".text.s31_mmu_flash_check") callconv(.naked) void {
    asm volatile (
        \\li a0,73
        \\ecall
        \\.balign 4096
    );
}

pub fn entry(base: u32, op: Op) u32 {
    return base + @as(u32, @backingInt(op)) * 256;
}
