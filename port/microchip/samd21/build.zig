const std = @import("std");
const microzig = @import("microzig/build-internals");

const Self = @This();

/// Up to the RTC's record, which every image leaves alone: docs/design/samd21-low-power.md, "Record". The last 8 bytes
/// after it are free on a bare chip, so that the record has one place on every target.
const ram_length = 0x7fb8;

chips: struct {
    atsamd21g18: *const microzig.Target,
},

boards: struct {
    adafruit: struct {
        circuit_playground_express: *const microzig.Target,
    },
},

pub fn init(dep: *std.Build.Dependency) ?Self {
    const b = dep.builder;

    const chip_atsamd21g18: microzig.Target = .{
        .dep = dep,
        .preferred_binary_format = .elf,
        .zig_target = .{
            .cpu_arch = .thumb,
            .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m0plus },
            .os_tag = .freestanding,
            .abi = .eabi,
        },
        .hal = .{ .root_source_file = b.path("src/hal.zig") },
        .chip = .{
            .name = "ATSAMD21G18A",
            .url = "https://www.microchip.com/en-us/product/ATSAMD21G18",
            .register_definition = .{ .atdf = b.path("src/chips/ATSAMD21G18A.atdf") },
            .patch_files = &.{b.path("patches/serial_number.zon")},
            .memory_regions = &.{
                .{ .tag = .flash, .offset = 0x00000000, .length = 256 * 1024, .access = .rx },
                .{ .tag = .ram, .offset = 0x20000000, .length = ram_length, .access = .rwx },
            },
        },
    };

    // Adafruit's uf2-samdx1 bootloader takes the first 8 KiB of flash (inc/uf2format.h,
    // APP_START_ADDRESS) and keeps its reset flag in the last word of RAM (inc/uf2.h,
    // DBL_TAP_PTR). The second-last word stays free too, so the end of the image's RAM is 8-byte aligned.
    var chip_behind_uf2 = chip_atsamd21g18.chip;
    chip_behind_uf2.memory_regions = &.{
        .{ .tag = .flash, .offset = 0x00002000, .length = 0x40000 - 0x2000, .access = .rx },
        .{ .tag = .ram, .offset = 0x20000000, .length = ram_length, .access = .rwx },
    };

    return .{
        .chips = .{ .atsamd21g18 = chip_atsamd21g18.derive(.{}) },
        .boards = .{
            .adafruit = .{
                .circuit_playground_express = chip_atsamd21g18.derive(.{
                    .preferred_binary_format = .{ .uf2 = .{ .family_id = .SAMD21 } },
                    .chip = chip_behind_uf2,
                    .board = .{
                        .name = "Circuit Playground Express",
                        .url = "https://www.adafruit.com/product/3333",
                        .root_source_file = b.path("src/boards/adafruit_circuit_playground_express.zig"),
                    },
                }),
            },
        },
    };
}

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Run platform agnostic unit tests");
    const test_microzig = b.createModule(.{
        .root_source_file = b.path("src/hal/test_microzig.zig"),
        .imports = &.{
            .{ .name = "core", .module = b.createModule(.{
                .root_source_file = b.path("../../../core/src/microzig.zig"),
                .target = b.graph.host,
            }) },
            .{ .name = "drivers", .module = b.createModule(.{
                .root_source_file = b.path("../../../drivers/src/root.zig"),
            }) },
        },
    });
    const bootloader_request = b.createModule(.{
        .root_source_file = b.path("../../../examples/shared/bootloader_request.zig"),
    });
    const servo_pulse = b.createModule(.{
        .root_source_file = b.path("../../../examples/shared/servo_pulse.zig"),
    });
    const register_definition = b.createModule(.{
        .root_source_file = b.path("src/chips/ATSAMD21G18A.atdf"),
    });
    for ([_][]const u8{
        "src/hal/tests.zig",
        "../../../examples/microchip/samd21/src/dfll_check.zig",
        "../../../examples/microchip/samd21/src/console_commands.zig",
    }) |root| {
        const unit_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(root),
                .target = b.graph.host,
                .imports = &.{
                    .{ .name = "microzig", .module = test_microzig },
                    .{ .name = "bootloader_request", .module = bootloader_request },
                    .{ .name = "servo_pulse", .module = servo_pulse },
                    .{ .name = "register_definition", .module = register_definition },
                },
            }),
        });
        test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    }
    add_pwm_rejection_tests(b, test_step, test_microzig);
}

