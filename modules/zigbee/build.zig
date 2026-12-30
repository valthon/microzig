const std = @import("std");

pub const Role = enum { zczr, zed };
pub const Chip = enum { esp32h2, esp32c6 };
const sdk_component = "components/esp-zigbee-lib";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const role = b.option(Role, "role", "Zigbee device role") orelse .zczr;
    const chip = b.option(Chip, "chip", "ESP Zigbee archive target");
    const platform_printf = b.option(bool, "platform_printf", "Use the platform's printf family") orelse false;

    // Request both lazy dependencies on the same build graph pass.
    const sdk_result = b.dependencyLazy("sdk", .{});
    const tls_result = b.dependencyLazy("mbedtls", .{});
    const sdk = sdk_result catch return;
    const tls = tls_result catch return;
    const driver_module = b.dependency("drivers", .{ .asserts = false, .optimize = optimize }).module("drivers");

    if (chip) |selected| {
        // The ESP backend checks `Device.role` against the archive's role (decision 7).
        const build_options = b.addOptions();
        build_options.addOption(Role, "role", role);
        const build_module = build_options.createModule();
        const foundation = b.dependency("foundation_libc", .{
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
            .newlib_compat = true,
        });
        const module = b.addModule("zigbee", .{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        setup(b, module, sdk, tls, driver_module, true);
        module.addImport("zigbee_build", build_module);
        module.addIncludePath(foundation.path("include"));
        const libc = foundation.artifact("foundation");
        if (platform_printf) {
            // The ESP radio archive supplies the formatters. Keep Foundation's
            // Zig libc routines without its separate printf.c object.
            const core_libc = b.addLibrary(.{
                .name = "zigbee-foundation",
                .root_module = b.createModule(.{
                    .root_source_file = libc.root_module.root_source_file.?,
                    .target = target,
                    .optimize = optimize,
                    .single_threaded = true,
                    .imports = &.{.{ .name = "h", .module = libc.root_module.import_table.get("h").? }},
                }),
            });
            module.linkLibrary(core_libc);
        } else {
            module.linkLibrary(libc);
        }
        module.linkLibrary(foundation.artifact("foundation-newlib"));
        module.addObjectFile(sdk.path(b.fmt(sdk_component ++ "/lib/{s}/libesp-zigbee-core.{s}.release.a", .{ @tagName(selected), @tagName(role) })));
        module.addCSourceFiles(.{ .files = &.{ "src/abi.c", "src/platform.c", "src/crypto_core_test.c", "src/esp_backend/glue.c" }, .flags = &.{"-ffreestanding"} });
    }
    if (!b.isRoot()) return;

    // The test fixtures declare coordinators and routers, so they hold the
    // router role whatever `-Drole` selects for the module.
    const fixture_options = b.addOptions();
    fixture_options.addOption(Role, "role", .zczr);
    const fixture_build = fixture_options.createModule();
    const host = b.graph.host;
    const tests = b.addTest(.{
        .use_llvm = true,
        .use_lld = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    tests.link_gc_sections = true;
    tests.root_module.addCSourceFile(.{ .file = b.path("src/test_callback.c") });
    const host_drivers = b.dependency("drivers", .{ .target = host, .optimize = optimize }).module("drivers");
    setup(b, tests.root_module, sdk, tls, host_drivers, false);
    tests.root_module.addImport("zigbee_build", fixture_build);
    const test_step = b.step("test", "Run Zigbee platform and portable host tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    // Compile-only: the ESP backend for the firmware target, over a device
    // that reaches the paths the examples do not use.
    const firmware = b.resolveTargetQuery(.{
        .cpu_arch = .riscv32,
        .os_tag = .freestanding,
        .abi = .eabi,
        .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
        .cpu_features_add = std.Target.riscv.featureSet(&.{ .a, .c, .m, .zicsr, .zifencei }),
    });
    const backend_check = b.addObject(.{
        .name = "esp-backend-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/esp_backend_compile_test.zig"),
            .target = firmware,
            .optimize = .ReleaseSmall,
        }),
    });
    const check_translate = b.addTranslateC(.{
        .root_source_file = b.path("include/zigbee.h"),
        .target = firmware,
        .optimize = .ReleaseSmall,
        .link_libc = false,
    });
    check_translate.addIncludePath(sdk.path(sdk_component ++ "/include"));
    backend_check.root_module.addImport("c", check_translate.createModule());
    backend_check.root_module.addImport("drivers", driver_module);
    backend_check.root_module.addImport("zigbee_build", fixture_build);
    test_step.dependOn(&backend_check.step);
    // Each ESP backend case must fail to compile with its message.
    for (esp_compile_error_cases) |case| {
        const options = b.addOptions();
        options.addOption([]const u8, "name", case[0]);
        const compile = b.addObject(.{
            .name = b.fmt("compile-error-{s}", .{case[0]}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/esp_backend_compile_error_test.zig"),
                .target = firmware,
                .optimize = .ReleaseSmall,
                .imports = &.{
                    .{ .name = "case", .module = options.createModule() },
                    .{ .name = "c", .module = check_translate.createModule() },
                    .{ .name = "drivers", .module = driver_module },
                    .{ .name = "zigbee_build", .module = fixture_build },
                },
            }),
        });
        compile.expect_errors = .{ .contains = case[1] };
        test_step.dependOn(&compile.step);
    }
    // Keep this module separate: portable code must compile without c, drivers,
    // translated SDK headers, or any platform setup.
    const portable_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/portable_test.zig"),
            .target = host,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(portable_tests).step);
    // Each case must fail to compile with its message.
    for (compile_error_cases) |case| {
        const options = b.addOptions();
        options.addOption([]const u8, "name", case[0]);
        const compile = b.addTest(.{
            .name = b.fmt("compile-error-{s}", .{case[0]}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/compile_error_test.zig"),
                .target = host,
                .optimize = optimize,
                .imports = &.{.{ .name = "case", .module = options.createModule() }},
            }),
        });
        compile.expect_errors = .{ .contains = case[1] };
        test_step.dependOn(&compile.step);
    }
}

