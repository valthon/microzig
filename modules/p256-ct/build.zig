const std = @import("std");

/// The targets Gate G1 checks (docs/design/esp-ecc-blinding.md, Shared code): the ESP RV32IMAC
/// target, the nRF52 Cortex-M4 and the EFR32MG24 Cortex-M33.
pub const G1_Target = enum { rv32, m4, m33 };

pub const G1_Options = struct {
    target: G1_Target,
    /// A root at the image's optimize mode made of the core's callers. It imports p256-ct as
    /// `p256_ct` and each of `modules` by its name.
    root: std.Build.LazyPath,
    /// Modules of the callers' own source, at the image's mode; each imports `p256_ct`.
    modules: []const struct { name: []const u8, file: std.Build.LazyPath } = &.{},
    /// The entry points the root reaches, comma-separated; each must be in the object as its
    /// own function. Null for all five.
    entries: ?[]const u8 = null,
    /// `function=entry` pairs: each function of the root must call that entry point.
    callers: []const u8,
    /// The driver's scrub function, when the root reaches it.
    scrub: ?[]const u8 = null,
    /// Run the positive controls too (p256-ct's own tests).
    controls: bool = false,
};

/// A step running Gate G1 for one target over `options.root`; `own` is this package's builder
/// (`dependency.builder`), whose core it checks. Needs python3 and an llvm-objdump of a tested
/// LLVM version (`TESTED_LLVM` in gate/g1.py; $LLVM_OBJDUMP names it).
pub fn add_g1(b: *std.Build, own: *std.Build, options: G1_Options) *std.Build.Step {
    const run = b.addSystemCommand(&.{ "python3", "-B" });
    run.setName(b.fmt("G1 {t}", .{options.target}));
    run.addFileArg(own.path("gate/g1.py"));
    run.addArgs(&.{ "--zig", b.graph.zig_exe, "--target", @tagName(options.target) });
    run.addArg("--module");
    run.addDirectoryArg(own.path("src"));
    // The module as `build` below declares it, which images import: G1 builds that root with
    // those options, and fails on an option it has no flag for.
    const module = own.modules.get("p256_ct") orelse @panic("p256-ct: no p256_ct module");
    run.addArg("--module-root");
    run.addFileArg(module.root_source_file orelse @panic("p256-ct: the module has no root"));
    inline for (@typeInfo(std.Build.Module.CreateOptions).@"struct".field_names) |name| {
        if (comptime !std.mem.eql(u8, name, "root_source_file") and
            !std.mem.eql(u8, name, "imports") and !std.mem.eql(u8, name, "target") and
            !std.mem.eql(u8, name, "optimize"))
        {
            if (module_option(b, @field(module, name))) |value|
                run.addArgs(&.{ "--module-option", b.fmt("{s}={s}", .{ name, value }) });
        }
    }
    run.addArg("--root");
    run.addFileArg(options.root);
    for (options.modules) |m| run.addPrefixedFileArg(b.fmt("--dep={s}=", .{m.name}), m.file);
    run.addArgs(&.{ "--callers", options.callers });
    if (options.entries) |e| run.addArgs(&.{ "--entries", e });
    if (options.scrub) |s| run.addArgs(&.{ "--scrub", s });
    if (options.controls) {
        run.addArg("--controls");
        run.addDirectoryArg(own.path("gate/controls"));
    }
    // The builds inside the gate share the build's caches.
    run.addPrefixedDirectoryArg("--cache-dir=", .cache_root);
    run.addPrefixedDirectoryArg("--global-cache-dir=", .{ .relative = .{ .base = .global_cache } });
    run.addArg("--out");
    _ = run.addOutputDirectoryArg("g1");
    // The gate reads the module's whole source directory and the callers' imports, which a
    // file list here would not track: it runs every time.
    run.has_side_effects = true;
    return &run.step;
}

/// A module option as `--module-option` passes it, or null when the module leaves it at its
/// default (null, `.default`, 0).
fn module_option(b: *std.Build, value: anytype) ?[]const u8 {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .optional => if (value) |v| module_option(b, v) else null,
        .bool => if (value) "true" else "false",
        .@"enum" => if (@hasField(T, "default") and value == .default) null else @tagName(value),
        .int => if (value == 0) null else b.fmt("{d}", .{value}),
        else => @compileError("p256-ct: add_g1 has no form for a module option of type " ++ @typeName(T)),
    };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Images import the module at ReleaseFast (their dependency on this package passes it):
    // G1 holds for that build, not for the image's own mode. Without frame pointers: with them,
    // the scrub's frame on RV32 holds a slot between the saved registers and its buffer that the
    // scrub does not write. `add_g1` passes this declaration's root and options to the gate,
    // which builds the module with them, and fails when `omit_frame_pointer` is left out (the
    // module would inherit the image's setting) or an option has no flag in the gate.
    const optimize = b.standardOptimizeOption(.{});
    _ = b.addModule("p256_ct", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .omit_frame_pointer = true,
    });

    const test_step = b.step("test", "Run the host tests in every optimize mode and Gate G1 on every target");
    for ([_]std.lang.Optimize{ .debug, .safe, .fast, .small }) |mode| {
        const tests = b.addTest(.{
            .name = b.fmt("p256-ct-{t}", .{mode}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/root.zig"),
                .target = b.graph.host,
                .optimize = mode,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    const g1_step = b.step("g1", "Run Gate G1 alone, with its positive controls, on every target");
    for (std.enums.values(G1_Target)) |t| {
        const step = add_g1(b, b, .{
            .target = t,
            .root = b.path("gate/callers.zig"),
            .callers = "blinded.draw=blind_prepare,g1_multiply_blinded=scalar_check,g1_multiply_direct=scalar_check," ++
                "g1_multiply_direct_one=scalar_check,g1_multiply_direct_one=copy_if_one," ++
                "g1_peer_check=on_curve,g1_peer_check=scalar_check,g1_equal=equal32",
            .scrub = "scrub_stack",
            .controls = true,
        });
        g1_step.dependOn(step);
        test_step.dependOn(step);
        // The scrubbed checks of secrets, from their own root: the scrub's depth under each, and
        // the controls' object above left as the core's own callers make it.
        const scrubbed = add_g1(b, b, .{
            .target = t,
            .root = b.path("gate/scrubbed.zig"),
            .entries = "on_curve,equal32",
            .callers = "g1_secret_point=on_curve,g1_secret_equal=equal32," ++
                "blinded.on_curve_scrubbed=on_curve,blinded.equal32_scrubbed=equal32",
            .scrub = "scrub_stack",
        });
        g1_step.dependOn(scrubbed);
        test_step.dependOn(scrubbed);
    }
}
