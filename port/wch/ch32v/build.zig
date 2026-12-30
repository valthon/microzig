const std = @import("std");
const microzig = @import("microzig/build-internals");
const CPU_Name = @import("src/cpus/main.zig").CPU_Name;

// Technical reference manuals:
// 003: https://ch32-riscv-ug.github.io/CH32V003/datasheet_en/CH32V003RM.PDF
// 20x, 30x, 31x: https://static.chipdip.ru/lib/820/DOC059820997.pdf
const Self = @This();

const kib = 1024;

const Variant = enum {
    legacy,
    v203_d6,
    v203_d8,
    v208,
    v30x,
    v30x_d8c,
    v307,
};

const BaseChip = struct {
    name: []const u8,
    cpu_features: std.Target.Cpu.Feature.Set,
    cpu_name: CPU_Name,
    cpu_file: std.Build.LazyPath,
    hal_file: std.Build.LazyPath,
    svd: std.Build.LazyPath,

    fn create(self: BaseChip, dep: *std.Build.Dependency, flash_size: u64, ram_size: u64, variant: Variant) *microzig.Target {
        const b = dep.builder;

        const cpu_imports: []std.Build.Module.Import = b.allocator.dupe(std.Build.Module.Import, &.{
            .{
                .name = "riscv32-common",
                .module = b.dependency("microzig/modules/riscv32-common", .{}).module("riscv32-common"),
            },
            .{
                .name = "cpu_impl",
                .module = std.Build.Module.create(b, .{ .root_source_file = self.cpu_file }),
            },
        }) catch @panic("out of memory");

        const mem: []const microzig.MemoryRegion = &.{
            .{ .tag = .flash, .offset = 0x0, .length = flash_size, .access = .rx },
            // WCH EVT Link.ld maps SRAM as xrw; flash.ld places .ram_text there.
            .{ .tag = .ram, .offset = 0x20000000, .length = ram_size, .access = if (variant == .legacy) .rw else .rwx },
        };
        const mem_alloc = b.allocator.dupe(microzig.MemoryRegion, mem) catch @panic("out of memory");

        const ethernet = variant == .v307;
        const hal_imports = b.allocator.alloc(std.Build.Module.Import, if (ethernet) 2 else 1) catch @panic("out of memory");
        hal_imports[0] = .{ .name = "variant", .module = variant_module(b, variant, flash_size) };
        if (ethernet) hal_imports[1] = .{ .name = "link", .module = b.dependency("link", .{}).module("link") };
        const ret = b.allocator.create(microzig.Target) catch @panic("out of memory");

        // DS V2.7 Table 2-1 for V203. Use a conservative 32 KiB
        // on the families whose configurable minimum is not established.
        const r0wait_size = switch (variant) {
            .v203_d6, .v203_d8 => flash_size,
            else => 32 * kib,
        };
        ret.* = .{
            .dep = dep,
            .preferred_binary_format = .binary,
            .zig_target = std.Target.Query{
                .cpu_arch = .riscv32,
                .cpu_model = .{
                    .explicit = if (ethernet)
                        &std.Target.riscv.cpu.generic_rv32 // LLVM CPU name for the Ethernet example's C sources.
                    else
                        &std.Target.riscv.cpu.generic,
                },
                .cpu_features_add = self.cpu_features,
                .os_tag = .freestanding,
                .abi = .eabi,
            },
            .cpu = .{
                .name = @tagName(self.cpu_name),
                .root_source_file = dep.path("src/cpus/main.zig"),
                .imports = cpu_imports,
            },
            .chip = .{
                .name = self.name,
                .memory_regions = mem_alloc,
                .patch_files = if (ethernet)
                    b.allocator.dupe(std.Build.LazyPath, &.{b.path("patches/ch32v307.zon")}) catch @panic("out of memory")
                else
                    &.{},
                .register_definition = .{
                    .svd = self.svd,
                },
            },
            .linker_script = if (variant == .legacy) .{} else .{
                .file = b.addWriteFiles().add("flash.ld", b.fmt("ch32v_r0wait_size = {d};\n{s}", .{ r0wait_size, @embedFile("src/linker/flash.ld") })),
                .generate = .memory_regions,
            },
            .hal = .{
                .root_source_file = self.hal_file,
                .imports = hal_imports,
            },
            .patch_elf = if (variant == .legacy) null else check_usbd_placement,
        };

        return ret;
    }
};

