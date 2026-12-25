const std = @import("std");
const microzig = @import("microzig/build-internals");

const Self = @This();

/// The nRF52 chips: a Cortex-M4 with a single-precision FPU.
const nrf52_target: std.Target.Query = .{
    .cpu_arch = .thumb,
    .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m4 },
    .cpu_features_add = std.Target.arm.featureSet(&.{.vfp4d16sp}),
    .os_tag = .freestanding,
    .abi = .eabihf,
};

chips: struct {
    nrf51822: *const microzig.Target,
    nrf52832: *const microzig.Target,
    nrf52833: *const microzig.Target,
    nrf52840: *const microzig.Target,
},

boards: struct {
    nordic: struct {
        nrf52840_dongle: *const microzig.Target,
        nrf52840_mdk: *const microzig.Target,
        pca10040: *const microzig.Target,
    },
    bbc: struct {
        microbit_v1: *const microzig.Target,
        microbit_v2: *const microzig.Target,
    },
    nicekeyboards: struct {
        nice_nano: *const microzig.Target,
    },
    adafruit: struct {
        circuit_playground_bluefruit: *const microzig.Target,
    },
    seeed: struct {
        xiao_nrf52840_sense: *const microzig.Target,
    },
},

fn hal_build_options(b: *std.Build, serial_fixture: bool) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(bool, "serial_fixture", serial_fixture);
    return options.createModule();
}

