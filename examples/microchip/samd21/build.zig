const std = @import("std");
const microzig = @import("microzig");

const MicroBuild = microzig.MicroBuild(.{
    .samd21 = true,
});

const ClockSource = enum { osc8m, dfll48m, dfll48m_usb };
const result_row = 0x3ff00;
/// Directly below the RTC's record.
const trace_address = 0x2000_7f80;
const trace_size = 56;
/// What `spi_flash_self_test` keeps across a reset: a sector and four words.
const backup_size = 4096 + 16;
const backup_address = trace_address - backup_size;
/// What a self-test with planned resets keeps across them.
const progress_size = 256;
const progress_address = trace_address - progress_size;
/// Three sectors for a store. The linker leaves this flash out.
const store_start = 0x3e000;
const store_end = 0x3f800;
/// `kv_store_self_test` wears this row besides the sectors.
const control_row = store_end;
const store_progress_size = 512;
const store_progress_address = trace_address - store_progress_size;

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const maybe_example = b.option([]const u8, "example", "only build matching examples");

    const mz_dep = b.dependency("microzig", .{});
    const mb = MicroBuild.init(b, mz_dep) orelse return;

    const chip = mb.ports.samd21.chips.atsamd21g18;
    const board = mb.ports.samd21.boards.adafruit.circuit_playground_express;
    const self_test_clock = b.option(ClockSource, "self-test-clock", "clock for the self-tests (default: the target's own)");
    const self_test_options = b.addOptions();
    self_test_options.addOption(?[]const u8, "clock", if (self_test_clock) |source| @tagName(source) else null);
    self_test_options.addOption(usize, "result_row", result_row);
    self_test_options.addOption(usize, "trace_address", trace_address);
    self_test_options.addOption(usize, "trace_size", trace_size);
    self_test_options.addOption(usize, "backup_address", backup_address);
    self_test_options.addOption(usize, "backup_size", backup_size);
    self_test_options.addOption(usize, "progress_address", progress_address);
    self_test_options.addOption(usize, "progress_size", progress_size);
    self_test_options.addOption(usize, "store_start", store_start);
    self_test_options.addOption(usize, "store_end", store_end);
    self_test_options.addOption(usize, "control_row", control_row);
    self_test_options.addOption(usize, "store_progress_address", store_progress_address);
    self_test_options.addOption(usize, "store_progress_size", store_progress_size);

    const available_examples = [_]Example{
        .{ .target = chip, .name = "atsamd21g18-blinky", .file = "src/blinky.zig" },
        .{ .target = chip, .name = "atsamd21g18-startup_self_test", .file = "src/startup_self_test.zig", .self_test = true },
        .{ .target = chip, .name = "atsamd21g18-dma_self_test", .file = "src/dma_self_test.zig", .self_test = true },

        .{ .target = board, .name = "circuit_playground_express-blinky", .file = "src/blinky.zig" },
        .{ .target = board, .name = "circuit_playground_express-buttons", .file = "src/buttons.zig" },
        .{ .target = board, .name = "circuit_playground_express-startup_self_test", .file = "src/startup_self_test.zig", .self_test = true },
        .{ .target = board, .name = "circuit_playground_express-dma_self_test", .file = "src/dma_self_test.zig", .self_test = true },
        .{ .target = board, .name = "circuit_playground_express-spi_self_test", .file = "src/spi_self_test.zig", .self_test = true },
        .{ .target = board, .name = "circuit_playground_express-i2c_self_test", .file = "src/i2c_self_test.zig", .self_test = true },
        .{ .target = board, .name = "circuit_playground_express-uart_self_test", .file = "src/uart_self_test.zig", .self_test = true },
        .{ .target = board, .name = "circuit_playground_express-neopixels", .file = "src/neopixels.zig" },
        .{ .target = board, .name = "circuit_playground_express-neopixel_self_test", .file = "src/neopixel_self_test.zig", .self_test = true, .needs_48_mhz = true },
        .{ .target = board, .name = "circuit_playground_express-adc_self_test", .file = "src/adc_self_test.zig", .self_test = true },
        .{ .target = board, .name = "circuit_playground_express-eic_self_test", .file = "src/eic_self_test.zig", .self_test = true },
        .{ .target = board, .name = "circuit_playground_express-light_and_temperature", .file = "src/light_and_temperature.zig" },
        .{ .target = board, .name = "circuit_playground_express-motion", .file = "src/motion.zig" },
        .{ .target = board, .name = "circuit_playground_express-infrared", .file = "src/infrared.zig" },
        .{ .target = board, .name = "circuit_playground_express-ir_self_test", .file = "src/ir_self_test.zig", .self_test = true },
        .{ .target = board, .name = "circuit_playground_express-touch", .file = "src/touch.zig" },
        .{ .target = board, .name = "circuit_playground_express-touch_self_test", .file = "src/touch_self_test.zig", .self_test = true },
        .{ .target = board, .name = "circuit_playground_express-spi_flash", .file = "src/spi_flash.zig" },
        .{ .target = board, .name = "circuit_playground_express-spi_flash_self_test", .file = "src/spi_flash_self_test.zig", .self_test = true, .ram_end = backup_address },
        .{ .target = board, .name = "circuit_playground_express-tune", .file = "src/tune.zig" },
        .{ .target = board, .name = "circuit_playground_express-audio_self_test", .file = "src/audio_self_test.zig", .self_test = true, .needs_48_mhz = true },
        .{ .target = board, .name = "circuit_playground_express-sound_level", .file = "src/sound_level.zig" },
        .{ .target = board, .name = "circuit_playground_express-microphone_self_test", .file = "src/microphone_self_test.zig", .self_test = true, .needs_48_mhz = true },
        .{ .target = board, .name = "circuit_playground_express-usb_cdc", .file = "src/usb_cdc.zig", .uses_bootloader_request = true },
        .{ .target = board, .name = "circuit_playground_express-usb_self_test", .file = "src/usb_self_test.zig", .self_test = true, .usb_dispatch = .foreground },
        .{ .target = board, .name = "circuit_playground_express-usb_self_test_interrupt", .file = "src/usb_self_test.zig", .self_test = true, .usb_dispatch = .interrupt },
        .{ .target = board, .name = "circuit_playground_express-watchdog", .file = "src/watchdog.zig" },
        .{ .target = board, .name = "circuit_playground_express-watchdog_self_test", .file = "src/watchdog_self_test.zig", .self_test = true, .ram_end = progress_address },
        .{ .target = board, .name = "circuit_playground_express-brown_out_self_test", .file = "src/brown_out_self_test.zig", .self_test = true, .flash_end = store_start, .ram_end = progress_address, .needs_48_mhz = true },
        .{ .target = board, .name = "circuit_playground_express-rtc_self_test", .file = "src/rtc_self_test.zig", .self_test = true, .ram_end = progress_address },
        .{ .target = board, .name = "circuit_playground_express-sleep_self_test", .file = "src/sleep_self_test.zig", .self_test = true },
        .{ .target = board, .name = "circuit_playground_express-standby_self_test", .file = "src/standby_self_test.zig", .self_test = true, .ram_end = progress_address },
        .{ .target = board, .name = "circuit_playground_express-standby_driver_self_test", .file = "src/standby_driver_self_test.zig", .self_test = true, .needs_48_mhz = true },
        .{ .target = board, .name = "circuit_playground_express-kv_store_self_test", .file = "src/kv_store_self_test.zig", .self_test = true, .flash_end = store_start, .ram_end = store_progress_address },
    };

    for (available_examples) |example| {
        // If we specify example, only select the ones that match
        if (maybe_example) |selected_example|
            if (!std.mem.containsAtLeast(u8, example.name, 1, selected_example))
                continue;
        if (example.needs_48_mhz and self_test_clock == .osc8m) continue;
        if (example.usb_dispatch != null and self_test_clock != null and self_test_clock != .dfll48m_usb) continue;

        // `add_firmware` basically works like addExecutable, but takes a
        // `microzig.Target` for target instead of a `std.zig.CrossTarget`.
        //
        // The target will convey all necessary information on the chip,
        // cpu and potentially the board as well.
        const fw = mb.add_firmware(.{
            .name = example.name,
            .target = if (example.self_test) with_reserved_memory(b, example.target, example.flash_end, example.ram_end) else example.target,
            .optimize = optimize,
            .root_source_file = b.path(example.file),
        });

        // The self-tests use it in their console.
        if (example.uses_bootloader_request or example.self_test) fw.exe.root_module.addImport("bootloader_request", b.createModule(.{
            .root_source_file = b.dependency("example_support", .{}).path("bootloader_request.zig"),
        }));
        if (example.self_test) fw.exe.root_module.addOptions("self_test_options", self_test_options);
        if (example.usb_dispatch) |dispatch| {
            const usb_self_test_options = b.addOptions();
            usb_self_test_options.addOption(bool, "interrupt", dispatch == .interrupt);
            fw.exe.root_module.addOptions("usb_self_test_options", usb_self_test_options);
        }

        // `install_firmware()` is the MicroZig pendant to `Build.installArtifact()`
        // and allows installing the firmware as a typical firmware file.
        //
        // This will also install into `$prefix/firmware` instead of `$prefix/bin`.
        mb.install_firmware(fw, .{});

        // For debugging, we also always install the firmware as an ELF file
        mb.install_firmware(fw, .{ .format = .elf });
    }
}

/// Ends the linker's flash at the self-test's result row and its RAM at the trace of a hang, or before.
fn with_reserved_memory(b: *std.Build, target: *const microzig.Target, flash_end: usize, ram_end: usize) *const microzig.Target {
    var chip = target.chip;
    const regions = b.allocator.dupe(microzig.MemoryRegion, chip.memory_regions) catch @panic("out of memory");
    for (regions) |*region| {
        switch (region.tag) {
            .flash => region.length = flash_end - region.offset,
            .ram => region.length = ram_end - region.offset,
            .none => {},
        }
    }
    chip.memory_regions = regions;
    return target.derive(.{ .chip = chip });
}

const Example = struct {
    target: *const microzig.Target,
    name: []const u8,
    file: []const u8,
    self_test: bool = false,
    /// Both of a self-test.
    flash_end: usize = result_row,
    ram_end: usize = trace_address,
    needs_48_mhz: bool = false,
    uses_bootloader_request: bool = false,
    /// Of a self-test that uses USB. It needs the clock source `dfll48m_usb`.
    usb_dispatch: ?enum { foreground, interrupt } = null,
};
