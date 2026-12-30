const std = @import("std");

pub const Role = enum { ftd, mtd, rcp };

const Features = struct {
    sha256_block: bool = false,
    p256_multiply: bool = false,
    role: Role = .ftd,
    multiple: bool = false,
    sample_heap: bool = false,
    commissioner: bool = false,
    cli: bool = false,
    border_router: bool = false,
    border_router_services: bool = false,
    multicast_forwarding: bool = false,
    multicast_registration: bool = false,
    nat64: bool = false,
    prefix_delegation: bool = false,
    discovery_proxy: bool = false,
    service_heap_kib: u8 = 0,
    max_children: u16 = 10,
    platform_printf: bool = false,
    csl: bool = true,
};

pub fn build(b: *std.Build) void {
    // The module imports the microzig of its image, so images with otherwise equal options need
    // separate instances of this package.
    _ = b.option([]const u8, "image", "Name of the image, to give it its own module");
    const fixture_profile = b.option(u8, "test_profile", "Isolate the modules of each port's host fixture") orelse 0;
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const border_router = b.option(bool, "border_router", "Enable infrastructure IPv6 border routing (FTD only)") orelse false;
    const services = b.option(bool, "border_router_services", "Build against the border router module's service sockets") orelse false;
    const role = b.option(Role, "role", "Thread device role") orelse .ftd;
    const features: Features = .{
        .sha256_block = b.option(bool, "sha256_block", "Use the image's Crypto SHA-256 block hook") orelse false,
        .p256_multiply = b.option(bool, "p256_multiply", "Use the image's Crypto P-256 multiplication hook") orelse false,
        .role = role,
        .sample_heap = b.option(bool, "sample_heap", "Report host heap usage to the measurement harness") orelse false,
        .multiple = b.option(bool, "multiple_instances", "Enable multiple instances on the host") orelse false,
        .commissioner = b.option(bool, "commissioner", "Let the device admit joiners") orelse false,
        .cli = b.option(bool, "cli", "Include OpenThread's command line") orelse false,
        .border_router = border_router,
        .border_router_services = services,
        .multicast_forwarding = b.option(bool, "multicast_forwarding", "Forward multicast as primary backbone router") orelse (border_router and services),
        .multicast_registration = b.option(bool, "multicast_registration", "Register the node's multicast groups with the backbone router (default: on, except in an RCP)") orelse (role != .rcp),
        .nat64 = b.option(bool, "nat64", "Translate IPv4 on the backbone") orelse border_router,
        .prefix_delegation = b.option(bool, "prefix_delegation", "Request a DHCPv6 prefix") orelse border_router,
        .discovery_proxy = b.option(bool, "discovery_proxy", "Proxy DNS-SD discovery to infrastructure mDNS") orelse border_router,
        .service_heap_kib = b.option(u8, "service_heap_kib", "Override the OpenThread services heap size in KiB") orelse 0,
        .max_children = b.option(u16, "max_children", "Children a router can hold (default: 10)") orelse 10,
        .platform_printf = b.option(bool, "platform_printf", "Use the image's snprintf and vsnprintf") orelse false,
        .csl = b.option(bool, "csl", "Coordinated sampled listening, which needs a radio with timed operations (default: on)") orelse true,
    };

    if ((features.nat64 or features.prefix_delegation) and !border_router) @panic("nat64 and prefix_delegation require border_router");
    if (features.border_router and features.role != .ftd) @panic("border_router requires the FTD role");
    if (features.border_router_services and !border_router) @panic("border_router_services requires border_router");
    // Below 28 KiB no device can register: the border router keeps 24 KiB free for recovery and one update.
    if (features.service_heap_kib != 0 and features.service_heap_kib < 28) @panic("service_heap_kib must be at least 28");
    if (features.multicast_registration and features.role == .rcp) @panic("multicast_registration requires the FTD or MTD role");
    if (features.multicast_forwarding and !features.border_router_services) @panic("multicast_forwarding requires border_router_services");
    if (features.service_heap_kib > 63) @panic("service_heap_kib may be at most 63");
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
    // Only the call that publishes a prefix. The nodes keep the configuration of a plain node.
    tests.root_module.addCMacro("OPENTHREAD_CONFIG_BORDER_ROUTER_ENABLE", "1");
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

    const test_step = b.step("test", "Run host tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(radio_tests).step);
    test_step.dependOn(&b.addRunArtifact(sim_tests).step);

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

    if (b.graph.host.result.os.tag == .linux) add_rcp_host_test(b, sources, rcp, host_microzig);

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

    // Firmware gets the C and C++ code as an archive, so that a linker script can place it by name.
    const code = if (freestanding) b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = false,
        // A library's module takes neither of these from the firmware that links it.
        .strip = false,
        .unwind_tables = .none,
    }) else module;
    if (features.border_router_services) {
        // Start checks duplicates before allocating a cache or a callback.
        const headers = b.addWriteFiles();
        _ = headers.addCopyFile(edit_upstream_source(b, sources.upstream, "src/core/net/mdns.hpp", &.{
            before("    typedef otMdnsRequestId        RequestId;", "    bool CanGrow(bool *aFreed = nullptr, bool aReceived = false);"),
            before("    void      HandleCacheTimer(void);",
                \\    template <typename Type> void DropPassive(OwningList<Type> &aList);
                \\    void DropPassive(void);
                \\    bool mWalkingCache = false;
                \\    bool mDropPending = false;
                \\    bool mExpiryPending = false;
                \\    uint16_t mIteratorCount = 0;
            ),
            before("        // Base class for cache entries: `BrowseCache`, `mSrvCache`,", "        friend class Core;"),
        }), "net/mdns.hpp");
        _ = headers.addCopyFile(edit_upstream_source(b, sources.upstream, "src/core/utils/heap.hpp", &.{
            .{ .old = "    size_t GetFreeSize(void) const { return mMemory.mFreeSize; }", .new =
            \\    size_t GetFreeSize(void) const { return mMemory.mFreeSize; }
            \\
            \\    // The largest allocation of a pass: the TXT data of a registration has at most 512 bytes. A
            \\    // received datagram can bring more in one record, up to all of its 1232 bytes.
            \\    static constexpr uint16_t kLargestInPass   = 640;
            \\    static constexpr uint16_t kLargestReceived = 1280;
            \\
            \\    // Whether allocations of aSize bytes in all, none above aLargest, fit into the free blocks as
            \\    // they are. A block turns an allocation down only when it has less than that one's size left,
            \\    // so each may waste up to aLargest. A single block of aSize wastes nothing.
            \\    bool HasRoom(size_t aSize, uint16_t aLargest = kLargestInPass) const
            \\    {
            \\        Heap  &self  = *AsNonConst(this);
            \\        size_t total = 0;
            \\
            \\        for (const Block *block = &self.BlockNext(self.BlockSuper()); block->IsFree(); block = &self.BlockNext(*block))
            \\        {
            \\            if (block->GetSize() >= aSize) return true;
            \\            if (block->GetSize() > aLargest) total += block->GetSize() - aLargest;
            \\        }
            \\        return total >= aSize;
            \\    }
            },
        }), "utils/heap.hpp");
        code.addIncludePath(headers.getDirectory());
    }
    configure_platform(b, module, sources.upstream, target, optimize, features);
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
    code.addCMacro("MBEDTLS_CONFIG_FILE", "\"mbedtls-microzig-config.h\"");
    code.addCMacro("OPENTHREAD_FTD", if (features.role == .ftd) "1" else "0");
    code.addCMacro("OPENTHREAD_MTD", if (features.role == .mtd) "1" else "0");
    code.addCMacro("OPENTHREAD_RADIO", "0");
    code.addCMacro("OPENTHREAD_CONFIG_MULTIPLE_INSTANCE_ENABLE", if (features.multiple) "1" else "0");
    code.addCMacro("OPENTHREAD_CONFIG_MLE_MAX_CHILDREN", b.fmt("{d}", .{features.max_children}));
    code.addCMacro("OPENTHREAD_CONFIG_COMMISSIONER_ENABLE", if (features.commissioner) "1" else "0");
    if (features.commissioner or features.border_router_services) {
        // The commissioner and the Border Agent accept DTLS connections.
        code.addCMacro("MBEDTLS_SSL_SRV_C", "1");
        code.addCMacro("MBEDTLS_SSL_COOKIE_C", "1");
    }
    if (features.border_router_services) {
        code.addCMacro("MICROZIG_OPENTHREAD_BORDER_ROUTER_SERVICES", "1");
        if (features.discovery_proxy) code.addCMacro("OPENTHREAD_CONFIG_DNSSD_DISCOVERY_PROXY_ENABLE", "1");
        if (features.multiple) code.addCMacro("OPENTHREAD_CONFIG_MESSAGE_BUFFER_SIZE", "128");
        const heap_kib = if (features.service_heap_kib == 0) 48 else features.service_heap_kib;
        code.addCMacro("OPENTHREAD_CONFIG_HEAP_INTERNAL_SIZE", b.fmt("{d}", .{@as(u32, heap_kib) * 1024}));
    }
    if (features.cli) code.addCMacro("MICROZIG_OPENTHREAD_CLI", "1");
    code.addCMacro("MICROZIG_OPENTHREAD_CSL", if (features.csl) "1" else "0");
    if (features.border_router) code.addCMacro("MICROZIG_OPENTHREAD_BORDER_ROUTER", "1");
    if (features.multicast_registration) code.addCMacro("OPENTHREAD_CONFIG_MLR_ENABLE", "1");
    if (features.multicast_forwarding) {
        code.addCMacro("OPENTHREAD_CONFIG_BACKBONE_ROUTER_ENABLE", "1");
        code.addCMacro("OPENTHREAD_CONFIG_BACKBONE_ROUTER_MULTICAST_ROUTING_ENABLE", "1");
        code.addCMacro("OPENTHREAD_CONFIG_MAX_MULTICAST_LISTENERS", "75");
        if (features.multiple and features.sample_heap and target.result.os.tag != .freestanding) code.addCMacro("OPENTHREAD_CONFIG_REFERENCE_DEVICE_ENABLE", "1");
    }
    if (features.nat64) {
        code.addCMacro("OPENTHREAD_CONFIG_NAT64_TRANSLATOR_ENABLE", "1");
        code.addCMacro("OPENTHREAD_CONFIG_NAT64_BORDER_ROUTING_ENABLE", "1");
        code.addCMacro("OPENTHREAD_CONFIG_NAT64_PORT_TRANSLATION_ENABLE", "1");
        code.addCMacro("OPENTHREAD_CONFIG_NAT64_MAX_MAPPINGS", "32");
    }
    if (features.prefix_delegation) {
        code.addCMacro("OPENTHREAD_CONFIG_BORDER_ROUTING_DHCP6_PD_ENABLE", "1");
        code.addCMacro("OPENTHREAD_CONFIG_BORDER_ROUTING_DHCP6_PD_CLIENT_ENABLE", "1");
    }
    code.addCMacro("PACKAGE_NAME", "\"OPENTHREAD\"");
    code.addCMacro("PACKAGE_VERSION", "\"2026.12.0\"");

    var core_files = sources.core;
    if (features.nat64) {
        const draw = "        port = Random::NonCrypto::GenerateInClosedRange(kMinTranslationPort, kMaxTranslationPort);";
        core_files = edit_core_source(b, code, sources.upstream, core_files, "net/nat64_translator.cpp", &.{
            .{ .old = "#include \"nat64_translator.hpp\"", .new =
            \\#include "net/nat64_translator.hpp"
            \\#ifdef MICROZIG_NAT64_TEST
            \\extern "C" uint16_t thread_fixture_nat64_draw(uint16_t);
            \\#endif
            },
            .{ .old = draw, .new = draw ++ "\n" ++
                \\        static_assert(kMinTranslationPort == 49152 && kMaxTranslationPort == 65535, "NAT64 port ownership changed");
                \\#ifdef MICROZIG_NAT64_TEST
                \\        port = thread_fixture_nat64_draw(port);
                \\#endif
            },
            // Flipping parity within a pair keeps the full draw range and cannot wrap 65535 to port zero.
            .{ .old = "            port++;", .new = "            port ^= 1;" },
        });
    }
    if (features.border_router) {
        // Removing a border router uses empty exclusion data (null start and end).
        // Find advances the pointer before checking the end of the range.
        core_files = edit_core_source(b, code, sources.upstream, core_files, "thread/network_data_tlvs.cpp", &.{
            .{ .old = "#include \"network_data_tlvs.hpp\"", .new = "#include \"thread/network_data_tlvs.hpp\"" },
            before("    const NetworkDataTlv *tlv = NetworkDataTlv::Find(mStart, mEnd, aType);", "    if (mStart == mEnd) return nullptr;"),
            before("    const NetworkDataTlv *tlv = NetworkDataTlv::Find(mStart, mEnd, aType, aStable);", "    if (mStart == mEnd) return nullptr;"),
        });
    }
    if (features.multicast_forwarding) {
        // BindToNetif cannot identify TMF yet. Scope its reservation to this synchronous open.
        core_files = edit_core_source(b, code, sources.upstream, core_files, "backbone_router/backbone_tmf.cpp", &.{
            .{ .old = "#include \"backbone_tmf.hpp\"", .new = "#include \"backbone_router/backbone_tmf.hpp\"\nextern \"C\" void microzig_tmf_starting(bool);" },
            .{ .old = "    SuccessOrExit(error = Coap::Start(kBackboneUdpPort, Ip6::kNetifBackbone));", .new = "    microzig_tmf_starting(true);\n    error = Coap::Start(kBackboneUdpPort, Ip6::kNetifBackbone);\n    microzig_tmf_starting(false);\n    SuccessOrExit(error);" },
        });
    }
    if (features.border_router_services) {
        // After a bind to ThreadInternal, the core skips platform close.
        core_files = edit_core_source(b, code, sources.upstream, core_files, "api/udp_api.cpp", &.{.{
            .old = "    AsCoreType(aSocket).SetNetifId(MapEnum(aNetif));",
            .new = "    if (aNetif == OT_NETIF_THREAD_INTERNAL)\n" ++
                "    {\n" ++
                "        otPlatUdpClose(aSocket);\n" ++
                "    }\n" ++
                "    AsCoreType(aSocket).SetNetifId(MapEnum(aNetif));",
        }});
        // Apply the native socket's interface check without building the
        // Backbone Router feature, which also enables multicast routing.
        core_files = edit_core_source(b, code, sources.upstream, core_files, "net/udp6.cpp", &.{ .{
            .old = "exit:\n    return error;\n}\n\nError Udp::Connect(",
            .new = "exit:\n    if (error != kErrorNone)\n    {\n" ++
                "        aSocket.mSockName = {};\n        IgnoreError(Plat::Close(aSocket));\n    }\n" ++
                "    return error;\n}\n\nError Udp::Connect(",
        }, .{
            .old = "            aSocket.mSockName.mPort = GetEphemeralPort();",
            .new = "            aSocket.mSockName.mPort = GetEphemeralPort();\n" ++
                "            if (first == 0) first = aSocket.mSockName.mPort;\n" ++
                "            else if (first == aSocket.mSockName.mPort) break;",
        }, .{
            .old = "    if (!aSocket.IsBound())\n    {\n        do",
            .new = "    if (!aSocket.IsBound())\n    {\n        uint16_t first = 0;\n        do",
        }, .{
            .old = "        } while (error != kErrorNone);",
            .new = "        } while (error == kErrorAlready);",
        }, .{
            .old = "#include \"udp6.hpp\"",
            .new = "#include \"net/udp6.hpp\"",
        }, .{
            .old = "#if OPENTHREAD_FTD && OPENTHREAD_CONFIG_BACKBONE_ROUTER_ENABLE\n    if (aMessageInfo.IsHostInterface())",
            .new = "    if (aMessageInfo.IsHostInterface())",
        }, .{
            .old = "VerifyOrExit(IsBackbone() || (GetNetifId() == kNetifUnspecified));",
            .new = "VerifyOrExit(GetNetifId() == kNetifBackbone || GetNetifId() == kNetifUnspecified);",
        }, .{
            .old = "VerifyOrExit(!IsBackbone());\n    }\n#endif",
            .new = "VerifyOrExit(GetNetifId() != kNetifBackbone);\n    }",
        } });
        // A backbone restart must still solicit routers with an empty heap.
        // The only optional field is the padded link-layer address.
        core_files = edit_core_source(b, code, sources.upstream, core_files, "border_router/rx_ra_tracker.cpp", &.{
            .{ .old = "#include \"rx_ra_tracker.hpp\"", .new = "#include \"border_router/rx_ra_tracker.hpp\"" },
            .{ .old = "#endif // OPENTHREAD_CONFIG_BORDER_ROUTING_ENABLE", .new = "#endif\n" ++ comptime std.mem.cutPrefix(u8, @embedFile("src/rx_ra_tracker.cpp"), "#include \"border_router/rx_ra_tracker.cpp\"\n").? },
            .{ .old = "    TxMessage                 rsMsg;\n    InfraIf::LinkLayerAddress linkAddr;\n    InfraIf::Icmp6Packet      packet;\n    Error                     error;\n\n    SuccessOrExit(error = rsMsg.Append(rsHdr));\n\n    if (Get<InfraIf>().GetLinkLayerAddress(linkAddr) == kErrorNone)\n    {\n        SuccessOrExit(error = rsMsg.AppendLinkLayerOption(linkAddr, Option::kSourceLinkLayerAddr));\n    }\n\n    rsMsg.GetAsPacket(packet);", .new =
            \\    InfraIf::LinkLayerAddress linkAddr;
            \\    InfraIf::Icmp6Packet packet;
            \\    Error error;
            \\    uint8_t bytes[sizeof(rsHdr) + sizeof(Option) + sizeof(linkAddr.mAddress) + 7] = {};
            \\    uint16_t length = sizeof(rsHdr);
            \\    memcpy(bytes, &rsHdr, length);
            \\    if (Get<InfraIf>().GetLinkLayerAddress(linkAddr) == kErrorNone)
            \\    {
            \\        Option option;
            \\        option.SetType(Option::kSourceLinkLayerAddr);
            \\        option.SetSize(sizeof(option) + linkAddr.mLength);
            \\        VerifyOrExit(length + option.GetSize() <= sizeof(bytes), error = kErrorNoBufs);
            \\        memcpy(bytes + length, &option, sizeof(option));
            \\        memcpy(bytes + length + sizeof(option), linkAddr.mAddress, linkAddr.mLength);
            \\        length += option.GetSize();
            \\    }
            \\    packet.Init(bytes, length);
            },
        });
        // Link-local DNS servers configured on the router belong to the LAN.
        core_files = edit_core_source(b, code, sources.upstream, core_files, "net/dns_client.cpp", &.{ .{
            .old = "#include \"dns_client.hpp\"",
            .new = "#include \"net/dns_client.hpp\"",
        }, .{
            .old = "        messageInfo.SetPeerPort(aInfo.mConfig.GetServerSockAddr().GetPort());",
            .new = "        messageInfo.SetPeerPort(aInfo.mConfig.GetServerSockAddr().GetPort());\n" ++
                "        messageInfo.SetIsHostInterface(messageInfo.GetPeerAddr().IsLinkLocalUnicast());",
        } });
        core_files = edit_core_source(b, code, sources.upstream, core_files, "meshcop/border_agent_ephemeral_key.cpp", &.{
            .{ .old = "#include \"border_agent_ephemeral_key.hpp\"", .new =
            \\#include "meshcop/border_agent_ephemeral_key.hpp"
            \\extern "C" bool microzig_room(bool);
            \\extern "C" void microzig_retry_registration(otInstance *, unsigned, bool (*)(otInstance *));
            },
            .{ .old = "    RegisterOrUnregisterService(shouldRegister);", .new =
            \\    if (shouldRegister && !microzig_room(true))
            \\    {
            \\        microzig_retry_registration(&GetInstance(), 0, [](otInstance *instance) {
            \\            AsCoreType(instance).Get<Manager>().HandleDnssdPlatformStateChange();
            \\            return false;
            \\        });
            \\        return;
            \\    }
            \\    RegisterOrUnregisterService(shouldRegister);
            },
        });
        // DNS-SD readiness calls Manager::RegisterService, but the active
        // ephemeral key otherwise publishes only on a key state transition.
        core_files = edit_core_source(b, code, sources.upstream, core_files, "meshcop/border_agent.cpp", &.{
            .{
                .old = "#include \"border_agent.hpp\"",
                .new = "#include \"meshcop/border_agent.hpp\"\nextern \"C\" bool microzig_room(bool);\nextern \"C\" void microzig_service_no_buffer(otInstance *);\nextern \"C\" void microzig_retry_registration(otInstance *, unsigned, bool (*)(otInstance *));",
            },
            .{ .old = "    Get<TxtData>().PrepareWithVendorData(txtData);", .new =
            \\    // TXT preparation asserts on allocation failure. Leave it until
            \\    // the router reserve is available, even during rename.
            \\    if (!microzig_room(true))
            \\    {
            \\        microzig_service_no_buffer(&GetInstance());
            \\        microzig_retry_registration(&GetInstance(), 0, [](otInstance *instance) {
            \\            AsCoreType(instance).Get<Manager>().RegisterService();
            \\            return false;
            \\        });
            \\        return;
            \\    }
            \\    if (Get<EphemeralKeyManager>().ShouldRegisterService())
            \\        Get<EphemeralKeyManager>().RegisterOrUnregisterService(true);
            \\    Get<TxtData>().PrepareWithVendorData(txtData);
            },
        });
        core_files = edit_core_source(b, code, sources.upstream, core_files, "net/srp_server.cpp", &.{
            .{ .old = "#include \"srp_server.hpp\"", .new = "#include \"net/srp_server.hpp\"\nextern \"C\" bool microzig_pending(otInstance *);\nextern \"C\" bool microzig_room(bool);\nextern \"C\" void microzig_service_no_buffer(otInstance *);" },
            .{ .old = "        if (aMetadata.IsDirectRxFromClient())\n        {\n            SendResponse(aMetadata.mDnsHeader, ErrorToDnsResponseCode(error), *aMetadata.mMessageInfo);", .new =
            \\        if (error == kErrorNoBufs) microzig_service_no_buffer(&GetInstance());
            \\        if (aMetadata.IsDirectRxFromClient())
            \\        {
            \\            SendResponse(aMetadata.mDnsHeader, ErrorToDnsResponseCode(error), *aMetadata.mMessageInfo);
            },
            .{ .old = "    if (aMessageInfo != nullptr)\n    {\n        if (aError == kErrorNone)", .new =
            \\    if (aError == kErrorNoBufs) microzig_service_no_buffer(&GetInstance());
            \\    if (aMessageInfo != nullptr)
            \\    {
            \\        if (aError == kErrorNone)
            },

            .{ .old = "    host = Host::Allocate(GetInstance(), aMetadata.mRxTime);", .new =
            \\    VerifyOrExit(aMessage.GetLength() - aMetadata.mOffset <= 1232 &&
            \\                 aMetadata.mDnsHeader.GetUpdateRecordCount() <= 48,
            \\                 error = kErrorNoBufs);
            \\    host = Host::Allocate(GetInstance(), aMetadata.mRxTime);
            },
            .{ .old = "    HandleUpdate(*host, aMetadata);", .new =
            \\    // The signed lease and names are only available after parsing.
            \\    // Bound the union too: host deletion copies omitted services.
            \\    {
            \\        Host *old = mHosts.FindMatching(host->GetFullName());
            \\        bool renewal = old && !old->IsDeleted() && !host->IsDeleted() &&
            \\                       host->mAddresses.GetLength() <= old->mAddresses.GetLength();
            \\        bool removal = old && host->IsDeleted();
            \\        if (old && !old->IsDeleted() && !host->IsDeleted() && !host->mServices.IsEmpty())
            \\        {
            \\            removal = old->mAddresses.GetLength() == host->mAddresses.GetLength();
            \\            for (const Ip6::Address &address : host->mAddresses)
            \\                if (!old->mAddresses.Contains(address)) removal = false;
            \\        }
            \\        unsigned count = 0, subtypes = 0;
            \\        VerifyOrExit(strlen(host->GetFullName()) <= 80, error = kErrorNoBufs);
            \\        for (const Service &s : host->mServices)
            \\        {
            \\            ++count;
            \\            subtypes += s.GetNumberOfSubTypes();
            \\            const Service *previous = old ? old->FindService(s.GetInstanceName()) : nullptr;
            \\            if (!s.IsDeleted() || !previous) removal = false;
            \\            if (!previous || previous->IsDeleted() || s.GetTxtDataLength() > previous->GetTxtDataLength()) renewal = false;
            \\            // mDNS keeps a replaced subtype until its goodbye, so a new name grows.
            \\            for (uint16_t i = 0; renewal && i < s.GetNumberOfSubTypes(); i++)
            \\                renewal = previous->HasSubTypeServiceName(s.GetSubTypeServiceNameAt(i));
            \\            VerifyOrExit(strlen(s.GetServiceName()) <= 80 && s.GetTxtDataLength() <= 512, error = kErrorNoBufs);
            \\        }
            \\        if (old)
            \\            for (const Service &s : old->mServices)
            \\                if (!host->HasService(s.GetInstanceName())) { ++count; subtypes += s.GetNumberOfSubTypes(); }
            \\        VerifyOrExit(count <= 6 && subtypes <= 10, error = kErrorNoBufs);
            \\        if (!removal)
            \\            VerifyOrExit(Get<AdvertisingProxy>().IsRunning() && !microzig_pending(&GetInstance()), error = kErrorNoBufs);
            \\        if (removal || renewal)
            \\        {
            \\            VerifyOrExit(microzig_room(true), error = kErrorNoBufs);
            \\        }
            \\        else
            \\        {
            \\            VerifyOrExit(Get<Dns::Multicast::Core>().CanGrow(), error = kErrorNoBufs);
            \\        }
            \\    }
            \\    HandleUpdate(*host, aMetadata);
            },
            before("            service = aHost.AddNewService(instanceName.AsCString(), instanceLabel, aMetadata.mRxTime);", "            VerifyOrExit(strlen(instanceServiceName) <= 80 && aHost.mServices.CountAllEntries() < 6, error = kErrorNoBufs);"),
            before("            VerifyOrExit(aHost.AddIp6Address(aaaaRecord.GetAddress()) != kErrorNoBufs, error = kErrorNoBufs);", "            VerifyOrExit(aHost.mAddresses.GetLength() < 8, error = kErrorNoBufs);"),
            .{ .old = "                Heap::String *newSubTypeLabel = service->mSubTypes.PushBack();", .new =
            \\                unsigned total = 0;
            \\                for (const Service &s : aHost.mServices) total += s.GetNumberOfSubTypes();
            \\                VerifyOrExit(total < 10 && service->mSubTypes.GetLength() < 8, error = kErrorNoBufs);
            \\                Heap::String *newSubTypeLabel = service->mSubTypes.PushBack();
            },
        });
        core_files = edit_core_source(b, code, sources.upstream, core_files, "net/srp_advertising_proxy.cpp", &.{
            // A removal can cancel outstanding KEY IDs during Advertise.
            before("        if (advPtr->IsCompleted())", "        UpdateAdvIdRangeOn(aHost);"),
            before("void AdvertisingProxy::Start(void)", "template <> void AdvertisingProxy::UpdateAdvIdRangeOn(Host &aHost);"),
            .{ .old = "    // Advertise all existing and committed entries on SRP sever.\n\n    for (Host &host : Get<Server>().mHosts)\n    {\n        LogInfo(\"Adv existing host '%s'\", host.GetFullName());\n        Advertise(host);\n    }", .new =
            \\    if (!Get<Server>().mHosts.IsEmpty())
            \\        microzig_retry_registration(&GetInstance(), 1, [](otInstance *instance) {
            \\            auto &proxy = AsCoreType(instance).Get<AdvertisingProxy>();
            \\            if (!proxy.IsRunning()) return false;
            \\            for (Host &host : proxy.Get<Server>().mHosts)
            \\            {
            \\                for (const AdvInfo &adv : proxy.mAdvInfoList)
            \\                    if (host.Matches(adv.mHost.GetFullName())) return true;
            \\
            \\                if ((!host.IsDeleted() && !proxy.IsRegisteredOrRegistering(host)) ||
            \\                    (host.GetKeyLease() && !proxy.IsKeyRegisteredOrRegistering(host)))
            \\                {
            \\                    if (!microzig_room(true)) return true;
            \\                    proxy.DecideToAdvertise(host, host.IsDeleted(), !host.GetKeyLease());
            \\                    proxy.UpdateAdvIdRangeOn(host);
            \\                    if (host.mShouldRegisterKey) proxy.RegisterKey(host);
            \\                    if (host.mShouldAdvertise) proxy.RegisterHost(host);
            \\                    return true;
            \\                }
            \\                for (Service &service : host.mServices)
            \\                {
            \\                    if ((host.IsDeleted() || service.IsDeleted() || proxy.IsRegisteredOrRegistering(service)) &&
            \\                        (!host.GetKeyLease() || proxy.IsKeyRegisteredOrRegistering(service))) continue;
            \\                    if (!microzig_room(true)) return true;
            \\                    proxy.DecideToAdvertise(service, host.IsDeleted(), !host.GetKeyLease());
            \\                    proxy.UpdateAdvIdRangeOn(host);
            \\                    if (service.mShouldRegisterKey) proxy.RegisterKey(service);
            \\                    if (service.mShouldAdvertise) proxy.RegisterService(service);
            \\                    return true;
            \\                }
            \\            }
            \\            return false;
            \\        });
            },
            .{ .old = "    if (!aUnregisterKey && !IsKeyRegisteredOrRegistering(aEntry))", .new =
            \\    // Only removals reach the update path during recovery.
            \\    if (microzig_recovering(&GetInstance()))
            \\    {
            \\        if (!aUnregisterEntry && !aEntry.IsDeleted() && aEntry.mShouldAdvertise)
            \\        {
            \\            aEntry.mShouldAdvertise = false;
            \\            aEntry.mAdvId = kInvalidRequestId;
            \\        }
            \\        return;
            \\    }
            \\    if (!aUnregisterKey && !IsKeyRegisteredOrRegistering(aEntry))
            },

            // Lease expiry can interrupt a deferred probe. Cancel its ID too.
            .{ .old = "aHost.mShouldAdvertise = aHost.mIsRegistered;", .new = "aHost.mShouldAdvertise = IsRegisteredOrRegistering(aHost);" },
            .{ .old = "service.mShouldAdvertise = service.mIsRegistered;", .new = "service.mShouldAdvertise = IsRegisteredOrRegistering(service);" },
            .{ .old = "aService.mShouldAdvertise = aService.mIsRegistered;", .new = "aService.mShouldAdvertise = IsRegisteredOrRegistering(aService);" },
            // A stop during probing invalidates pending KEY IDs too.
            .{ .old = "        if (service.mIsKeyRegistered)\n        {\n            UnregisterKey(service);", .new = "        if (IsKeyRegisteredOrRegistering(service))\n        {\n            UnregisterKey(service);" },
            .{ .old = "    if (aHost.mIsKeyRegistered)\n    {\n        UnregisterKey(aHost);", .new = "    if (IsKeyRegisteredOrRegistering(aHost))\n    {\n        UnregisterKey(aHost);" },

            .{ .old = "#include \"srp_advertising_proxy.hpp\"", .new = "#include \"net/srp_advertising_proxy.hpp\"\nextern \"C\" bool microzig_recovering(otInstance *);\nextern \"C\" bool microzig_room(bool);\nextern \"C\" void microzig_service_no_buffer(otInstance *);\nextern \"C\" void microzig_retry_registration(otInstance *, unsigned, bool (*)(otInstance *));" },
            .{ .old = "    VerifyOrExit(mState == kStateRunning);\n\n    advPtr = AdvInfo::Allocate(aHost, aMetadata, mAdvTimeout);\n    VerifyOrExit(advPtr != nullptr);", .new =
            \\    // A pending commit can change the set of omitted services. Let
            \\    // the client retry after it commits, before touching either host.
            \\    for (const AdvInfo &pending : mAdvInfoList)
            \\    {
            \\        if (aHost.Matches(pending.mHost.GetFullName()))
            \\        {
            \\            Get<Server>().CommitSrpUpdate(kErrorNoBufs, aHost, aMetadata);
            \\            return;
            \\        }
            \\    }
            \\    VerifyOrExit(mState == kStateRunning);
            \\    advPtr = AdvInfo::Allocate(aHost, aMetadata, mAdvTimeout);
            \\    if (!advPtr)
            \\    {
            \\        Get<Server>().CommitSrpUpdate(kErrorNoBufs, aHost, aMetadata);
            \\        return;
            \\    }
            },
        });

        const sample = features.multiple and features.sample_heap;
        if (sample) code.addCMacro("MICROZIG_HEAP_TEST", "1");
        if (sample or features.cli) {
            code.addCMacro("MICROZIG_HEAP_STATS", "1");
            const sampler = if (sample)
                "extern \"C\" void microzig_heap_sample(unsigned, unsigned);"
            else
                "static unsigned lowest = ~0u;\n" ++
                    "static void microzig_heap_sample(unsigned free, unsigned) { if (free < lowest) lowest = free; }\n" ++
                    "extern \"C\" unsigned microzig_lowest_heap() { return lowest; }";
            core_files = edit_core_source(b, code, sources.upstream, core_files, "utils/heap.cpp", &.{
                .{ .old = "    mMemory.mFreeSize -= curr->GetSize();", .new =
                \\    mMemory.mFreeSize -= curr->GetSize();
                \\    microzig_heap_sample(mMemory.mFreeSize, size);
                },
                .{ .old = "    VerifyOrExit(curr->IsFree());", .new = "    VerifyOrExit(curr->IsFree(), microzig_heap_sample(0, 0));" },
                .{
                    .old = "#include \"heap.hpp\"",
                    .new = b.fmt("#include \"utils/heap.hpp\"\n{s}", .{sampler}),
                },
            });
        }
        // Guard allocation passes before changing registration or cache state.
        core_files = edit_core_source(b, code, sources.upstream, core_files, "net/mdns.cpp", &.{
            .{ .old = "void Core::ServiceEntry::Register(const Key &aKey, const Callback &aCallback)\n{\n    Entry::Register(aKey, aCallback);", .new =
            \\void Core::ServiceEntry::Register(const Key &aKey, const Callback &aCallback)
            \\{
            \\    Entry::Register(aKey, aCallback);
            \\    UpdateServiceTypes();
            },
            .{ .old = "    aIterator.mSubTypeArray.Free();", .new =
            \\    aIterator.mSubTypeArray.Free();
            \\    if (!mSubTypes.IsEmpty())
            \\    {
            \\        SuccessOrExit(error = aIterator.mSubTypeArray.ReserveCapacity(mSubTypes.CountAllEntries()));
            \\    }
            },

            .{ .old = "            AppendPtrRecordTo(response, kAnswerSection, &subType);", .new = "            ++appended;\n            AppendPtrRecordTo(response, kAnswerSection, &subType);" },
            .{ .old = "    for (SubType &subType : mSubTypes)\n    {\n        if (subType.mPtrRecord.ShouldAppendTo(aContext))", .new =
            \\    // Removed subtypes remain until their goodbye announcements finish.
            \\    // Leave unsent records pending for DetermineNextFireTime().
            \\    unsigned appended = 0;
            \\    for (SubType &subType : mSubTypes)
            \\    {
            \\        if (appended == 8) break;
            \\        if (subType.mPtrRecord.ShouldAppendTo(aContext))
            },
            .{ .old = "    VerifyOrExit(aEnable != mIsEnabled);", .new =
            \\    VerifyOrExit(aEnable != mIsEnabled);
            \\    VerifyOrExit(!aEnable || mLocalHost.GetName() != nullptr, error = kErrorNoBufs);
            },
            .{ .old = "    if (aName == nullptr)\n    {\n        GenerateName();", .new =
            \\    if (aName == nullptr)
            \\    {
            \\        VerifyOrExit(microzig_room(false), microzig_service_no_buffer(&GetInstance()); error = kErrorNoBufs);
            \\        GenerateName();
            },

            // Processing an event now invalidates the old address arrays.
            // Remove-all must not iterate them across a synchronous update.
            .{ .old = "    for (const Ip6::Address &address : mIp4Addresses)\n    {\n        HandleAddressEvent(address, /* aAdded */ false, aInfraIfIndex);\n    }\n\n    for (const Ip6::Address &address : mIp6Addresses)\n    {\n        HandleAddressEvent(address, /* aAdded */ false, aInfraIfIndex);\n    }", .new =
            \\    while (!mIp4Addresses.IsEmpty()) HandleAddressEvent(mIp4Addresses[0], false, aInfraIfIndex);
            \\    while (!mIp6Addresses.IsEmpty()) HandleAddressEvent(mIp6Addresses[0], false, aInfraIfIndex);
            },
            .{ .old = "    if (!mEventTimer.IsRunning())\n    {\n        mEventTimer.Start(kGuardTimeToProcessAddrEvents);\n    }", .new =
            \\    HandleEventTimer();
            },

            // Both A and AAAA stage one datagram. Commit applies flushes and goodbyes before this
            // insertion, so record order cannot hide a freed slot.
            .{ .old = "            mCommittedEntries.Push(*newEntry.Release());", .new =
            \\            if (mCommittedEntries.CountAllEntries() < 16)
            \\                mCommittedEntries.Push(*newEntry.Release());
            },
            before("    EntryContext context(GetInstance(), TxMessage::kMulticastResponse);", "    if (Get<MessagePool>().GetFreeBufferCount() < kPassBuffers) { mEntryTimer.Start(20); return; }"),
            // Both the cursor and the last returned names borrow cache entries.
            .{ .old = "Core::Iterator *Core::AllocateIterator(void) { return EntryIterator::Allocate(GetInstance()); }", .new =
            \\Core::Iterator *Core::AllocateIterator(void)
            \\{
            \\    EntryIterator *iterator = EntryIterator::Allocate(GetInstance());
            \\    if (iterator) ++mIteratorCount;
            \\    return iterator;
            \\}
            },
            .{ .old = "void Core::FreeIterator(Iterator &aIterator) { static_cast<EntryIterator &>(aIterator).Free(); }", .new =
            \\void Core::FreeIterator(Iterator &aIterator)
            \\{
            \\    static_cast<EntryIterator &>(aIterator).Free();
            \\    if (--mIteratorCount == 0 && (mDropPending || mExpiryPending)) mCacheTimer.Start(0);
            \\}
            },
            before("    mBrowseCacheList.RemoveAndFreeAllMatching(expirationChecker);",
                \\    mExpiryPending = mIteratorCount != 0;
                \\    if (!mExpiryPending)
                \\    {
            ),
            .{ .old = "    mRecordCacheList.RemoveAndFreeAllMatching(expirationChecker);", .new =
            \\    mRecordCacheList.RemoveAndFreeAllMatching(expirationChecker);
            \\    }
            },
            before("    CacheContext      context(GetInstance());",
                \\    if (mDropPending && !mIteratorCount) DropPassive();
                \\    if (Get<MessagePool>().GetFreeBufferCount() < kPassBuffers) { mCacheTimer.Start(20); return; }
                \\    CacheWalk walk(mWalkingCache);
            ),
            before("        rxMessagePtr->ProcessResponse();", "        CacheWalk walk(mWalkingCache);"),
            .{ .old = "    error = cacheEntry->Add(aBrowserOrResolver);", .new =
            \\    {
            \\        CacheWalk walk(mWalkingCache);
            \\        error = cacheEntry->Add(aBrowserOrResolver);
            \\    }
            },
            before("        mCacheTimer.Stop();", "        mDropPending = mExpiryPending = false;"),
            .{ .old = "    OwningList<RxMsgEntry> expiredEntries;", .new =
            \\    OwningList<RxMsgEntry> expiredEntries;
            \\    if (Get<MessagePool>().GetFreeBufferCount() < kPassBuffers) { mTimer.Start(20); return; }
            },
            .{ .old = "    rxMessagePtr.Reset(RxMessage::AllocateAndInit(GetInstance(), messagePtr, aIsUnicast, aSenderAddress));", .new =
            \\    {
            \\        auto admitted = [&]() {
            \\            if (!microzig_pending(&GetInstance()) && CanGrow(nullptr, true)) return true;
            \\            Header header;
            \\            uint16_t cursor = aMessage.GetOffset();
            \\            if (!Instance::GetHeap().HasRoom(kRecovery, Utils::Heap::kLargestReceived) || aMessage.Read(cursor, header) != kErrorNone) return false;
            \\            if (header.GetType() == Header::kTypeQuery)
            \\                return !header.IsTruncationFlagSet() && header.GetQuestionCount() != 0;
            \\            cursor += sizeof(header);
            \\            for (unsigned i = header.GetQuestionCount(); i; --i)
            \\            {
            \\                if (Name::ParseName(aMessage, cursor) != kErrorNone) return false;
            \\                cursor += sizeof(Dns::Question);
            \\            }
            \\            for (unsigned i = header.GetAnswerCount() + header.GetAuthorityRecordCount() + header.GetAdditionalRecordCount(); i; --i)
            \\            {
            \\                ResourceRecord rr;
            \\                if (Name::ParseName(aMessage, cursor) != kErrorNone ||
            \\                    aMessage.Read(cursor, rr) != kErrorNone || rr.GetTtl() != 0) return false;
            \\                cursor += rr.GetSize();
            \\            }
            \\            return true;
            \\        };
            \\        if (Get<MessagePool>().GetFreeBufferCount() < kPassBuffers || !admitted())
            \\        {
            \\            microzig_service_no_buffer(&GetInstance());
            \\            return;
            \\        }
            \\    }
            \\    rxMessagePtr.Reset(RxMessage::AllocateAndInit(GetInstance(), messagePtr, aIsUnicast, aSenderAddress));
            },
            .{ .old = "        entry = MsgEntry::Allocate();\n        OT_ASSERT(entry != nullptr);", .new =
            \\        entry = MsgEntry::Allocate();
            \\        if (!entry) return; // Optional loopback history for an already sent packet.
            },
            before("        AppendKnownAnswer(aQuery, ptrEntry, aNow);", "        if (aQuery.SelectMessageFor(kQuestionSection).GetLength() + aQuery.SelectMessageFor(kAnswerSection).GetLength() >= 1100) break;"),

            .{ .old = "    error = Register<HostEntry>(aHost, aRequestId, aCallback);", .new =
            \\    VerifyOrExit(mIsEnabled, error = kErrorInvalidState);
            \\    VerifyOrExit(aHost.mAddressesLength <= 8, microzig_service_no_buffer(&GetInstance()); error = kErrorNoBufs);
            \\    error = Register<HostEntry>(aHost, aRequestId, aCallback);
            },
            .{ .old = "    error = Register<ServiceEntry>(aService, aRequestId, aCallback);", .new =
            \\    VerifyOrExit(mIsEnabled, error = kErrorInvalidState);
            \\    VerifyOrExit(strlen(aService.mServiceType) <= 80 &&
            \\                 strlen(aService.mHostName ? aService.mHostName : mLocalHost.GetName()) <= 80 &&
            \\                 aService.mTxtDataLength <= 512 && aService.mSubTypeLabelsLength <= 8, microzig_service_no_buffer(&GetInstance()); error = kErrorNoBufs);
            \\    error = Register<ServiceEntry>(aService, aRequestId, aCallback);
            },
            .{ .old = "    error = IsKeyForService(aKey) ? Register<ServiceEntry>(aKey, aRequestId, aCallback)", .new =
            \\    VerifyOrExit(mIsEnabled, error = kErrorInvalidState);
            \\    VerifyOrExit(aKey.mKeyDataLength <= 128, microzig_service_no_buffer(&GetInstance()); error = kErrorNoBufs);
            \\    error = IsKeyForService(aKey) ? Register<ServiceEntry>(aKey, aRequestId, aCallback)
            },
            .{ .old = "    if (cacheEntry == nullptr)\n    {\n        cacheEntry = CacheType::AllocateAndInit(GetInstance(), aBrowserOrResolver);", .new =
            \\    VerifyOrExit(!cacheEntry || !cacheEntry->FindCallbackMatching(ResultCallback(aBrowserOrResolver.mCallback)),
            \\                 error = kErrorAlready);
            \\    {
            \\        bool freed = false;
            \\        const bool passive = cacheEntry && !cacheEntry->IsActive();
            \\        VerifyOrExit(!microzig_pending(&GetInstance()) && CanGrow(&freed),
            \\                     microzig_service_no_buffer(&GetInstance()); error = kErrorNoBufs);
            \\        if (freed && passive) cacheEntry = nullptr;
            \\    }
            \\    if (cacheEntry == nullptr)
            \\    {
            \\        cacheEntry = CacheType::AllocateAndInit(GetInstance(), aBrowserOrResolver);
            },

            .{ .old = "        SuccessOrAssert(aAddrArray.ReserveCapacity(addrCount));", .new =
            \\        if (aAddrArray.ReserveCapacity(addrCount) != kErrorNone) return;
            },
            .{ .old = "        SuccessOrAssert(mName.Set(aName));", .new = "        error = mName.Set(aName);" },
            .{ .old = "    SuccessOrAssert(mName.Set(name));", .new =
            \\    IgnoreError(mName.Set(name));
            },
            .{ .old = "    // We process record types in a specific order to ensure correct", .new =
            \\    if (mRecordCounts.GetFor(kAnswerSection) + mRecordCounts.GetFor(kAdditionalDataSection) >
            \\        (Get<Core>().mRecordCacheList.IsEmpty() ? 12 : 8))
            \\        return microzig_service_no_buffer(&GetInstance());
            \\    // We process record types in a specific order to ensure correct
            },
            .{ .old = "RegisterLogModule(\"MulticastDns\");", .new =
            \\RegisterLogModule("MulticastDns");
            \\
            \\extern "C" void microzig_service_no_buffer(otInstance *);
            \\// Probe and reply can coexist. Each has a main and extra chain.
            \\// Send copies the extra chain before handing off the message.
            \\// A service contributes at most 512 TXT + 128 KEY + 8*80
            \\// subtype PTRs + 8*28 addresses + 240 name bytes + 304
            \\// bytes of headers, pointers and NSEC. Cap pending goodbyes too.
            \\// Four heads plus 60 continuations of at least 120 bytes cover
            \\// three 2 KiB entries (probe, reply, candidate or copy) with 1056
            \\// bytes for rounding, the legacy question and headers.
            \\static constexpr unsigned kPassBuffers = 64;
            \\
            \\#if defined(MICROZIG_HEAP_STATS)
            \\extern "C" unsigned microzig_heap_capacity() { return Instance::GetHeap().GetCapacity(); }
            \\extern "C" unsigned microzig_free_heap() { return Instance::GetHeap().GetFreeSize(); }
            \\#endif
            \\// 12 KiB recovery + 10152 bytes for one pass + 2368 for local records.
            \\static constexpr size_t kGrowth   = 24808;
            \\static constexpr size_t kRecovery = 12288;
            \\
            \\extern "C" bool microzig_room(bool recovery)
            \\{
            \\    return Instance::GetHeap().HasRoom(recovery ? kRecovery : kGrowth);
            \\}
            \\
            \\// A callback can synchronously start another resolver or register a service.
            \\struct CacheWalk
            \\{
            \\    explicit CacheWalk(bool &aFlag) : flag(aFlag), saved(aFlag) { flag = true; }
            \\    ~CacheWalk() { flag = saved; }
            \\    bool &flag;
            \\    bool saved;
            \\};
            \\
            \\template <typename Type> void Core::DropPassive(OwningList<Type> &aList)
            \\{
            \\    Type *prev = nullptr;
            \\    for (Type *entry = aList.GetHead(); entry; )
            \\    {
            \\        Type *next = entry->GetNext();
            \\        if (entry->IsActive()) prev = entry;
            \\        else aList.PopAfter(prev);
            \\        entry = next;
            \\    }
            \\}
            \\
            \\void Core::DropPassive(void)
            \\{
            \\    mDropPending = false;
            \\    DropPassive(mBrowseCacheList);
            \\    DropPassive(mSrvCacheList);
            \\    DropPassive(mTxtCacheList);
            \\    DropPassive(mIp6AddrCacheList);
            \\    DropPassive(mIp4AddrCacheList);
            \\    DropPassive(mRecordCacheList);
            \\}
            \\
            \\bool Core::CanGrow(bool *aFreed, bool aReceived)
            \\{
            \\    const uint16_t largest = aReceived ? Utils::Heap::kLargestReceived : Utils::Heap::kLargestInPass;
            \\
            \\    if (Instance::GetHeap().HasRoom(kGrowth, largest)) return true;
            \\    if (!mIsEnabled) return false;
            \\    if (mWalkingCache || mIteratorCount)
            \\    {
            \\        mDropPending = true;
            \\        if (!mIteratorCount) mCacheTimer.Start(0);
            \\        return false;
            \\    }
            \\    size_t before = Instance::GetHeap().GetFreeSize();
            \\    DropPassive();
            \\    if (aFreed) *aFreed = Instance::GetHeap().GetFreeSize() > before;
            \\    return Instance::GetHeap().HasRoom(kGrowth, largest);
            \\}
            },
            .{ .old = "(GetState() == kRegistered) && mPtrRecord.CanAnswer()", .new = "(GetState() == kRegistered || GetState() == kProbing) && mPtrRecord.CanAnswer()" },
            .{ .old = "    VerifyOrExit(mRxMsgEntries.CountAllEntries() < kMaxRxMsgEntries);", .new =
            \\    VerifyOrExit(mRxMsgEntries.CountAllEntries() < kMaxRxMsgEntries, microzig_service_no_buffer(&GetInstance()));
            },
            .{ .old = "    VerifyOrExit(newEntry != nullptr);", .new =
            \\    VerifyOrExit(newEntry != nullptr, microzig_service_no_buffer(&GetInstance()));
            },
            .{ .old = "    VerifyOrExit(mRxMessages.CountAllEntries() < kMaxNumMessagesPerEntry);", .new =
            \\    VerifyOrExit(mRxMessages.CountAllEntries() < kMaxNumMessagesPerEntry, microzig_service_no_buffer(&GetInstance()));
            },
            .{ .old = "    SuccessOrExit(error = mQuestions.ReserveCapacity(mRecordCounts.GetFor(kQuestionSection)));", .new =
            \\    VerifyOrExit(mRecordCounts.GetFor(kQuestionSection) <= 16 &&
            \\                 mQuestions.ReserveCapacity(mRecordCounts.GetFor(kQuestionSection)) == kErrorNone,
            \\                 microzig_service_no_buffer(&GetInstance()); error = kErrorNoBufs);
            },
            .{ .old = "    VerifyOrExit(mServicesPtr.CanAnswer());", .new =
            \\    bool active = false;
            \\    for (const ServiceEntry &entry : Get<Core>().mServiceEntries)
            \\        if (entry.GetState() == Entry::kRegistered && entry.mIsAddedInServiceTypes && Matches(entry.mServiceType)) active = true;
            \\    VerifyOrExit(active && mServicesPtr.CanAnswer());
            },
            .{ .old = "void Core::ServiceType::HandleTimer(EntryContext &aContext)\n{", .new =
            \\void Core::ServiceType::HandleTimer(EntryContext &aContext)
            \\{
            \\    bool active = false;
            \\    for (const ServiceEntry &entry : Get<Core>().mServiceEntries)
            \\        if (entry.GetState() == Entry::kRegistered && entry.mIsAddedInServiceTypes && Matches(entry.mServiceType)) active = true;
            \\    if (!active) return;
            },
            .{
                .old = "#include \"mdns.hpp\"",
                .new = "#include \"net/mdns.hpp\"\nextern \"C\" bool microzig_pending(otInstance *);",
            },
        });
        // Validate before SetEnabled writes either the mode or the index.
        core_files = edit_core_source(b, code, sources.upstream, core_files, "api/mdns_api.cpp", &.{
            .{ .old = "bool otMdnsIsEnabled(otInstance *aInstance) { return AsCoreType(aInstance).Get<Dns::Multicast::Core>().IsEnabled(); }", .new =
            \\extern "C" bool microzig_pending(otInstance *);
            \\extern "C" void microzig_service_no_buffer(otInstance *);
            \\static bool CanRegister(otInstance *instance)
            \\{
            \\    if (!otMdnsIsEnabled(instance) || (!microzig_pending(instance) && AsCoreType(instance).Get<Dns::Multicast::Core>().CanGrow())) return true;
            \\    microzig_service_no_buffer(instance);
            \\    return false;
            \\}
            \\bool otMdnsIsEnabled(otInstance *aInstance) { return AsCoreType(aInstance).Get<Dns::Multicast::Core>().IsEnabled(); }
            },
            .{ .old = "    return AsCoreType(aInstance).Get<Dns::Multicast::Core>().RegisterHost(*aHost, aRequestId, aCallback);", .new =
            \\    if (!CanRegister(aInstance)) return OT_ERROR_NO_BUFS;
            \\    return AsCoreType(aInstance).Get<Dns::Multicast::Core>().RegisterHost(*aHost, aRequestId, aCallback);
            },
            .{ .old = "    return AsCoreType(aInstance).Get<Dns::Multicast::Core>().RegisterService(*aService, aRequestId, aCallback);", .new =
            \\    if (!CanRegister(aInstance)) return OT_ERROR_NO_BUFS;
            \\    return AsCoreType(aInstance).Get<Dns::Multicast::Core>().RegisterService(*aService, aRequestId, aCallback);
            },
            .{ .old = "    return AsCoreType(aInstance).Get<Dns::Multicast::Core>().RegisterKey(*aKey, aRequestId, aCallback);", .new =
            \\    if (!CanRegister(aInstance)) return OT_ERROR_NO_BUFS;
            \\    return AsCoreType(aInstance).Get<Dns::Multicast::Core>().RegisterKey(*aKey, aRequestId, aCallback);
            },
            .{
                .old = "    return AsCoreType(aInstance).Get<Dns::Multicast::Core>().SetEnabled(aEnable, aInfraIfIndex);",
                .new = "    auto &infra = AsCoreType(aInstance).Get<BorderRouter::InfraIf>();\n" ++
                    "    if (aEnable && (!infra.IsInitialized() || aInfraIfIndex != infra.GetIfIndex()))\n" ++
                    "    {\n" ++
                    "        return OT_ERROR_INVALID_ARGS;\n" ++
                    "    }\n" ++
                    "    return AsCoreType(aInstance).Get<Dns::Multicast::Core>().SetEnabled(aEnable, aInfraIfIndex);",
            },
        });
    }
    for (core_files) |file| {
        const source = if (features.border_router and std.mem.eql(u8, file, "border_router/rx_ra_tracker.cpp"))
            b.path("src/rx_ra_tracker.cpp")
        else
            sources.upstream.path("src/core").path(b, file);
        code.addCSourceFile(.{ .file = source, .flags = cxx_flags });
    }
    code.addCSourceFile(.{ .file = b.path("src/shim.cpp"), .flags = cxx_flags });
    if (features.cli) {
        code.addCSourceFiles(.{ .root = sources.upstream.path("src/cli"), .files = sources.cli, .flags = cxx_flags });
        code.addCSourceFile(.{ .file = b.path("src/cli.cpp"), .flags = cxx_flags });
    }
    add_abi(b, code, &.{});
    if (features.sha256_block) {
        code.addCMacro("MBEDTLS_SHA256_PROCESS_ALT", "1");
        code.addCSourceFile(.{ .file = b.path("src/sha256_alt.c"), .flags = tls_flags });
    }
    if (features.p256_multiply)
        code.addCSourceFile(.{ .file = b.path("src/ecp_alt.c"), .flags = tls_flags });
    for ([_][]const []const u8{ sources.crypto, sources.dtls }) |files| for (files) |file| {
        // A node runs nothing else while it computes EC-JPAKE, so its arithmetic is built for speed.
        const hot = optimize == .small and (std.mem.startsWith(u8, file, "bignum") or std.mem.startsWith(u8, file, "ecp"));
        const flags = if (hot) tls_flags ++ .{"-O2"} else tls_flags;
        const ecp_flags: []const []const u8 = if (features.p256_multiply and std.mem.eql(u8, file, "ecp.c"))
            &.{ "-include", b.root.joinString(b.allocator, "include/ecp-microzig-renames.h") catch @panic("out of memory") }
        else
            &.{};
        code.addCSourceFile(.{
            .file = sources.tls.path("library").path(b, file),
            .flags = std.mem.concat(b.allocator, []const u8, &.{ flags, ecp_flags }) catch @panic("out of memory"),
        });
    };
}

fn configure_platform(
    b: *std.Build,
    module: *std.Build.Module,
    upstream: *std.Build.Dependency,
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
    options.addOption(bool, "border_router", features.border_router);
    options.addOption(bool, "border_router_services", features.border_router_services);
    options.addOption(bool, "multicast_forwarding", features.multicast_forwarding);
    options.addOption(bool, "nat64", features.nat64);
    options.addOption(bool, "prefix_delegation", features.prefix_delegation);
    options.addOption(bool, "sha256_block", features.sha256_block);
    options.addOption(bool, "p256_multiply", features.p256_multiply);
    module.addOptions("openthread_options", options);

    const translate = translate_api(b, upstream, features.role == .rcp, target, optimize);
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
    configure_platform(b, module, upstream, target, optimize, .{ .role = .rcp });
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
            edit_upstream_source(b, upstream, "src/core/mac/sub_mac.cpp", &.{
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
            edit_upstream_source(b, upstream, "src/ncp/ncp_base_radio.cpp", &.{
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
    return edit_upstream_source(b, upstream, "src/ncp/changed_props_set.cpp", &.{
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
    return edit_upstream_source(b, upstream, "src/ncp/ncp_base.cpp", &.{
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

fn before(comptime line: []const u8, comptime check: []const u8) SourceEdit {
    return .{ .old = line, .new = check ++ "\n" ++ line };
}

fn edit_core_source(
    b: *std.Build,
    module: *std.Build.Module,
    upstream: *std.Build.Dependency,
    files: []const []const u8,
    path: []const u8,
    edits: []const SourceEdit,
) []const []const u8 {
    const index = for (files, 0..) |file, i| {
        if (std.mem.eql(u8, file, path)) break i;
    } else @panic("OpenThread core source missing");
    module.addCSourceFile(.{
        .file = edit_upstream_source(b, upstream, b.fmt("src/core/{s}", .{path}), edits),
        .flags = cxx_flags,
    });
    return std.mem.concat(b.allocator, []const u8, &.{ files[0..index], files[index + 1 ..] }) catch @panic("out of memory");
}

fn edit_upstream_source(b: *std.Build, upstream: *std.Build.Dependency, file: []const u8, edits: []const SourceEdit) std.Build.LazyPath {
    const path = upstream.builder.root.joinString(b.graph.arena, file) catch @panic("out of memory");
    var source = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.graph.arena, .limited(256 * 1024)) catch |err|
        std.debug.panic("reading OpenThread source: {t}", .{err});
    // A dependency upgrade must preserve each edited command or status.
    for (edits) |edit| {
        const index = std.mem.indexOf(u8, source, edit.old) orelse @panic("OpenThread source changed");
        if (std.mem.indexOf(u8, source[index + edit.old.len ..], edit.old) != null) @panic("ambiguous OpenThread source edit");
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
