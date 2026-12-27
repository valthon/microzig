const std = @import("std");
const p256_ct = @import("p256_ct");

pub const Role = enum { ftd, mtd, rcp };

const Features = struct {
    sha_size: u16 = 104,
    sha_align: u16 = 4,
    role: Role = .ftd,
    multiple: bool = false,
    commissioner: bool = false,
    cli: bool = false,
    max_children: u16 = 10,
    platform_printf: bool = false,
    csl: bool = true,
    test_ecp: bool = false,
    cli_join_gate: bool = false,
    bench_drbg: bool = false,
    crypto_sha_hardware: bool = false,
    crypto_steps: bool = false,
    crypto_multiply: bool = false,
    crypto_self_test: bool = false,
    crypto_reference: bool = false,
};

pub fn build(b: *std.Build) void {
    // The module imports the microzig of its image, so images with otherwise equal options need
    // separate instances of this package.
    _ = b.option([]const u8, "image", "Name of the image, to give it its own module");
    const fixture_profile = b.option(u8, "test_profile", "Isolate the modules of each port's host fixture") orelse 0;
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const features: Features = .{
        .sha_size = b.option(u16, "crypto_sha_size", "Image provider SHA-256 context size") orelse 104,
        .sha_align = b.option(u16, "crypto_sha_align", "Image provider SHA-256 context alignment") orelse 4,
        .role = b.option(Role, "role", "Thread device role") orelse .ftd,
        .multiple = b.option(bool, "multiple_instances", "Enable multiple instances on the host") orelse false,
        .commissioner = b.option(bool, "commissioner", "Let the device admit joiners") orelse false,
        .cli = b.option(bool, "cli", "Include OpenThread's command line") orelse false,
        .bench_drbg = b.option(bool, "bench_drbg", "Observe the stack DRBG draws in the coexistence bench") orelse false,
        .cli_join_gate = b.option(bool, "cli_join_gate", "Route CLI joiner, commissioner and SRP admission through the image") orelse false,
        .crypto_sha_hardware = b.option(bool, "crypto_sha_hardware", "Image provider uses hardware SHA-256") orelse false,
        .crypto_steps = b.option(bool, "crypto_steps", "Image provider has P-256 steps") orelse false,
        .crypto_multiply = b.option(bool, "crypto_multiply", "Image provider has P-256 whole multiplication") orelse false,
        .crypto_reference = b.option(bool, "crypto_reference", "Build software references of SHA-256, HMAC, HKDF, HMAC-DRBG and ECDSA and the P-256 route setting, to compare a hardware provider with software") orelse false,
        .crypto_self_test = b.option(bool, "crypto_self_test", "Include the Mbed TLS crypto self-tests") orelse false,
        .max_children = b.option(u16, "max_children", "Children a router can hold (default: 10)") orelse 10,
        .platform_printf = b.option(bool, "platform_printf", "Use the image's snprintf and vsnprintf") orelse false,
        .csl = b.option(bool, "csl", "Coordinated sampled listening, which needs a radio with timed operations (default: on)") orelse true,
    };

    const upstream = b.dependencyLazy("openthread", .{}) catch return;
    if (fixture_profile != 0) {
        // The adapter alone, for a port's host tests over its own driver. The
        // test adds `microzig` and implements the owner and the callbacks.
        const adapter = b.addModule("radio_adapter", .{
            .root_source_file = b.path("src/radio.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        configure_radio_adapter(b, adapter, translate_api(b, upstream, false, target, optimize).createModule(), upstream);
    }
    const module = b.addModule("openthread", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (features.role == .rcp) {
        if (features.multiple or features.cli or features.commissioner)
            @panic("RCP supports one instance and has no CLI or commissioner");
        if (features.platform_printf) @panic("the RCP uses its own formatter");
        if (!features.csl) @panic("the RCP's host decides whether it uses CSL");
        configure_rcp(b, module, upstream, target, optimize);
        if (fixture_profile != 0) module.addCMacro("OPENTHREAD_CONFIG_ASSERT_ENABLE", "1");
        return;
    }
    const tls = b.dependencyLazy("mbedtls", .{}) catch return;
    const sources: Sources = .{
        .upstream = upstream,
        .tls = tls,
        .core = source_list(b, upstream, "src/core/CMakeLists.txt", "COMMON_SOURCES", .cpp),
        .cli = source_list(b, upstream, "src/cli/CMakeLists.txt", "COMMON_SOURCES", .cpp),
        .crypto = source_list(b, tls, "library/CMakeLists.txt", "src_crypto", .c),
        .dtls = source_list(b, tls, "library/CMakeLists.txt", "src_tls", .c),
    };
    configure(b, module, sources, target, optimize, features);
    if (!b.isRoot()) return;

    const standard_runner = b.createModule(.{
        .root_source_file = std.Build.LazyPath.zig_lib.path(b, "compiler/test_runner.zig"),
    });
    const crypto_runner: std.Build.Step.Compile.TestRunner = .{
        .path = b.path("test/crypto_runner.zig"),
        .mode = .server,
    };
    const tests = b.addTest(.{
        .test_runner = crypto_runner,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    tests.root_module.addImport("test_image", tests.root_module);
    tests.root_module.addImport("standard_runner", standard_runner);
    configure(b, tests.root_module, sources, b.graph.host, optimize, .{ .multiple = true, .commissioner = true, .cli = true, .crypto_sha_hardware = true, .crypto_steps = true, .crypto_multiply = true, .crypto_self_test = true, .test_ecp = true });
    _ = add_test_microzig(b, tests.root_module, b.graph.host, optimize);
    tests.root_module.addCMacro("OPENTHREAD_CONFIG_LOG_LEVEL_INIT", "OT_LOG_LEVEL_CRIT");
    tests.root_module.addCMacro("OPENTHREAD_CONFIG_ASSERT_ENABLE", if (optimize == .debug) "1" else "0");
    tests.root_module.addImport("sim", b.createModule(.{
        .root_source_file = b.path("test/sim.zig"),
        .imports = &.{.{ .name = "microzig", .module = tests.root_module.import_table.get("microzig").? }},
    }));
    tests.root_module.addCMacro("MBEDTLS_ECP_DP_SECP192R1_ENABLED", "1");
    tests.root_module.addCSourceFile(.{ .file = b.path("test/crypto.c"), .flags = tls_flags });
    tests.root_module.addCSourceFile(.{ .file = b.path("test/ecp_output.c"), .flags = tls_flags });
    tests.root_module.addCSourceFile(.{ .file = b.path("test/fatal.c") });
    tests.root_module.addCSourceFile(.{ .file = b.path("test/core.cpp"), .flags = cxx_flags });
    tests.root_module.addCSourceFile(.{ .file = b.path("test/network.cpp"), .flags = cxx_flags });

    const radio_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/radio_tests.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    _ = add_test_microzig(b, radio_tests.root_module, b.graph.host, optimize);
    configure_radio_adapter(b, radio_tests.root_module, tests.root_module.import_table.get("c").?, upstream);
    radio_tests.root_module.addCSourceFile(.{ .file = b.path("test/fatal.c") });

    const sim_tests = b.addTest(.{
        .name = "sim-radio-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/sim_tests.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    _ = add_test_microzig(b, sim_tests.root_module, b.graph.host, optimize);

    // Exercise fail policy separately from the combined retry-policy image.
    const ecp_tests = b.addTest(.{
        .test_runner = crypto_runner,
        .name = "crypto-fail-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/crypto_fail_tests.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    ecp_tests.root_module.addImport("test_image", ecp_tests.root_module);
    ecp_tests.root_module.addImport("standard_runner", standard_runner);
    configure(b, ecp_tests.root_module, sources, b.graph.host, optimize, .{ .crypto_steps = true, .test_ecp = true, .crypto_sha_hardware = true, .sha_size = 108 });
    _ = add_test_microzig(b, ecp_tests.root_module, b.graph.host, optimize);
    ecp_tests.root_module.addCMacro("OPENTHREAD_CONFIG_LOG_LEVEL_INIT", "OT_LOG_LEVEL_CRIT");
    ecp_tests.root_module.addCSourceFile(.{ .file = b.path("test/fatal.c") });
    ecp_tests.root_module.addCSourceFile(.{ .file = b.path("test/ecp_hooks.c"), .flags = tls_flags });
    ecp_tests.root_module.addCSourceFile(.{ .file = b.path("test/ecp_output.c"), .flags = tls_flags });

    // Both whole-multiplication modes with `generator` false, the CC310 binding.
    const whole_tests = b.addTest(.{
        .test_runner = crypto_runner,
        .name = "crypto-whole-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/crypto_whole_tests.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    whole_tests.root_module.addImport("test_image", whole_tests.root_module);
    whole_tests.root_module.addImport("standard_runner", standard_runner);
    configure(b, whole_tests.root_module, sources, b.graph.host, optimize, .{ .crypto_steps = true, .crypto_multiply = true, .test_ecp = true });
    _ = add_test_microzig(b, whole_tests.root_module, b.graph.host, optimize);
    whole_tests.root_module.addCMacro("OPENTHREAD_CONFIG_LOG_LEVEL_INIT", "OT_LOG_LEVEL_CRIT");
    whole_tests.root_module.addCSourceFile(.{ .file = b.path("test/fatal.c") });
    whole_tests.root_module.addCSourceFile(.{ .file = b.path("test/ecp_routes.c"), .flags = tls_flags });

    const software_crypto_tests = b.addTest(.{
        .name = "crypto-software-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/crypto_software_tests.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    configure(b, software_crypto_tests.root_module, sources, b.graph.host, optimize, .{ .crypto_self_test = true });
    _ = add_test_microzig(b, software_crypto_tests.root_module, b.graph.host, optimize);
    software_crypto_tests.root_module.addCSourceFile(.{ .file = b.path("test/crypto.c"), .flags = tls_flags });

    const test_step = b.step("test", "Run host tests");
    // Gate G1 over the bridge's curve checks, for every target a hardware provider binds.
    for ([_]p256_ct.G1_Target{ .rv32, .m4, .m33 }) |g1_target| {
        test_step.dependOn(p256_ct.add_g1(b, b.dependency("p256_ct", .{}).builder, .{
            .target = g1_target,
            .root = b.path("test/g1_bridge.zig"),
            .modules = &.{.{ .name = "ecp_checks", .file = b.path("src/ecp_checks.zig") }},
            .entries = "on_curve,equal32",
            .callers = "g1_valid_jacobian=on_curve,g1_valid_affine=on_curve,g1_valid_normalized=on_curve,g1_valid_normalized=equal32," ++
                "blinded.on_curve_scrubbed=on_curve,blinded.equal32_scrubbed=equal32",
            .scrub = "scrub_stack",
        }));
    }
    test_step.dependOn(&b.addRunArtifact(software_crypto_tests).step);
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(radio_tests).step);
    test_step.dependOn(&b.addRunArtifact(sim_tests).step);
    test_step.dependOn(&b.addRunArtifact(ecp_tests).step);
    test_step.dependOn(&b.addRunArtifact(whole_tests).step);

    for ([_]bool{ false, true }) |retry| {
        const options = b.addOptions();
        options.addOption(u16, "sha_size", 104);
        options.addOption(u16, "sha_align", 4);
        options.addOption(bool, "crypto_sha_hardware", true);
        options.addOption(bool, "crypto_reference", false);
        options.addOption(bool, "retry", retry);
        const sha_tests = b.addTest(.{
            .test_runner = crypto_runner,
            .name = if (retry) "sha-unavailable-retry" else "sha-unavailable-fail",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/sha_unavailable_tests.zig"),
                .target = b.graph.host,
                .optimize = optimize,
            }),
        });
        sha_tests.root_module.addImport("test_image", sha_tests.root_module);
        sha_tests.root_module.addImport("standard_runner", standard_runner);
        sha_tests.root_module.addOptions("openthread_options", options);
        test_step.dependOn(&b.addRunArtifact(sha_tests).step);
    }

    const rcp_tests = b.addTest(.{
        .name = "openthread-rcp-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/rcp_tests.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const rcp = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    configure_rcp(b, rcp, upstream, b.graph.host, optimize);
    rcp.addCMacro("OPENTHREAD_CONFIG_ASSERT_ENABLE", "1");
    rcp.addCSourceFile(.{ .file = b.path("test/rcp_hdlc.cpp"), .flags = cxx_flags });
    const host_microzig = add_test_microzig(b, rcp, b.graph.host, optimize);
    rcp_tests.root_module.addImport("openthread", rcp);
    rcp_tests.root_module.addAnonymousImport("receive_contract", .{ .root_source_file = b.path("test/receive_contract.zig") });
    rcp_tests.root_module.addAnonymousImport("nordic_fixture", .{ .root_source_file = b.addWriteFiles().add("no_nordic.zig", "pub const available = false;") });
    rcp_tests.root_module.addImport("microzig", host_microzig);
    test_step.dependOn(&b.addRunArtifact(rcp_tests).step);

    if (b.graph.host.result.os.tag == .linux) {
        add_rcp_host_test(b, sources, rcp, host_microzig);
        for ([_]*std.Build.Step.Compile{ tests, software_crypto_tests, rcp_tests }, [_][]const u8{ "node", "software", "rcp" }) |artifact, kind| {
            const symbols = b.addSystemCommand(&.{"python3"});
            symbols.addFileArg(b.path("test/crypto_symbols.py"));
            symbols.addArg(kind);
            symbols.addArtifactArg(artifact);
            test_step.dependOn(&symbols.step);
        }
    }

    const check = b.step("check", "Link Thread nodes and the RCP on Thumb and RV32");
    for ([_]std.Target.Query{
        .{ .cpu_arch = .thumb, .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m4 }, .os_tag = .freestanding, .abi = .eabihf },
        .{ .cpu_arch = .riscv32, .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 }, .cpu_features_add = std.Target.riscv.featureSet(&.{ .m, .a, .c }), .os_tag = .freestanding, .abi = .none },
    }) |query| {
        const embedded = b.resolveTargetQuery(query);
        const rcp_embedded = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = embedded,
            .optimize = .small,
        });
        configure_rcp(b, rcp_embedded, upstream, embedded, .small);
        _ = add_test_microzig(b, rcp_embedded, embedded, .small);
        const rcp_link = b.addExecutable(.{
            .name = b.fmt("openthread-{t}-rcp", .{query.cpu_arch.?}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/rcp_check.zig"),
                .target = embedded,
                .optimize = .small,
                .single_threaded = true,
                .imports = &.{.{ .name = "openthread", .module = rcp_embedded }},
            }),
        });
        rcp_link.entry = .{ .symbol_name = "_start" };
        rcp_link.link_gc_sections = false;
        _ = rcp_link.getEmittedBin();
        check.dependOn(&rcp_link.step);
        for ([_]Role{ .ftd, .mtd }) |check_role| for ([_]struct { cli: bool, csl: bool }{
            .{ .cli = false, .csl = true },
            .{ .cli = true, .csl = true },
            .{ .cli = true, .csl = false },
        }) |variant| {
            const fixture = b.createModule(.{
                .root_source_file = b.path("test/check.zig"),
                .target = embedded,
                .optimize = .small,
                .single_threaded = true,
            });
            const ot = b.createModule(.{
                .root_source_file = b.path("src/root.zig"),
                .target = embedded,
                .optimize = .small,
            });
            configure(b, ot, sources, embedded, .small, .{ .role = check_role, .commissioner = check_role == .ftd, .cli = variant.cli, .csl = variant.csl });
            const check_options = b.addOptions();
            check_options.addOption(bool, "cli", variant.cli);
            fixture.addOptions("check_options", check_options);
            const microzig = add_test_microzig(b, ot, embedded, .small);
            fixture.addImport("openthread", ot);
            fixture.addImport("microzig", microzig);
            const exe = b.addExecutable(.{
                .name = b.fmt("openthread-{t}-{t}{s}{s}", .{ query.cpu_arch.?, check_role, if (variant.cli) "-cli" else "", if (variant.csl) "" else "-no-csl" }),
                .root_module = fixture,
            });
            exe.entry = .{ .symbol_name = "_start" };
            exe.link_gc_sections = false;
            // A compile step without a requested binary can skip the linker.
            _ = exe.getEmittedBin();
            check.dependOn(&exe.step);
        };
    }
}

const Sources = struct {
    upstream: *std.Build.Dependency,
    tls: *std.Build.Dependency,
    core: []const []const u8,
    cli: []const []const u8,
    crypto: []const []const u8,
    dtls: []const []const u8,
};

// OpenThread supplies placement new and needs no C++ standard library.
const cxx_flags: []const []const u8 = &.{
    "-std=c++11",              "-fno-exceptions", "-fno-rtti",
    "-fno-threadsafe-statics", "-nostdinc++",     "-Werror=global-constructors",
};

const tls_flags: []const []const u8 = &.{ "-std=c11", "-ffunction-sections", "-fdata-sections" };

fn p256_ct_module(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Module {
    return b.dependency("p256_ct", .{ .target = target, .optimize = .fast }).module("p256_ct");
}

fn configure(
    b: *std.Build,
    module: *std.Build.Module,
    sources: Sources,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    features: Features,
) void {
    const freestanding = target.result.os.tag == .freestanding;
    if (features.multiple and freestanding) @panic("OpenThread multiple instances are supported on the host");

    configure_platform(b, module, sources.upstream, sources.tls, target, optimize, features);
    // Firmware gets the C and C++ code as an archive, so that a linker script can place it by name.
    const code = if (freestanding) b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = false,
        // A library's module takes neither of these from the firmware that links it.
        .strip = false,
        .unwind_tables = .none,
    }) else module;
    if (freestanding) {
        add_includes(b, code, sources.upstream);
        code.linkLibrary(foundation_libc(b, target, optimize, features));
        const library = b.addLibrary(.{ .name = "openthread-core", .root_module = code });
        // The firmware's linker drops the functions and data that nothing uses.
        library.link_function_sections = true;
        library.link_data_sections = true;
        module.linkLibrary(library);
    }
    code.addIncludePath(sources.tls.path("include"));

    code.addCMacro("OPENTHREAD_CONFIG_FILE", "\"openthread-core-microzig-config.h\"");
    if (features.crypto_self_test) code.addCMacro("MICROZIG_CRYPTO_SELF_TEST", "1");
    if (features.crypto_steps) code.addCMacro("MICROZIG_ECP_STEPS", "1");
    if (features.crypto_multiply) code.addCMacro("MICROZIG_ECP_MULTIPLY", "1");
    add_sha_macros(b, code, features);
    if (optimize == .debug) code.addCMacro("MICROZIG_SHA_DEBUG", "1");
    code.addCMacro("MBEDTLS_CONFIG_FILE", "\"mbedtls-microzig-config.h\"");
    code.addCMacro("OPENTHREAD_FTD", if (features.role == .ftd) "1" else "0");
    code.addCMacro("OPENTHREAD_MTD", if (features.role == .mtd) "1" else "0");
    code.addCMacro("OPENTHREAD_RADIO", "0");
    code.addCMacro("OPENTHREAD_CONFIG_MULTIPLE_INSTANCE_ENABLE", if (features.multiple) "1" else "0");
    code.addCMacro("OPENTHREAD_CONFIG_MLE_MAX_CHILDREN", b.fmt("{d}", .{features.max_children}));
    code.addCMacro("OPENTHREAD_CONFIG_COMMISSIONER_ENABLE", if (features.commissioner) "1" else "0");
    if (features.commissioner) {
        // The commissioner is the DTLS server the joiner connects to.
        code.addCMacro("MBEDTLS_SSL_SRV_C", "1");
        code.addCMacro("MBEDTLS_SSL_COOKIE_C", "1");
    }
    if (features.cli) code.addCMacro("MICROZIG_OPENTHREAD_CLI", "1");
    code.addCMacro("MICROZIG_OPENTHREAD_CSL", if (features.csl) "1" else "0");
    code.addCMacro("PACKAGE_NAME", "\"OPENTHREAD\"");
    code.addCMacro("PACKAGE_VERSION", "\"2026.12.0\"");

    const core = sources.upstream.path("src/core");
    if (features.bench_drbg) {
        for (sources.core) |file| {
            const flags = if (std.mem.eql(u8, file, "crypto/crypto_platform_mbedtls.cpp"))
                cxx_flags ++ .{"-DotPlatCryptoRandomGet=microzig_ot_bench_random_get"}
            else
                cxx_flags;
            code.addCSourceFile(.{ .file = core.path(b, file), .flags = flags });
        }
    } else {
        code.addCSourceFiles(.{ .root = core, .files = sources.core, .flags = cxx_flags });
    }
    code.addCSourceFile(.{ .file = b.path("src/shim.cpp"), .flags = cxx_flags });
    if (features.cli) {
        for (sources.cli) |file| {
            const flags = if (features.cli_join_gate and std.mem.eql(u8, file, "cli_joiner.cpp"))
                cxx_flags ++ .{"-DotJoinerStart=microzig_ot_cli_joiner_start"}
            else if (features.cli_join_gate and std.mem.eql(u8, file, "cli_commissioner.cpp"))
                cxx_flags ++ .{"-DotCommissionerStart=microzig_ot_cli_commissioner_start"}
            else if (features.cli_join_gate and std.mem.eql(u8, file, "cli_srp_client.cpp"))
                cxx_flags ++ .{"-DotSrpClientSetHostName=microzig_ot_cli_srp_client_set_host_name"}
            else
                cxx_flags;
            code.addCSourceFile(.{ .file = sources.upstream.path("src/cli").path(b, file), .flags = flags });
        }
        code.addCSourceFile(.{ .file = b.path("src/cli.cpp"), .flags = cxx_flags });
    }
    add_abi(b, code, &.{});
    code.addIncludePath(sources.tls.path("library"));
    code.addCSourceFile(.{ .file = b.path("src/sha256_stream.c"), .flags = tls_flags });
    code.addCSourceFile(.{ .file = b.path("src/ecp_provider.c"), .flags = tls_flags });
    if (features.crypto_steps)
        code.addCSourceFile(.{ .file = b.path("src/ecp_steps.c"), .flags = tls_flags });
    if (features.crypto_reference) {
        const ref_flags = force_include(b, "include/crypto-reference-renames.h");
        const flags = std.mem.concat(b.allocator, []const u8, &.{ tls_flags, ref_flags }) catch @panic("out of memory");
        code.addCSourceFile(.{ .file = b.path("src/sha256_reference.c"), .flags = flags });
        code.addCSourceFile(.{ .file = b.path("src/sha256_block_reference.c"), .flags = tls_flags });
        for ([_][]const u8{ "sha256.c", "md.c", "hkdf.c", "hmac_drbg.c", "ecdsa.c" }) |file|
            code.addCSourceFile(.{ .file = sources.tls.path("library").path(b, file), .flags = flags });
    }
    const private_flags = force_include(b, "include/ecp-microzig-renames.h");
    const software_flags = if (optimize == .small) tls_flags ++ .{"-O2"} else tls_flags;
    code.addCSourceFile(.{
        .file = b.path("src/ecp_software.c"),
        .flags = std.mem.concat(b.allocator, []const u8, &.{ software_flags, private_flags, &.{"-DMICROZIG_ECP_SOFTWARE_COPY=1"} }) catch @panic("out of memory"),
    });
    if (features.test_ecp) code.addCMacro("MICROZIG_ECP_FIXTURE", "1");
    for ([_][]const []const u8{ sources.crypto, sources.dtls }) |files| for (files) |file| {
        // A node runs nothing else while it computes EC-JPAKE, so its arithmetic is built for speed.
        const hot = optimize == .small and (std.mem.startsWith(u8, file, "bignum") or std.mem.startsWith(u8, file, "ecp"));
        const flags = if (hot) tls_flags ++ .{"-O2"} else tls_flags;
        const ecp_flags: []const []const u8 = if (std.mem.eql(u8, file, "ecdsa.c"))
            force_include(b, "include/ecdsa_verify_name.h")
        else if (std.mem.eql(u8, file, "ecp.c"))
            force_include(b, "include/ecp-microzig-renames.h")
        else
            &.{};
        const source = if (std.mem.eql(u8, file, "ecp.c"))
            provider_ecp_source(b, sources.tls)
        else
            sources.tls.path("library").path(b, file);
        code.addCSourceFile(.{
            .file = source,
            .flags = std.mem.concat(b.allocator, []const u8, &.{ flags, ecp_flags }) catch @panic("out of memory"),
        });
    };
}

fn add_sha_macros(b: *std.Build, module: *std.Build.Module, features: Features) void {
    module.addCMacro("MBEDTLS_SHA256_ALT", "1");
    module.addCMacro("MICROZIG_SHA_SIZE", b.fmt("{d}", .{features.sha_size}));
    module.addCMacro("MICROZIG_SHA_ALIGN", b.fmt("{d}", .{features.sha_align}));
}

fn force_include(b: *std.Build, file: []const u8) []const []const u8 {
    return b.graph.dupeStrings(&.{ "-include", b.root.joinString(b.allocator, file) catch @panic("out of memory") });
}

fn provider_ecp_source(b: *std.Build, tls: *std.Build.Dependency) std.Build.LazyPath {
    // Leave upstream callers of the two public wrappers bound to the
    // dispatcher. The source-local header renames the two scalar bodies.
    return edit_source(b, tls, "library/ecp.c", &.{
        .{
            .old =
            \\int mbedtls_ecp_mul(mbedtls_ecp_group *grp, mbedtls_ecp_point *R,
            \\                    const mbedtls_mpi *m, const mbedtls_ecp_point *P,
            \\                    int (*f_rng)(void *, unsigned char *, size_t), void *p_rng)
            \\{
            \\    return mbedtls_ecp_mul_restartable(grp, R, m, P, f_rng, p_rng, NULL);
            \\}
            ,
            .new = "",
        },
        .{
            .old =
            \\int mbedtls_ecp_muladd(mbedtls_ecp_group *grp, mbedtls_ecp_point *R,
            \\                       const mbedtls_mpi *m, const mbedtls_ecp_point *P,
            \\                       const mbedtls_mpi *n, const mbedtls_ecp_point *Q)
            \\{
            \\    return mbedtls_ecp_muladd_restartable(grp, R, m, P, n, Q, NULL);
            \\}
            ,
            .new = "",
        },
    });
}

fn configure_platform(
    b: *std.Build,
    module: *std.Build.Module,
    upstream: *std.Build.Dependency,
    tls: ?*std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    features: Features,
) void {
    const freestanding = target.result.os.tag == .freestanding;
    const options = b.addOptions();
    options.addOption(bool, "multiple_instances", features.multiple);
    options.addOption(Role, "role", features.role);
    options.addOption(u16, "max_children", features.max_children);
    options.addOption(bool, "cli", features.cli);
    options.addOption(bool, "csl", features.csl);
    options.addOption(u16, "sha_size", features.sha_size);
    options.addOption(u16, "sha_align", features.sha_align);
    options.addOption(bool, "crypto_sha_hardware", features.crypto_sha_hardware);
    options.addOption(bool, "crypto_steps", features.crypto_steps);
    options.addOption(bool, "crypto_multiply", features.crypto_multiply);
    options.addOption(bool, "crypto_reference", features.crypto_reference);
    module.addOptions("openthread_options", options);
    // The bridge's curve checks, always at ReleaseFast: Gate G1 holds for that build
    // (docs/design/esp-ecc-blinding.md, Constant-time primitive).
    module.addImport("p256_ct", p256_ct_module(b, target));

    const tls_headers = features.crypto_steps or features.crypto_self_test or features.test_ecp;
    const translate = translate_api(b, upstream, features.role == .rcp, target, optimize);
    if (tls_headers) {
        translate.addIncludePath(b.path("include"));
        translate.addIncludePath(tls.?.path("include"));
        translate.defineCMacro("MBEDTLS_CONFIG_FILE", "\"mbedtls-microzig-config.h\"");
        translate.defineCMacro("MBEDTLS_ALLOW_PRIVATE_ACCESS", "1");
    }
    if (features.crypto_self_test) translate.defineCMacro("MICROZIG_CRYPTO_SELF_TEST", "1");
    if (features.crypto_steps) translate.defineCMacro("MICROZIG_ECP_STEPS", "1");
    if (tls_headers) {
        translate.defineCMacro("MBEDTLS_SHA256_ALT", "1");
        translate.defineCMacro("MICROZIG_SHA_SIZE", b.fmt("{d}", .{features.sha_size}));
        translate.defineCMacro("MICROZIG_SHA_ALIGN", b.fmt("{d}", .{features.sha_align}));
    }
    module.addImport("c", translate.createModule());

    module.link_libc = !freestanding;
    module.link_libcpp = false;
    if (freestanding) {
        // Nothing unwinds the firmware, and a linker script can place the tables in RAM.
        module.unwind_tables = .none;
        translate.addIncludePath(b.dependency("foundationlibc", .{}).path("include"));
        module.linkLibrary(foundation_libc(b, target, optimize, features));
    }
    add_includes(b, module, upstream);
}

fn add_includes(b: *std.Build, module: *std.Build.Module, upstream: *std.Build.Dependency) void {
    module.addIncludePath(b.path("include"));
    for ([_][]const u8{ "include", "src", "src/include", "src/core" }) |path|
        module.addIncludePath(upstream.path(path));
}

fn foundation_libc(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    features: Features,
) *std.Build.Step.Compile {
    return b.dependency("foundationlibc", .{
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
        .printf = !features.platform_printf,
    }).artifact("foundation");
}

fn translate_api(
    b: *std.Build,
    upstream: *std.Build.Dependency,
    rcp: bool,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.TranslateC {
    const translate = b.addTranslateC(.{
        .root_source_file = b.path(if (rcp) "include/microzig-openthread-rcp.h" else "include/microzig-openthread.h"),
        .target = target,
        .optimize = optimize,
        // A host needs libc's headers on the include path; a freestanding target gets
        // foundationlibc's from the caller.
        .link_libc = target.result.os.tag != .freestanding,
    });
    translate.addIncludePath(upstream.path("include"));
    return translate;
}

/// `src/radio.zig` with the tests' owner instead of a node's.
fn configure_radio_adapter(b: *std.Build, module: *std.Build.Module, c: *std.Build.Module, upstream: *std.Build.Dependency) void {
    module.addImport("c", c);
    module.addImport("owner.zig", b.createModule(.{
        .root_source_file = b.path("src/radio_test_owner.zig"),
        .imports = &.{.{ .name = "c", .module = c }},
    }));
    module.addIncludePath(b.path("include"));
    module.addIncludePath(upstream.path("include"));
    // The mirrors in abi-layout.h have the firmware targets' bitfield layout. A Windows host
    // would lay the C side out differently. No other C file is in this module to disagree.
    add_abi(b, module, &.{"-mno-ms-bitfields"});
}

fn configure_rcp(
    b: *std.Build,
    module: *std.Build.Module,
    upstream: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) void {
    configure_platform(b, module, upstream, null, target, optimize, .{ .role = .rcp });
    add_abi(b, module, &.{});
    module.addCMacro("OPENTHREAD_CONFIG_FILE", "\"openthread-core-microzig-rcp-config.h\"");
    module.addCMacro("OPENTHREAD_FTD", "0");
    module.addCMacro("OPENTHREAD_MTD", "0");
    module.addCMacro("OPENTHREAD_RADIO", "1");
    module.addCMacro("OPENTHREAD_CONFIG_NCP_HDLC_ENABLE", "1");
    module.addCMacro("OPENTHREAD_SPINEL_CONFIG_OPENTHREAD_MESSAGE_ENABLE", "0");
    module.addCMacro("PACKAGE_NAME", "\"OPENTHREAD\"");
    module.addCMacro("PACKAGE_VERSION", "\"2026.12.0\"");
    for (source_list(b, upstream, "src/core/CMakeLists.txt", "RADIO_COMMON_SOURCES", .cpp)) |file| {
        // This inactive provider includes the TLS and PSA headers before testing CRYPTO_LIB.
        if (std.mem.eql(u8, file, "crypto/crypto_platform_psa.cpp")) continue;
        const source = if (std.mem.eql(u8, file, "mac/sub_mac.cpp"))
            edit_source(b, upstream, "src/core/mac/sub_mac.cpp", &.{
                .{ .old = "#include \"sub_mac.hpp\"", .new = "#include \"mac/sub_mac.hpp\"\nextern \"C\" bool microzig_ot_rcp_radio_available(otInstance *);" },
                .{
                    .old = "exit:\n    SuccessOrAssert(error);\n    return error;\n}\n\nError SubMac::Disable",
                    .new = "exit:\n    if (error != kErrorFailed || microzig_ot_rcp_radio_available(&GetInstance())) { SuccessOrAssert(error); }\n    return error;\n}\n\nError SubMac::Disable",
                },
            })
        else
            upstream.path("src/core").path(b, file);
        module.addCSourceFile(.{ .file = source, .flags = cxx_flags });
    }
    for (source_list(b, upstream, "src/ncp/CMakeLists.txt", "COMMON_SOURCES", .cpp)) |file| {
        // Only the stack-reset command needs unconditional teardown.
        const flags = if (std.mem.eql(u8, file, "ncp_base.cpp"))
            cxx_flags ++ .{
                "-DotInstanceResetRadioStack=microzig_ot_reset_radio_stack",
                "-DotPlatLogOutput=microzig_ot_rcp_spinel_log",
                "-DotLinkRawSleep=microzig_ot_rcp_raw_sleep",
            }
        else if (std.mem.eql(u8, file, "ncp_base_radio.cpp"))
            cxx_flags ++ .{
                "-DotLinkRawGetTransmitBuffer=microzig_ot_rcp_transmit_buffer",
                "-DotLinkRawSetMacKey=microzig_ot_rcp_set_mac_key",
                "-DotLinkRawSetReceiveDone=microzig_ot_rcp_set_receive_done",
            }
        else
            cxx_flags;
        const source = if (std.mem.eql(u8, file, "ncp_base.cpp"))
            rcp_ncp_base(b, upstream)
        else if (std.mem.eql(u8, file, "ncp_base_radio.cpp"))
            edit_source(b, upstream, "src/ncp/ncp_base_radio.cpp", &.{
                .{ .old = "#include \"ncp_base.hpp\"", .new = "#include \"ncp/ncp_base.hpp\"\nextern \"C\" bool microzig_ot_rcp_radio_available(otInstance *);" },
                .{ .old = "    frame = otLinkRawGetTransmitBuffer(mInstance);", .new = "    VerifyOrExit(microzig_ot_rcp_radio_available(mInstance), error = OT_ERROR_FAILED);\n    frame = otLinkRawGetTransmitBuffer(mInstance);" },
            })
        else if (std.mem.eql(u8, file, "changed_props_set.cpp"))
            rcp_changed_props(b, upstream)
        else
            upstream.path("src/ncp").path(b, file);
        module.addCSourceFile(.{ .file = source, .flags = flags });
    }
    for (source_list(b, upstream, "src/lib/spinel/CMakeLists.txt", "COMMON_SOURCES", .c_and_cpp)) |file| {
        module.addCSourceFile(.{
            .file = upstream.path("src/lib/spinel").path(b, file),
            .flags = if (std.mem.endsWith(u8, file, ".c")) tls_flags else cxx_flags,
        });
    }
    module.addCSourceFile(.{ .file = upstream.path("src/lib/hdlc/hdlc.cpp"), .flags = cxx_flags });
    module.addCSourceFile(.{ .file = b.path("src/rcp.cpp"), .flags = cxx_flags });
}

const SourceEdit = struct { old: []const u8, new: []const u8 };

fn rcp_changed_props(b: *std.Build, upstream: *std.Build.Dependency) std.Build.LazyPath {
    return edit_source(b, upstream, "src/ncp/changed_props_set.cpp", &.{
        .{ .old = "#include \"changed_props_set.hpp\"", .new = "#include \"ncp/changed_props_set.hpp\"" },
        .{
            // A reset with TID zero reports its error through this set.
            .old = "    {SPINEL_PROP_LAST_STATUS, SPINEL_STATUS_DROPPED, true},",
            .new = "    {SPINEL_PROP_LAST_STATUS, SPINEL_STATUS_DROPPED, true},\n" ++
                "    {SPINEL_PROP_LAST_STATUS, SPINEL_STATUS_UNIMPLEMENTED, false},",
        },
    });
}

fn rcp_ncp_base(b: *std.Build, upstream: *std.Build.Dependency) std.Build.LazyPath {
    return edit_source(b, upstream, "src/ncp/ncp_base.cpp", &.{
        .{
            .old = "#include \"ncp_base.hpp\"",
            .new = "#include \"ncp/ncp_base.hpp\"\n" ++
                "extern \"C\" bool microzig_ot_rcp_has_bootloader(otInstance *aInstance);",
        },
        .{
            .old =
            \\#if OPENTHREAD_CONFIG_PLATFORM_BOOTLOADER_MODE_ENABLE
            \\    else if (reset_type == SPINEL_RESET_BOOTLOADER)
            \\    {
            \\        // Signal a platform reset to bootloader mode.
            \\        // If implemented, this function shouldn't return.
            \\        error = otInstanceResetToBootloader(mInstance);
            \\    }
            \\#endif
            ,
            .new =
            \\    else if (reset_type == SPINEL_RESET_BOOTLOADER)
            \\    {
            \\        error = OT_ERROR_NOT_IMPLEMENTED;
            \\#if OPENTHREAD_CONFIG_PLATFORM_BOOTLOADER_MODE_ENABLE
            \\        if (microzig_ot_rcp_has_bootloader(mInstance))
            \\        {
            \\            if (SPINEL_HEADER_GET_TID(aHeader) != 0)
            \\            {
            \\                error = PrepareLastStatusResponse(aHeader, SPINEL_STATUS_OK);
            \\                if (error != OT_ERROR_NONE) return error;
            \\            }
            \\            error = otInstanceResetToBootloader(mInstance);
            \\        }
            \\#endif
            \\        if (error == OT_ERROR_NOT_IMPLEMENTED && SPINEL_HEADER_GET_TID(aHeader) == 0)
            \\        {
            \\            mChangedPropsSet.AddLastStatus(SPINEL_STATUS_UNIMPLEMENTED);
            \\            mUpdateChangedPropsTask.Post();
            \\            return OT_ERROR_NONE;
            \\        }
            \\        return error;
            \\    }
            ,
        },
        .{
            .old = "    SuccessOrExit(error = mEncoder.WriteUintPacked(SPINEL_CAP_RCP_RESET_TO_BOOTLOADER));",
            .new = "    if (microzig_ot_rcp_has_bootloader(mInstance))\n    {\n" ++
                "        SuccessOrExit(error = mEncoder.WriteUintPacked(SPINEL_CAP_RCP_RESET_TO_BOOTLOADER));\n    }",
        },
        .{
            .old = "    unsigned int channel = 0;\n    otError      error   = OT_ERROR_NONE;",
            .new = "    unsigned int channel = 0;\n    otError      error   = OT_ERROR_NONE;\n" ++
                "    const uint8_t previousChannel = otLinkGetChannel(mInstance);",
        },
        .{
            .old = "    error = otLinkSetChannel(mInstance, static_cast<uint8_t>(channel));",
            .new = "    VerifyOrExit(channel >= 11 && channel <= 26, error = OT_ERROR_INVALID_ARGS);\n" ++
                "    error = otLinkSetChannel(mInstance, static_cast<uint8_t>(channel));",
        },
        .{
            .old = "if (otLinkRawIsEnabled(mInstance) && mIsRawStreamEnabled[mCurCommandIid])\n    {\n" ++
                "        error = otLinkRawReceive(mInstance);",
            .new = "if (otLinkRawIsEnabled(mInstance) && mIsRawStreamEnabled[mCurCommandIid])\n    {\n" ++
                "        error = otLinkRawReceive(mInstance);\n" ++
                "        if (error != OT_ERROR_NONE) { IgnoreError(otLinkSetChannel(mInstance, previousChannel)); }",
        },
        .{
            .old = "    mIsRawStreamEnabled[mCurCommandIid] = enabled;",
            .new = "    SuccessOrExit(error);\n    mIsRawStreamEnabled[mCurCommandIid] = enabled;",
        },
    });
}

fn edit_source(b: *std.Build, upstream: *std.Build.Dependency, file: []const u8, edits: []const SourceEdit) std.Build.LazyPath {
    const path = upstream.builder.root.joinString(b.graph.arena, file) catch @panic("out of memory");
    var source = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.graph.arena, .limited(128 * 1024)) catch |err|
        std.debug.panic("reading dependency source: {t}", .{err});
    // A dependency upgrade must preserve each edited command or status.
    for (edits) |edit| {
        const index = std.mem.indexOf(u8, source, edit.old) orelse @panic("dependency source changed");
        if (std.mem.indexOf(u8, source[index + edit.old.len ..], edit.old) != null) @panic("ambiguous dependency source edit");
        source = b.fmt("{s}{s}{s}", .{ source[0..index], edit.new, source[index + edit.old.len ..] });
    }
    return b.addWriteFiles().add(std.fs.path.basename(file), source);
}

fn add_rcp_host_test(b: *std.Build, sources: Sources, rcp: *std.Build.Module, microzig: *std.Build.Module) void {
    const cli = b.addExecutable(.{
        .name = "ot-cli",
        .root_module = b.createModule(.{ .target = b.graph.host, .optimize = .fast, .link_libc = true, .link_libcpp = true }),
    });
    const module = cli.root_module;
    const upstream = sources.upstream;
    for ([_][]const u8{ "include", "src", "src/core", "src/include", "src/posix/platform", "src/posix/platform/include" }) |dir|
        module.addIncludePath(upstream.path(dir));
    module.addIncludePath(b.path("include"));
    module.addIncludePath(sources.tls.path("include"));
    module.addCMacro("OPENTHREAD_CONFIG_FILE", "\"openthread-core-posix-config.h\"");
    module.addCMacro("OPENTHREAD_FTD", "1");
    module.addCMacro("OPENTHREAD_MTD", "0");
    module.addCMacro("OPENTHREAD_RADIO", "0");
    module.addCMacro("OPENTHREAD_CONFIG_THREAD_VERSION", "OT_THREAD_VERSION_1_4");
    module.addCMacro("OPENTHREAD_CONFIG_PLATFORM_USEC_TIMER_ENABLE", "1");
    module.addCMacro("OPENTHREAD_CONFIG_PLATFORM_NETIF_ENABLE", "0");
    module.addCMacro("OPENTHREAD_CONFIG_TCP_ENABLE", "0");
    module.addCMacro("OPENTHREAD_BUILD_DATETIME", "\"reproducible build\"");
    module.addCMacro("OPENTHREAD_POSIX_CONFIG_DAEMON_ENABLE", "0");
    module.addCMacro("OPENTHREAD_SPINEL_CONFIG_OPENTHREAD_MESSAGE_ENABLE", "0");
    module.addCMacro("MBEDTLS_CONFIG_FILE", "\"mbedtls-microzig-config.h\"");
    module.addCMacro("PACKAGE_NAME", "\"OPENTHREAD\"");
    module.addCMacro("PACKAGE_VERSION", "\"2026.12.0\"");
    module.linkSystemLibrary("util", .{});
    module.linkSystemLibrary("rt", .{});
    const flags: []const []const u8 = &.{ "-std=gnu++11", "-fno-exceptions", "-fno-rtti" };
    module.addCSourceFiles(.{ .root = upstream.path("src/core"), .files = sources.core, .flags = flags });
    module.addCSourceFiles(.{ .root = upstream.path("src/cli"), .files = sources.cli, .flags = flags });
    module.addCSourceFiles(.{
        .root = upstream.path("src/posix/platform"),
        .files = read_source_list(b, upstream, "src/posix/platform/CMakeLists.txt", "add_library(openthread-posix", .cpp),
        .flags = flags,
    });
    const app = read_source_list(b, upstream, "src/posix/cli.cmake", "add_executable(ot-cli", .c_and_cpp);
    const spinel = source_list(b, upstream, "src/lib/spinel/CMakeLists.txt", "COMMON_SOURCES", .c_and_cpp);
    for ([_]struct { dir: []const u8, files: []const []const u8 }{
        .{ .dir = "src/posix", .files = app },
        .{ .dir = "src/lib/spinel", .files = spinel },
        .{ .dir = "src/lib/spinel", .files = &.{ "logger.cpp", "radio_spinel.cpp", "spinel_driver.cpp" } },
        .{ .dir = "src/lib/hdlc", .files = &.{"hdlc.cpp"} },
        .{ .dir = "src/lib/url", .files = &.{"url.cpp"} },
        .{ .dir = "src/lib/platform", .files = &.{"exit_code.c"} },
    }) |group| for (group.files) |file| {
        module.addCSourceFile(.{
            .file = upstream.path(group.dir).path(b, file),
            .flags = if (std.mem.endsWith(u8, file, ".c")) &.{"-std=gnu11"} else flags,
        });
    };
    for ([_][]const []const u8{ sources.crypto, sources.dtls }) |files|
        module.addCSourceFiles(.{ .root = sources.tls.path("library"), .files = files, .flags = tls_flags });

    const server = b.addExecutable(.{
        .name = "simulated-rcp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/rcp_host.zig"),
            .target = b.graph.host,
            .optimize = .fast,
            .imports = &.{ .{ .name = "openthread", .module = rcp }, .{ .name = "microzig", .module = microzig } },
        }),
    });
    const run = b.addSystemCommand(&.{"python3"});
    run.addFileArg(b.path("test/rcp_host.py"));
    run.addArtifactArg(server);
    run.addArtifactArg(cli);
    b.step("test-rcp-host", "Run OpenThread POSIX CLI against the simulated RCP").dependOn(&run.step);
}

fn add_abi(b: *std.Build, module: *std.Build.Module, comptime extra_flags: []const []const u8) void {
    module.addCSourceFile(.{ .file = b.path("src/abi.c"), .flags = &[_][]const u8{ "-std=c11", "-ffunction-sections", "-fdata-sections" } ++ extra_flags });
}

fn add_test_microzig(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const drivers = b.dependency("drivers", .{ .target = target, .optimize = optimize });
    const microzig = b.createModule(.{
        .root_source_file = b.path("test/microzig.zig"),
        .imports = &.{.{ .name = "drivers", .module = drivers.module("drivers") }},
    });
    module.addImport("microzig", microzig);
    return microzig;
}

const SourceSuffix = enum { c, cpp, c_and_cpp };

// The upstream lists are literal, one source per line. Fail on a change in
// their syntax so a dependency upgrade cannot silently omit sources.
fn source_list(b: *std.Build, dep: *std.Build.Dependency, path: []const u8, name: []const u8, suffix: SourceSuffix) []const []const u8 {
    return read_source_list(b, dep, path, b.fmt("set({s}", .{name}), suffix);
}

fn read_source_list(b: *std.Build, dep: *std.Build.Dependency, path: []const u8, start: []const u8, suffix: SourceSuffix) []const []const u8 {
    const source_path = dep.builder.root.joinString(b.graph.arena, path) catch @panic("out of memory");
    const contents = std.Io.Dir.cwd().readFileAlloc(b.graph.io, source_path, b.graph.arena, .limited(64 * 1024)) catch |err|
        std.debug.panic("reading {s}: {t}", .{ path, err });
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), start)) break;
    } else std.debug.panic("missing {s} in {s}", .{ start, path });

    var files: std.ArrayList([]const u8) = .empty;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, ")") and files.items.len != 0) return files.items;
        const valid_suffix = switch (suffix) {
            .c => std.mem.endsWith(u8, line, ".c"),
            .cpp => std.mem.endsWith(u8, line, ".cpp"),
            .c_and_cpp => std.mem.endsWith(u8, line, ".c") or std.mem.endsWith(u8, line, ".cpp"),
        };
        if (!valid_suffix or std.mem.findAny(u8, line, " \t${}") != null)
            std.debug.panic("unexpected entry in {s}: {s}", .{ start, line });
        files.append(b.graph.arena, line) catch @panic("out of memory");
    }
    std.debug.panic("unterminated {s} in {s}", .{ start, path });
}