fn add_pwm_rejection_tests(b: *std.Build, test_step: *std.Build.Step, test_microzig: *std.Build.Module) void {
    const pwm = b.createModule(.{
        .root_source_file = b.path("src/hal/pwm.zig"),
        .imports = &.{.{ .name = "microzig", .module = test_microzig }},
    });
    const sources = b.addWriteFiles();
    for ([_]struct { name: []const u8, statement: []const u8, diagnostic: []const u8 }{
        .{
            .name = "pwm-rate-of-another",
            .statement = "try Servo.start(undefined, Led.rate(50) catch unreachable, .{ 0, 0 })",
            .diagnostic = "found 'pwm.Driver(.tcc2,.{ null, .{ ... } },48000000,pwm-rate-of-another.Io).PwmRate'",
        },
        .{
            .name = "pwm-channel-without-pad",
            .statement = "try Servo.set_duty(undefined, 1, 0)",
            .diagnostic = "this PWM channel has no pad",
        },
        .{
            .name = "pwm-channel-out-of-range",
            .statement = "try Servo.set_duty(undefined, 2, 0)",
            .diagnostic = "this PWM channel has no pad",
        },
        .{
            .name = "pwm-pad-without-timer",
            .statement = "_ = Driver(.tcc1, .{ .{ .pin = .{ .port = .b, .number = 9 } }, null })",
            .diagnostic = "TCC1 has no output on PB09",
        },
        .{
            .name = "pwm-pad-of-another-channel",
            .statement = "_ = Driver(.tcc2, .{ .{ .pin = .{ .port = .a, .number = 17 } }, null })",
            .diagnostic = "PA17 belongs to channel 1 of TCC2, not to channel 0",
        },
        .{
            .name = "pwm-pad-missing-on-revision-a",
            .statement = "_ = Driver(.tcc0, .{ null, null, .{ .pin = .{ .port = .a, .number = 16 } }, null })",
            .diagnostic = "PA16 has no output of TCC0 on silicon revision A (ER 1.16.18). Use TCC2",
        },
        .{
            .name = "pwm-without-pads",
            .statement = "_ = Driver(.tcc2, .{ null, null })",
            .diagnostic = "a PWM needs a pad on at least one channel",
        },
    }) |case| {
        const object = b.addObject(.{
            .name = case.name,
            .root_module = b.createModule(.{
                .root_source_file = sources.add(b.fmt("{s}.zig", .{case.name}), b.fmt(
                    \\const pwm = @import("pwm");
                    \\const Io = struct {{}};
                    \\fn Driver(comptime timer: pwm.Timer, comptime outputs: [pwm.channel_count(timer)]?pwm.Output) type {{
                    \\    return pwm.Driver(timer, outputs, 48_000_000, Io);
                    \\}}
                    \\const Servo = Driver(.tcc1, .{{ .{{ .pin = .{{ .port = .a, .number = 6 }} }}, null }});
                    \\const Led = Driver(.tcc2, .{{ null, .{{ .pin = .{{ .port = .a, .number = 17 }} }} }});
                    \\fn rejected() !void {{
                    \\    {s};
                    \\}}
                    \\comptime {{
                    \\    _ = &rejected;
                    \\}}
                , .{case.statement})),
                .target = b.graph.host,
                .imports = &.{.{ .name = "pwm", .module = pwm }},
            }),
        });
        object.expect_errors = .{ .contains = case.diagnostic };
        test_step.dependOn(&object.step);
    }
}
