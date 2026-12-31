const std = @import("std");
const microzig = @import("microzig");

const MicroBuild = microzig.MicroBuild(.{ .efr32 = true });

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const role = b.option(enum { ftd, mtd }, "thread-role", "Thread node role (default ftd)") orelse .ftd;
    const selected = b.option([]const u8, "example", "only build matching examples");
    const sleep_variant = b.option(enum {
        standard,
        em4_reset,
        em2_reset,
        watchdog_em1,
        watchdog_em2,
        em4_probe,
        wake_pin,
        em2_debug,
    }, "sleep-variant", "Select an opt-in sleep_selftest image");
    const rail_msla = b.option(bool, "rail-msla", "Download closed libraries from Silicon Labs under their Master Software License Agreement") orelse false;
    const selftest_part = b.option([]const u8, "selftest-part", "Run only this part of ieee802154_selftest, by its name in src/ieee802154_selftest/cases.zig") orelse "";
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
    const crypto_plan_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/crypto_selftest_plan.zig"),
        .target = b.graph.host,
    }) });
    const watch_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/address_watch.zig"),
        .target = b.graph.host,
    }) });
    const aes_probe_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/rail_aes_probe.zig"),
        .target = b.graph.host,
    }) });
    const reporter_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/selftest_reporter.zig"),
        .target = b.graph.host,
    }) });
    const power_cycle_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/kv_power_cycle.zig"),
        .target = b.graph.host,
    }) });
    const cut_plan_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/kv_cut_plan.zig"),
        .target = b.graph.host,
    }) });
    const test_step = b.step("test", "Run host tests and link firmware probes");
    const ble_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/ble_selftest_link.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(ble_tests).step);
    test_step.dependOn(&b.addRunArtifact(reporter_tests).step);
    test_step.dependOn(&b.addRunArtifact(power_cycle_tests).step);
    test_step.dependOn(&b.addRunArtifact(cut_plan_tests).step);
    test_step.dependOn(&b.addRunArtifact(reset_tests).step);
    test_step.dependOn(&b.addRunArtifact(ack_plan_tests).step);
    test_step.dependOn(&b.addRunArtifact(events_plan_tests).step);
    test_step.dependOn(&b.addRunArtifact(crypto_plan_tests).step);
    test_step.dependOn(&b.addRunArtifact(watch_tests).step);
    test_step.dependOn(&b.addRunArtifact(aes_probe_tests).step);

    if (b.graph.host.result.os.tag == .linux) {
        const offline = b.addSystemCommand(&.{"bash"});
        offline.addFileArg(b.path("test_no_openthread.sh"));
        offline.addArg(b.graph.zig_exe);
        offline.setCwd(b.path(""));
        test_step.dependOn(&offline.step);
    }
    const link_uart = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/openthread_rcp_uart.zig"),
        .target = b.graph.host,
    }) });
    link_uart.root_module.addAnonymousImport("spinel_uart", .{ .root_source_file = b.dependency("example_support", .{}).path("spinel_uart.zig") });
    test_step.dependOn(&b.addRunArtifact(link_uart).step);
    const reset_reason = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/openthread_reset_reason.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(reset_reason).step);
    const uart_protocol = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/uart_dma_protocol.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(uart_protocol).step);
    const uart_host = b.addSystemCommand(&.{ "python3", "-B" });
    uart_host.addFileArg(b.path("tools/test_uart_dma_selftest.py"));
    test_step.dependOn(&uart_host.step);

    const measure_tests = b.addSystemCommand(&.{ "python3", "-B" });
    measure_tests.addFileArg(b.path("tools/test_rail_measure.py"));
    test_step.dependOn(&measure_tests.step);

    const mz_dep = b.dependency("microzig", .{});
    const mb = MicroBuild.init(b, mz_dep) orelse return;
    add_radio_tests(b, mz_dep, mb.ports.efr32.chips.efr32mg24b220f1536im48.dep, test_step);
    const kv_trace = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/kv_flash_trace.zig"),
        .target = b.graph.host,
        .imports = &.{
            .{ .name = "kv_store", .module = b.createModule(.{ .root_source_file = mz_dep.path("drivers/src/kv_store.zig") }) },
            .{ .name = "flash_sequence", .module = b.createModule(.{
                .root_source_file = mb.ports.efr32.chips.efr32mg24b220f1536im48.dep.path("src/hal/flash_sequence.zig"),
            }) },
        },
    }) });
    test_step.dependOn(&b.addRunArtifact(kv_trace).step);
    const driver_config = b.addOptions();
    driver_config.addOption(bool, "asserts", true);
    const drivers = b.createModule(.{ .root_source_file = mz_dep.path("drivers/src/root.zig"), .target = b.graph.host });
    drivers.addOptions("config", driver_config);
    ble_tests.root_module.addImport("drivers", drivers);
    const link_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/ieee802154_link_tests.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "drivers", .module = drivers }},
    }) });
    test_step.dependOn(&b.addRunArtifact(link_tests).step);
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

    add_radio_rejection_tests(b, mb, test_step);

    for ([_][]const u8{ "blinky", "sleep_selftest", "boot_selftest", "uart_selftest", "uart_dma_selftest", "spi_selftest", "timer_selftest", "adc_selftest", "board_selftest", "i2c_selftest", "watchdog_selftest", "flash_selftest", "kv_selftest", "crypto_selftest", "rail_link", "rail_measure", "rail_ack", "rail_events", "rail_calls_probe", "rail_engines_selftest", "ieee802154_link", "ieee802154_selftest", "ble_observer", "ble_selftest", "openthread_cli", "openthread_rcp" }) |name| {
        if (sleep_variant != null and !std.mem.eql(u8, name, "sleep_selftest")) continue;
        const bluetooth = std.mem.startsWith(u8, name, "ble_");
        const cli = std.mem.eql(u8, name, "openthread_cli");
        const rcp = std.mem.eql(u8, name, "openthread_rcp");
        if ((cli or rcp) and selected == null) continue;
        const radio = cli or rcp or bluetooth or std.mem.startsWith(u8, name, "rail_") or std.mem.startsWith(u8, name, "ieee802154_");
        if (selected) |filter| if (std.mem.indexOf(u8, name, filter) == null) continue;
        if (radio and !rail_msla) {
            if (selected != null)
                b.getInstallStep().dependOn(&b.addFail(b.fmt("{s} needs -Drail-msla=true", .{name})).step);
            continue;
        }
        const board = mb.ports.efr32.boards.seeed_xiao_mg24;
        const storage = cli or std.mem.eql(u8, name, "uart_dma_selftest") or std.mem.eql(u8, name, "ble_selftest") or std.mem.eql(u8, name, "flash_selftest") or std.mem.eql(u8, name, "kv_selftest") or std.mem.eql(u8, name, "crypto_selftest");
        const target = if (storage)
            storage_target(b, board, std.mem.eql(u8, name, "crypto_selftest"))
        else if (std.mem.eql(u8, name, "boot_selftest")) blk: {
            const retained = board.derive(.{ .linker_script = .{ .file = b.path("src/boot_retained.ld") } });
            retained.chip.memory_regions = with_reset_ram(b, board.chip.memory_regions, 64);
            break :blk retained;
        } else board;
        const firmware = mb.add_firmware(.{
            .name = name,
            .target = target,
            .optimize = optimize,
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
        });
        if (cli or rcp) {
            const support = b.dependency("example_support", .{});
            const ot = b.dependencyLazy("openthread", .{
                .target = firmware.exe.root_module.resolved_target.?,
                .optimize = optimize,
                .role = if (rcp) "rcp" else @tagName(role),
                .cli = cli,
                .commissioner = cli and role == .ftd,
                // Four KvFlash sectors hold at most 42 maximum-size records.
                .max_children = @as(u16, 7),
            }) catch return;
            firmware.add_app_import("openthread", ot.module("openthread"), .{ .depend_on_microzig = true });
            if (cli) {
                const console = b.createModule(.{ .root_source_file = support.path("openthread_console.zig") });
                console.addAnonymousImport("lines", .{ .root_source_file = support.path("lines.zig") });
                firmware.add_app_import("openthread_console", console, .{});
            } else {
                const baud = b.option(u32, "rcp-baud", "Spinel baud rate (default 460800)") orelse 460800;
                switch (baud) {
                    115200, 230400, 460800, 921600 => {},
                    else => b.getInstallStep().dependOn(&b.addFail("rcp-baud must be 115200, 230400, 460800 or 921600").step),
                }
                const options = b.addOptions();
                options.addOption(u32, "baud", baud);
                firmware.exe.root_module.addOptions("rcp_options", options);
                firmware.exe.root_module.addAnonymousImport("spinel_uart", .{ .root_source_file = support.path("spinel_uart.zig") });
            }
        }
        if (std.mem.eql(u8, name, "ble_selftest")) {
            const config = b.addOptions();
            config.addOption(?u32, "packets", b.option(u32, "ble-buffer-memory", "Controller packet bytes for the stress sweep"));
            config.addOption(?usize, "heap", b.option(usize, "ble-heap-size", "Controller heap bytes for the stress sweep"));
            firmware.exe.root_module.addOptions("ble_memory", config);
        }
        if (std.mem.eql(u8, name, "sleep_selftest")) {
            const config = b.addOptions();
            config.addOption([]const u8, "variant", if (sleep_variant) |variant| @tagName(variant) else "standard");
            firmware.exe.root_module.addOptions("sleep_config", config);
        }
        if (std.mem.eql(u8, name, "kv_selftest")) {
            firmware.exe.root_module.addImport("kv_store_reset_workload", b.createModule(.{
                .root_source_file = b.dependency("example_support", .{}).path("kv_store_reset_workload.zig"),
                .imports = &.{.{ .name = "microzig", .module = firmware.core_mod }},
            }));
        }
        if (std.mem.eql(u8, name, "ieee802154_selftest")) {
            const options = b.addOptions();
            options.addOption([]const u8, "part", selftest_part);
            firmware.exe.root_module.addOptions("selftest_options", options);
        }
        if (storage) {
            firmware.exe.link_emit_relocs = true;
            const check = b.addSystemCommand(&.{ "python3", "-B" });
            check.addFileArg(b.path("tools/check_flash_ram.py"));
            check.addFileArg(firmware.get_emitted_elf());
            b.getInstallStep().dependOn(&check.step);
        }
        if (radio) mb.ports.efr32.link_rail_msla(firmware.exe, .{
            .sdk_path = sdk_path,
            .bluetooth = bluetooth,
        });
        mb.install_firmware(firmware, .{});
    }
}

