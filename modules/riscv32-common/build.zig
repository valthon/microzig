const std = @import("std");

pub fn build(b: *std.Build) void {
    _ = b.addModule("riscv32-common", .{
        .root_source_file = b.path("src/riscv32_common.zig"),
    });
    b.step("test", "Run Sv32 host tests").dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/sv32.zig"),
            .target = b.graph.host,
        }),
    })).step);
}
