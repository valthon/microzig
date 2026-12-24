const std = @import("std");
const microzig = @import("microzig");

const DataPins = enum { auto, pc8_pc9, pb14_pb15 };

const MicroBuild = microzig.MicroBuild(.{
    .ch32v = true,
});

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const usb_console = b.option(bool, "usb_console", "log from the YD board storage and Ethernet examples on USB instead of USART1") orelse false;
    const ambient = b.option(i32, "adc-ambient-c", "Ambient temperature for the ADC self-test (C)") orelse 25;
    const vdda = b.option(u16, "adc-vdda-mv", "QT Py analog supply for the ADC self-test (mV)") orelse 3300;
    const maybe_example = b.option([]const u8, "example", "only build matching examples");

    const data_pins = b.option(DataPins, "data_pins", "SD card D0/D1 route") orelse .auto;
    const raw_test = b.option(bool, "raw_test", "Write and restore the final two SD blocks (destructive)") orelse false;
    const exfat = b.option(bool, "exfat", "Enable exFAT in the SD card example") orelse false;

    const uart_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/net/uart_log_queue.zig"),
        .target = b.graph.host,
    }) });
    const test_step = b.step("test", "Run CH32V example host tests");
    test_step.dependOn(&b.addRunArtifact(uart_tests).step);

    const mz_dep = b.dependency("microzig", .{});
    const support = b.dependency("example_support", .{});
    const mock = b.createModule(.{ .root_source_file = support.path("fatfs_test_mock.zig") });
    const host_microzig = b.createModule(.{ .root_source_file = support.path("sd_test_microzig.zig") });
    host_microzig.addImport("block_device", b.createModule(.{ .root_source_file = mz_dep.path("drivers/src/base/BlockDevice.zig") }));
    const suite = b.createModule(.{ .root_source_file = support.path("sd_card_test.zig") });
    suite.addImport("microzig", host_microzig);
    suite.addImport("fatfs", mock);
    const sd_tests = b.addExecutable(.{ .name = "sd_card_test_host", .root_module = b.createModule(.{
        .root_source_file = support.path("sd_card_test_host.zig"),
        .target = b.graph.host,
        .imports = &.{
            .{ .name = "sd_test", .module = suite },
            .{ .name = "microzig", .module = host_microzig },
            .{ .name = "fatfs", .module = mock },
        },
    }) });
    test_step.dependOn(&b.addRunArtifact(sd_tests).step);
    const mb = MicroBuild.init(b, mz_dep) orelse return;

    // Use GNU objcopy instead of LLVM objcopy to avoid 512MB binary issue.
    // LLVM objcopy includes LOAD segments for NOLOAD sections, causing the binary
    // to span from flash (0x0) to RAM (0x20000000) = 512MB of zeros.
    const gnu_objcopy = b.findProgram(.{ .names = &.{"riscv64-unknown-elf-objcopy"} });

    const qtpy = mb.ports.ch32v.boards.ch32v203.qtpy_ch32v203;

    // USBD's EP0 gate service runs from the dispatcher on vector 36: an image without it
    // does not compile.
    for ([_]struct { name: []const u8, file: []const u8, diagnostic: []const u8 }{
        .{ .name = "usbd-init-needs-declaration", .file = "src/usbd_gate_undeclared.zig", .diagnostic = "Declare pub const ch32v_usbd = true in the firmware root to start USBD" },
        .{ .name = "usbd-vector-rejects-handler", .file = "src/usbd_gate_vector_handler.zig", .diagnostic = "Interrupt USB_LP_CAN1_RX0 runs the USBD EP0 gate service in an image that declares ch32v_usbd." },
    }) |case| {
        const invalid = mb.add_firmware(.{
            .name = case.name,
            .target = qtpy,
            .optimize = .ReleaseSmall,
            .root_source_file = b.path(case.file),
        });
        invalid.exe.expect_errors = .{ .contains = case.diagnostic };
        test_step.dependOn(&invalid.exe.step);
    }
    // The accept path: a vector 36 handler that calls the dispatcher, with
    // `usbd_vector_from_application` set, links, and its patched ELF exists, so the USBD
    // placement check passed with the SysTick time base on the path.
    const from_application = mb.add_firmware(.{
        .name = "usbd-vector-from-application",
        .target = qtpy,
        .optimize = .ReleaseSmall,
        .root_source_file = b.path("src/usbd_gate_from_application.zig"),
    });
    from_application.get_emitted_elf().addStepDependencies(test_step);
    var flash_bench_chip = qtpy.chip;
    const flash_bench_memory = b.allocator.dupe(microzig.MemoryRegion, qtpy.chip.memory_regions) catch @panic("out of memory");
    // The stall benchmark is the only image that deliberately keeps code
    // beyond R0WAIT. Leave its final 32 KiB free for destructive trials.
    flash_bench_memory[0].length = 192 * 1024;
    flash_bench_chip.memory_regions = flash_bench_memory;
    const flash_bench = qtpy.derive(.{ .chip = flash_bench_chip });
    add_usbd_placement_fixtures(b, mb, test_step, qtpy, flash_bench);
    var adc_bench_chip = qtpy.chip;
    const adc_bench_memory = b.allocator.dupe(microzig.MemoryRegion, qtpy.chip.memory_regions) catch @panic("out of memory");
    // The ADC bench with the USB console outgrows the 32 KiB of R0WAIT by the tail of its
    // read-only data and the `.data` load image, which the linker script places after all
    // code. Nothing asserts that the code stays inside R0WAIT (the image does not link the
    // flash driver): code past it would run with wait states.
    adc_bench_memory[0].length = 64 * 1024;
    adc_bench_chip.memory_regions = adc_bench_memory;
    const adc_bench = qtpy.derive(.{ .chip = adc_bench_chip });

    const available_examples = [_]Example{
        // CH32V003
        .{ .target = mb.ports.ch32v.chips.ch32v003x4, .name = "empty_ch32v003", .file = "src/empty.zig" },
        .{ .target = mb.ports.ch32v.chips.ch32v003x4, .name = "blinky_ch32v003", .file = "src/blinky.zig" },
        .{ .target = mb.ports.ch32v.chips.ch32v003x4, .name = "blinky_systick_ch32v003", .file = "src/blinky_systick.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v003.ch32v003f4p6_r0_1v1, .name = "ch32v003f4p6_r0_1v1_empty", .file = "src/empty.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v003.ch32v003f4p6_r0_1v1, .name = "ch32v003f4p6_r0_1v1_blinky", .file = "src/blinky.zig" },

        // CH32V103
        .{ .target = mb.ports.ch32v.chips.ch32v103x6, .name = "empty_ch32v103", .file = "src/empty.zig" },
        .{ .target = mb.ports.ch32v.chips.ch32v103x6, .name = "blinky_ch32v103", .file = "src/blinky.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v103.ch32v103r_r1_1v1, .name = "ch32v103r_r1_1v1_blinky", .file = "src/blinky.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v103.ch32v103r_r1_1v1, .name = "ch32v103r_r1_1v1_empty", .file = "src/empty.zig" },

        // CH32V203
        .{ .target = mb.ports.ch32v.chips.ch32v203x6, .name = "empty_ch32v203", .file = "src/empty.zig" },
        .{ .target = mb.ports.ch32v.chips.ch32v203x6, .name = "blinky_ch32v203", .file = "src/blinky.zig" },
        .{ .target = mb.ports.ch32v.chips.ch32v203x6, .name = "blinky_systick_ch32v203", .file = "src/blinky_systick.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.nano_ch32v203, .name = "nano_ch32v203_blinky", .file = "src/board_blinky.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.nano_ch32v203, .name = "nano_ch32v203_blinky_wfe", .file = "src/blinky_wfe.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.nano_ch32v203, .name = "nano_ch32v203_uart_echo", .file = "src/uart_echo.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.nano_ch32v203, .name = "nano_ch32v203_uart_log", .file = "src/uart_log.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.nano_ch32v203, .name = "nano_ch32v203_usb_cdc", .file = "src/usb_cdc.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.suzuduino_uno_v1b, .name = "suzuduino_blinky", .file = "src/board_blinky.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.suzuduino_uno_v1b, .name = "suzuduino_usb_cdc", .file = "src/usb_cdc.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .name = "lana_tny_usb_cdc", .file = "src/usb_cdc.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.qtpy_ch32v203, .name = "qtpy_ch32v203_usb_cdc", .file = "src/usb_cdc.zig" },
        .{ .target = adc_bench, .name = "qtpy_ch32v203_selftest_adc", .file = "src/selftest_adc.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.qtpy_ch32v203, .name = "qtpy_ch32v203_selftest_timer", .file = "src/selftest_timer.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.qtpy_ch32v203, .name = "qtpy_ch32v203_selftest_can", .file = "src/selftest_can.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .name = "lana_tny_dma", .file = "src/dma.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .name = "lana_tny_ws2812", .file = "src/ws2812.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .name = "lana_tny_uart_echo", .file = "src/uart_echo.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .name = "lana_tny_uart_log", .file = "src/uart_log.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .name = "lana_tny_i2c_bus_scan", .file = "src/i2c_bus_scan.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .name = "lana_tny_i2c_accel", .file = "src/i2c_accel.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .name = "lana_tny_i2c_eeprom", .file = "src/i2c_eeprom.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .name = "lana_tny_i2c_eeprom_dma", .file = "src/i2c_eeprom_dma.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .name = "lana_tny_i2c_position_sensor", .file = "src/i2c_position_sensor.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .name = "lana_tny_spi_loopback", .file = "src/spi_loopback.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .name = "lana_tny_spi_flash_w25q", .file = "src/spi_flash_w25q.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .name = "lana_tny_sharp_niceview", .file = "src/sharp_niceview.zig" },

        .{
            .target = mb.ports.ch32v.boards.ch32v307.yd_ch32v307vct6,
            .name = "yd_ch32v307vct6_ethernet_echo",
            .file = "src/net/ethernet_echo.zig",
            .network = true,
        },

        .{
            .target = mb.ports.ch32v.boards.ch32v307.yd_ch32v307vct6,
            .name = "yd_ch32v307vct6_sd_card",
            .file = "src/sd_card.zig",
            .fat = true,
        },
        .{
            .target = mb.ports.ch32v.boards.ch32v307.yd_ch32v307vct6,
            .name = "yd_ch32v307vct6_sd_ethernet",
            .file = "src/sd_ethernet.zig",
            .network = true,
        },

        .{ .target = mb.ports.ch32v.chips.ch32v203xb, .name = "ch32v203rb_adc_timer_compile", .file = "src/adc_timer_compile.zig", .compile_only = true },
        .{ .target = mb.ports.ch32v.chips.ch32v307xc, .name = "ch32v307_adc_timer_compile", .file = "src/adc_timer_compile.zig", .compile_only = true },

        .{ .target = flash_bench, .name = "qtpy_ch32v203_selftest_flash", .file = "src/selftest_flash.zig" },
        .{ .target = qtpy, .name = "qtpy_ch32v203_selftest_wdg", .file = "src/selftest_wdg.zig" },
        .{ .target = qtpy, .name = "qtpy_ch32v203_selftest_rtc", .file = "src/selftest_rtc.zig" },

        // The loader, and an image that runs behind it.
        .{ .target = mb.ports.ch32v.boards.ch32v203.qtpy_ch32v203_uf2, .name = "qtpy_ch32v203_uf2_selftest", .file = "src/uf2_selftest.zig", .uf2 = true },

        // CH32V30x
        .{ .target = mb.ports.ch32v.chips.ch32v303xb, .name = "empty_ch32v303", .file = "src/empty.zig" },
        .{ .target = mb.ports.ch32v.chips.ch32v303xb, .name = "blinky_ch32v303", .file = "src/blinky.zig" },
        .{ .target = mb.ports.ch32v.chips.ch32v303xb, .name = "blinky_systick_ch32v303", .file = "src/blinky_systick.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v305.nano_ch32v305, .name = "nano_ch32v305_blinky", .file = "src/board_blinky.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v307.ch32v307v_r1_1v0, .name = "ch32v307v_r1_1v0_blinky", .file = "src/blinky.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v307.ch32v307v_r1_1v0, .name = "ch32v307v_r1_1v0_usb_cdc", .file = "src/usb_cdc.zig" },
        .{ .target = mb.ports.ch32v.boards.ch32v307.yd_ch32v307vct6_usbfs, .name = "yd_ch32v307vct6_usbfs_cdc", .file = "src/usb_cdc.zig" },
    };

    for (available_examples) |example| {
        // If we specify example, only select the ones that match
        if (maybe_example) |selected_example|
            if (!std.mem.containsAtLeast(u8, example.name, 1, selected_example))
                continue;

        // `add_firmware` basically works like addExecutable, but takes a
        // `microzig.Target` for target instead of a `std.zig.CrossTarget`.
        //
        // The target will convey all necessary information on the chip,
        // cpu and potentially the board as well.
        const fw = mb.add_firmware(.{
            .name = example.name,
            .target = example.target,
            .optimize = optimize,
            .root_source_file = b.path(example.file),
        });

        if (example.fat) {
            const fatfs = b.lazyDependency("fatfs", .{}) orelse continue;
            const options = b.addOptions();
            options.addOption(DataPins, "data_pins", data_pins);
            options.addOption(bool, "raw_test", raw_test);
            options.addOption(bool, "usb_console", usb_console);
            fw.exe.root_module.addOptions("sd_options", options);
            const target = b.resolveTargetQuery(fw.target.zig_target);
            const sd_test = b.createModule(.{
                .root_source_file = b.dependency("example_support", .{}).path("sd_card_test.zig"),
                .target = target,
                .optimize = optimize,
            });
            sd_test.addImport("microzig", fw.exe.root_module.import_table.get("microzig").?);
            fw.exe.root_module.addImport("sd_test", sd_test);
            fw.exe.root_module.addImport("fatfs", @import("example_support").add_fatfs(b, fatfs, target, optimize, exfat, "foundationlibc"));
            sd_test.addImport("fatfs", fw.exe.root_module.import_table.get("fatfs").?);
        }

        if (example.network) {
            const net = b.dependency("net", .{
                .target = b.resolveTargetQuery(fw.target.zig_target),
                .optimize = optimize,
                .mem_size = @as(usize, 12 * 1024),
                .pbuf_pool_size = @as(usize, 12),
                // IPv4 and IPv6 reassembly can each retain three buffers.
                .ip_reass_max_pbufs = @as(u16, 3),
                .tcp_queue_ooseq = false,
            });
            fw.exe.root_module.addImport("net", net.module("net"));
            fw.exe.root_module.addImport("sd_ethernet", b.createModule(.{
                .root_source_file = b.dependency("example_support", .{}).path("sd_ethernet.zig"),
                .imports = &.{.{ .name = "microzig", .module = fw.core_mod }},
            }));
            fw.exe.root_module.addImport("ethernet_echo", b.createModule(.{
                .root_source_file = b.dependency("example_support", .{}).path("ethernet_echo.zig"),
                .imports = &.{ .{ .name = "microzig", .module = fw.core_mod }, .{ .name = "net", .module = net.module("net") } },
            }));
            const config = b.addOptions();
            config.addOption(bool, "usb_console", usb_console);
            fw.exe.root_module.addOptions("config", config);
        }

        if (std.mem.eql(u8, example.name, "qtpy_ch32v203_selftest_adc")) {
            const options = b.addOptions();
            options.addOption(i32, "ambient_c", ambient);
            options.addOption(u16, "vdda_mv", vdda);
            fw.exe.root_module.addOptions("adc_bench", options);
        }

        // Keep the accelerometer example within the LANA TNY's 32 KiB, and
        // the QT Py images within its 32 KiB of zero-wait flash.
        // ReleaseSmall panic handling does not unwind.
        if (optimize == .small and (std.mem.eql(u8, example.name, "lana_tny_i2c_accel") or example.target == qtpy or example.target == adc_bench))
            fw.exe.root_module.unwind_tables = .none;

        if (example.compile_only) {
            fw.get_emitted_elf().addStepDependencies(b.getInstallStep());
            continue;
        }

        if (example.target == flash_bench) {
            // This bench leaves the last 32 KiB untouched by the linked
            // image and does not unwind on panic.
            fw.exe.root_module.unwind_tables = .none;
        }

        // `install_firmware()` is the MicroZig pendant to `Build.installArtifact()`
        // and allows installing the firmware as a typical firmware file.
        //
        // This will also install into `$prefix/firmware` instead of `$prefix/bin`.
        mb.install_firmware(fw, .{ .format = .elf });

        if (example.uf2) {
            mb.install_firmware(fw, .{});
            const loader = example.target.dep.artifact("ch32v203_uf2_loader.elf");
            b.getInstallStep().dependOn(&b.addInstallArtifact(loader, .{
                .dest_dir = .{ .override = .{ .custom = "firmware" } },
            }).step);
        }

        // Use GNU objcopy to create .bin files (avoids LLVM objcopy 512MB issue)
        if (gnu_objcopy) |objcopy_path| {
            const bin_filename = b.fmt("{s}.bin", .{example.name});
            const objcopy_run = b.addSystemCommand(&.{objcopy_path});
            objcopy_run.addArgs(&.{ "-O", "binary" });
            objcopy_run.addFileArg(fw.get_emitted_elf());
            const bin_output = objcopy_run.addOutputFileArg2(bin_filename, .{});
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(
                bin_output,
                .{ .custom = "firmware" },
                bin_filename,
            ).step);
        }
    }
}