/// Run the self-test and Spinel with the same driver and simulated RAIL.
fn add_radio_tests(b: *std.Build, mz_dep: *std.Build.Dependency, port: *std.Build.Dependency, test_step: *std.Build.Step) void {
    const config = b.addOptions();
    config.addOption(bool, "asserts", true);
    const drivers = b.createModule(.{ .root_source_file = mz_dep.path("drivers/src/root.zig") });
    drivers.addOptions("config", config);

    // The simulation is no part of the port's module, and shares its files.
    const radio = b.addWriteFiles();
    for ([_][]const u8{ "ieee802154.zig", "ieee802154_rules.zig", "ieee802154_fake_rail.zig", "rail_calls.zig" }) |name|
        _ = radio.addCopyFile(port.path(b.fmt("src/hal/radio/{s}", .{name})), name);
    const simulated = b.createModule(.{
        .root_source_file = radio.add("simulated_radio.zig",
            \\pub const fake = @import("ieee802154_fake_rail.zig");
            \\pub const ieee802154 = @import("ieee802154.zig");
            \\pub const rail_calls = @import("rail_calls.zig");
        ),
        .imports = &.{.{ .name = "radio_drivers", .module = drivers }},
    });
    const plan = b.addTest(.{
        .name = "ieee802154-selftest-plan",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ieee802154_selftest/tests.zig"),
            .target = b.graph.host,
            // Thousands of trials, with the checks of a safe build.
            .optimize = .safe,
            .imports = &.{
                .{ .name = "simulated_radio", .module = simulated },
                .{ .name = "microzig", .module = b.createModule(.{
                    .root_source_file = b.addWriteFiles().add("microzig.zig", "pub const drivers = @import(\"drivers\");"),
                    .imports = &.{.{ .name = "drivers", .module = drivers }},
                }) },
            },
        }),
    });
    test_step.dependOn(&b.addRunArtifact(plan).step);

    // Configure OpenThread only in the child build requested by the test step.
    if (b.option(bool, "test-spinel", "Configure Spinel host tests") orelse false) {
        const ot_dep = b.dependencyLazy("openthread", .{
            .role = .rcp,
            .target = b.graph.host,
            .test_profile = @as(u8, 3),
        }) catch return;
        const ot = ot_dep.module("openthread");
        const core = b.createModule(.{
            .root_source_file = ot_dep.path("test/microzig.zig"),
            .imports = &.{.{ .name = "drivers", .module = drivers }},
        });
        ot.addImport("microzig", core);
        const uart = b.createModule(.{ .root_source_file = b.path("src/openthread_rcp_uart.zig") });
        uart.addAnonymousImport("spinel_uart", .{ .root_source_file = b.dependency("example_support", .{}).path("spinel_uart.zig") });
        const traces = b.createModule(.{
            .root_source_file = ot_dep.path("test/rcp_tests.zig"),
            .imports = &.{
                .{ .name = "openthread", .module = ot },
                .{ .name = "microzig", .module = core },
                .{ .name = "uart_fixture", .module = uart },
            },
        });
        traces.addAnonymousImport("receive_contract", .{ .root_source_file = ot_dep.path("test/receive_contract.zig") });
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/openthread_spinel_tests.zig"),
            .target = b.graph.host,
            .imports = &.{
                .{ .name = "traces", .module = traces },
                .{ .name = "simulated_radio", .module = simulated },
                .{ .name = "drivers", .module = drivers },
            },
        }) });
        b.step("test-spinel", "Run Spinel traces over simulated RAIL").dependOn(&b.addRunArtifact(tests).step);
    } else {
        const spinel = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "test-spinel", "-Dtest-spinel=true" });
        spinel.setCwd(b.path(""));
        test_step.dependOn(&spinel.step);
    }
}