pub fn init(dep: *std.Build.Dependency) ?Self {
    const b = dep.builder;

    const nrfx = b.dependencyLazy("nrfx", .{}) catch return null;

    const hal: microzig.HardwareAbstractionLayer = .{
        .root_source_file = b.path("src/hal.zig"),
        .imports = b.allocator.dupe(std.Build.Module.Import, &.{
            .{ .name = "nrf5x_build_options", .module = hal_build_options(b, false) },
        }) catch @panic("out of memory"),
    };

    const chip_nrf51822: microzig.Target = .{
        .dep = dep,
        .preferred_binary_format = .elf,
        .zig_target = .{
            .cpu_arch = .thumb,
            .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m0 },
            .os_tag = .freestanding,
            .abi = .eabi,
        },
        .chip = .{
            .name = "nrf51",
            .url = "https://www.nordicsemi.com/products/nrf51822",
            .register_definition = .{
                .svd = nrfx.path("bsp/stable/mdk/nrf51/nrf51.svd"),
            },
            .memory_regions = &.{
                .{ .tag = .flash, .offset = 0x00000000, .length = 128 * 1024, .access = .rx },
                .{ .tag = .ram, .offset = 0x20000000, .length = 16 * 1024, .access = .rwx },
            },
            .patch_files = &.{
                b.path("patches/nrf51.zon"),
            },
        },
        .hal = hal,
    };

    const chip_nrf52832: microzig.Target = .{
        .dep = dep,
        .preferred_binary_format = .elf,
        .zig_target = nrf52_target,
        .chip = .{
            .name = "nrf52",
            .url = "https://www.nordicsemi.com/products/nrf52832",
            .register_definition = .{
                .svd = nrfx.path("bsp/stable/mdk/nrf52/nrf52832/nrf52.svd"),
            },
            .memory_regions = &.{
                .{ .tag = .flash, .offset = 0x00000000, .length = 0x80000, .access = .rx },
                .{ .tag = .ram, .offset = 0x20000000, .length = 0x10000, .access = .rwx },
            },
            .patch_files = &.{
                b.path("patches/nrf528xx.zon"),
            },
        },
        .hal = hal,
    };

    const chip_nrf52833: microzig.Target = .{
        .dep = dep,
        .preferred_binary_format = .elf,
        .zig_target = nrf52_target,
        .chip = .{
            .name = "nrf52833",
            .url = "https://www.nordicsemi.com/products/nrf52833",
            .register_definition = .{
                .svd = nrfx.path("bsp/stable/mdk/nrf52/nrf52833/nrf52833.svd"),
            },
            .memory_regions = &.{
                .{ .tag = .flash, .offset = 0x00000000, .length = 512 * 1024, .access = .rx },
                .{ .tag = .ram, .offset = 0x20000000, .length = 128 * 1024, .access = .rwx },
            },
            .patch_files = &.{
                b.path("patches/nrf528xx.zon"),
            },
        },
        .hal = hal,
    };

    const nrf52840_patches = &.{
        b.path("patches/nrf528xx.zon"),
        b.path("patches/nrf52840.zon"),
    };
    const chip_nrf52840: microzig.Target = .{
        .dep = dep,
        .preferred_binary_format = .elf,
        .zig_target = nrf52_target,
        .chip = .{
            .name = "nrf52840",
            .url = "https://www.nordicsemi.com/products/nrf52840",
            .register_definition = .{
                .svd = nrfx.path("bsp/stable/mdk/nrf52/nrf52840/nrf52840.svd"),
            },
            .memory_regions = &.{
                .{ .tag = .flash, .offset = 0x00000000, .length = 0x100000, .access = .rx },
                // TODO: use code ram for `.ram_text`
                .{ .tag = .ram, .offset = 0x20000000, .length = 0x40000, .access = .rwx },

                // EXTFLASH
                .{ .tag = .flash, .offset = 0x12000000, .length = 0x8000000, .access = .rx },

                // CODE_RAM
                .{ .name = "code_ram", .offset = 0x800000, .length = 0x40000, .access = .x },
            },
            .patch_files = nrf52840_patches,
        },
        .hal = hal,
    };

    return .{
        .chips = .{
            .nrf51822 = chip_nrf51822.derive(.{}),
            .nrf52832 = chip_nrf52832.derive(.{}),
            .nrf52833 = chip_nrf52833.derive(.{}),
            .nrf52840 = chip_nrf52840.derive(.{}),
        },
        .boards = .{
            .nordic = .{
                .nrf52840_dongle = chip_nrf52840.derive(.{
                    .board = .{
                        .name = "nRF52840 Dongle",
                        .url = "https://www.nordicsemi.com/Products/Development-hardware/nrf52840-dongle",
                        .root_source_file = b.path("src/boards/nrf52840-dongle.zig"),
                    },
                }),
                .nrf52840_mdk = chip_nrf52840.derive(.{
                    .board = .{
                        .name = "nRF52840 MDK USB Dongle",
                        .url = "https://wiki.makerdiary.com/nrf52840-mdk-usb-dongle",
                        .root_source_file = b.path("src/boards/nrf52840-mdk.zig"),
                    },
                }),
                .pca10040 = chip_nrf52832.derive(.{
                    .board = .{
                        .name = "PCA10040",
                        .url = "https://www.nordicsemi.com/Products/Development-hardware/nRF52-DK",
                        .root_source_file = b.path("src/boards/pca10040.zig"),
                    },
                }),
            },
            .bbc = .{
                .microbit_v1 = chip_nrf51822.derive(.{
                    .preferred_binary_format = .hex,
                    .board = .{
                        .name = "micro:bit v1",
                        .url = "https://tech.microbit.org/hardware/1-5-revision",
                        .root_source_file = b.path("src/boards/microbit.zig"),
                    },
                }),
                .microbit_v2 = chip_nrf52833.derive(.{
                    .preferred_binary_format = .hex,
                    .board = .{
                        .name = "micro:bit v2",
                        .url = "https://tech.microbit.org/hardware/2-2-revision",
                        .root_source_file = b.path("src/boards/microbit.zig"),
                    },
                }),
            },
            .nicekeyboards = .{
                .nice_nano = chip_nrf52840.derive(.{
                    .preferred_binary_format = .{ .uf2 = .{ .family_id = .NRF52840 } },
                    .chip = .{
                        .name = "nrf52840",
                        .url = "https://www.nordicsemi.com/products/nrf52840",
                        .register_definition = .{
                            .svd = nrfx.path("bsp/stable/mdk/nrf52/nrf52840/nrf52840.svd"),
                        },
                        .memory_regions = &.{
                            .{ .tag = .flash, .offset = 0x00026000, .length = 0x100000 - 0x26000, .access = .rx },
                            .{ .tag = .ram, .offset = 0x20000008, .length = 0x40000 - 8, .access = .rwx },
                        },
                        .patch_files = nrf52840_patches,
                    },
                    .board = .{
                        .name = "nice!nano",
                        .url = "https://nicekeyboards.com/docs/nice-nano",
                        .root_source_file = b.path("src/boards/nice_nano.zig"),
                    },
                }),
            },
            .seeed = .{
                // Ships with the Adafruit UF2 bootloader and SoftDevice S140 v7, whose
                // applications start at 0x27000 (Adafruit_nRF52_Bootloader README, "S140
                // v6 is 0x26000, v7 is 0x27000"). The image ends where Adafruit's Arduino
                // core ends its own (0xED000, linker/nrf52840_s140_v6.ld), leaving its
                // flash file system and the bootloader at 0xF4000 (linker/nrf52840.ld)
                // alone. The first eight RAM bytes belong to the MBR. Reserve the
                // next eight for the board breadcrumb and keep application RAM
                // eight-byte aligned. The SoftDevice is never enabled.
                .xiao_nrf52840_sense = chip_nrf52840.derive(.{
                    .preferred_binary_format = .{ .uf2 = .{ .family_id = .NRF52840 } },
                    .chip = .{
                        .name = "nrf52840",
                        .url = "https://www.nordicsemi.com/products/nrf52840",
                        .register_definition = .{
                            .svd = nrfx.path("bsp/stable/mdk/nrf52/nrf52840/nrf52840.svd"),
                        },
                        .memory_regions = &.{
                            .{ .tag = .flash, .offset = 0x00027000, .length = 0xED000 - 0x27000, .access = .rx },
                            .{ .tag = .ram, .offset = 0x20000010, .length = 0x40000 - 0x10, .access = .rwx },
                        },
                        .patch_files = nrf52840_patches,
                    },
                    .board = .{
                        .name = "XIAO nRF52840 Sense",
                        .url = "https://wiki.seeedstudio.com/XIAO_BLE",
                        .root_source_file = b.path("src/boards/xiao_nrf52840_sense.zig"),
                    },
                }),
            },
            .adafruit = .{
                // S140 v6 applications start at 0x26000. The bootloader that the
                // board ships with silently skips UF2 blocks from 0xAD000 on (README.md),
                // so the linker refuses an image that reaches that far. Reserve MBR and
                // breadcrumb RAM as on XIAO.
                .circuit_playground_bluefruit = chip_nrf52840.derive(.{
                    .preferred_binary_format = .{ .uf2 = .{ .family_id = .NRF52840 } },
                    .chip = .{
                        .name = "nrf52840",
                        .url = "https://www.nordicsemi.com/products/nrf52840",
                        .register_definition = .{
                            .svd = nrfx.path("bsp/stable/mdk/nrf52/nrf52840/nrf52840.svd"),
                        },
                        .memory_regions = &.{
                            .{ .tag = .flash, .offset = 0x00026000, .length = 0xAD000 - 0x26000, .access = .rx },
                            .{ .tag = .ram, .offset = 0x20000010, .length = 0x40000 - 0x10, .access = .rwx },
                        },
                        .patch_files = nrf52840_patches,
                    },
                    .board = .{
                        .name = "Adafruit Circuit Playground Bluefruit",
                        .url = "https://www.adafruit.com/product/4333",
                        .root_source_file = b.path("src/boards/circuit_playground_bluefruit.zig"),
                    },
                }),
            },
        },
    };
}

