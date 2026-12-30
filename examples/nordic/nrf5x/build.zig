const std = @import("std");
const microzig = @import("microzig");

const whole_binding = @import("src/whole_multiply_binding.zig");
const TrngMode = whole_binding.TrngMode;

/// The qualification record of the CC310 whole multiplication for OpenThread
/// (docs/design/nrf-cc310.md, Whole multiplication for OpenThread, Binding and Qualification):
/// at most one entry per build key, each what one run of the KAT image measured under exactly
/// that key, naming the board and self-test in a comment. Only the image binding reads it.
const whole_multiply_record = [_]whole_binding.Entry{
    // XIAO nRF52840 Sense, cc310_kat: both modes qualify.
    .{ .optimize = .small, .cc310_trng = .off, .secret_max_us = 132_526, .public_max_us = 132_085 },
    // XIAO nRF52840 Sense, cc310_kat: both modes qualify.
    .{ .optimize = .small, .cc310_trng = .harvest, .secret_max_us = 130_078, .public_max_us = 129_734 },
    // XIAO nRF52840 Sense, cc310_kat: both modes qualify.
    .{ .optimize = .small, .cc310_trng = .collect, .secret_max_us = 131_955, .public_max_us = 131_606 },
};

const MicroBuild = microzig.MicroBuild(.{
    .nrf5x = true,
});

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const coex_154_only = b.option(bool, "coex-154-only", "Build the coexistence traffic workload with only IEEE 802.15.4") orelse false;
    const enhanced_selftest_ble = b.option(bool, "enhanced-selftest-ble", "Enable BLE in the enhanced 802.15.4 self-test") orelse false;
    const rcp_uart = b.option(bool, "rcp-uart", "Use UARTE instead of USB CDC for the OpenThread RCP") orelse false;
    const cc310_p256 = b.option(bool, "cc310-p256", "Use the CC310 P-256 backend in the BLE bench images") orelse false;
    const cc310_trng = b.option(TrngMode, "cc310-trng", "Use the CC310 TRNG in the BLE and Thread bench images") orelse .off;
    const cc310_harvest_selection = b.option(bool, "cc310-harvest-selection", "Measure every candidate kind in cc310_timing with -Dcc310-trng=harvest") orelse false;
    const cc310_invert_selection = b.option(bool, "cc310-invert-selection", "Find the least passing inversion slice count in cc310_timing and the CC310 P-256 self-test") orelse false;
    if (cc310_harvest_selection and cc310_invert_selection)
        @panic("cc310-harvest-selection and cc310-invert-selection require separate builds");
    const cc310_invert_units = b.option(usize, "cc310-invert-units", "Candidate inversion slice count for CC310 timing, provider, and BLE gate images");
    if (cc310_invert_units) |count| {
        if (count < 1 or count > 382) @panic("cc310-invert-units must be in 1..382");
    }
    if (cc310_harvest_selection and cc310_trng != .harvest)
        @panic("cc310-harvest-selection requires -Dcc310-trng=harvest");
    const cc310_ot_p256 = b.option(bool, "cc310-ot-p256", "Use CC310 point arithmetic in the OpenThread CLI") orelse false;
    const cc310_ot_sha256 = b.option(bool, "cc310-ot-sha256", "Use CC310 streaming SHA-256 in the OpenThread CLI") orelse false;
    const maybe_example = b.option([]const u8, "example", "only build matching examples");

    const radio_interface = b.createModule(.{
        .root_source_file = b.path("../../../drivers/src/base/IEEE802154_Radio.zig"),
        .target = b.graph.host,
    });
    const selftest = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/selftest/ieee802154.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "radio_interface", .module = radio_interface }},
    }) });
    const test_step = b.step("test", "Run host tests, firmware compile-error checks and the application HAL compile test");
    test_step.dependOn(&b.addRunArtifact(selftest).step);
    if (b.graph.host.result.os.tag == .linux) {
        const offline = b.addSystemCommand(&.{"bash"});
        offline.addFileArg(b.path("test_no_openthread.sh"));
        offline.addArg(b.graph.zig_exe);
        offline.setCwd(b.path(""));
        test_step.dependOn(&offline.step);
    }

    const spinel_uart = b.dependency("example_support", .{}).path("spinel_uart.zig");
    const framing_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = spinel_uart,
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(framing_tests).step);
    const rcp_uart_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/openthread_rcp_uart.zig"),
        .target = b.graph.host,
    }) });
    rcp_uart_tests.root_module.addAnonymousImport("spinel_uart", .{ .root_source_file = spinel_uart });
    test_step.dependOn(&b.addRunArtifact(rcp_uart_tests).step);
    const reset_reason = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/openthread_reset_reason.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(reset_reason).step);
    const raw_delivery_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/selftest/cc310_raw_delivery.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(raw_delivery_tests).step);
    const gate_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/selftest/ble_gate_window.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(gate_tests).step);
    const join_gate_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/join_gate.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(join_gate_tests).step);
    whole_binding.check_record(&whole_multiply_record);
    for ([_][]const u8{
        "src/whole_multiply_binding.zig",
        "src/cc310_multiply.zig",
        "src/selftest/whole_qualification_rules.zig",
        "src/selftest/welch.zig",
    }) |path| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = b.graph.host,
            .optimize = optimize,
        }) });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
    const coex_checks = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/selftest/coex_evidence.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(coex_checks).step);
    for ([_][]const u8{ "blank_sector", "pdm_slots" }) |name| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/selftest/{s}.zig", .{name})),
            .target = b.graph.host,
        }) });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
    for ([_][]const u8{ "change_log", "color_wheel", "commands", "fifo_order", "handover", "light_steps", "loudness", "menu", "pad_reading", "probe", "probe_log", "reset_cause", "stream_stats", "terminal", "tone_detector", "tones", "touch_stats" }) |name| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/circuit_playground_bluefruit/{s}.zig", .{name})),
            .target = b.graph.host,
        }) });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
    const coex_pass_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/selftest/coex_pass.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(coex_pass_tests).step);

    const bootloader_request_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.dependency("example_support", .{}).path("bootloader_request.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(bootloader_request_tests).step);

    // Keep the interface and its shared IMU types inside one test module root.
    const imu_test_sources = b.addWriteFiles();
    _ = imu_test_sources.addCopyDirectory(b.path("../../../drivers/src/base"), "base", .{});
    _ = imu_test_sources.addCopyDirectory(b.path("../../../drivers/src/imu"), "imu", .{});
    const imu_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = imu_test_sources.add("imu-tests.zig", "test { _ = @import(\"base/IMU.zig\"); }"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(imu_tests).step);

    const mz_dep = b.dependency("microzig", .{});
    const mb = MicroBuild.init(b, mz_dep) orelse return;

    test_step.dependOn(&b.addRunArtifact(radio_plan_tests(b, mz_dep)).step);

    // Compile a freestanding application test with the normal MicroZig modules.
    const application = mb.add_firmware(.{
        .name = "nrf52832-application-test",
        .target = mb.ports.nrf5x.chips.nrf52832,
        .optimize = optimize,
        .root_source_file = b.path("src/application_compile_test.zig"),
    });
    test_step.dependOn(&b.addTest(.{
        .root_module = application.exe.root_module,
        .test_runner = .{
            .path = b.addWriteFiles().add("compile_only_runner.zig",
                \\pub const std_options = @import("microzig").std_options(.{});
                \\pub fn main() void {}
            ),
            .mode = .simple,
        },
        .emit_object = true,
    }).step);

    const circuit_playground_bluefruit = mb.ports.nrf5x.boards.adafruit.circuit_playground_bluefruit;
    const nrf52840_dongle = mb.ports.nrf5x.boards.nordic.nrf52840_dongle;
    const nrf52840_mdk = mb.ports.nrf5x.boards.nordic.nrf52840_mdk;
    const pca10040 = mb.ports.nrf5x.boards.nordic.pca10040;
    const microbit_v1 = mb.ports.nrf5x.boards.bbc.microbit_v1;
    const microbit_v2 = mb.ports.nrf5x.boards.bbc.microbit_v2;
    const nice_nano = mb.ports.nrf5x.boards.nicekeyboards.nice_nano;
    const xiao_nrf52840_sense = mb.ports.nrf5x.boards.seeed.xiao_nrf52840_sense;

    for ([_][]const u8{ "ble_without_target", "private_ble_bindings" }, [_][]const u8{
        "no module named 'nrf_sdc' available within module 'hal'",
        "'nrf_sdc' is not marked 'pub'",
    }) |name, expected| {
        const invalid = mb.add_firmware(.{
            .name = name,
            .target = xiao_nrf52840_sense,
            .optimize = optimize,
            .root_source_file = b.path(b.fmt("src/compile_error/{s}.zig", .{name})),
        });
        invalid.exe.expect_errors = .{ .contains = expected };
        test_step.dependOn(&invalid.exe.step);
    }

    add_ble_ownership_tests(b, mb, test_step, xiao_nrf52840_sense, optimize);
    const link_test = b.step("test-ble-link", "Check the nRF52840 BLE self-test ELF symbols");
    const configure_link = b.option(bool, "configure-ble-link-test", "Resolve Nordic dependencies for test-ble-link") orelse false;
    if (!configure_link) {
        const missing_option = b.addFail("Run zig build test-ble-link -Dconfigure-ble-link-test=true");
        link_test.dependOn(&missing_option.step);
    } else {
        // LLD links a soft-float archive into a hard-float image without an
        // error. Only the hard-float archives record this attribute.
        const archives = mb.ports.nrf5x.ble_archives(xiao_nrf52840_sense) orelse return;
        for (archives) |archive| {
            const attributes = b.addSystemCommand(&.{ "llvm-readelf", "--arch-specific" });
            attributes.addFileArg(archive);
            attributes.expectStdOutMatch("Description: AAPCS VFP\n");
            link_test.dependOn(&attributes.step);
        }
    }

    const available_examples = [_]Example{
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_attitude", .file = "src/attitude.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_imu_mount_check", .file = "src/imu_mount_check.zig" },

        .{ .target = circuit_playground_bluefruit, .name = "circuit_playground_bluefruit_red_led", .file = "src/circuit_playground_bluefruit/red_led.zig" },
        .{ .target = circuit_playground_bluefruit, .name = "circuit_playground_bluefruit_usb_cdc", .file = "src/usb_cdc.zig" },
        .{ .target = circuit_playground_bluefruit, .name = "circuit_playground_bluefruit_controls", .file = "src/circuit_playground_bluefruit/controls.zig" },
        .{ .target = circuit_playground_bluefruit, .name = "circuit_playground_bluefruit_analog_sensors", .file = "src/circuit_playground_bluefruit/analog_sensors.zig" },
        .{ .target = circuit_playground_bluefruit, .name = "circuit_playground_bluefruit_microphone", .file = "src/circuit_playground_bluefruit/microphone.zig" },
        .{ .target = circuit_playground_bluefruit, .name = "circuit_playground_bluefruit_flash_reader", .file = "src/circuit_playground_bluefruit/flash_reader.zig" },
        .{ .target = circuit_playground_bluefruit, .name = "circuit_playground_bluefruit_accelerometer", .file = "src/circuit_playground_bluefruit/accelerometer.zig" },
        .{ .target = circuit_playground_bluefruit, .name = "circuit_playground_bluefruit_neopixels", .file = "src/circuit_playground_bluefruit/neopixels.zig" },
        .{ .target = circuit_playground_bluefruit, .name = "circuit_playground_bluefruit_speaker", .file = "src/circuit_playground_bluefruit/speaker.zig" },
        .{ .target = circuit_playground_bluefruit, .name = "circuit_playground_bluefruit_voice_recorder", .file = "src/circuit_playground_bluefruit/voice_recorder.zig" },
        .{ .target = circuit_playground_bluefruit, .name = "circuit_playground_bluefruit_touch", .file = "src/circuit_playground_bluefruit/touch.zig" },
        .{ .target = circuit_playground_bluefruit, .name = "circuit_playground_bluefruit_hardware_probe", .file = "src/circuit_playground_bluefruit/hardware_probe.zig" },
        .{ .target = circuit_playground_bluefruit, .name = "circuit_playground_bluefruit_selftest", .file = "src/selftest/circuit_playground.zig" },

        .{ .target = nrf52840_dongle, .name = "nrf52840_dongle_blinky", .file = "src/blinky.zig" },

        .{ .target = nrf52840_mdk, .name = "nrf52840_mdk_blinky", .file = "src/blinky.zig" },
        .{ .target = nrf52840_mdk, .name = "nrf52840_mdk_uart", .file = "src/uart.zig" },
        .{ .target = nrf52840_mdk, .name = "nrf52840_mdk_i2c_bus_scan", .file = "src/i2c_bus_scan.zig" },
        .{ .target = nrf52840_mdk, .name = "nrf52840_mdk_i2c_accel", .file = "src/i2c_accel.zig" },
        .{ .target = nrf52840_mdk, .name = "nrf52840_mdk_i2c_hall_effect", .file = "src/i2c_hall_effect.zig" },
        .{ .target = nrf52840_mdk, .name = "nrf52840_mdk_i2c_position_sensor", .file = "src/i2c_position_sensor.zig" },
        .{ .target = nrf52840_mdk, .name = "nrf52840_mdk_i2c_temp", .file = "src/i2c_temp.zig" },
        .{ .target = nrf52840_mdk, .name = "nrf52840_mdk_rtt_log", .file = "src/rtt_log.zig" },
        .{ .target = nrf52840_mdk, .name = "nrf52840_mdk_semihosting", .file = "src/semihosting.zig" },
        .{ .target = nrf52840_mdk, .name = "nrf52840_mdk_spi_master", .file = "src/spi_master.zig" },
        .{ .target = nrf52840_mdk, .name = "nrf52840_mdk_usb_hid", .file = "src/usb_hid.zig" },
        .{ .target = nrf52840_mdk, .name = "nrf52840_mdk_usb_cdc", .file = "src/usb_cdc.zig" },

        .{ .target = pca10040, .name = "pca10040_blinky", .file = "src/blinky.zig" },
        .{ .target = pca10040, .name = "pca10040_uart", .file = "src/uart.zig" },
        .{ .target = pca10040, .name = "pca10040_i2c_bus_scan", .file = "src/i2c_bus_scan.zig" },
        .{ .target = pca10040, .name = "pca10040_i2c_temp", .file = "src/i2c_temp.zig" },
        .{ .target = pca10040, .name = "pca10040_spi_master", .file = "src/spi_master.zig" },

        .{ .target = microbit_v1, .name = "microbit_v1_display", .file = "src/microbit/display.zig" },
        .{ .target = microbit_v2, .name = "microbit_v2_display", .file = "src/microbit/display.zig" },

        // A UF2 image for a flash region that starts behind a SoftDevice, at 0x26000.
        .{ .target = nice_nano, .name = "nice_nano_uart", .file = "src/uart.zig" },

        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_kv_store_reset", .file = "src/kv_store_reset.zig" },

        // UF2 images for the flash behind the board's SoftDevice S140 v7, at 0x27000.
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_blinky", .file = "src/blinky.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_usb_cdc", .file = "src/usb_cdc.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_imu_stream", .file = "src/imu_stream.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_probe", .file = "src/xiao_probe.zig" },
        // Bench probe for the EP0 task / SETUP race; run with scripts/usb/usbd_ep0_probe.py.
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_usbd_ep0_probe", .file = "src/usbd_ep0_probe.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_harness", .file = "src/selftest/harness_check.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_harness_min", .file = "src/selftest/harness_min.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_fallback_hang", .file = "src/selftest/fallback_hang.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_timing", .file = "src/selftest/timing.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_fpu", .file = "src/selftest/fpu.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_storage", .file = "src/selftest/storage.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_analog", .file = "src/selftest/analog.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_sense", .file = "src/selftest/sense.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_ieee802154_sniffer", .file = "src/ieee802154_sniffer.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_openthread_cli", .file = "src/openthread_cli.zig", .thread = true },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_openthread_rcp", .file = "src/openthread_rcp.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_ieee802154", .file = "src/selftest/ieee802154.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_ieee802154_passive", .file = "src/selftest/ieee802154_passive.zig" },
        .{
            .target = xiao_nrf52840_sense,
            .name = "xiao_nrf52840_sense_selftest_ieee802154_enhanced",
            .file = "src/selftest/ieee802154_enhanced.zig",
            .with_ble = enhanced_selftest_ble,
        },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_ieee802154_timed_peer", .file = "src/selftest/ieee802154_timed_peer.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_ieee802154_rail_peer", .file = "src/selftest/ieee802154_rail_peer.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_ieee802154_events_peer", .file = "src/selftest/ieee802154_events_peer.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_ieee802154_mg24_peer", .file = "src/selftest/ieee802154_mg24_peer.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_cc310_timing", .file = "src/selftest/cc310_timing.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_cc310_fault", .file = "src/selftest/cc310_fault.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_cc310_kat", .file = "src/openthread_cli.zig", .thread = true, .cc310_kat = true },
        // Bench aid: other data in the Thread settings region, so that the next Thread image
        // shows its QSPI erase prompt.
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_cc310_settings_foreign", .file = "src/cc310_settings_foreign.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_cc310_thread_ble", .file = "src/openthread_cli.zig", .thread = true, .with_ble = true },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_cc310_thread_coex_qualification", .file = "src/openthread_cli.zig", .thread = true, .with_ble = true, .coex_qualification = true },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_cc310_trng", .file = "src/selftest/cc310_trng.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_cc310_trng_ble", .file = "src/selftest/cc310_trng.zig", .with_ble = true },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_cc310_trng_raw", .file = "src/selftest/cc310_trng.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_cc310_trng_fail_collect", .file = "src/selftest/cc310_trng.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_cc310_trng_fail_harvest", .file = "src/selftest/cc310_trng.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_p256", .file = "src/selftest/p256.zig" },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_ble", .file = "src/selftest/ble.zig", .with_ble = true },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_coex", .file = "src/coex.zig", .with_ble = true },
        .{
            .target = xiao_nrf52840_sense,
            .name = if (coex_154_only) "xiao_nrf52840_sense_selftest_coex_154_only" else "xiao_nrf52840_sense_selftest_coex",
            .file = "src/selftest/coex.zig",
            .with_ble = !coex_154_only,
        },
        .{ .target = xiao_nrf52840_sense, .name = "xiao_nrf52840_sense_selftest_ble_gate", .file = "src/selftest/ble_gate.zig", .with_ble = true },
    };

    const crypto_size = b.step("crypto-size", "Print Thread and control image flash, RAM and private ECP sizes");
    var collect_only_match: ?[]const u8 = null;
    var has_buildable_match = false;
    for (available_examples) |example| {
        const is_rcp = std.mem.endsWith(u8, example.name, "openthread_rcp");
        if (is_rcp and maybe_example == null and !rcp_uart) continue;
        const selected = if (maybe_example) |pattern| std.mem.containsAtLeast(u8, example.name, 1, pattern) else true;
        // These two board runs exercise the production .collect configuration.
        // The no-radio calibration image is available before costs are known.
        if (cc310_trng != .collect and (std.mem.endsWith(u8, example.name, "_cc310_trng_ble") or
            std.mem.endsWith(u8, example.name, "_cc310_trng_fail_collect")))
        {
            if (selected) collect_only_match = example.name;
            continue;
        }
        has_buildable_match = has_buildable_match or selected;
        const check_link = example.with_ble and configure_link;
        if (!selected and !check_link) continue;

        // OpenThread built for debugging does not fit the chip.
        const fw_optimize = if (example.thread and optimize == .debug) .small else optimize;

        // `add_firmware` basically works like addExecutable, but takes a
        // `microzig.Target` for target instead of a `std.zig.CrossTarget`.
        //
        // The target will convey all necessary information on the chip,
        // cpu and potentially the board as well.
        const fw = mb.add_firmware(.{
            .name = example.name,
            .target = if (example.with_ble) mb.ports.nrf5x.with_ble(example.target) orelse return else example.target,
            .optimize = fw_optimize,
            .root_source_file = b.path(example.file),
        });

        if (std.mem.eql(u8, example.file, "src/selftest/coex.zig")) {
            const options = b.addOptions();
            options.addOption(bool, "ieee802154_only", coex_154_only);
            fw.exe.root_module.addOptions("coex_options", options);
        }
        if (std.mem.eql(u8, example.file, "src/selftest/ieee802154_enhanced.zig")) {
            const options = b.addOptions();
            options.addOption(bool, "ble", enhanced_selftest_ble);
            fw.exe.root_module.addOptions("enhanced_options", options);
        }
        if (std.mem.eql(u8, example.file, "src/attitude.zig")) {
            const fusion = b.dependencyLazy("fusion", .{ .target = fw.exe.root_module.resolved_target.?, .optimize = fw_optimize }) catch return;
            const fusion_module = fusion.module("fusion");
            fusion_module.addImport("drivers", fw.core_mod.import_table.get("drivers").?);
            fw.exe.root_module.addImport("fusion", fusion_module);
        }
        const lines = b.createModule(.{
            .root_source_file = b.dependency("example_support", .{}).path("lines.zig"),
        });
        if (example.thread) {
            const point_steps = example.with_ble or example.cc310_kat or cc310_ot_p256;
            const cli_join_gate = example.with_ble and !example.coex_qualification;
            const hardware_sha = example.cc310_kat or cc310_ot_sha256;
            const binding = whole_binding.bind(&whole_multiply_record, .{
                .point_steps = point_steps,
                .kat = example.cc310_kat,
                .key = .{ .optimize = fw_optimize, .cc310_trng = cc310_trng },
            });
            const options = b.addOptions();
            options.addOption(bool, "kat", example.cc310_kat);
            options.addOption(bool, "ble", example.with_ble);
            options.addOption(bool, "cli_join_gate", cli_join_gate);
            options.addOption(bool, "coex_qualification", example.coex_qualification);
            options.addOption(bool, "point_steps", point_steps);
            options.addOption(bool, "hardware_sha", hardware_sha);
            options.addOption(TrngMode, "cc310_trng", cc310_trng);
            options.addOption(?u32, "secret_max_us", binding.secret_max_us);
            options.addOption(?u32, "public_max_us", binding.public_max_us);
            fw.exe.root_module.addOptions("thread_crypto_options", options);
            // The whole multiplication's job, without the HAL's BLE module around it.
            const job_source = "../../../port/nordic/nrf5x/src/hal/radio/ble/";
            const job_files = b.addWriteFiles();
            _ = job_files.addCopyFile(b.path(job_source ++ "p256_job.zig"), "p256_job.zig");
            fw.exe.root_module.addImport("cc310_job", b.createModule(.{
                .root_source_file = job_files.addCopyFile(b.path(job_source ++ "cc310_job.zig"), "cc310_job.zig"),
            }));
            const openthread = b.dependencyLazy("openthread", .{
                .target = fw.exe.root_module.resolved_target.?,
                .optimize = fw_optimize,
                .role = .ftd,
                .commissioner = true,
                .cli = true,
                .crypto_steps = point_steps,
                .crypto_multiply = binding.holds_mode(),
                .crypto_sha_hardware = hardware_sha,
                .cli_join_gate = cli_join_gate,
                .bench_drbg = example.coex_qualification,
                .crypto_self_test = example.cc310_kat,
                .crypto_reference = example.cc310_kat,
            }) catch return;
            fw.add_app_import("openthread", openthread.module("openthread"), .{ .depend_on_microzig = true });
            fw.add_app_import("openthread_console", b.createModule(.{
                .root_source_file = b.dependency("example_support", .{}).path("openthread_console.zig"),
                .imports = &.{.{ .name = "lines", .module = lines }},
            }), .{});
        }
        if (is_rcp) {
            fw.exe.root_module.addAnonymousImport("spinel_uart", .{ .root_source_file = spinel_uart });
            const openthread = b.dependencyLazy("openthread", .{
                .target = fw.exe.root_module.resolved_target.?,
                .optimize = fw_optimize,
                .role = .rcp,
            }) catch return;
            fw.add_app_import("openthread", openthread.module("openthread"), .{ .depend_on_microzig = true });
            const options = b.addOptions();
            options.addOption(bool, "uart", rcp_uart);
            fw.exe.root_module.addOptions("rcp_options", options);
        }
        if (std.mem.endsWith(u8, example.name, "ieee802154_timed_peer")) {
            fw.exe.root_module.addImport("ieee802154_timed_peer", b.createModule(.{
                .root_source_file = b.dependency("example_support", .{}).path("ieee802154_timed_peer.zig"),
            }));
        }
        if (std.mem.endsWith(u8, example.name, "ieee802154_rail_peer")) {
            fw.exe.root_module.addImport("rail_ack_plan", b.createModule(.{
                .root_source_file = b.path("../../silabs/efr32/src/rail_ack_plan.zig"),
            }));
        }
        if (std.mem.endsWith(u8, example.name, "ieee802154_events_peer")) {
            fw.exe.root_module.addImport("rail_events_plan", b.createModule(.{
                .root_source_file = b.path("../../silabs/efr32/src/rail_events_plan.zig"),
            }));
        }
        if (std.mem.endsWith(u8, example.name, "ieee802154_mg24_peer")) {
            fw.exe.root_module.addImport("ieee802154_selftest_plan", b.createModule(.{
                .root_source_file = b.path("../../silabs/efr32/src/ieee802154_selftest/plan.zig"),
                .imports = &.{.{ .name = "microzig", .module = fw.core_mod }},
            }));
        }
        if (std.mem.endsWith(u8, example.name, "kv_store_reset")) {
            fw.exe.root_module.addImport("kv_store_reset_workload", b.createModule(.{
                .root_source_file = b.dependency("example_support", .{}).path("kv_store_reset_workload.zig"),
                .imports = &.{.{ .name = "microzig", .module = fw.core_mod }},
            }));
        }

        const cdc_console = b.createModule(.{
            .root_source_file = b.path("src/cdc_console.zig"),
            .imports = &.{
                .{ .name = "microzig", .module = fw.core_mod },
                .{ .name = "lines", .module = lines },
            },
        });
        fw.exe.root_module.addImport("cdc_console", cdc_console);
        if (example.target == circuit_playground_bluefruit) {
            fw.exe.root_module.addImport("bootloader_request", b.createModule(.{
                .root_source_file = b.dependency("example_support", .{}).path("bootloader_request.zig"),
            }));
            fw.exe.root_module.addImport("circuit_playground", b.createModule(.{
                .root_source_file = b.path("src/circuit_playground_bluefruit/support.zig"),
                .imports = &.{.{ .name = "microzig", .module = fw.core_mod }},
            }));
        }
        if (std.mem.eql(u8, example.file, "src/selftest/sense.zig")) {
            fw.exe.root_module.addImport("imu_stream", b.createModule(.{
                .root_source_file = b.path("src/imu_stream.zig"),
                .imports = &.{
                    .{ .name = "microzig", .module = fw.core_mod },
                    .{ .name = "cdc_console", .module = cdc_console },
                },
            }));
        }
        const p256_selftest = std.mem.eql(u8, example.file, "src/selftest/p256.zig");
        const cc310_timing = std.mem.eql(u8, example.file, "src/selftest/cc310_timing.zig");
        if (p256_selftest or cc310_timing or std.mem.eql(u8, example.file, "src/selftest/ble_gate.zig")) {
            const options = b.addOptions();
            options.addOption(bool, "cc310_p256", cc310_p256 or cc310_invert_units != null or (p256_selftest and cc310_invert_selection));
            options.addOption(?usize, "invert_units", cc310_invert_units);
            options.addOption(TrngMode, "cc310_trng", cc310_trng);
            if (cc310_timing or p256_selftest) {
                options.addOption(bool, "invert_selection", cc310_invert_selection);
                options.addOption(bool, "harvest_selection", cc310_harvest_selection);
            }
            fw.exe.root_module.addOptions("cc310_options", options);
        }
        if (p256_selftest or cc310_timing) {
            // Keep MPSL off for the timing image. Zig assigns the originals to
            // the HAL module even with BLE disabled, so give their standalone
            // module its own paths without maintaining a second implementation.
            const source = "../../../port/nordic/nrf5x/src/hal/radio/ble/";
            const files = b.addWriteFiles();
            const crypto = files.addCopyFile(b.path(source ++ "crypto.zig"), "crypto.zig");
            _ = files.addCopyFile(b.path(source ++ "entropy.zig"), "entropy.zig");
            _ = files.addCopyFile(b.path(source ++ "p256_job.zig"), "p256_job.zig");
            _ = files.addCopyFile(b.path(source ++ "cc310_job.zig"), "cc310_job.zig");
            fw.exe.root_module.addImport("nrf_ble_crypto", b.createModule(.{
                .root_source_file = crypto,
                .imports = &.{.{ .name = "microzig", .module = fw.core_mod }},
            }));
        }

        if (std.mem.eql(u8, example.file, "src/selftest/cc310_trng.zig")) {
            const options = b.addOptions();
            options.addOption(bool, "ble", example.with_ble);
            options.addOption(bool, "raw", std.mem.endsWith(u8, example.name, "_raw"));
            const harvest_failure = std.mem.endsWith(u8, example.name, "_fail_harvest");
            options.addOption(bool, "failure", harvest_failure or std.mem.endsWith(u8, example.name, "_fail_collect"));
            options.addOption(bool, "harvest_failure", harvest_failure);
            fw.exe.root_module.addOptions("trng_bench_options", options);
        }
        if (check_link) {
            const elf = fw.exe.getEmittedBin();
            const defined = b.addSystemCommand(&.{ "llvm-nm", "--defined-only", "--extern-only", "--format=bsd" });
            defined.addFileArg(elf);
            defined.expectStdOutMatch(" T mpsl_init\n");
            defined.expectStdOutMatch(" T sdc_enable\n");
            link_test.dependOn(&defined.step);

            const undefined_symbols = b.addSystemCommand(&.{ "llvm-nm", "--undefined-only" });
            undefined_symbols.addFileArg(elf);
            undefined_symbols.expectStdOutEqual("");
            link_test.dependOn(&undefined_symbols.step);
        }
        if (!selected) continue;
        if (example.thread or is_rcp or std.mem.eql(u8, example.name, "xiao_nrf52840_sense_blinky")) {
            const sizes = b.addSystemCommand(&.{"python3"});
            sizes.addFileArg(b.path("crypto_size.py"));
            sizes.addArg(example.name);
            sizes.addFileArg(fw.exe.getEmittedBin());
            crypto_size.dependOn(&sizes.step);
        }

        // `install_firmware()` is the MicroZig pendant to `Build.installArtifact()`
        // and allows installing the firmware as a typical firmware file.
        //
        // This will also install into `$prefix/firmware` instead of `$prefix/bin`.
        mb.install_firmware(fw, .{});

        // For debugging, we also always install the firmware as an ELF file
        mb.install_firmware(fw, .{ .format = .elf });
    }
    if (!has_buildable_match) {
        if (collect_only_match) |name| {
            const failure = b.addFail(b.fmt("{s} requires -Dcc310-trng=collect", .{name}));
            b.getInstallStep().dependOn(&failure.step);
        }
    }
}

