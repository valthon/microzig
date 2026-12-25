const std = @import("std");
const microzig = @import("microzig");

const MicroBuild = microzig.MicroBuild(.{ .efr32 = true });

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const selected = b.option([]const u8, "example", "only build matching examples");
    const rail_msla = b.option(bool, "rail-msla", "Download closed libraries from Silicon Labs under their Master Software License Agreement") orelse false;
    const sdk_path = b.option([]const u8, "sdk_path", "Use an offline Simplicity SDK checkout for RAIL");
    const reset_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/boot_reset.zig"),
        .target = b.graph.host,
    }) });
    const ack_plan_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/rail_ack_plan.zig"),
        .target = b.graph.host,
    }) });
    const events_plan_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/rail_events_plan.zig"),
        .target = b.graph.host,
    }) });
    const reporter_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/selftest_reporter.zig"),
        .target = b.graph.host,
    }) });
    const test_step = b.step("test", "Run host tests and link firmware probes");
    test_step.dependOn(&b.addRunArtifact(reporter_tests).step);
    test_step.dependOn(&b.addRunArtifact(reset_tests).step);
    test_step.dependOn(&b.addRunArtifact(ack_plan_tests).step);
    test_step.dependOn(&b.addRunArtifact(events_plan_tests).step);

    const measure_tests = b.addSystemCommand(&.{ "python3", "-B" });
    measure_tests.addFileArg(b.path("tools/test_rail_measure.py"));
    test_step.dependOn(&measure_tests.step);

    const mb = MicroBuild.init(b, b.dependency("microzig", .{})) orelse return;
    const ram_image = mb.add_firmware(.{
        .name = "ram_image",
        .target = mb.ports.efr32.boards.seeed_xiao_mg24.derive(.{ .ram_image = true }),
        .optimize = optimize,
        .root_source_file = b.path("src/blinky.zig"),
    });
    ram_image.get_emitted_elf().addStepDependencies(test_step);

    for ([_][]const u8{ "uart_claim", "blinky_fsrco", "spi_adapter_probe" }) |name| {
        const probe = mb.add_firmware(.{
            .name = name,
            .target = mb.ports.efr32.boards.seeed_xiao_mg24,
            .optimize = optimize,
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
        });
        probe.get_emitted_elf().addStepDependencies(test_step);
    }

    for ([_][]const u8{ "blinky", "boot_selftest", "uart_selftest", "spi_selftest", "timer_selftest", "adc_selftest", "i2c_selftest", "watchdog_selftest", "rail_link", "rail_measure", "rail_ack", "rail_events" }) |name| {
        const radio = std.mem.startsWith(u8, name, "rail_");
        if (selected) |filter| if (std.mem.indexOf(u8, name, filter) == null) continue;
        if (radio and !rail_msla) {
            if (selected != null)
                b.getInstallStep().dependOn(&b.addFail(b.fmt("{s} needs -Drail-msla=true", .{name})).step);
            continue;
        }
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
        if (radio) mb.ports.efr32.link_rail_msla(firmware.exe, .{
            .sdk_path = sdk_path,
        });
        mb.install_firmware(firmware, .{});
    }
}
