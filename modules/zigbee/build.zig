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
        module.addCSourceFiles(.{ .files = &.{ "src/abi.c", "src/platform.c", "src/crypto_core_test.c" }, .flags = &.{"-ffreestanding"} });
    }
    if (!b.isRoot()) return;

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
    const test_step = b.step("test", "Run Zigbee platform and portable host tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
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
}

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