const Example = struct {
    target: *const microzig.Target,
    name: []const u8,
    file: []const u8,
    with_ble: bool = false,
    thread: bool = false,
    cc310_kat: bool = false,
    coex_qualification: bool = false,
};

const OwnershipCase = enum {
    available,
    linked,
    rng_fill,
    temp_init,
    temp_read,
    nvmc_write,
    nvmc_erase,
    hfxo_start,
    hfxo_stop,
    lfclk_start,
    lfclk_stop,
    lfclk_calibrate,
    lfclk_set_source,
    lfclk_get_source,
    ieee802154_config_type,
    ieee802154_cca_mode,
    ieee802154_error,
    ieee802154_ed_level,
    ieee802154_deinit,
    ieee802154_configure,
    ieee802154_interface,
    ieee802154_radio_interrupt,
    time_init,
    time_start_ble,
    timer0,
    rtc1,
};

/// Host tests of what this port's peer image shares with the EFR32MG24 self-test
/// of the IEEE 802.15.4 driver.
fn radio_plan_tests(b: *std.Build, mz_dep: *std.Build.Dependency) *std.Build.Step.Compile {
    const config = b.addOptions();
    config.addOption(bool, "asserts", true);
    const drivers = b.createModule(.{ .root_source_file = mz_dep.path("drivers/src/root.zig") });
    drivers.addOptions("config", config);
    return b.addTest(.{
        .name = "ieee802154-selftest-plan",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("../../silabs/efr32/src/ieee802154_selftest/plan.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "microzig", .module = b.createModule(.{
                .root_source_file = b.addWriteFiles().add("microzig.zig", "pub const drivers = @import(\"drivers\");"),
                .imports = &.{.{ .name = "drivers", .module = drivers }},
            }) }},
        }),
    });
}

