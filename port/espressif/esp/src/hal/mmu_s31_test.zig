const std = @import("std");
const mmu = @import("mmu_s31.zig");

test "CLIC cause decoding ignores trap metadata" {
    const equals = std.testing.expectEqual;
    try equals(mmu.Trap.ecall, mmu.decode_trap(0x0800_0008, 0));
    try equals(mmu.Trap.interrupt, mmu.decode_trap(0x8800_0018, 0));
    try equals(mmu.Trap.breakpoint, mmu.decode_trap(0x0800_0003, 0));
    try equals(mmu.Trap.illegal_instruction, mmu.decode_trap(0x0800_0002, 0));
    try equals(mmu.Trap{ .misaligned = .{ .access = .store, .address = 6 } }, mmu.decode_trap(0x0800_0006, 6));
    try equals(mmu.Trap{ .access_fault = .{ .access = .fetch, .address = 4096 } }, mmu.decode_trap(0x0800_0001, 4096));
    try equals(mmu.Trap{ .page_fault = .{ .access = .load, .address = 8192 } }, mmu.decode_trap(0x0800_000d, 8192));
    try equals(mmu.Trap{ .other = 0x0800_000e }, mmu.decode_trap(0x0800_000e, 0));
}

test "new context and ecall size" {
    var context = mmu.Context.init(0xffff_fffc, 0x1000);
    try std.testing.expectEqual(@as(u32, 0x1000), context.x[2]);
    context.x[2] = 0;
    try std.testing.expectEqual(@as([32]u32, @splat(0)), context.x);
    try std.testing.expectEqual(@as([32]u32, @splat(0)), context.f);
    try std.testing.expectEqual(@as(u32, 0), context.fcsr);
    try std.testing.expectEqual(@as(u32, 0), context.fxcr);
    try std.testing.expectEqual(@as(u32, 0), context.jvt);
    context.skip_ecall();
    try std.testing.expectEqual(@as(u32, 0), context.pc);
}