/// The firmware fixtures of the USBD placement rule ("Merged-stage code placement" in
/// docs/design/usb-device.md): the check run on an ELF, the stock images it passes, the ASSERT
/// on a lowered R0WAIT bound and the log-level rule.
fn add_usbd_placement_fixtures(
    b: *std.Build,
    mb: *MicroBuild,
    test_step: *std.Build.Step,
    qtpy: *const microzig.Target,
    flash_bench: *const microzig.Target,
) void {
    const check = qtpy.dep.artifact("ch32v-usbd-placement-check");

    // A hook the dispatcher calls is on the path: outside the group it fails the check, on
    // the stock layout and past R0WAIT on the flash bench layout alike.
    for ([_]struct { name: []const u8, target: *const microzig.Target, file: []const u8, hook: []const u8 }{
        .{ .name = "usbd-placement-hook-outside-group", .target = qtpy, .file = "src/usbd_placement_hook.zig", .hook = "usbd_placement_fixture_hook" },
        .{ .name = "usbd-placement-hook-past-r0wait", .target = flash_bench, .file = "src/usbd_placement_hook_probe.zig", .hook = "usbd_placement_probe_hook" },
    }) |case| {
        const fw = mb.add_firmware(.{
            .name = case.name,
            .target = case.target,
            .optimize = .ReleaseSmall,
            .root_source_file = b.path(case.file),
        });
        fw.exe.root_module.unwind_tables = .none;
        const run = b.addRunArtifact(check);
        run.addFileArg(fw.exe.getEmittedBin());
        run.expectExitCode(1);
        run.expectStdErrMatch(case.hook);
        // The hook alone: the rest of the image passes.
        run.expectStdErrMatch(": 1 USBD placement failures\n");
        test_step.dependOn(&run.step);
    }

    // The stock USBD images pass: each patched ELF exists only when the check passed.
    for ([_]struct { name: []const u8, target: *const microzig.Target, file: []const u8 }{
        .{ .name = "usbd-placement-qtpy-usb-cdc", .target = qtpy, .file = "src/usb_cdc.zig" },
        .{ .name = "usbd-placement-lana-tny-usb-cdc", .target = mb.ports.ch32v.boards.ch32v203.lana_tny, .file = "src/usb_cdc.zig" },
        .{ .name = "usbd-placement-qtpy-selftest-can", .target = qtpy, .file = "src/selftest_can.zig" },
        // Behind the UF2 loader the image links 8 KiB into flash, so the placed group must end
        // in R0WAIT in the physical address space. `usb_cdc` stands for a larger image there.
        .{ .name = "usbd-placement-qtpy-uf2-selftest", .target = mb.ports.ch32v.boards.ch32v203.qtpy_ch32v203_uf2, .file = "src/uf2_selftest.zig" },
        .{ .name = "usbd-placement-qtpy-uf2-usb-cdc", .target = mb.ports.ch32v.boards.ch32v203.qtpy_ch32v203_uf2, .file = "src/usb_cdc.zig" },
    }) |case| {
        const fw = mb.add_firmware(.{
            .name = case.name,
            .target = case.target,
            .optimize = .ReleaseSmall,
            .root_source_file = b.path(case.file),
        });
        // As the examples build them: the QT Py images do not unwind.
        if (case.target == qtpy) fw.exe.root_module.unwind_tables = .none;
        fw.get_emitted_elf().addStepDependencies(test_step);
    }

    // The placed group of a CDC image is far larger than 4 KiB.
    const flash_ld_path = qtpy.dep.builder.root.joinString(b.allocator, "src/linker/flash.ld") catch @panic("out of memory");
    const flash_ld = std.Io.Dir.cwd().readFileAlloc(b.graph.io, flash_ld_path, b.graph.arena, .limited(64 * 1024)) catch |err|
        std.debug.panic("cannot read {s}: {t}", .{ flash_ld_path, err });
    const low_r0wait = qtpy.derive(.{ .linker_script = .{
        .file = b.addWriteFiles().add("flash.ld", b.fmt("ch32v_r0wait_size = {d};\n{s}", .{ 4 * 1024, flash_ld })),
        .generate = .memory_regions,
    } });
    const past_r0wait = mb.add_firmware(.{
        .name = "usbd-placement-group-past-r0wait",
        .target = low_r0wait,
        .optimize = .ReleaseSmall,
        .root_source_file = b.path("src/usbd_log_rule.zig"),
    });
    past_r0wait.exe.root_module.addOptions("usbd_log_rule_case", log_rule_case(b, false, .debug, .info, .info));
    past_r0wait.exe.root_module.unwind_tables = .none;
    past_r0wait.exe.expect_errors = .{ .contains = "CH32V USBD path requires the placed group to end inside R0WAIT" };
    _ = past_r0wait.exe.getEmittedBin(); // Exercise the linker rather than a compile-only probe.
    test_step.dependOn(&past_r0wait.exe.step);

    for ([_]struct { name: []const u8, own_log_fn: bool, log_level: std.log.Level, usb_ctrl: std.log.Level, usb_cdc: std.log.Level, diagnostic: ?[]const u8 }{
        .{ .name = "usbd-log-rule-ctrl-debug", .own_log_fn = true, .log_level = .info, .usb_ctrl = .debug, .usb_cdc = .info, .diagnostic = "USBD log-level rule: scope usb_ctrl logs at debug on the USBD path; set it quieter in log_scope_levels, or use microzig.no_op_log" },
        .{ .name = "usbd-log-rule-cdc-debug", .own_log_fn = true, .log_level = .info, .usb_ctrl = .info, .usb_cdc = .debug, .diagnostic = "USBD log-level rule: scope usb_cdc logs at debug on the USBD path; set it quieter in log_scope_levels, or use microzig.no_op_log" },
        .{ .name = "usbd-log-rule-no-op-log", .own_log_fn = false, .log_level = .debug, .usb_ctrl = .debug, .usb_cdc = .debug, .diagnostic = null },
    }) |case| {
        const fw = mb.add_firmware(.{
            .name = case.name,
            .target = qtpy,
            .optimize = .ReleaseSmall,
            .root_source_file = b.path("src/usbd_log_rule.zig"),
        });
        fw.exe.root_module.addOptions("usbd_log_rule_case", log_rule_case(b, case.own_log_fn, case.log_level, case.usb_ctrl, case.usb_cdc));
        fw.exe.root_module.unwind_tables = .none;
        if (case.diagnostic) |diagnostic| fw.exe.expect_errors = .{ .contains = diagnostic };
        _ = fw.exe.getEmittedBin();
        test_step.dependOn(&fw.exe.step);
    }
}

fn log_rule_case(b: *std.Build, own_log_fn: bool, log_level: std.log.Level, usb_ctrl: std.log.Level, usb_cdc: std.log.Level) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption(bool, "own_log_fn", own_log_fn);
    // By name: an option of an enum type becomes a new enum, not `std.log.Level`.
    options.addOption([]const u8, "log_level", @tagName(log_level));
    options.addOption([]const u8, "usb_ctrl", @tagName(usb_ctrl));
    options.addOption([]const u8, "usb_cdc", @tagName(usb_cdc));
    return options;
}

const Example = struct {
    target: *const microzig.Target,
    name: []const u8,
    file: []const u8,
    network: bool = false,
    fat: bool = false,
    compile_only: bool = false,
    /// Runs behind the UF2 loader, which the build also installs.
    uf2: bool = false,
};