/// The USBD placement check ("Merged-stage code placement" in docs/design/usb-device.md),
/// installed so that a firmware fixture can run it on an ELF.
const usbd_placement_check_name = "ch32v-usbd-placement-check";

/// `patch_elf` of the V20x and V30x targets: runs the USBD placement check on the linked ELF
/// and returns the copy it writes only when the check passes, so that everything MicroZig
/// builds from the ELF depends on the check. An image without USBD is copied unchecked.
fn check_usbd_placement(dep: *std.Build.Dependency, elf: std.Build.LazyPath) std.Build.LazyPath {
    const run = dep.builder.addRunArtifact(dep.artifact(usbd_placement_check_name));
    run.addFileArg(elf);
    return run.addOutputFileArg("checked.elf");
}

// Generated with:
// curl 'https://www.wch-ic.com/api/product_tables/47?page=1&limit=100' |
// jq -r '.data[] | select(.["Part NO."] | startswith("CH32V")) | [ "    ", (.["Part NO."] | ascii_downcase), ": *const microzig.Target, // ", .Flash, " / ", .SRAM, " / ", .Freq ] | join("")' |
// awk 'match($0, /    ch32v/) { $0 = substr($0, 1, RSTART+11) "x" substr($0, RSTART+13, 1) substr($0, RSTART+16) }; {print}' |
// sort -n | uniq
chips: struct {
    ch32v003x4: *const microzig.Target, // 16K / 2K / 48MHz
    ch32v103x6: *const microzig.Target, // 32K / 10K / 80MHz
    ch32v103x8: *const microzig.Target, // 64K / 20K / 80MHz
    ch32v203x6: *const microzig.Target, // 32K / 10K / 144MHz
    ch32v203x8: *const microzig.Target, // 64K / 20K / 144MHz
    ch32v203xb: *const microzig.Target, // 128K / 64K / 144MHz
    ch32v208xb: *const microzig.Target, // 128K / 64K / 144MHz
    ch32v303xb: *const microzig.Target, // 128K / 32K / 144MHz
    ch32v303xc: *const microzig.Target, // 256K / 64K / 144MHz
    ch32v305xb: *const microzig.Target, // 128K / 32K / 144MHz
    ch32v307xc: *const microzig.Target, // 256K / 64K / 144MHz
},

boards: struct {
    ch32v003: struct {
        ch32v003f4p6_r0_1v1: *const microzig.Target,
    },
    ch32v103: struct {
        ch32v103r_r1_1v1: *const microzig.Target,
    },
    ch32v203: struct {
        suzuduino_uno_v1b: *const microzig.Target,
        lana_tny: *const microzig.Target,
        qtpy_ch32v203: *const microzig.Target,
        /// The QT Py CH32V203 with the image behind the UF2 loader in uf2_loader/.
        qtpy_ch32v203_uf2: *const microzig.Target,
        nano_ch32v203: *const microzig.Target,
    },
    ch32v305: struct {
        nano_ch32v305: *const microzig.Target,
    },
    ch32v307: struct {
        ch32v307v_r1_1v0: *const microzig.Target,
        yd_ch32v307vct6: *const microzig.Target,
        /// The YD-CH32V307VCT6 with `hal.usb` on USBFS instead of USBHS.
        yd_ch32v307vct6_usbfs: *const microzig.Target,
    },
},

