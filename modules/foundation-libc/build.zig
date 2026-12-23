const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const single_threaded = b.option(bool, "single_threaded", "Create a single-threaded libc implementation (default: false)") orelse false;
    const printf = b.option(bool, "printf", "Define snprintf and vsnprintf (default: true)") orelse true;
    const newlib_compat = b.option(bool, "newlib_compat", "Build the separate newlib compatibility library") orelse false;

    const translate_c = b.addTranslateC(.{
        .root_source_file = b.path("include/foundation/libc.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    translate_c.addIncludePath(b.path("include"));

    const libc = b.addLibrary(.{
        .name = "foundation",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .root_source_file = b.path("src/libc.zig"),
            .single_threaded = single_threaded,
            .imports = &.{
                .{ .name = "h", .module = translate_c.createModule() },
            },
        }),
    });

    if (printf) libc.root_module.addCSourceFile(.{ .file = b.path("src/printf.c"), .flags = &.{"-ffreestanding"} });
    libc.root_module.addIncludePath(b.path("include"));
    for (header_files) |header_name|
        libc.installHeader(
            b.path(b.fmt("include/{s}", .{header_name})),
            header_name,
        );

    libc.installHeadersDirectory(b.path("include/foundation"), "foundation", .{});

    b.installArtifact(libc);
    if (newlib_compat) {
        const compat = b.addLibrary(.{
            .name = "foundation-newlib",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/modules/newlib.zig"),
                .target = target,
                .optimize = optimize,
                .single_threaded = single_threaded,
            }),
        });
        compat.installHeader(b.path("include/newlib.h"), "foundation/newlib.h");
        b.installArtifact(compat);
    }
    if (!b.isRoot()) return;

    const test_module = b.createModule(.{
        .target = b.graph.host,
        .optimize = .safe,
        .link_libc = true,
    });
    test_module.addCSourceFile(.{ .file = b.path("src/printf_test.c") });
    test_module.addCSourceFile(.{
        .file = b.path("src/printf.c"),
        .flags = &.{ "-Dsnprintf=foundation_snprintf", "-Dvsnprintf=foundation_vsnprintf" },
    });
    const tests = b.addExecutable(.{ .name = "foundation-printf-test", .root_module = test_module });
    const test_step = b.step("test", "Run host tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    for ([_][]const u8{ "string", "newlib", "math" }) |name| {
        const zig_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/modules/{s}.zig", .{name})),
            .target = b.graph.host,
            .optimize = .safe,
        }) });
        test_step.dependOn(&b.addRunArtifact(zig_tests).step);
    }
}

const header_files = [_][]const u8{
    "assert.h",
    "ctype.h",
    "errno.h",
    "inttypes.h",
    "math.h",
    "setjmp.h",
    "stdio.h",
    "stdlib.h",
    "string.h",
    "tgmath.h",
    "time.h",
    "uchar.h",
    "foundation/libc.h",
};
