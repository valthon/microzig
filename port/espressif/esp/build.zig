const std = @import("std");
const Import = std.Build.Module.Import;
const microzig = @import("microzig/build-internals");

const Self = @This();
pub const P4_Revision = @import("src/hal/p4_revision.zig").Family;
pub const ieee802154_stacks = @import("src/hal/radio/ieee802154/stacks.zig");
const h2_runtime_rom = "ld/esp32_h2/runtime_rom.ld";

/// The factory app slot of ESP-IDF's partitions_singleapp.csv, which the
/// image-boot targets package for. elf2image fails a build whose image does
/// not fit. Use with_app_partition_size for another slot size.
pub const default_app_partition_size: u32 = 1024 * 1024;

chips: struct {
    esp32_c3: *const microzig.Target,
    esp32_c3_direct_boot: *const microzig.Target,
    esp32_c3_flashless: *const microzig.Target,
    esp32_c6: *const microzig.Target,
    esp32_h2: *const microzig.Target,
    esp32_s31: *const microzig.Target,
    esp32_p4: *const microzig.Target,
    esp32_p4_v1: *const microzig.Target,
    esp32_c6_lp: *const microzig.Target,
    esp32_c6_lp_bench: *const microzig.Target,
    esp32_c6_direct_boot: *const microzig.Target,
    esp32_c6_flashless: *const microzig.Target,
},

boards: struct {
    espressif: struct {
        esp32_p4_function_ev_board: *const microzig.Target,
        esp32_p4_function_ev_board_v1: *const microzig.Target,
    },
    waveshare: struct {
        esp32_s31_zero: *const microzig.Target,
    },
    seeedstudio: struct {
        xiao_esp32_c6: *const microzig.Target,
    },
},