pub fn init(dep: *std.Build.Dependency) ?Self {
    const b = dep.builder;

    const chip_ch32v003_base: BaseChip = .{
        .name = "CH32V003", // <name/> from SVD
        .cpu_features = std.Target.riscv.featureSet(&.{ .@"32bit", .e, .c, .xwchc, .zicsr, .zifencei }),
        .cpu_name = .@"qingkev2-rv32ec",
        .cpu_file = b.path("src/cpus/qingkev2-rv32ec.zig"),
        .hal_file = b.path("src/hals/ch32v003.zig"),
        .svd = b.path("src/chips/ch32v003.svd"),
    };

    const chip_ch32v103_base: BaseChip = .{
        .name = "CH32V103", // <name/> from SVD
        .cpu_features = std.Target.riscv.featureSet(&.{ .@"32bit", .i, .m, .a, .c, .xwchc, .zicsr, .zifencei }),
        .cpu_name = .@"qingkev3-rv32imac",
        .cpu_file = b.path("src/cpus/qingkev3-rv32imac.zig"),
        .hal_file = b.path("src/hals/ch32v103.zig"),
        .svd = b.path("src/chips/ch32v103.svd"),
    };

    const chip_ch32v20x_base: BaseChip = .{
        .name = "CH32V20x", // <name/> from SVD
        .cpu_features = std.Target.riscv.featureSet(&.{ .@"32bit", .i, .m, .a, .c, .xwchc, .zicsr, .zifencei }),
        .cpu_name = .@"qingkev4-rv32imac",
        .cpu_file = b.path("src/cpus/qingkev4-rv32imac.zig"),
        .hal_file = b.path("src/hals/ch32v20x.zig"),
        .svd = b.path("src/chips/ch32v20x.svd"),
    };

    const chip_ch32v30x_base: BaseChip = .{
        .name = "CH32V30x", // <name/> from SVD
        .cpu_features = std.Target.riscv.featureSet(&.{ .@"32bit", .i, .m, .a, .c, .f, .xwchc, .zicsr, .zifencei }),
        .cpu_name = .@"qingkev4-rv32imacf",
        .cpu_file = b.path("src/cpus/qingkev4-rv32imacf.zig"),
        .hal_file = b.path("src/hals/ch32v30x.zig"),
        .svd = b.path("src/chips/ch32v30x.svd"),
    };

    const chip_ch32v003x4 = chip_ch32v003_base.create(dep, 16 * kib, 2 * kib, .legacy);
    const chip_ch32v103x6 = chip_ch32v103_base.create(dep, 32 * kib, 10 * kib, .legacy);
    const chip_ch32v103x8 = chip_ch32v103_base.create(dep, 64 * kib, 20 * kib, .legacy);
    const chip_ch32v203x6 = chip_ch32v20x_base.create(dep, 32 * kib, 10 * kib, .v203_d6);
    const chip_ch32v203x8 = chip_ch32v20x_base.create(dep, 64 * kib, 20 * kib, .v203_d6);
    const chip_ch32v203xb = chip_ch32v20x_base.create(dep, 128 * kib, 64 * kib, .v203_d8);
    const chip_ch32v208xb = chip_ch32v20x_base.create(dep, 128 * kib, 64 * kib, .v208);
    const chip_ch32v303xb = chip_ch32v30x_base.create(dep, 128 * kib, 32 * kib, .v30x);
    const chip_ch32v303xc = chip_ch32v30x_base.create(dep, 256 * kib, 64 * kib, .v30x);
    const chip_ch32v305xb = chip_ch32v30x_base.create(dep, 128 * kib, 32 * kib, .v30x_d8c);
    const chip_ch32v307xc = chip_ch32v30x_base.create(dep, 256 * kib, 64 * kib, .v307);

    const board_ch32v003f4p6_r0_1v1 = chip_ch32v003x4.derive(.{
        .board = .{
            .name = "WCH CH32V003F4P6-R0-1v1",
            .url = "https://www.wch-ic.com/products/CH32V003.html",
            .root_source_file = b.path("src/boards/CH32V003F4P6-R0-1v1.zig"),
        },
    });

    const board_ch32v103r_r1_1v1 = chip_ch32v103x8.derive(.{
        .board = .{
            .name = "WCH CH32V103R-R1-1v1",
            .url = "https://github.com/openwch/ch32v103/tree/main/SCHPCB/CH32V103R-R1-1v1",
            .root_source_file = b.path("src/boards/CH32V103-R1-1v1.zig"),
        },
    });

    const board_suzuduino_uno_v1b = chip_ch32v203x8.derive(.{
        .board = .{
            .name = "WCH Suzuduino Uno V1b",
            .url = "https://github.com/verylowfreq/suzuduino-uno-v1",
            .root_source_file = b.path("src/boards/Suzuduino_Uno_V1b.zig"),
        },
    });

    const board_nano_ch32v305 = chip_ch32v305xb.derive(.{
        .board = .{
            .name = "WCH nanoCH32V305",
            .url = "https://github.com/wuxx/nanoCH32V305",
            .root_source_file = b.path("src/boards/nanoCH32V305.zig"),
        },
    });

    const board_ch32v307v_r1_1v0 = chip_ch32v307xc.derive(.{
        .board = .{
            .name = "WCH CH32V307V-R1-1V0",
            .url = "https://github.com/openwch/ch32v307/tree/main/SCHPCB/CH32V307V-R1-1v0",
            .root_source_file = b.path("src/boards/CH32V307V-R1-1v0.zig"),
        },
    });

    const board_yd_ch32v307vct6 = chip_ch32v307xc.derive(.{
        .board = .{
            .name = "YD-CH32V307VCT6",
            .url = "https://riscv.org/blog/yd-ch32v307vct6-risc-v-mcu-board-comes-with-ethernet-and-plenty-of-i-os-jean-luc-aufranc-cnx-software/",
            .root_source_file = b.path("src/boards/YD_CH32V307VCT6.zig"),
        },
    });

    const board_yd_ch32v307vct6_usbfs = chip_ch32v307xc.derive(.{
        .board = .{
            .name = "YD-CH32V307VCT6 (USBFS)",
            .url = "https://riscv.org/blog/yd-ch32v307vct6-risc-v-mcu-board-comes-with-ethernet-and-plenty-of-i-os-jean-luc-aufranc-cnx-software/",
            .root_source_file = b.path("src/boards/YD_CH32V307VCT6_USBFS.zig"),
        },
    });

    const board_lana_tny = chip_ch32v203x6.derive(.{
        .board = .{
            .name = "LANA TNY",
            .url = "https://phyx.be/LANA_TNY/",
            .root_source_file = b.path("src/boards/LANA_TNY.zig"),
        },
    });

    const board_qtpy_ch32v203 = chip_ch32v203x6.derive(.{
        .board = .{
            .name = "Adafruit QT Py CH32V203",
            .url = "https://learn.adafruit.com/adafruit-qt-py-ch32v203",
            .root_source_file = b.path("src/boards/QTPY_CH32V203.zig"),
        },
    });

    const board_qtpy_ch32v203_uf2 = board_qtpy_ch32v203.derive(.{
        .preferred_binary_format = .{ .uf2 = .{ .family_id = .CH32V } },
        .chip = behind_uf2_loader(b, board_qtpy_ch32v203.chip),
        .board = .{
            .name = "Adafruit QT Py CH32V203 (UF2 loader)",
            .url = "https://learn.adafruit.com/adafruit-qt-py-ch32v203",
            .root_source_file = b.path("src/boards/QTPY_CH32V203_UF2.zig"),
        },
    });

    const board_nano_ch32v203 = chip_ch32v203x8.derive(.{
        .board = .{
            .name = "nanoCH32V203",
            .url = "https://github.com/wuxx/nanoCH32V203",
            .root_source_file = b.path("src/boards/nanoCH32V203.zig"),
        },
    });

    return .{
        .chips = .{
            .ch32v003x4 = chip_ch32v003x4,
            .ch32v103x6 = chip_ch32v103x6,
            .ch32v103x8 = chip_ch32v103x8,
            .ch32v203x6 = chip_ch32v203x6,
            .ch32v203x8 = chip_ch32v203x8,
            .ch32v203xb = chip_ch32v203xb,
            .ch32v208xb = chip_ch32v208xb,
            .ch32v303xb = chip_ch32v303xb,
            .ch32v303xc = chip_ch32v303xc,
            .ch32v305xb = chip_ch32v305xb,
            .ch32v307xc = chip_ch32v307xc,
        },

        .boards = .{
            .ch32v003 = .{
                .ch32v003f4p6_r0_1v1 = board_ch32v003f4p6_r0_1v1,
            },
            .ch32v103 = .{
                .ch32v103r_r1_1v1 = board_ch32v103r_r1_1v1,
            },
            .ch32v203 = .{
                .suzuduino_uno_v1b = board_suzuduino_uno_v1b,
                .lana_tny = board_lana_tny,
                .qtpy_ch32v203 = board_qtpy_ch32v203,
                .qtpy_ch32v203_uf2 = board_qtpy_ch32v203_uf2,
                .nano_ch32v203 = board_nano_ch32v203,
            },
            .ch32v305 = .{
                .nano_ch32v305 = board_nano_ch32v305,
            },
            .ch32v307 = .{
                .ch32v307v_r1_1v0 = board_ch32v307v_r1_1v0,
                .yd_ch32v307vct6 = board_yd_ch32v307vct6,
                .yd_ch32v307vct6_usbfs = board_yd_ch32v307vct6_usbfs,
            },
        },
    };
}

