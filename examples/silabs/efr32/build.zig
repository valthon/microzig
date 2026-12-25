const std = @import("std");
const microzig = @import("microzig");

const MicroBuild = microzig.MicroBuild(.{ .efr32 = true });

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const selected = b.option([]const u8, "example", "only build matching examples");
    const reset_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/boot_reset.zig"),
        .target = b.graph.host,
    }) });
    const test_step = b.step("test", "Run the boot self-test's host tests and link a RAM image");
    test_step.dependOn(&b.addRunArtifact(reset_tests).step);

    const mb = MicroBuild.init(b, b.dependency("microzig", .{})) orelse return;
    const ram_image = mb.add_firmware(.{
        .name = "ram_image",
        .target = mb.ports.efr32.boards.seeed_xiao_mg24.derive(.{ .ram_image = true }),
        .optimize = optimize,
        .root_source_file = b.path("src/blinky.zig"),
    });
    ram_image.get_emitted_elf().addStepDependencies(test_step);

    for ([_][]const u8{ "blinky", "boot_selftest" }) |name| {
        if (selected) |filter| if (std.mem.indexOf(u8, name, filter) == null) continue;
        const board = mb.ports.efr32.boards.seeed_xiao_mg24;
        const target = if (std.mem.eql(u8, name, "boot_selftest")) blk: {
            const retained = board.derive(.{ .linker_script = .{ .file = b.path("src/boot_retained.ld") } });
            const regions = board.chip.memory_regions;
            const ram = regions[1];
            const size = 64;
            const layout = b.allocator.alloc(microzig.MemoryRegion, regions.len + 1) catch @panic("out of memory");
            @memcpy(layout[0..regions.len], regions);
            layout[1].length -= size;
            layout[regions.len] = .{ .name = "RESET_RAM", .offset = ram.offset + ram.length - size, .length = size, .access = .rw };
            retained.chip.memory_regions = layout;
            break :blk retained;
        } else board;
        const firmware = mb.add_firmware(.{
            .name = name,
            .target = target,
            .optimize = optimize,
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
        });
        mb.install_firmware(firmware, .{});
    }
}