pub fn init(dep: *std.Build.Dependency) ?Self {
    const b = dep.builder;

    const esp32_c3_zig_target: std.Target.Query = .{
        .cpu_arch = .riscv32,
        .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
        .cpu_features_add = std.Target.riscv.featureSet(&.{
            .c,
            .m,
            .zicsr,
            .zifencei,
        }),
        .os_tag = .freestanding,
        .abi = .eabi,
    };

    const interrupt_encoding = b.createModule(.{
        .root_source_file = b.path("src/hal/interrupt_encoding.zig"),
    });

    const shared_registers = b.createModule(.{
        .root_source_file = b.path("src/shared_registers.zig"),
    });

    // The C6 HP core and the H2 core share RV32IMAC (ESP32-H2 TRM v1.2 §1.2).
    const esp_rv32imac_target: std.Target.Query = .{
        .cpu_arch = .riscv32,
        .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
        .cpu_features_add = std.Target.riscv.featureSet(&.{
            .a,
            .c,
            .m,
            .zicsr,
            .zifencei,
        }),
        .os_tag = .freestanding,
        .abi = .eabi,
    };

    const riscv32_common_dep = b.dependency("microzig/modules/riscv32-common", .{});
    const riscv32_common_mod = riscv32_common_dep.module("riscv32-common");
    const rtt = b.dependency("microzig/modules/rtt", .{}).module("rtt");
    const esp_cpu_imports: ESP_CPU_Imports = .{
        .riscv32_common = riscv32_common_mod,
        .rtt = rtt,
        .shared_registers = shared_registers,
        .interrupt_encoding = interrupt_encoding,
    };

    const esp_image_dep = b.dependency("microzig/tools/esp-image", .{});
    const esp_image_mod = esp_image_dep.module("esp_image");

    // hal/ecc.zig's blinded multiplication on the C6 and H2, at ReleaseFast whatever the image's
    // optimize mode: Gate G1 holds for that build (modules/p256-ct).
    const p256_ct_mod = b.dependency("p256_ct", .{
        .target = b.resolveTargetQuery(esp_rv32imac_target),
        .optimize = .fast,
    }).module("p256_ct");

    const esp_wifi_sys_dep = b.lazyDependency("esp-wifi-sys", .{}) orelse return null;
    const esp_wifi_driver_mod = make_esp_wifi_driver_module(b, esp_wifi_sys_dep, "esp32c3", esp32_c3_zig_target);

    const esp32_c6_wifi_driver_mod = make_esp_wifi_driver_module(b, esp_wifi_sys_dep, "esp32c6", esp_rv32imac_target);

    const chip_esp32_c3: microzig.Target = .{
        .dep = dep,
        .preferred_binary_format = .{ .esp = .{
            .chip_id = .esp32_c3,
            .app_partition_size = default_app_partition_size,
            .flash_mode = .dio,
            .flash_size = .@"4mb",
            .flash_freq = .@"40m",
        } },
        .zig_target = esp32_c3_zig_target,
        .cpu = .{
            .name = "esp_riscv",
            .root_source_file = b.path("src/cpus/esp_riscv.zig"),
            .imports = esp_cpu_imports.for_chip(b, .esp32_c3, .image),
        },
        .chip = .{
            .name = "ESP32-C3",
            .url = "https://www.espressif.com/en/products/socs/esp32-c3",
            .register_definition = .{ .svd = b.path("src/chips/ESP32-C3.svd") },
            .patch_files = &.{b.path("patches/esp32_c3.zon")},
            .memory_regions = &.{
                .{ .name = "IROM", .offset = 0x4200_0000, .length = 0x0080_0000, .access = .rx },
                .{ .name = "DROM", .offset = 0x3C00_0000, .length = 0x0080_0000, .access = .r },
                .{ .name = "IRAM", .offset = 0x4037C000 + 0x4000, .length = 313 * 1024, .access = .x },
                // tag for stack
                .{ .name = "DRAM", .tag = .ram, .offset = 0x3FC7C000 + 0x4000, .length = 313 * 1024, .access = .rw },
            },
        },
        .hal = .{
            .root_source_file = b.path("src/hal.zig"),
            .imports = b.allocator.dupe(std.Build.Module.Import, &.{
                .{ .name = "shared-registers", .module = shared_registers },
                .{
                    .name = "interrupt-encoding",
                    .module = interrupt_encoding,
                },
                .{
                    .name = "esp_image",
                    .module = esp_image_mod,
                },
                .{
                    .name = "esp-wifi-driver",
                    .module = esp_wifi_driver_mod,
                },
            }) catch @panic("OOM"),
        },
        .linker_script = .{
            .generate = .memory_regions,
            .file = generate_linker_script(
                dep,
                "final.ld",
                &.{
                    b.path("ld/esp32_c3/image_boot_sections.ld"),
                    b.path("ld/esp32_c3/no_retained.ld"),
                    b.path("ld/esp32_c3/common_sections.ld"),
                    b.path("ld/esp32_c3/rom_functions.ld"),
                },
            ),
        },
    };

    const c6_image_scripts = [_]std.Build.LazyPath{
        b.path("ld/esp32_c6/image_boot_sections.ld"),
        b.path("ld/esp32_c6/rom_functions.ld"),
        b.path("ld/esp32_c6/esp32c6.rom.libc.ld"),
        b.path("ld/esp32_c6/esp32c6.rom.libc-suboptimal_for_misaligned_mem.ld"),
        b.path("ld/esp32_c6/radio_rom_functions.ld"),
        b.path("ld/esp32_c6/radio_rom_shared_functions.ld"),
    };
    const c6_rom_reset = b.path("ld/esp32_c6/rom_reset.ld");
    const chip_esp32_c6: microzig.Target = .{
        .dep = dep,
        .preferred_binary_format = .{ .esp = .{
            .chip_id = .esp32_c6,
            .app_partition_size = default_app_partition_size,
            .flash_mode = .dio,
            .flash_size = .@"4mb",
            .flash_freq = .@"40m",
        } },
        .zig_target = esp_rv32imac_target,
        .cpu = .{
            .name = "esp_riscv",
            .root_source_file = b.path("src/cpus/esp_riscv.zig"),
            .imports = esp_cpu_imports.for_chip(b, .esp32_c6, .image),
        },
        .chip = .{
            .name = "ESP32-C6",
            .url = "https://www.espressif.com/en/products/socs/esp32-c6",
            .register_definition = .{ .svd = b.path("src/chips/ESP32-C6.svd") },
            .patch_files = &.{b.path("patches/esp32_c6.zon")},
            .memory_regions = &.{
                // The instruction and the data view of the flash share one address space on this
                // chip, both start at 0x42000000.
                .{ .name = "IROM", .offset = 0x4200_0000, .length = 0x0080_0000, .access = .rx },
                .{ .name = "DROM", .offset = 0x4200_0000, .length = 0x0080_0000, .access = .r },
                // Same for the 512 KiB of HP SRAM. Everything from 0x4086E610 up is taken by the
                // rom: shared download buffers, the rom stack and the rom .bss/.data.
                .{ .name = "IRAM", .offset = 0x4080_0000, .length = 0x4086_E610 - 0x4080_0000, .access = .x },
                // tag for stack
                .{ .name = "DRAM", .tag = .ram, .offset = 0x4080_0000, .length = 0x4086_E610 - 0x4080_0000, .access = .rw },
            },
        },
        .hal = .{
            .root_source_file = b.path("src/hal.zig"),
            .imports = b.allocator.dupe(std.Build.Module.Import, &.{
                .{ .name = "shared-registers", .module = shared_registers },
                .{
                    .name = "interrupt-encoding",
                    .module = interrupt_encoding,
                },
                .{
                    .name = "esp_image",
                    .module = esp_image_mod,
                },
                .{
                    .name = "esp-wifi-driver",
                    .module = esp32_c6_wifi_driver_mod,
                },
                .{ .name = "p256_ct", .module = p256_ct_mod },
            }) catch @panic("OOM"),
        },
        .linker_script = .{
            .generate = .memory_regions,
            .file = generate_linker_script(
                dep,
                "final.ld",
                &(c6_image_scripts ++ .{c6_rom_reset}),
            ),
        },
    };

    // Attach the archives independently of the HAL's ABI declarations and callbacks.
    const h2_blobs = b.createModule(.{
        .root_source_file = b.addWriteFiles().add("h2_radio_archives.zig", ""),
        .target = b.resolveTargetQuery(esp_rv32imac_target),
    });
    h2_blobs.addObjectFile(esp_wifi_sys_dep.path("esp-wifi-sys-esp32h2/libs/libphy.a"));
    h2_blobs.addObjectFile(esp_wifi_sys_dep.path("esp-wifi-sys-esp32h2/libs/libcoexist.a"));
    // The PHY archive's diagnostics use sprintf from this companion archive.
    h2_blobs.addObjectFile(esp_wifi_sys_dep.path("esp-wifi-sys-esp32h2/libs/libprintf.a"));

    const chip_esp32_h2: microzig.Target = .{
        .dep = dep,
        .preferred_binary_format = .{
            .esp = .{
                .chip_id = .esp32_h2,
                .app_partition_size = default_app_partition_size,
                .flash_mode = .dio,
                .flash_size = .@"2mb",
                // ESP-IDF v6.1.1 bootloader_support/include/esp_app_format.h:
                // code 0 divides the H2 flash clock source by two.
                .flash_freq = .@"32m",
            },
        },
        .zig_target = esp_rv32imac_target,
        .cpu = .{
            .name = "esp_riscv",
            .root_source_file = b.path("src/cpus/esp_riscv.zig"),
            .imports = esp_cpu_imports.for_chip(b, .esp32_h2, .image),
        },
        .chip = .{
            .name = "ESP32-H2",
            .url = "https://www.espressif.com/en/products/socs/esp32-h2",
            .register_definition = .{ .svd = b.path("src/chips/ESP32-H2.svd") },
            .patch_files = &.{b.path("patches/esp32_h2.zon")},
            .memory_regions = &.{
                // ESP-IDF v6.1.1 components/esp_system/ld/esp32h2/memory.ld.in.
                // Keep the second-stage bootloader's loader region above SRAM_SEG_END.
                .{ .name = "IROM", .offset = 0x4200_0000, .length = 0x0100_0000, .access = .rx },
                .{ .name = "IRAM", .tag = .ram, .offset = 0x4080_0000, .length = 0x4083_EFD0 - 0x4080_0000, .access = .rwx },
            },
        },
        .hal = .{
            .root_source_file = b.path("src/hal.zig"),
            .imports = b.allocator.dupe(std.Build.Module.Import, &.{
                .{ .name = "shared-registers", .module = shared_registers },
                .{
                    .name = "interrupt-encoding",
                    .module = interrupt_encoding,
                },
                .{
                    .name = "esp_image",
                    .module = esp_image_mod,
                },
                .{ .name = "esp-h2-radio-blobs", .module = h2_blobs },
                .{ .name = "p256_ct", .module = p256_ct_mod },
            }) catch @panic("OOM"),
        },
        .linker_script = .{
            .generate = .memory_regions,
            .file = generate_linker_script(
                dep,
                "final.ld",
                &.{
                    // IDF v6.1.1 esp_system/ld/esp32h2/memory.ld.in uses
                    // the same unified IROM/DROM and IRAM/DRAM layout as C6.
                    b.path("ld/esp32_c6/image_boot_sections.ld"),
                    b.path("ld/esp32_h2/rom_functions.ld"),
                    b.path(h2_runtime_rom),
                },
            ),
        },
    };

    const chip_esp32_s31: microzig.Target = .{
        .dep = dep,
        .preferred_binary_format = .{ .esp = .{
            .chip_id = .esp32_s31,
            .app_partition_size = default_app_partition_size,
            .flash_mode = .dio,
            .flash_size = .@"16mb",
            .flash_freq = .@"80m",
        } },
        .zig_target = .{
            .cpu_arch = .riscv32,
            .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
            // ESP32-S31 Datasheet v0.6 §4.1.1.1. Keep Zcmp disabled per esp-hal
            // metadata (cpu_has_zcmp_workaround). The F extension selects ilp32f.
            .cpu_features_add = std.Target.riscv.featureSet(&.{ .m, .a, .f, .c, .zicsr, .zifencei, .b, .zcb }),
            .os_tag = .freestanding,
            .abi = .eabi,
        },
        .cpu = .{
            .name = "esp_riscv",
            .root_source_file = b.path("src/cpus/esp_riscv.zig"),
            .imports = esp_cpu_imports.for_chip(b, .esp32_s31, .image),
        },
        .chip = .{
            .name = "ESP32-S31",
            .url = "https://www.espressif.com/en/products/socs/esp32-s31",
            .register_definition = .{ .svd = b.path("src/chips/ESP32-S31.svd") },
            .patch_files = &.{b.path("patches/esp32_s31.zon")},
            .memory_regions = &.{
                // IDF v6.1.1 esp_system/ld/esp32s31/memory.ld.in and
                // bootloader/subproject/main/ld/esp32s31/bootloader.memory.ld.in.
                .{ .name = "IROM", .offset = 0x4000_0000, .length = 0x1400_0000, .access = .rx },
                .{ .name = "IRAM", .tag = .ram, .offset = 0x2F00_0000, .length = 0x6CFB0, .access = .rwx },
            },
        },
        .hal = .{
            .root_source_file = b.path("src/hal.zig"),
            .imports = b.allocator.dupe(Import, &.{
                .{ .name = "shared-registers", .module = shared_registers },
                .{ .name = "interrupt-encoding", .module = interrupt_encoding },
                .{ .name = "esp_image", .module = esp_image_mod },
                .{ .name = "riscv32-common", .module = riscv32_common_mod },
            }) catch @panic("OOM"),
        },
        .linker_script = .{
            .generate = .memory_regions,
            .file = b.path("ld/esp32_s31/image_boot_sections.ld"),
        },
    };

    const p4 = make_p4_target(dep, esp_cpu_imports, chip_esp32_s31.hal.?, .v3);
    const p4_v1 = make_p4_target(dep, esp_cpu_imports, chip_esp32_s31.hal.?, .v1);
    var c3_ram_format = chip_esp32_c3.preferred_binary_format.?;
    c3_ram_format.esp.ram_only = true;
    var c6_ram_format = chip_esp32_c6.preferred_binary_format.?;
    c6_ram_format.esp.ram_only = true;
    const p4_board_options = b.addOptions();
    p4_board_options.addOption(bool, "uart_console", false);
    const p4_board: microzig.Board = .{
        .imports = b.allocator.dupe(std.Build.Module.Import, &.{.{ .name = "p4_board_options", .module = p4_board_options.createModule() }}) catch @panic("OOM"),
        .name = "ESP32-P4-Function-EV-Board",
        .url = "https://docs.espressif.com/projects/esp-dev-kits/en/latest/esp32p4/esp32-p4-function-ev-board/",
        .root_source_file = b.path("src/boards/esp32_p4_function_ev_board.zig"),
    };

    return .{
        .chips = .{
            .esp32_c3 = chip_esp32_c3.derive(.{}),
            .esp32_c3_direct_boot = chip_esp32_c3.derive(.{
                .preferred_binary_format = .binary,
                .cpu = .{
                    .name = "esp_riscv",
                    .root_source_file = b.path("src/cpus/esp_riscv.zig"),
                    .imports = esp_cpu_imports.for_chip(b, .esp32_c3, .direct),
                },
                .linker_script = .{
                    .generate = .memory_regions,
                    .file = generate_linker_script(
                        dep,
                        "final.ld",
                        &.{
                            b.path("ld/esp32_c3/direct_boot_sections.ld"),
                            b.path("ld/esp32_c3/no_retained.ld"),
                            b.path("ld/esp32_c3/common_sections.ld"),
                            b.path("ld/esp32_c3/rom_functions.ld"),
                        },
                    ),
                },
            }),
            .esp32_c3_flashless = chip_esp32_c3.derive(.{
                .preferred_binary_format = c3_ram_format,
                .ram_image = true,
                .linker_script = .{
                    .generate = .memory_regions,
                    .file = generate_linker_script(
                        dep,
                        "final.ld",
                        &.{
                            b.path("ld/esp32_c3/flashless_sections.ld"),
                            b.path("ld/esp32_c3/no_retained.ld"),
                            b.path("ld/esp32_c3/common_sections.ld"),
                            b.path("ld/esp32_c3/rom_functions.ld"),
                        },
                    ),
                },
            }),
            // TRM v1.2 §§3.3, 3.7.1: LP reset PC is SRAM + 0x80.
            .esp32_c6_lp = chip_esp32_c6.derive(.{
                .preferred_binary_format = .binary,
                .ram_image = true,
                .cpu = .{
                    .name = "esp_lp_riscv",
                    .root_source_file = b.path("src/cpus/esp_lp_riscv.zig"),
                },
                .hal = .{
                    .root_source_file = b.path("src/hal_lp.zig"),
                    .imports = b.allocator.dupe(Import, &.{.{
                        .name = "lp-companion-panic",
                        .module = b.createModule(.{
                            .root_source_file = b.path("src/hal/lp_companion_panic.zig"),
                            .optimize = .ReleaseSmall,
                            .omit_frame_pointer = true,
                        }),
                    }}) catch @panic("OOM"),
                },
                .chip = .{
                    .name = "ESP32-C6",
                    .register_definition = chip_esp32_c6.chip.register_definition,
                    .patch_files = chip_esp32_c6.chip.patch_files,
                    .memory_regions = &.{.{ .name = "LP_RAM", .tag = .ram, .offset = 0x5000_0000, .length = 16 * 1024, .access = .rwx }},
                },
                .linker_script = .{ .generate = .none, .file = b.path("ld/esp32_c6/lp_sections.ld") },
            }),
            .esp32_c6 = chip_esp32_c6.derive(.{}),
            // Omit the ROM reset symbols so bench code cannot redeclare them.
            .esp32_c6_lp_bench = chip_esp32_c6.derive(.{
                .linker_script = .{
                    .generate = .memory_regions,
                    .file = generate_linker_script(dep, "lp_bench.ld", &c6_image_scripts),
                },
            }),
            .esp32_h2 = chip_esp32_h2.derive(.{}),
            .esp32_s31 = chip_esp32_s31.derive(.{}),
            .esp32_p4 = p4,
            .esp32_p4_v1 = p4_v1,
            .esp32_c6_direct_boot = chip_esp32_c6.derive(.{
                .preferred_binary_format = .binary,
                .cpu = .{
                    .name = "esp_riscv",
                    .root_source_file = b.path("src/cpus/esp_riscv.zig"),
                    .imports = esp_cpu_imports.for_chip(b, .esp32_c6, .direct),
                },
                .linker_script = .{
                    .generate = .memory_regions,
                    .file = generate_linker_script(
                        dep,
                        "final.ld",
                        &.{
                            b.path("ld/esp32_c6/direct_boot_sections.ld"),
                            b.path("ld/esp32_c6/rom_functions.ld"),
                            b.path("ld/esp32_c6/esp32c6.rom.libc.ld"),
                            b.path("ld/esp32_c6/esp32c6.rom.libc-suboptimal_for_misaligned_mem.ld"),
                            b.path("ld/esp32_c6/radio_rom_functions.ld"),
                            b.path("ld/esp32_c6/radio_rom_shared_functions.ld"),
                            c6_rom_reset,
                        },
                    ),
                },
            }),
            .esp32_c6_flashless = chip_esp32_c6.derive(.{
                .preferred_binary_format = c6_ram_format,
                .ram_image = true,
                .linker_script = .{
                    .generate = .memory_regions,
                    .file = generate_linker_script(
                        dep,
                        "final.ld",
                        &.{
                            b.path("ld/esp32_c6/flashless_sections.ld"),
                            b.path("ld/esp32_c6/rom_functions.ld"),
                            b.path("ld/esp32_c6/esp32c6.rom.libc.ld"),
                            b.path("ld/esp32_c6/esp32c6.rom.libc-suboptimal_for_misaligned_mem.ld"),
                            b.path("ld/esp32_c6/radio_rom_functions.ld"),
                            b.path("ld/esp32_c6/radio_rom_shared_functions.ld"),
                            c6_rom_reset,
                        },
                    ),
                },
            }),
        },
        .boards = .{
            .espressif = .{
                .esp32_p4_function_ev_board = p4.derive(.{ .board = p4_board }),
                .esp32_p4_function_ev_board_v1 = p4_v1.derive(.{ .board = p4_board }),
            },
            .waveshare = .{
                .esp32_s31_zero = chip_esp32_s31.derive(.{ .board = .{
                    .name = "Waveshare ESP32-S31-Zero",
                    .url = "https://www.waveshare.com/wiki/ESP32-S31-Zero",
                    .root_source_file = b.path("src/boards/waveshare_esp32_s31_zero.zig"),
                } }),
            },
            .seeedstudio = .{
                .xiao_esp32_c6 = chip_esp32_c6.derive(.{
                    .board = .{
                        .name = "Seeed Studio XIAO ESP32C6",
                        .url = "https://wiki.seeedstudio.com/xiao_esp32c6_getting_started/",
                        .root_source_file = b.path("src/boards/xiao_esp32_c6.zig"),
                    },
                }),
            },
        },
    };
}

