const std = @import("std");
const Import = std.Build.Module.Import;
const microzig = @import("microzig/build-internals");

const Self = @This();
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
    esp32_c6_lp: *const microzig.Target,
    esp32_c6_lp_bench: *const microzig.Target,
    esp32_c6_direct_boot: *const microzig.Target,
    esp32_c6_flashless: *const microzig.Target,
},

boards: struct {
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
                            b.path("ld/esp32_c3/common_sections.ld"),
                            b.path("ld/esp32_c3/rom_functions.ld"),
                        },
                    ),
                },
            }),
            .esp32_c3_flashless = chip_esp32_c3.derive(.{
                .ram_image = true,
                .linker_script = .{
                    .generate = .memory_regions,
                    .file = generate_linker_script(
                        dep,
                        "final.ld",
                        &.{
                            b.path("ld/esp32_c3/flashless_sections.ld"),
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
                            c6_rom_reset,
                        },
                    ),
                },
            }),
            .esp32_c6_flashless = chip_esp32_c6.derive(.{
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
                            c6_rom_reset,
                        },
                    ),
                },
            }),
        },
        .boards = .{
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

fn uses_boot_layout(target: *const microzig.Target, stock: *const microzig.Target) bool {
    const script = target.linker_script.file orelse return false;
    return target.ram_image == stock.ram_image and
        target.linker_script.generate == .memory_regions and
        script == .generated and script.generated.index == stock.linker_script.file.?.generated.index and
        script.generated.up == 0 and script.generated.sub_path.len == 0;
}

/// Preserve cache-off execution for a C6 or H2 image-boot application opting into
/// the portable 802.15.4 MAC. Custom scripts must follow the image-boot layout.
pub fn with_portable_ieee802154(_: Self, target: *const microzig.Target) *const microzig.Target {
    const dep = target.dep;
    var hal = target.hal.?;
    var cpu = target.cpu.?;
    var chip = target.chip;
    const b = dep.builder;
    const is_h2 = std.mem.eql(u8, chip.name, "ESP32-H2");
    hal.root_source_file = portable_radio_hal_source(b);
    if (is_h2) {
        for (hal.imports) |entry| {
            if (std.mem.eql(u8, entry.name, "esp-h2-ble-archives"))
                @panic("with_portable_ieee802154 cannot be combined with with_ble");
        }
        cpu.root_source_file = h2_portable_cpu_source(b);
        chip.patch_files = std.mem.concat(b.allocator, std.Build.LazyPath, &.{ chip.patch_files, &.{
            b.path("patches/esp32_h2_ieee802154.zon"),
        } }) catch @panic("OOM");
        const sys = b.lazyDependency("esp-wifi-sys", .{}).?;
        const btbb = b.createModule(.{
            .root_source_file = b.addWriteFiles().add("h2_ieee802154_archives.zig", ""),
            .target = b.resolveTargetQuery(target.zig_target),
        });
        btbb.addObjectFile(sys.path("esp-wifi-sys-esp32h2/libs/libbtbb.a"));
        hal.imports = std.mem.concat(b.allocator, Import, &.{ target.hal.?.imports, &.{
            .{ .name = "esp-h2-ieee802154-archives", .module = btbb },
        } }) catch @panic("OOM");
    }
    var linker_script = target.linker_script;
    // Fragments supply the sections and rely on MicroZig for the memory map.
    if (linker_script.generate != .none) linker_script.generate = .memory_regions;
    const inputs = [_]std.Build.LazyPath{
        b.path(h2_runtime_rom),
        b.path("ld/esp32_c6/ieee802154_portable.ld"),
        linker_script.file orelse @panic("with_portable_ieee802154 requires a target linker script"),
    };
    linker_script.file = generate_linker_script(dep, "ieee802154_portable.ld", if (is_h2) &inputs else inputs[1..]);
    return target.derive(.{
        .cpu = cpu,
        .chip = chip,
        .hal = hal,
        .linker_script = linker_script,
    });
}

fn replace_source(b: *std.Build, source: []const u8, old: []const u8, new: []const u8) []const u8 {
    if (std.mem.count(u8, source, old) != 1) @panic("expected one portable target source anchor");
    return std.mem.replaceOwned(u8, b.allocator, source, old, new) catch @panic("OOM");
}

/// The derived HAL shares the scheduler's implementation, with a cache-off
/// dispatch guard and one extra priority above the application's range.
/// Keep the stock source paths and ELF symbol numbering for other images.
fn portable_radio_hal_source(b: *std.Build) std.Build.LazyPath {
    const edits = [_][2][]const u8{
        .{ "enum(@Int(.unsigned, rtos_options.priority_bits))", "enum(scheduler_priority_type)" },
        .{ "std.math.maxInt(@typeInfo(@This()).@\"enum\".tag_type)", "std.math.maxInt(@Int(.unsigned, rtos_options.priority_bits))" },
        .{ "    assert(options.priority != .idle);", "    assert(options.priority != .idle);\n    require_application_priority(options.priority);" },
        .{
            "pub fn change_priority(task: *Task, new_priority: Priority) void {",
            \\const phy_priority: Priority = @fromBackingInt(@backingInt(Priority.highest) + 1);
            \\
            \\fn require_application_priority(priority: Priority) void {
            \\    if (@backingInt(priority) > @backingInt(Priority.highest))
            \\        @panic("priority is reserved by the portable PHY scheduler");
            \\}
            \\
            \\pub fn reserve_phy_priority(task: *Task) void {
            \\    const cs = enter_critical_section();
            \\    defer cs.leave();
            \\    set_base_priority(task, phy_priority);
            \\    yield_from_isr();
            \\}
            \\
            \\pub fn change_priority(task: *Task, new_priority: Priority) void {
            \\    require_application_priority(new_priority);
        },
        .{
            "    // if there is a higher priority task ready switch to it",
            \\    // Leave expired tasks ready and return to the cache owner.
            \\    // The next tick can dispatch them once flash is accessible.
            \\    if (!host_test and cache_off()) return;
            \\
            \\    // if there is a higher priority task ready switch to it
        },
        .{
            "    const current_task, const next_task = yield_inner(action);",
            \\    if (cache_off()) {
            \\        // A cache-off owner must restore flash before blocking.
            \\        if (action != .reschedule) @trap();
            \\        return;
            \\    }
            \\    const current_task, const next_task = yield_inner(action);
        },
    };
    var scheduler: []const u8 = @embedFile("src/hal/rtos.zig");
    for (edits) |edit| scheduler = replace_source(b, scheduler, edit[0], edit[1]);
    scheduler = std.mem.concat(b.allocator, u8, &.{
        scheduler,
        \\
        \\const cache_off = @import("rtos_cache_off.zig").cache_off;
        \\const scheduler_priority_type = blk: {
        \\    const application_bits = rtos_options.priority_bits;
        \\    if (application_bits == 0) @compileError("the portable scheduler requires at least one application priority bit");
        \\    break :blk @Int(.unsigned, @as(u6, application_bits) + 1);
        \\};
        \\
    }) catch @panic("OOM");

    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(b.path("src/hal"), "hal", .{ .exclude_extensions = &.{"rtos.zig"} });
    _ = files.add("hal/rtos.zig", scheduler);
    _ = files.addCopyFile(b.path("src/hal.zig"), "hal.zig");
    return files.addCopyFile(b.path("src/hal_ieee802154_portable.zig"), "hal_ieee802154_portable.zig");
}

/// Only portable H2 needs a private vector for its PHY scheduler. Resolve
/// those vectors on the derived CPU source so stock builds keep their ELF
/// symbol numbering and therefore their packaged digest.
fn h2_portable_cpu_source(b: *std.Build) std.Build.LazyPath {
    var source: []const u8 = @embedFile("src/cpus/esp_riscv.zig");
    for ([_][]const u8{ "@tagName(int)", "field_name" }) |name| {
        const stock = b.fmt("@field(microzig.options.interrupts, {s})", .{name});
        const private = b.fmt("microzig.hal.interrupt_at({s})", .{name});
        source = replace_source(b, source, stock, private);
    }
    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(b.path("src/cpus/esp_riscv"), "esp_riscv", .{});
    return files.add("esp_riscv.zig", source);
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const target = b.standardTargetOptions(.{});

    const test_step = b.step("test", "Run platform agnostic unit tests");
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
        const HostRadios = enum { coex, portable_phy, wifi_disabled, wifi_only, ble_only, h2_ble_only };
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
                const options = b.addOptions();
                options.addOption(bool, "wifi", radios != .wifi_disabled);
                options.addOption(bool, "coex", radios != .wifi_only);
                host_microzig.addOptions("test-radio-options", options);
                host_microzig.addImport("core-allocator", b.createModule(.{ .root_source_file = b.path("../../../core/src/allocator.zig") }));
            }
            host_microzig.addImport("drivers", b.createModule(.{ .root_source_file = b.path("../../../drivers/src/root.zig") }));
            const unit_tests = b.addTest(.{
                .name = b.fmt("hal-host-{s}", .{@tagName(radios)}),
                .root_module = b.createModule(.{
                    .root_source_file = if (radios == .portable_phy)
                        portable_radio_hal_source(b).dirname().path(b, "hal.zig")
                    else
                        b.path("src/hal.zig"),
                    .target = target,
                    .optimize = optimize,
                }),
                .filters = switch (radios) {
                    .coex => &.{},
                    .portable_phy => &.{"portable PHY exact inheritance"},
                    .wifi_disabled => &.{"public Wi-Fi init validates options before acquiring a session"},
                    .wifi_only => &.{
                        "hal.radio.wifi.test.",
                        "legacy millisecond and microsecond rearm",
                        "timer worker rescans",
                        "timer worker dispatches",
                        "timer worker stops",
                    },
                    .ble_only => &.{ "BLE-only ", "BLE controller " },
                    .h2_ble_only => &.{ "BLE controller ", "BLE-only NPL" },
                },
            });
            host_microzig.addImport("hal-under-test", unit_tests.root_module);
            unit_tests.root_module.addImport("shared-registers", b.createModule(.{
                .root_source_file = b.path("src/shared_registers.zig"),
            }));
            unit_tests.root_module.addImport("microzig", host_microzig);
            unit_tests.root_module.addImport("esp-wifi-driver", headers);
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
                .{ "timer setfn panics when allocation fails", "radio timer_setfn: out of memory" },
                .{ "public raw TX honors the claim and rejects a nested blocking write", "" },
                .{ "BLE-only NPL event init panics when the event pool is exhausted", "BLE NPL event pool exhausted" },
            } else if (radios == .h2_ble_only) &.{
                .{ "H2 callout init panics when the callout allocation fails", "BLE NPL allocation failed" },
                .{ "BLE-only NPL event init panics when the event pool is exhausted", "BLE NPL event pool exhausted" },
                .{ "BLE-only NPL callout init handles event pool exhaustion", "BLE NPL event pool exhausted" },
            } else if (radios == .ble_only) &.{
                .{ "BLE-only NPL event init panics when the event pool is exhausted", "BLE NPL event pool exhausted" },
            } else &.{
                .{ "timer worker cannot release its own final reference", "radio timer worker cannot release its own final reference" },
                .{ "installed Wi-Fi ISR give and yield request deferred dispatch", "" },
                .{ "ISR queue send and yield are silent with OSI debug logging enabled", "" },
            };
            const scheduler_probe = "RTOS invalid scheduler entry points panic";
            const timer_probe = "legacy ISR timer slots reject registration and deletion";
            const raw_tx_probe = "public raw TX without lock_tx rejects the caller";
            const usj_activation_probe = "interrupt activation rejects a live call-driven transfer";
            const usj_recovery_test = "held bounded raw TX recovers a previous timeout within the next deadline";
            const probe_filters = b.allocator.alloc([]const u8, probes.len + @as(usize, if (radios == .coex) 5 else 0)) catch @panic("out of memory");
            for (probes, probe_filters[0..probes.len]) |probe, *filter| filter.* = probe[0];
            if (radios == .coex) probe_filters[probes.len..][0..5].* = .{ scheduler_probe, timer_probe, raw_tx_probe, usj_activation_probe, usj_recovery_test };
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
    for ([_][]const u8{
        "src/hal/radio/ieee802154/reference_model.zig",
        "src/hal/radio/ieee802154_portable_tests.zig",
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
        test_step.dependOn(&b.addRunArtifact(radio_tests).step);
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
    for ([_][]const u8{
        ".{ .wifi = false }",
        ".{ .ieee802154 = true }",
        ".{ .wifi = false, .ble = true, .ieee802154 = true }",
        ".{ .ble = true, .ieee802154 = true }",
    }, [_][]const u8{
        "hal.radio.radios requires one selected radio",
        "hal.radio.radios: wifi + ieee802154 together is not supported; the only supported multi-radio selection is wifi + ble",
        "hal.radio.radios: ble + ieee802154 together is not supported; the only supported multi-radio selection is wifi + ble",
        "hal.radio.radios: wifi + ble + ieee802154 together is not supported; the only supported multi-radio selection is wifi + ble",
    }, 0..) |selection, expected, index| {
        const invalid = b.addObject(.{
            .name = "invalid-radio-selection",
            .root_module = b.createModule(.{
                .root_source_file = selections.add(b.fmt("selection-{d}.zig", .{index}), b.fmt(
                    "comptime {{ @import(\"radios\").Radios.validate({s}); }}",
                    .{selection},
                )),
                .target = b.graph.host,
            }),
        });
        invalid.root_module.addImport("radios", radios);
        invalid.expect_errors = .{ .contains = expected };
        test_step.dependOn(&invalid.step);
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

    // Tests in a separate imported module need their own test artifact.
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

        const panic_tests = b.addTest(.{
            .root_module = sar_tests,
            .test_runner = .{ .path = b.path("src/hal/test_sar_panic_runner.zig"), .mode = .simple },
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

    const ecc_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/ecc.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    ecc_tests.root_module.addImport("microzig", b.createModule(.{
        .root_source_file = b.path("src/hal/test_ecc_h2_microzig.zig"),
    }));
    test_step.dependOn(&b.addRunArtifact(ecc_tests).step);

    const gdma_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hal/gdma.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(gdma_tests).step);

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

const Chip = enum {
    esp32_c3,
    esp32_c6,
    esp32_h2,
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
