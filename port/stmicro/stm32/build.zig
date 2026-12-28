const std = @import("std");
const microzig = @import("microzig/build-internals");
const Chips = @import("src/Chips.zig");

const Self = @This();

chips: Chips,
boards: struct {
    stm32l476discovery: *const microzig.Target,
    stm32f3discovery: *const microzig.Target,
    stm32f4discovery: *const microzig.Target,
    stm3240geval: *const microzig.Target,
    stm32f429idiscovery: *const microzig.Target,
    stm32f303nucleo: *const microzig.Target,
    wio_e5_dev: *const microzig.Target,
    /// The same board, with the image behind the serial loader in
    /// examples/stmicro/stm32/src/wio_e5/loader.
    wio_e5_dev_serial: *const microzig.Target,
},

pub fn init(dep: *std.Build.Dependency) ?Self {
    const b = dep.builder;

    const clockhelper_dep = b.lazyDependency("ClockHelper", .{}) orelse return null;
    const clockhelper_module = clockhelper_dep.module("clockhelper");
    const hal_imports: []std.Build.Module.Import = b.allocator.dupe(std.Build.Module.Import, &.{
        .{
            .name = "ClockTree",
            .module = clockhelper_module,
        },
    }) catch @panic("out of memory");

    const chips = Chips.init(dep, hal_imports) orelse return null;
    const wio_e5_dev = chips.STM32WLE5JC.derive(.{
        .board = .{
            .name = "WIO_E5_DEV",
            .root_source_file = b.path("src/boards/WIO_E5_DEV.zig"),
        },
    });
    return .{
        .chips = chips,
        .boards = .{
            .stm32f303nucleo = chips.STM32F303RE.derive(.{
                .board = .{
                    .name = "STM32F303NUCLEO",
                    .root_source_file = b.path("src/boards/STM32F303NUCLEO.zig"),
                },
                .hal = microzig.HardwareAbstractionLayer{
                    .root_source_file = b.path("src/hals/STM32F303.zig"),
                    .imports = hal_imports,
                },
                .stack = .{ .ram_region_name = "CCMRAM" },
            }),
            .stm32l476discovery = chips.STM32L476VG.derive(.{
                .board = .{
                    .name = "STM32L476DISCOVERY",
                    .root_source_file = b.path("src/boards/STM32L476DISCOVERY.zig"),
                },
            }),
            .stm32f3discovery = chips.STM32F303VC.derive(.{
                .board = .{
                    .name = "STM32F3DISCOVERY",
                    .root_source_file = b.path("src/boards/STM32F3DISCOVERY.zig"),
                },
                .hal = microzig.HardwareAbstractionLayer{
                    .root_source_file = b.path("src/hals/STM32F303.zig"),
                    .imports = hal_imports,
                },
                .stack = .{ .ram_region_name = "CCMRAM" },
            }),
            .stm32f4discovery = chips.STM32F407VG.derive(.{
                .board = .{
                    .name = "STM32F4DISCOVERY",
                    .root_source_file = b.path("src/boards/STM32F4DISCOVERY.zig"),
                },
            }),
            .stm3240geval = chips.STM32F407VG.derive(.{
                .board = .{
                    .name = "STM3240G_EVAL",
                    .root_source_file = b.path("src/boards/STM3240G_EVAL.zig"),
                },
            }),
            .stm32f429idiscovery = chips.STM32F429ZI.derive(.{
                .board = .{
                    .name = "STM32F429IDISCOVERY",
                    .root_source_file = b.path("src/boards/STM32F429IDISCOVERY.zig"),
                },
                .hal = microzig.HardwareAbstractionLayer{
                    .root_source_file = b.path("src/hals/STM32F429.zig"),
                    .imports = hal_imports,
                },
            }),
            .wio_e5_dev = wio_e5_dev,
            .wio_e5_dev_serial = wio_e5_dev.derive(.{
                .chip = behind_loader(b, wio_e5_dev.chip, 8 * 1024),
            }),
        },
    };
}

/// The chip without the flash that a resident loader takes.
fn behind_loader(b: *std.Build, chip: microzig.Chip, loader_size: u64) microzig.Chip {
    var result = chip;
    const regions = b.allocator.dupe(microzig.MemoryRegion, chip.memory_regions) catch @panic("out of memory");
    regions[0].offset += loader_size;
    regions[0].length -= loader_size;
    result.memory_regions = regions;
    return result;
}