/// Package images of an image-boot target for an app slot of `size` bytes,
/// as a custom partition table defines it. elf2image still fails a build
/// whose image does not fit the slot. Apply it last, to the target that
/// with_ble or with_portable_ieee802154(_coex) returned, since those helpers
/// recognize the port's own targets.
pub fn with_app_partition_size(_: Self, target: *const microzig.Target, size: u32) *const microzig.Target {
    if (size == 0) @panic("with_app_partition_size requires a nonzero slot size");
    var format = target.preferred_binary_format orelse
        @panic("with_app_partition_size requires an ESP image-boot target");
    switch (format) {
        .esp => |*options| options.app_partition_size = size,
        else => @panic("with_app_partition_size requires an ESP image-boot target"),
    }
    return target.derive(.{ .preferred_binary_format = format });
}

/// Keep the BLE heap resident on C6 HP-core targets and H2 image-boot targets.
/// On H2, also link the controller and baseband archives.
pub fn with_ble(self: Self, target: *const microzig.Target) *const microzig.Target {
    return self.derive_ble_target(target, null);
}

pub const BleBootLayout = enum { image_boot, direct_boot, flashless };

/// Enable BLE with a custom linker script that follows the selected boot layout.
/// H2 supports only image boot. The layout must match the target's startup code.
pub fn with_ble_layout(self: Self, target: *const microzig.Target, layout: BleBootLayout) *const microzig.Target {
    return self.derive_ble_target(target, layout);
}

fn derive_ble_target(self: Self, target: *const microzig.Target, explicit_layout: ?BleBootLayout) *const microzig.Target {
    const is_h2 = std.mem.eql(u8, target.chip.name, "ESP32-H2");
    if (!is_h2 and !std.mem.eql(u8, target.chip.name, "ESP32-C6"))
        @panic("with_ble requires an ESP32-C6 or ESP32-H2 target");
    const cpu = target.cpu orelse @panic("with_ble requires an ESP CPU");
    if (!std.mem.eql(u8, cpu.name, "esp_riscv"))
        @panic("with_ble requires the ESP HP core");

    var hal = target.hal orelse @panic("with_ble requires an ESP HAL");
    for (hal.imports) |entry| {
        if (std.mem.eql(u8, entry.name, "esp-h2-ieee802154-archives"))
            @panic("with_ble cannot be combined with with_portable_ieee802154");
    }
    // Derived targets share the port's generated linker script, even when
    // they change the preferred output format or add a board definition.
    const image_boot = if (is_h2) self.chips.esp32_h2 else self.chips.esp32_c6;
    const layout: BleBootLayout = explicit_layout orelse if (uses_boot_layout(target, image_boot))
        .image_boot
    else if (!is_h2 and uses_boot_layout(target, self.chips.esp32_c6_direct_boot))
        .direct_boot
    else if (!is_h2 and uses_boot_layout(target, self.chips.esp32_c6_flashless))
        .flashless
    else
        @panic("with_ble could not detect the boot layout; use with_ble_layout(target, layout) for a custom linker script");
    if (is_h2 and layout != .image_boot)
        @panic("with_ble_layout supports only .image_boot on ESP32-H2");

    const dep = target.dep;
    const b = dep.builder;
    var linker_script = target.linker_script;
    const script_file = linker_script.file orelse @panic("BLE requires a target linker script");
    const bounds = b.path("ld/ble_heap_bounds.ld");
    linker_script.file = switch (layout) {
        .image_boot => blk: {
            const inputs = [_]std.Build.LazyPath{
                // Older H2 scripts relied on the BLE helper to supply these aliases.
                b.path(h2_runtime_rom),
                b.path("ld/ble_heap.ld"),
                script_file,
                bounds,
            };
            break :blk generate_linker_script(dep, "ble_heap.ld", if (is_h2 and explicit_layout != null) &inputs else inputs[1..]);
        },
        .direct_boot => generate_linker_script(dep, "ble_heap.ld", &.{
            b.path("ld/esp32_c6/direct_boot_ble_heap.ld"), script_file, bounds,
        }),
        // The flashless loader already puts all text and rodata into RAM.
        .flashless => generate_linker_script(dep, "ble_heap.ld", &.{ script_file, b.path("ld/esp32_c6/flashless_ble_heap_bounds.ld") }),
    };

    if (!is_h2) {
        const marker = b.createModule(.{
            .root_source_file = b.addWriteFiles().add("with_ble.zig", ""),
        });
        hal.imports = std.mem.concat(b.allocator, Import, &.{
            hal.imports,
            &.{.{ .name = "with_ble", .module = marker }},
        }) catch @panic("OOM");
        return target.derive(.{ .hal = hal, .linker_script = linker_script });
    }
    const sys = b.lazyDependency("esp-wifi-sys", .{}).?;
    const archives = b.createModule(.{
        .root_source_file = b.addWriteFiles().add("h2_ble_archives.zig", ""),
        .target = b.resolveTargetQuery(target.zig_target),
    });
    archives.addObjectFile(sys.path("esp-wifi-sys-esp32h2/libs/libble_app.a"));
    archives.addObjectFile(sys.path("esp-wifi-sys-esp32h2/libs/libbtbb.a"));
    hal.imports = std.mem.concat(b.allocator, Import, &.{ hal.imports, &.{
        .{ .name = "esp-h2-ble-archives", .module = archives },
    } }) catch @panic("OOM");
    var chip = target.chip;
    chip.patch_files = std.mem.concat(b.allocator, std.Build.LazyPath, &.{ chip.patch_files, &.{
        b.path("patches/esp32_h2_ble.zon"),
    } }) catch @panic("OOM");
    return target.derive(.{
        .chip = chip,
        .hal = hal,
        .linker_script = linker_script,
    });
}