const uf2_loader_size = 8 * kib;

/// The flash behind the loader, up to the end of the non-zero-wait area
/// (CH32V203DS0 Table 2-1). Only the first 32 KiB of flash are zero-wait.
fn behind_uf2_loader(b: *std.Build, chip: microzig.Chip) microzig.Chip {
    var result = chip;
    const regions = b.allocator.dupe(microzig.MemoryRegion, chip.memory_regions) catch @panic("out of memory");
    regions[0].offset = uf2_loader_size;
    regions[0].length = 224 * kib - uf2_loader_size;
    result.memory_regions = regions;
    return result;
}

const uf2_loader_c_flags = [_][]const u8{
    "-std=gnu23",
    "-ffreestanding",
    "-fno-builtin",
    "-fno-strict-aliasing",
    "-ffunction-sections",
    "-fdata-sections",
    "-Wall",
    "-Wextra",
    "-Werror",
};

/// A bare C program for the CH32V203 at 8 or 96 MHz, as the UF2 loader and its updater are.
fn add_uf2_loader_program(b: *std.Build, name: []const u8) *std.Build.Step.Compile {
    const program = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .riscv32,
                .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
                .cpu_features_add = std.Target.riscv.featureSet(&.{ .m, .a, .c }),
                .os_tag = .freestanding,
                .abi = .none,
            }),
            .optimize = .small,
            .strip = true,
            .unwind_tables = .none,
            .sanitize_c = .off,
            .stack_protector = false,
            .omit_frame_pointer = true,
        }),
        .use_llvm = true,
        .use_lld = true,
    });
    program.link_gc_sections = true;
    program.bundle_compiler_rt = false;
    return program;
}