pub fn build(b: *std.Build) !void {
    const generate = b.option(bool, "generate", "") orelse false;
    if (generate) {
        const data = try b.dependencyLazy("stm32-data-generated", .{});
        const regz_dep = b.dependency("microzig/tools/regz", .{ .optimize = .safe });
        const regz = regz_dep.module("regz");

        const generate_exe = b.addExecutable(.{
            .name = "generate",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/generate.zig"),
                .target = b.graph.host,
                .optimize = .safe,
            }),
        });
        generate_exe.root_module.addImport("regz", regz);

        const generate_run = b.addRunArtifact(generate_exe);
        generate_run.addFileArg(data.path("."));

        b.getInstallStep().dependOn(&generate_run.step);
    }

    const test_step = b.step("test", "Run platform agnostic unit tests");

    const core_source = "../../../core/src/microzig.zig";
    const drivers_source = "../../../drivers/src/root.zig";
    // The published port omits core and drivers.
    if (!try have_checkout_sources(b, &.{ core_source, drivers_source })) return;

    const host = b.graph.host;
    const core = b.createModule(.{ .root_source_file = b.path(core_source), .target = host });
    const drivers = b.createModule(.{ .root_source_file = b.path(drivers_source), .target = host });
    const data = try b.dependencyLazy("stm32-data-generated", .{});
    const regz = b.dependency("microzig/tools/regz", .{ .optimize = .safe }).artifact("regz");

    inline for (.{
        .{ "STM32F103C8", .flash, .{ "common/bdma_v1.zig", "common/vector_table.zig" } },
        .{ "STM32F103C8", .ram_image, .{"common/vector_table.zig"} },
        .{ "STM32L476VG", .flash, .{"common/bdma_v2.zig"} },
        .{ "STM32F303VC", .ram, .{ "STM32F103/drivers.zig", "STM32F103/time.zig", "common/i2c_v2.zig", "common/pins_v2.zig", "common/spi_v2.zig", "common/systick.zig" } },
        .{ "STM32WLE5JC", .ram, .{ "STM32WLE/flash.zig", "STM32WLE/watchdog.zig", "common/uart_v4.zig" } },
    }) |entry| {
        const device, const vectors, const files = entry;
        add_hal_tests(b, test_step, core, drivers, test_chip_module(b, regz, data, device), device, vectors, &files);
    }
    try add_usb_tests(b, test_step, core, drivers, regz, data);

    const loader_source = "../../../examples/stmicro/stm32/src/wio_e5/loader/protocol.zig";
    if (try have_checkout_sources(b, &.{loader_source})) {
        const loader_tests = b.addTest(.{
            .name = "wio-e5-loader",
            .root_module = b.createModule(.{ .root_source_file = b.path(loader_source), .target = host }),
        });
        test_step.dependOn(&b.addRunArtifact(loader_tests).step);
    }
}

