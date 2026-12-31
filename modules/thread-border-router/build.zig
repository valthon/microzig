const std = @import("std");

pub fn build(b: *std.Build) void {
    const router = b.addModule("thread_border_router", .{ .root_source_file = b.path("src/root.zig") });
    if (!b.isRoot()) return;

    const target = b.graph.host;
    const optimize = b.standardOptimizeOption(.{});

    const heap_kib = b.option(u8, "service_heap_kib", "OpenThread services heap in KiB") orelse 48;
    const registration = b.option(bool, "multicast_registration", "Register local groups in the host fixture") orelse true;
    const host_headers = b.addWriteFiles();
    const host_include = host_headers.addCopyDirectory(b.path("test/include"), "include", .{});
    _ = host_headers.addCopyFile(b.path("include/thread_border_router_hooks.h"), "include/thread_border_router_hooks.h");
    router.addImport("lwip", add_lwip(b, target, optimize, host_include, 1, true));
    track_dhcp_dns(b, router.import_table.get("lwip").?);
    router.addImport("dhcp", b.createModule(.{ .root_source_file = b.path("../../examples/espressif/esp/src/thread_router_dhcp.zig") }));
    const thread = host_thread(b, router, target, optimize, heap_kib, true, true, registration);
    router.resolved_target = target;
    router.optimize = optimize;
    const filters = b.option([]const []const u8, "test-filter", "Run matching host tests") orelse &.{};
    const tests = b.addTest(.{ .root_module = router, .filters = filters });
    const test_step = b.step("test", "Run host routing tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    for ([_]u8{ 2, 3, 4, 5 }, [_][]const u8{
        "include LWIP_HOOK_FILENAME from lwipopts.h and include thread_border_router_hooks.h in that hook header",
        "Thread border routing requires multiple lwIP netifs and the options in its README",
        "MEMP_NUM_ND6_QUEUE packets of 1280 bytes may take half of PBUF_POOL_SIZE at most",
        "lwIP service options must match the Thread border router README",
    }) |profile, diagnostic| {
        const invalid = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "lwip", .module = add_lwip(b, target, optimize, host_include, profile, true) },
                .{ .name = "openthread", .module = thread.ot },
                .{ .name = "microzig", .module = thread.microzig },
                .{ .name = "test_options", .module = router.import_table.get("test_options").? },
                .{ .name = "sim", .module = router.import_table.get("sim").? },
            },
        }) });
        invalid.expect_errors = .{ .contains = diagnostic };
        test_step.dependOn(&invalid.step);
    }

    // A normal multiple-instance application supplies no sampler symbol. The smallest heap that
    // the openthread module accepts still lets a device register.
    const plain = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const plain_lwip = add_lwip(b, target, optimize, host_include, 1, false);
    track_dhcp_dns(b, plain_lwip);
    plain.addImport("lwip", plain_lwip);
    plain.addImport("dhcp", router.import_table.get("dhcp").?);
    _ = host_thread(b, plain, target, optimize, 28, false, false, true);
    const plain_test = b.addTest(.{ .root_module = plain, .filters = &.{ "LAN address removal", "SRP serializes another update", "scripted LAN routes IPv6" } });
    test_step.dependOn(&b.addRunArtifact(plain_test).step);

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
        const fixture_thread = add_thread(b, rv32, .small, enabled, false, heap_kib, false, enabled, true);
        const lwip = add_lwip(b, rv32, .small, include_dir, @intFromBool(enabled), enabled);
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

fn host_thread(b: *std.Build, router: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, heap_kib: u8, sample: bool, forwarding: bool, registration: bool) Thread {
    const options = b.addOptions();
    options.addOption(bool, "sample_heap", sample);
    options.addOption(bool, "registration", registration);
    options.addOption(bool, "full_heap", if (sample) b.option(bool, "full-heap", "Exercise all 97 heap levels and 300 sequences") orelse false else false);
    router.addOptions("test_options", options);
    const thread = add_thread(b, target, optimize, true, true, heap_kib, sample, forwarding, registration);
    router.addImport("openthread", thread.ot);
    thread.ot.addCMacro("MICROZIG_NAT64_TEST", "1");
    thread.ot.addCSourceFile(.{ .file = b.path("test/netdata.c") });
    router.addImport("microzig", thread.microzig);
    router.addImport("sim", b.createModule(.{
        .root_source_file = thread.dependency.path("test/sim.zig"),
        .imports = &.{.{ .name = "microzig", .module = thread.microzig }},
    }));
    return thread;
}