/// Options that an image with the radio must not have. Each fails to compile
/// before the closed library is needed.
fn add_radio_rejection_tests(b: *std.Build, mb: *MicroBuild, test_step: *std.Build.Step) void {
    const sources = b.addWriteFiles();
    const needs_crystal_time = "needs HAL_Options.time_base = .timer1 on a clock plan whose em01a is not .fsrco";
    const cases = [_]struct { name: []const u8, options: []const u8, check: []const u8, diagnostic: []const u8 }{
        .{
            .name = "bluetooth-radio",
            .options = ".hal = .{ .bluetooth = .{} }",
            .check = "",
            .diagnostic = "Bluetooth needs HAL_Options.radio",
        },
        .{
            .name = "bluetooth-time",
            .options = ".hal = .{ .radio = .{}, .bluetooth = .{}, .time_base = .none }",
            .check = "",
            .diagnostic = needs_crystal_time,
        },
        .{
            .name = "bluetooth-priority",
            .options = ".hal = .{ .radio = .{ .priority = .lowest }, .bluetooth = .{} }",
            .check = "",
            .diagnostic = "Bluetooth needs a lower priority for SW0",
        },
        .{
            .name = "bluetooth-se",
            .options = ".hal = .{ .radio = .{}, .bluetooth = .{} }",
            .check = "",
            .diagnostic = "Bluetooth needs se.resources() in claims",
        },
        .{
            .name = "bluetooth-aes",
            .options = ".hal = .{ .radio = .{}, .bluetooth = .{}, .claims = &.{mz.hal.se.resources()} }",
            .check = "",
            .diagnostic = "Bluetooth needs radioaes.resources() in claims",
        },
        .{
            .name = "bluetooth-sw0",
            .options = ".interrupts = .{ .SW0 = .{ .c = claimed } }, .hal = .{ .radio = .{}, .bluetooth = .{}, .claims = &.{ mz.hal.se.resources(), mz.hal.radioaes.resources() } }",
            .check = "",
            .diagnostic = "Interrupt SW0 belongs to Bluetooth",
        },
        .{
            .name = "bluetooth-both",
            .options = ".hal = .{ .radio = .{}, .bluetooth = .{}, .claims = &.{ mz.hal.se.resources(), mz.hal.radioaes.resources() } }",
            .check = "_ = mz.hal.ieee802154.Radio(.{});",
            .diagnostic = "Bluetooth and IEEE 802.15.4 cannot share RAIL",
        },
        .{
            .name = "bluetooth-power",
            .options = ".hal = .{ .radio = .{}, .bluetooth = .{ .max_power_dbm = 11 }, .claims = &.{ mz.hal.se.resources(), mz.hal.radioaes.resources() } }",
            .check = "",
            .diagnostic = "Bluetooth max_power_dbm must be in -20...10",
        },
        .{
            .name = "bluetooth-packets",
            .options = ".hal = .{ .radio = .{}, .bluetooth = .{ .buffer_memory = 4095 }, .claims = &.{ mz.hal.se.resources(), mz.hal.radioaes.resources() } }",
            .check = "",
            .diagnostic = "Bluetooth buffer_memory must be at least 4096",
        },
        .{
            .name = "bluetooth-heap",
            .options = ".hal = .{ .radio = .{}, .bluetooth = .{ .heap_size = 9215 }, .claims = &.{ mz.hal.se.resources(), mz.hal.radioaes.resources() } }",
            .check = "",
            .diagnostic = "Bluetooth heap_size must exceed buffer_memory by at least 1024",
        },
        .{
            .name = "radio-vector",
            .options = ".interrupts = .{ .FRC = .{ .c = claimed } }, .hal = .{ .radio = .{} }",
            .check = "",
            .diagnostic = "Interrupt FRC belongs to RAIL",
        },
        .{
            .name = "radio-without-time",
            .options = ".hal = .{ .radio = .{}, .time_base = .none }",
            .check = "mz.hal.radio.require_crystal_time();",
            .diagnostic = needs_crystal_time,
        },
        .{
            .name = "radio-time-on-fsrco",
            .options =
            \\.hal = .{ .radio = .{}, .clock = .{ .custom = .{ .sysclk = .hfxo, .em01a = .fsrco,
            \\    .em01c = .fsrco, .pclk_div = .div1, .rhclk_div = .div1 } } }
            ,
            .check = "mz.hal.radio.require_crystal_time();",
            .diagnostic = needs_crystal_time,
        },
        .{
            .name = "driver-without-radio",
            .options = "",
            .check = "_ = mz.hal.ieee802154.Radio(.{});",
            .diagnostic = "The IEEE 802.15.4 driver needs HAL_Options.radio",
        },
        .{
            .name = "driver-without-radioaes",
            .options = ".hal = .{ .radio = .{}, .ieee802154_enhanced = true }",
            .check = "_ = mz.hal.ieee802154.Radio(.{});",
            .diagnostic = "HAL_Options.ieee802154_enhanced needs radioaes.resources() in the HAL option `claims`",
        },
    };
    for (cases) |case| {
        const firmware = mb.add_firmware(.{
            .name = case.name,
            .target = mb.ports.efr32.boards.seeed_xiao_mg24,
            .optimize = .small,
            .root_source_file = sources.add(b.fmt("{s}.zig", .{case.name}), b.fmt(
                \\const mz = @import("microzig");
                \\pub const microzig_options: mz.Options = .{{ {s} }};
                \\pub const panic = mz.panic;
                \\comptime {{
                \\    {s}
                \\    mz.export_startup();
                \\}}
                \\pub fn main() void {{}}
                \\fn claimed() callconv(.c) void {{}}
            , .{ case.options, case.check })),
        });
        firmware.exe.expect_errors = .{ .contains = case.diagnostic };
        test_step.dependOn(&firmware.exe.step);
    }
}