/// Derive an nRF52840 target with the SoftDevice Controller and MPSL bindings.
/// Return null when Zig needs another configuration pass to fetch the lazy dependencies.
pub fn with_ble(_: Self, target: *const microzig.Target) ?*const microzig.Target {
    const b = target.dep.builder;
    if (!std.mem.eql(u8, target.chip.name, "nrf52840") or target.zig_target.abi != .eabihf)
        @panic("with_ble requires an nRF52840 eabihf target");

    var hal = target.hal orelse @panic("with_ble requires the nRF52840 HAL");
    const nrf_sdc = ble_bindings(b, b.resolveTargetQuery(target.zig_target)) catch return null;
    const imports = b.allocator.alloc(std.Build.Module.Import, hal.imports.len + 1) catch @panic("out of memory");
    @memcpy(imports[0..hal.imports.len], hal.imports);
    imports[hal.imports.len] = .{ .name = "nrf_sdc", .module = nrf_sdc };
    hal.imports = imports;
    return target.derive(.{ .hal = hal });
}

/// The Nordic archives `with_ble` links, relative to sdk-nrfxlib. The directory
/// must match the float ABI of `nrf52_target`: the linker does not check it.
const ble_archive_paths = [_][]const u8{
    "softdevice_controller/lib/nrf52/hard-float/libsoftdevice_controller_multirole.a",
    "mpsl/lib/nrf52/hard-float/libmpsl.a",
    // SDC references the protocol FEM API even on boards without an external FEM.
    "mpsl/fem/common/lib/nrf52/hard-float/libmpsl_fem_common.a",
};