const Thread = struct {
    ot: *std.Build.Module,
    microzig: *std.Build.Module,
    dependency: *std.Build.Dependency,
};

fn add_thread(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, border_router: bool, multiple: bool, heap_kib: u8, sample_heap: bool, forwarding: bool, registration: bool) Thread {
    const dep = b.dependency("openthread", .{
        .target = target,
        .optimize = optimize,
        .border_router = border_router,
        .border_router_services = border_router,
        .multicast_forwarding = forwarding,
        .multicast_registration = registration,
        .service_heap_kib = @as(u8, if (border_router) heap_kib else 0),
        .multiple_instances = multiple,
        .sample_heap = sample_heap,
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

fn add_lwip(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, include_dir: std.Build.LazyPath, hooks: u8, forwarding: bool) *std.Build.Module {
    const lwip = b.dependency("lwip", .{
        .target = target,
        .optimize = optimize,
        .include_dir = include_dir,
        .c_macros = &[_][]const u8{
            b.fmt("MEM_ALIGNMENT={d}", .{@max(4, target.result.ptrBitWidth() / 8)}),
            b.fmt("IPV6_FRAG_COPYHEADER={d}", .{@intFromBool(target.result.ptrBitWidth() > 32)}),
            b.fmt("ENABLE_THREAD_HOOKS={d}", .{hooks}),
            b.fmt("FIXTURE_FORWARDING={d}", .{@intFromBool(forwarding)}),
        },
    }).module("lwip");
    lwip.addIncludePath(b.path("include"));
    return lwip;
}

pub fn track_dhcp_dns(b: *std.Build, lwip: *std.Build.Module) void {
    const override = "-Ddns_setserver=microzig_router_dhcp_dns";
    // The same dependency can be shared by both C6 boards.
    for (lwip.link_objects.items) |object| {
        if (object == .c_source_file) {
            for (object.c_source_file.flags) |flag| if (std.mem.eql(u8, flag, override)) return;
        }
    }
    // Rename just the calls made by lwIP's DHCP client. Application calls
    // still address the normal lwIP API and retain their provenance.
    for (lwip.link_objects.items) |object| {
        if (object != .c_source_files) continue;
        const group = object.c_source_files;
        for (group.files, 0..) |file, index| {
            if (!std.mem.eql(u8, file, "core/ipv4/dhcp.c")) continue;
            group.files = std.mem.concat(b.allocator, []const u8, &.{ group.files[0..index], group.files[index + 1 ..] }) catch @panic("out of memory");
            // dns_setserver is never called for an omitted option. Withdraw the
            // previous contribution on accepted ACKs and on lease loss.
            const source = group.root.path(b, file).dependency;
            const path = source.dependency.builder.root.joinString(b.graph.arena, source.sub_path) catch @panic("out of memory");
            var text = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.graph.arena, .limited(128 * 1024)) catch @panic("reading lwIP DHCP client");
            for ([_][]const u8{
                "  /* clear options we might not get from the ACK */",
                "  ip_addr_copy(server_ip_addr, dhcp->server_ip_addr);",
                "  dhcp_set_state(dhcp, DHCP_STATE_BACKING_OFF);\n  /* remove IP address",
                "  memset(dhcp, 0, sizeof(struct dhcp));\n  /* dhcp_set_state",
            }) |marker| {
                if (std.mem.count(u8, text, marker) != 1) @panic("lwIP DHCP lease transition changed");
                const pos = std.mem.indexOf(u8, text, marker).?;
                text = b.fmt("{s}  microzig_router_dhcp_reset(netif);\n{s}", .{ text[0..pos], text[pos..] });
            }
            const declarations = "struct netif;\nextern void microzig_router_dhcp_reset(struct netif *);\n";
            lwip.addCSourceFile(.{
                .file = b.addWriteFiles().add("dhcp.c", b.fmt("{s}{s}", .{ declarations, text })),
                .flags = std.mem.concat(b.allocator, []const u8, &.{ group.flags, &.{override} }) catch @panic("out of memory"),
                .language = group.language,
            });
            return;
        }
    }
    @panic("lwIP DHCP source is missing");
}