/// Move the end of the RAM into a region of its own.
fn with_reset_ram(b: *std.Build, regions: []const microzig.MemoryRegion, size: u64) []const microzig.MemoryRegion {
    const ram = regions[1];
    const layout = b.allocator.alloc(microzig.MemoryRegion, regions.len + 1) catch @panic("out of memory");
    @memcpy(layout[0..regions.len], regions);
    layout[1].length -= size;
    layout[regions.len] = .{ .name = "RESET_RAM", .offset = ram.offset + ram.length - size, .length = size, .access = .rw };
    return layout;
}

/// Startup leaves this section alone.
const crypto_retained =
    \\SECTIONS {
    \\    .crypto_retained (NOLOAD) : {
    \\        crypto_retained = .;
    \\        . = ORIGIN(RESET_RAM) + LENGTH(RESET_RAM);
    \\    } > RESET_RAM
    \\}
    \\
;
/// `crypto_selftest` checks that its record fits.
const crypto_retained_size = 1024;

fn storage_target(b: *std.Build, board: *const microzig.Target, retained: bool) *const microzig.Target {
    // The XIAO self-tests use the last four main-flash pages. The factory
    // tuning data is in User Data and DEVINFO (EFR32xG24 RM §6.2).
    const storage_size = 4 * 8192;
    const regions = b.allocator.dupe(microzig.MemoryRegion, board.chip.memory_regions) catch @panic("out of memory");
    const end = regions[0].offset + regions[0].length;
    regions[0].length -= storage_size;
    const script = b.addWriteFiles().add("storage.ld", b.fmt(
        "efr32_flash_storage_start = 0x{x};\nefr32_flash_storage_end = 0x{x};\n{s}",
        .{ end - storage_size, end, if (retained) crypto_retained else "" },
    ));
    const target = board.derive(.{ .linker_script = .{ .file = script } });
    target.chip.memory_regions = if (retained) with_reset_ram(b, regions, crypto_retained_size) else regions;
    return target;
}
