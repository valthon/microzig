const std = @import("std");
const microzig = @import("microzig/build-internals");

const Self = @This();

chips: struct {
    mcxa153: *const microzig.Target,
    mcxn947: *const microzig.Target,
},

boards: struct {
    frdm_mcxa153: *const microzig.Target,
    frdm_mcxn947: *const microzig.Target,
},

pub fn init(dep: *std.Build.Dependency) ?Self {
    const b = dep.builder;

    const mcux_soc_svd = b.lazyDependency("mcux-soc-svd", .{}) orelse return null;

    const chip_mcxa153: microzig.Target = .{
        .dep = dep,
        .preferred_binary_format = .elf,
        .zig_target = .{
            .cpu_arch = .thumb,
            .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m33 },
            .os_tag = .freestanding,
            .abi = .eabi,
        },
        .chip = .{
            .name = "MCXA153",
            .register_definition = .{ .svd = mcux_soc_svd.path("MCXA153/MCXA153.xml") },
            .memory_regions = &.{
                .{ .tag = .flash, .offset = 0x00000000, .length = 128 * 1024, .access = .rx },
                .{ .tag = .ram, .offset = 0x20000000, .length = 24 * 1024, .access = .rw },
            },
        },
        .hal = .{ .root_source_file = b.path("src/mcxa153/hal.zig") },
    };

    const chip_mcxn947: microzig.Target = .{
        .dep = dep,
        .preferred_binary_format = .elf,
        .zig_target = .{ .cpu_arch = .thumb, .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m33 }, .os_tag = .freestanding, .abi = .eabi },
        .chip = .{
            // TODO: handle other core
            .name = "MCXN947_cm33_core0",
            .register_definition = .{ .svd = mcux_soc_svd.path("MCXN947/MCXN947_cm33_core0.xml") },
            .memory_regions = &.{
                // TODO: not sure about the accesses
                // TODO: ROM
                // TODO: secure vs non-secure
                .{ .tag = .flash, .offset = 0x00000000, .length = 2 * 1024 * 1024, .access = .rx },
                // .{ .tag = .ram, .offset = 0x04000000, .length =  96 * 1024, .access = .rwx, .name = "RAMX" },
                .{ .tag = .ram, .offset = 0x20000000, .length = 416 * 1024, .access = .rwx, .name = "RAMA-H" },
                // .{ .tag = .ram, .offset = 0x13000000, .length = 256 * 1024, .access = .r,   .name = "ROM" },
            },
        },
        // TODO: not need that ?
        .stack = .{ .symbol_name = "end_of_stack" },
        .linker_script = .{ .generate = .none, .file = b.path("linker.ld") },
        .hal = .{
            .root_source_file = b.path("src/mcxn947/hal/hal.zig"),
            .imports = b.allocator.dupe(std.Build.Module.Import, &.{
                .{ .name = "i2c-test-options", .module = i2c_test_options(b, false) },
            }) catch @panic("OOM"),
        },
    };

    return .{
        .chips = .{ .mcxa153 = chip_mcxa153.derive(.{}), .mcxn947 = chip_mcxn947.derive(.{}) },
        .boards = .{ .frdm_mcxa153 = chip_mcxa153.derive(.{
            .board = .{
                .name = "FRDM Development Board for MCX A153",
                .url = "https://www.nxp.com/part/FRDM-MCXA153",
                .root_source_file = b.path("src/boards/frdm_mcxa153.zig"),
            },
        }), .frdm_mcxn947 = chip_mcxn947.derive(.{ .board = .{ .name = "FRDM Development Board for MCX N947", .url = "https://www.nxp.com/part/FRDM-MCXN947", .root_source_file = b.path("src/boards/frdm_mcxn947.zig") } }) },
    };
}

pub fn build(b: *std.Build) !void {
    const tests = b.createModule(.{
        .root_source_file = b.path("src/mcxn947/hal/flexcomm/LP_I2C.zig"),
        .target = b.graph.host,
        .optimize = b.standardOptimizeOption(.{}),
    });
    const use_fake_registers = try add_i2c_host_imports(b, tests);
    tests.addImport("i2c-test-options", i2c_test_options(b, use_fake_registers));

    const lp_i2c_tests = b.addTest(.{ .root_module = tests });
    const test_step = b.step("test", "Run platform agnostic unit tests");
    test_step.dependOn(&b.addRunArtifact(lp_i2c_tests).step);
}

fn i2c_test_options(b: *std.Build, use_fake_registers: bool) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(bool, "use_fake_registers", use_fake_registers);
    return options.createModule();
}

fn add_i2c_host_imports(b: *std.Build, tests: *std.Build.Module) !bool {
    const core_path = "../../../core/src/microzig.zig";
    const drivers_path = "../../../drivers/src/root.zig";
    // Standalone port archives omit the sibling sources used by these host tests.
    for ([_][]const u8{ core_path, drivers_path }) |path| {
        b.root.access(b.graph.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
    }

    const svd = try b.dependencyLazy("mcux-soc-svd", .{});
    const internals = b.dependency("microzig/build-internals", .{});
    const regz = internals.builder.dependency("regz", .{ .optimize = .safe }).artifact("regz");
    const generate_chip = b.addRunArtifact(regz);
    generate_chip.addArgs(&.{ "--format", "svd", "--output_path" });
    const chip_dir = generate_chip.addOutputDirectoryArg2("chips", .{});
    generate_chip.addFileArg2(svd.path("MCXN947/MCXN947_cm33_core0.xml"), .{});

    const chip = b.createModule(.{ .root_source_file = chip_dir.path(b, "MCXN947_cm33_core0.zig") });
    const core = b.createModule(.{
        .root_source_file = b.path(core_path),
        .imports = &.{
            .{ .name = "chip", .module = chip },
            .{ .name = "drivers", .module = b.createModule(.{ .root_source_file = b.path(drivers_path) }) },
        },
    });
    chip.addImport("microzig", core);

    tests.addImport("microzig", core);
    return true;
}
