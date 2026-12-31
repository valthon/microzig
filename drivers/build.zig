const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const asserts = b.option(bool, "asserts", "Enable panic on driver assertion") orelse false;

    const kv_store_effort = b.option(usize, "kv-store-effort", "How many times as many random runs of the key-value store tests") orelse 1;

    const options = b.addOptions();
    options.addOption(bool, "asserts", asserts);

    const drivers_mod = b.addModule("drivers", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{
            .name = "link",
            .module = b.dependency("link", .{}).module("link"),
        }},
    });

    drivers_mod.addOptions("config", options);

    const test_suite = b.addTest(.{
        .root_module = drivers_mod,
        .use_llvm = true,
    });

    const run_tests = b.addRunArtifact(test_suite);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    const kv_store_mod = b.createModule(.{ .root_source_file = b.path("src/kv_store.zig"), .target = target, .optimize = .safe });
    const kv_store_options = b.addOptions();
    kv_store_options.addOption(usize, "effort", kv_store_effort);
    const kv_store_test = b.addTest(.{
        .name = "kv-store",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kv_store_test.zig"),
            .target = target,
            // The runs are many.
            .optimize = .safe,
            .imports = &.{.{ .name = "kv_store", .module = kv_store_mod }},
        }),
        .use_llvm = true,
    });
    kv_store_test.root_module.addOptions("options", kv_store_options);
    test_step.dependOn(&b.addRunArtifact(kv_store_test).step);

    const observation_runners = b.addWriteFiles();
    for ([_][]const u8{ "none", "writes", "echo_peer" }) |mode| {
        const observation_options = b.addOptions();
        observation_options.addOption([]const u8, "mode", mode);
        // Zig test code sees the test runner as @import("root").
        const runner = observation_runners.add(b.fmt("ble-observation-{s}.zig", .{mode}), b.fmt(
            \\const builtin = @import("builtin");
            \\pub const ble_observation = .{s};
            \\pub fn main() !void {{
            \\    for (builtin.test_functions) |t| t.func() catch |err| switch (err) {{
            \\        error.SkipZigTest => {{}},
            \\        else => return err,
            \\    }};
            \\}}
        , .{mode}));
        const observation_test = b.addTest(.{
            .name = b.fmt("ble-observation-{s}", .{mode}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/ble_observation_test.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = &.{"BLE observations"},
            .test_runner = .{ .path = runner, .mode = .simple },
            .use_llvm = true,
        });
        observation_test.root_module.addOptions("observation_options", observation_options);
        test_step.dependOn(&b.addRunArtifact(observation_test).step);
    }
}
