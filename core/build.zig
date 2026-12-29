const std = @import("std");

pub fn build(b: *std.Build) !void {
    b.addNamedLazyPath("cpu_cortex_m", b.path("src/cpus/cortex_m.zig"));
    b.addNamedLazyPath("cpu_riscv32", b.path("src/cpus/riscv32.zig"));
    b.addNamedLazyPath("cpu_avr5", b.path("src/cpus/avr5.zig"));
    b.addNamedLazyPath("cpu_avr25", b.path("src/cpus/avr25.zig"));
    b.addNamedLazyPath("cpu_msp430", b.path("src/cpus/msp430.zig"));
    b.addNamedLazyPath("cpu_msp430x", b.path("src/cpus/msp430x.zig"));

    const unit_tests = b.addTest(.{
        // We're not using the `start.zig` entrypoint as it overrides too much
        // configuration
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/microzig.zig"),
            .target = b.graph.host,
        }),
    });

    const run_unit_tests = b.addRunArtifact(unit_tests);

    const test_step = b.step("test", "Run unit tests and check the code generated for some CPUs");
    test_step.dependOn(&run_unit_tests.step);
    for ([_][]const u8{ "stack_bounds", "priority_word" }) |name| {
        const tests = b.addTest(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/cpus/cortex_m/{s}.zig", .{name})),
                .target = b.graph.host,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    const mpu_tests = b.addTest(.{
        .name = "mpu-layout-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cpus/cortex_m/mpu_test.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "microzig", .module = unit_tests.root_module }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(mpu_tests).step);

    add_memory_checks(b, test_step);
    add_critical_section_check(b, test_step);

    const hid_configs = b.addWriteFiles();
    const invalid_options = [_]struct { change: []const u8, diagnostic: []const u8 }{
        .{ .change = "opts.report.in = [7]u8;", .diagnostic = "HID Boot subclass requires the built-in boot keyboard report layout" },
        .{ .change = "opts.clock_us = null;", .diagnostic = "HID Boot subclass requires a monotonic clock for SET_IDLE" },
        .{ .change = "opts.protocol = .NoneRequired;", .diagnostic = "HID Boot subclass requires the keyboard interface protocol" },
    };
    const entry_points = [_]struct { name: []const u8, code: []const u8 }{
        .{ .name = "driver-info", .code =
        \\comptime {
        \\    var alloc: usb.DescriptorAllocator = .init(true, &.{});
        \\    _ = options.driver_info(.{ .max_packet_size0 = 64, .max_packet_size = 64 }, &alloc);
        \\}
        },
        .{ .name = "init", .code =
        \\var runtime: usb.drivers.HID_Interrupt.Runtime(options.report) = undefined;
        \\runtime.init(options, undefined, undefined);
        },
        .{ .name = "init-with-alloc", .code =
        \\var runtime: usb.drivers.HID_Interrupt.Runtime(options.report) = undefined;
        \\runtime.init_with_alloc(options, undefined, undefined, null);
        },
    };
    for (entry_points) |entry| {
        for (invalid_options, 0..) |invalid_option, index| {
            const name = b.fmt("invalid-usb-hid-boot-{s}-{d}", .{ entry.name, index });
            const invalid = b.addObject(.{
                .name = name,
                .root_module = b.createModule(.{
                    .root_source_file = hid_configs.add(b.fmt("{s}.zig", .{name}), b.fmt(
                        \\const usb = @import("microzig").core.usb;
                        \\fn clock(_: *const usb.DeviceInterface) u64 {{ return 0; }}
                        \\export fn validate() void {{
                        \\    const options = comptime blk: {{
                        \\        var opts: usb.drivers.HID_Interrupt = .{{
                        \\            .subclass = .Boot,
                        \\            .protocol = .Boot,
                        \\            .poll_interval = 1,
                        \\            .report = .boot_keyboard,
                        \\            .clock_us = clock,
                        \\        }};
                        \\        {s}
                        \\        break :blk opts;
                        \\    }};
                        \\    {s}
                        \\}}
                    , .{ invalid_option.change, entry.code })),
                    .target = b.graph.host,
                    .imports = &.{.{ .name = "microzig", .module = unit_tests.root_module }},
                }),
            });
            invalid.expect_errors = .{ .contains = invalid_option.diagnostic };
            test_step.dependOn(&invalid.step);
        }
    }
}

fn add_memory_checks(b: *std.Build, test_step: *std.Build.Step) void {
    const memory_source = b.path("src/cpus/cortex_m/memory.zig");
    const memory_tests = b.addTest(.{
        .name = "cortex-m-memory-tests",
        .root_module = b.createModule(.{
            .root_source_file = memory_source,
            .target = b.graph.host,
            .optimize = .ReleaseSmall,
        }),
        .use_llvm = true,
    });
    test_step.dependOn(&b.addRunArtifact(memory_tests).step);

    const checker = b.addExecutable(.{
        .name = "check-cortex-m-memory",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_cortex_m_memory.zig"),
            .target = b.graph.host,
        }),
    });
    const check = b.addRunArtifact(checker);
    const exports = b.addWriteFiles().add("exports.zig",
        \\comptime {
        \\    @import("memory").export_symbols();
        \\}
    );
    const arm = std.Target.arm.cpu;
    // Match the Cortex-M variants supported by src/cpus/cortex_m.zig.
    const cpus = [_]*const std.Target.Cpu.Model{
        &arm.cortex_m0, &arm.cortex_m0plus, &arm.cortex_m3, &arm.cortex_m33,
        &arm.cortex_m4, &arm.cortex_m55,    &arm.cortex_m7,
    };
    for (cpus) |cpu| {
        const target = b.resolveTargetQuery(.{
            .cpu_arch = .thumb,
            .cpu_model = .{ .explicit = cpu },
            .os_tag = .freestanding,
            .abi = .eabi,
        });
        const obj = b.addObject(.{
            .name = b.fmt("{s}-memory", .{cpu.name}),
            .root_module = b.createModule(.{
                .root_source_file = exports,
                .target = target,
                .optimize = .ReleaseSmall,
                .imports = &.{.{ .name = "memory", .module = b.createModule(.{
                    .root_source_file = memory_source,
                    .target = target,
                    .optimize = .ReleaseSmall,
                    .unwind_tables = .none,
                }) }},
                .unwind_tables = .none,
            }),
            .use_llvm = true,
        });
        // Use the already optimized Zig IR. Suppress machine outlining and ARM
        // EHABI records so the check object can require zero calls and relocations.
        const emit = b.addSystemCommand(&.{
            b.graph.zig_exe,      "cc",                             "-c",
            "-target",            "thumb-freestanding-eabi",        b.fmt("-mcpu={s}", .{cpu.name}),
            "-Oz",                "-Xclang",                        "-disable-llvm-passes",
            "-mllvm",             "-enable-machine-outliner=never", "-fdwarf-exceptions",
            "-fno-unwind-tables",
        });
        emit.addFileArg(obj.getEmittedLlvmBc());
        emit.addArg("-o");
        check.addFileArg(emit.addOutputFileArg(b.fmt("{s}-memory.o", .{cpu.name})));
    }
    test_step.dependOn(&check.step);
}

/// Compiles the interrupt mask and barrier functions of each CPU family into a function that reads memory.
fn add_critical_section_check(b: *std.Build, test_step: *std.Build.Step) void {
    const check = b.addRunArtifact(b.addExecutable(.{
        .name = "check-critical-section",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_critical_section.zig"),
            .target = b.graph.host,
        }),
    }));
    const cpu = std.Target;
    const families = [_]struct { arch: std.Target.Cpu.Arch, model: *const std.Target.Cpu.Model, source: []const u8 }{
        .{ .arch = .riscv32, .model = &cpu.riscv.cpu.generic_rv32, .source = "../modules/riscv32-common/src/riscv32_common.zig" },
        .{ .arch = .avr, .model = &cpu.avr.cpu.avr5, .source = "src/cpus/avr_common.zig" },
        .{ .arch = .msp430, .model = &cpu.msp430.cpu.msp430, .source = "src/cpus/msp430.zig" },
        .{ .arch = .thumb, .model = &cpu.arm.cpu.cortex_m0plus, .source = "src/cpus/cortex_m.zig" },
        .{ .arch = .thumb, .model = &cpu.arm.cpu.cortex_m4, .source = "src/cpus/cortex_m.zig" },
    };
    for (families) |family| {
        const target = b.resolveTargetQuery(.{
            .cpu_arch = family.arch,
            .cpu_model = .{ .explicit = family.model },
            .os_tag = .freestanding,
        });
        const name = b.fmt("{s}-{s}", .{ @tagName(family.arch), family.model.name });
        const object = b.addObject(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/programs/critical_section.zig"),
                .target = target,
                .optimize = .ReleaseFast,
                .omit_frame_pointer = true,
                .imports = &.{.{
                    .name = "cpu",
                    .module = b.createModule(.{
                        .root_source_file = b.path(family.source),
                        .target = target,
                        .optimize = .ReleaseFast,
                        // The functions under test use nothing of it.
                        .imports = &.{.{ .name = "microzig", .module = b.createModule(.{
                            .root_source_file = b.addWriteFiles().add("microzig.zig", ""),
                        }) }},
                    }),
                }},
            }),
            .use_llvm = true,
        });
        check.addFileArg(object.getEmittedAsm());
    }
    test_step.dependOn(&check.step);
}