/// Opt in to C3 deep sleep together with the matching RTC FAST layout.
pub fn with_c3_deep_sleep(self: Self, target: *const microzig.Target) *const microzig.Target {
    if (!uses_boot_layout(target, self.chips.esp32_c3) or target.patch_elf != null or
        !std.mem.eql(u8, target.chip.name, "ESP32-C3"))
        @panic("with_c3_deep_sleep requires the standard ESP32-C3 image boot layout");

    const b = target.dep.builder;
    const options = b.addOptions();
    options.addOption(bool, "enabled", true);
    var hal = target.hal orelse @panic("with_c3_deep_sleep requires the ESP HAL");
    const tool = b.addExecutable(.{
        .name = "c3-deep-hal",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/c3_deep_hal.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const overlay = b.addRunArtifact(tool);
    overlay.addFileArg(hal.root_source_file);
    const sources = b.addWriteFiles().addCopyDirectory(b.path("src/hal"), "hal", .{});
    overlay.addDirectoryArg(sources);
    overlay.addFileArg(b.path("ld/esp32_c3/image_boot_sections.ld"));
    const overlay_dir = overlay.addOutputDirectoryArg("c3-deep-hal");
    hal.root_source_file = overlay_dir.path(b, "hal.zig");

    hal.imports = std.mem.concat(b.allocator, std.Build.Module.Import, &.{
        hal.imports,
        &.{.{ .name = "c3-deep-sleep", .module = options.createModule() }},
    }) catch @panic("OOM");

    var chip = target.chip;
    chip.memory_regions = std.mem.concat(b.allocator, @TypeOf(chip.memory_regions[0]), &.{
        chip.memory_regions,
        &.{.{ .name = "RTC_FAST", .offset = 0x5000_0000, .length = 8 * 1024 - 256, .access = .rw }},
    }) catch @panic("OOM");
    return target.derive(.{
        .chip = chip,
        .hal = hal,
        .linker_script = .{
            .generate = .memory_regions,
            .file = generate_linker_script(target.dep, "final.ld", &.{
                overlay_dir.path(b, "image_boot_sections.ld"),
                b.path("ld/esp32_c3/common_sections.ld"),
                b.path("ld/esp32_c3/rom_functions.ld"),
                b.path("ld/esp32_c3/retained.ld"),
            }),
        },
        .patch_elf = check_c3_deep_elf,
    });
}

/// Keep linker relocations and symbols available to the C3 handoff checker.
pub fn configure_c3_deep_image(exe: *std.Build.Step.Compile) void {
    exe.link_emit_relocs = true;
    exe.root_module.strip = false;
}

fn check_c3_deep_elf(dep: *std.Build.Dependency, elf: std.Build.LazyPath) std.Build.LazyPath {
    const b = dep.builder;
    const tool = b.addExecutable(.{
        .name = "check-c3-deep-elf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_ram_placement.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const checker = b.addRunArtifact(tool);
    checker.addFileArg(elf);
    checker.addArg("--c3-sleep");
    const checked = b.addWriteFiles();
    checked.step.dependOn(&checker.step);
    return checked.addCopyFile(elf, "c3-deep.elf");
}

fn uses_boot_layout(target: *const microzig.Target, stock: *const microzig.Target) bool {
    const script = target.linker_script.file orelse return false;
    return target.ram_image == stock.ram_image and
        target.linker_script.generate == .memory_regions and
        script == .generated and script.generated.index == stock.linker_script.file.?.generated.index and
        script.generated.up == 0 and script.generated.sub_path.len == 0;
}

/// Preserve cache-off execution for a C6 or H2 image-boot application opting into
/// the portable 802.15.4 MAC. Custom scripts must follow the image-boot layout.
pub fn with_portable_ieee802154(self: Self, target: *const microzig.Target) *const microzig.Target {
    return self.portable_target(target, false);
}

/// Use the cache-off layout and archive ABI of portable C6 or H2 coexistence.
/// The firmware's radio options select the protocols. The H2 supports BLE
/// together with 802.15.4.
pub fn with_portable_ieee802154_coex(self: Self, target: *const microzig.Target) *const microzig.Target {
    if (target != self.chips.esp32_c6 and target != self.boards.seeedstudio.xiao_esp32_c6 and target != self.chips.esp32_h2)
        @panic("IEEE 802.15.4 coexistence requires ESP32-C6 or ESP32-H2 image boot");
    return self.with_ble_layout(self.portable_target(target, true), .image_boot);
}

/// The top of the ROM's boot stack: ESP-IDF v6.1.1 soc/esp32h2/include/soc/soc.h
/// SOC_ROM_STACK_START. The ROM's own data is above it.
const h2_rom_ram_start = 0x4084_F380;

fn portable_target(_: Self, target: *const microzig.Target, coexistence: bool) *const microzig.Target {
    const dep = target.dep;
    var hal = target.hal.?;
    var chip = target.chip;
    const b = dep.builder;
    const is_h2 = std.mem.eql(u8, chip.name, "ESP32-H2");
    hal.root_source_file = b.path("src/hal_ieee802154_portable.zig");
    const options = b.addOptions();
    options.addOption(bool, "coexistence", coexistence);
    hal.imports = std.mem.concat(b.allocator, Import, &.{ hal.imports, &.{
        .{ .name = "portable-radio-options", .module = options.createModule() },
    } }) catch @panic("OOM");
    if (coexistence) {
        const signatures = b.addTranslateC(.{
            .root_source_file = b.path("src/hal/radio/c6_ieee802154_coex_abi.h"),
            .target = b.resolveTargetQuery(target.zig_target),
            .optimize = .Debug,
            .link_libc = false,
        });
        hal.imports = std.mem.concat(b.allocator, Import, &.{
            hal.imports, &.{.{ .name = "c6-ieee802154-coex-abi", .module = signatures.createModule() }},
        }) catch @panic("OOM");
    }
    if (is_h2) {
        for (hal.imports) |entry| {
            if (std.mem.eql(u8, entry.name, "esp-h2-ble-archives"))
                @panic("with_portable_ieee802154 cannot be combined with with_ble");
        }
        chip.patch_files = std.mem.concat(b.allocator, std.Build.LazyPath, &.{ chip.patch_files, &.{
            b.path("patches/esp32_h2_ieee802154.zon"),
        } }) catch @panic("OOM");
        const sys = b.lazyDependency("esp-wifi-sys", .{}).?;
        const resolved = b.resolveTargetQuery(target.zig_target);
        if (coexistence) {
            // ld/esp32_h2/coex_sram.ld keeps what the loader writes below its own SRAM.
            const regions = b.allocator.dupe(@TypeOf(chip.memory_regions[0]), chip.memory_regions) catch @panic("OOM");
            for (regions) |*region| {
                if (std.mem.eql(u8, region.name.?, "IRAM")) region.length = h2_rom_ram_start - region.offset;
            }
            chip.memory_regions = regions;
        }
        // with_ble_layout adds the coexistence image's only libbtbb.a.
        const import: Import = if (coexistence)
            .{ .name = "esp-wifi-driver", .module = wifi_headers(b, sys, "esp32h2", resolved) }
        else btbb: {
            const btbb = b.createModule(.{
                .root_source_file = b.addWriteFiles().add("h2_ieee802154_archives.zig", ""),
                .target = resolved,
            });
            btbb.addObjectFile(sys.path("esp-wifi-sys-esp32h2/libs/libbtbb.a"));
            break :btbb .{ .name = "esp-h2-ieee802154-archives", .module = btbb };
        };
        hal.imports = std.mem.concat(b.allocator, Import, &.{ hal.imports, &.{import} }) catch @panic("OOM");
    }
    var linker_script = target.linker_script;
    // Fragments supply the sections and rely on MicroZig for the memory map.
    if (linker_script.generate != .none) linker_script.generate = .memory_regions;
    const inputs = [_]std.Build.LazyPath{
        b.path(h2_runtime_rom),
        b.path("ld/esp32_c6/ieee802154_portable.ld"),
        b.path("ld/esp32_c6/ieee802154_portable_helpers.ld"),
        linker_script.file orelse @panic("with_portable_ieee802154 requires a target linker script"),
    };
    const chip_scripts: []const std.Build.LazyPath = if (is_h2) &.{
        b.path("ld/esp32_h2/rom_functions.ld"),
        b.path(h2_runtime_rom),
        b.path("ld/esp32_h2/coex_rom.ld"),
        b.path("ld/esp32_h2/coex_sram.ld"),
    } else &.{
        b.path("ld/esp32_c6/rom_functions.ld"),
        b.path("ld/esp32_c6/rom_reset.ld"),
        b.path("ld/esp32_c6/esp32c6.rom.libc.ld"),
        b.path("ld/esp32_c6/esp32c6.rom.libc-suboptimal_for_misaligned_mem.ld"),
        b.path("ld/esp32_c6/radio_rom_shared_functions.ld"),
    };
    // The H2 ROM holds no coexistence functions.
    const rom_coexistence: []const std.Build.LazyPath = if (is_h2) &.{} else &.{
        b.path("ld/esp32_c6/ieee802154_coex_rom_functions.ld"),
    };
    linker_script.file = generate_linker_script(dep, "ieee802154_portable.ld", if (coexistence) std.mem.concat(b.allocator, std.Build.LazyPath, &.{
        &.{
            b.path("ld/esp32_c6/ieee802154_coex.ld"),
            // Claim the compiler's cold panic sections before the flash wildcard.
            b.addWriteFiles().add("ieee802154_rtos_fault.ld",
                \\SECTIONS {
                \\    .ram.ieee802154.rtos_fault : ALIGN(4) {
                \\        *(.text.hal.rtos.fail .text.hal.rtos.fail__func_* .text.unlikely.hal.rtos.fail__func_*)
                \\    } > IRAM
                \\}
                \\
            ),
            b.path("ld/esp32_c6/ieee802154_coex_portable.ld"),
            b.path("ld/esp32_c6/ieee802154_portable_helpers.ld"),
        },
        rom_coexistence,
        &.{b.path("ld/esp32_c6/image_boot_sections.ld")},
        chip_scripts,
    }) catch @panic("OOM") else if (is_h2) &inputs else inputs[1..]);
    return target.derive(.{
        .chip = chip,
        .hal = hal,
        .linker_script = linker_script,
    });
}

/// Link the portable coexistence negative fixtures for both the port and examples suites.
pub fn paired_ram_fixtures(b: *std.Build, src: std.Build.LazyPath, layout_path: std.Build.LazyPath, checker: *std.Build.Step.Compile, steps: []const *std.Build.Step) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .riscv32,
        .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
        .cpu_features_add = std.Target.riscv.featureSet(&.{ .a, .c, .m }),
        .os_tag = .freestanding,
    });
    const layout = b.createModule(.{ .root_source_file = layout_path });
    const case_api = b.createModule(.{ .root_source_file = src.path(b, "ble_ram_fixture/case.zig") });
    for ([_][]const u8{ "wifi_arbitration_flash", "wifi_table_flash", "missing_hci_drop_aliases" }, [_][]const u8{
        "5 RAM placement failures",
        "vendor table g_wifi_osi_funcs is outside readable RAM data",
        "MissingHciCallback",
    }) |case, diagnostic| {
        const options = b.addWriteFiles().add("options.zig", b.fmt("pub const case = @import(\"case\").Case.{s};", .{case}));
        const fixture = b.addExecutable(.{
            .name = b.fmt("ble-ram-fixture-{s}", .{case}),
            .root_module = b.createModule(.{
                .root_source_file = src.path(b, "ble_ram_fixture/fixture.zig"),
                .target = target,
                .optimize = .ReleaseSmall,
                .strip = false,
            }),
        });
        fixture.root_module.addImport("fixture_options", b.createModule(.{
            .root_source_file = options,
            .imports = &.{.{ .name = "case", .module = case_api }},
        }));
        fixture.root_module.addImport("ble_ram_layout", layout);
        fixture.entry = .disabled;
        fixture.link_emit_relocs = true;
        fixture.setLinkerScript(src.path(b, "ble_ram_fixture/fixture.ld"));
        const run = b.addRunArtifact(checker);
        run.addFileArg(fixture.getEmittedBin());
        if (std.mem.eql(u8, case, "missing_hci_drop_aliases")) run.addArg("--ble-only");
        run.expectStdErrMatch(diagnostic);
        run.expectExitCode(1);
        for (steps) |step| step.dependOn(&run.step);
    }
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const target = b.standardTargetOptions(.{});

    const test_step = b.step("test", "Run platform agnostic unit tests");
    const riscv32_common = b.dependency("microzig/modules/riscv32-common", .{});
    test_step.dependOn(&riscv32_common.builder.top_level_steps.get("test").?.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/mmu_s31_test.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "riscv32-common", .module = riscv32_common.module("riscv32-common") }},
        }),
    })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/sleep_c3_plan.zig"),
            .target = b.graph.host,
        }),
    })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "check-stack-depth",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_stack_depth.zig"),
            .target = b.graph.host,
        }),
    })).step);
    const example_src = b.path("../../../examples/espressif/esp/src");
    const ram_checker = b.addExecutable(.{
        .name = "check-ram-placement",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_ram_placement.zig"),
            .target = b.graph.host,
        }),
    });
    paired_ram_fixtures(b, example_src, b.path("tools/ble_ram_layout.zig"), ram_checker, &.{test_step});
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "lp-companion-abi",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/lp_companion_abi.zig"),
            .target = target,
            .optimize = optimize,
        }),
    })).step);
    const shared_register_tests = b.createModule(.{
        .root_source_file = b.path("src/shared_registers_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "shared-registers",
        .root_module = shared_register_tests,
    })).step);
    const systimer_first_timeout = b.addTest(.{
        .name = "systimer-first-timeout",
        .root_module = shared_register_tests,
        .test_runner = .{ .path = b.path("src/systimer_panic_runner.zig"), .mode = .simple },
    });
    test_step.dependOn(&b.addRunArtifact(systimer_first_timeout).step);
    const systimer_resident_first_timeout = b.addRunArtifact(systimer_first_timeout);
    systimer_resident_first_timeout.addArg("SYSTIMER resident first timeout panics");
    test_step.dependOn(&systimer_resident_first_timeout.step);

    const flash_store_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/flash_store.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(flash_store_tests).step);

    if (b.lazyDependency("esp-wifi-sys", .{})) |sys| {
        const rv32 = b.resolveTargetQuery(.{ .cpu_arch = .riscv32, .os_tag = .freestanding });
        const h2_header = wifi_headers(b, sys, "esp32h2", rv32);
        const h2_layout = b.addObject(.{
            .name = "h2-ble-layout",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/hal/radio/ble/config_h2_layout.zig"),
                .target = rv32,
                .imports = &.{.{ .name = "esp-bt-h2", .module = h2_header }},
            }),
        });
        test_step.dependOn(&h2_layout.step);

        const headers = wifi_headers(b, sys, "esp32c6", target);
        const pair_options = b.createModule(.{
            .root_source_file = b.path("src/hal/radio/pair_lifecycle_host_options.zig"),
        });
        const HostRadios = enum { coex, paired_lifecycle, portable_phy, wifi_disabled, wifi_only, ble_only, h2_ble_only, fail_stop, fail_stop_wifi_only };
        for (std.enums.values(HostRadios)) |radios| {
            const ble_only = radios == .ble_only or radios == .h2_ble_only;
            const host_microzig = b.createModule(.{
                .root_source_file = b.path(if (ble_only)
                    "src/hal/radio/test_ble_host.zig"
                else
                    "src/hal/usb_serial_jtag/test_microzig.zig"),
            });
            if (ble_only) {
                const options = b.addOptions();
                options.addOption([]const u8, "chip_name", if (radios == .h2_ble_only) "ESP32-H2" else "ESP32-C6");
                options.addOption(u32, "tick_hz", if (radios == .h2_ble_only) 100 else 1000);
                host_microzig.addOptions("test-ble-options", options);
            } else {
                if (radios == .paired_lifecycle) {
                    host_microzig.addImport("test-radio-options", pair_options);
                } else {
                    const options = b.addOptions();
                    options.addOption(bool, "wifi", radios != .wifi_disabled);
                    options.addOption(bool, "coex", radios != .wifi_only and radios != .fail_stop_wifi_only);
                    options.addOption(bool, "portable_phy", radios == .portable_phy);
                    options.addOption(bool, "fail_stop", radios == .fail_stop or radios == .fail_stop_wifi_only);
                    host_microzig.addOptions("test-radio-options", options);
                }
                host_microzig.addImport("core-allocator", b.createModule(.{ .root_source_file = b.path("../../../core/src/allocator.zig") }));
            }
            const host_drivers = b.createModule(.{ .root_source_file = b.path("../../../drivers/src/root.zig") });
            host_microzig.addImport("drivers", host_drivers);
            const unit_tests = b.addTest(.{
                .name = b.fmt("hal-host-{s}", .{@tagName(radios)}),
                .root_module = b.createModule(.{
                    .root_source_file = b.path("src/hal.zig"),
                    .target = target,
                    .optimize = optimize,
                }),
                .filters = switch (radios) {
                    .coex => &.{},
                    .paired_lifecycle => &.{ "Wi-Fi init with an incumbent", "paired final release", "paired final close", "paired lifecycle waits", "paired park admission", "paired park final sample", "paired RF lock rejects an expired cutoff", "paired NPL" },
                    .portable_phy => &.{ "portable PHY exact inheritance", "a lifecycle priority floor", "absolute wait enrollment" },
                    .wifi_disabled => &.{"public Wi-Fi init validates options before acquiring a session"},
                    .wifi_only => &.{
                        "hal.radio.wifi.test.",
                        "legacy millisecond and microsecond rearm",
                        "timer worker rescans",
                        "timer worker dispatches",
                        "timer worker stops",
                        "a failed blob task create",
                    },
                    .ble_only => &.{ "BLE-only ", "BLE controller ", "BLE ExtFuncs malloc", "BLE ExtFuncs task create", "BLE NPL mutex and semaphore init" },
                    .h2_ble_only => &.{ "BLE controller ", "BLE-only NPL", "BLE ExtFuncs malloc", "BLE ExtFuncs task create", "BLE NPL mutex and semaphore init" },
                    // The coexistence and the Wi-Fi-only image with
                    // fail_stop_on_allocation_failure set.
                    .fail_stop, .fail_stop_wifi_only => &.{ "fail-stop option", "fail-stop mark" },
                },
            });
            host_microzig.addImport("hal-under-test", unit_tests.root_module);
            unit_tests.root_module.addImport("shared-registers", b.createModule(.{
                .root_source_file = b.path("src/shared_registers.zig"),
            }));
            unit_tests.root_module.addImport("microzig", host_microzig);
            unit_tests.root_module.addImport("esp-wifi-driver", headers);
            if (radios == .paired_lifecycle) {
                unit_tests.root_module.addImport("portable-host-options", pair_options);
                unit_tests.root_module.addImport("drivers", host_drivers);
            }
            unit_tests.root_module.addImport("interrupt-encoding", b.createModule(.{
                .root_source_file = b.path("src/hal/interrupt_encoding.zig"),
            }));
            test_step.dependOn(&b.addRunArtifact(unit_tests).step);
            if (radios == .wifi_disabled or radios == .portable_phy) continue;

            // Run expected panics and the debug logging probe in isolated processes.
            const RadioProbe = [2][]const u8;
            const probes: []const RadioProbe = if (radios == .coex) &.{
                .{ "rejects the interface stop", "Wi-Fi stop: the PP queue rejected the interface stop (ESP_ERR_WIFI_POST)" },
                .{ "rejects the hardware stop", "Wi-Fi stop: the PP queue rejected the hardware stop (ESP_ERR_WIFI_POST)" },
                .{ "rejects both stops", "Wi-Fi stop: the PP queue rejected the interface stop and the hardware stop (ESP_ERR_WIFI_POST)" },
                .{ "fails after the interfaces stopped", "Wi-Fi stop failed after the interfaces stopped" },
                .{ "installed Wi-Fi ISR give and yield request deferred dispatch", "" },
                .{ "public raw TX honors the claim and rejects a nested blocking write", "" },
                .{ "BLE NPL event init fail-stops when the event pool is exhausted", "BLE NPL event pool exhausted" },
                .{ "blob malloc returns null, sets the record and logs once per episode", "" },
                .{ "the bench fault fails only the arming task's allocation, once", "" },
                .{ "the bench fault site disarms after its allocation returns", "" },
                .{ "the shared heap consumes the armed bench fault without touching its pool", "" },
            } else if (radios == .paired_lifecycle) &.{
                .{ "paired restore panics when local recovery cannot rearm RX", "shared radio 802.15.4 rearm failed" },
                .{ "paired park settlement panics after unverified local recovery", "shared radio 802.15.4 park retirement failed" },
                .{ "paired final timer join timeout panics", "common release timer worker join timed out" },
                .{ "paired final clock readback mismatch panics", "common release clock readback mismatch" },
                .{ "paired final release backstop panics", "common release backstop passed" },
                .{ "paired final release without a park panics past its 50 ms bound", "common release cutoff expired" },
                .{ "paired release lock names the passed backstop even if free", "common release backstop passed" },
                .{ "paired release backstop with an incumbent panics", "common release backstop passed" },
                .{ "paired arbitration semaphore backstop panics with a live reference", "shared radio arbitration semaphore timed out" },
                .{ "paired park final sample at a cold reset panics past the backstop", "shared radio park backstop passed at PeerPark.finish.cold" },
                .{ "paired NPL backstop panics when it ends a blocking wait in the scheduler", "shared radio BLE NPL semaphore pend passed the reset backstop" },
                .{ "paired NPL delay panics when it would end past the backstop", "shared radio BLE NPL delay ends past the reset backstop" },
            } else if (radios == .h2_ble_only) &.{
                .{ "BLE NPL event init fail-stops when the event pool is exhausted", "BLE NPL event pool exhausted" },
                .{ "BLE-only NPL callout init handles event pool exhaustion", "BLE NPL event pool exhausted" },
            } else if (radios == .ble_only) &.{
                .{ "BLE NPL event init fail-stops when the event pool is exhausted", "BLE NPL event pool exhausted" },
            } else if (radios == .fail_stop or radios == .fail_stop_wifi_only) &.{
                .{ "the bench blob_malloc fault does not arm inside a reported blob call", "" },
            } else &.{
                .{ "timer worker cannot release its own final reference", "radio timer worker cannot release its own final reference" },
                .{ "installed Wi-Fi ISR give and yield request deferred dispatch", "" },
                .{ "ISR queue send and yield are silent with OSI debug logging enabled", "" },
                .{ "RTOS task info is logged with interrupts enabled", "" },
                .{ "blob malloc returns null, sets the record and logs once per episode", "" },
            };
            // Probes whose third word is the runner's scenario: `record ...`
            // requires the fail-stop to pass the exhaustion record.
            const ScenarioProbe = [3][]const u8;
            const scenario_probes: []const ScenarioProbe = switch (radios) {
                .coex => &.{
                    .{ "timer_setfn fail-stops with the record when the timer node allocation fails", "radio timer_setfn: out of memory", "record caller" },
                    .{ "the Wi-Fi timer slot fail-stops with the record when the timer node allocation fails", "radio timer_setfn: out of memory", "record caller" },
                    .{ "BLE NPL eventq init fail-stops when its allocation fails", "BLE NPL allocation failed", "record caller" },
                    .{ "the bench fault at timer_setfn skips a HAL registration and stops the blob's", "radio timer_setfn: out of memory", "record reached" },
                    .{ "the bench fault at NPL eventq init takes the NPL fail-stop", "BLE NPL allocation failed", "record reached" },
                },
                .wifi_only => &.{
                    .{ "timer_setfn fail-stops with the record when the timer node allocation fails", "radio timer_setfn: out of memory", "record caller" },
                    .{ "the Wi-Fi timer slot fail-stops with the record when the timer node allocation fails", "radio timer_setfn: out of memory", "record caller" },
                    .{ "the bench fault at timer_setfn skips a HAL registration and stops the blob's", "radio timer_setfn: out of memory", "record reached" },
                },
                .ble_only => &.{
                    .{ "BLE NPL eventq init fail-stops when its allocation fails", "BLE NPL allocation failed", "record caller" },
                    .{ "the bench fault at NPL eventq init takes the NPL fail-stop", "BLE NPL allocation failed", "record reached" },
                },
                .h2_ble_only => &.{
                    .{ "H2 callout init fail-stops when the callout allocation fails", "BLE NPL allocation failed", "record caller" },
                    .{ "BLE NPL eventq init fail-stops when its allocation fails", "BLE NPL allocation failed", "record caller" },
                    .{ "the bench fault at NPL eventq init takes the NPL fail-stop", "BLE NPL allocation failed", "record reached" },
                },
                .fail_stop => &.{
                    .{ "the fail-stop option stops on the first failed blob slot allocation", "radio heap allocation failed", "record" },
                    .{ "the fail-stop option stops on a failed NPL mutex init", "radio heap allocation failed", "record" },
                    .{ "the fail-stop option stops on a failed blob task create", "radio heap allocation failed", "record" },
                    .{ "the fail-stop option stops on a slot failure in an ISR that interrupted a marked task", "radio heap allocation failed", "record" },
                    .{ "the fail-stop option stops on another task's slot failure during a marked call", "radio heap allocation failed", "record" },
                    .{ "the bench fault at blob malloc takes the fail-stop option's stop", "radio heap allocation failed", "record reached" },
                },
                .fail_stop_wifi_only => &.{
                    .{ "the fail-stop option stops on the first failed blob slot allocation", "radio heap allocation failed", "record" },
                    .{ "the fail-stop option stops on a failed blob task create", "radio heap allocation failed", "record" },
                    .{ "the fail-stop option stops on a slot failure in an ISR that interrupted a marked task", "radio heap allocation failed", "record" },
                    .{ "the fail-stop option stops on another task's slot failure during a marked call", "radio heap allocation failed", "record" },
                    .{ "the bench fault at blob malloc takes the fail-stop option's stop", "radio heap allocation failed", "record reached" },
                },
                else => &.{},
            };
            const scheduler_probe = "RTOS invalid scheduler entry points panic";
            const timer_probe = "legacy ISR timer slots reject registration and deletion";
            const raw_tx_probe = "public raw TX without lock_tx rejects the caller";
            const usj_activation_probe = "interrupt activation rejects a live call-driven transfer";
            const usj_recovery_test = "held bounded raw TX recovers a previous timeout within the next deadline";
            const named = probes.len + scenario_probes.len;
            const probe_filters = b.allocator.alloc([]const u8, named + @as(usize, if (radios == .coex) 5 else 0)) catch @panic("out of memory");
            for (probes, probe_filters[0..probes.len]) |probe, *filter| filter.* = probe[0];
            for (scenario_probes, probe_filters[probes.len..named]) |probe, *filter| filter.* = probe[0];
            if (radios == .coex) probe_filters[named..][0..5].* = .{ scheduler_probe, timer_probe, raw_tx_probe, usj_activation_probe, usj_recovery_test };
            const probe_tests = b.addTest(.{
                .name = b.fmt("radio-probes-{s}", .{@tagName(radios)}),
                .root_module = unit_tests.root_module,
                .filters = probe_filters,
                .test_runner = .{ .path = b.path("src/hal/radio/stop_panic_runner.zig"), .mode = .simple },
            });
            for (probes) |case| {
                const run = b.addRunArtifact(probe_tests);
                run.addArgs(&case);
                test_step.dependOn(&run.step);
            }
            for (scenario_probes) |case| {
                const run = b.addRunArtifact(probe_tests);
                run.addArgs(&case);
                test_step.dependOn(&run.step);
            }
            if (radios == .coex) {
                for ([_][]const u8{ "claimed", "inflight", "probe-wait", "settle-wait", "disconnect" }) |case| {
                    const run = b.addRunArtifact(probe_tests);
                    run.addArgs(&.{ usj_activation_probe, "USB Serial/JTAG service activation requires a quiescent logger", case });
                    test_step.dependOn(&run.step);
                }
                for ([_][]const u8{ "byte", "flush", "writer-drain", "writer-flush", "writer-zlp" }) |call| {
                    for ([_][]const u8{ "", "service-" }) |prefix| {
                        const run = b.addRunArtifact(probe_tests);
                        run.addArgs(&.{ raw_tx_probe, "USB Serial/JTAG raw TX requires lock_tx", b.fmt("{s}{s}", .{ prefix, call }) });
                        test_step.dependOn(&run.step);
                    }
                }
                // The public logger holds lines only in this binary. An empty message expects success.
                for ([_][]const u8{ "call-driven", "service" }) |scenario| {
                    const run = b.addRunArtifact(probe_tests);
                    run.addArgs(&.{ usj_recovery_test, "", scenario });
                    test_step.dependOn(&run.step);
                }
                for ([_][]const u8{ "setfn", "done" }) |call| {
                    const run = b.addRunArtifact(probe_tests);
                    run.addArgs(&.{ timer_probe, "radio timer registration and deletion require task context", call });
                    test_step.dependOn(&run.step);
                }
                const Scenario = struct { call: []const u8, states: []const []const u8, message: []const u8 };
                for ([_]Scenario{
                    .{ .call = "join", .states = &.{ "running", "reaped", "claimed_wait", "claimed_exit" }, .message = "join: the task is self, reaped or already claimed" },
                    .{ .call = "detach", .states = &.{ "running", "reaped", "claimed_wait", "claimed_exit" }, .message = "detach_task: the task is reaped, running or joined by another task" },
                    .{ .call = "free", .states = &.{ "none", "ready", "sleep_queue_0", "suspended", "running", "reaped", "claimed_exit" }, .message = "free_exited_task: the task has not exited or belongs to another joiner" },
                    .{ .call = "wait_and_free", .states = &.{ "running", "reaped", "claimed_exit" }, .message = "join: the task is self, reaped or already claimed" },
                    .{ .call = "change_priority", .states = &.{"reaped"}, .message = "change_priority: the task is reaped" },
                    .{ .call = "signal", .states = &.{ "sleep_queue_0", "suspended" }, .message = "Signal already has a waiter" },
                }) |scenario| {
                    for (scenario.states) |state| {
                        const run = b.addRunArtifact(probe_tests);
                        run.addArgs(&.{ scheduler_probe, scenario.message, b.fmt("{s}:{s}", .{ scenario.call, state }) });
                        test_step.dependOn(&run.step);
                    }
                }
                for ([_][]const u8{
                    "join",       "detach",    "free",   "wait_and_free", "exit",      "sleep",
                    "mutex",      "semaphore", "signal", "put",           "put_front", "get",
                    "queue_wait",
                }) |call| {
                    const run = b.addRunArtifact(probe_tests);
                    run.addArgs(&.{ scheduler_probe, "RTOS operation requires task context", b.fmt("{s}:isr", .{call}) });
                    test_step.dependOn(&run.step);
                }
                for ([_][]const u8{ "free", "wait_and_free" }) |call| {
                    const run = b.addRunArtifact(probe_tests);
                    run.addArgs(&.{ scheduler_probe, "RTOS reaping requires interrupts enabled", b.fmt("{s}:masked", .{call}) });
                    test_step.dependOn(&run.step);
                }
                for ([_][]const u8{
                    "detach:owns_mutex",       "exit:owns_mutex",            "detach:owns_claim_blocked",
                    "detach:owns_claim_ready", "detach:owns_claim_returned", "exit:owns_claim_returned",
                }) |scenario| {
                    const run = b.addRunArtifact(probe_tests);
                    run.addArgs(&.{ scheduler_probe, "RTOS task still owns a mutex or join claim", scenario });
                    test_step.dependOn(&run.step);
                }
            }
        }
    }
    for ([_]u32{ 400, 1_000, 2_000, 3_000 }) |tick_hz| {
        const clock_options = b.addOptions();
        clock_options.addOption(u32, "tick_hz", tick_hz);
        const host_microzig = b.createModule(.{
            .root_source_file = b.path("src/hal/radio/test_rtos_clock.zig"),
        });
        host_microzig.addOptions("test-clock-options", clock_options);
        const scheduler_tests = b.addTest(.{
            .name = b.fmt("rtos-clock-{d}", .{tick_hz}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/hal/rtos.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "microzig", .module = host_microzig }},
            }),
            .filters = &.{"RTOS public duration conversions"},
        });
        test_step.dependOn(&b.addRunArtifact(scheduler_tests).step);
    }
    const reference_options = b.addOptions();
    reference_options.addOption(bool, "enhanced", false);
    reference_options.addOption(bool, "is_h2", false);
    for ([_][]const u8{
        "src/hal/rtos_fp_s31.zig",
        "src/hal/systimer_guard_logic.zig",
        "src/hal/radio/coex_lifecycle_mailbox.zig",
        "src/hal/radio/coex_reset_transaction.zig",
        "src/hal/radio/ble/session.zig",
        "src/hal/radio/ieee802154/reference_model.zig",
    }) |path| {
        const radio_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = target,
                .optimize = optimize,
            }),
        });
        radio_tests.root_module.addImport("drivers", b.createModule(.{
            .root_source_file = b.path("../../../drivers/src/root.zig"),
        }));
        radio_tests.root_module.addOptions("portable-host-options", reference_options);
        test_step.dependOn(&b.addRunArtifact(radio_tests).step);
    }

    const portable_configs = [_]struct {
        name: []const u8,
        is_h2: bool,
        coex: bool,
        filters: []const []const u8,
        enhanced: bool = false,
        entropy: bool = false,
        // The opt-in first-fault record. The entropy-only configuration
        // keeps the opt-out reducer under test.
        fault_record: bool = false,
    }{
        .{ .name = "portable-c6-coex", .is_h2 = false, .coex = true, .fault_record = true, .filters = &.{} },
        .{ .name = "portable-c6", .is_h2 = false, .coex = false, .filters = &.{ "standalone C6 peer watchdog", "peer watchdog close" } },
        .{ .name = "portable-h2", .is_h2 = true, .coex = false, .filters = &.{ "H2 peer watchdog settles", "peer watchdog close" } },
        .{ .name = "portable-c6-enhanced", .is_h2 = false, .coex = true, .enhanced = true, .entropy = true, .fault_record = true, .filters = &.{} },
        .{ .name = "portable-h2-enhanced", .is_h2 = true, .coex = false, .enhanced = true, .fault_record = true, .filters = &.{} },
        .{ .name = "portable-h2-entropy-only", .is_h2 = true, .coex = false, .entropy = true, .filters = &.{} },
    };
    // Zig configures package graphs before selecting steps. A child build
    // resolves OpenThread only when the host tests run.
    const test_openthread = b.option(bool, "test-openthread", "Configure the host tests that depend on OpenThread") orelse false;
    const openthread_step = if (test_openthread) b.step("test-openthread", "Run the OpenThread adapter over the 802.15.4 driver") else null;
    if (!test_openthread and b.pkg_hash.len == 0) {
        const openthread = b.addSystemCommand(&.{
            b.graph.zig_exe,                                "build", "test-openthread", "-Dtest-openthread=true",
            b.fmt("-Doptimize={s}", .{@tagName(optimize)}),
        });
        openthread.setCwd(b.path(""));
        test_step.dependOn(&openthread.step);
    }
    for (portable_configs, 0..) |config, i| {
        const options = b.addOptions();
        options.addOption(bool, "is_h2", config.is_h2);
        options.addOption(bool, "coex", config.coex);
        options.addOption(bool, "enhanced", config.enhanced);
        options.addOption(bool, "entropy", config.entropy);
        options.addOption(bool, "fault_record", config.fault_record);
        const portable_tests = b.addTest(.{
            .name = config.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/hal/radio/ieee802154_portable_tests.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = config.filters,
        });
        portable_tests.root_module.addOptions("portable-host-options", options);
        const drivers = b.createModule(.{ .root_source_file = b.path("../../../drivers/src/root.zig") });
        const host_microzig = b.createModule(.{
            .root_source_file = b.path("../../../modules/openthread/test/microzig.zig"),
            .imports = &.{.{ .name = "drivers", .module = drivers }},
        });
        portable_tests.root_module.addImport("drivers", drivers);
        portable_tests.root_module.addAnonymousImport("openthread_radio_requirements", .{
            .root_source_file = b.path("../../../modules/openthread/src/radio_requirements.zig"),
            .imports = &.{.{ .name = "microzig", .module = host_microzig }},
        });
        test_step.dependOn(&b.addRunArtifact(portable_tests).step);

        if (config.enhanced) if (openthread_step) |step| {
            const openthread = b.dependencyLazy("openthread", .{
                .target = target,
                .optimize = optimize,
                .test_profile = @as(u8, @intCast(i + 1)),
            }) catch continue;
            const adapter = openthread.module("radio_adapter");
            adapter.addImport("microzig", host_microzig);
            const adapter_tests = b.addTest(.{
                .name = b.fmt("{s}-openthread", .{config.name}),
                .root_module = b.createModule(.{
                    .root_source_file = b.path("src/hal/radio/ieee802154_openthread_tests.zig"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{
                        .{ .name = "drivers", .module = drivers },
                        .{ .name = "openthread_radio", .module = adapter },
                    },
                }),
                // The driver's own tests run in the artifact above.
                .filters = &.{"ieee802154_openthread_tests."},
            });
            adapter_tests.root_module.addOptions("portable-host-options", options);
            step.dependOn(&b.addRunArtifact(adapter_tests).step);
        };
    }

    const h2_ble_import_checker = b.createModule(.{
        .root_source_file = b.path("src/tools/check_h2_ble_imports.zig"),
        .target = b.graph.host,
    });
    const check_h2_ble_imports = b.addRunArtifact(b.addExecutable(.{
        .name = "check-h2-ble-imports",
        .root_module = h2_ble_import_checker,
    }));
    check_h2_ble_imports.addDirectoryArg(b.path("src/hal"));
    check_h2_ble_imports.has_side_effects = true;
    const h2_ble_import_step = b.step("test-h2-ble-imports", "Check the ESP32-H2 BLE import closure");
    h2_ble_import_step.dependOn(&check_h2_ble_imports.step);
    h2_ble_import_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = h2_ble_import_checker })).step);
    test_step.dependOn(h2_ble_import_step);

    // Compile the actual C6 ABI layout on RV32 even on a 64-bit test host.
    const coex_layout = b.addObject(.{ .name = "coex-layout", .root_module = b.createModule(.{
        .root_source_file = b.path("src/hal/radio/coex_abi.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .riscv32, .os_tag = .freestanding }),
    }) });
    test_step.dependOn(&coex_layout.step);

    // Exercise the registered callbacks with debug logging enabled and check
    // the task-only panics in separate processes.
    const callback_probe = b.addExecutable(.{
        .name = "coex-callback-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/coex_callback_test.zig"),
            .target = b.graph.host,
        }),
    });
    const callback_host = b.createModule(.{ .root_source_file = b.path("src/hal/radio/test_coex_host.zig") });
    callback_probe.root_module.addImport("shared-registers", b.createModule(.{
        .root_source_file = b.path("src/shared_registers.zig"),
    }));
    callback_probe.root_module.addImport("microzig", callback_host);
    callback_probe.root_module.addImport("esp-wifi-driver", callback_host);
    for ([_][]const u8{ "callbacks", "take", "give", "timer_disarm", "timer_done", "timer_setfn", "timer_arm_us" }) |mode| {
        const run = b.addRunArtifact(callback_probe);
        run.addArg(mode);
        test_step.dependOn(&run.step);
    }

    const selections = b.addWriteFiles();
    const radios = b.createModule(.{ .root_source_file = b.path("src/hal/radio/radios.zig") });
    const empty_selection = b.addObject(.{
        .name = "invalid-radio-selection",
        .root_module = b.createModule(.{
            .root_source_file = selections.add("empty-selection.zig",
                \\comptime { @import("radios").Radios.validate(.{ .wifi = false }); }
            ),
            .target = b.graph.host,
        }),
    });
    empty_selection.root_module.addImport("radios", radios);
    empty_selection.expect_errors = .{ .contains = "hal.radio.radios requires one selected radio" };
    test_step.dependOn(&empty_selection.step);

    // Each option set `hal.ecc` refuses must fail to compile with its message, the whole line
    // (docs/design/esp-ecc-blinding.md, Secret policy, Failures name the revision).
    const ecc_policy = b.createModule(.{ .root_source_file = b.path("src/hal/ecc/policy.zig") });
    for ([_]struct { name: []const u8, chip: []const u8, options: []const u8, message: []const u8 }{
        .{ .name = "blinded-unacknowledged", .chip = "esp32_h2", .options = ".secret_policy = .blinded", .message = "hal.ecc.secret_policy = .blinded leaves the default secret P-256 policy: set hal.ecc.secret_policy_not_default = true to acknowledge it (docs/design/esp-ecc-blinding.md, Secret policy)" },
        .{ .name = "secure-only-unacknowledged", .chip = "esp32_h2", .options = ".secret_policy = .secure_only", .message = "hal.ecc.secret_policy = .secure_only leaves the default secret P-256 policy: set hal.ecc.secret_policy_not_default = true to acknowledge it (docs/design/esp-ecc-blinding.md, Secret policy)" },
        .{ .name = "none-unacknowledged", .chip = "esp32_c6", .options = ".secret_policy = .none", .message = "hal.ecc.secret_policy = .none leaves the default secret P-256 policy: set hal.ecc.secret_policy_not_default = true to acknowledge it (docs/design/esp-ecc-blinding.md, Secret policy)" },
        .{ .name = "acknowledgement-without-value", .chip = "esp32_h2", .options = ".secret_policy_not_default = true", .message = "hal.ecc.secret_policy_not_default = true with no hal.ecc.secret_policy: name the value it acknowledges, or remove it" },
        .{ .name = "c6-secure-only", .chip = "esp32_c6", .options = ".secret_policy = .secure_only, .secret_policy_not_default = true", .message = "hal.ecc.secret_policy = .secure_only needs the ECC security mode, which the ESP32-C6 does not have (C6 TRM v1.2 §20.9 Register 20.5, SECURITY_MODE reserved)" },
        .{ .name = "c6-blinded-secure", .chip = "esp32_c6", .options = ".secret_policy = .blinded_secure, .secret_policy_not_default = true", .message = "hal.ecc.secret_policy = .blinded_secure needs the ECC security mode, which the ESP32-C6 does not have (C6 TRM v1.2 §20.9 Register 20.5, SECURITY_MODE reserved)" },
        .{ .name = "c3-any-policy", .chip = "esp32_c3", .options = ".secret_policy = .blinded, .secret_policy_not_default = true", .message = "ECC requires ESP32-C6 or ESP32-H2" },
    }) |case| {
        const object = b.addObject(.{
            .name = b.fmt("ecc-policy-{s}", .{case.name}),
            .root_module = b.createModule(.{
                .root_source_file = selections.add(
                    b.fmt("ecc-policy-{s}.zig", .{case.name}),
                    b.fmt("comptime {{\n    @import(\"policy\").validate(.{s}, .{{ {s} }});\n}}\n", .{ case.chip, case.options }),
                ),
                .target = b.graph.host,
            }),
        });
        object.root_module.addImport("policy", ecc_policy);
        object.expect_errors = .{ .contains = case.message };
        test_step.dependOn(&object.step);
    }

    const nvs_crash_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/nvs_crash_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const nvs_crash_options = b.addOptions();
    nvs_crash_options.addOption([]const u8, "dump_path", b.option(
        []const u8,
        "nvs-crash-dump",
        "Absolute path: write every NVS crash image there for src/hal/nvs_testdata/crosscheck_idf.py",
    ) orelse "");
    nvs_crash_tests.root_module.addOptions("nvs_crash_options", nvs_crash_options);
    test_step.dependOn(&b.addRunArtifact(nvs_crash_tests).step);
    // ESP-IDF's init against this store's on random foreign partitions, for
    // src/hal/nvs_testdata/init_diff_idf.py; not part of `test`.
    const nvs_init_diff = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/nvs_init_diff.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const nvs_init_diff_options = b.addOptions();
    nvs_init_diff_options.addOption([]const u8, "dir", b.option(
        []const u8,
        "nvs-init-diff",
        "Absolute path: the directory src/hal/nvs_testdata/init_diff_idf.py runs in",
    ) orelse "");
    nvs_init_diff.root_module.addOptions("nvs_init_diff_options", nvs_init_diff_options);
    b.step("nvs-init-diff", "Run this NVS store's init for src/hal/nvs_testdata/init_diff_idf.py").dependOn(&b.addRunArtifact(nvs_init_diff).step);
    const nvs_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/nvs.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(nvs_tests).step);
    const nvs_format_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/nvs_format.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(nvs_format_tests).step);
    const partition_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/partition_table.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(partition_tests).step);

    const espnow_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/radio/espnow_session.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(espnow_tests).step);

    const wifi_status_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/radio/wifi_status.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(wifi_status_tests).step);

    const temperature_settle_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/temperature/settle_gate.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(temperature_settle_tests).step);

    const ble_bond_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/radio/ble/smp_bond_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    ble_bond_tests.root_module.addImport("drivers", b.createModule(.{
        .root_source_file = b.path("../../../drivers/src/root.zig"),
    }));
    ble_bond_tests.root_module.addImport("nvs", b.createModule(.{
        .root_source_file = b.path("src/hal/nvs.zig"),
        .target = target,
        .optimize = optimize,
    }));
    test_step.dependOn(&b.addRunArtifact(ble_bond_tests).step);

    for ([_][]const u8{ "ESP32-C3", "ESP32-C6", "ESP32-H2" }) |chip_name| {
        const options = b.addOptions();
        options.addOption([]const u8, "chip_name", chip_name);
        const engines = b.createModule(.{
            .root_source_file = b.path("src/hal/crypto_engine_host.zig"),
            .target = target,
            .optimize = optimize,
        });
        engines.addOptions("options", options);
        const crypto_tests = b.addTest(.{
            .name = b.fmt("crypto-engines-{s}", .{chip_name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/hal/crypto_engine_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "microzig", .module = engines }},
            }),
        });
        test_step.dependOn(&b.addRunArtifact(crypto_tests).step);
    }

    // Tests in a separate imported module need their own test artifact.
    for ([_][]const u8{ "src/hal/system/s31_launch.zig", "src/s31_startup_ownership_test.zig", "src/cpus/s31_primary_entry.zig", "src/cpus/esp_riscv/clic.zig", "src/cpus/esp_riscv/s31_rom_layout.zig", "src/cpus/esp_riscv/s31_pma.zig", "src/cpus/esp_riscv/s31_pmp.zig", "src/s31_clocks_test.zig", "src/hal/gdma/s31.zig", "src/hal/timer/s31.zig", "src/hal/rmt/s31.zig", "src/hal/ledc/s31.zig", "src/hal/pcnt/s31.zig", "src/hal/mcpwm/s31.zig", "src/hal/adc/s31.zig", "src/hal/s31_bus_logic_test.zig", "src/hal/p4_core_test.zig", "src/boards/p4_console_selection.zig" }) |path| {
        const logic_test = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = b.graph.host,
        }) });
        logic_test.root_module.addImport("shared-registers", b.createModule(.{ .root_source_file = b.path("src/shared_registers.zig") }));
        test_step.dependOn(&b.addRunArtifact(logic_test).step);
    }

    const sd_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/hal/sdmmc/controller_test.zig"),
        .target = b.graph.host,
    }) });
    sd_tests.root_module.addImport("sd-host", b.createModule(.{
        .root_source_file = b.path("../../../drivers/src/base/SD_Host.zig"),
    }));
    test_step.dependOn(&b.addRunArtifact(sd_tests).step);

    const emac_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/hal/emac_test.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "phy_c22", .module = b.createModule(.{
            .root_source_file = b.dependency("drivers", .{}).path("src/net/phy_c22.zig"),
        }) }},
    }) });
    test_step.dependOn(&b.addRunArtifact(emac_tests).step);

    const interrupt_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/interrupt_encoding.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(interrupt_tests).step);

    const cpu_without_hal = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/cpu_without_hal_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const cpu_module = b.createModule(.{
        .root_source_file = b.path("src/cpus/esp_riscv.zig"),
    });
    cpu_module.addImport("shared-registers", b.createModule(.{
        .root_source_file = b.path("src/shared_registers.zig"),
    }));
    cpu_module.addImport("microzig", cpu_without_hal.root_module);
    cpu_module.addImport("interrupt-encoding", b.createModule(.{
        .root_source_file = b.path("src/hal/interrupt_encoding.zig"),
    }));
    cpu_without_hal.root_module.addImport("esp-cpu", cpu_module);
    test_step.dependOn(&b.addRunArtifact(cpu_without_hal).step);

    // The C6 CLINT/peripheral interrupt split is pure data and testable on the host.
    const c6_interrupt_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cpus/esp_riscv/esp32_c6.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(c6_interrupt_tests).step);

    const phy_source_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/source_check_phy_test.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_phy_source_tests = b.addRunArtifact(phy_source_tests);
    run_phy_source_tests.setCwd(b.path("."));
    // It reads src/hal at run time, so a cached pass would hide a source change.
    run_phy_source_tests.has_side_effects = true;
    test_step.dependOn(&run_phy_source_tests.step);

    const rng_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/rng.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(rng_tests).step);

    for ([_][]const u8{ "ESP32-C6", "ESP32-H2" }) |chip_name| {
        const sar_options = b.addOptions();
        sar_options.addOption([]const u8, "chip_name", chip_name);
        const sar_host = b.createModule(.{ .root_source_file = b.path("src/hal/test_sar_microzig.zig") });
        sar_host.addOptions("sar-test-options", sar_options);
        const sar_tests = b.createModule(.{
            .root_source_file = b.path("src/hal/test_rng_sar.zig"),
            .target = target,
            .optimize = optimize,
        });
        sar_tests.addImport("microzig", sar_host);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = sar_tests })).step);

        const adc_options = b.addOptions();
        adc_options.addOption([]const u8, "chip_name", chip_name);
        const adc_host = b.createModule(.{ .root_source_file = b.path("src/hal/adc_host.zig") });
        adc_host.addOptions("options", adc_options);
        adc_host.addImport("drivers", b.createModule(.{ .root_source_file = b.path("../../../drivers/src/root.zig") }));
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{
            .name = b.fmt("adc-init-{s}", .{chip_name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/hal/adc_init_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "microzig", .module = adc_host },
                    .{ .name = "shared-registers", .module = b.createModule(.{ .root_source_file = b.path("src/shared_registers.zig") }) },
                },
            }),
        })).step);

        const panic_tests = b.addTest(.{
            .root_module = sar_tests,
            .test_runner = .{ .path = b.path("src/hal/test_panic_runner.zig"), .mode = .simple },
        });
        for ([_][]const u8{
            "SAR explicit stop reports the failed source clear after cleanup",
            "SAR RF hold reports the failed calibration clear after cleanup",
            "ADC initialization succeeds after later SAR writes confirm the bus drained",
        }) |test_name| {
            const run = b.addRunArtifact(panic_tests);
            run.addArg(test_name);
            test_step.dependOn(&run.step);
        }
    }

    // The ECC driver and the BLE SMP's P-256 operations on each chip's register model; p256-ct at
    // ReleaseFast, as images import it.
    const ecc_p256_ct = b.dependency("p256_ct", .{ .target = target, .optimize = .fast }).module("p256_ct");
    for ([_][]const u8{ "src/hal/test_ecc_h2_microzig.zig", "src/hal/test_ecc_c6_microzig.zig" }) |fake| {
        const ecc_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/hal/test_ecc.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        ecc_tests.root_module.addImport("microzig", b.createModule(.{
            .root_source_file = b.path(fake),
        }));
        ecc_tests.root_module.addImport("p256_ct", ecc_p256_ct);
        ecc_tests.root_module.addImport("shared-registers", b.createModule(.{
            .root_source_file = b.path("src/shared_registers.zig"),
        }));
        test_step.dependOn(&b.addRunArtifact(ecc_tests).step);
    }

    const h2_clock_tests = b.createModule(.{
        .root_source_file = b.path("src/hal/test_clocks_h2.zig"),
        .target = target,
        .optimize = optimize,
    });
    h2_clock_tests.addImport("microzig", b.createModule(.{
        .root_source_file = b.path("src/hal/test_clocks_h2_microzig.zig"),
    }));
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = h2_clock_tests })).step);
    const h2_clock_panics = b.addTest(.{
        .root_module = h2_clock_tests,
        .test_runner = .{ .path = b.path("src/hal/test_panic_runner.zig"), .mode = .simple },
    });
    for ([_][]const u8{ "an ECC calculation", "an RSA operation" }) |engine| {
        const run = b.addRunArtifact(h2_clock_panics);
        run.addArg(b.fmt("a change of the crypto clock during {s} panics before any write", .{engine}));
        test_step.dependOn(&run.step);
    }

    for ([_]struct { name: []const u8, root: []const u8, microzig: []const u8 }{
        .{ .name = "c6-system", .root = "src/hal/test_system_c6.zig", .microzig = "src/hal/test_system_c6_microzig.zig" },
        .{ .name = "h2-system", .root = "src/hal/test_system_h2.zig", .microzig = "src/hal/test_system_h2_microzig.zig" },
    }) |system| {
        const system_tests = b.addTest(.{
            .name = system.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(system.root),
                .target = target,
                .optimize = optimize,
            }),
        });
        system_tests.root_module.addImport("microzig", b.createModule(.{
            .root_source_file = b.path(system.microzig),
        }));
        system_tests.root_module.addImport("shared-registers", b.createModule(.{
            .root_source_file = b.path("src/shared_registers.zig"),
        }));
        test_step.dependOn(&b.addRunArtifact(system_tests).step);
    }

    const gdma_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/gdma.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(gdma_tests).step);

    const spi_host = b.createModule(.{ .root_source_file = b.path("src/hal/test_spi_microzig.zig") });
    spi_host.addImport("core-utilities", b.createModule(.{ .root_source_file = b.path("../../../core/src/utilities.zig") }));
    const spi_tests = b.addTest(.{
        .name = "spi",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/test_spi.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    spi_tests.root_module.addImport("microzig", spi_host);
    test_step.dependOn(&b.addRunArtifact(spi_tests).step);

    const cat_exe = b.addExecutable(.{
        .name = "cat",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/cat.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    b.installArtifact(cat_exe);
}

fn make_p4_target(dep: *std.Build.Dependency, imports: ESP_CPU_Imports, hal: microzig.HardwareAbstractionLayer, revision: P4_Revision) *const microzig.Target {
    const b = dep.builder;
    const limits = revision.limits();
    const target: microzig.Target = .{
        .dep = dep,
        .preferred_binary_format = .{ .esp = .{
            .chip_id = .esp32_p4,
            .min_rev = limits.min,
            .max_rev = limits.max,
            .app_partition_size = default_app_partition_size,
            .flash_mode = .dio,
            .flash_size = .@"16mb",
            .flash_freq = .@"80m",
        } },
        .zig_target = .{
            .cpu_arch = .riscv32,
            .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
            // ESP-IDF v6.1.1 soc/project_include.cmake selects B only for v3.
            .cpu_features_add = std.Target.riscv.featureSet(if (revision == .v3)
                &.{ .m, .a, .f, .c, .zicsr, .zifencei, .b }
            else
                &.{ .m, .a, .f, .c, .zicsr, .zifencei }),
            .os_tag = .freestanding,
            .abi = .eabi,
        },
        .cpu = .{
            .name = "esp_riscv",
            .root_source_file = b.path("src/cpus/esp_riscv.zig"),
            .imports = imports.for_chip(b, .esp32_p4, .image),
        },
        .chip = .{
            .name = "ESP32-P4",
            .url = "https://www.espressif.com/en/products/socs/esp32-p4",
            .register_definition = .{ .svd = b.path("src/chips/ESP32-P4.svd") },
            .patch_files = &.{b.path("patches/esp32_p4.zon")},
            .memory_regions = if (revision == .v3) &.{
                p4_irom,
                .{ .name = "IRAM", .tag = .ram, .offset = 0x4ff2_0000, .length = 0x8dbc0, .access = .rwx },
                .{ .name = "BOOT_RAM", .offset = 0x4ffa_dbc0, .length = 0x400, .access = .rwx },
            } else &.{
                p4_irom,
                .{ .name = "IRAM", .tag = .ram, .offset = 0x4ff0_0000, .length = 0x2b7c0, .access = .rwx },
                .{ .name = "BOOT_RAM", .offset = 0x4ff2_b7c0, .length = 0x400, .access = .rwx },
                .{ .name = "DRAM_HIGH", .offset = 0x4ff4_0000, .length = 0x60000, .access = .rw },
            },
        },
        .hal = .{ .root_source_file = hal.root_source_file, .imports = std.mem.concat(b.allocator, Import, &.{ hal.imports, &.{.{ .name = "link", .module = b.dependency("link", .{}).module("link") }} }) catch @panic("OOM") },
        .linker_script = .{
            .generate = .memory_regions,
            .file = generate_linker_script(dep, b.fmt("p4_{t}.ld", .{revision}), &.{
                b.path("ld/esp32_p4/image_boot_sections.ld"),
                b.path(b.fmt("ld/esp32_p4/rom_{t}.ld", .{revision})),
            }),
        },
    };
    return target.derive(.{});
}

// IDF v6.1.1 esp_system/ld/esp32p4/memory.ld.in, 128 KiB L2 cache,
// and soc/esp32p4/include/soc/soc.h (flash mapping).
const p4_irom: microzig.MemoryRegion = .{ .name = "IROM", .offset = 0x4000_0000, .length = 0x0400_0000, .access = .rx };

const Chip = enum {
    esp32_c3,
    esp32_c6,
    esp32_h2,
    esp32_s31,
    esp32_p4,
};

const BootMode = enum {
    direct,
    image,
};

/// The imports of `src/cpus/esp_riscv.zig`, shared by every HP-core target so that a chip
/// cannot miss one; only `cpu-config` differs per chip.
const ESP_CPU_Imports = struct {
    riscv32_common: *std.Build.Module,
    rtt: *std.Build.Module,
    shared_registers: *std.Build.Module,
    interrupt_encoding: *std.Build.Module,

    fn for_chip(self: ESP_CPU_Imports, b: *std.Build, chip: Chip, boot_mode: BootMode) []const Import {
        return b.allocator.dupe(Import, &.{
            .{ .name = "cpu-config", .module = get_cpu_config(b, chip, boot_mode) },
            .{ .name = "riscv32-common", .module = self.riscv32_common },
            .{ .name = "rtt", .module = self.rtt },
            .{ .name = "shared-registers", .module = self.shared_registers },
            .{ .name = "interrupt-encoding", .module = self.interrupt_encoding },
        }) catch @panic("OOM");
    }
};

fn get_cpu_config(b: *std.Build, chip: Chip, boot_mode: BootMode) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(Chip, "chip", chip);
    options.addOption(BootMode, "boot_mode", boot_mode);
    return b.createModule(.{
        .root_source_file = options.getOutput(),
    });
}

fn generate_linker_script(
    dep: *std.Build.Dependency,
    output_name: []const u8,
    input_paths: []const std.Build.LazyPath,
) std.Build.LazyPath {
    const b = dep.builder;
    const cat_exe = dep.artifact("cat");

    const run = b.addRunArtifact(cat_exe);
    for (input_paths) |path| {
        run.addFileArg(path);
    }
    return run.addOutputFileArg(output_name);
}

fn wifi_headers(b: *std.Build, esp_wifi_sys_dep: *std.Build.Dependency, chip_name: []const u8, radio_resolved_zig_target: std.Build.ResolvedTarget) *std.Build.Module {
    const translate_c = b.addTranslateC(.{
        .root_source_file = esp_wifi_sys_dep.path("c/include/include.h"),
        .target = radio_resolved_zig_target,
        .optimize = .Debug,
        .link_libc = false,
    });

    translate_c.addIncludePath(b.path("src/hal/radio/libc_dummy_include"));
    translate_c.addIncludePath(esp_wifi_sys_dep.path("c/headers"));
    translate_c.addIncludePath(esp_wifi_sys_dep.path("c/include"));
    translate_c.addIncludePath(esp_wifi_sys_dep.path(b.fmt("c/include/{s}", .{chip_name})));
    translate_c.addIncludePath(esp_wifi_sys_dep.path(b.fmt("c/headers/{s}", .{chip_name})));

    // A private module: the package can only register one module per name and there is one
    // of these per supported chip.
    return translate_c.createModule();
}

fn make_esp_wifi_driver_module(
    b: *std.Build,
    esp_wifi_sys_dep: *std.Build.Dependency,
    chip_name: []const u8,
    target_query: std.Target.Query,
) *std.Build.Module {
    const radio_resolved_zig_target = b.resolveTargetQuery(target_query);
    const mod = wifi_headers(b, esp_wifi_sys_dep, chip_name, radio_resolved_zig_target);
    mod.addLibraryPath(esp_wifi_sys_dep.path(b.fmt("esp-wifi-sys-{s}/libs", .{chip_name})));

    mod.linkSystemLibrary(if (std.mem.eql(u8, chip_name, "esp32c6")) "ble_app" else "btdm_app", .{});

    inline for (&.{
        "btbb",
        "coexist",
        "core",
        "espnow",
        "mesh",
        "net80211",
        "phy",
        "pp",
        "regulatory",
        "smartconfig",
        "wapi",
        "wpa_supplicant",
    }) |library| {
        mod.linkSystemLibrary(library, .{});
    }

    mod.linkSystemLibrary("printf", .{
        .weak = true,
    });

    return mod;
}
