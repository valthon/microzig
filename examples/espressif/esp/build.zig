const std = @import("std");
const microzig = @import("microzig");

const SmpRole = @import("src/selftest_ble_smp_connection.zig").Role;
const SmpMethod = @import("src/selftest_ble_smp_connection.zig").Method;
const thread_commissioning = @import("src/thread_commissioning_protocol.zig");
const ecc_binding = @import("src/ecc_binding.zig");

/// The qualification record of the ECC whole multiplication for OpenThread
/// (docs/design/esp-openthread.md §9): at most one entry per build key, each the `public` cost
/// one run of the `openthread_ecc_kat` image measured under exactly that key and the chip revision
/// it names, naming the board in a comment. Only the image binding reads it; an image whose key
/// has no entry binds no `public` requests.
const esp_whole_multiply_record = [_]ecc_binding.Entry{
    // One entry for each qualifying run, after a comment that names its board.
    // ESP32-H2-Zero, ESP32-H2 v1.2: the `public` mode qualifies.
    .{ .chip = .esp32_h2, .optimize = .small, .revision = 102, .public_max_us = 283_128 },
    // XIAO ESP32-C6, ESP32-C6 v0.1: the `public` mode qualifies.
    .{ .chip = .esp32_c6, .optimize = .small, .revision = 1, .public_max_us = 320_783 },
};

/// The secret qualification record (`src/ecc_secret_record.zig`, which states its rules).
const esp_secret_record = @import("src/ecc_secret_record.zig").entries;

/// The policies a secret entry can name (`ecc_binding.record_error` refuses `none`).
const recorded_policies = [_]ecc_binding.Policy{ .blinded, .blinded_secure, .secure_only };

