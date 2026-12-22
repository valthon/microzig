//! Check the kernel ABI across a run that replaces both user register files.
const std = @import("std");
const mz = @import("microzig");
const mmu = mz.hal.mmu;

extern fn s31_mmu_check_kernel(space: *const mmu.AddressSpace, ctx: *mmu.Context) callconv(.c) u32;

pub fn check(space: *const mmu.AddressSpace, ctx: *mmu.Context) u32 {
    comptime {
        @export(&inspect, .{ .name = "s31_mmu_check_kernel" });
        @export(&invoke, .{ .name = "s31_mmu_check_invoke" });
    }
    return s31_mmu_check_kernel(space, ctx);
}

fn invoke(space: *const mmu.AddressSpace, ctx: *mmu.Context) callconv(.c) u32 {
    return if (mmu.run(space, ctx)) |trap| @intFromBool(trap != .ecall) else |_| 1;
}

const spill = 112;
const indices = [_][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11" };

fn registers(comptime phase: enum { save, verify, restore }) []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var result: []const u8 = "";
        for (indices, 0..) |i, n| {
            const marker = 0x314100 + n;
            result = result ++ switch (phase) {
                .save => std.fmt.comptimePrint(
                    "sw s{s},{d}(sp)\nfsw fs{s},{d}(sp)\nli s{s},{d}\nfmv.w.x fs{s},s{s}\n",
                    .{ i, n * 4, i, 48 + n * 4, i, marker, i, i },
                ),
                .verify => std.fmt.comptimePrint(
                    "li t1,{d}\nbne s{s},t1,1f\nfmv.x.w t0,fs{s}\nbne t0,t1,1f\n",
                    .{ marker, i, i },
                ),
                .restore => std.fmt.comptimePrint(
                    "lw s{s},{d}(sp)\nflw fs{s},{d}(sp)\n",
                    .{ i, n * 4, i, 48 + n * 4 },
                ),
            };
        }
        return result;
    }
}

fn inspect() callconv(.naked) void {
    @setEvalBranchQuota(500_000);
    asm volatile (std.fmt.comptimePrint("addi sp,sp,-{d}\n", .{spill}) ++
            \\sw ra,96(sp)
            \\sw gp,100(sp)
            \\sw tp,104(sp)
            \\
        ++ registers(.save) ++
            \\csrr t0,mstatus
            \\sw t0,108(sp)
            \\call s31_mmu_check_invoke
            \\csrr t0,mstatus
            \\lw t1,108(sp)
            \\bne t0,t1,1f
            \\lw t0,100(sp)
            \\bne t0,gp,1f
            \\lw t0,104(sp)
            \\bne t0,tp,1f
            \\csrr t0,mscratch
            \\bnez t0,1f
            \\
        ++ registers(.verify) ++
            \\j 2f
            \\1: li a0,2
            \\2:
            \\
        ++ registers(.restore) ++
            \\lw ra,96(sp)
            \\lw gp,100(sp)
            \\lw tp,104(sp)
            \\
        ++ std.fmt.comptimePrint("addi sp,sp,{d}\nret\n", .{spill}));
}