/// What `add_uf2_loader` builds: the loader, or a build of it for emulate.py.
const Uf2LoaderBuild = enum {
    loader,
    /// The same bytes with the symbols kept, for the fill test.
    symbols,
    /// The stand-in for an older loader: standin.S moves its code.
    standin,
};

/// The UF2 loader for the CH32V203 (docs/design/ch32v203-uf2-loader.md).
fn add_uf2_loader(b: *std.Build, build_kind: Uf2LoaderBuild) *std.Build.Step.Compile {
    const loader = add_uf2_loader_program(b, if (build_kind == .loader) "ch32v203_uf2_loader.elf" else b.fmt("ch32v203_uf2_loader_{t}.elf", .{build_kind}));
    if (build_kind == .symbols) loader.root_module.strip = false;
    loader.root_module.addCSourceFiles(.{
        .root = b.path("uf2_loader"),
        .files = &.{ "startup.S", "boot.c", "flash.c", "policy.c", "upload.c", "usb.c" },
        .flags = &uf2_loader_c_flags,
    });
    // After the loader's own sources, so that its instructions follow theirs.
    if (build_kind == .standin) loader.root_module.addCSourceFile(.{ .file = b.path("uf2_loader/standin.S"), .flags = &uf2_loader_c_flags });
    loader.setLinkerScript(b.path("uf2_loader/loader.ld"));
    return loader;
}