/// The Nordic archives `with_ble` links, for checks on their build attributes.
/// Return null when Zig needs another configuration pass to fetch the lazy dependency.
pub fn ble_archives(_: Self, target: *const microzig.Target) ?[ble_archive_paths.len]std.Build.LazyPath {
    const nrfxlib = target.dep.builder.lazyDependency("sdk-nrfxlib", .{}) orelse return null;
    var archives: [ble_archive_paths.len]std.Build.LazyPath = undefined;
    for (&archives, ble_archive_paths) |*archive, sub_path| archive.* = nrfxlib.path(sub_path);
    return archives;
}

fn ble_bindings(b: *std.Build, target: std.Build.ResolvedTarget) error{LazyDependencyNeeded}!*std.Build.Module {
    const sdk = b.lazyDependency("sdk-nrfxlib", .{});
    const nrfx = b.lazyDependency("nrfx-ble", .{});
    const cmsis = b.lazyDependency("cmsis", .{});
    const libc = b.lazyDependency("foundationlibc", .{}) orelse return error.LazyDependencyNeeded;

    const nrfxlib = sdk orelse return error.LazyDependencyNeeded;
    const mdk = nrfx orelse return error.LazyDependencyNeeded;
    const cmsis_core = cmsis orelse return error.LazyDependencyNeeded;

    const headers = b.path("src/hal/radio/ble");
    const translate = b.addTranslateC(.{
        .root_source_file = headers.path(b, "nrf_sdc.h"),
        .target = target,
        .optimize = .Debug,
        .link_libc = false,
    });
    translate.addIncludePath(headers);
    translate.addIncludePath(libc.path("include"));
    translate.addIncludePath(cmsis_core.path("CMSIS/Core/Include"));
    translate.addIncludePath(mdk.path(""));
    translate.addIncludePath(mdk.path("templates"));
    translate.addIncludePath(mdk.path("bsp/stable"));
    translate.addIncludePath(mdk.path("bsp/stable/mdk"));
    translate.addIncludePath(mdk.path("bsp/stable/soc"));
    translate.addIncludePath(nrfxlib.path("mpsl/include"));
    translate.addIncludePath(nrfxlib.path("softdevice_controller/include"));

    const bindings = translate.createModule();
    for (ble_archive_paths) |sub_path| {
        const archive = nrfxlib.path(sub_path);
        b.dependOnFileMetadata(archive);
        const root = nrfxlib.builder.root.root_dir;
        root.handle.access(b.graph.io, sub_path, .{ .read = true }) catch |err|
            std.debug.panic("cannot read BLE archive {s}/{s}: {t}", .{ root.path orelse ".", sub_path, err });
        bindings.addObjectFile(archive);
    }
    return bindings;
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const target = b.standardTargetOptions(.{});

    const usb_core = b.createModule(.{
        .root_source_file = b.path("../../../core/src/microzig.zig"),
        .target = b.graph.host,
    });
    const usb_test_microzig = b.createModule(.{
        .root_source_file = b.path("src/usb_test_microzig.zig"),
        .imports = &.{.{ .name = "usb", .module = usb_core }},
    });
    const nrfx = b.dependencyLazy("nrfx", .{}) catch return;
    const internals = b.dependency("microzig/build-internals", .{});
    const regz = internals.builder.dependency("regz", .{ .optimize = .safe }).artifact("regz");
    const generate = b.addRunArtifact(regz);
    generate.addArgs(&.{ "--format", "svd", "--output_path" });
    const chips = generate.addOutputDirectoryArg2("chips", .{});
    for ([_][]const u8{ "patches/nrf528xx.zon", "patches/nrf52840.zon" }) |patch| {
        generate.addArg("--patch_path");
        generate.addFileArg2(b.path(patch), .{});
    }
    generate.addFileArg2(nrfx.path("bsp/stable/mdk/nrf52/nrf52840/nrf52840.svd"), .{});
    const serial_mmio = b.createModule(.{
        .root_source_file = b.path("src/hal/serial_test_mmio.zig"),
    });
    const serial_chip = b.createModule(.{
        .root_source_file = chips.path(b, "nrf52840.zig"),
        .imports = &.{.{ .name = "microzig", .module = serial_mmio }},
    });
    const serial_drivers = b.createModule(.{
        .root_source_file = b.path("../../../drivers/src/root.zig"),
    });
    const driver_options = b.addOptions();
    driver_options.addOption(bool, "asserts", true);
    serial_drivers.addOptions("config", driver_options);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "microzig", .module = usb_test_microzig },
                .{ .name = "nrf5x_build_options", .module = hal_build_options(b, true) },
                .{ .name = "serial_chip", .module = serial_chip },
                .{ .name = "serial_drivers", .module = serial_drivers },
                .{ .name = "serial_core", .module = usb_core },
                .{ .name = "serial_test_mmio", .module = serial_mmio },
            },
        }),
    });

    const unit_tests_run = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run platform agnostic unit tests");
    test_step.dependOn(&unit_tests_run.step);
    const test_spinel = b.option(bool, "test-spinel", "Configure the host fixtures that depend on OpenThread") orelse false;
    const spinel_step = if (test_spinel) b.step("test-spinel", "Run Nordic host Spinel fixtures") else null;
    add_radio_tests(b, test_step, optimize, spinel_step);
    add_output_tests(b, test_step, optimize, chips, serial_drivers);

    const time_tests = b.addTest(.{
        .name = "time",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/time_test.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{.{ .name = "drivers", .module = serial_drivers }},
        }),
    });
    time_tests.root_module.addImport("microzig", time_tests.root_module);
    test_step.dependOn(&b.addRunArtifact(time_tests).step);

    if (b.pkg_hash.len == 0) {
        // Zig configures package graphs before selecting steps. Resolve
        // OpenThread in a child build only when the host test step runs.
        if (!test_spinel) {
            const spinel = b.addSystemCommand(&.{
                b.graph.zig_exe,                                "build", "test-spinel", "-Dtest-spinel=true",
                b.fmt("-Doptimize={s}", .{@tagName(optimize)}),
            });
            spinel.setCwd(b.path(""));
            test_step.dependOn(&spinel.step);
        }
        add_ble_host_tests(b, test_step, optimize);
        const bindings_test = b.step("test-ble-bindings", "Check the translated nRF52840 BLE bindings");
        // Zig selects steps after configuring the build graph. An explicit option
        // lets the test resolve packages with the caller's cache and offline settings.
        const configure_bindings = b.option(bool, "configure-ble-bindings-test", "Resolve BLE dependencies for test-ble-bindings") orelse false;
        if (configure_bindings) {
            add_ble_bindings_test(b, bindings_test);
        } else {
            const missing_option = b.addFail("Run zig build test-ble-bindings -Dconfigure-ble-bindings-test=true");
            bindings_test.dependOn(&missing_option.step);
        }
    }

    const cc310_tests = b.addRunArtifact(b.addTest(.{
        .name = "cc310",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/cc310_tests.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    }));
    cc310_tests.stdio = .inherit;
    test_step.dependOn(&cc310_tests.step);

    const p256_job_tests = b.addTest(.{ .name = "p256_job", .root_module = b.createModule(.{
        .root_source_file = b.path("src/hal/radio/ble/p256_job.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    const p256_job_tests_run = b.addRunArtifact(p256_job_tests);
    // Use the standalone runner so the gate reports each P-256 test by name.
    p256_job_tests_run.stdio = .inherit;
    test_step.dependOn(&p256_job_tests_run.step);
}

/// The output drivers run against models of their peripherals.
fn add_output_tests(
    b: *std.Build,
    test_step: *std.Build.Step,
    optimize: std.builtin.OptimizeMode,
    chips: std.Build.LazyPath,
    drivers: *std.Build.Module,
) void {
    const core = b.createModule(.{
        .root_source_file = b.path("src/output_test_microzig.zig"),
        .imports = &.{.{ .name = "drivers", .module = drivers }},
    });
    core.addImport("registers", b.createModule(.{
        .root_source_file = chips.path(b, "nrf52840.zig"),
        .imports = &.{.{ .name = "microzig", .module = core }},
    }));
    const tests = b.addRunArtifact(b.addTest(.{
        .name = "outputs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/output_tests.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "microzig", .module = core },
                .{ .name = "nrf5x_build_options", .module = hal_build_options(b, false) },
            },
        }),
        .filters = &.{
            "pwm audio:",
            "touch:",
            "ws2812:",
        },
    }));
    tests.stdio = .inherit;
    test_step.dependOn(&tests.step);
}

fn add_ble_host_tests(b: *std.Build, test_step: *std.Build.Step, optimize: std.builtin.OptimizeMode) void {
    const host_config = b.addOptions();
    host_config.addOption(bool, "asserts", true);
    const host_drivers = b.createModule(.{
        .root_source_file = b.path("../../../drivers/src/root.zig"),
        .imports = &.{.{ .name = "config", .module = host_config.createModule() }},
    });
    const host_microzig = b.createModule(.{
        .root_source_file = b.path("src/hal/radio/ble/host_microzig.zig"),
        .imports = &.{.{ .name = "drivers", .module = host_drivers }},
    });
    const glue = b.createModule(.{
        .root_source_file = b.path("src/hal.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "microzig", .module = host_microzig },
            .{ .name = "nrf5x_build_options", .module = hal_build_options(b, false) },
        },
    });
    const glue_tests = b.addRunArtifact(b.addTest(.{
        .name = "ble_glue",
        .root_module = glue,
        .filters = &.{ "ble:", "identity:", "ppi:" },
    }));
    glue_tests.stdio = .inherit;
    test_step.dependOn(&glue_tests.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "ble_glue_observing",
        .root_module = glue,
        .filters = &.{"ble: reply slot is returned before sdc_hci_get"},
        .test_runner = .{ .path = b.path("src/hal/radio/ble/observation_test_runner.zig"), .mode = .simple },
    })).step);

    const hci = b.createModule(.{
        .root_source_file = b.path("src/hal/radio/ble/hci_command.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    hci.addAnonymousImport("ble_host_source", .{
        .root_source_file = b.path("../../../drivers/src/ble/host.zig"),
    });
    const hci_tests = b.addRunArtifact(b.addTest(.{ .name = "hci_command", .root_module = hci }));
    hci_tests.stdio = .inherit;
    test_step.dependOn(&hci_tests.step);

    const memory_tests = b.addRunArtifact(b.addTest(.{
        .name = "memory",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/radio/ble/memory.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    }));
    memory_tests.stdio = .inherit;
    test_step.dependOn(&memory_tests.step);

    const crypto_tests = b.createModule(.{
        .root_source_file = b.path("src/hal/radio/ble/crypto.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const crypto_test_microzig = b.createModule(.{
        .root_source_file = b.addWriteFiles().add("crypto_test_microzig.zig",
            \\pub const drivers = struct {
            \\    pub const base = struct {
            \\        pub const SMP_Crypto = @import("smp_crypto");
            \\    };
            \\};
        ),
    });
    crypto_test_microzig.addAnonymousImport("smp_crypto", .{
        .root_source_file = b.path("../../../drivers/src/base/SMP_Crypto.zig"),
    });
    crypto_tests.addImport("microzig", crypto_test_microzig);
    const crypto_tests_run = b.addRunArtifact(b.addTest(.{
        .name = "ble_crypto",
        .root_module = crypto_tests,
        .filters = &.{ "entropy:", "crypto:" },
    }));
    crypto_tests_run.stdio = .inherit;
    test_step.dependOn(&crypto_tests_run.step);
}

fn add_ble_bindings_test(b: *std.Build, test_step: *std.Build.Step) void {
    const target = b.resolveTargetQuery(nrf52_target);
    const bindings = ble_bindings(b, target) catch return;
    const hci = b.createModule(.{
        .root_source_file = b.path("src/hal/radio/ble/hci_command.zig"),
        .imports = &.{.{ .name = "nrf_sdc", .module = bindings }},
    });
    const memory = b.createModule(.{
        .root_source_file = b.path("src/hal/radio/ble/memory.zig"),
        .imports = &.{.{ .name = "nrf_sdc", .module = bindings }},
    });
    const source = b.addWriteFiles().add("nrf_sdc_test.zig",
        \\const std = @import("std");
        \\const nrf_sdc = @import("nrf_sdc");
        \\const hci_command = @import("hci_command");
        \\const memory = @import("memory");
        \\test "nrf_sdc: pinned pool bound matches the translated macros" {
        \\    comptime std.debug.assert(memory.pool_size == 3778);
        \\}
        \\test "nrf_sdc: HCI dispatcher compiles against the translated functions" {
        \\    var event: [hci_command.max_event_size]u8 = undefined;
        \\    _ = try hci_command.dispatch(&.{ 0x03, 0x0c, 0 }, &event);
        \\}
        \\test "nrf_sdc: translated module declares mpsl_init, sdc_enable and the SDC_MEM_* macros" {
        \\    comptime {
        \\        _ = @typeInfo(@TypeOf(nrf_sdc.mpsl_init)).@"fn";
        \\        _ = @typeInfo(@TypeOf(nrf_sdc.sdc_enable)).@"fn";
        \\        std.debug.assert(nrf_sdc.SDC_MEM_PER_CENTRAL_LINK(27, 27, 2, 2) > 0);
        \\        std.debug.assert(nrf_sdc.SDC_MEM_PER_PERIPHERAL_LINK(27, 27, 2, 2) > 0);
        \\        std.debug.assert(nrf_sdc.SDC_MEM_CENTRAL_LINKS_SHARED > 0);
        \\        std.debug.assert(nrf_sdc.SDC_MEM_PERIPHERAL_LINKS_SHARED > 0);
        \\        std.debug.assert(nrf_sdc.SDC_MEM_PER_ADV_SET(31) > 0);
        \\        std.debug.assert(nrf_sdc.SDC_MEM_SCAN(1) > 0);
        \\        std.debug.assert(nrf_sdc.SDC_MEM_INITIATOR > 0);
        \\        std.debug.assert(nrf_sdc.SDC_MEM_FAL(1) > 0);
        \\    }
        \\}
        \\test "nrf_sdc: entropy registration, reserved PPI channels, clock and temperature bindings" {
        \\    comptime {
        \\        const register_entropy: fn ([*c]const nrf_sdc.sdc_rand_source_t) callconv(.c) i32 = nrf_sdc.sdc_rand_source_register;
        \\        _ = register_entropy;
        \\        std.debug.assert(nrf_sdc.SDC_PPI_CHANNELS_USED_MASK != 0);
        \\        _ = @TypeOf(nrf_sdc.mpsl_clock_hfclk_latency_set);
        \\        _ = @TypeOf(nrf_sdc.mpsl_clock_hfclk_src_request);
        \\        _ = @TypeOf(nrf_sdc.mpsl_clock_hfclk_src_is_running);
        \\        _ = @TypeOf(nrf_sdc.mpsl_temperature_get);
        \\    }
        \\}
        \\test "nrf_sdc: vendor HCI static-address command and return type" {
        \\    comptime {
        \\        const Return = nrf_sdc.sdc_hci_cmd_vs_zephyr_read_static_addresses_return_t;
        \\        const read_addresses: fn ([*c]Return) callconv(.c) u8 = nrf_sdc.sdc_hci_cmd_vs_zephyr_read_static_addresses;
        \\        _ = read_addresses;
        \\        std.debug.assert(@sizeOf(Return) == 1 and @alignOf(Return) == 1);
        \\    }
        \\}
    );
    const tests = b.addTest(.{
        .name = "nrf-sdc-bindings",
        .root_module = b.createModule(.{
            .root_source_file = source,
            .target = target,
            .imports = &.{
                .{ .name = "nrf_sdc", .module = bindings },
                .{ .name = "hci_command", .module = hci },
                .{ .name = "memory", .module = memory },
            },
        }),
        .emit_object = true,
    });
    test_step.dependOn(&tests.step);
}

fn add_radio_tests(b: *std.Build, test_step: *std.Build.Step, optimize: std.builtin.OptimizeMode, spinel_step: ?*std.Build.Step) void {
    const nrfx = b.dependencyLazy("nrfx", .{}) catch return;
    const regz = b.dependencyLazy("regz", .{ .optimize = .safe }) catch return;
    const generate = b.addRunArtifact(regz.artifact("regz"));
    generate.addArgs(&.{ "--format", "svd", "--output_path" });
    const chips = generate.addOutputDirectoryArg2("chips", .{});
    for ([_][]const u8{ "patches/nrf528xx.zon", "patches/nrf52840.zon" }) |patch| {
        generate.addArg("--patch_path");
        generate.addFileArg2(b.path(patch), .{});
    }
    generate.addFileArg2(nrfx.path("bsp/stable/mdk/nrf52/nrf52840/nrf52840.svd"), .{});

    const receive_contract = b.createModule(.{
        .root_source_file = b.path("../../../modules/openthread/test/receive_contract.zig"),
        .target = b.graph.host,
    });
    const radio_drivers = b.createModule(.{
        .root_source_file = b.path("../../../drivers/src/root.zig"),
        .target = b.graph.host,
    });
    const config = b.addOptions();
    config.addOption(bool, "asserts", true);
    radio_drivers.addOptions("config", config);
    for ([_]struct { coex: bool, enhanced: bool }{
        .{ .coex = false, .enhanced = false },
        .{ .coex = true, .enhanced = false },
        .{ .coex = false, .enhanced = true },
        .{ .coex = true, .enhanced = true },
    }) |profile| {
        const coex = profile.coex;
        const options = b.addOptions();
        options.addOption(bool, "coex", coex);
        options.addOption(bool, "enhanced", profile.enhanced);
        const bindings = b.createModule(.{
            .root_source_file = b.path("src/hal/radio/ieee802154_coex_fake.zig"),
            .target = b.graph.host,
        });
        const core = b.createModule(.{
            .root_source_file = b.path("src/radio_test_microzig.zig"),
            .target = b.graph.host,
            .imports = &.{
                .{ .name = "radio_drivers", .module = radio_drivers },
                .{ .name = "radio_test_options", .module = options.createModule() },
                .{ .name = "nrf5x_build_options", .module = hal_build_options(b, false) },
                .{ .name = "fake_mpsl", .module = bindings },
            },
        });
        // A separate register module gives each test configuration its own MMIO shim.
        const fixture_registers = b.createModule(.{
            .root_source_file = chips.path(b, "nrf52840.zig"),
            .target = b.graph.host,
        });
        core.addImport("registers", fixture_registers);
        fixture_registers.addImport("microzig", core);
        core.addImport("microzig", core);
        const fixture = b.createModule(.{
            .root_source_file = b.path("src/hal/radio/ieee802154.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "microzig", .module = core },
                .{ .name = "receive_contract", .module = receive_contract },
                .{ .name = "nrf_sdc", .module = bindings },
            },
        });
        const tests = b.addTest(.{
            .root_module = fixture,
            .filters = if (coex) &.{ "coex driver:", "enhanced coex:" } else &.{},
        });
        const run = b.addRunArtifact(tests);
        if (coex) run.stdio = .inherit;
        test_step.dependOn(&run.step);
        if (profile.enhanced) if (spinel_step) |step| {
            const ot_dep = b.dependencyLazy("openthread", .{
                .role = .rcp,
                .target = b.graph.host,
                .optimize = optimize,
                .test_profile = @as(u8, if (coex) 2 else 1),
            }) catch return;
            const ot = ot_dep.module("openthread");
            ot.addImport("microzig", core);
            const uart_fixture = b.createModule(.{
                .root_source_file = b.path("../../../examples/nordic/nrf5x/src/openthread_rcp_uart.zig"),
                .target = b.graph.host,
            });
            uart_fixture.addAnonymousImport("spinel_uart", .{ .root_source_file = b.path("../../../examples/shared/spinel_uart.zig") });
            const contract_test = b.addTest(.{
                .root_module = b.createModule(.{
                    .root_source_file = ot_dep.path("test/rcp_tests.zig"),
                    .target = b.graph.host,
                    .optimize = optimize,
                    .imports = &.{
                        .{ .name = "openthread", .module = ot },
                        .{ .name = "microzig", .module = core },
                        .{ .name = "nordic_fixture", .module = fixture },
                        .{ .name = "uart_fixture", .module = uart_fixture },
                        .{ .name = "receive_contract", .module = receive_contract },
                    },
                }),
                .filters = &.{"Nordic Spinel fault and session traces"},
            });
            step.dependOn(&b.addRunArtifact(contract_test).step);
        };
    }
}
