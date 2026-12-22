const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const normal = b.option(bool, "normal_sqrt", "Use ordinary square root") orelse normal_sqrt(target.result);
    const upstream = b.dependencyLazy("upstream", .{}) catch return;
    const module = b.addModule("fusion", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    configure(b, module, upstream, target, optimize, normal);
    if (!b.isRoot()) return;
    const tested = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    configure(b, tested, upstream, target, optimize, b.option(bool, "test_normal_sqrt", "Test square root override") orelse normal);
    tested.addAnonymousImport("sensor_data", .{ .root_source_file = upstream.path("Examples/Python/sensor_data.csv") });
    const replay_module = b.createModule(.{ .root_source_file = b.path("tools/replay.zig"), .target = target, .optimize = optimize });
    replay_module.addImport("fusion", tested);
    replay_module.addImport("drivers", tested.import_table.get("drivers").?);
    const replay = b.addExecutable(.{ .name = "replay", .root_module = replay_module, .use_llvm = true });
    const run = b.addRunArtifact(replay);
    if (b.option([]const u8, "capture", "CSV capture path")) |capture| run.addArg(capture);
    b.step("replay", "Replay capture (quaternion component tolerance 0.00001)").dependOn(&run.step);
    const replay_tests = b.addTest(.{ .root_module = replay_module, .use_llvm = true });
    const test_step = b.step("test", "Run tests (on -Dtarget; native by default)");
    test_step.dependOn(&b.addRunArtifact(replay_tests).step);
    const tests = b.addTest(.{ .root_module = tested, .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
fn normal_sqrt(target: std.Target) bool {
    if (target.abi.float() != .hard) return false;
    return switch (target.cpu.arch) {
        .arm, .thumb => std.Target.arm.featureSetHas(target.cpu.features, .vfp4d16sp),
        .riscv32, .riscv64 => std.Target.riscv.featureSetHas(target.cpu.features, .f),
        else => false,
    };
}
fn configure(b: *std.Build, module: *std.Build.Module, upstream: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, normal: bool) void {
    const options = b.addOptions();
    options.addOption(bool, "normal_sqrt", normal);
    module.addOptions("options", options);
    const headers = b.addTranslateC(.{ .link_libc = target.result.os.tag != .freestanding, .root_source_file = b.path("src/shim.h"), .target = target, .optimize = optimize });
    headers.addIncludePath(upstream.path("Fusion"));
    module.addIncludePath(upstream.path("Fusion"));
    if (normal) {
        headers.defineCMacro("FUSION_USE_NORMAL_SQRT", "1");
        module.addCMacro("FUSION_USE_NORMAL_SQRT", "1");
    }
    module.addImport("translated", headers.createModule());
    module.addCSourceFiles(.{ .root = upstream.path("Fusion"), .files = &.{ "FusionAhrs.c", "FusionBias.c", "FusionCompass.c", "FusionConvention.c", "FusionRemap.c" }, .flags = &.{ "-std=c99", "-ffp-contract=off" } });
    module.addCSourceFile(.{ .file = b.path("src/shim.c"), .flags = &.{ "-std=c99", "-ffp-contract=off" } });
    module.addImport("drivers", b.dependency("drivers", .{ .target = target, .optimize = optimize }).module("drivers"));
    if (target.result.os.tag == .freestanding) {
        const libc = b.dependency("foundationlibc", .{ .target = target, .optimize = optimize, .single_threaded = true }).artifact("foundation");
        module.linkLibrary(libc);
        headers.addIncludePath(libc.getEmittedIncludeTree());
    } else module.link_libc = true;
}
