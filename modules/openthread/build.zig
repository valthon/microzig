const std = @import("std");

pub const Role = enum { ftd, mtd };

const Features = struct {
    sha256_block: bool = false,
    p256_multiply: bool = false,
    role: Role = .ftd,
    multiple: bool = false,
    commissioner: bool = false,
    cli: bool = false,
    max_children: u16 = 10,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const features: Features = .{
        .sha256_block = b.option(bool, "sha256_block", "Use the image's Crypto SHA-256 block hook") orelse false,
        .p256_multiply = b.option(bool, "p256_multiply", "Use the image's Crypto P-256 multiplication hook") orelse false,
        .role = b.option(Role, "role", "Thread device role") orelse .ftd,
        .multiple = b.option(bool, "multiple_instances", "Enable multiple instances on the host") orelse false,
        .commissioner = b.option(bool, "commissioner", "Let the device admit joiners") orelse false,
        .cli = b.option(bool, "cli", "Include OpenThread's command line") orelse false,
        .max_children = b.option(u16, "max_children", "Children a router can hold (default: 10)") orelse 10,
    };

    const upstream_result = b.dependencyLazy("openthread", .{});
    const tls_result = b.dependencyLazy("mbedtls", .{});
    const upstream = upstream_result catch return;
    const tls = tls_result catch return;
    const sources: Sources = .{
        .upstream = upstream,
        .tls = tls,
        .core = source_list(b, upstream, "src/core/CMakeLists.txt", "COMMON_SOURCES", ".cpp"),
        .cli = source_list(b, upstream, "src/cli/CMakeLists.txt", "COMMON_SOURCES", ".cpp"),
        .crypto = source_list(b, tls, "library/CMakeLists.txt", "src_crypto", ".c"),
        .dtls = source_list(b, tls, "library/CMakeLists.txt", "src_tls", ".c"),
    };

    const module = b.addModule("openthread", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    configure(b, module, sources, target, optimize, features);
    if (!b.isRoot()) return;

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    configure(b, tests.root_module, sources, b.graph.host, optimize, .{ .multiple = true, .commissioner = true, .cli = true, .sha256_block = true, .p256_multiply = true });
    _ = add_test_microzig(b, tests.root_module, b.graph.host, optimize);
    tests.root_module.addCMacro("OPENTHREAD_CONFIG_LOG_LEVEL_INIT", "OT_LOG_LEVEL_CRIT");
    tests.root_module.addCMacro("OPENTHREAD_CONFIG_ASSERT_ENABLE", if (optimize == .debug) "1" else "0");
    tests.root_module.addImport("sim", b.createModule(.{
        .root_source_file = b.path("test/sim.zig"),
        .imports = &.{.{ .name = "microzig", .module = tests.root_module.import_table.get("microzig").? }},
    }));
    tests.root_module.addCMacro("MBEDTLS_ECP_DP_SECP192R1_ENABLED", "1");
    tests.root_module.addCSourceFile(.{ .file = b.path("test/crypto.c"), .flags = tls_flags });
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
    const host_c = tests.root_module.import_table.get("c").?;
    radio_tests.root_module.addImport("c", host_c);
    radio_tests.root_module.addImport("owner.zig", b.createModule(.{
        .root_source_file = b.path("src/radio_test_owner.zig"),
        .imports = &.{.{ .name = "c", .module = host_c }},
    }));
    radio_tests.root_module.addIncludePath(b.path("include"));
    radio_tests.root_module.addIncludePath(upstream.path("include"));
    add_abi(b, radio_tests.root_module);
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

    const test_step = b.step("test", "Run host tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(radio_tests).step);
    test_step.dependOn(&b.addRunArtifact(sim_tests).step);

    const check = b.step("check", "Link both Thread roles on Thumb and RV32, with and without the command line");
    for ([_]std.Target.Query{
        .{ .cpu_arch = .thumb, .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m4 }, .os_tag = .freestanding, .abi = .eabihf },
        .{ .cpu_arch = .riscv32, .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 }, .cpu_features_add = std.Target.riscv.featureSet(&.{ .m, .a, .c }), .os_tag = .freestanding, .abi = .none },
    }) |query| {
        const embedded = b.resolveTargetQuery(query);
        for ([_]Role{ .ftd, .mtd }) |check_role| for ([_]bool{ false, true }) |cli| {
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
            configure(b, ot, sources, embedded, .small, .{ .role = check_role, .commissioner = check_role == .ftd, .cli = cli });
            const check_options = b.addOptions();
            check_options.addOption(bool, "cli", cli);
            fixture.addOptions("check_options", check_options);
            const microzig = add_test_microzig(b, ot, embedded, .small);
            fixture.addImport("openthread", ot);
            fixture.addImport("microzig", microzig);
            const exe = b.addExecutable(.{
                .name = b.fmt("openthread-{t}-{t}{s}", .{ query.cpu_arch.?, check_role, if (cli) "-cli" else "" }),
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

    const options = b.addOptions();
    options.addOption(bool, "multiple_instances", features.multiple);
    options.addOption(Role, "role", features.role);
    options.addOption(u16, "max_children", features.max_children);
    options.addOption(bool, "cli", features.cli);
    options.addOption(bool, "sha256_block", features.sha256_block);
    options.addOption(bool, "p256_multiply", features.p256_multiply);
    module.addOptions("openthread_options", options);

    const translate = b.addTranslateC(.{
        .root_source_file = b.path("include/microzig-openthread.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    translate.addIncludePath(sources.upstream.path("include"));
    module.addImport("c", translate.createModule());

    module.link_libc = !freestanding;
    module.link_libcpp = false;
    if (freestanding) {
        const foundation = b.dependency("foundationlibc", .{ .target = target, .optimize = optimize, .single_threaded = true });
        translate.addIncludePath(foundation.path("include"));
        module.linkLibrary(foundation.artifact("foundation"));
    }
    module.addIncludePath(b.path("include"));
    for ([_][]const u8{ "include", "src", "src/include", "src/core" }) |path|
        module.addIncludePath(sources.upstream.path(path));
    module.addIncludePath(sources.tls.path("include"));

    module.addCMacro("OPENTHREAD_CONFIG_FILE", "\"openthread-core-microzig-config.h\"");
    module.addCMacro("MBEDTLS_CONFIG_FILE", "\"mbedtls-microzig-config.h\"");
    module.addCMacro("OPENTHREAD_FTD", if (features.role == .ftd) "1" else "0");
    module.addCMacro("OPENTHREAD_MTD", if (features.role == .mtd) "1" else "0");
    module.addCMacro("OPENTHREAD_RADIO", "0");
    module.addCMacro("OPENTHREAD_CONFIG_MULTIPLE_INSTANCE_ENABLE", if (features.multiple) "1" else "0");
    module.addCMacro("OPENTHREAD_CONFIG_MLE_MAX_CHILDREN", b.fmt("{d}", .{features.max_children}));
    module.addCMacro("OPENTHREAD_CONFIG_COMMISSIONER_ENABLE", if (features.commissioner) "1" else "0");
    if (features.commissioner) {
        // The commissioner is the DTLS server the joiner connects to.
        module.addCMacro("MBEDTLS_SSL_SRV_C", "1");
        module.addCMacro("MBEDTLS_SSL_COOKIE_C", "1");
    }
    if (features.cli) module.addCMacro("MICROZIG_OPENTHREAD_CLI", "1");
    module.addCMacro("PACKAGE_NAME", "\"OPENTHREAD\"");
    module.addCMacro("PACKAGE_VERSION", "\"2026.12.0\"");

    module.addCSourceFiles(.{ .root = sources.upstream.path("src/core"), .files = sources.core, .flags = cxx_flags });
    module.addCSourceFile(.{ .file = b.path("src/shim.cpp"), .flags = cxx_flags });
    if (features.cli) {
        module.addCSourceFiles(.{ .root = sources.upstream.path("src/cli"), .files = sources.cli, .flags = cxx_flags });
        module.addCSourceFile(.{ .file = b.path("src/cli.cpp"), .flags = cxx_flags });
    }
    add_abi(b, module);
    if (features.sha256_block) {
        module.addCMacro("MBEDTLS_SHA256_PROCESS_ALT", "1");
        module.addCSourceFile(.{ .file = b.path("src/sha256_alt.c"), .flags = tls_flags });
    }
    if (features.p256_multiply)
        module.addCSourceFile(.{ .file = b.path("src/ecp_alt.c"), .flags = tls_flags });
    for ([_][]const []const u8{ sources.crypto, sources.dtls }) |files| for (files) |file| {
        // A node runs nothing else while it computes EC-JPAKE, so its arithmetic is built for speed.
        const hot = optimize == .small and (std.mem.startsWith(u8, file, "bignum") or std.mem.startsWith(u8, file, "ecp"));
        const flags = if (hot) tls_flags ++ .{"-O2"} else tls_flags;
        const ecp_flags: []const []const u8 = if (features.p256_multiply and std.mem.eql(u8, file, "ecp.c"))
            &.{ "-include", b.root.joinString(b.allocator, "include/ecp-microzig-renames.h") catch @panic("out of memory") }
        else
            &.{};
        module.addCSourceFile(.{
            .file = sources.tls.path("library").path(b, file),
            .flags = std.mem.concat(b.allocator, []const u8, &.{ flags, ecp_flags }) catch @panic("out of memory"),
        });
    };
}

fn add_abi(b: *std.Build, module: *std.Build.Module) void {
    module.addCSourceFile(.{ .file = b.path("src/abi.c"), .flags = &.{ "-std=c11", "-ffunction-sections", "-fdata-sections" } });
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

// Both upstream lists are literal, one source per line. Fail on a change in
// their syntax so a dependency upgrade cannot silently omit sources.
fn source_list(b: *std.Build, dep: *std.Build.Dependency, path: []const u8, name: []const u8, suffix: []const u8) []const []const u8 {
    const source_path = dep.builder.root.joinString(b.graph.arena, path) catch @panic("out of memory");
    const contents = std.Io.Dir.cwd().readFileAlloc(b.graph.io, source_path, b.graph.arena, .limited(64 * 1024)) catch |err|
        std.debug.panic("reading {s}: {t}", .{ path, err });
    const start = b.fmt("set({s}", .{name});
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), start)) break;
    } else std.debug.panic("missing {s} in {s}", .{ name, path });

    var files: std.ArrayList([]const u8) = .empty;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, ")") and files.items.len != 0) return files.items;
        if (!std.mem.endsWith(u8, line, suffix) or std.mem.findAny(u8, line, " \t${}") != null)
            std.debug.panic("unexpected entry in {s}: {s}", .{ name, line });
        files.append(b.graph.arena, line) catch @panic("out of memory");
    }
    std.debug.panic("unterminated {s} in {s}", .{ name, path });
}