/// The updater that installs `loader` in place of the installed one
/// (docs/design/ch32v203-uf2-loader-update.md), as a UF2 file for the loader's drive.
fn add_uf2_updater(b: *std.Build, loader: *std.Build.Step.Compile) std.Build.LazyPath {
    const pack = b.addExecutable(.{
        .name = "uf2_update_pack",
        .root_module = b.createModule(.{
            .root_source_file = b.path("uf2_loader/update/pack.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const loader_bin = b.addObjCopy(loader.getEmittedBin(), .{ .format = .binary }).getOutput();
    const crc = b.addRunArtifact(pack);
    crc.addArg("crc");
    crc.addFileArg(loader_bin);
    const crc_header = crc.addOutputFileArg("update_payload.h");
    const payload = b.addWriteFiles();
    _ = payload.addCopyFile(loader_bin, "update_payload.bin");
    _ = payload.addCopyFile(crc_header, "update_payload.h");

    const updater = add_uf2_loader_program(b, "ch32v203_uf2_update.elf");
    updater.root_module.addIncludePath(payload.getDirectory());
    updater.root_module.addCSourceFiles(.{
        .root = b.path("uf2_loader"),
        .files = &.{
            "update/entry.S",
            "update/stub.S",
            "update/payload.S",
            "update/check.c",
            "update/update.c",
            "update/hw.c",
            "flash.c",
        },
        .flags = &uf2_loader_c_flags,
    });
    updater.setLinkerScript(b.path("uf2_loader/update/update.ld"));
    updater.entry = .{ .symbol_name = "update_start" };
    b.getInstallStep().dependOn(&b.addInstallArtifact(updater, .{}).step);

    const uf2 = b.addRunArtifact(pack);
    uf2.addArg("uf2");
    uf2.addFileArg(b.addObjCopy(updater.getEmittedBin(), .{ .format = .binary }).getOutput());
    const file = uf2.addOutputFileArg("ch32v203_uf2_update.uf2");
    b.getInstallStep().dependOn(&b.addInstallBinFile(file, "ch32v203_uf2_update.uf2").step);
    return file;
}

fn add_uf2_loader_tests(b: *std.Build) *std.Build.Step.Compile {
    const tests = b.createModule(.{
        .root_source_file = b.path("uf2_loader/tests.zig"),
        .target = b.graph.host,
        .link_libc = true,
    });
    for ([_][]const u8{ "policy", "upload", "update/update" }) |name| {
        tests.addImport(std.fs.path.basename(name), b.addTranslateC(.{
            .root_source_file = b.path(b.fmt("uf2_loader/{s}.h", .{name})),
            .target = b.graph.host,
            .optimize = .debug,
        }).createModule());
    }
    tests.addCSourceFiles(.{
        .root = b.path("uf2_loader"),
        .files = &.{ "policy.c", "upload.c", "update/check.c", "update/update.c" },
        .flags = &.{ "-std=gnu23", "-Wall", "-Wextra", "-Werror" },
    });
    // flash.c against the tests' model of the controller, under names that leave its own to the
    // fake flash the other tests use.
    tests.addCSourceFile(.{ .file = b.path("uf2_loader/flash.c"), .flags = &.{
        "-std=gnu23",
        "-Wall",
        "-Wextra",
        "-Werror",
        "-DHOST_IO",
        "-Dflash_erase=hosted_flash_erase",
        "-Dflash_program=hosted_flash_program",
        "-Dflash_matches=hosted_flash_matches",
        "-Dwatchdog_start=hosted_watchdog_start",
    } });
    return b.addTest(.{ .root_module = tests });
}

fn variant_module(b: *std.Build, variant: Variant, flash_size: u64) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(Variant, "chip", variant);
    options.addOption(u64, "flash_size", flash_size);
    return options.createModule();
}

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Run platform agnostic unit tests");

    const placement_source = b.path("tools/check_usbd_placement.zig");
    const placement_check = b.addExecutable(.{
        .name = usbd_placement_check_name,
        .root_module = b.createModule(.{
            .root_source_file = placement_source,
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    b.installArtifact(placement_check);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "usbd-placement-check",
        .root_module = b.createModule(.{
            .root_source_file = placement_source,
            .target = b.graph.host,
        }),
    })).step);

    for ([_][]const u8{
        "../../../examples/wch/ch32v/src/selftest_wdg_report.zig",
        "../../../examples/wch/ch32v/src/selftest_line.zig",
        "../../../examples/wch/ch32v/src/selftest_flash_readback.zig",
        "../../../examples/wch/ch32v/src/selftest_retained.zig",
        "src/hals/pllmul.zig",
        "src/hals/sdio_params.zig",
        "src/hals/eth/link_machine.zig",
        "src/hals/eth/ring.zig",
    }) |source| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = b.graph.host,
        }) });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    const uf2_loader = add_uf2_loader(b, .loader);
    b.installArtifact(uf2_loader);
    const uf2_update = add_uf2_updater(b, uf2_loader);
    test_step.dependOn(&b.addRunArtifact(add_uf2_loader_tests(b)).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("uf2_loader/update/pack.zig"),
        .target = b.graph.host,
    }) })).step);

    // The loader and its updater in emulate.py, which needs Python 3 with unicorn.
    const emulate = b.addSystemCommand(&.{"python3"});
    emulate.addFileArg(b.path("uf2_loader/emulate.py"));
    emulate.addArtifactArg(uf2_loader);
    emulate.addArg("--updater");
    emulate.addFileArg(uf2_update);
    emulate.addArg("--standin");
    emulate.addArtifactArg(add_uf2_loader(b, .standin));
    emulate.addArg("--symbols");
    emulate.addArtifactArg(add_uf2_loader(b, .symbols));
    emulate.addPassthruArgs();
    b.step("emulate", "Run the UF2 loader and its updater in uf2_loader/emulate.py").dependOn(&emulate.step);

    const core = b.createModule(.{
        .root_source_file = b.path("../../../core/src/microzig.zig"),
        .target = b.graph.host,
    });
    const driver_options = b.addOptions();
    driver_options.addOption(bool, "asserts", true);
    const drivers = b.createModule(.{
        .root_source_file = b.path("../../../drivers/src/root.zig"),
        .imports = &.{.{ .name = "config", .module = driver_options.createModule() }},
    });
    const test_microzig = b.createModule(.{
        .root_source_file = b.path("src/hals/test_microzig.zig"),
        .imports = &.{
            .{ .name = "core", .module = core },
            .{ .name = "drivers", .module = drivers },
        },
    });

    const variant = variant_module(b, .v203_d6, 32 * kib);
    for ([_][]const u8{
        "src/hals/dma.zig",
        "src/hals/eth/checksum.zig",
        "src/hals/peripheral_tests.zig",
        "src/boards/uf2_loader.zig",
    }) |source| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = b.graph.host,
            .imports = &.{
                .{ .name = "microzig", .module = test_microzig },
                .{ .name = "variant", .module = variant },
            },
        }) });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    // V103 images use the legacy clock path.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hals/clocks.zig"),
            .target = b.graph.host,
            .imports = &.{
                .{ .name = "microzig", .module = test_microzig },
                .{ .name = "variant", .module = variant_module(b, .legacy, 32 * kib) },
            },
        }),
        .filters = &.{"legacy"},
    })).step);

    // Each startup trace needs a fresh boot-lifetime clock state.
    const TestPreset = enum { board, adopt, hsi, crystal, bypass };
    for ([_]struct {
        filter: []const u8,
        preset: TestPreset = .board,
        has_board: bool = false,
        use_tim2_timebase: ?bool = null,
        yd_board: bool = false,
        root: bool = false,
        no_time: bool = false,
        chip: Variant = .v203_d6,
        can1: bool = false,
    }{
        .{ .filter = "standard direct startup" },
        .{ .filter = "TIM2 RTC startup", .preset = .hsi },
        .{ .filter = "TIM2 admitted recovery" },
        .{ .filter = "TIM2 CAN mode deadline" },
        .{ .filter = "CAN admission reports" },
        // V30x: CAN1 alone, and no undocumented filter-memory probe on the host.
        .{ .filter = "CAN1 masking through can.zig", .chip = .v30x, .can1 = true },
        .{ .filter = "TIM2 IWDG startup", .preset = .hsi },
        .{ .filter = "TIM2 flash operation deadlines", .preset = .hsi },
        .{ .filter = "overridden SysTick", .preset = .hsi, .use_tim2_timebase = false },
        .{ .filter = "slow SysTick", .root = true },
        .{ .filter = "USB divider conflict", .preset = .adopt, .has_board = true, .chip = .v203_d8 },
        .{ .filter = "explicit null adopts the inherited crystal", .preset = .adopt, .has_board = true },
        .{ .filter = "explicit null adopts the inherited bypass", .preset = .adopt, .has_board = true, .no_time = true },
        .{ .filter = "preset replaces inherited HSE mode", .preset = .crystal, .has_board = true },
        .{ .filter = "preset replaces inherited HSE mode", .preset = .bypass, .has_board = true },
        .{ .filter = "preset fails if inherited HSE never stops", .preset = .crystal },
        .{ .filter = "direct startup sees pending CSS", .preset = .crystal },
        .{ .filter = "CPU startup shares the handoff", .preset = .crystal },
        .{ .filter = "YD board default", .yd_board = true, .root = true, .chip = .v307 },
        .{ .filter = "YD board reuses", .yd_board = true, .chip = .v307 },
        .{ .filter = "YD board reuses", .yd_board = true, .root = true, .chip = .v307, .use_tim2_timebase = true },
    }) |fixture| {
        // A filter that matches no test passes silently, so reject it here.
        if (!handoff_test_exists(fixture.filter))
            std.debug.panic("clock handoff fixture filter matches no test in handoff_test_sources: {s}", .{fixture.filter});
        const options = b.addOptions();
        options.addOption(bool, "has_board", fixture.has_board);
        options.addOption(?bool, "use_tim2_timebase", fixture.use_tim2_timebase);
        options.addOption(bool, "yd_board", fixture.yd_board);
        options.addOption(bool, "root", fixture.root);
        options.addOption(bool, "no_time", fixture.no_time);
        options.addOption(bool, "can1", fixture.can1);
        options.addOption(TestPreset, "preset", fixture.preset);
        const handoff_microzig = b.createModule(.{
            .root_source_file = b.path("src/hals/clock_handoff_microzig.zig"),
            .imports = &.{
                .{ .name = "core", .module = core },
                .{ .name = "drivers", .module = drivers },
                .{ .name = "fixture", .module = options.createModule() },
            },
        });
        const handoff_tests = b.createModule(.{
            .root_source_file = b.path("src/hals/clock_handoff_tests.zig"),
            .target = b.graph.host,
            .imports = &.{
                .{ .name = "microzig", .module = handoff_microzig },
                .{ .name = "variant", .module = variant_module(b, fixture.chip, 32 * kib) },
            },
        });
        handoff_microzig.addImport("test_root", handoff_tests);
        if (fixture.yd_board) handoff_microzig.addImport("yd_board", b.createModule(.{
            .root_source_file = b.path("src/boards/YD_CH32V307VCT6.zig"),
            .imports = &.{.{ .name = "microzig", .module = handoff_microzig }},
        }));
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = handoff_tests, .filters = &.{fixture.filter} })).step);
    }

    const usb_test_microzig = b.createModule(.{
        .root_source_file = b.path("src/usb_test_microzig.zig"),
        .imports = &.{.{ .name = "usb", .module = core }},
    });
    const usb_tests = b.addTest(.{
        .name = "usb-hal-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/usb_tests.zig"),
            .target = b.graph.host,
            .imports = &.{
                .{ .name = "microzig", .module = usb_test_microzig },
                // USBFS selects its retirement by chip; the host tests model a CH32V307.
                .{ .name = "variant", .module = variant_module(b, .v307, 256 * kib) },
            },
        }),
    });
    const run_usb_tests = b.addRunArtifact(usb_tests);
    test_step.dependOn(&run_usb_tests.step);
}

/// The handoff fixtures' tests live in these files; a fixture whose test is
/// elsewhere fails here until its file is listed.
const handoff_test_sources = [_][]const u8{
    @embedFile("src/hals/clock_handoff_tests.zig"),
    @embedFile("src/hals/can.zig"),
    @embedFile("src/hals/flash.zig"),
};

fn handoff_test_exists(filter: []const u8) bool {
    const opener = "\ntest \"";
    for (handoff_test_sources) |source| {
        var rest = source;
        while (std.mem.indexOf(u8, rest, opener)) |at| {
            rest = rest[at + opener.len ..];
            const end = std.mem.indexOfScalar(u8, rest, '"') orelse break;
            if (std.mem.indexOf(u8, rest[0..end], filter) != null) return true;
        }
    }
    return false;
}