const compile_error_cases = [_][2][]const u8{
    .{ "endpoint_id", "Zigbee device: endpoint 0: endpoint ids are 1-240" },
    .{ "endpoint_unique", "endpoint 3: endpoint ids must be unique" },
    .{ "sleepy_router", "only an end device can be sleepy" },
    .{ "server_side", "cluster 0x0006 in servers is a client instance" },
    .{ "cluster_twice", "cluster 0x0003 appears twice on the server side" },
    .{ "value_range", "value of min_measured_value is outside its declared range" },
    .{ "binding_zero", "Zigbee: Stack.binding_table_size must be set; zero is the core's unknown default" },
    .{ "frame_len", "command big_blob can exceed a 255-byte frame" },
    .{ "binding_table", "Device.event_capacity must exceed Stack.binding_table_size" },
    .{ "router_permit_join", "router_permit_join applies to a router" },
    .{ "keep_alive_role", "end_device_keep_alive_ms applies to an end device" },
    .{ "keep_alive_timeout", "end_device_keep_alive_ms must be shorter than end_device_timeout" },
    .{ "keep_alive_sleepy", "a sleepy end device must set end_device_keep_alive_ms, its poll interval" },
    .{ "keep_alive_unset", "end_device_timeout on an end device needs end_device_keep_alive_ms" },
    .{ "undeclared_attribute", "endpoint 1 does not declare attribute measured_value of cluster 0x0402" },
    .{ "send_side", "does not declare cluster 0x0006 on the client side to send toggle" },
    .{ "not_reportable", "attribute manufacturer_name is not reportable" },
    .{ "payload_len", "command blob is longer than Device.max_payload_len" },
};

const esp_compile_error_cases = [_][2][]const u8{
    .{ "esp_shared_custom_id", "Zigbee ESP backend: endpoint 1: cluster 0xfc00 server attribute 0x0000 is declared under two manufacturer codes; the core names it without one" },
    .{ "esp_shared_standard_id", "Zigbee ESP backend: endpoint 1: cluster 0x0006 server attribute 0x4001 is declared under two manufacturer codes; the core names it without one" },
    .{ "esp_manufacturer_zero", "Zigbee ESP backend: endpoint 1: cluster 0xfc00 server attribute 0x0001 has manufacturer code 0x0000, the core's code for a standard attribute" },
    .{ "esp_peer_range_added", "Zigbee ESP backend: endpoint 1: cluster 0x0006 server attribute 0x5000 is writable by peers and declares a range; the core checks no declared range below cluster 0x8000" },
    .{ "esp_peer_range_core", "Zigbee ESP backend: endpoint 1: cluster 0x0008 server attribute 0x0012 is writable by peers and declares a range; the core checks no declared range below cluster 0x8000" },
    .{ "esp_peer_boolean", "Zigbee ESP backend: endpoint 1: cluster 0x0000 server attribute 0x0012 is a boolean writable by peers; below cluster 0x8000 the core stores any octet a peer writes" },
    .{ "esp_peer_string", "Zigbee ESP backend: endpoint 1: cluster 0x0000 server attribute 0x0010 is a string writable by peers; below cluster 0x8000 the core stores a peer's string unchecked, at any length and with the invalid-length marker" },
    .{ "esp_custom_commands_differ", "Zigbee ESP backend: cluster 0xfc00 server lists other standard commands on endpoint 2 than on endpoint 1; the core keeps one command list per custom cluster id and side" },
};

fn setup(
    b: *std.Build,
    module: *std.Build.Module,
    sdk: *std.Build.Dependency,
    tls: *std.Build.Dependency,
    drivers: *std.Build.Module,
    freestanding: bool,
) void {
    const headers = sdk.path(sdk_component ++ "/include");
    const translate = b.addTranslateC(.{
        .root_source_file = b.path("include/zigbee.h"),
        .target = module.resolved_target.?,
        .optimize = module.optimize.?,
        .link_libc = false,
    });
    translate.addIncludePath(headers);
    module.addImport("c", translate.createModule());
    module.addImport("drivers", drivers);
    module.addIncludePath(headers);
    module.addIncludePath(b.path("include"));
    module.addIncludePath(tls.path("include"));
    module.addIncludePath(tls.path("library"));
    module.addCMacro("MBEDTLS_CONFIG_FILE", "\"zigbee-mbedtls-config.h\"");
    module.addCSourceFiles(.{ .files = &.{ "src/aes_alt.c", "src/crypto_vectors.c" } });
    module.addCSourceFiles(.{
        .root = tls.path("library"),
        .files = &tls_sources,
        .flags = if (freestanding)
            &.{ "-ffreestanding", "-ffunction-sections", "-fdata-sections" }
        else
            &.{ "-ffunction-sections", "-fdata-sections" },
    });
}

const tls_sources = [_][]const u8{
    "aes.c",               "bignum.c",            "bignum_core.c",
    "bignum_mod.c",        "bignum_mod_raw.c",    "ccm.c",
    "cipher.c",            "cipher_wrap.c",       "constant_time.c",
    "ecp.c",               "ecp_curves.c",        "md.c",
    "platform_util.c",     "psa_crypto.c",        "psa_crypto_aead.c",
    "psa_crypto_cipher.c", "psa_crypto_ecp.c",    "psa_crypto_hash.c",
    "psa_crypto_mac.c",    "psa_crypto_random.c", "psa_crypto_slot_management.c",
    "psa_util.c",          "sha256.c",
};