fn add_ble_ownership_tests(
    b: *std.Build,
    mb: *MicroBuild,
    test_step: *std.Build.Step,
    target: *const microzig.Target,
    optimize: std.builtin.OptimizeMode,
) void {
    // These compile checks exercise the resource guards without enabling startup vectors.
    const bindings = b.createModule(.{ .root_source_file = b.addWriteFiles().add("nrf_sdc.zig", "") });
    var hal = target.hal.?;
    const imports = b.allocator.alloc(std.Build.Module.Import, hal.imports.len + 1) catch @panic("out of memory");
    @memcpy(imports[0..hal.imports.len], hal.imports);
    imports[hal.imports.len] = .{ .name = "nrf_sdc", .module = bindings };
    hal.imports = imports;
    const ownership_target = target.derive(.{ .hal = hal });

    for (std.enums.values(OwnershipCase)) |case| {
        if (case == .linked) continue;
        const fw = add_ble_test_firmware(b, mb, ownership_target, optimize, case);
        const expected: ?[]const u8 = switch (case) {
            .available, .linked => null,
            .rng_fill => "hal.rng.fill is unavailable with hal.ble",
            .temp_init => "hal.temp.init is unavailable with hal.ble",
            .temp_read => "hal.temp.read is unavailable with hal.ble",
            .nvmc_write => "hal.nvmc.Region.write_word is unavailable with hal.ble",
            .nvmc_erase => "hal.nvmc.Region.erase_page is unavailable with hal.ble",
            .hfxo_start => "hal.clocks.hfxo.start is unavailable with hal.ble",
            .hfxo_stop => "hal.clocks.hfxo.stop is unavailable with hal.ble",
            .lfclk_start => "hal.clocks.lfclk.start is unavailable with hal.ble",
            .lfclk_stop => "hal.clocks.lfclk.stop is unavailable with hal.ble",
            .lfclk_calibrate => "hal.clocks.lfclk.calibrate is unavailable with hal.ble",
            .lfclk_set_source => "hal.clocks.lfclk.set_source is unavailable with hal.ble",
            .lfclk_get_source => "hal.clocks.lfclk.get_source is unavailable with hal.ble",
            .ieee802154_config_type => "has no member named 'Config'",
            .ieee802154_cca_mode => "has no member named 'CcaMode'",
            .ieee802154_error => "has no member named 'Error'",
            .ieee802154_ed_level => "has no member named 'ed_level'",
            .ieee802154_deinit => "has no member named 'Radio'",
            .ieee802154_configure => "has no member named 'Radio'",
            .ieee802154_interface => "has no member named 'Radio'",
            .ieee802154_radio_interrupt => "hal.ieee802154.radio_interrupt is unavailable with hal.ble",
            .time_init => "has no member named 'init'",
            .time_start_ble => "has no member named 'start_ble'",
            .timer0 => "has no member named 'timer0'",
            .rtc1 => "has no member named 'rtc1'",
        };
        if (expected) |message| fw.exe.expect_errors = .{ .contains = message };
        test_step.dependOn(&fw.exe.step);
    }
}

fn add_ble_test_firmware(
    b: *std.Build,
    mb: *MicroBuild,
    target: *const microzig.Target,
    optimize: std.builtin.OptimizeMode,
    case: OwnershipCase,
) *MicroBuild.Firmware {
    const fw = mb.add_firmware(.{
        .name = b.fmt("ble_ownership_{s}", .{@tagName(case)}),
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/compile_error/ble_ownership.zig"),
    });
    const options = b.addOptions();
    options.addOption(OwnershipCase, "case", case);
    fw.exe.root_module.addOptions("ownership_test", options);
    return fw;
}