const MicroBuild = microzig.MicroBuild(.{
    .esp = true,
});

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const s31_dma_guard_fault = b.option(bool, "s31_dma_guard_fault", "Run the terminal core-1 DMA handle misuse scenario") orelse false;
    const s31_peripheral_guard_fault = b.option(bool, "s31_peripheral_guard_fault", "Run the terminal core-1 peripheral lease misuse scenario") orelse false;
    const s31_rtos_fault = b.option(bool, "s31_rtos_fault", "Run the terminal core-1 RTOS misuse scenario") orelse false;
    const s31_startup = b.option(enum { normal, withheld_ack, delayed_acceptance, fault_before_acceptance, preempted_launch }, "s31_startup", "Select the S31 startup qualification scenario") orelse .normal;
    const sleep_report = b.option(enum { oled, beacon }, "sleep_report", "C3 sleep reporter on GPIO5/6 (default oled)") orelse .oled;
    const exfat = b.option(bool, "exfat", "Enable exFAT in the P4 SD card example") orelse false;
    const raw_test = b.option(bool, "raw_test", "Write and restore the final two SD blocks") orelse false;
    const p4_board = b.option(enum { v1_4, v1_5 }, "p4_board", "P4 board revision and console (default v1_5 USB)") orelse .v1_5;
    const p4_revision = b.option(enum { v1, v3 }, "p4_revision", "ESP32-P4 silicon family (default v3)") orelse .v3;
    const systimer_guard_off = b.option(bool, "systimer_guard_off", "Disable the SYSTIMER guard in compile_wifi") orelse false;
    const maybe_example = b.option([]const u8, "example", "only build matching examples");
    const app_partition_size = b.option(u32, "app_partition_size", "App slot size in bytes for ESP image-boot images, from a custom partition table (default: the ESP-IDF single-app factory slot)");
    if (app_partition_size) |size| if (size == 0 or size % 0x1000 != 0)
        std.process.fatal("-Dapp_partition_size must be a nonzero multiple of the 4 KiB flash sector", .{});
    const coex_elf = b.step("coex-elf", "Install selected IEEE 802.15.4 coexistence ELFs for inspection");
    const nvs_test_table_offset = b.option(u32, "nvs-test-table-offset", "active bootloader partition-table offset for the H2 destructive NVS self-test");
    const flash_test_table_offset = b.option(u32, "flash-test-table-offset", "active bootloader partition-table offset for the destructive flash self-test");
    const h2_flash_test_table_offset = b.option(u32, "h2-flash-test-table-offset", "H2 override for the flash self-test partition-table offset");
    const station_ssid = b.option([]const u8, "wifi_ssid", "Wi-Fi station SSID for tcp_server and Wi-Fi self-tests");
    const wifi_ssid = station_ssid orelse "SSID";
    const timed_pair_connected = b.option(bool, "timed_pair_connected", "Add a connected Wi-Fi or BLE load to timed pair self-tests (ESP32-C6 only)") orelse false;
    const wifi_password = b.option([]const u8, "wifi_password", "Wi-Fi station passphrase for tcp_server and Wi-Fi self-tests") orelse "";
    // Names of hal.radio.wifi.AuthMethod; the station joins no AP weaker than this.
    const wifi_auth = b.option([]const u8, "wifi_auth", "Weakest AP auth the station accepts, a hal.radio.wifi.AuthMethod name (default: wpa2_personal with a passphrase, none without)") orelse
        if (wifi_password.len != 0) "wpa2_personal" else "none";
    // tcp_server (also imported by selftest_wifi_lifecycle) validates this
    // with std.meta.stringToEnum(AuthMethod, ...). Keep the enum as the only
    // source of accepted names instead of maintaining a second list here. The
    // one exception is a name the enum has but the port rejects: a station
    // threshold of wpa3_personal is error.InvalidConfig at run time, so fail
    // the build instead.
    if (std.mem.eql(u8, wifi_auth, "wpa3_personal"))
        std.process.fatal("-Dwifi_auth=wpa3_personal: the ESP Wi-Fi supplicant has no SAE (WPA3)", .{});
    if (wifi_password.len == 0 and !std.mem.eql(u8, wifi_auth, "none"))
        std.process.fatal("-Dwifi_auth={s} needs -Dwifi_password", .{wifi_auth});
    const expected_mac_text = b.option([]const u8, "expected_mac", "selftest_c6_core: the board's efuse MAC (aa:bb:cc:dd:ee:ff); unset reports SKIP");
    const ble_scan_seconds = b.option(u32, "ble_scan_seconds", "BLE observer scan duration (1..3600 seconds)") orelse 10;
    if (ble_scan_seconds == 0 or ble_scan_seconds > 3600) @panic("ble_scan_seconds must be in 1..3600");
    const antenna = b.option(Antenna, "antenna", "Antenna the XIAO ESP32C6 radio examples select (default internal)") orelse .internal;
    const coex_ble_first = b.option(bool, "coex_ble_first", "selftest_coex_wifi_ble: start BLE before Wi-Fi (default Wi-Fi first)") orelse false;
    const zw_first = b.option(bool, "coex_ieee802154_first", "Start IEEE 802.15.4 before its coexistence peer") orelse false;
    const coex_run = b.option(u8, "coex_run", "Run tag for IEEE 802.15.4 coexistence evidence") orelse 1;
    const coex_qualify = b.option(bool, "coex_qualify", "Score every active link against its qualification limits") orelse false;
    const coex_wifi_peer = b.option([]const u8, "coex_wifi_peer", "Wi-Fi echo address as IPv4:port");
    const coex_ble_peer = b.option([]const u8, "coex_ble_peer", "BLE echo peer public address (aa:bb:cc:dd:ee:ff)");
    const coex_ieee802154_peer = b.option(u16, "coex_ieee802154_peer", "IEEE 802.15.4 peer short address");
    const coex_start_order = b.option(enum { zwb, zbw, wzb, wbz, bzw, bwz }, "coex_start_order", "Triple start order (z=802.15.4, w=Wi-Fi, b=BLE)") orelse .wbz;
    const coex_ble_echo = b.option(bool, "coex_ble_echo", "Echo IEEE 802.15.4 coexistence notification tags from the BLE peer") orelse false;
    const coex_154_peer = b.option(bool, "coex_154_peer", "Enable the IEEE 802.15.4 coex exchange in bench_turnaround peer mode") orelse false;
    const coex_wifi_echo = b.option(bool, "coex_wifi_echo", "Enable the UDP probe echo in the SoftAP peer") orelse false;
    const coex_bench_peer = b.option(CoexPeer, "coex_bench_peer", "Select the coex bench companion (wifi_ble is available in bench_coex_shared_reset)");
    const coex_cpu_mhz = b.option(enum { @"48", @"64", @"96" }, "coex_cpu_mhz", "ESP32-H2 coexistence images: CPU clock in MHz (default 96); the ESP32-C6 ones run at 160") orelse .@"96";
    const coex_post_claim_failure = b.option(bool, "coex_post_claim_failure", "Exercise BLE post-claim startup failure in the admission bench") orelse false;
    const coex_admission_after_deinit = b.option(bool, "coex_admission_after_deinit", "Cold-start a peer after portable Deinit in the admission bench") orelse false;
    const coex_admission_quarantine = b.option(bool, "coex_admission_quarantine", "Inject failed portable reset readback in the admission bench") orelse false;
    const coex_isolation = b.option(enum { contended, ieee802154_only, wifi_only, ble_only }, "coex_isolation", "Characterize all selected links or one link in isolation") orelse .contended;
    const coex_fault = b.option(enum { off, live, join, readback }, "coex_fault", "Inject a coexistence fail-stop bench fault") orelse .off;
    if (coex_fault == .live and coex_isolation != .contended)
        std.process.fatal("-Dcoex_fault=live requires -Dcoex_isolation=contended", .{});
    const coex_public_temperature = b.option(bool, "coex_public_temperature", "Keep public ownership of TSENS in the register bench and in the ESP32-H2 admission bench") orelse true;
    const coex_inject_mask_us = b.option(u32, "coex_inject_mask_us", "bench_coex_shared_reset: spin this long under the interrupt mask once in every parked reset, after the pulse and before restore, or before every pulse with -Dcoex_inject_before_pulse (default 0, off)") orelse 0;
    const coex_fault_record = b.option(bool, "coex_fault_record", "coexistence benches: keep the 802.15.4 fault record (default true). Without it our own ACK is stopped as fast as in an ordinary image") orelse true;
    const coex_fault_record_cost = b.option(bool, "coex_fault_record_cost", "coexistence benches: count the 802.15.4 fault record's per-frame cost in CPU cycles and print it at the end of the run") orelse false;
    const coex_fault_record_inject = b.option(bool, "coex_fault_record_inject", "coexistence pair self-tests: end the scored traffic with one TX the 802.15.4 terminal watchdog faults, and print the fault record; other images ignore it") orelse false;
    const coex_irq_load = b.option(bool, "coex_irq_load", "selftest_coex_wifi_ieee802154: measure the 802.15.4 interrupt load beside Wi-Fi instead of scoring traffic; needs a UDP echo peer") orelse false;
    const coex_inject_before_pulse = b.option(bool, "coex_inject_before_pulse", "bench_coex_shared_reset: spin before every reset pulse (twice in a BLE start) instead of once after the pulse, before restore") orelse false;
    const gate_peer_central = b.option(bool, "ble_gate_peer_central", "Run the pairing gate peer as central (run 2)") orelse false;
    const smp_role = b.option(SmpRole, "smp_role", "SMP self-test role (default auto)") orelse .auto;
    const smp_method = b.option(SmpMethod, "smp_method", "SMP self-test pairing method (default just_works)") orelse .just_works;
    const smp_peer_text = b.option([]const u8, "smp_peer_address", "SMP peer public address (aa:bb:cc:dd:ee:ff)");
    const smp_peer_address: ?u48 = if (smp_peer_text) |text| parse_mac(text) orelse
        std.process.fatal("invalid smp_peer_address: expected aa:bb:cc:dd:ee:ff", .{}) else null;
    const ble_peer_name = b.option([]const u8, "ble_peer_name", "BLE central peer advertised name") orelse "H2-PEER";
    if (ble_peer_name.len == 0 or ble_peer_name.len > 31) @panic("ble_peer_name must be 1..31 bytes");
    const thread_dataset = dataset_option(b, "thread_dataset", "thread_ble_commissioner: the active dataset it writes, as hex TLVs (default: a fixed test network)") orelse test_network;
    const thread_dataset_2 = dataset_option(b, "thread_dataset_2", "thread_ble_commissioner: a second active dataset, for every other connection") orelse "";
    const thread_ping_ms = b.option(u32, "thread_ping_ms", "thread_ble_commissioner: time between two reads of the state (10..60000, default 100)") orelse 100;
    if (thread_ping_ms < 10 or thread_ping_ms > 60_000) std.process.fatal("-Dthread_ping_ms must be in 10..60000", .{});
    const thread_reconnect_s = b.option(u32, "thread_reconnect_s", "thread_ble_commissioner: disconnect and connect again after this many seconds (default 0, stay connected)") orelse 0;
    const softap_ssid = b.option([]const u8, "softap_ssid", "SoftAP SSID (1..32 bytes)") orelse "microzig-softap";
    const softap_password = b.option([]const u8, "softap_password", "SoftAP WPA2 passphrase (8..63 printable ASCII bytes)") orelse "microzig-demo";
    if (softap_ssid.len == 0 or softap_ssid.len > 32)
        std.process.fatal("SoftAP SSID must be 1..32 bytes", .{});
    if (softap_password.len < 8 or softap_password.len > 63)
        std.process.fatal("SoftAP passphrase must be 8..63 printable ASCII bytes", .{});
    for (softap_password) |ch| {
        if (ch < 32 or ch > 126) std.process.fatal("SoftAP passphrase must be printable ASCII", .{});
    }
    const api_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/zigbee_api_selftest_logic.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    const zigbee_fault_log_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/zigbee_fault_log.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    const dhcp_dep = b.dependency("dhcp_server", .{});
    const dhcp_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = dhcp_dep.path("src/root.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    const test_step = b.step("test", "Run ESP example tests");
    const rsa_tests = b.step("test-rsa", "Test the RSA driver on the registers of each chip");
    test_step.dependOn(&b.addRunArtifact(api_tests).step);
    test_step.dependOn(&b.addRunArtifact(zigbee_fault_log_tests).step);
    const standalone_identity = b.step("test-standalone-154-identity", "Verify standalone 802.15.4 image identity against a chosen base");
    const standalone_identity_base = b.option([]const u8, "standalone_identity_base", "Base Git revision for the standalone 802.15.4 identity gate (required for this step)");
    const standalone_identity_historical = b.option([]const u8, "standalone_identity_historical", "Also compare this historical revision in the standalone 802.15.4 identity gate");
    // The loops that install standalone 802.15.4 images add `--example` and `--image` arguments.
    const standalone_identity_check: ?*std.Build.Step.Run = if (standalone_identity_base) |base| blk: {
        const check = b.addSystemCommand(&.{"python3"});
        check.addFileArg(b.path("scripts/check_standalone_154_identity.py"));
        check.addArgs(&.{ "--zig", b.graph.zig_exe, "--base", base });
        if (standalone_identity_historical) |revision|
            check.addArgs(&.{ "--historical", revision });
        standalone_identity.dependOn(&check.step);
        break :blk check;
    } else blk: {
        standalone_identity.dependOn(&b.addFail("test-standalone-154-identity requires -Dstandalone_identity_base=<rev>").step);
        break :blk null;
    };
    // Images with no installed example: the identity script builds this step
    // in each revision and compares the ELFs it installs.
    const identity_elf_probes = b.step("identity-elf-probes", "Install the ELF-only images of the standalone 802.15.4 identity gate");
    const ownership_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/s31_ownership_trace_test.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(ownership_tests).step);
    const qualification_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/coex_qualification.zig"),
            .target = b.graph.host,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(qualification_tests).step);
    test_step.dependOn(&b.addRunArtifact(dhcp_tests).step);
    const systimer_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/systimer.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(systimer_tests).step);
    const compact_format_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/compact_format.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(compact_format_tests).step);
    const espnow_protocol_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/selftest_espnow_protocol.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(espnow_protocol_tests).step);
    const smp_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/selftest_ble_smp_connection.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(smp_tests).step);
    const hci_event_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/selftest_ble_hci_event.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(hci_event_tests).step);
    // The 802.15.4 bench verdict oracles and the commissioning protocol are std-only, so their tests
    // run on the host; the firmware images that import them exclude test blocks.
    for ([_][]const u8{
        "src/bench_close_sweep.zig",
        "src/bench_cca_occupied.zig",
        "src/bench_timing_verdict.zig",
        "src/energy_scan_verdict.zig",
        "src/rng_rank.zig",
        "src/thread_commissioning_protocol.zig",
        "src/timed_launch_verdict.zig",
        "src/timed_pair_verdict.zig",
        "src/timed_rxafter_verdict.zig",
        "src/usj_hold_loss.zig",
        "src/ecc_multiply.zig",
        "src/ecc_binding.zig",
        "src/ecc_secret_record.zig",
        "src/ecc_kat_rules.zig",
        "src/ecc_feasibility_rules.zig",
        "src/sha_kat_rules.zig",
    }) |path| {
        const oracle_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = b.graph.host,
            .optimize = optimize,
        }) });
        test_step.dependOn(&b.addRunArtifact(oracle_tests).step);
    }
    const timed_peer_host = b.createModule(.{
        .root_source_file = b.dependency("example_support", .{}).path("ieee802154_timed_peer.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = timed_peer_host })).step);
    const lines_module = b.createModule(.{
        .root_source_file = b.dependency("example_support", .{}).path("lines.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lines_module })).step);
    const openthread_console_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.dependency("example_support", .{}).path("openthread_console.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{.{ .name = "lines", .module = lines_module }},
    }) });
    test_step.dependOn(&b.addRunArtifact(openthread_console_tests).step);
    const coex_udp_loss_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/selftest_coex_udp_loss.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(coex_udp_loss_tests).step);
    const lwip_host = b.createModule(.{ .root_source_file = b.path("src/lwip/test/lwip.zig") });
    const esp_host = b.createModule(.{ .root_source_file = b.path("src/lwip/test/microzig.zig") });
    esp_host.addImport("lwip", lwip_host);
    const lwip_host_options = b.addOptions();
    lwip_host_options.addOption([]const u8, "ssid", "test");
    lwip_host_options.addOption([]const u8, "password", "");
    lwip_host_options.addOption([]const u8, "auth", "none");
    const lwip_host_antenna = b.addOptions();
    lwip_host_antenna.addOption(Antenna, "antenna", .internal);
    const lwip_host_coex = b.addOptions();
    lwip_host_coex.addOption(bool, "ble_first", false);
    const lwip_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/lwip_tests.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    lwip_tests.root_module.addImport("microzig", esp_host);
    lwip_tests.root_module.addImport("lwip", lwip_host);
    lwip_tests.root_module.addOptions("wifi_options", lwip_host_options);
    lwip_tests.root_module.addOptions("antenna_options", lwip_host_antenna);
    lwip_tests.root_module.addOptions("coex_options", lwip_host_coex);
    test_step.dependOn(&b.addRunArtifact(lwip_tests).step);
    const expected_mac: ?u48 = if (expected_mac_text) |text| parse_mac(text) orelse
        std.process.fatal("-Dexpected_mac={s}: expected six hex bytes separated by ':'", .{text}) else null;

    const mz_dep = b.dependency("microzig", .{});
    const host_drivers = mz_dep.builder.dependency("drivers", .{ .target = b.graph.host, .optimize = optimize }).module("drivers");
    for ([_][]const u8{
        "src/ieee802154_longest_frame.zig",
        "src/timed_ack_verdict.zig",
        "src/timed_gaps_verdict.zig",
        "src/timed_rxafter_exchange_test.zig",
    }) |path| {
        const frame_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "drivers", .module = host_drivers },
                .{ .name = "ieee802154_timed_peer", .module = timed_peer_host },
            },
        }) });
        test_step.dependOn(&b.addRunArtifact(frame_tests).step);
    }
    const core_lock_panics = b.addTest(.{
        .name = "lwip-core-lock-panics",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lwip_core_lock_panic_test.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "microzig", .module = esp_host },
                .{ .name = "lwip", .module = lwip_host },
            },
        }),
        .test_runner = .{
            .path = mz_dep.path("port/espressif/esp/src/hal/radio/stop_panic_runner.zig"),
            .mode = .simple,
        },
    });
    for ([_][]const u8{
        "lwIP core lock assertion rejects an unlocked mutex",
        "lwIP core lock assertion rejects another task's lock",
        "lwIP core lock assertion rejects ISR context",
    }) |case| {
        const run = b.addRunArtifact(core_lock_panics);
        run.addArgs(&.{ case, "lwIP core lock is not held by the calling task" });
        test_step.dependOn(&run.step);
    }

    const mb = MicroBuild.init(b, mz_dep) orelse return;

    // Link real H2 archive symbols and compile the shared PHY clock path.
    // This probe is a build dependency only and is never run or installed.
    const h2_blobs_probe = mb.add_firmware(.{
        .name = "h2-blobs-link-test",
        .target = mb.ports.esp.chips.esp32_h2,
        .optimize = .ReleaseSmall,
        .root_source_file = b.path("src/h2_blobs_link_test.zig"),
    });
    h2_blobs_probe.exe.getEmittedBin().addStepDependencies(test_step);

    const h2_drivers_probe = mb.add_firmware(.{
        .name = "h2-drivers-link-test",
        .target = mb.ports.esp.chips.esp32_h2,
        .optimize = .ReleaseSmall,
        .root_source_file = b.path("src/h2_drivers_link_test.zig"),
    });
    h2_drivers_probe.exe.getEmittedBin().addStepDependencies(test_step);

    const p4_negative_sources = b.addWriteFiles();
    for ([_][]const u8{ "i2c", "radio", "rtos", "timer", "spi" }) |api| {
        const unsupported = mb.add_firmware(.{
            .name = b.fmt("p4-unsupported-{s}", .{api}),
            .target = mb.ports.esp.chips.esp32_p4,
            .optimize = .ReleaseSmall,
            .root_source_file = p4_negative_sources.add(b.fmt("{s}.zig", .{api}), b.fmt(
                \\comptime {{ _ = @import("microzig").hal.{s}; }}
            , .{api})),
        });
        unsupported.exe.expect_errors = .{ .contains = b.fmt("hal.{s} is not ported to ESP32-P4", .{api}) };
        test_step.dependOn(&unsupported.exe.step);
    }

    const h2_negative_sources = b.addWriteFiles();
    for ([_][]const u8{
        "radio.wifi",
        "radio.espnow",
        "radio.ieee802154",
        "radio.Radios",
        "radio.coex_enabled",
        "radio.InitError",
        "radio.SharedHeap",
        "radio.AttachError",
        "radio.attach_shared_heap",
        "radio.init",
        "radio.deinit",
        "radio.coex_semaphore_stats",
        "radio.read_mac",
        "radio.interrupt_handler",
    }) |api| {
        const h2_unsupported = mb.add_firmware(.{
            .name = b.fmt("h2-unsupported-{s}", .{api}),
            .target = mb.ports.esp.chips.esp32_h2,
            .optimize = .ReleaseSmall,
            .root_source_file = h2_negative_sources.add(b.fmt("{s}.zig", .{api}), b.fmt(
                \\comptime {{ _ = @import("microzig").hal.{s}; }}
            , .{api})),
        });
        h2_unsupported.exe.expect_errors = .{ .contains = b.fmt("hal.{s} is not ported to ESP32-H2", .{api}) };
        test_step.dependOn(&h2_unsupported.exe.step);
    }

    const s31_negative_sources = b.addWriteFiles();
    const s31_conflicts = [_]struct { name: []const u8, options: []const u8, diagnostic: []const u8 }{
        .{ .name = "core0-slot", .options = ".interrupts = .{ .interrupt30 = .{ .c = handler } }, .hal = .{ .multicore = .{ .enable = true } },", .diagnostic = "core0 doorbell slot conflicts with handler" },
        .{ .name = "core1-slot", .options = ".hal = .{ .multicore = .{ .enable = true }, .core1_interrupts = .{ .interrupt30 = .{ .c = handler } } },", .diagnostic = "core1 doorbell slot conflicts with handler" },
        .{ .name = "rtos-source", .options = ".hal = .{ .multicore = .{ .enable = true }, .rtos = .{ .enable = true, .cpu_interrupt = .cpu_interrupt_0 } },", .diagnostic = "multicore reserves FROM_CPU_0 and FROM_CPU_1 for doorbells" },
        .{ .name = "logger-source", .options = ".hal = .{ .multicore = .{ .enable = true }, .usb_serial_jtag_log_pend = .cpu_interrupt_1 },", .diagnostic = "multicore doorbell conflicts with USB logger source" },
        .{ .name = "core1-rtos", .options = ".hal = .{ .multicore = .{ .enable = true }, .core1_interrupts = .{ .interrupt12 = m.hal.rtos.interrupt_handler } },", .diagnostic = "core1 cannot install the core0 RTOS interrupt handler" },
        .{ .name = "core1-rtos-cast", .options = ".hal = .{ .multicore = .{ .enable = true }, .core1_interrupts = .{ .interrupt12 = .{ .c = @ptrCast(m.hal.rtos.interrupt_handler.naked) } } },", .diagnostic = "core1 cannot install the core0 RTOS interrupt handler" },
        .{ .name = "core1-exception-rtos", .options = ".hal = .{ .multicore = .{ .enable = true }, .core1_interrupts = .{ .Exception = m.hal.rtos.interrupt_handler } },", .diagnostic = "core1 cannot install the core0 RTOS interrupt handler" },
        .{ .name = "core1-usb", .options = ".hal = .{ .multicore = .{ .enable = true }, .core1_interrupts = .{ .interrupt12 = .{ .c = m.hal.usb_serial_jtag.interrupt_handler } } },", .diagnostic = "core1 cannot install the core0 USB logger interrupt handler" },
        .{ .name = "core1-usb-cast", .options = ".hal = .{ .multicore = .{ .enable = true }, .core1_interrupts = .{ .interrupt12 = .{ .naked = @ptrCast(&m.hal.usb_serial_jtag.interrupt_handler) } } },", .diagnostic = "core1 cannot install the core0 USB logger interrupt handler" },
        .{ .name = "core1-exception-usb", .options = ".hal = .{ .multicore = .{ .enable = true }, .core1_interrupts = .{ .Exception = .{ .c = m.hal.usb_serial_jtag.interrupt_handler } } },", .diagnostic = "core1 cannot install the core0 USB logger interrupt handler" },
    };
    for (s31_conflicts) |conflict| {
        const fixture = mb.add_firmware(.{
            .name = b.fmt("s31-conflict-{s}", .{conflict.name}),
            .target = mb.ports.esp.chips.esp32_s31,
            .optimize = .ReleaseSmall,
            .root_source_file = s31_negative_sources.add(b.fmt("conflict-{s}.zig", .{conflict.name}), b.fmt("{s}{s}{s}", .{
                "const m = @import(\"microzig\");\npub const microzig_options: m.Options = .{ .cpu = .{ .interrupt_stack = .{ .enable = true } },",
                conflict.options,
                "};\ncomptime { m.export_startup(); }\nfn handler(_: *m.cpu.TrapFrame) callconv(.c) void {}\npub fn main() void {}\n",
            })),
        });
        fixture.exe.expect_errors = .{ .contains = conflict.diagnostic };
        test_step.dependOn(&fixture.exe.step);
    }
    const guard_conflicts = .{
        .{ "c3", mb.ports.esp.chips.esp32_c3, "", "", "hal.systimer_guard .on requires ESP32-C6" },
        .{ "h2", mb.ports.esp.chips.esp32_h2, "", "", "hal.systimer_guard .on requires ESP32-C6" },
        .{ "no-rtos", mb.ports.esp.chips.esp32_c6, "", "", "hal.systimer_guard .on requires the RTOS" },
        .{ "lp-companion", mb.ports.esp.chips.esp32_c6, "pub const lp_deep_companion = true;", ".rtos = .{ .enable = true }, .lp_companion_descriptor = .{},", "hal.systimer_guard .on conflicts with the LP core companion" },
    };
    inline for (guard_conflicts) |conflict| {
        const fixture = mb.add_firmware(.{
            .name = b.fmt("systimer-guard-{s}", .{conflict[0]}),
            .target = conflict[1],
            .optimize = .ReleaseSmall,
            .root_source_file = s31_negative_sources.add(b.fmt("systimer-guard-{s}.zig", .{conflict[0]}), b.fmt(
                \\const m = @import("microzig");
                \\{s}
                \\pub const microzig_options: m.Options = .{{ .hal = .{{ .systimer_guard = .on, {s} }} }};
                \\comptime {{ m.export_startup(); }}
                \\pub fn main() void {{}}
            , .{ conflict[2], conflict[3] })),
        });
        fixture.exe.expect_errors = .{ .contains = conflict[4] };
        test_step.dependOn(&fixture.exe.step);
    }
    const s31_wrapped_entries = mb.add_firmware(.{
        .name = "s31-wrapped-primary-entries",
        .target = mb.ports.esp.chips.esp32_s31,
        .optimize = .ReleaseSmall,
        .root_source_file = s31_negative_sources.add("wrapped-primary-entries.zig",
            \\const m = @import("microzig");
            \\pub const panic = m.panic;
            \\pub const std_options = m.std_options(.{ .logFn = m.hal.usb_serial_jtag.logger.log });
            \\pub const microzig_options: m.Options = .{
            \\    .cpu = .{ .interrupt_stack = .{ .enable = true } },
            \\    .hal = .{ .multicore = .{ .enable = true }, .core1_interrupts = .{
            \\        .interrupt12 = .{ .c = wrapped_logger },
            \\        .interrupt13 = .{ .naked = wrapped_rtos },
            \\        .interrupt14 = .{ .naked = wrapped_reset },
            \\    } },
            \\};
            \\comptime { m.export_startup(); }
            \\fn wrapped_logger(frame: *m.cpu.TrapFrame) callconv(.c) void {
            \\    m.hal.usb_serial_jtag.interrupt_handler(frame);
            \\}
            \\fn wrapped_rtos() callconv(.naked) void {
            \\    asm volatile ("tail %[target]" : : [target] "i" (m.hal.rtos.interrupt_handler.naked));
            \\}
            \\fn wrapped_reset() callconv(.naked) void {
            \\    asm volatile ("tail _start");
            \\}
            \\pub fn main() void {}
        ),
    });
    test_step.dependOn(&s31_wrapped_entries.exe.step);
    for ([_][]const u8{"radio"}) |api| {
        const unsupported = mb.add_firmware(.{
            .name = b.fmt("s31-unsupported-{s}", .{api}),
            .target = mb.ports.esp.chips.esp32_s31,
            .optimize = .ReleaseSmall,
            .root_source_file = s31_negative_sources.add(b.fmt("{s}.zig", .{api}), b.fmt(
                \\comptime {{ _ = @import("microzig").hal.{s}; }}
            , .{api})),
        });
        unsupported.exe.expect_errors = .{ .contains = b.fmt("hal.{s} is not ported to ESP32-S31", .{api}) };
        test_step.dependOn(&unsupported.exe.step);
    }

    for ([_]u8{ 29, 41, 62, 64 }) |pin| {
        const invalid_pad = mb.add_firmware(.{
            .name = b.fmt("s31-invalid-gpio-{d}", .{pin}),
            .target = mb.ports.esp.chips.esp32_s31,
            .optimize = .ReleaseSmall,
            .root_source_file = s31_negative_sources.add(b.fmt("gpio{d}.zig", .{pin}), b.fmt(
                \\comptime {{ _ = @import("microzig").hal.gpio.num({d}); }}
            , .{pin})),
        });
        invalid_pad.exe.expect_errors = .{ .contains = "GPIO number is not bonded to an ESP32-S31 pad" };
        test_step.dependOn(&invalid_pad.exe.step);
    }

    const mixed_ble_source = h2_negative_sources.add("h2_ble_ieee802154.zig",
        \\const microzig = @import("microzig");
        \\pub const microzig_options: microzig.Options = .{
        \\    .hal = .{ .radio = .{ .radios = .{ .wifi = false, .ble = true, .ieee802154 = true } } },
        \\};
        \\comptime { microzig.export_startup(); }
        \\pub fn main() void {}
    );
    for ([_]bool{ false, true }) |portable| {
        const invalid_ble = mb.add_firmware(.{
            .name = if (portable) "h2-ble-with-portable-ieee802154" else "h2-ble-with-ieee802154",
            .target = if (portable)
                mb.ports.esp.with_portable_ieee802154(mb.ports.esp.chips.esp32_h2)
            else
                mb.ports.esp.with_ble(mb.ports.esp.chips.esp32_h2),
            .optimize = .ReleaseSmall,
            .root_source_file = mixed_ble_source,
        });
        invalid_ble.exe.expect_errors = .{ .contains = "ESP32-H2 BLE and IEEE 802.15.4 together require with_portable_ieee802154_coex" };
        test_step.dependOn(&invalid_ble.exe.step);
    }

    const stock_ble_source = h2_negative_sources.add("h2_ble_without_archives.zig",
        \\const microzig = @import("microzig");
        \\pub const microzig_options: microzig.Options = .{
        \\    .hal = .{ .radio = .{ .radios = .{ .wifi = false, .ble = true } } },
        \\};
        \\comptime { microzig.export_startup(); }
        \\pub fn main() void {}
    );
    const stock_ble = mb.add_firmware(.{
        .name = "h2-ble-without-archives",
        .target = mb.ports.esp.chips.esp32_h2,
        .optimize = .ReleaseSmall,
        .root_source_file = stock_ble_source,
    });
    stock_ble.exe.expect_errors = .{ .contains = "no module named 'esp-h2-ble-archives' available within module 'hal'" };
    test_step.dependOn(&stock_ble.exe.step);

    const stock_c6_ble = mb.add_firmware(.{
        .name = "c6-ble-without-opt-in",
        .target = mb.ports.esp.chips.esp32_c6,
        .optimize = .ReleaseSmall,
        .root_source_file = stock_ble_source,
    });
    stock_c6_ble.exe.expect_errors = .{ .contains = "no module named 'with_ble' available within module 'hal'" };
    test_step.dependOn(&stock_c6_ble.exe.step);

    // The preferred artifact format can change without changing the boot layout.
    const esp = mb.ports.esp;

    const c3_retained_accessor = b.addWriteFiles().add("c3_retained_accessor.zig",
        \\const mz = @import("microzig");
        \\pub const panic = mz.panic;
        \\pub const std_options = mz.std_options(.{});
        \\comptime { mz.export_startup(); }
        \\var retained: u32 linksection(mz.hal.sleep.retained_section()) = undefined;
        \\pub fn main() void { const value: *volatile u32 = &retained; value.* = 1; }
    );
    const c3_retained_raw = b.addWriteFiles().add("c3_retained_raw.zig",
        \\const mz = @import("microzig");
        \\pub const panic = mz.panic;
        \\pub const std_options = mz.std_options(.{});
        \\comptime { mz.export_startup(); }
        \\var retained: u32 linksection(".rtc.noinit.fixture") = undefined;
        \\pub fn main() void { const value: *volatile u32 = &retained; value.* = 1; }
    );
    for ([_]*const microzig.Target{
        esp.chips.esp32_c3, esp.chips.esp32_c3_direct_boot, esp.chips.esp32_c3_flashless,
    }, 0..) |stock, layout| {
        for ([_]std.Build.LazyPath{ c3_retained_accessor, c3_retained_raw }, 0..) |source, fixture| {
            const fw = mb.add_firmware(.{
                .name = b.fmt("c3-stock-rtc-{d}-{d}", .{ layout, fixture }),
                .target = stock,
                .root_source_file = source,
                .optimize = .ReleaseSmall,
            });
            _ = fw.exe.getEmittedBin();
            fw.exe.expect_errors = .{ .contains = if (fixture == 0)
                "has no member named 'retained_section'"
            else
                "C3 RTC data requires with_c3_deep_sleep on the image boot target" };
            test_step.dependOn(&fw.exe.step);
        }
    }
    const c3_contract = b.addSystemCommand(&.{"python3"});
    c3_contract.addFileArg(esp.chips.esp32_c3.dep.path("tools/test_c3_sleep_contract.py"));
    test_step.dependOn(&c3_contract.step);

    const c3_deep = esp.with_c3_deep_sleep(esp.chips.esp32_c3);
    const c3_checker = b.addExecutable(.{
        .name = "check-c3-sleep-fixtures",
        .root_module = b.createModule(.{
            .root_source_file = mz_dep.path("port/espressif/esp/tools/check_ram_placement.zig"),
            .target = b.graph.host,
        }),
    });
    const c3_ram_fixtures = b.step("test-c3-sleep-ram", "Check linked C3 flash-reference fixtures");
    for (0..6) |kind| {
        const fw = mb.add_firmware(.{
            .name = b.fmt("c3-sleep-flash-fixture-{d}", .{kind}),
            .target = c3_deep,
            .root_source_file = b.path("src/c3_sleep_ram_fixture.zig"),
            .optimize = .ReleaseSmall,
        });
        fw.exe.link_emit_relocs = true;
        const options = b.addOptions();
        options.addOption(usize, "kind", kind);
        fw.exe.root_module.addOptions("fixture", options);
        const run = b.addRunArtifact(c3_checker);
        run.addFileArg(fw.exe.getEmittedBin());
        run.addArg("--c3-sleep");
        run.expectExitCode(1);
        run.expectStdErrMatch(switch (kind) {
            3 => "forms an address within 2 KiB of flash",
            4 => "unresolved AUIPC",
            5 => "callback hal.sleep_c3_deep.request is outside RAM code",
            else => "references flash",
        });
        test_step.dependOn(&run.step);
        c3_ram_fixtures.dependOn(&run.step);
    }
    const c3_checked = mb.add_firmware(.{
        .name = "c3-rtc-checked",
        .target = c3_deep,
        .root_source_file = c3_retained_accessor,
        .optimize = .ReleaseSmall,
    });
    const c3_generated = c3_checked.core_mod.import_table.get("chip").?;
    const c3_host = c3_recording_bus(b, c3_generated.root_source_file.?, mz_dep.path("drivers/src/root.zig"));
    const c3_host_module = b.createModule(.{
        .root_source_file = mz_dep.path("port/espressif/esp/src/hal/sleep_c3_deep.zig"),
        .target = b.graph.host,
    });
    const c3_host_options = b.addOptions();
    c3_host_options.addOption(bool, "enabled", true);
    c3_host_module.addOptions("c3-deep-sleep", c3_host_options);
    c3_host_module.addImport("microzig", c3_host);
    c3_host_module.addImport("shared-registers", b.createModule(.{
        .root_source_file = mz_dep.path("port/espressif/esp/src/shared_registers.zig"),
    }));
    const c3_host_run = b.addRunArtifact(b.addTest(.{ .root_module = c3_host_module }));
    test_step.dependOn(&c3_host_run.step);
    const panic_runner: std.Build.Step.Compile.TestRunner = .{
        .path = mz_dep.path("port/espressif/esp/src/hal/test_panic_runner.zig"),
        .mode = .simple,
    };
    const c3_clock_panic = b.addRunArtifact(b.addTest(.{ .root_module = c3_host_module, .test_runner = panic_runner }));
    c3_clock_panic.addArg("C3 clock change during an RSA operation panics before any write");
    test_step.dependOn(&c3_clock_panic.step);
    const c3_sleep_tests = b.step("test-c3-sleep", "Run C3 sleep against a recording register backend");
    c3_sleep_tests.dependOn(&c3_host_run.step);
    c3_sleep_tests.dependOn(&c3_clock_panic.step);

    const c3_bench_api = b.createModule(.{
        .root_source_file = mz_dep.path("port/espressif/esp/src/hal/sleep_c3_api.zig"),
    });
    const c3_bench_host = c3_recording_bus(b, c3_generated.root_source_file.?, mz_dep.path("drivers/src/root.zig"));
    c3_bench_api.addImport("microzig", c3_bench_host);
    c3_bench_api.addImport("shared-registers", c3_host_module.import_table.get("shared-registers").?);
    c3_bench_api.addOptions("c3-deep-sleep", c3_host_options);
    c3_bench_host.addImport("bench-sleep-api", c3_bench_api);
    const c3_bench_test = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/selftest_sleep_c3_deep.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "microzig", .module = c3_bench_host }},
        }),
    }));
    test_step.dependOn(&c3_bench_test.step);
    b.step("test-c3-bench", "Exercise the C3 bench attempt and wake verdict on the host").dependOn(&c3_bench_test.step);

    @TypeOf(esp).configure_c3_deep_image(c3_checked.exe);
    c3_checked.get_emitted_elf().addStepDependencies(test_step);

    for ([_]*const microzig.Target{
        c3_deep.derive(.{ .linker_script = esp.chips.esp32_c3.linker_script }),
        c3_deep.derive(.{ .hal = esp.chips.esp32_c3.hal }),
    }, [_][]const u8{
        "__c3_rtc_layout", "C3 RTC layout requires the deep sleep HAL",
    }, 0..) |target, message, index| {
        const fw = mb.add_firmware(.{
            .name = b.fmt("c3-mismatched-rtc-{d}", .{index}),
            .target = target,
            .root_source_file = if (index == 0) c3_retained_accessor else c3_retained_raw,
            .optimize = .ReleaseSmall,
        });
        _ = fw.exe.getEmittedBin();
        fw.exe.expect_errors = .{ .contains = message };
        test_step.dependOn(&fw.exe.step);
    }

    // Link startup and the fatal vector with no stock HAL.
    const replacement_hal = b.addWriteFiles().add("replacement_hal.zig", "pub fn init() void {}");
    for ([_]*const microzig.Target{ esp.chips.esp32_c3, esp.chips.esp32_c6, esp.chips.esp32_h2 }) |stock| {
        for ([_]bool{ false, true }) |replace_hal| {
            const target = stock.derive(.{});
            target.hal = if (replace_hal) .{ .root_source_file = replacement_hal } else null;
            const fw = mb.add_firmware(.{
                .name = b.fmt("{s}-cpu-{s}", .{ stock.chip.name, if (replace_hal) "replacement-hal" else "without-hal" }),
                .target = target,
                .optimize = .ReleaseSmall,
                .root_source_file = stock.dep.path("src/hal/cpu_without_hal_test.zig"),
            });
            fw.exe.getEmittedBin().addStepDependencies(test_step);
        }
    }
    for ([_]struct { name: []const u8, target: *const microzig.Target }{
        .{ .name = "image", .target = esp.chips.esp32_c6.derive(.{ .preferred_binary_format = .binary }) },
        .{ .name = "direct-elf", .target = esp.chips.esp32_c6_direct_boot.derive(.{ .preferred_binary_format = .elf }) },
        .{ .name = "direct-esp", .target = esp.chips.esp32_c6_direct_boot.derive(.{
            .preferred_binary_format = esp.chips.esp32_c6.preferred_binary_format,
        }) },
        .{ .name = "flashless", .target = esp.chips.esp32_c6_flashless.derive(.{ .preferred_binary_format = .elf }) },
    }) |probe_target| {
        const fw = mb.add_firmware(.{
            .name = b.fmt("c6-ble-layout-{s}", .{probe_target.name}),
            .target = esp.with_ble(probe_target.target),
            .optimize = .ReleaseSmall,
            .root_source_file = b.path("src/ble_scan.zig"),
        });
        add_ble_options(b, fw, ble_scan_seconds, ble_peer_name);
        add_antenna_option(b, fw, antenna);
        fw.exe.getEmittedBin().addStepDependencies(test_step);
    }

    // Build with copies of the older section layouts and their shared ROM files.
    for ([_]struct { stock: TargetEnum, layout: @TypeOf(esp).BleBootLayout }{
        .{ .stock = .esp32_h2, .layout = .image_boot },
        .{ .stock = .esp32_c6, .layout = .image_boot },
        .{ .stock = .esp32_c6_direct_boot, .layout = .direct_boot },
        .{ .stock = .esp32_c6_flashless, .layout = .flashless },
    }) |probe| {
        const stock = probe.stock.get_target_desc(mb).target;
        const legacy = b.addRunArtifact(stock.dep.artifact("cat"));
        legacy.addFileArg(switch (probe.layout) {
            .image_boot => b.path("src/legacy_ble_layout/image_boot_sections.ld"),
            .direct_boot => b.path("src/legacy_ble_layout/direct_boot_sections.ld"),
            .flashless => b.path("src/legacy_ble_layout/flashless_sections.ld"),
        });
        if (probe.stock == .esp32_h2) {
            legacy.addFileArg(mz_dep.path("port/espressif/esp/ld/esp32_h2/rom_functions.ld"));
        } else {
            for ([_][]const u8{
                "rom_functions.ld",
                "esp32c6.rom.libc.ld",
                "esp32c6.rom.libc-suboptimal_for_misaligned_mem.ld",
                "radio_rom_functions.ld",
                "radio_rom_shared_functions.ld",
            }) |rom| legacy.addFileArg(mz_dep.path(b.fmt("port/espressif/esp/ld/esp32_c6/{s}", .{rom})));
        }
        const legacy_script = mb.add_firmware(.{
            .name = b.fmt("{s}-legacy-script", .{@tagName(probe.stock)}),
            .target = stock.derive(.{ .linker_script = .{
                .generate = .memory_regions,
                .file = legacy.addOutputFileArg("legacy.ld"),
            } }),
            .optimize = .ReleaseSmall,
            .root_source_file = b.path("src/selftest_ble_hci.zig"),
        }).exe.linker_script.?;
        const custom = stock.derive(.{
            .linker_script = .{
                .generate = .none,
                .file = legacy_script,
                .assert_microzig_main = false, // The complete script already has the assertion.
            },
        });
        const ble = mb.add_firmware(.{
            .name = b.fmt("{s}-custom-script-ble-hci", .{@tagName(probe.stock)}),
            .target = esp.with_ble_layout(custom, probe.layout),
            .optimize = .ReleaseSmall,
            .root_source_file = b.path("src/selftest_ble_hci.zig"),
        });
        if (probe.layout == .direct_boot) {
            // This older layout places .ram_text at the start of SRAM.
            ble.exe.expect_errors = .{ .contains = "C6 direct-boot BLE requires the script to reserve _ble_heap_size before .ram_text and .data in the startup copy" };
            _ = ble.exe.getEmittedBin(); // Exercise the linker rather than a compile-only probe.
            test_step.dependOn(&ble.exe.step);
        } else {
            ble.exe.getEmittedBin().addStepDependencies(test_step);
        }

        if (probe.layout == .image_boot) {
            const fragment_only = stock.derive(.{
                .linker_script = .{ .file = b.addWriteFiles().addCopyFile(stock.linker_script.file.?, "fragment.ld") },
            });
            for ([_]struct { name: []const u8, target: *const microzig.Target }{
                .{ .name = "complete", .target = custom },
                .{ .name = "fragment", .target = fragment_only },
            }) |script| {
                const portable = mb.add_firmware(.{
                    .name = b.fmt("{s}-custom-{s}-ieee802154", .{ @tagName(probe.stock), script.name }),
                    .target = esp.with_portable_ieee802154(script.target),
                    .optimize = .ReleaseSmall,
                    .root_source_file = b.path("src/selftest_ieee802154_iface.zig"),
                });
                add_antenna_option(b, portable, antenna);
                portable.exe.getEmittedBin().addStepDependencies(test_step);
            }
        }
    }

    const stock_ble_rng_source = h2_negative_sources.add("h2_ble_rng_without_ble.zig",
        \\const microzig = @import("microzig");
        \\comptime { microzig.export_startup(); }
        \\pub fn main() void {
        \\    _ = microzig.hal.rng.ble_random_u32() catch return;
        \\}
    );
    const stock_ble_rng = mb.add_firmware(.{
        .name = "h2-ble-rng-without-ble",
        .target = mb.ports.esp.chips.esp32_h2,
        .optimize = .ReleaseSmall,
        .root_source_file = stock_ble_rng_source,
    });
    stock_ble_rng.exe.expect_errors = .{ .contains = "has no member named 'ble_random_u32'" };
    test_step.dependOn(&stock_ble_rng.exe.step);

    inline for (.{ "enter_light_sleep", "enter_deep_sleep" }) |entry| {
        const source = h2_negative_sources.add(entry ++ "_with_h2_ble.zig",
            \\const microzig = @import("microzig");
            \\pub const microzig_options: microzig.Options = .{
            \\    .hal = .{ .radio = .{ .radios = .{ .wifi = false, .ble = true } } },
            \\};
            \\comptime { microzig.export_startup(); }
            \\pub fn main() void {
        ++ "\n    _ = microzig.hal.sleep." ++ entry ++ "(.{}) catch return;\n}\n");
        const invalid_sleep = mb.add_firmware(.{
            .name = entry ++ "-with-h2-ble",
            .target = mb.ports.esp.with_ble(mb.ports.esp.chips.esp32_h2),
            .optimize = .ReleaseSmall,
            .root_source_file = source,
        });
        invalid_sleep.exe.expect_errors = .{ .contains = "ESP32-H2 light and deep sleep are unavailable in a BLE image" };
        test_step.dependOn(&invalid_sleep.exe.step);
    }

    inline for (.{
        .{ "blobs", "_ = radio.blobs" },
        .{ "apply_shared_clocks", "radio.apply_shared_clocks(.{}, false)" },
    }) |probe| {
        const source = h2_negative_sources.add(probe[0] ++ "_with_h2_ble.zig",
            \\const microzig = @import("microzig");
            \\const radio = microzig.hal.radio;
            \\pub const microzig_options: microzig.Options = .{
            \\    .hal = .{ .radio = .{ .radios = .{ .wifi = false, .ble = true } } },
            \\};
            \\comptime { microzig.export_startup(); }
            \\pub fn main() void {
        ++ "\n    " ++ probe[1] ++ ";\n}\n");
        const invalid_bypass = mb.add_firmware(.{
            .name = probe[0] ++ "-with-h2-ble",
            .target = mb.ports.esp.with_ble(mb.ports.esp.chips.esp32_h2),
            .optimize = .ReleaseSmall,
            .root_source_file = source,
        });
        invalid_bypass.exe.expect_errors = .{ .contains = "hal.radio." ++ probe[0] ++ " is unavailable in ESP32-H2 BLE images" };
        test_step.dependOn(&invalid_bypass.exe.step);
    }

    const shared_api_probe_source = b.addWriteFiles().add("shared_api_probe.zig",
        \\const microzig = @import("microzig");
        \\pub const panic = microzig.panic;
        \\pub const std_options = microzig.std_options(.{});
        \\comptime {
        \\    if (@hasDecl(microzig.hal.clocks, "read_frequencies"))
        \\        @compileError("clock readback is only exposed on ESP32-H2");
        \\    if (@hasDecl(microzig.hal.rtos, "prepare_task"))
        \\        @compileError("task preparation is internal to the ESP scheduler and radio");
        \\    microzig.export_startup();
        \\}
        \\pub fn main() void {}
    );
    inline for (.{ mb.ports.esp.chips.esp32_c3, mb.ports.esp.chips.esp32_c6 }, .{ "esp32-c3", "esp32-c6" }) |target, name| {
        const shared_api_probe = mb.add_firmware(.{
            .name = b.fmt("{s}-shared-api-test", .{name}),
            .target = target,
            .optimize = .ReleaseSmall,
            .root_source_file = shared_api_probe_source,
        });
        shared_api_probe.exe.getEmittedBin().addStepDependencies(test_step);
    }

    const pair_step = b.step("test-coex-ieee802154", "Link portable coexistence images and check rejected selections");
    test_step.dependOn(pair_step);
    const unobserved_coex_source = b.addWriteFiles().add("coex_unobserved.zig",
        \\const std = @import("std");
        \\const microzig = @import("microzig");
        \\const hal = microzig.hal;
        \\const radio = hal.radio;
        \\const selected = @import("probe_options");
        \\pub const panic = std.debug.no_panic;
        \\pub const std_options = microzig.std_options(.{});
        \\pub const esp_ieee802154_portable: radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
        \\pub const ieee802154_enhanced = selected.enhanced;
        \\pub const microzig_options: microzig.Options = .{
        \\    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
        \\    .interrupts = .{
        \\        .interrupt26 = if (selected.wifi) radio.wifi_connect_154_interrupt_handler else null,
        \\        .interrupt28 = if (selected.ble) radio.bluetooth.interrupt_handler else hal.rtos.interrupt_handler,
        \\        .interrupt29 = radio.ieee802154_portable.interrupt_handler,
        \\        .interrupt30 = if (selected.h2) null else radio.interrupt_handler,
        \\        .interrupt31 = if (selected.ble) hal.rtos.interrupt_handler else null,
        \\    },
        \\    .hal = .{
        \\        .rtos = .{ .enable = true, .interrupt = if (selected.ble) .interrupt31 else .interrupt28 },
        \\        .radio = .{ .radios = .{ .wifi = selected.wifi, .ble = selected.ble, .ieee802154 = true } },
        \\    },
        \\};
        \\comptime {
        \\    if (radio.ieee802154_portable.timing_qualified != selected.timed) @compileError("coexistence timing qualification");
        \\    _ = microzig.export_startup();
        \\}
        \\var controller: radio.bluetooth.Controller = .{};
        \\var wifi: radio.wifi.Wifi = .{};
        \\var mac: radio.ieee802154_portable.Radio = .{};
        \\var storage: [(if (selected.h2) 48 else selected.heap_kib) * 1024]u8 align(16) = undefined;
        \\var heap: radio.SharedHeap = undefined;
        \\const clock_config: hal.clocks.Config = .init_comptime(if (selected.h2) 96_000_000 else 160_000_000);
        \\pub fn init() void {
        \\    hal.init_sequence(clock_config);
        \\}
        \\pub fn main() !void {
        \\    heap = try .init(&storage);
        \\    try radio.attach_shared_heap(&heap);
        \\    const allocator = heap.heap.allocator();
        \\    if (selected.wifi) {
        \\        try wifi.init(allocator, .{});
        \\        try wifi.apply(.{ .sta = .{ .ssid = "fixture" } });
        \\        try wifi.start();
        \\    }
        \\    if (selected.ble) {
        \\        try controller.start(allocator);
        \\        var host = radio.bluetooth.host.Host.init(controller.transport());
        \\        try host.initialize();
        \\    }
        \\    try mac.init(allocator);
        \\    const link = mac.ieee802154_radio();
        \\    try link.enable();
        \\    try link.receive(15);
        \\    const caps = link.capabilities();
        \\    if (caps.enhanced_ack != selected.enhanced) @panic("enhanced option");
        \\    if (caps.transmit_timing != selected.timed or caps.receive_timing != selected.timed) @panic("coexistence timing capabilities");
        \\    const beacon_request = [_]u8{ 0x03, 0x08, 0x00, 0xff, 0xff, 0xff, 0xff, 0x07 };
        \\    if (selected.timed) {
        \\        try link.receive_at(15, link.now_us() + 100_000, 2_000);
        \\        try link.transmit(&.{ .bytes = &beacon_request, .channel = 15, .max_frame_retries = 0, .tx_at_us = link.now_us() + 200_000 });
        \\    } else {
        \\        if (link.receive_at(15, link.now_us() + 100_000, 2_000)) |_| @panic("timed window") else |err| if (err != error.Unsupported) return err;
        \\        if (link.transmit(&.{ .bytes = &beacon_request, .channel = 15, .max_frame_retries = 0, .tx_at_us = link.now_us() + 200_000 })) |_| @panic("timed transmit") else |err| if (err != error.Unsupported) return err;
        \\    }
        \\    if (selected.enhanced) while (true) { _ = link.poll(); };
        \\}
    );
    const pair_target = esp.with_portable_ieee802154_coex(esp.chips.esp32_c6);
    const stack_depth_checker = b.addExecutable(.{
        .name = "check-stack-depth",
        .root_module = b.createModule(.{
            .root_source_file = mz_dep.path("port/espressif/esp/tools/check_stack_depth.zig"),
            .target = b.graph.host,
        }),
    });
    const stacks = @TypeOf(esp).ieee802154_stacks;
    const h2_pair_target = esp.with_portable_ieee802154_coex(esp.chips.esp32_h2);
    for ([_]struct { name: []const u8, h2: bool = false, wifi: bool, ble: bool, enhanced: bool = false, heap_kib: usize = 112 }{
        .{ .name = "coex-wifi-rtos-slot28", .wifi = true, .ble = false },
        .{ .name = "coex-ble-unobserved", .wifi = false, .ble = true },
        .{ .name = "coex-triple-unobserved", .wifi = true, .ble = true },
        .{ .name = "coex-wifi-enhanced", .wifi = true, .ble = false, .enhanced = true },
        .{ .name = "coex-ble-enhanced", .wifi = false, .ble = true, .enhanced = true },
        // Too large for a heap that all three radios can start from: a link and stack fixture.
        .{ .name = "coex-triple-enhanced", .wifi = true, .ble = true, .enhanced = true, .heap_kib = 16 },
        .{ .name = "h2-coex-ble-unobserved", .h2 = true, .wifi = false, .ble = true },
        .{ .name = "h2-coex-ble-enhanced", .h2 = true, .wifi = false, .ble = true, .enhanced = true },
    }) |selection| for ([_]std.builtin.OptimizeMode{ .small, .safe, .fast }) |mode| {
        const probe = mb.add_firmware(.{
            .name = if (mode == .small) selection.name else b.fmt("{s}-{t}", .{ selection.name, mode }),
            .target = if (selection.h2) h2_pair_target else pair_target,
            .optimize = mode,
            .root_source_file = unobserved_coex_source,
        });
        const probe_options = b.addOptions();
        probe_options.addOption(bool, "h2", selection.h2);
        probe_options.addOption(bool, "wifi", selection.wifi);
        probe_options.addOption(bool, "ble", selection.ble);
        probe_options.addOption(bool, "enhanced", selection.enhanced);
        probe_options.addOption(bool, "timed", selection.enhanced and mode == .small and !selection.h2 and !(selection.wifi and selection.ble));
        probe_options.addOption(usize, "heap_kib", selection.heap_kib);
        probe.exe.root_module.addOptions("probe_options", probe_options);
        probe.exe.getEmittedBin().addStepDependencies(pair_step);
        if (selection.wifi) add_stack_check(b, stack_depth_checker, probe, pair_step, "hal.radio.ieee802154_pause.run", stacks.admission_task(selection.enhanced, mode));
        add_stack_check(b, stack_depth_checker, probe, pair_step, "_interrupt29_handler_c", stacks.interrupt(selection.enhanced, mode));
        // The identity gate holds the ReleaseSmall images that both sides build.
        if (mode == .small and !selection.h2 and selection.heap_kib == 112)
            add_identity_elf_probe(mb, probe, identity_elf_probes, standalone_identity_check, maybe_example);
    };
    const small_interrupt_stack = mb.add_firmware(.{
        .name = "enhanced-with-default-interrupt-stack",
        .target = pair_target,
        .optimize = .ReleaseSmall,
        .root_source_file = b.addWriteFiles().add("enhanced_with_default_interrupt_stack.zig",
            \\const microzig = @import("microzig");
            \\const radio = microzig.hal.radio;
            \\pub const panic = microzig.panic;
            \\pub const std_options = microzig.std_options(.{});
            \\pub const esp_ieee802154_portable: radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
            \\pub const ieee802154_enhanced = true;
            \\pub const microzig_options: microzig.Options = .{
            \\    .cpu = .{ .interrupt_stack = .{ .enable = true } },
            \\    .interrupts = .{
            \\        .interrupt26 = radio.wifi_connect_154_interrupt_handler,
            \\        .interrupt29 = radio.ieee802154_portable.interrupt_handler,
            \\        .interrupt30 = radio.interrupt_handler,
            \\        .interrupt31 = microzig.hal.rtos.interrupt_handler,
            \\    },
            \\    .hal = .{ .rtos = .{ .enable = true }, .radio = .{ .radios = .{ .wifi = true, .ieee802154 = true } } },
            \\};
            \\comptime { _ = microzig.export_startup(); }
            \\var mac: radio.ieee802154_portable.Radio = .{};
            \\pub fn main() !void { try mac.init(undefined); }
        ),
    });
    small_interrupt_stack.exe.expect_errors = .{ .contains = b.fmt("portable IEEE 802.15.4 needs cpu.interrupt_stack.size of at least {d}", .{stacks.interrupt(true, .small)}) };
    pair_step.dependOn(&small_interrupt_stack.exe.step);
    const needs_coex_layout = "select the portable IEEE 802.15.4 coexistence target";
    const needs_coex_chip = "radio coexistence requires ESP32-C6 or ESP32-H2";
    const h2_unported = "Radio drivers are not ported to ESP32-H2";
    const h2_needs_layout = "ESP32-H2 BLE and IEEE 802.15.4 together require with_portable_ieee802154_coex";
    const h2_needs_pair = "radio coexistence on ESP32-H2 requires exactly Bluetooth LE and IEEE 802.15.4";
    const h2_coex = esp.with_portable_ieee802154_coex(esp.chips.esp32_h2);
    const rejected = .{
        .{ "legacy-wifi-154", esp.chips.esp32_c6, true, false, true, needs_coex_layout },
        .{ "legacy-ble-154", esp.chips.esp32_c6, false, true, true, needs_coex_layout },
        .{ "legacy-triple", esp.chips.esp32_c6, true, true, true, needs_coex_layout },
        .{ "standalone-layout-with-coex", esp.with_portable_ieee802154(esp.chips.esp32_c6), true, true, true, needs_coex_layout },
        .{ "standalone-layout-with-wifi-154", esp.with_portable_ieee802154(esp.chips.esp32_c6), true, false, true, needs_coex_layout },
        .{ "standalone-layout-with-ble-154", esp.with_portable_ieee802154(esp.chips.esp32_c6), false, true, true, needs_coex_layout },
        .{ "coex-layout-with-single-radio", esp.with_portable_ieee802154_coex(esp.chips.esp32_c6), false, false, true, "requires an IEEE 802.15.4 coexistence selection" },
        .{ "c3-wifi-ble", esp.chips.esp32_c3, true, true, false, needs_coex_chip },
        .{ "c3-wifi-154", esp.chips.esp32_c3, true, false, true, needs_coex_chip },
        .{ "c3-ble-154", esp.chips.esp32_c3, false, true, true, needs_coex_chip },
        .{ "c3-triple", esp.chips.esp32_c3, true, true, true, needs_coex_chip },
        .{ "h2-wifi-ble", esp.chips.esp32_h2, true, true, false, h2_unported },
        .{ "h2-wifi-154", esp.chips.esp32_h2, true, false, true, h2_unported },
        .{ "h2-triple", esp.chips.esp32_h2, true, true, true, h2_needs_layout },
        .{ "h2-ble-154", esp.chips.esp32_h2, false, true, true, h2_needs_layout },
        .{ "h2-ble-layout-with-ble-154", esp.with_ble(esp.chips.esp32_h2), false, true, true, h2_needs_layout },
        .{ "h2-standalone-layout-with-ble-154", esp.with_portable_ieee802154(esp.chips.esp32_h2), false, true, true, h2_needs_layout },
        .{ "h2-coex-layout-with-wifi", h2_coex, true, false, false, "requires an IEEE 802.15.4 coexistence selection" },
        .{ "h2-coex-layout-with-wifi-ble", h2_coex, true, true, false, h2_needs_pair },
        .{ "h2-coex-layout-with-wifi-154", h2_coex, true, false, true, h2_needs_pair },
        .{ "h2-coex-layout-with-triple", h2_coex, true, true, true, h2_needs_pair },
        .{ "h2-coex-layout-with-single-154", h2_coex, false, false, true, "requires an IEEE 802.15.4 coexistence selection" },
        .{ "h2-coex-layout-with-single-ble", h2_coex, false, true, false, "requires an IEEE 802.15.4 coexistence selection" },
    };
    inline for (rejected) |case| {
        const source = b.addWriteFiles().add(b.fmt("{s}.zig", .{case[0]}), b.fmt(
            \\const microzig = @import("microzig");
            \\pub const panic = microzig.panic;
            \\pub const std_options = microzig.std_options(.{{}});
            \\pub const esp_ieee802154_portable = .{{ .wake = .cpu_interrupt_1 }};
            \\pub const microzig_options: microzig.Options = .{{ .hal = .{{ .radio = .{{ .radios = .{{ .wifi = {}, .ble = {}, .ieee802154 = {} }} }} }} }};
            \\comptime {{ _ = microzig.export_startup(); }}
            \\pub fn main() void {{}}
        , .{ case[2], case[3], case[4] }));
        const probe = mb.add_firmware(.{
            .name = case[0],
            .target = case[1],
            .root_source_file = source,
            .optimize = .ReleaseSmall,
        });
        probe.exe.expect_errors = .{ .contains = case[5] };
        pair_step.dependOn(&probe.exe.step);
    }

    const mixed_driver = mb.add_firmware(.{
        .name = "mixed-ieee802154-driver",
        .target = mb.ports.esp.with_portable_ieee802154(mb.ports.esp.chips.esp32_c6),
        .root_source_file = b.addWriteFiles().add("mixed_ieee802154_driver.zig",
            \\const microzig = @import("microzig");
            \\pub const esp_ieee802154_portable: microzig.hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
            \\comptime { _ = microzig.hal.radio.ieee802154; }
            \\pub fn main() void {}
        ),
        .optimize = .ReleaseSmall,
    });
    mixed_driver.exe.expect_errors = .{ .contains = "select exactly one IEEE 802.15.4 driver" };
    test_step.dependOn(&mixed_driver.exe.step);

    const stock_driver = mb.add_firmware(.{
        .name = "portable-marker-on-stock-c6",
        .target = mb.ports.esp.chips.esp32_c6,
        .root_source_file = b.addWriteFiles().add("portable_marker_on_stock_c6.zig",
            \\const microzig = @import("microzig");
            \\pub const esp_ieee802154_portable = .{ .wake = .cpu_interrupt_1 };
            \\pub fn main() void {}
            \\comptime { _ = microzig.export_startup(); _ = microzig.hal.radio.ieee802154.Radio; }
        ),
        .optimize = .ReleaseSmall,
    });
    stock_driver.exe.expect_errors = .{ .contains = "esp_ieee802154_portable requires the portable IEEE 802.15.4 target" };
    test_step.dependOn(&stock_driver.exe.step);

    const missing_marker = mb.add_firmware(.{
        .name = "portable-c6-without-marker",
        .target = mb.ports.esp.with_portable_ieee802154(mb.ports.esp.chips.esp32_c6),
        .root_source_file = b.addWriteFiles().add("portable_c6_without_marker.zig",
            \\const microzig = @import("microzig");
            \\pub fn main() void {}
            \\comptime { _ = microzig.export_startup(); }
        ),
        .optimize = .ReleaseSmall,
    });
    missing_marker.exe.expect_errors = .{ .contains = "declare esp_ieee802154_portable in the image root to use the portable IEEE 802.15.4 target" };
    test_step.dependOn(&missing_marker.exe.step);

    const ram_placement_checker = b.addExecutable(.{
        .name = "check-ram-placement",
        .root_module = b.createModule(.{
            .root_source_file = mz_dep.path("port/espressif/esp/tools/check_ram_placement.zig"),
            .target = b.graph.host,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ram_placement_checker.root_module })).step);
    const step2_probe_source =
        \\const std = @import("std");
        \\const microzig = @import("microzig");
        \\const probe = @import("probe");
        \\const portable = microzig.hal.radio.ieee802154_portable;
        \\pub const panic = microzig.panic;
        \\pub const std_options = microzig.std_options(.{});
        \\const h2 = microzig.hal.compatibility.chip == .esp32_h2;
        \\pub const rng_sar_entropy = true;
        \\pub const ieee802154_enhanced = probe.enhanced;
        \\pub const esp_ieee802154_portable: microzig.hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
        \\pub const microzig_options: microzig.Options = .{
        \\    .interrupts = .{
        \\        .interrupt29 = portable.interrupt_handler,
        \\        .interrupt30 = if (h2) null else microzig.hal.radio.interrupt_handler,
        \\        .interrupt31 = if (h2) null else microzig.hal.rtos.interrupt_handler,
        \\    },
        \\    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = @max(8192, portable.minimum_interrupt_stack) } },
        \\    .hal = .{
        \\        .rtos = .{ .enable = !h2 },
        \\        .radio = .{ .radios = .{ .wifi = false, .ieee802154 = true } },
        \\    },
        \\};
        \\comptime {
        \\    if (portable.timing_qualified != probe.timed) @compileError("a standalone image offers timed operations with the opt-in, and with the fault record only to the launch bench");
        \\    _ = microzig.export_startup();
        \\}
        \\// Use the remaining space above static RAM in Debug after reserving
        \\// the 12 KiB boot stack. The guard also occupies RAM text on C6.
        \\const debug = @import("builtin").mode == .debug;
        \\var storage: [if (debug) 0 else 32 * 1024]u8 = undefined;
        \\var device: portable.Radio = .{};
        \\var woken: std.atomic.Value(bool) = .init(false);
        \\// Declared as the OpenThread adapter and the Zigbee owner declare theirs.
        \\const WakeCallback = if (probe.callback == .ram) struct {
        \\    fn notify(context: ?*anyopaque) linksection(".ram_text") void {
        \\        signal(context);
        \\    }
        \\} else struct {
        \\    fn notify(context: ?*anyopaque) void {
        \\        signal(context);
        \\    }
        \\};
        \\inline fn signal(context: ?*anyopaque) void {
        \\    const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(context.?));
        \\    flag.store(true, .release);
        \\}
        \\pub fn main() void {
        \\    var heap = std.heap.FixedBufferAllocator.init(if (debug) microzig.Allocator.heap(12 * 1024) else &storage);
        \\    device.init(heap.allocator()) catch @panic("radio init");
        \\    var seed: [32]u8 = undefined;
        \\    device.entropy_fill(&seed) catch @panic("no entropy");
        \\    const radio = device.ieee802154_radio();
        \\    // The image holds the masked section of every call.
        \\    if (probe.enhanced) std.mem.doNotOptimizeAway(radio.vtable);
        \\    if (probe.enhanced and probe.callback != .none) radio.set_notify(.{ .context = &woken, .call = WakeCallback.notify });
        \\    if (radio.capabilities().enhanced_ack != probe.enhanced) @panic("enhanced option");
        \\    if (probe.enhanced) radio.set_accept_unaddressed(true) catch @panic("address filter");
        \\    const caps = radio.capabilities();
        \\    if (caps.transmit_timing != probe.timed or caps.receive_timing != probe.timed) @panic("timing option");
        \\    radio.enable() catch @panic("radio enable");
        \\    radio.receive(11) catch @panic("radio receive");
        \\    if (probe.timed) {
        \\        radio.receive_at(11, radio.now_us() + 100_000, 2_000) catch @panic("radio receive_at");
        \\        const beacon_request = [_]u8{ 0x03, 0x08, 0x00, 0xff, 0xff, 0xff, 0xff, 0x07 };
        \\        radio.transmit(&.{ .bytes = &beacon_request, .channel = 11, .max_frame_retries = 0, .tx_at_us = radio.now_us() + 200_000 }) catch @panic("timed transmit");
        \\    }
        \\    while (true) _ = radio.poll();
        \\}
    ;
    const enhanced_probe = b.addWriteFiles().add("portable_step2_probe.zig", step2_probe_source);
    const step2_firmware = b.step("test-portable-step2", "Build portable enhanced and entropy-only firmware");
    test_step.dependOn(step2_firmware);
    const ProbeCallback = enum { ram, flash, none };
    for ([_]struct { name: []const u8, h2: bool, enhanced: bool, callback: ProbeCallback = .ram }{
        .{ .name = "portable-c6-enhanced-probe", .h2 = false, .enhanced = true },
        .{ .name = "portable-h2-enhanced-probe", .h2 = true, .enhanced = true },
        .{ .name = "portable-h2-entropy-probe", .h2 = true, .enhanced = false },
        // The placement check has to fail for these two.
        .{ .name = "portable-c6-flash-callback-probe", .h2 = false, .enhanced = true, .callback = .flash },
        .{ .name = "portable-c6-no-callback-probe", .h2 = false, .enhanced = true, .callback = .none },
    }) |case| {
        const fixture = mb.add_firmware(.{
            .name = case.name,
            .target = esp.with_portable_ieee802154(if (case.h2) esp.chips.esp32_h2 else esp.chips.esp32_c6),
            .root_source_file = enhanced_probe,
            .optimize = .ReleaseSmall,
        });
        const options = b.addOptions();
        options.addOption(bool, "enhanced", case.enhanced);
        options.addOption(bool, "timed", case.enhanced);
        options.addOption(ProbeCallback, "callback", case.callback);
        fixture.exe.root_module.addOptions("probe", options);
        if (case.enhanced) {
            fixture.exe.link_emit_relocs = true;
            fixture.exe.root_module.strip = false;
            const check = b.addRunArtifact(ram_placement_checker);
            check.addFileArg(fixture.exe.getEmittedBin());
            check.addArg("--esp154");
            switch (case.callback) {
                .ram => {},
                .flash => {
                    check.expectStdErrMatch("WakeCallback__struct_");
                    check.expectStdErrMatch("is called under the driver's mask and is in flash");
                    check.expectExitCode(1);
                },
                .none => {
                    check.expectStdErrMatch("no client callback");
                    check.expectExitCode(1);
                },
            }
            step2_firmware.dependOn(&check.step);
        } else fixture.exe.getEmittedBin().addStepDependencies(step2_firmware);
        add_stack_check(b, stack_depth_checker, fixture, step2_firmware, "_interrupt29_handler_c", stacks.interrupt(case.enhanced, .small));
        if (case.callback == .ram) add_identity_elf_probe(mb, fixture, identity_elf_probes, standalone_identity_check, maybe_example);
    }
    // The enhanced probes again with the fault record, and with its cost
    // counters: the record's capture, snapshot and cost paths run in the
    // slot-29 handler. The probe with the counters is also a launch bench, the
    // only image with the record that is offered timed operations, so its
    // handler holds the timed paths too, and the hooks of the ACK
    // bench. They stay out of the identity gate, whose images do not opt in.
    const record_probe = b.addWriteFiles().add("portable_step2_record_probe.zig", step2_probe_source ++
        \\
        \\pub const esp_ieee802154_fault_record = {};
        \\pub const esp_ieee802154_fault_record_cost = probe.cost;
        \\pub const esp_ieee802154_launch_bench = probe.timed;
        \\pub const esp_ieee802154_ack_bench = probe.timed;
        \\
    );
    for ([_]struct { chip: []const u8, h2: bool }{
        .{ .chip = "c6", .h2 = false },
        .{ .chip = "h2", .h2 = true },
    }) |case| for ([_]bool{ false, true }) |cost| {
        const fixture = mb.add_firmware(.{
            .name = b.fmt("portable-{s}-enhanced-record{s}-probe", .{ case.chip, if (cost) "-cost" else "" }),
            .target = esp.with_portable_ieee802154(if (case.h2) esp.chips.esp32_h2 else esp.chips.esp32_c6),
            .root_source_file = record_probe,
            .optimize = .ReleaseSmall,
        });
        const options = b.addOptions();
        options.addOption(bool, "enhanced", true);
        options.addOption(bool, "cost", cost);
        options.addOption(bool, "timed", cost);
        options.addOption(ProbeCallback, "callback", .ram);
        fixture.exe.root_module.addOptions("probe", options);
        fixture.exe.link_emit_relocs = true;
        fixture.exe.root_module.strip = false;
        const check = b.addRunArtifact(ram_placement_checker);
        check.addFileArg(fixture.exe.getEmittedBin());
        check.addArg("--esp154");
        step2_firmware.dependOn(&check.step);
        add_stack_check(b, stack_depth_checker, fixture, step2_firmware, "_interrupt29_handler_c", stacks.interrupt(true, .small));
    };
    // The slot-29 handler's stack in the other optimize modes, on the C6: the
    // H2 has the same driver, and its enhanced image does not link in Debug.
    // On the C6 that image fits only without the fault record and the unwind
    // tables, since the driver's masked code is in RAM.
    for ([_]bool{ false, true }) |enhanced| for ([_]std.builtin.OptimizeMode{ .safe, .fast, .debug }) |mode| {
        const fixture = mb.add_firmware(.{
            .name = b.fmt("portable-c6-{s}-stack-probe-{t}", .{ if (!enhanced) "entropy" else if (mode == .debug) "enhanced" else "enhanced-record-cost", mode }),
            .target = esp.with_portable_ieee802154(esp.chips.esp32_c6),
            .root_source_file = if (enhanced and mode != .debug) record_probe else enhanced_probe,
            .optimize = mode,
        });
        const options = b.addOptions();
        options.addOption(bool, "enhanced", enhanced);
        options.addOption(bool, "cost", enhanced);
        options.addOption(bool, "timed", false);
        options.addOption(ProbeCallback, "callback", .ram);
        fixture.exe.root_module.addOptions("probe", options);
        if (enhanced and mode == .debug) fixture.exe.root_module.unwind_tables = .none;
        add_stack_check(b, stack_depth_checker, fixture, step2_firmware, "_interrupt29_handler_c", stacks.interrupt(enhanced, mode));
    };

    const usj_pend_source = b.addWriteFiles().add("usj_pend_probe.zig",
        \\const microzig = @import("microzig");
        \\const probe = @import("usj_pend_probe_options");
        \\pub const panic = microzig.panic;
        \\pub const std_options = microzig.std_options(.{});
        \\pub const esp_ieee802154_portable = .{ .wake = @as(microzig.hal.system.CPU_Interrupt, .cpu_interrupt_1) };
        \\pub const microzig_options: microzig.Options = .{
        \\    .interrupts = .{ .interrupt31 = microzig.hal.rtos.interrupt_handler },
        \\    .cpu = .{ .interrupt_stack = .{ .enable = true } },
        \\    .hal = .{
        \\        .rtos = .{ .enable = probe.enable_rtos },
        \\        .usb_serial_jtag_log_hold_size = 2048,
        \\        .usb_serial_jtag_log_pend = if (probe.overlap_radio) .cpu_interrupt_1 else if (probe.separate_rtos) .cpu_interrupt_2 else .cpu_interrupt_0,
        \\    },
        \\};
        \\comptime { _ = microzig.export_startup(); }
        \\pub fn init() void { microzig.hal.usb_serial_jtag.init_interrupt(); }
        \\pub fn main() void { if (probe.manual_rtos) microzig.hal.rtos.init(); }
    );
    for ([_]struct {
        name: []const u8,
        h2: bool = false,
        enable_rtos: bool = false,
        manual_rtos: bool = false,
        separate_rtos: bool = false,
        overlap_radio: bool = false,
        expected_error: ?[]const u8 = null,
    }{
        .{ .name = "portable-c6-usj-pend-free" },
        .{ .name = "portable-c6-usj-pend-rtos", .enable_rtos = true, .expected_error = "scheduler software interrupt" },
        .{ .name = "portable-c6-usj-pend-manual-rtos", .manual_rtos = true, .expected_error = "scheduler software interrupt" },
        .{ .name = "portable-c6-usj-pend-manual-rtos-free", .manual_rtos = true, .separate_rtos = true },
        .{ .name = "portable-c6-usj-pend-radio", .overlap_radio = true, .expected_error = "portable 802.15.4 wake source" },
        .{ .name = "portable-h2-usj-pend-phy", .h2 = true, .expected_error = "scheduler software interrupt" },
    }) |case| {
        const fixture = mb.add_firmware(.{
            .name = case.name,
            .target = esp.with_portable_ieee802154(if (case.h2) esp.chips.esp32_h2 else esp.chips.esp32_c6),
            .root_source_file = usj_pend_source,
            .optimize = .ReleaseSmall,
        });
        const options = b.addOptions();
        options.addOption(bool, "enable_rtos", case.enable_rtos);
        options.addOption(bool, "manual_rtos", case.manual_rtos);
        options.addOption(bool, "separate_rtos", case.separate_rtos);
        options.addOption(bool, "overlap_radio", case.overlap_radio);
        fixture.exe.root_module.addOptions("usj_pend_probe_options", options);
        if (case.expected_error) |message| {
            fixture.exe.expect_errors = .{ .contains = message };
            test_step.dependOn(&fixture.exe.step);
        } else {
            fixture.exe.getEmittedBin().addStepDependencies(test_step);
        }
    }

    var lp_images: [std.enums.values(LpImage).len]*MicroBuild.Firmware = undefined;
    for (std.enums.values(LpImage)) |image| {
        const lp = mb.add_firmware(.{
            .name = b.fmt("esp32_c6_lp_{s}", .{@tagName(image)}),
            .target = mb.ports.esp.chips.esp32_c6_lp,
            .optimize = optimize,
            .root_source_file = b.path(b.fmt("src/lp_{s}.zig", .{@tagName(image)})),
        });
        lp_images[@backingInt(image)] = lp;
        if (maybe_example == null or std.mem.indexOf(u8, b.fmt("esp32_c6_lp_{s}", .{@tagName(image)}), maybe_example.?) != null) {
            install_image(mb, lp, app_partition_size);
            mb.install_firmware(lp, .{ .format = .elf });
        }
    }

    const lp_refusals = b.step("test-lp-deep", "Check ESP32-C6 companion compile-time refusals");
    test_step.dependOn(lp_refusals);
    for (std.enums.values(LpDeepRefusal)) |refusal| {
        const settings = b.addOptions();
        settings.addOption(LpDeepRefusal, "refusal", refusal);
        settings.addOption(bool, "hp_bench", refusal.hp_bench());
        settings.addOption(bool, "lp", refusal == .local_irq or refusal == .lp_halt or refusal == .lp_i2c_probe);
        const fw = mb.add_firmware(.{
            .name = b.fmt("lp_deep_refuse_{s}", .{@tagName(refusal)}),
            .target = switch (refusal) {
                .direct_boot => mb.ports.esp.chips.esp32_c6_direct_boot,
                .local_irq, .lp_halt, .lp_i2c_probe => mb.ports.esp.chips.esp32_c6_lp,
                else => if (refusal.hp_bench()) mb.ports.esp.chips.esp32_c6_lp_bench else mb.ports.esp.chips.esp32_c6,
            },
            .optimize = .ReleaseSmall,
            .root_source_file = b.path("src/lp_deep_refusals.zig"),
        });
        fw.exe.root_module.addOptions("lp_deep_refusal", settings);
        // A ROM extern resolves only when the fixture emits a linked ELF.
        switch (refusal) {
            .bench_rom_cpu, .bench_rom_system => _ = fw.exe.getEmittedBin(),
            else => {},
        }
        fw.exe.expect_errors = .{ .contains = switch (refusal) {
            .overlap => "ESP32-C6 LP companion pads overlap",
            .missing_descriptor => "ESP32-C6 LP companion requires a descriptor",
            .direct_boot => "ESP32-C6 LP companion requires a C6 flash image boot",
            .manual_ext1 => "ESP32-C6 LP companion requires startup EXT1 hold release",
            .legacy_config => "expected type 'hal.sleep_c6.CompanionConfig', found 'hal.sleep_c6.Config'",
            .light_sleep => "ESP32-C6 LP companion does not support HP light sleep",
            .raw_load => "ESP32-C6 LP companion startup owns image loading",
            .mailbox => "ESP32-C6 LP companion requires directional mailbox access",
            .local_irq => "ESP32-C6 LP companion service owns local IRQ delivery",
            .lp_halt => "ESP32-C6 LP companion uses guarded interrupt wait or PMU sleep",
            .lp_i2c_probe => "ESP32-C6 LP I2C transfers require the LP I2C descriptor",
            .bench_watchdog_disable => "companion bench must preserve its RTC watchdog deadline",
            .bench_app_restart => "companion bench must use reset_companion_bench",
            .bench_raw_sleep => "companion bench must use enter_companion_bench_deep_sleep",
            .bench_sleep_request => "'request_sleep' is not marked 'pub'",
            .bench_rom_cpu => "undefined symbol: esp_rom_software_reset_cpu",
            .bench_rom_system => "undefined symbol: esp_rom_software_reset_system",
        } };
        lp_refusals.dependOn(&fw.exe.step);
    }

    const lp_journal_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/lp_bench_journal.zig"),
        .target = b.graph.host,
    }) });
    test_step.dependOn(&b.addRunArtifact(lp_journal_tests).step);

    const lp_entry_check = b.addExecutable(.{
        .name = "check-lp-companion-entry",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/check_lp_companion_entry.zig"),
            .target = b.graph.host,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lp_entry_check.root_module })).step);

    // Cover both wait paths even when the host tests run in Debug.
    for ([_]LpDeepVariant{ .timer_irq, .timer_pmu }) |variant| {
        const fixture_settings = b.addOptions();
        fixture_settings.addOption(LpDeepVariant, "variant", variant);
        const name = b.fmt("esp32_c6_lp_entry_fixture_{s}", .{@tagName(variant)});
        const lp_entry_fixture = add_lp_companion(b, mb, name, .ReleaseSmall, fixture_settings);
        const check_fixture = b.addRunArtifact(lp_entry_check);
        check_fixture.addFileArg(lp_entry_fixture.exe.getEmittedBin());
        test_step.dependOn(&check_fixture.step);
    }

    var includes_companion = false;
    for (std.enums.values(LpDeepVariant)) |variant| {
        const name = b.fmt("selftest_lp_deep_{s}", .{@tagName(variant)});
        if (maybe_example) |selected| {
            if (std.mem.indexOf(u8, name, selected) == null) continue;
        }
        includes_companion = true;
        const settings = b.addOptions();
        settings.addOption(LpDeepVariant, "variant", variant);
        // The LP UART PMU Debug image overlaps the reserved LP stack.
        // Optimize that LP image while keeping safety checks and the HP image in Debug.
        const lp_optimize: std.builtin.OptimizeMode = if (variant == .uart_pmu and optimize == .debug) .safe else optimize;
        const lp = add_lp_companion(b, mb, b.fmt("esp32_c6_lp_deep_{s}", .{@tagName(variant)}), lp_optimize, settings);
        const check_entry = b.addRunArtifact(lp_entry_check);
        check_entry.addFileArg(lp.exe.getEmittedBin());
        if (variant == .stop_faulted) check_entry.addArg("--check-injected-trap");
        b.getInstallStep().dependOn(&check_entry.step);
        install_image(mb, lp, app_partition_size);
        mb.install_firmware(lp, .{ .format = .elf });

        const hp = add_hp_companion(b, mb, b.fmt("esp32_c6_{s}", .{name}), optimize, settings, lp);
        install_image(mb, hp, app_partition_size);
        mb.install_firmware(hp, .{ .format = .elf });
    }
    if (includes_companion) b.getInstallStep().dependOn(lp_refusals);

    // An LP companion in a portable IEEE 802.15.4 image, waiting in WFI or PMU sleep.
    for ([_]bool{ false, true }) |pmu_sleep| {
        const suffix = if (pmu_sleep) "_pmu" else "";
        const name = b.fmt("selftest_lp_ieee802154{s}", .{suffix});
        if (maybe_example) |selected| {
            if (std.mem.indexOf(u8, name, selected) == null) continue;
        }
        const hp_name = b.fmt("esp32_c6_{s}", .{name});
        if (standalone_identity_check) |check|
            check.addArgs(&.{ "--example", name, "--image", hp_name });
        const settings = b.addOptions();
        settings.addOption(bool, "pmu_sleep", pmu_sleep);
        const lp = mb.add_firmware(.{
            .name = b.fmt("esp32_c6_lp_echo_companion{s}", .{suffix}),
            .target = mb.ports.esp.chips.esp32_c6_lp,
            .optimize = optimize,
            .root_source_file = b.path("src/lp_echo_companion.zig"),
        });
        lp.exe.root_module.error_tracing = false;
        lp.exe.root_module.addOptions("lp_echo_options", settings);
        const check_entry = b.addRunArtifact(lp_entry_check);
        check_entry.addFileArg(lp.exe.getEmittedBin());
        b.getInstallStep().dependOn(&check_entry.step);
        install_image(mb, lp, app_partition_size);
        mb.install_firmware(lp, .{ .format = .elf });
        const hp = mb.add_firmware(.{
            .name = hp_name,
            .target = mb.ports.esp.with_portable_ieee802154(mb.ports.esp.chips.esp32_c6),
            .optimize = optimize,
            .root_source_file = b.path("src/selftest_lp_ieee802154.zig"),
        });
        hp.exe.root_module.addOptions("lp_echo_options", settings);
        hp.exe.root_module.addAnonymousImport("lp_image", .{ .root_source_file = lp.get_emitted_bin(.binary) });
        install_image(mb, hp, app_partition_size);
        mb.install_firmware(hp, .{ .format = .elf });
    }

    const h2_ble_link = b.step("test-h2-ble-link", "Link the ESP32-H2 HCI and SMP self-tests");
    test_step.dependOn(h2_ble_link);

    const examples: []const Example = &.{
        .{ .name = "selftest_coex_wifi_ieee802154", .file = "src/coex_ieee802154.zig", .chips = &.{.esp32_c6}, .coex_peer = .wifi, .wifi_options = true, .features = .{ .image_boot_only = true, .flashless = false, .lwip = true } },
        .{ .name = "selftest_coex_ble_ieee802154", .file = "src/coex_ieee802154.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .coex_peer = .ble, .features = .{ .image_boot_only = true, .flashless = false } },
        .{ .name = "selftest_coex_wifi_ble_ieee802154", .file = "src/coex_ieee802154.zig", .chips = &.{.esp32_c6}, .coex_peer = .wifi_ble, .wifi_options = true, .features = .{ .image_boot_only = true, .flashless = false, .lwip = true } },
        .{ .name = "bench_coex_register_ownership", .file = "src/coex_ieee802154.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .coex_peer = .wifi, .wifi_options = true, .features = .{ .image_boot_only = true, .flashless = false, .lwip = true } },
        .{ .name = "bench_coex_shared_reset", .file = "src/coex_ieee802154.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .coex_peer = .ble, .features = .{ .image_boot_only = true, .flashless = false } },
        .{ .name = "bench_coex_startup_admission", .file = "src/coex_ieee802154.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .coex_peer = .ble, .features = .{ .image_boot_only = true, .flashless = false } },
        .{ .name = "kv_store_reset", .file = "src/kv_store_reset.zig", .chips = &.{ .esp32_c3, .esp32_c6 }, .features = .{ .image_boot_only = true } },
        // Radio heap exhaustion bench faults (docs/design/esp-radio.md, "Test plan").
        .{ .name = "bench_heap_fault_wifi_timer", .file = "src/bench_heap_fault.zig", .chips = &.{.esp32_c3}, .heap_fault = .{ .site = "timer_setfn", .radios = .wifi }, .features = .{ .image_boot_only = true } },
        .{ .name = "bench_heap_fault_ble_eventq", .file = "src/bench_heap_fault.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .ble = true, .heap_fault = .{ .site = "npl_eventq_init", .radios = .ble }, .features = .{ .image_boot_only = true } },
        .{ .name = "bench_heap_fault_triple_eventq", .file = "src/bench_heap_fault.zig", .chips = &.{.esp32_c6}, .heap_fault = .{ .site = "npl_eventq_init", .radios = .triple }, .features = .{ .image_boot_only = true, .flashless = false } },
        .{ .name = "bench_heap_fault_triple_timer", .file = "src/bench_heap_fault.zig", .chips = &.{.esp32_c6}, .heap_fault = .{ .site = "timer_setfn", .radios = .triple }, .features = .{ .image_boot_only = true, .flashless = false } },
        .{ .name = "bench_heap_fault_wifi_fail_stop", .file = "src/bench_heap_fault.zig", .chips = &.{.esp32_c6}, .heap_fault = .{ .site = "blob_malloc", .radios = .wifi, .fail_stop = true }, .features = .{ .image_boot_only = true } },
        .{ .name = "bench_heap_fault_ble_eventq_fail_stop", .file = "src/bench_heap_fault.zig", .chips = &.{.esp32_c6}, .ble = true, .heap_fault = .{ .site = "npl_eventq_init", .radios = .ble, .fail_stop = true }, .features = .{ .image_boot_only = true } },
        .{ .name = "bench_heap_fault_triple_eventq_fail_stop", .file = "src/bench_heap_fault.zig", .chips = &.{.esp32_c6}, .heap_fault = .{ .site = "npl_eventq_init", .radios = .triple, .fail_stop = true }, .features = .{ .image_boot_only = true, .flashless = false } },
        // The RAM placement check on a Debug build, which inlines only what the source forces.
        .{ .name = "bench_heap_fault_ble_eventq_fail_stop_debug", .file = "src/bench_heap_fault.zig", .chips = &.{.esp32_c6}, .ble = true, .heap_fault = .{ .site = "npl_eventq_init", .radios = .ble, .fail_stop = true, .debug = true }, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_espnow", .file = "src/selftest_espnow.zig", .chips = &.{ .esp32_c3, .esp32_c6 }, .xiao_board = true, .antenna_option = true, .features = .{ .image_boot_only = true } },
        .{ .name = "compile_wifi", .xiao_board = true, .antenna_option = true, .file = "src/compile_wifi.zig", .chips = &.{.esp32_c6}, .features = .{ .image_boot_only = true } },
        // Every C3 layout: the radio fail-stop's RAM placement check covers each one.
        .{ .name = "compile_wifi", .antenna_option = true, .file = "src/compile_wifi.zig", .chips = &.{.esp32_c3} },
        .{ .name = "selftest_ieee802154_sec", .file = "src/selftest_ieee802154_sec.zig", .chips = &.{.esp32_c6}, .legacy_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_systimer_guard", .file = "src/selftest_systimer_guard.zig", .guard_tick_hz = 1000, .chips = &.{.esp32_c6}, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_systimer_guard_1hz", .file = "src/selftest_systimer_guard.zig", .guard_tick_hz = 1, .chips = &.{.esp32_c6}, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ieee802154", .file = "src/selftest_ieee802154.zig", .chips = &.{.esp32_c6}, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ieee802154_iface", .file = "src/selftest_ieee802154_iface.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ieee802154_filter", .file = "src/selftest_ieee802154_filter.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ieee802154_backoff", .file = "src/selftest_ieee802154_backoff.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ieee802154_rng", .file = "src/selftest_ieee802154_rng.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ieee802154_timed", .file = "src/selftest_ieee802154_timed.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ieee802154_timed_gaps", .file = "src/selftest_ieee802154_timed_gaps.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ieee802154_timed_measure", .file = "src/selftest_ieee802154_timed_measure.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ieee802154_timed_measure_160", .file = "src/selftest_ieee802154_timed_measure_160.zig", .chips = &.{.esp32_c6}, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ieee802154_timed_measure_ble", .file = "src/selftest_ieee802154_timed_measure_coex.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .coex_peer = .ble, .features = .{ .image_boot_only = true, .flashless = false } },
        .{ .name = "selftest_ieee802154_timed_measure_wifi", .file = "src/selftest_ieee802154_timed_measure_coex.zig", .chips = &.{.esp32_c6}, .xiao_board = true, .antenna_option = true, .coex_peer = .wifi, .wifi_options = true, .features = .{ .image_boot_only = true, .flashless = false, .lwip = true } },
        .{ .name = "selftest_ieee802154_timed_ack", .file = "src/selftest_ieee802154_timed_ack.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ieee802154_timed_ack_ble", .file = "src/selftest_ieee802154_timed_ack_coex.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .coex_peer = .ble, .features = .{ .image_boot_only = true, .flashless = false } },
        .{ .name = "selftest_ieee802154_timed_ack_wifi", .file = "src/selftest_ieee802154_timed_ack_coex.zig", .chips = &.{.esp32_c6}, .xiao_board = true, .antenna_option = true, .coex_peer = .wifi, .wifi_options = true, .features = .{ .image_boot_only = true, .flashless = false, .lwip = true } },
        .{ .name = "selftest_ieee802154_timed_rxafter", .file = "src/selftest_ieee802154_timed_rxafter.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ieee802154_timed_scan", .file = "src/selftest_ieee802154_timed_scan.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ieee802154_timed_rxafter_wifi", .file = "src/selftest_ieee802154_timed_rxafter_wifi.zig", .chips = &.{.esp32_c6}, .xiao_board = true, .antenna_option = true, .coex_peer = .wifi, .wifi_options = true, .features = .{ .image_boot_only = true, .flashless = false, .lwip = true } },
        .{ .name = "bench_close", .file = "src/bench_close.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "bench_turnaround", .file = "src/bench_turnaround.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "coex_154_peer", .file = "src/coex_154_peer.zig", .chips = &.{.esp32_h2}, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "bench_ramp", .file = "src/bench_ramp.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "bench_cca_ed", .file = "src/bench_cca_ed.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "bench_watchdog", .file = "src/bench_watchdog.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "bench_sfd_service_latency", .file = "src/bench_sfd_service_latency.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "bench_sfd_service_latency_usj", .file = "src/bench_sfd_service_latency_usj.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .portable_ieee802154 = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_wifi_softap_echo", .xiao_board = true, .antenna_option = true, .file = "src/selftest_wifi_softap_echo.zig", .wifi_options = true, .softap_options = true, .features = .{ .image_boot_only = true, .flashless = false, .lwip = true } },
        .{ .name = "selftest_wifi_open_ap", .xiao_board = true, .antenna_option = true, .file = "src/selftest_wifi_open_ap.zig", .wifi_options = true, .features = .{ .image_boot_only = true, .flashless = false, .lwip = true } },
        .{ .name = "selftest_wifi_phy_i2c", .file = "src/selftest_wifi_phy_i2c.zig", .chips = &.{.esp32_c3}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_wifi_modes", .xiao_board = true, .antenna_option = true, .file = "src/selftest_wifi_modes.zig", .chips = &.{ .esp32_c3, .esp32_c6 }, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_wifi_tx_done", .xiao_board = true, .antenna_option = true, .file = "src/selftest_wifi_tx_done.zig", .wifi_options = true, .features = .{ .image_boot_only = true, .flashless = false, .lwip = true } },
        .{ .name = "softap", .xiao_board = true, .antenna_option = true, .file = "src/softap.zig", .softap_options = true, .features = .{ .image_boot_only = true, .flashless = false, .lwip = true } },
        .{ .name = "selftest_lp_irq", .file = "src/selftest_lp_irq.zig", .chips = &.{.esp32_c6}, .lp_image = .irq },
        .{ .name = "selftest_lp_i2c", .file = "src/selftest_lp_i2c.zig", .chips = &.{.esp32_c6}, .lp_image = .i2c },
        .{ .name = "selftest_lp_uart", .file = "src/selftest_lp_uart.zig", .chips = &.{.esp32_c6}, .lp_image = .uart },
        .{ .name = "selftest_lp_timer", .file = "src/selftest_lp_timer.zig", .chips = &.{.esp32_c6}, .lp_image = .timer },
        .{ .name = "selftest_lp_core", .file = "src/selftest_lp_core.zig", .chips = &.{.esp32_c6}, .lp_image = .counter },
        .{ .name = "selftest_i2c", .file = "src/selftest_i2c.zig" },
        .{ .name = "selftest_i2c", .file = "src/selftest_h2_i2c.zig", .chips = &.{.esp32_h2} },
        .{ .name = "selftest_i2s", .file = "src/selftest_i2s.zig" },
        .{ .name = "selftest_i2s", .file = "src/selftest_h2_i2s.zig", .chips = &.{.esp32_h2} },
        .{ .name = "selftest_parl_io", .file = "src/selftest_parl_io.zig", .chips = &.{.esp32_c6} },
        .{ .name = "selftest_parl_io", .file = "src/selftest_h2_parl_io.zig", .chips = &.{.esp32_h2} },
        .{ .name = "selftest_dedicated_gpio", .file = "src/selftest_dedicated_gpio.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_gdma", .file = "src/selftest_gdma.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_ecc", .file = "src/selftest_ecc.zig", .chips = &.{ .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_rsa", .file = "src/selftest_rsa.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_aes", .file = "src/selftest_aes.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_sha", .file = "src/selftest_sha.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_nvs", .file = "src/selftest_nvs.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_mcpwm", .file = "src/selftest_mcpwm.zig", .chips = &.{ .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_etm", .file = "src/selftest_etm.zig", .chips = &.{ .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_pcnt", .file = "src/selftest_pcnt.zig", .chips = &.{ .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_sigma_delta", .file = "src/selftest_sigma_delta.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_gpio_irq", .file = "src/selftest_gpio_irq.zig", .chips = &.{ .esp32_c3, .esp32_c6 } },
        .{ .name = "selftest_spi_dma", .file = "src/selftest_spi_dma.zig" },
        .{ .name = "selftest_spi_dma", .file = "src/selftest_h2_spi_dma.zig", .chips = &.{.esp32_h2} },
        .{ .name = "selftest_sleep_h2_light", .file = "src/selftest_sleep_h2.zig", .sleep_stage = 1, .chips = &.{.esp32_h2}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_h2_deep", .file = "src/selftest_sleep_h2.zig", .sleep_stage = 2, .chips = &.{.esp32_h2}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_h2_guard", .file = "src/selftest_sleep_h2.zig", .sleep_stage = 3, .chips = &.{.esp32_h2}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_h2_wake", .file = "src/selftest_sleep_h2_wake.zig", .sleep_stage = 4, .chips = &.{.esp32_h2}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_h2_wake_manual", .file = "src/selftest_sleep_h2_wake.zig", .sleep_stage = 5, .chips = &.{.esp32_h2}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_h2_boot_fault", .file = "src/selftest_sleep_h2_boot_fault.zig", .chips = &.{.esp32_h2} },
        .{ .name = "selftest_sleep_h2_recovery", .file = "src/selftest_sleep_h2_recovery.zig", .chips = &.{.esp32_h2}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_h2_timer", .file = "src/selftest_sleep_h2_timer.zig", .chips = &.{.esp32_h2} },
        .{ .name = "selftest_sleep_c6_regs", .file = "src/selftest_sleep_c6_regs.zig", .chips = &.{.esp32_c6} },
        .{ .name = "selftest_sleep_c6_s1", .file = "src/selftest_sleep_c6.zig", .sleep_stage = 1, .chips = &.{.esp32_c6} },
        .{ .name = "selftest_sleep_c6_s2", .file = "src/selftest_sleep_c6.zig", .sleep_stage = 2, .chips = &.{.esp32_c6} },
        .{ .name = "selftest_sleep_c6_s3", .file = "src/selftest_sleep_c6.zig", .sleep_stage = 3, .chips = &.{.esp32_c6} },
        .{ .name = "selftest_sleep_c6_s4", .file = "src/selftest_sleep_c6.zig", .sleep_stage = 4, .chips = &.{.esp32_c6}, .lp_image = .sleep },
        .{ .name = "selftest_sleep_c6_s5", .file = "src/selftest_sleep_c6.zig", .sleep_stage = 5, .chips = &.{.esp32_c6}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c6_s6", .file = "src/selftest_sleep_c6.zig", .sleep_stage = 6, .chips = &.{.esp32_c6} },
        .{ .name = "selftest_sleep_c6_s7", .file = "src/selftest_sleep_c6.zig", .sleep_stage = 7, .chips = &.{.esp32_c6}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c6_s8", .file = "src/selftest_sleep_c6.zig", .sleep_stage = 8, .chips = &.{.esp32_c6} },
        .{ .name = "selftest_sleep_c6_s9", .file = "src/selftest_sleep_c6_wake.zig", .sleep_stage = 9, .chips = &.{.esp32_c6}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c6_s10", .file = "src/selftest_sleep_c6_wake.zig", .sleep_stage = 10, .chips = &.{.esp32_c6}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c3_deep_timer", .file = "src/selftest_sleep_c3_deep.zig", .sleep_stage = 1, .chips = &.{.esp32_c3}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c3_deep_gpio_high", .file = "src/selftest_sleep_c3_deep.zig", .sleep_stage = 2, .chips = &.{.esp32_c3}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c3_deep_gpio_low", .file = "src/selftest_sleep_c3_deep.zig", .sleep_stage = 3, .chips = &.{.esp32_c3}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c3_deep_multi", .file = "src/selftest_sleep_c3_deep.zig", .sleep_stage = 4, .chips = &.{.esp32_c3}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c3_deep_retain", .file = "src/selftest_sleep_c3_deep.zig", .sleep_stage = 5, .chips = &.{.esp32_c3}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c3_deep_asserted", .file = "src/selftest_sleep_c3_deep.zig", .sleep_stage = 6, .chips = &.{.esp32_c3}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c3_deep_refusals", .file = "src/selftest_sleep_c3_deep.zig", .sleep_stage = 7, .chips = &.{.esp32_c3}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c3_deep_expired", .file = "src/selftest_sleep_c3_deep.zig", .sleep_stage = 8, .chips = &.{.esp32_c3}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c3_deep_recovery", .file = "src/selftest_sleep_c3_deep.zig", .sleep_stage = 9, .chips = &.{.esp32_c3}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c3_deep_pad_settle", .file = "src/selftest_sleep_c3_deep.zig", .sleep_stage = 10, .chips = &.{.esp32_c3}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c3_deep_usb", .file = "src/selftest_sleep_c3_deep.zig", .sleep_stage = 11, .chips = &.{.esp32_c3}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_c3_deep_pad_probe", .file = "src/selftest_sleep_c3_deep.zig", .sleep_stage = 12, .chips = &.{.esp32_c3}, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_sleep_s1", .file = "src/selftest_sleep.zig", .sleep_stage = 1, .chips = &.{.esp32_c3} },
        .{ .name = "selftest_sleep_s2", .file = "src/selftest_sleep.zig", .sleep_stage = 2, .chips = &.{.esp32_c3} },
        .{ .name = "selftest_sleep_s3", .file = "src/selftest_sleep.zig", .sleep_stage = 3, .chips = &.{.esp32_c3} },
        .{ .name = "selftest_sleep_s4", .file = "src/selftest_sleep.zig", .sleep_stage = 4, .chips = &.{.esp32_c3} },
        .{ .name = "selftest_sleep_s5", .file = "src/selftest_sleep.zig", .sleep_stage = 5, .chips = &.{.esp32_c3} },
        .{ .name = "selftest_sleep_s6", .file = "src/selftest_sleep.zig", .sleep_stage = 6, .chips = &.{.esp32_c3} },
        .{ .name = "selftest_sleep", .file = "src/selftest_sleep.zig", .sleep_stage = 4, .chips = &.{.esp32_c3} },
        .{ .name = "selftest_c6_ledc", .file = "src/selftest_c6_ledc.zig", .chips = &.{.esp32_c6} },
        .{ .name = "selftest_h2_ledc", .file = "src/selftest_c6_ledc.zig", .chips = &.{.esp32_h2} },
        .{ .name = "selftest_adc", .file = "src/selftest_h2_adc.zig", .chips = &.{.esp32_h2} },
        .{ .name = "selftest_rmt", .file = "src/selftest_h2_rmt.zig", .chips = &.{.esp32_h2} },
        .{ .name = "p4_sd_card", .file = "src/p4_sd_card.zig", .chips = &.{.esp32_p4} },
        .{ .name = "p4_ethernet_echo", .file = "src/p4_ethernet_echo.zig", .chips = &.{.esp32_p4} },
        .{ .name = "p4_sd_ethernet", .file = "src/p4_sd_ethernet.zig", .chips = &.{.esp32_p4} },
        .{ .name = "selftest_p4", .file = "src/selftest_p4.zig", .chips = &.{.esp32_p4} },
        .{ .name = "s31_user_mode", .file = "src/s31_user_mode.zig", .chips = &.{.esp32_s31} },
        .{ .name = "selftest_s31_mmu", .file = "src/selftest_s31_mmu.zig", .chips = &.{.esp32_s31} },
        .{ .name = "selftest_s31", .file = "src/selftest_s31.zig", .chips = &.{.esp32_s31} },
        .{ .name = "selftest_h2", .file = "src/selftest_h2.zig", .chips = &.{.esp32_h2} },
        .{ .name = "selftest_c6_core", .file = "src/selftest_c6_core.zig", .chips = &.{.esp32_c6}, .mac_option = true },
        .{ .name = "blinky", .file = "src/blinky.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .name = "custom_clock_config", .file = "src/custom_clock_config.zig", .chips = &.{ .esp32_c3, .esp32_c6 } },
        .{ .name = "gpio_input", .file = "src/gpio_input.zig", .chips = &.{ .esp32_c3, .esp32_c6 } },
        .{ .name = "i2c_accel", .file = "src/i2c_accel.zig" },
        .{ .name = "i2c_bus_scan", .file = "src/i2c_bus_scan.zig" },
        .{ .name = "i2c_temp", .file = "src/i2c_temp.zig" },
        .{ .name = "i2c_display_sh1106", .file = "src/i2c_display_sh1106.zig" },
        .{ .chips = &.{.esp32_c3}, .name = "i2c_display_ssd1306_c3_oled_042", .file = "src/i2c_display_ssd1306_c3_oled_042.zig" },
        .{ .name = "selftest_ledc_fade", .file = "src/selftest_ledc_fade.zig", .chips = &.{.esp32_c3} },
        .{ .name = "ledc_pwm_servo", .file = "src/ledc_pwm_servo.zig" },
        .{ .name = "stepper_driver", .file = "src/stepper_driver.zig" },
        .{ .name = "stepper_driver_dumb", .file = "src/stepper_driver_dumb.zig" },
        .{ .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .name = "selftest_uart", .file = "src/selftest_uart.zig" },
        .{ .chips = &.{ .esp32_c3, .esp32_c6 }, .name = "selftest_rmt", .file = "src/selftest_rmt.zig" },
        .{ .chips = &.{ .esp32_c3, .esp32_c6 }, .name = "selftest_shared_regs", .file = "src/selftest_shared_regs.zig" },
        .{ .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .name = "debug_attach_probe", .file = "src/debug_attach_probe.zig" },
        .{ .name = "selftest_temperature", .file = "src/selftest_temperature.zig", .chips = &.{.esp32_h2} },
        .{ .name = "selftest_rng", .file = "src/selftest_rng.zig", .chips = &.{ .esp32_c6, .esp32_h2 } },
        .{ .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .name = "selftest_timers", .file = "src/selftest_timers.zig" },
        .{ .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .name = "selftest_rwdt", .file = "src/selftest_rwdt.zig", .features = .{ .flashless = false } },
        .{ .chips = &.{.esp32_c6}, .name = "selftest_restart", .file = "src/selftest_restart.zig", .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_usj_hold_product", .file = "src/selftest_usj_hold_product.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_usj_hold_product_zero", .file = "src/selftest_usj_hold_product.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_usj_hold_service", .file = "src/selftest_usj_hold.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_usj_hold_timing_service", .file = "src/selftest_usj_hold.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_usj_hold_call", .file = "src/selftest_usj_hold.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_usj_hold_zero", .file = "src/selftest_usj_hold.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .xiao_board = true },
        .{ .name = "selftest_usj_hold_overflow_service", .file = "src/selftest_usj_hold.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_usj_hold_overflow_timing_service", .file = "src/selftest_usj_hold.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_usj_hold_overflow_call", .file = "src/selftest_usj_hold.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .name = "selftest_usj_log", .file = "src/selftest_usj_log.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .name = "selftest_usj", .file = "src/selftest_usj.zig" },
        .{ .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .name = "rtt_log", .file = "src/rtt_log.zig" },
        .{ .chips = &.{ .esp32_c3, .esp32_c6 }, .name = "selftest_usj_reenumerate", .file = "src/selftest_usj_reenumerate.zig" },
        .{ .name = "rp2350_xosc_witness", .file = "src/rp2350_xosc_witness.zig", .chips = &.{.esp32_c6} },
        .{ .name = "systimer", .file = "src/systimer.zig", .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 } },
        .{ .chips = &.{ .esp32_c3, .esp32_c6 }, .name = "selftest_twai", .file = "src/selftest_twai.zig" },
        .{ .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .name = "selftest_flash", .file = "src/selftest_flash.zig", .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_twai", .file = "src/selftest_h2_twai.zig", .chips = &.{.esp32_h2} },
        .{ .chips = &.{ .esp32_c3, .esp32_c6 }, .name = "selftest_adc", .file = "src/selftest_adc.zig" },
        .{ .name = "ws2812_blinky", .file = "src/ws2812_blinky.zig" },
        .{ .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .name = "rtos", .file = "src/rtos.zig" },
        .{ .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .name = "selftest_rtos", .file = "src/selftest_rtos.zig" },
        .{ .chips = &.{ .esp32_c3, .esp32_c6, .esp32_h2 }, .name = "selftest_rtos_3khz", .file = "src/selftest_rtos.zig" },
        .{ .chips = &.{ .esp32_c3, .esp32_c6 }, .name = "selftest_wifi_lifecycle", .xiao_board = true, .antenna_option = true, .file = "src/selftest_wifi_lifecycle.zig", .wifi_options = true, .features = .{
            .flashless = false,
            .lwip = true,
        } },
        .{ .chips = &.{ .esp32_c3, .esp32_c6 }, .name = "tcp_server", .xiao_board = true, .antenna_option = true, .file = "src/tcp_server.zig", .wifi_options = true, .features = .{
            .flashless = false,
            .lwip = true,
        } },
        .{ .name = "ble_mg24_peer", .file = "src/ble_mg24_peer.zig", .chips = &.{.esp32_h2}, .ble = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ble_hci", .file = "src/selftest_ble_hci.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .ble = true, .features = .{ .image_boot_only = true } },
        .{ .ble = true, .name = "selftest_ble_gate_peer", .file = "src/selftest_ble_gate_peer.zig", .chips = &.{.esp32_c6}, .xiao_board = true, .antenna_option = true, .features = .{ .image_boot_only = true } },
        .{ .name = "selftest_ble_smp", .file = "src/selftest_ble_smp.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .ble = true, .features = .{ .image_boot_only = true } },
        .{ .ble = true, .name = "ble_scan", .file = "src/ble_scan.zig", .chips = &.{.esp32_c6}, .ble_options = true },
        .{ .ble = true, .name = "ble_peripheral", .file = "src/ble_peripheral.zig", .chips = &.{.esp32_c6}, .ble_options = true, .features = .{ .image_boot_only = true } },
        .{ .ble = true, .name = "ble_central", .file = "src/ble_central.zig", .chips = &.{.esp32_c6}, .ble_options = true, .features = .{ .image_boot_only = true } },
        // The central for thread_ble_commissioning, which has its own build function.
        .{ .ble = true, .name = "thread_ble_commissioner", .file = "src/thread_ble_commissioner.zig", .chips = &.{ .esp32_c6, .esp32_h2 }, .xiao_board = true, .antenna_option = true, .features = .{ .image_boot_only = true } },
        // Wi-Fi + BLE coexistence; its BLE peer is the XIAO ESP32-C6 build below.
        .{ .ble = true, .name = "selftest_coex_wifi_ble", .file = "src/selftest_coex_wifi_ble.zig", .chips = &.{.esp32_c6}, .wifi_options = true, .features = .{ .image_boot_only = true, .flashless = false, .lwip = true } },
        // ESP-NOW with BLE advertising in a Wi-Fi + BLE image; flash it on both boards.
        .{ .ble = true, .name = "selftest_espnow_coex", .file = "src/selftest_espnow.zig", .chips = &.{.esp32_c6}, .xiao_board = true, .antenna_option = true, .features = .{ .image_boot_only = true } },
    };

    const board_examples: []const BoardExample = &.{
        .{
            .name = "board_blinky",
            .file = "src/xiao_esp32_c6_blinky.zig",
            .prefix = "xiao_esp32_c6",
            .target = mb.ports.esp.boards.seeedstudio.xiao_esp32_c6,
        },
        .{ .name = "selftest_i2c", .file = "src/selftest_i2c.zig", .prefix = "xiao_esp32_c6", .target = mb.ports.esp.boards.seeedstudio.xiao_esp32_c6 },
        // The radio examples again, for the XIAO ESP32-C6's rf switch (see ble_bench.run).
        .{ .ble = true, .name = "ble_scan", .file = "src/ble_scan.zig", .prefix = "xiao_esp32_c6", .target = mb.ports.esp.boards.seeedstudio.xiao_esp32_c6, .ble_options = true },
        .{ .ble = true, .name = "ble_peripheral", .file = "src/ble_peripheral.zig", .prefix = "xiao_esp32_c6", .target = mb.ports.esp.boards.seeedstudio.xiao_esp32_c6, .ble_options = true },
        .{ .ble = true, .name = "ble_central", .file = "src/ble_central.zig", .prefix = "xiao_esp32_c6", .target = mb.ports.esp.boards.seeedstudio.xiao_esp32_c6, .ble_options = true },
        .{ .ble = true, .name = "selftest_coex_ble_peer", .file = "src/selftest_coex_ble_peer.zig", .prefix = "xiao_esp32_c6", .target = mb.ports.esp.boards.seeedstudio.xiao_esp32_c6, .antenna_option = true },
        .{ .ble = true, .name = "coex_ble_central", .file = "src/coex_ble_central.zig", .prefix = "xiao_esp32_c6", .target = mb.ports.esp.boards.seeedstudio.xiao_esp32_c6, .antenna_option = true },
    };

    const flash_table_writes = b.addWriteFiles();
    const flash_table_bytes = partition_table_with("mz_flash_test", 0x1000, 0x100000);
    const flash_table_file = flash_table_writes.add("selftest_flash_partitions.bin", &flash_table_bytes);
    const partition_table = b.createModule(.{
        .root_source_file = mz_dep.path("port/espressif/esp/src/hal/partition_table.zig"),
    });
    const flash_reservation_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/flash_test_reservation.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "partition_table", .module = partition_table }},
    }) });
    flash_reservation_tests.root_module.addAnonymousImport("flash_test_partition_table", .{ .root_source_file = flash_table_file });
    test_step.dependOn(&b.addRunArtifact(flash_reservation_tests).step);

    var incompatible_selection = false;
    var installed_selection = false;
    // Check the scheduler and BLE controller callback paths in linked firmware.
    // Debug and ReleaseSafe add safety panics whose messages are in flash.
    const ram_placement_step = b.step("test-ram-placement", "Check scheduler, BLE, USB logger, AES and SHA RAM code in linked firmware");
    b.step("test-ble-ram", "Check BLE and shared RAM relocation placement").dependOn(ram_placement_step);

    // Linked fixtures exercise the RAM closure and direct-boot startup copy.
    const Case = @import("src/ble_ram_fixture/case.zig").Case;
    const ble_ram_layout = b.createModule(.{ .root_source_file = mz_dep.path("port/espressif/esp/tools/ble_ram_layout.zig") });
    const fixture_target = b.resolveTargetQuery(.{
        .cpu_arch = .riscv32,
        .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
        .cpu_features_add = std.Target.riscv.featureSet(&.{ .a, .c, .m }),
        .os_tag = .freestanding,
    });
    @TypeOf(esp).paired_ram_fixtures(b, b.path("src"), mz_dep.path("port/espressif/esp/tools/ble_ram_layout.zig"), ram_placement_checker, &.{ test_step, ram_placement_step });
    for (std.enums.values(Case)) |case| {
        if (case == .wifi_arbitration_flash or case == .wifi_table_flash or case == .missing_hci_drop_aliases) continue;
        const options = b.addOptions();
        options.addOption(Case, "case", case);
        const fixture = b.addExecutable(.{
            .name = b.fmt("ble-ram-fixture-{t}", .{case}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/ble_ram_fixture/fixture.zig"),
                .target = fixture_target,
                .optimize = .ReleaseSmall,
                .strip = false,
            }),
        });
        fixture.root_module.addOptions("fixture_options", options);
        fixture.root_module.addImport("ble_ram_layout", ble_ram_layout);
        fixture.entry = .disabled;
        fixture.link_emit_relocs = true;
        const direct_boot_override: ?[]const u8 = switch (case) {
            .clean_direct_boot_copy => "",
            .wrong_direct_boot_copy => "fixture_flash_vma_shift = 0x100;\n",
            .truncated_direct_boot_copy => "fixture_copy_end = ADDR(.ram_text);\n",
            .extra_ram_outside_copy => "fixture_copy_end = ADDR(.extra_ram);\n",
            .extra_ram_wrong_load => "fixture_extra_load_shift = 4;\n",
            else => null,
        };
        if (direct_boot_override) |override| {
            const layout = b.path("src/ble_ram_fixture/direct_boot.ld");
            if (override.len == 0) {
                fixture.setLinkerScript(layout);
            } else {
                const script = b.addRunArtifact(esp.chips.esp32_c6.dep.artifact("cat"));
                script.addFileArg(b.addWriteFiles().add("override.ld", override));
                script.addFileArg(layout);
                fixture.setLinkerScript(script.addOutputFileArg("fixture.ld"));
            }
        } else {
            fixture.setLinkerScript(b.path("src/ble_ram_fixture/fixture.ld"));
        }
        const run = b.addRunArtifact(ram_placement_checker);
        run.addFileArg(fixture.getEmittedBin());
        run.addArg(if (case.requires_scheduler()) "--ble" else "--ble-only");
        if (direct_boot_override != null) run.addArg("--direct-boot-copy");
        if (case == .required_root_missing) run.addArgs(&.{ "--require", "hal.rtos.sleep" });
        if (case.diagnostic()) |diagnostic| {
            run.expectStdErrMatch(diagnostic);
            if (case == .truncated_direct_boot_copy)
                run.expectStdErrMatch(".data is outside the direct-boot startup copy destination");
            run.expectExitCode(1);
        } else run.expectExitCode(0);
        test_step.dependOn(&run.step);
        ram_placement_step.dependOn(&run.step);
        if (case == .scheduler_flash) {
            const invalid_options = b.addRunArtifact(ram_placement_checker);
            invalid_options.addFileArg(fixture.getEmittedBin());
            invalid_options.addArgs(&.{ "--ble-only", "--require", "hal.rtos.get_current_task" });
            invalid_options.expectStdErrMatch("--require cannot be used with --ble-only");
            invalid_options.expectExitCode(1);
            test_step.dependOn(&invalid_options.step);
            ram_placement_step.dependOn(&invalid_options.step);
        }
    }

    var ram_placement_images: usize = 0;
    for (examples) |example| {
        // If we specify example, only select the ones that match
        if (maybe_example) |selected_example|
            if (!std.mem.containsAtLeast(u8, example.name, 1, selected_example))
                continue;

        for (std.enums.values(TargetEnum)) |target_enum| {
            const c6_ble_scan = target_enum.chip() == .esp32_c6 and std.mem.eql(u8, example.name, "ble_scan");
            if (target_enum == .xiao_esp32_c6 and !example.xiao_board)
                continue;
            if (example.features.image_boot_only and !target_enum.is_image_boot())
                continue;
            // Cover the alternate BLE scan layouts in the same mode as the placement check.
            if (c6_ble_scan and !target_enum.is_image_boot() and optimize != .small)
                continue;
            // C6 lwIP images need flash capacity for the Wi-Fi blobs and TCP/IP stack;
            // build the image-boot target, excluding direct-boot and RAM-only variants.
            if (example.features.lwip and target_enum.chip() == .esp32_c6 and !target_enum.is_image_boot())
                continue;

            if (!example.features.flashless and std.mem.containsAtLeast(u8, @tagName(target_enum), 1, "flashless"))
                continue;

            if (std.mem.findScalar(Chip, example.chips, target_enum.chip()) == null)
                continue;

            const target_desc: TargetDescription = if (target_enum == .esp32_p4_function_ev_board and p4_revision == .v1)
                .{
                    .prefix = "esp32_p4_function_ev_board_v1",
                    .target = mb.ports.esp.boards.espressif.esp32_p4_function_ev_board_v1,
                }
            else
                target_enum.get_target_desc(mb);
            // Coexistence examples select neither driver flag: coexistence changes them on purpose.
            // The rules above that depend on the build mode skip no such example.
            if (standalone_identity_check) |check| {
                if (example.portable_ieee802154 or example.legacy_ieee802154)
                    check.addArgs(&.{ "--example", example.name, "--image", b.fmt("{s}_{s}", .{ target_desc.prefix, example.name }) });
            }
            const fault_image = target_enum == .esp32_c6 and coex_fault != .off and
                std.mem.eql(u8, example.name, "selftest_coex_wifi_ble_ieee802154");
            const release_fault_image = fault_image and (coex_fault == .join or coex_fault == .readback);
            const is_coex_bench = std.mem.startsWith(u8, example.name, "bench_coex_");
            const shared_reset_bench = std.mem.eql(u8, example.name, "bench_coex_shared_reset");
            const h2_pair = target_enum.chip() == .esp32_h2 and example.coex_peer != null;
            const coex_peer = if (is_coex_bench and h2_pair)
                // The H2 has no Wi-Fi.
                coex_bench_peer orelse .ble
            else if (is_coex_bench and (shared_reset_bench or coex_bench_peer != .wifi_ble))
                coex_bench_peer orelse example.coex_peer
            else
                example.coex_peer;
            if (h2_pair and coex_peer != .ble) {
                incompatible_selection = true;
                continue;
            }
            // The load beside a connection qualifies the C6. The H2 offers no timed
            // operations beside BLE, and its SRAM does not hold the measuring image.
            if (h2_pair and timed_pair_connected and std.mem.startsWith(u8, example.name, "selftest_ieee802154_timed_"))
                continue;
            const wifi_pair = coex_peer == .wifi or coex_peer == .wifi_ble;
            const use_coex_wifi = wifi_pair and (is_coex_bench or coex_isolation == .contended or coex_isolation == .wifi_only);
            const use_coex_ble = (coex_peer == .ble or coex_peer == .wifi_ble) and
                (is_coex_bench or coex_isolation == .contended or coex_isolation == .ble_only);
            if (coex_peer != null and !is_coex_bench and
                ((coex_isolation == .wifi_only and !wifi_pair) or
                    (coex_isolation == .ble_only and coex_peer == .wifi)))
            {
                incompatible_selection = true;
                continue;
            }
            installed_selection = true;
            // Keep symbols without pulling the Debug runtime into internal RAM. The H2 BLE
            // images need it too: a Debug H2 SMP self-test leaves less DRAM than the boot stack needs.
            const compact_debug = (coex_peer != null or (example.ble and target_enum.chip() == .esp32_h2)) and
                optimize == .debug;

            // `add_firmware` basically works like addExecutable, but takes a
            // `microzig.Target` for target instead of a `std.zig.CrossTarget`.
            //
            // The target will convey all necessary information on the chip,
            // cpu and potentially the board as well.
            const triple_heap_fault = if (example.heap_fault) |fault| fault.radios == .triple else false;
            const fw = mb.add_firmware(.{
                .name = b.fmt("{s}_{s}", .{ target_desc.prefix, example.name }),
                .target = if (coex_peer != null or triple_heap_fault)
                    mb.ports.esp.with_portable_ieee802154_coex(target_desc.target)
                else if (example.portable_ieee802154)
                    mb.ports.esp.with_portable_ieee802154(target_desc.target)
                else if (std.mem.eql(u8, example.file, "src/selftest_sleep_c3_deep.zig"))
                    esp.with_c3_deep_sleep(target_desc.target)
                else if (example.ble)
                    mb.ports.esp.with_ble(target_desc.target)
                else
                    target_desc.target,
                // A heap fault bench is a ReleaseSmall image in every build mode,
                // or a Debug one when it asks.
                .optimize = if (example.heap_fault) |fault|
                    (if (fault.debug) .debug else .small)
                else if (compact_debug) .small else optimize,
                .root_source_file = b.path(if (coex_154_peer and std.mem.eql(u8, example.name, "bench_turnaround"))
                    "src/ieee802154_coex_peer.zig"
                else
                    example.file),
            });
            if (std.mem.eql(u8, example.name, "s31_user_mode")) {
                const user = b.addExecutable(.{
                    .name = "s31_user",
                    .root_module = b.createModule(.{
                        .root_source_file = b.path("src/s31_user/main.zig"),
                        .target = b.resolveTargetQuery(fw.target.zig_target),
                        .optimize = .small,
                    }),
                });
                user.setLinkerScript(b.path("src/s31_user/user.ld"));
                const image = b.addObjCopy(user.getEmittedBin(), .{ .format = .binary, .only_section = ".user" });
                fw.exe.root_module.addAnonymousImport("user_image", .{ .root_source_file = image.getOutput() });
            }
            if (std.mem.eql(u8, example.name, "p4_sd_card")) {
                const fatfs = b.lazyDependency("fatfs", .{}) orelse continue;
                const target = b.resolveTargetQuery(fw.target.zig_target);
                const fat = @import("example_support").add_fatfs(b, fatfs, target, optimize, exfat, "foundation_libc");
                const sd_test = b.createModule(.{
                    .root_source_file = b.dependency("example_support", .{}).path("sd_card_test.zig"),
                    .target = target,
                    .optimize = optimize,
                });
                sd_test.addImport("microzig", fw.exe.root_module.import_table.get("microzig").?);
                sd_test.addImport("fatfs", fat);
                fw.exe.root_module.addImport("sd_test", sd_test);
                const options = b.addOptions();
                options.addOption(bool, "raw_test", raw_test);
                fw.exe.root_module.addOptions("sd_options", options);
            }
            if (std.mem.eql(u8, example.name, "p4_ethernet_echo") or std.mem.eql(u8, example.name, "p4_sd_ethernet")) {
                const net = b.dependency("net", .{
                    .target = b.resolveTargetQuery(fw.target.zig_target),
                    .optimize = optimize,
                    .mem_size = @as(usize, 12 * 1024),
                    .pbuf_pool_size = @as(usize, 12),
                    .ip_reass_max_pbufs = @as(u16, 3),
                    .tcp_queue_ooseq = false,
                });
                fw.exe.root_module.addImport("sd_ethernet", b.createModule(.{
                    .root_source_file = b.dependency("example_support", .{}).path("sd_ethernet.zig"),
                    .imports = &.{.{ .name = "microzig", .module = fw.core_mod }},
                }));
                fw.exe.root_module.addImport("ethernet_echo", b.createModule(.{
                    .root_source_file = b.dependency("example_support", .{}).path("ethernet_echo.zig"),
                    .imports = &.{ .{ .name = "microzig", .module = fw.core_mod }, .{ .name = "net", .module = net.module("net") } },
                }));
            }
            if (target_enum == .esp32_p4_function_ev_board) {
                const options = b.addOptions();
                options.addOption(bool, "uart_console", p4_board == .v1_4);
                fw.core_mod.import_table.get("board").?.addOptions("p4_board_options", options);
            }
            // ReleaseSmall does not unwind on target (panic traces walk frame
            // pointers, and a trap report prints raw addresses for offline ELF
            // lookup), so leave the app partition for code.
            if ((coex_peer != null or std.mem.eql(u8, example.name, "selftest_coex_wifi_ble")) and optimize == .small)
                fw.exe.root_module.unwind_tables = .none;
            if (example.heap_fault) |fault| {
                fw.exe.root_module.unwind_tables = .none;
                const options = b.addOptions();
                options.addOption([]const u8, "site", fault.site);
                options.addOption([]const u8, "radios", @tagName(fault.radios));
                options.addOption(bool, "fail_stop", fault.fail_stop);
                fw.exe.root_module.addOptions("heap_fault_options", options);
            }
            if (compact_debug) {
                fw.exe.root_module.strip = false;
                // The H2 has no RAM for the timed suites with safety checks in the HAL.
                if (!wifi_pair and !(h2_pair and std.mem.startsWith(u8, example.name, "selftest_ieee802154_timed"))) fw.core_mod.import_table.get("hal").?.optimize = .ReleaseSafe;
            }
            if (coex_154_peer and std.mem.eql(u8, example.name, "bench_turnaround")) {
                const options = b.addOptions();
                options.addOption(u16, "short", coex_ieee802154_peer orelse 3);
                fw.exe.root_module.addOptions("coex_peer_options", options);
            }
            if (coex_peer) |peer| {
                const options = b.addOptions();
                options.addOption(bool, "wifi", wifi_pair);
                options.addOption(bool, "debug_build", compact_debug and !wifi_pair);
                options.addOption(bool, "ble", peer != .wifi);
                options.addOption([]const u8, "start_order", @tagName(coex_start_order));
                options.addOption([]const u8, "isolation", @tagName(coex_isolation));
                options.addOption(bool, "qualify", coex_qualify and !is_coex_bench);
                options.addOption(?[]const u8, "wifi_peer", coex_wifi_peer);
                options.addOption(bool, "timed_pair_connected", timed_pair_connected);
                options.addOption(bool, "wifi_ssid_configured", station_ssid != null);
                options.addOption(?u48, "ble_peer", if (coex_ble_peer) |value| parse_mac(value) orelse @panic("invalid coex_ble_peer") else null);
                options.addOption(?u16, "ieee802154_peer", coex_ieee802154_peer);
                options.addOption(bool, "ieee802154_first", zw_first);
                options.addOption([]const u8, "suite", example.name);
                options.addOption(u8, "run", coex_run);
                options.addOption(u32, "cpu_clk_hz", if (h2_pair) switch (coex_cpu_mhz) {
                    .@"48" => 48_000_000,
                    .@"64" => 64_000_000,
                    .@"96" => 96_000_000,
                } else 160_000_000);
                options.addOption(bool, "use_ieee802154", is_coex_bench or coex_isolation == .contended or coex_isolation == .ieee802154_only);
                options.addOption(bool, "use_wifi", use_coex_wifi);
                options.addOption(bool, "use_ble", use_coex_ble);
                options.addOption(bool, "post_claim_failure", coex_post_claim_failure and !wifi_pair and
                    std.mem.eql(u8, example.name, "bench_coex_startup_admission"));
                options.addOption(bool, "admission_after_deinit", coex_admission_after_deinit);
                options.addOption(bool, "admission_quarantine", coex_admission_quarantine);
                options.addOption(bool, "public_temperature", coex_public_temperature);
                options.addOption(u32, "inject_mask_us", if (shared_reset_bench) coex_inject_mask_us else 0);
                options.addOption(bool, "inject_before_pulse", shared_reset_bench and coex_inject_before_pulse);
                options.addOption(bool, "fault_record", coex_fault_record);
                options.addOption(bool, "fault_record_cost", coex_fault_record_cost);
                options.addOption(bool, "irq_load", coex_irq_load and std.mem.eql(u8, example.name, "selftest_coex_wifi_ieee802154"));
                // Only the pair self-tests run the injected TX; other images ignore the option.
                options.addOption(bool, "fault_record_inject", coex_fault_record_inject and !is_coex_bench and peer != .wifi_ble);
                if (fault_image)
                    options.addOption(@TypeOf(coex_fault), "fault", coex_fault);
                fw.exe.root_module.addOptions("pair_options", options);
                fw.exe.getEmittedBin().addStepDependencies(pair_step);
            }

            if (example.ble and target_enum.chip() == .esp32_h2)
                fw.exe.getEmittedBin().addStepDependencies(h2_ble_link);

            if (std.mem.eql(u8, example.name, "selftest_wifi_phy_i2c") and target_enum == .esp32_c3) {
                fw.exe.root_module.strip = false;
                const check = b.addRunArtifact(b.addExecutable(.{
                    .name = "check-phy-i2c-symbols",
                    .root_module = b.createModule(.{
                        .root_source_file = b.path("src/check_phy_i2c_symbols.zig"),
                        .target = b.graph.host,
                    }),
                }));
                check.addFileArg(fw.exe.getEmittedBin());
                b.step("test-phy-i2c-link", "Check the C3 Wi-Fi ELF for strong PHY bus hooks").dependOn(&check.step);
                test_step.dependOn(&check.step);
            }

            const ble_ram_image = c6_ble_scan or std.mem.eql(u8, example.name, "thread_ble_commissioner") or switch (target_enum) {
                .esp32_c6 => std.mem.eql(u8, example.name, "selftest_coex_wifi_ble") or
                    use_coex_ble,
                .esp32_h2 => std.mem.eql(u8, example.name, "selftest_ble_hci") or use_coex_ble,
                else => false,
            };
            const scheduler_image = (target_enum == .esp32_c3 or target_enum == .esp32_c6 or target_enum == .esp32_h2) and
                std.mem.eql(u8, example.name, "selftest_rtos");
            const guard_image = example.guard_tick_hz != null or
                (target_enum.chip() == .esp32_c6 and std.mem.eql(u8, example.name, "compile_wifi") and !systimer_guard_off);
            const portable_image = target_enum == .esp32_c6 and std.mem.eql(u8, example.name, "selftest_ieee802154");
            const portable_clock_image = std.mem.eql(u8, example.name, "selftest_ieee802154_iface");
            const crypto_image = std.mem.eql(u8, example.name, "selftest_aes") or std.mem.eql(u8, example.name, "selftest_sha");
            const usj_product = std.mem.eql(u8, example.name, "selftest_usj_hold_product");
            const usj_product_zero = std.mem.eql(u8, example.name, "selftest_usj_hold_product_zero");
            const usj_zero = usj_product_zero or std.mem.eql(u8, example.name, "selftest_usj_hold_zero");
            const usj_zero_image = usj_zero and (target_enum == .esp32_c3 or target_enum == .esp32_c6 or target_enum == .esp32_h2);
            // The C3 Wi-Fi image class for the radio fail-stop roots, in each C3 layout.
            const c3_wifi_image = target_enum.chip() == .esp32_c3 and std.mem.eql(u8, example.name, "compile_wifi");
            // The heap fault benches: the option images link `slot_failed_stop`.
            const heap_fault_image = example.heap_fault != null;
            // A Debug bench checks the fail-stop and record roots alone: the
            // scheduler and vendor-table roots still lean on ReleaseSmall inlining.
            const debug_heap_fault = if (example.heap_fault) |fault| fault.debug else false;
            if ((heap_fault_image or ble_ram_image or scheduler_image or guard_image or portable_image or portable_clock_image or crypto_image or usj_product or usj_zero_image or coex_peer != null or c3_wifi_image) and optimize == .small) {
                ram_placement_images += 1;
                fw.exe.root_module.strip = false;
                fw.exe.link_emit_relocs = true;
                const check = b.addRunArtifact(ram_placement_checker);
                check.addFileArg(fw.exe.getEmittedBin());
                if (ble_ram_image and !release_fault_image) {
                    check.addArg("--ble");
                    // Coexistence images allocate the BLE hooks from the shared radio heap.
                    if (use_coex_ble or (target_enum == .esp32_c6 and std.mem.eql(u8, example.name, "selftest_coex_wifi_ble")))
                        check.addArg("--shared-heap");
                }
                if (portable_clock_image) check.addArg("--clock");
                if (target_enum.chip() == .esp32_c6 and portable_clock_image) {
                    const scheduler_check = b.addRunArtifact(ram_placement_checker);
                    scheduler_check.addFileArg(fw.exe.getEmittedBin());
                    ram_placement_step.dependOn(&scheduler_check.step);
                    b.getInstallStep().dependOn(&scheduler_check.step);
                }
                if (crypto_image) check.addArg("--crypto");
                if (usj_product or usj_zero_image) {
                    check.addArg("--usj");
                    if (target_enum == .esp32_c3) check.addArg("--usj-c3");
                    if (usj_zero_image) check.addArg("--zero-hold");
                }
                if (use_coex_wifi and !release_fault_image) check.addArg("--wifi-table");
                if (c6_ble_scan and target_enum == .esp32_c6_direct_boot) check.addArg("--direct-boot-copy");
                if (fault_image) check.addArg("--fault-trap");
                if (debug_heap_fault)
                    check.addArg("--radio-fatal-only")
                else if ((ble_ram_image or coex_peer != null or c3_wifi_image or heap_fault_image) and !fault_image)
                    check.addArg("--radio-fatal");
                ram_placement_step.dependOn(&check.step);
                b.getInstallStep().dependOn(&check.step);
                if (coex_peer != null) {
                    const enhanced = std.mem.startsWith(u8, example.name, "selftest_ieee802154_timed");
                    if (wifi_pair) add_stack_check(b, stack_depth_checker, fw, b.getInstallStep(), "hal.radio.ieee802154_pause.run", stacks.admission_task(enhanced, optimize));
                    add_stack_check(b, stack_depth_checker, fw, b.getInstallStep(), "_interrupt29_handler_c", stacks.interrupt(enhanced, optimize));
                }
            }

            // The Wi-Fi library gives its task 3584 bytes. The event path may take half: the library's
            // own calls and `on_event` need the rest.
            if (std.mem.eql(u8, example.name, "compile_wifi") and optimize != .debug)
                add_stack_check(b, stack_depth_checker, fw, b.getInstallStep(), "hal.radio.osi.esp_event_post", 3584 / 2);

            if (std.mem.startsWith(u8, example.name, "selftest_usj_hold_")) {
                const options = b.addOptions();
                options.addOption(bool, "service_mode", std.mem.endsWith(u8, example.name, "_service") or usj_product);
                options.addOption(bool, "zero_hold", usj_zero);
                options.addOption(bool, "product_zero", usj_product_zero);
                options.addOption(bool, "timing_only", std.mem.endsWith(u8, example.name, "_timing_service"));
                options.addOption(bool, "overflow", std.mem.startsWith(u8, example.name, "selftest_usj_hold_overflow_"));
                fw.exe.root_module.addOptions("usj_hold_options", options);
            }

            if (std.mem.startsWith(u8, example.name, "selftest_ieee802154_timed")) {
                fw.exe.root_module.addImport("ieee802154_timed_peer", b.createModule(.{
                    .root_source_file = b.dependency("example_support", .{}).path("ieee802154_timed_peer.zig"),
                }));
            }

            if (std.mem.endsWith(u8, example.name, "kv_store_reset")) {
                fw.exe.root_module.addImport("kv_store_reset_workload", b.createModule(.{
                    .root_source_file = b.dependency("example_support", .{}).path("kv_store_reset_workload.zig"),
                    .imports = &.{.{ .name = "microzig", .module = fw.core_mod }},
                }));
            }

            if (target_enum == .esp32_h2 and std.mem.eql(u8, example.name, "selftest_nvs")) {
                const options = b.addOptions();
                options.addOption(u32, "table_offset", nvs_test_table_offset orelse 0x8000);
                fw.exe.root_module.addOptions("nvs_test_options", options);
            }

            const is_flash_test = std.mem.eql(u8, example.name, "selftest_flash");
            if (is_flash_test or std.mem.eql(u8, example.name, "selftest_ieee802154_timed_gaps")) {
                const options = b.addOptions();
                const table_offset = if (target_enum == .esp32_h2)
                    h2_flash_test_table_offset orelse flash_test_table_offset
                else
                    flash_test_table_offset;
                options.addOption(?u32, "table_offset", table_offset);
                fw.exe.root_module.addOptions("flash_test_options", options);
                fw.exe.root_module.addAnonymousImport("flash_test_partition_table", .{ .root_source_file = flash_table_file });
                if (is_flash_test) {
                    const filename = b.fmt("firmware/{s}_selftest_flash_partitions.bin", .{target_desc.prefix});
                    b.getInstallStep().dependOn(&b.addInstallFile(flash_table_file, filename).step);
                }
            }

            if (std.mem.eql(u8, example.name, "selftest_sleep_h2_timer") and target_enum == .esp32_h2) {
                const generated = fw.exe.root_module.import_table.get("microzig").?.import_table.get("chip").?;
                const shim = b.createModule(.{ .root_source_file = b.path("tools/sleep_h2_test_host.zig") });
                const chip = b.createModule(.{ .root_source_file = generated.root_source_file });
                chip.addImport("microzig", shim);
                shim.addImport("chip", chip);
                shim.addImport("drivers", b.createModule(.{ .root_source_file = mz_dep.path("drivers/src/root.zig") }));
                const mod = b.createModule(.{
                    .root_source_file = mz_dep.path("port/espressif/esp/src/hal/sleep_h2.zig"),
                    .target = b.graph.host,
                });
                mod.addImport("microzig", shim);
                mod.addImport("shared-registers", c3_host_module.import_table.get("shared-registers").?);
                const host_tests = b.addTest(.{ .root_module = mod });
                b.getInstallStep().dependOn(&b.addRunArtifact(host_tests).step);
            }

            if (std.mem.eql(u8, example.name, "selftest_rsa")) {
                if (switch (target_enum) {
                    .esp32_c3 => "ESP32-C3",
                    .esp32_c6 => "ESP32-C6",
                    .esp32_h2 => "ESP32-H2",
                    else => null,
                }) |chip_name| {
                    const generated_chip = fw.exe.root_module.import_table.get("microzig").?.import_table.get("chip").?;
                    const host_tests = b.addTest(.{
                        .name = b.fmt("rsa-{s}", .{chip_name}),
                        .root_module = b.createModule(.{
                            .root_source_file = b.path("tools/rsa_test.zig"),
                            .target = b.graph.host,
                        }),
                    });
                    const host = host_tests.root_module;
                    const host_options = b.addOptions();
                    host_options.addOption([]const u8, "chip_name", chip_name);
                    host.addOptions("options", host_options);
                    host.addImport("chip", b.createModule(.{
                        .root_source_file = generated_chip.root_source_file,
                        .imports = &.{.{ .name = "microzig", .module = host }},
                    }));
                    host.addImport("rsa", b.createModule(.{
                        .root_source_file = mz_dep.path("port/espressif/esp/src/hal/rsa.zig"),
                        .imports = &.{
                            .{ .name = "microzig", .module = host },
                            .{ .name = "shared-registers", .module = c3_host_module.import_table.get("shared-registers").? },
                        },
                    }));
                    const run_tests = b.addRunArtifact(host_tests);
                    rsa_tests.dependOn(&run_tests.step);
                    test_step.dependOn(&run_tests.step);
                }
            }

            if (std.mem.eql(u8, example.name, "selftest_sleep_c6_regs") and target_enum == .esp32_c6) {
                const generated_chip = fw.exe.root_module.import_table.get("microzig").?.import_table.get("chip").?;
                const c6_tests = b.step("test-sleep-c6", "Test C6 sleep clocks and compare PMU plans to IDF profiles");
                for ([_]enum { standalone, companion, bench }{ .standalone, .companion, .bench }) |variant| {
                    const host_tests = b.addTest(.{
                        .name = b.fmt("sleep_c6_{s}", .{@tagName(variant)}),
                        .root_module = b.createModule(.{
                            .root_source_file = b.path("tools/sleep_c6_plan_test.zig"),
                            .target = b.graph.host,
                        }),
                    });
                    const opts = b.addOptions();
                    opts.addOption(bool, "companion", variant != .standalone);
                    opts.addOption(bool, "bench", variant == .bench);
                    host_tests.root_module.addOptions("sleep-test-options", opts);
                    const host_chip = b.createModule(.{ .root_source_file = generated_chip.root_source_file });
                    host_chip.addImport("microzig", host_tests.root_module);
                    const hal = b.createModule(.{ .root_source_file = mz_dep.path("port/espressif/esp/src/hal/test_sleep_c6.zig") });
                    hal.addImport("microzig", host_tests.root_module);
                    host_tests.root_module.addImport("chip", host_chip);
                    host_tests.root_module.addImport("drivers", b.createModule(.{ .root_source_file = mz_dep.path("drivers/src/root.zig") }));
                    host_tests.root_module.addImport("hal", hal);
                    hal.addImport("shared-registers", c3_host_module.import_table.get("shared-registers").?);
                    const run_tests = b.addRunArtifact(host_tests);
                    c6_tests.dependOn(&run_tests.step);
                    b.getInstallStep().dependOn(&run_tests.step);
                    test_step.dependOn(&run_tests.step);
                    if (variant == .standalone) {
                        const clock_panic = b.addRunArtifact(b.addTest(.{ .root_module = host_tests.root_module, .test_runner = panic_runner }));
                        clock_panic.addArg("C6 clock change during an RSA operation panics before any write");
                        c6_tests.dependOn(&clock_panic.step);
                        test_step.dependOn(&clock_panic.step);
                    }
                }
                const check_vectors = b.addSystemCommand(&.{ "python3", "tools/sleep_c6_idf_reference.py", "--check" });
                b.step("check-sleep-c6-idf", "Regenerate and compare C6 vectors using ESP-IDF v5.5.1").dependOn(&check_vectors.step);
            }

            if (example.lp_image) |image| {
                fw.exe.root_module.addAnonymousImport("lp_image", .{ .root_source_file = lp_images[@backingInt(image)].get_emitted_bin(.binary) });
            }

            if (std.mem.eql(u8, example.file, "src/selftest_sleep_c3_deep.zig"))
                @TypeOf(esp).configure_c3_deep_image(fw.exe);

            if (example.guard_tick_hz) |tick_hz| {
                const options = b.addOptions();
                options.addOption(u32, "tick_hz", tick_hz);
                fw.exe.root_module.addOptions("systimer_guard_options", options);
            }
            if (std.mem.eql(u8, example.name, "compile_wifi")) {
                const options = b.addOptions();
                options.addOption(bool, "off", systimer_guard_off);
                fw.exe.root_module.addOptions("systimer_guard_options", options);
            }
            if (example.sleep_stage) |stage| {
                const options = b.addOptions();
                options.addOption(u8, "stage", stage);
                options.addOption(bool, "oled", sleep_report == .oled);
                fw.exe.root_module.addOptions("sleep_test_options", options);
            }

            if (std.mem.eql(u8, example.file, "src/selftest_s31.zig")) {
                const options = b.addOptions();
                options.addOption(bool, "rtos_fault", s31_rtos_fault);
                options.addOption(bool, "peripheral_guard_fault", s31_peripheral_guard_fault);
                options.addOption(bool, "dma_guard_fault", s31_dma_guard_fault);
                options.addOption(@TypeOf(s31_startup), "startup", s31_startup);
                fw.exe.root_module.addOptions("s31_options", options);
            }

            if (example.mac_option) {
                const options = b.addOptions();
                options.addOption(?u48, "expected_mac", expected_mac);
                fw.exe.root_module.addOptions("c6_core_options", options);
            }
            if (std.mem.eql(u8, example.file, "src/selftest_rtos.zig")) {
                const options = b.addOptions();
                options.addOption(u32, "tick_hz", if (std.mem.eql(u8, example.name, "selftest_rtos_3khz")) 3000 else 1000);
                fw.exe.root_module.addOptions("rtos_test_options", options);
            }

            if (std.mem.eql(u8, example.file, "src/selftest_espnow.zig")) {
                const options = b.addOptions();
                options.addOption(bool, "coex", std.mem.eql(u8, example.name, "selftest_espnow_coex"));
                fw.exe.root_module.addOptions("espnow_options", options);
            }
            if (std.mem.eql(u8, example.name, "selftest_coex_wifi_ble")) {
                const options = b.addOptions();
                options.addOption(bool, "ble_first", coex_ble_first);
                fw.exe.root_module.addOptions("coex_options", options);
            }
            if (std.mem.eql(u8, example.name, "selftest_ble_gate_peer")) {
                const options = b.addOptions();
                options.addOption(bool, "central", gate_peer_central);
                fw.exe.root_module.addOptions("ble_gate_options", options);
            }
            if (std.mem.eql(u8, example.name, "selftest_ble_smp")) {
                const options = b.addOptions();
                options.addOption(SmpRole, "role", smp_role);
                options.addOption(SmpMethod, "method", smp_method);
                options.addOption(?u48, "peer_address", smp_peer_address);
                fw.exe.root_module.addOptions("smp_options", options);
            }
            if (std.mem.eql(u8, example.name, "thread_ble_commissioner")) {
                const options = b.addOptions();
                options.addOption([]const u8, "dataset", thread_dataset);
                options.addOption([]const u8, "second_dataset", thread_dataset_2);
                options.addOption(u32, "ping_ms", thread_ping_ms);
                options.addOption(u32, "reconnect_s", thread_reconnect_s);
                fw.exe.root_module.addOptions("commissioner_options", options);
            }
            if (std.mem.eql(u8, example.name, "ble_mg24_peer")) {
                fw.exe.root_module.addImport("bench", b.createModule(.{
                    .root_source_file = mz_dep.path("examples/silabs/efr32/src/ble_selftest_link.zig"),
                    .imports = &.{.{ .name = "microzig", .module = fw.core_mod }},
                }));
            }
            if (example.ble_options) add_ble_options(b, fw, ble_scan_seconds, ble_peer_name);
            if (example.ble_options or example.antenna_option) add_antenna_option(b, fw, antenna);

            if (example.wifi_options or wifi_pair) {
                const options = b.addOptions();
                options.addOption([]const u8, "ssid", wifi_ssid);
                options.addOption([]const u8, "password", wifi_password);
                options.addOption([]const u8, "auth", wifi_auth);
                fw.exe.root_module.addOptions("wifi_options", options);
            }

            if (example.softap_options) {
                const options = b.addOptions();
                options.addOption([]const u8, "ssid", softap_ssid);
                options.addOption([]const u8, "password", softap_password);
                options.addOption(bool, "coex_wifi_echo", coex_wifi_echo);
                fw.exe.root_module.addOptions("softap_options", options);
                fw.exe.root_module.addImport("dhcp_server", dhcp_dep.module("dhcp_server"));
            }

            if (example.features.lwip or wifi_pair) {
                // Keep the pair HAL in Debug while limiting the task-only network stack's SRAM constants.
                const network_optimize = if (wifi_pair and optimize == .debug) .small else optimize;
                const target = b.resolveTargetQuery(fw.target.zig_target);

                const foundation_dep = b.dependency("foundation_libc", .{
                    .target = target,
                    .optimize = network_optimize,
                    .single_threaded = true,
                });

                // The triple bench uses DHCP and sends UDP probes to numeric
                // IPv4 addresses. Omit TCP, DNS and IPv6 to fit the factory slot.
                var c_macros: std.ArrayList([]const u8) = .empty;
                const connected_timing = timed_pair_connected and wifi_pair and
                    (std.mem.eql(u8, example.file, "src/selftest_ieee802154_timed_measure_coex.zig") or
                        std.mem.eql(u8, example.file, "src/selftest_ieee802154_timed_ack_coex.zig"));
                if ((use_coex_wifi and use_coex_ble) or connected_timing)
                    c_macros.appendSlice(b.allocator, &.{ "LWIP_TCP=0", "LWIP_DNS=0", "LWIP_IPV6=0" }) catch @panic("OOM");
                // Keep both endpoints of a one-second window at the 100 ms scoring cadence.
                if (wifi_pair and !shared_reset_bench)
                    c_macros.appendSlice(b.allocator, &.{ "ARP_QUEUEING=1", "ARP_QUEUE_LEN=11" }) catch @panic("OOM");
                const lwip_dep = b.dependency("lwip", .{
                    .target = target,
                    .optimize = network_optimize,
                    .include_dir = b.path("src/lwip/include"),
                    .c_macros = c_macros.items,
                });

                const libc_lib = foundation_dep.artifact("foundation");
                const lwip = lwip_dep.module("lwip");

                lwip.linkLibrary(libc_lib);
                fw.exe.root_module.addImport("lwip", lwip);
            }

            // `installFirmware()` is the MicroZig pendant to `Build.installArtifact()`
            // and allows installing the firmware as a typical firmware file.
            //
            // This will also install into `$prefix/firmware` instead of `$prefix/bin`.
            install_image(mb, fw, app_partition_size);

            // For debugging, we also always install the firmware as an ELF file
            const install_elf = mb.add_install_firmware(fw, .{ .format = .elf });
            b.getInstallStep().dependOn(&install_elf.step);
            if (coex_peer != null) coex_elf.dependOn(&install_elf.step);
        }
    }

    if (optimize == .small and (maybe_example == null or ram_placement_images != 0)) {
        for ([_]TargetEnum{ .esp32_c3, .esp32_c6, .esp32_h2 }) |target_enum| {
            const target_desc = target_enum.get_target_desc(mb);
            const fw = mb.add_firmware(.{
                .name = b.fmt("{s}_rtos_link_only", .{target_desc.prefix}),
                .target = target_desc.target,
                .optimize = optimize,
                .root_source_file = b.path("src/rtos_link_only.zig"),
            });
            fw.exe.root_module.strip = false;
            fw.exe.link_emit_relocs = true;
            const check = b.addRunArtifact(ram_placement_checker);
            check.addFileArg(fw.exe.getEmittedBin());
            check.addArgs(&.{ "--require", "rtos_link_only.spawn_task" });
            // Public methods materialized by the link-only image. Its two
            // wrappers cover the inline operations and instantiate spawn.
            for ([_][]const u8{
                "init",                         "is_initialized",                "get_current_task",            "join",                           "detach_task",
                "free_exited_task",             "wait_and_free",                 "change_priority",             "log_task_info",                  "require_unowned_task",
                "make_ready",                   "sleep",                         "yield_from_isr",              "acquire_mutex",                  "release_mutex",
                "inline_entry_points",          "interrupt_handler.handler_fn",  "TickFrequency.from_hz",       "TickFrequency.from_khz",         "RTOS_State.detach_task",
                "Context.format",               "ReadyTaskConstraint.check",     "ReadyPriorityQueue.pop",      "ReadyPriorityQueue.put",         "ReadyPriorityQueue.remove",
                "DoublyLinkedList.append",      "DoublyLinkedList.prepend",      "DoublyLinkedList.pop_first",  "DoublyLinkedList.insert_before", "DoublyLinkedList.remove",
                "Duration.from_us",             "Duration.from_ms",              "Duration.from_us_at_least",   "Duration.from_ms_at_least",      "PriorityWaitQueue.wait",
                "PriorityWaitQueue.wake_one",   "PriorityWaitQueue.wake_all",    "ResolvedTimeout.init",        "ResolvedTimeout.after_at",       "MutexState.is_idle",
                "Mutex.is_idle",                "Mutex.lock",                    "Mutex.lock_with_timeout",     "Mutex.unlock",                   "Mutex.try_unlock_from_isr",
                "Semaphore.init",               "Semaphore.take",                "Semaphore.take_with_timeout", "Semaphore.take_until",           "Semaphore.take_from_isr",
                "Semaphore.give",               "Semaphore.try_give",            "Semaphore.give_from_isr",     "TypeErasedQueue.init",           "TypeErasedQueue.put",
                "TypeErasedQueue.put_from_isr", "TypeErasedQueue.put_front",     "TypeErasedQueue.get",         "Queue(u32).init",                "Queue(u32).put",
                "Queue(u32).put_from_isr",      "Queue(u32).put_all",            "Queue(u32).put_one",          "Queue(u32).put_one_from_isr",    "Queue(u32).get",
                "Queue(u32).get_one",           "Queue(u32).capacity",           "Signal(u32).put",             "Signal(u32).put_from_isr",       "Signal(u32).clear",
                "Signal(u32).wait",             "Signal(u32).wait_with_timeout",
            }) |entry| check.addArg(b.fmt("hal.rtos.{s}", .{entry}));
            if (target_enum != .esp32_c3) check.addArg("hal.rtos.ReadyPriorityQueue.max_ready_priority");
            ram_placement_step.dependOn(&check.step);
            b.getInstallStep().dependOn(&check.step);
        }
    }

    // The standalone step must check firmware, not only the fixtures.
    if (optimize != .small) {
        ram_placement_step.dependOn(&b.addFail("test-ram-placement checks firmware only with -Doptimize=ReleaseSmall").step);
    } else if (ram_placement_images == 0) {
        ram_placement_step.dependOn(&b.addFail("test-ram-placement: -Dexample selected none of the checked images").step);
    }

    for (board_examples) |example| {
        // If we specify example, only select the ones that match
        if (maybe_example) |selected_example|
            if (!std.mem.containsAtLeast(u8, example.name, 1, selected_example))
                continue;

        installed_selection = true;
        const fw = mb.add_firmware(.{
            .name = b.fmt("{s}_{s}", .{ example.prefix, example.name }),
            .target = if (example.ble) mb.ports.esp.with_ble(example.target) else example.target,
            .optimize = optimize,
            .root_source_file = b.path(if (coex_ble_echo and std.mem.eql(u8, example.name, "selftest_coex_ble_peer"))
                "src/coex_ble_echo_peer.zig"
            else
                example.file),
        });
        if (coex_ble_echo and std.mem.eql(u8, example.name, "selftest_coex_ble_peer")) {
            const options = b.addOptions();
            options.addOption(u8, "run", coex_run);
            fw.exe.root_module.addOptions("pair_options", options);
        }
        if (example.ble_options) add_ble_options(b, fw, ble_scan_seconds, ble_peer_name);
        if (example.ble_options or example.antenna_option) add_antenna_option(b, fw, antenna);

        install_image(mb, fw, app_partition_size);
        mb.install_firmware(fw, .{ .format = .elf });
    }
    if (maybe_example) |selected| {
        if (incompatible_selection and !installed_selection)
            std.process.fatal("-Dcoex_isolation={s} selects a link unavailable in all examples matching -Dexample={s}", .{
                @tagName(coex_isolation), selected,
            });
    }
    add_zigbee_examples(b, mb, optimize, maybe_example, app_partition_size, antenna);
    add_openthread_examples(b, mb, maybe_example, app_partition_size, antenna, ram_placement_checker);
    add_openthread_wifi_bench(b, mb, maybe_example, app_partition_size, antenna, ram_placement_checker, wifi_ssid, wifi_password, wifi_auth);
    add_thread_ble_commissioning(b, mb, maybe_example, app_partition_size, antenna, ram_placement_checker, stack_depth_checker, stacks.interrupt(true, .small));
}

/// OpenThread's command line as a Full and a Minimal Thread Device. The radio driver offers the
/// timed operations that a node needs only in a ReleaseSmall image, so the optimize mode is fixed.
fn add_openthread_examples(
    b: *std.Build,
    mb: *MicroBuild,
    selected: ?[]const u8,
    app_partition_size: ?u32,
    antenna: Antenna,
    ram_placement_checker: *std.Build.Step.Compile,
) void {
    const optimize: std.builtin.OptimizeMode = .small;
    const table = b.addWriteFiles().add("openthread_cli_partitions.bin", &partition_table_with("openthread", 0x5000, 0x100000));
    ecc_binding.check_record(&esp_whole_multiply_record, &esp_secret_record);
    const Role = enum { ftd, mtd };
    const OpenThreadExample = struct {
        name: []const u8,
        role: Role,
        crypto: ThreadCrypto = .{},
        targets: []const TargetEnum,
    };
    const all_targets: []const TargetEnum = &.{ .esp32_h2, .esp32_c6, .xiao_esp32_c6 };
    for ([_]OpenThreadExample{
        .{ .name = "openthread_cli_ftd", .role = .ftd, .targets = all_targets },
        .{ .name = "openthread_cli_mtd", .role = .mtd, .targets = all_targets },
        // The ECC qualification and known answers of docs/design/esp-openthread.md §9, on the
        // boards the bench runs it on.
        .{ .name = "openthread_ecc_kat", .role = .ftd, .crypto = .{ .kat = true }, .targets = &.{ .esp32_h2, .xiao_esp32_c6 } },
        // The KAT image's feasibility modes for blinded P-256 (docs/design/esp-ecc-blinding.md,
        // Evidence, F), which the design runs on the ESP32-C6 only: F2 has its own image.
        .{ .name = "openthread_ecc_feasibility", .role = .ftd, .crypto = .{ .kat = true, .feasibility = true }, .targets = &.{.xiao_esp32_c6} },
        .{ .name = "openthread_ecc_feasibility_f2", .role = .ftd, .crypto = .{ .kat = true, .feasibility = true, .feasibility_f2 = true }, .targets = &.{.xiao_esp32_c6} },
        // The secret qualification of a key (docs/design/esp-ecc-blinding.md, Evidence,
        // Qualification, per key). The `_secure` image, the H2's only, also measures blinding with
        // the ECC security mode, interleaved with blinding alone (decision 2); `_secure_only`,
        // also the H2's, measures the security mode alone, one call given the scalar (Secret
        // policy). Build options of these images, not shipped defaults.
        .{ .name = "openthread_ecc_qualify", .role = .ftd, .crypto = .{ .kat = true, .feasibility = true, .feasibility_qualify = true }, .targets = &.{ .esp32_h2, .xiao_esp32_c6 } },
        .{ .name = "openthread_ecc_qualify_secure", .role = .ftd, .crypto = .{ .kat = true, .feasibility = true, .feasibility_qualify = true, .ecc_configs = "blinded,blinded_secure" }, .targets = &.{.esp32_h2} },
        .{ .name = "openthread_ecc_qualify_secure_only", .role = .ftd, .crypto = .{ .kat = true, .feasibility = true, .feasibility_qualify = true, .ecc_configs = "secure_only" }, .targets = &.{.esp32_h2} },
    }) |example| {
        const name = example.name;
        const role = example.role;
        if (selected) |pattern| if (std.mem.indexOf(u8, name, pattern) == null) continue;
        b.getInstallStep().dependOn(&b.addInstallFile(table, "firmware/openthread_cli_partitions.bin").step);
        for (example.targets) |target_enum| {
            const desc = target_enum.get_target_desc(mb);
            const fw = mb.add_firmware(.{
                .name = b.fmt("{s}_{s}", .{ desc.prefix, name }),
                .target = mb.ports.esp.with_portable_ieee802154(desc.target),
                .optimize = optimize,
                .root_source_file = b.path("src/openthread_cli.zig"),
            });
            const binding = add_thread_crypto_options(b, fw, target_enum, optimize, example.crypto);
            const openthread = b.dependencyLazy("openthread", .{
                .target = fw.exe.root_module.resolved_target.?,
                .optimize = optimize,
                .role = role,
                .commissioner = role == .ftd,
                .cli = true,
                .crypto_sha_hardware = true,
                .crypto_multiply = binding.holds_mode(),
                .crypto_self_test = example.crypto.kat,
                .crypto_reference = example.crypto.kat,
                // The radio archives bring their own.
                .platform_printf = true,
                // One module per image: the KAT and its feasibility modes have equal options.
                .image = b.fmt("{s}_{s}", .{ desc.prefix, name }),
            }) catch return;
            fw.add_app_import("openthread", openthread.module("openthread"), .{ .depend_on_microzig = true });
            fw.add_app_import("openthread_console", openthread_console(b), .{});
            // This layout keeps unwind tables in RAM, which the H2 is short of.
            fw.exe.root_module.unwind_tables = .none;
            if (target_enum == .xiao_esp32_c6) add_antenna_option(b, fw, antenna);
            // These hold the module's own notify callback, which the driver calls under its mask.
            fw.exe.root_module.strip = false;
            fw.exe.link_emit_relocs = true;
            const check = b.addRunArtifact(ram_placement_checker);
            check.addFileArg(fw.exe.getEmittedBin());
            check.addArg("--esp154");
            b.getInstallStep().dependOn(&check.step);
            install_image(mb, fw, app_partition_size);
            mb.install_firmware(fw, .{ .format = .elf });
        }
    }
}

/// The ECC test modes an OpenThread image is built in. The default is none: a deployed image.
const ThreadCrypto = struct {
    /// The ECC known answers of `ecc_kat.zig`, which the image runs once after `init`.
    kat: bool = false,
    /// A feasibility mode of `ecc_feasibility.zig` in place of the known answers: the main one
    /// unless another is set.
    feasibility: bool = false,
    /// The feasibility mode F2.
    feasibility_f2: bool = false,
    /// The feasibility mode that qualifies a key's secret path.
    feasibility_qualify: bool = false,
    /// The qualification's configurations, comma-separated `ecc_feasibility_rules.Config`
    /// names (docs/design/esp-ecc-blinding.md, Secret policy). Every other image runs
    /// blinding alone.
    ecc_configs: []const u8 = "blinded",
};

/// Binds an OpenThread image's ECC whole multiplication from the record
/// (docs/design/esp-openthread.md §9) and gives `ecc_provider.zig` the binding as the module
/// `thread_crypto_options`. Every ESP OpenThread image calls it, so all are bound by one rule.
fn add_thread_crypto_options(
    b: *std.Build,
    fw: *MicroBuild.Firmware,
    target_enum: TargetEnum,
    optimize: std.builtin.OptimizeMode,
    crypto: ThreadCrypto,
) ecc_binding.Binding {
    const key: ecc_binding.Key = .{
        .chip = switch (target_enum.chip()) {
            .esp32_c6 => .esp32_c6,
            .esp32_h2 => .esp32_h2,
            else => unreachable,
        },
        .optimize = optimize,
    };
    const binding = if (crypto.kat) ecc_binding.kat_binding else ecc_binding.bind(&esp_whole_multiply_record, key);
    const options = b.addOptions();
    options.addOption(bool, "kat", crypto.kat);
    options.addOption(bool, "feasibility", crypto.feasibility);
    options.addOption(bool, "feasibility_f2", crypto.feasibility_f2);
    options.addOption(bool, "feasibility_qualify", crypto.feasibility_qualify);
    options.addOption([]const u8, "ecc_configs", crypto.ecc_configs);
    options.addOption(bool, "secret", binding.secret);
    options.addOption(?u32, "public_max_us", binding.public_max_us);
    options.addOption(?u16, "revision", binding.revision);
    // The key's candidate secret entries, one per policy, which the provider selects from
    // at start; the KAT image selects none.
    for (recorded_policies) |policy| {
        const entry = if (crypto.kat) null else ecc_binding.candidate(&esp_secret_record, key, policy);
        options.addOption(?u32, b.fmt("secret_{t}_max_us", .{policy}), if (entry) |e| e.secret_max_us else null);
        options.addOption(u16, b.fmt("secret_{t}_revision", .{policy}), if (entry) |e| e.revision else 0);
        options.addOption(bool, b.fmt("secret_{t}_force_const_time", .{policy}), if (entry) |e| e.force_const_time else false);
    }
    fw.exe.root_module.addOptions("thread_crypto_options", options);
    return binding;
}

/// OpenThread beside a Wi-Fi station on the ESP32-C6, to measure what the shared radio costs.
fn add_openthread_wifi_bench(
    b: *std.Build,
    mb: *MicroBuild,
    selected: ?[]const u8,
    app_partition_size: ?u32,
    antenna: Antenna,
    ram_placement_checker: *std.Build.Step.Compile,
    wifi_ssid: []const u8,
    wifi_password: []const u8,
    wifi_auth: []const u8,
) void {
    const optimize: std.builtin.OptimizeMode = .small;
    const name = "bench_openthread_wifi";
    if (selected) |pattern| if (std.mem.indexOf(u8, name, pattern) == null) return;
    // Beyond the ESP-IDF single-app slot.
    const app_size = app_partition_size orelse 0x1c0000;
    const settings_size = 0x5000;
    // The images' headers state a 4 MiB flash.
    const max_app_size = 0x400000 - 0x10000 - settings_size;
    if (app_size > max_app_size)
        std.process.fatal("-Dapp_partition_size leaves no room for the settings of " ++ name ++ ": 0x{x} at most", .{@as(u32, max_app_size)});
    const table = b.addWriteFiles().add("bench_openthread_wifi_partitions.bin", &partition_table_with("openthread", settings_size, app_size));
    b.getInstallStep().dependOn(&b.addInstallFile(table, "firmware/bench_openthread_wifi_partitions.bin").step);
    for ([_]TargetEnum{ .esp32_c6, .xiao_esp32_c6 }) |target_enum| {
        const desc = target_enum.get_target_desc(mb);
        const fw = mb.add_firmware(.{
            .name = b.fmt("{s}_{s}", .{ desc.prefix, name }),
            .target = mb.ports.esp.with_portable_ieee802154_coex(desc.target),
            .optimize = optimize,
            .root_source_file = b.path("src/bench_openthread_wifi.zig"),
        });
        const target = fw.exe.root_module.resolved_target.?;
        const binding = add_thread_crypto_options(b, fw, target_enum, optimize, .{});
        const openthread = b.dependencyLazy("openthread", .{
            .target = target,
            .optimize = optimize,
            .role = .ftd,
            .commissioner = true,
            .cli = true,
            .crypto_sha_hardware = true,
            .crypto_multiply = binding.holds_mode(),
            .platform_printf = true,
            .image = b.fmt("{s}_{s}", .{ desc.prefix, name }),
        }) catch return;
        fw.add_app_import("openthread", openthread.module("openthread"), .{ .depend_on_microzig = true });
        fw.add_app_import("openthread_console", b.createModule(.{
            .root_source_file = b.dependency("example_support", .{}).path("openthread_console.zig"),
            .imports = &.{.{ .name = "lines", .module = b.createModule(.{
                .root_source_file = b.dependency("example_support", .{}).path("lines.zig"),
            }) }},
        }), .{});
        const lwip = b.dependency("lwip", .{
            .target = target,
            .optimize = optimize,
            .include_dir = b.path("src/lwip/include"),
            .c_macros = &[_][]const u8{"LWIP_RAW=1"},
        }).module("lwip");
        lwip.linkLibrary(b.dependency("foundation_libc", .{
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
            // The radio archives bring their own.
            .printf = false,
        }).artifact("foundation"));
        fw.exe.root_module.addImport("lwip", lwip);
        const options = b.addOptions();
        options.addOption([]const u8, "ssid", wifi_ssid);
        options.addOption([]const u8, "password", wifi_password);
        options.addOption([]const u8, "auth", wifi_auth);
        fw.exe.root_module.addOptions("wifi_options", options);
        fw.exe.root_module.unwind_tables = .none;
        if (target_enum == .xiao_esp32_c6) add_antenna_option(b, fw, antenna);
        // The check of the Wi-Fi pair self-tests, whose class of image this is.
        fw.exe.root_module.strip = false;
        fw.exe.link_emit_relocs = true;
        const check = b.addRunArtifact(ram_placement_checker);
        check.addFileArg(fw.exe.getEmittedBin());
        check.addArgs(&.{ "--wifi-table", "--radio-fatal" });
        b.getInstallStep().dependOn(&check.step);
        install_image(mb, fw, app_size);
        mb.install_firmware(fw, .{ .format = .elf });
    }
}

/// A Thread node that a Bluetooth LE central commissions. It leaves out CSL, which needs the radio
/// at a set time: the H2 cannot promise that beside BLE.
fn add_thread_ble_commissioning(
    b: *std.Build,
    mb: *MicroBuild,
    selected: ?[]const u8,
    app_partition_size: ?u32,
    antenna: Antenna,
    ram_placement_checker: *std.Build.Step.Compile,
    stack_depth_checker: *std.Build.Step.Compile,
    interrupt_stack_size: usize,
) void {
    const name = "thread_ble_commissioning";
    if (selected) |pattern| if (std.mem.indexOf(u8, name, pattern) == null) return;
    const optimize: std.builtin.OptimizeMode = .small;
    const settings_size = 0x5000;
    // The C6 images fit the ESP-IDF single-app slot.
    const table = b.addWriteFiles().add(name ++ "_partitions.bin", &partition_table_with("openthread", settings_size, 0x100000));
    b.getInstallStep().dependOn(&b.addInstallFile(table, "firmware/" ++ name ++ "_partitions.bin").step);
    // The H2's does not: its own table, with the slot of bench_openthread_wifi.
    const h2_app_size = app_partition_size orelse 0x1c0000;
    // The H2 images' headers state a 2 MiB flash.
    const h2_max_app_size = 0x200000 - 0x10000 - settings_size;
    if (h2_app_size > h2_max_app_size)
        std.process.fatal("-Dapp_partition_size leaves no room for the settings of the ESP32-H2's " ++ name ++ ": 0x{x} at most", .{@as(u32, h2_max_app_size)});
    const h2_table_name = "esp32_h2_" ++ name ++ "_partitions.bin";
    const h2_table = b.addWriteFiles().add(h2_table_name, &partition_table_with("openthread", settings_size, h2_app_size));
    b.getInstallStep().dependOn(&b.addInstallFile(h2_table, "firmware/" ++ h2_table_name).step);
    for ([_]TargetEnum{ .esp32_h2, .esp32_c6, .xiao_esp32_c6 }) |target_enum| {
        const desc = target_enum.get_target_desc(mb);
        const fw = mb.add_firmware(.{
            .name = b.fmt("{s}_{s}", .{ desc.prefix, name }),
            .target = mb.ports.esp.with_portable_ieee802154_coex(desc.target),
            .optimize = optimize,
            .root_source_file = b.path("src/" ++ name ++ ".zig"),
        });
        const binding = add_thread_crypto_options(b, fw, target_enum, optimize, .{});
        const openthread = b.dependencyLazy("openthread", .{
            .target = fw.exe.root_module.resolved_target.?,
            .optimize = optimize,
            .role = .ftd,
            .cli = true,
            .csl = false,
            .crypto_sha_hardware = true,
            .crypto_multiply = binding.holds_mode(),
            // The radio archives bring their own.
            .platform_printf = true,
            .image = b.fmt("{s}_ble", .{desc.prefix}),
        }) catch return;
        fw.add_app_import("openthread", openthread.module("openthread"), .{ .depend_on_microzig = true });
        fw.add_app_import("openthread_console", openthread_console(b), .{});
        fw.exe.root_module.unwind_tables = .none;
        if (target_enum == .xiao_esp32_c6) add_antenna_option(b, fw, antenna);
        fw.exe.root_module.strip = false;
        fw.exe.link_emit_relocs = true;
        const check = b.addRunArtifact(ram_placement_checker);
        check.addFileArg(fw.exe.getEmittedBin());
        check.addArgs(&.{ "--ble", "--shared-heap", "--radio-fatal" });
        b.getInstallStep().dependOn(&check.step);
        add_stack_check(b, stack_depth_checker, fw, b.getInstallStep(), "_interrupt29_handler_c", interrupt_stack_size);
        // The task has 8 KiB. The security provider and the HCI transport are called through pointers.
        add_stack_check(b, stack_depth_checker, fw, b.getInstallStep(), name ++ ".serve_ble", 7 * 1024);
        install_image(mb, fw, if (target_enum == .esp32_h2) h2_app_size else app_partition_size);
        mb.install_firmware(fw, .{ .format = .elf });
    }
}

fn openthread_console(b: *std.Build) *std.Build.Module {
    const support = b.dependency("example_support", .{});
    return b.createModule(.{
        .root_source_file = support.path("openthread_console.zig"),
        .imports = &.{.{ .name = "lines", .module = b.createModule(.{ .root_source_file = support.path("lines.zig") }) }},
    });
}

const ZigbeeChip = enum { esp32h2, esp32c6 };
const ZigbeeRole = enum { zczr, zed };

fn add_zigbee_examples(
    b: *std.Build,
    mb: *MicroBuild,
    optimize: std.builtin.OptimizeMode,
    selected: ?[]const u8,
    app_partition_size: ?u32,
    antenna: Antenna,
) void {
    const ZigbeeExample = struct { name: []const u8, role: ZigbeeRole, radio: bool = true };
    const zigbee_examples = [_]ZigbeeExample{
        .{ .name = "zigbee_api_selftest_coordinator", .role = .zczr },
        .{ .name = "zigbee_api_selftest_sleepy", .role = .zed },
        .{ .name = "zigbee_coordinator", .role = .zczr },
        .{ .name = "zigbee_end_device", .role = .zed },
        .{ .name = "zigbee_crypto_selftest", .role = .zczr, .radio = false },
    };
    for (zigbee_examples) |example| {
        if (selected) |name| if (std.mem.indexOf(u8, example.name, name) == null) continue;
        for ([_]TargetEnum{ .esp32_h2, .esp32_c6, .xiao_esp32_c6 }, [_]ZigbeeChip{ .esp32h2, .esp32c6, .esp32c6 }) |target_enum, sdk_chip| {
            const is_xiao = target_enum == .xiao_esp32_c6;
            if (is_xiao and (!example.radio or std.mem.startsWith(u8, example.name, "zigbee_api_selftest"))) continue;
            const desc = target_enum.get_target_desc(mb);
            const firmware_target = if (example.radio) mb.ports.esp.with_portable_ieee802154(desc.target) else desc.target;
            const target = b.resolveTargetQuery(firmware_target.zig_target);
            const dependency = b.dependencyLazy("zigbee", .{
                .target = target,
                .optimize = optimize,
                .chip = sdk_chip,
                .role = example.role,
                .platform_printf = example.radio,
            }) catch continue;
            const fw = mb.add_firmware(.{
                .name = b.fmt("{s}_{s}", .{ desc.prefix, example.name }),
                .target = firmware_target,
                .optimize = optimize,
                // ESP app images embed the full ELF hash, including debug information.
                .root_source_file = b.path(if (is_xiao) "src/xiao_esp32_c6_zigbee.zig" else b.fmt("src/{s}.zig", .{example.name})),
            });
            fw.exe.use_llvm = true;
            fw.exe.use_lld = true;
            fw.exe.link_gc_sections = true;
            fw.exe.root_module.addImport("zigbee", dependency.module("zigbee"));
            if (is_xiao) {
                add_antenna_option(b, fw, antenna);
                const options = b.addOptions();
                options.addOption(bool, "sleepy", example.role == .zed);
                fw.exe.root_module.addOptions("zigbee_options", options);
            }
            install_image(mb, fw, app_partition_size);
            mb.install_firmware(fw, .{ .format = .elf });
        }
    }
}

/// An example written against one specific board instead of a bare chip.
const BoardExample = struct {
    name: []const u8,
    file: []const u8,
    /// Prefixed to the installed firmware name.
    prefix: []const u8,
    target: *const microzig.Target,
    ble: bool = false,
    /// Receives `-Dble_scan_seconds` and `-Dble_peer_name` as module `ble_options`,
    /// and `-Dantenna` as module `antenna_options`.
    ble_options: bool = false,
    /// Receives `-Dantenna` as module `antenna_options`.
    antenna_option: bool = false,
};

/// The single-app table of ESP-IDF (v6.1.1 partitions_singleapp.csv), with `app_size` bytes for the
/// application and a data partition after it.
fn partition_table_with(comptime name: []const u8, size: u32, app_size: u32) [0xc00]u8 {
    const entries = .{
        .{ "nvs", 1, 2, 0x9000, 0x6000 },
        .{ "phy_init", 1, 1, 0xf000, 0x1000 },
        .{ "factory", 0, 0, 0x10000, app_size },
        .{ name, 1, 0x40, 0x10000 + app_size, size },
    };
    // Entry and MD5 formats from v6.1.1 gen_esp32part.py.
    var out: [0xc00]u8 = @splat(0xff);
    inline for (entries, 0..) |entry, i| {
        const bytes = out[i * 32 ..][0..32];
        @memset(bytes, 0);
        std.mem.writeInt(u16, bytes[0..2], 0x50aa, .little);
        bytes[2] = entry[1];
        bytes[3] = entry[2];
        std.mem.writeInt(u32, bytes[4..8], entry[3], .little);
        std.mem.writeInt(u32, bytes[8..12], entry[4], .little);
        @memcpy(bytes[12..][0..entry[0].len], entry[0]);
    }
    const md5_offset = entries.len * 32;
    std.mem.writeInt(u16, out[md5_offset..][0..2], 0xebeb, .little);
    std.crypto.hash.Md5.hash(out[0..md5_offset], out[md5_offset + 16 ..][0..16], .{});
    return out;
}

const TargetEnum = enum {
    esp32_c3,
    esp32_c3_direct_boot,
    esp32_c3_flashless,
    esp32_c6,
    esp32_c6_direct_boot,
    esp32_c6_flashless,
    xiao_esp32_c6,
    esp32_h2,
    waveshare_esp32_s31_zero,
    esp32_p4_function_ev_board,

    fn is_image_boot(target_enum: TargetEnum) bool {
        return switch (target_enum) {
            .esp32_c3, .esp32_c6, .xiao_esp32_c6, .esp32_h2, .waveshare_esp32_s31_zero, .esp32_p4_function_ev_board => true,
            else => false,
        };
    }

    fn get_target_desc(target_enum: TargetEnum, mb: *MicroBuild) TargetDescription {
        return switch (target_enum) {
            .esp32_p4_function_ev_board => .{
                .prefix = "esp32_p4_function_ev_board",
                .target = mb.ports.esp.boards.espressif.esp32_p4_function_ev_board,
            },
            .waveshare_esp32_s31_zero => .{
                .prefix = "waveshare_esp32_s31_zero",
                .target = mb.ports.esp.boards.waveshare.esp32_s31_zero,
            },
            .esp32_h2 => .{
                .prefix = "esp32_h2",
                .target = mb.ports.esp.chips.esp32_h2,
            },
            .esp32_c3 => .{
                .prefix = "esp32_c3",
                .target = mb.ports.esp.chips.esp32_c3,
            },
            .esp32_c3_direct_boot => .{
                .prefix = "esp32_c3_direct_boot",
                .target = mb.ports.esp.chips.esp32_c3_direct_boot,
            },
            .esp32_c3_flashless => .{
                .prefix = "esp32_c3_flashless",
                .target = mb.ports.esp.chips.esp32_c3_flashless,
            },
            .esp32_c6 => .{
                .prefix = "esp32_c6",
                .target = mb.ports.esp.chips.esp32_c6,
            },
            .esp32_c6_direct_boot => .{
                .prefix = "esp32_c6_direct_boot",
                .target = mb.ports.esp.chips.esp32_c6_direct_boot,
            },
            .xiao_esp32_c6 => .{
                .prefix = "xiao_esp32_c6",
                .target = mb.ports.esp.boards.seeedstudio.xiao_esp32_c6,
            },
            .esp32_c6_flashless => .{
                .prefix = "esp32_c6_flashless",
                .target = mb.ports.esp.chips.esp32_c6_flashless,
            },
        };
    }

    fn chip(target_enum: TargetEnum) Chip {
        return switch (target_enum) {
            .esp32_h2 => .esp32_h2,
            .waveshare_esp32_s31_zero => .esp32_s31,
            .esp32_p4_function_ev_board => .esp32_p4,
            .esp32_c3, .esp32_c3_direct_boot, .esp32_c3_flashless => .esp32_c3,
            .esp32_c6, .esp32_c6_direct_boot, .esp32_c6_flashless, .xiao_esp32_c6 => .esp32_c6,
        };
    }
};

const Chip = enum {
    esp32_c3,
    esp32_c6,
    esp32_h2,
    esp32_s31,
    esp32_p4,
};

const TargetDescription = struct {
    prefix: []const u8,
    target: *const microzig.Target,
};

const CoexPeer = enum { wifi, ble, wifi_ble };

const HeapFault = struct {
    /// A `hal.radio.HeapFaultSite` tag.
    site: []const u8,
    radios: enum { wifi, ble, triple },
    fail_stop: bool = false,
    /// Build Debug instead of ReleaseSmall.
    debug: bool = false,
};

const Example = struct {
    const Features = packed struct {
        flashless: bool = true,
        image_boot_only: bool = false,
        lwip: bool = false,
    };

    name: []const u8,
    file: []const u8,
    features: Features = .{},
    /// Also build the image-boot XIAO ESP32-C6 board target, sharing all example options.
    xiao_board: bool = false,
    sleep_stage: ?u8 = null,
    guard_tick_hz: ?u32 = null,
    /// Receives `-Dexpected_mac` as module `c6_core_options`.
    mac_option: bool = false,
    /// Receives station credentials as module `wifi_options`.
    wifi_options: bool = false,
    /// Receives the SoftAP SSID and passphrase as module `softap_options`.
    softap_options: bool = false,
    /// Receives BLE options as `ble_options` and `-Dantenna` as `antenna_options`.
    ble_options: bool = false,
    /// Builds the opt-in portable IEEE 802.15.4 driver into the image.
    portable_ieee802154: bool = false,
    /// The root selects the legacy IEEE 802.15.4 driver without coexistence.
    /// The standalone identity check compares these images.
    legacy_ieee802154: bool = false,
    coex_peer: ?CoexPeer = null,
    /// A radio heap exhaustion bench: receives `heap_fault_options`.
    heap_fault: ?HeapFault = null,
    ble: bool = false,
    /// Receives `-Dantenna` as module `antenna_options`.
    antenna_option: bool = false,
    lp_image: ?LpImage = null,
    /// Chips whose peripherals and board assumptions this example supports.
    chips: []const Chip = &.{ .esp32_c3, .esp32_c6 },
};

/// Install `fw` in its preferred format. With -Dapp_partition_size, an ESP app
/// image is packaged for that slot size; other formats have no app slot.
fn install_image(mb: *MicroBuild, fw: *MicroBuild.Firmware, app_partition_size: ?u32) void {
    const size = app_partition_size orelse return mb.install_firmware(fw, .{});
    const format = fw.target.preferred_binary_format orelse return mb.install_firmware(fw, .{});
    if (format != .esp) return mb.install_firmware(fw, .{});
    mb.install_firmware(fw, .{ .format = mb.ports.esp.with_app_partition_size(fw.target, size).preferred_binary_format });
}

/// An image with no installed example joins the standalone 802.15.4 identity
/// gate as an ELF-only image: `step` installs its ELF, and the gate compares
/// the loadable segments. Under `-Dexample` the gate compares it only when the
/// filter matches its name, so a filter that selects no image still fails.
fn add_identity_elf_probe(mb: *MicroBuild, fw: *MicroBuild.Firmware, step: *std.Build.Step, check: ?*std.Build.Step.Run, selected: ?[]const u8) void {
    step.dependOn(&mb.add_install_firmware(fw, .{ .format = .elf }).step);
    if (selected) |filter| if (std.mem.indexOf(u8, fw.exe.name, filter) == null) return;
    if (check) |run| run.addArgs(&.{ "--elf-image", fw.exe.name });
}

/// Fail `step` if the deepest call chain from `entry` does not fit `size` bytes.
fn add_stack_check(b: *std.Build, checker: *std.Build.Step.Compile, fw: *MicroBuild.Firmware, step: *std.Build.Step, entry: []const u8, size: usize) void {
    const check = b.addRunArtifact(checker);
    check.addFileArg(fw.exe.getEmittedBin());
    check.addArgs(&.{ entry, b.fmt("{d}", .{size}) });
    step.dependOn(&check.step);
}

fn add_lp_companion(
    b: *std.Build,
    mb: *MicroBuild,
    name: []const u8,
    optimize: std.builtin.OptimizeMode,
    settings: *std.Build.Step.Options,
) *MicroBuild.Firmware {
    const lp = mb.add_firmware(.{
        .name = name,
        .target = mb.ports.esp.chips.esp32_c6_lp,
        .optimize = optimize,
        .root_source_file = b.path("src/lp_deep_companion.zig"),
    });
    // Error return traces cannot be reported through the retained fault record.
    lp.exe.root_module.error_tracing = false;
    lp.exe.root_module.addOptions("lp_deep_options", settings);
    return lp;
}

fn add_hp_companion(
    b: *std.Build,
    mb: *MicroBuild,
    name: []const u8,
    optimize: std.builtin.OptimizeMode,
    settings: *std.Build.Step.Options,
    lp: *MicroBuild.Firmware,
) *MicroBuild.Firmware {
    const hp = mb.add_firmware(.{
        .name = name,
        .target = mb.ports.esp.chips.esp32_c6_lp_bench,
        .optimize = optimize,
        .root_source_file = b.path("src/selftest_lp_deep.zig"),
    });
    hp.exe.root_module.addOptions("lp_deep_options", settings);
    hp.exe.root_module.addAnonymousImport("lp_image", .{ .root_source_file = lp.get_emitted_bin(.binary) });
    return hp;
}

fn add_ble_options(b: *std.Build, fw: *MicroBuild.Firmware, scan_seconds: u32, peer_name: []const u8) void {
    const options = b.addOptions();
    options.addOption(u32, "scan_seconds", scan_seconds);
    options.addOption([]const u8, "peer_name", peer_name);
    fw.exe.root_module.addOptions("ble_options", options);
}

/// Mirrors the XIAO ESP32C6 board's `antenna.Selection`.
const Antenna = enum { internal, external };

fn add_antenna_option(b: *std.Build, fw: *MicroBuild.Firmware, antenna: Antenna) void {
    const options = b.addOptions();
    options.addOption(Antenna, "antenna", antenna);
    fw.exe.root_module.addOptions("antenna_options", options);
}

/// A network for tests only: its key is in this file. Channel 15, PAN ID 0x4d5a.
const test_network = "\x0e\x08\x00\x00\x00\x00\x00\x01\x00\x00" ++ // active timestamp
    "\x00\x03\x00\x00\x0f" ++ // channel
    "\x35\x06\x00\x04\x00\x1f\xff\xe0" ++ // channel mask
    "\x02\x08\x4d\x5a\x54\x45\x53\x54\x00\x01" ++ // extended PAN ID
    "\x07\x08\xfd\x4d\x5a\x54\x45\x53\x54\x01" ++ // mesh-local prefix
    "\x05\x10\x00\x11\x22\x33\x44\x55\x66\x77\x88\x99\xaa\xbb\xcc\xdd\xee\xff" ++ // network key
    "\x03\x0dMicroZig-Test" ++ // network name
    "\x01\x02\x4d\x5a" ++ // PAN ID
    "\x04\x10\xff\xee\xdd\xcc\xbb\xaa\x99\x88\x77\x66\x55\x44\x33\x22\x11\x00" ++ // PSKc
    "\x0c\x04\x02\xa0\xf7\xf8"; // security policy
comptime {
    @setEvalBranchQuota(10_000);
    std.debug.assert(thread_commissioning.is_active_dataset(test_network));
}

fn dataset_option(b: *std.Build, name: []const u8, description: []const u8) ?[]const u8 {
    const text = b.option([]const u8, name, description) orelse return null;
    const buffer = b.allocator.alloc(u8, text.len / 2) catch @panic("OOM");
    const dataset = std.fmt.hexToBytes(buffer, text) catch std.process.fatal("-D{s} is not hex", .{name});
    if (!thread_commissioning.is_active_dataset(dataset)) std.process.fatal("-D{s} is not a complete active dataset", .{name});
    return dataset;
}

fn parse_mac(text: []const u8) ?u48 {
    var it = std.mem.splitScalar(u8, text, ':');
    var value: u48 = 0;
    var count: usize = 0;
    while (it.next()) |part| : (count += 1) {
        if (count == 6 or part.len != 2) return null;
        for (part) |char| {
            if (!std.ascii.isHex(char)) return null;
        }
        value = (value << 8) | (std.fmt.parseInt(u8, part, 16) catch return null);
    }
    return if (count == 6) value else null;
}

const LpImage = enum { counter, timer, uart, i2c, irq, sleep };
const LpDeepRefusal = enum {
    overlap,
    missing_descriptor,
    direct_boot,
    manual_ext1,
    legacy_config,
    light_sleep,
    raw_load,
    mailbox,
    local_irq,
    lp_halt,
    lp_i2c_probe,
    bench_watchdog_disable,
    bench_app_restart,
    bench_raw_sleep,
    bench_sleep_request,
    bench_rom_cpu,
    bench_rom_system,

    pub fn hp_bench(self: LpDeepRefusal) bool {
        return switch (self) {
            .bench_watchdog_disable, .bench_app_restart, .bench_raw_sleep, .bench_sleep_request, .bench_rom_cpu, .bench_rom_system => true,
            else => false,
        };
    }
};
const LpDeepVariant = enum(u6) {
    timer_irq,
    timer_pmu,
    // Preserve the retained journal tags of the remaining images.
    result_before_request = 3,
    result_at_request,
    trap_before_check,
    trap_after_check,
    independent_wake,
    uart_irq,
    uart_pmu,
    uart_calibration_timeout = 11,
    ocode_snapshot_timeout,
    gpio,
    pulse,
    i2c,
    trap,
    panic,
    safety_panic,
    unhandled_irq,
    unowned_source,
    fault_before_deadline,
    fault_after_deadline,
    hp_irq_awake_both,
    hp_irq_awake_masked,
    hp_irq_attach_both,
    hp_irq_attach_masked,
    hp_irq_rollback_both,
    hp_irq_rollback_masked,
    lp_irq_kick,
    lp_irq_uart,
    lp_irq_gpio,
    lp_irq_timer,
    debug_irq_attached,
    debug_pmu_attached,
    debug_attached,
    debug_detached,
    attach,
    mismatch,
    stop_interrupted,
    power_cycle,
    stop_running,
    stop_waiting,
    stop_pmu,
    stop_pmu_race,
    stop_pmu_race_wake,
    stop_faulted,
    recovery_canary,
};

fn c3_recording_bus(b: *std.Build, chip_source: std.Build.LazyPath, drivers_source: std.Build.LazyPath) *std.Build.Module {
    const host = b.createModule(.{ .root_source_file = b.path("tools/sleep_c3_test_host.zig") });
    const chip = b.createModule(.{ .root_source_file = chip_source });
    chip.addImport("microzig", host);
    host.addImport("chip", chip);
    host.addImport("drivers", b.createModule(.{ .root_source_file = drivers_source }));
    return host;
}
