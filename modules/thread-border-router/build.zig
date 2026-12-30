const std = @import("std");

pub fn build(b: *std.Build) void {
    const router = b.addModule("thread_border_router", .{ .root_source_file = b.path("src/root.zig") });
    if (!b.isRoot()) return;

    const target = b.graph.host;
    const optimize = b.standardOptimizeOption(.{});

    const thread = add_thread(b, target, optimize, true, true);
    router.addImport("openthread", thread.ot);
    thread.ot.addCSourceFile(.{ .file = b.path("test/netdata.c") });
    const host_headers = b.addWriteFiles();
    const host_include = host_headers.addCopyDirectory(b.path("test/include"), "include", .{});
    _ = host_headers.addCopyFile(b.path("include/thread_border_router_hooks.h"), "include/thread_border_router_hooks.h");
    router.addImport("lwip", add_lwip(b, target, optimize, host_include, 1));
    router.addImport("microzig", thread.microzig);
    router.addImport("sim", b.createModule(.{
        .root_source_file = thread.dependency.path("test/sim.zig"),
        .imports = &.{.{ .name = "microzig", .module = thread.microzig }},
    }));
    router.resolved_target = target;
    router.optimize = optimize;
    const tests = b.addTest(.{ .root_module = router });
    const test_step = b.step("test", "Run host routing tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    for ([_]u8{ 2, 3, 4 }, [_][]const u8{
        "include LWIP_HOOK_FILENAME from lwipopts.h and include thread_border_router_hooks.h in that hook header",
        "Thread border routing requires multiple lwIP netifs and the options in its README",
        "MEMP_NUM_ND6_QUEUE packets of 1280 bytes may take half of PBUF_POOL_SIZE at most",
    }) |profile, diagnostic| {
        const invalid = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "lwip", .module = add_lwip(b, target, optimize, host_include, profile) },
                .{ .name = "openthread", .module = thread.ot },
                .{ .name = "microzig", .module = thread.microzig },
                .{ .name = "sim", .module = router.import_table.get("sim").? },
            },
        }) });
        invalid.expect_errors = .{ .contains = diagnostic };
        test_step.dependOn(&invalid.step);
    }

    const measure = b.step("size", "Link comparable RV32 ReleaseSmall node and border router fixtures");
    const rv32 = b.resolveTargetQuery(.{
        .cpu_arch = .riscv32,
        .cpu_features_add = std.Target.riscv.featureSet(&.{ .m, .a, .c }),
        .os_tag = .freestanding,
        .abi = .none,
    });
    const foundation = b.dependency("foundationlibc", .{ .target = rv32, .optimize = .small, .single_threaded = true });
    const headers = b.addWriteFiles();
    const include_dir = headers.addCopyDirectory(b.path("test/include"), "include", .{});
    _ = headers.addCopyFile(b.path("include/thread_border_router_hooks.h"), "include/thread_border_router_hooks.h");
    _ = headers.addCopyDirectory(foundation.path("include"), "include", .{});
    for ([_]bool{ false, true }) |enabled| {
        const fixture_thread = add_thread(b, rv32, .small, enabled, false);
        const lwip = add_lwip(b, rv32, .small, include_dir, @intFromBool(enabled));
        lwip.linkLibrary(foundation.artifact("foundation"));
        const fixture = b.createModule(.{
            .root_source_file = b.path("test/size.zig"),
            .target = rv32,
            .optimize = .small,
            .single_threaded = true,
            .imports = &.{
                .{ .name = "openthread", .module = fixture_thread.ot },
                .{ .name = "microzig", .module = fixture_thread.microzig },
                .{ .name = "lwip", .module = lwip },
            },
        });
        if (enabled) {
            fixture.addImport("router", b.createModule(.{
                .root_source_file = b.path("src/root.zig"),
                .imports = &.{
                    .{ .name = "openthread", .module = fixture_thread.ot },
                    .{ .name = "lwip", .module = lwip },
                },
            }));
        }
        const exe = b.addExecutable(.{ .name = if (enabled) "rv32-border-router" else "rv32-thread-node", .root_module = fixture });
        exe.entry = .{ .symbol_name = "_start" };
        measure.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
}

fn add_thread(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, border_router: bool, multiple: bool) struct {
    ot: *std.Build.Module,
    microzig: *std.Build.Module,
    dependency: *std.Build.Dependency,
} {
    const dep = b.dependency("openthread", .{
        .target = target,
        .optimize = optimize,
        .border_router = border_router,
        .multiple_instances = multiple,
    });
    const ot = dep.module("openthread");
    const microzig = b.createModule(.{
        .root_source_file = dep.path("test/microzig.zig"),
        .imports = &.{.{ .name = "drivers", .module = b.dependency("drivers", .{
            .target = target,
            .optimize = optimize,
        }).module("drivers") }},
    });
    ot.addImport("microzig", microzig);
    return .{ .ot = ot, .microzig = microzig, .dependency = dep };
}

fn add_lwip(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, include_dir: std.Build.LazyPath, hooks: u8) *std.Build.Module {
    const lwip = b.dependency("lwip", .{
        .target = target,
        .optimize = optimize,
        .include_dir = include_dir,
        .c_macros = &[_][]const u8{
            b.fmt("MEM_ALIGNMENT={d}", .{@max(4, target.result.ptrBitWidth() / 8)}),
            b.fmt("IPV6_FRAG_COPYHEADER={d}", .{@intFromBool(target.result.ptrBitWidth() > 32)}),
            b.fmt("ENABLE_THREAD_HOOKS={d}", .{hooks}),
        },
    }).module("lwip");
    lwip.addIncludePath(b.path("include"));
    return lwip;
}