fn add_hal_tests(
    b: *std.Build,
    test_step: *std.Build.Step,
    core: *std.Build.Module,
    drivers: *std.Build.Module,
    chip: *std.Build.Module,
    comptime device: []const u8,
    comptime vectors: enum { flash, ram, ram_image },
    comptime files: []const []const u8,
) void {
    const sources = b.addWriteFiles();
    // Keep relative imports between HAL files within the host test module.
    _ = sources.addCopyDirectory(b.path("src/hals"), "hals", .{});
    _ = sources.addCopyDirectory(b.path("src/boards"), "boards", .{});
    comptime var imports: []const u8 = "";
    inline for (files) |file| imports = imports ++ "_ = @import(\"hals/" ++ file ++ "\");\n";
    const test_root = sources.add("tests.zig", "test {\n" ++ imports ++ "}\n");
    // Host tests use real peripheral register layouts and portable drivers.
    // ARM interrupt instructions and SysTick registers have host stand-ins.
    const shim = b.createModule(.{ .root_source_file = sources.add("microzig.zig",
        \\pub const chip = @import("chip");
        \\pub const config = .{ .chip_name = "
    ++ device ++
        \\", .ram_image =
    ++ (if (vectors == .ram_image) " true };\n" else " false };\n") ++
        \\pub const mmio = @import("core").mmio;
        \\pub const utilities = @import("core").utilities;
        \\pub const drivers = @import("drivers");
        \\pub const interrupt = struct {
        \\    pub fn enter_critical_section() Section { return .{}; }
        \\    const Section = struct { pub fn leave(_: Section) void {} };
        \\    pub const Handler = extern union { c: *const fn () callconv(.c) void };
        \\    pub const unhandled: Handler = .{ .c = ignore };
        \\    fn ignore() callconv(.c) void {}
        \\    pub fn enable(_: cpu.Interrupt) void {}
        \\};
        \\pub const cpu = struct {
        \\    pub const Interrupt = enum(i32) { _ };
        \\    pub const using_ram_vector_table =
    ++ (if (vectors == .ram) " true;\n" else " false;\n") ++
        \\    pub var ram_vector_table: struct { SysTick: struct { c: *const fn () callconv(.c) void } } = undefined;
        \\    pub const peripherals = struct {
        \\        const Timer = extern struct {
        \\            CTRL: mmio.Mmio(packed struct(u32) {
        \\                ENABLE: u1, TICKINT: u1, CLKSOURCE: u1, reserved0: u13 = 0,
        \\                COUNTFLAG: u1, reserved1: u15 = 0,
        \\            }),
        \\            LOAD: mmio.Mmio(packed struct(u32) { RELOAD: u24, reserved0: u8 = 0 }),
        \\            VAL: mmio.Mmio(packed struct(u32) { CURRENT: u24, reserved0: u8 = 0 }),
        \\        };
        \\        var timer: Timer = @import("std").mem.zeroes(Timer);
        \\        pub const systick: *volatile Timer = &timer;
        \\        const ControlBlock = struct { VTOR: usize };
        \\        var control_block: ControlBlock = .{ .VTOR = 0 };
        \\        pub const scb: *volatile ControlBlock = &control_block;
        \\    };
        \\};
        \\pub const hal = struct {
        \\    pub fn get_sys_clk() u32 { return 48_000_000; }
        \\    pub fn get_systick_clk() u32 { return 48_000_000; }
        \\    pub const rcc = struct {
        \\        pub const Peripherals = enum { GPIOA };
        \\        pub fn enable_clock(_: Peripherals) void {}
        \\        pub fn get_clock(comptime _: anytype) u32 { return 48_000_000; }
        \\    };
        \\};
    ) });
    chip.addImport("microzig", shim);
    shim.addImport("chip", chip);
    shim.addImport("core", core);
    shim.addImport("drivers", drivers);

    const tests = b.addTest(.{
        .name = "stm32-hal-" ++ device ++ (if (vectors == .ram_image) "-ram-image" else ""),
        .root_module = b.createModule(.{
            .root_source_file = test_root,
            .target = b.graph.host,
            .imports = &.{.{ .name = "microzig", .module = shim }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

fn add_usb_tests(
    b: *std.Build,
    test_step: *std.Build.Step,
    core: *std.Build.Module,
    drivers: *std.Build.Module,
    regz: *std.Build.Step.Compile,
    data: *std.Build.Dependency,
) !void {
    const examples_dir = "../../../examples/stmicro/stm32/src/stm32f1xx/";
    const cdc_source = examples_dir ++ "usb_cdc.zig";
    const hid_source = examples_dir ++ "usb_hid.zig";

    // The USB suites additionally use both example sources from the checkout.
    if (!try have_checkout_sources(b, &.{ cdc_source, hid_source })) return;

    const host = b.graph.host;
    const chip = test_chip_module(b, regz, data, "STM32F103C8");
    const usb_dir = "src/hals/STM32F103/usb_internals/";
    const ll = b.createModule(.{
        .root_source_file = b.path(usb_dir ++ "usb_ll.zig"),
        .target = host,
    });
    const test_microzig = b.createModule(.{
        .root_source_file = b.path(usb_dir ++ "usb_test_microzig.zig"),
        .target = host,
        .imports = &.{
            .{ .name = "chip", .module = chip },
            .{ .name = "core_support", .module = core },
            .{ .name = "drivers", .module = drivers },
            .{ .name = "usb_ll", .module = ll },
        },
    });
    chip.addImport("microzig", test_microzig);
    ll.addImport("microzig", test_microzig);

    const ll_tests = b.addTest(.{ .name = "stm32f103-usb-ll", .root_module = ll });
    test_step.dependOn(&b.addRunArtifact(ll_tests).step);
    inline for (.{ .{ "cdc", cdc_source }, .{ "hid", hid_source } }) |entry| {
        const example_tests = b.addTest(.{
            .name = "stm32f103-usb-" ++ entry[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path(entry[1]),
                .target = host,
                .imports = &.{.{ .name = "microzig", .module = test_microzig }},
            }),
        });
        test_step.dependOn(&b.addRunArtifact(example_tests).step);
    }
}

fn test_chip_module(
    b: *std.Build,
    regz: *std.Build.Step.Compile,
    data: *std.Build.Dependency,
    device: []const u8,
) *std.Build.Module {
    const generate_chip = b.addRunArtifact(regz);
    generate_chip.addArgs(&.{ "--format", "embassy", "--output_path" });
    const chip_dir = generate_chip.addOutputDirectoryArg("chips");
    generate_chip.addArgs(&.{ "--device", device });
    generate_chip.addDirectoryArg(data.path("."));
    return b.createModule(.{
        .root_source_file = chip_dir.path(b, b.fmt("{s}.zig", .{device})),
        .target = b.graph.host,
    });
}

fn have_checkout_sources(b: *std.Build, checkout_sources: []const []const u8) !bool {
    for (checkout_sources) |source| try track_checkout_source(b, source);
    for (checkout_sources) |source| {
        const stat = b.root.statFile(b.graph.io, source) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return false,
            else => return err,
        };
        if (stat.kind != .file) return false;
    }
    return true;
}

fn track_checkout_source(b: *std.Build, source: []const u8) !void {
    // Zig's configuration cache can record an existing directory even when
    // the source or its immediate parent is absent.
    var path = source;
    while (std.Io.Dir.path.dirname(path)) |ancestor| {
        path = ancestor;
        const stat = b.root.statFile(b.graph.io, ancestor) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        if (stat.kind != .directory) continue;
        b.dependOnDirectoryMetadata(b.path(ancestor));
        return;
    }
    return error.FileNotFound;
}
