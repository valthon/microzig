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

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);
    const stack_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cpus/cortex_m/stack_bounds.zig"),
            .target = b.graph.host,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(stack_tests).step);

    const mpu_tests = b.addTest(.{
        .name = "mpu-layout-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cpus/cortex_m/mpu_test.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "microzig", .module = unit_tests.root_module }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(mpu_tests).step);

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
