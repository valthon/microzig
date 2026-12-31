const std = @import("std");
const microzig = @import("microzig");
const workload = @import("kv_store_reset_workload");
const cdc_write = @import("pio_selftest/cdc_write.zig");
const hal = microzig.hal;
const Flash = hal.drivers.Flash;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
const usb = microzig.core.usb;
const USB_Device = hal.usb.Polled(.{});
var usb_device: USB_Device = undefined;
var usb_controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .bcd_device = .v1_00,
    .serial = "pico2w-kv-reset",
    .device_capabilities = USB_Device.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 100 },
    .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "Selftest CDC", .itf_data_str = "Selftest CDC Data" } },
)}) = .init;

comptime {
    _ = microzig.export_startup();
}

extern const microzig_flash_end: u8;
extern const microzig_data_load_start: u8;
// Startup writes here. If they were const, the compiler could drop that copy.
extern var microzig_data_start: u8;
extern var microzig_data_end: u8;

// Pico 2 W Datasheet §1, 4 MiB onboard flash. Reserve the final three sectors.
const store_size = workload.store_sectors * Flash.erase_size;
const scratch = 4 * 1024 * 1024 - store_size - Flash.erase_size;

/// The terminal of the workload, report copy or command `Board.log` writes for. Its first line
/// written with a CDC runtime takes the terminal current then; once that terminal is gone, the
/// rest of the invocation is dropped rather than continued on another.
var log_owner: union(enum) { pending, pinned: cdc_write.Identity } = .pending;

const Board = struct {
    pub const WatchdogError = error{};
    // Let XIP flash become readable before resetting into the boot ROM.
    pub const arm_before_io = false;
    pub fn log(comptime fmt: []const u8, args: anytype) void {
        var buffer: [256]u8 = undefined;
        const bytes = std.fmt.bufPrint(&buffer, fmt ++ "\r\n", args) catch "KV reset log line too long\r\n";
        const owner = switch (log_owner) {
            .pending => cdc_write.identity(&usb_controller) orelse return,
            .pinned => |owner| owner,
        };
        log_owner = .{ .pinned = owner };
        _ = cdc_write.write(&usb_device, &usb_controller, owner, bytes, now_us, now_us() + 100_000);
    }
    pub const region_count = 1;

    pub fn now_us() u64 {
        return hal.time.get_time_since_boot().to_us();
    }

    pub fn seed() error{}!u32 {
        var rng = hal.rand.Ascon.init();
        return rng.random().int(u32);
    }

    pub fn exercise(session: anytype, flash: Flash) !void {
        try session.exercise(Board, flash, 0, "pico2_w");
        try session.measure(Board, flash, 0, "pico2_w");
    }

    pub fn arm(delay_us: u32) WatchdogError!void {
        hal.watchdog.apply(.{ .duration_us = @intCast(delay_us), .pause_during_debug = false });
    }

    pub fn wait_for_reset() error{WatchdogDidNotReset}!void {
        hal.time.sleep_ms(500);
        hal.watchdog.disable();
        return error.WatchdogDidNotReset;
    }
};

fn run(boot: workload.Boot, raw_reset: u64, journal: *?Flash) !workload.Report {
    const data_end = @intFromPtr(&microzig_data_load_start) +
        (@intFromPtr(&microzig_data_end) - @intFromPtr(&microzig_data_start));
    const image_end = @max(@intFromPtr(&microzig_flash_end), data_end);
    if (image_end <= hal.flash.XIP_BASE or image_end > hal.flash.XIP_BASE + scratch)
        return error.ImageOverlapsScratch;
    // Linker addresses equal physical offsets only under identity translation.
    // A partition boot maps the partition at XIP_BASE and bus-faults past its
    // size (RP2350 Datasheet §5.1.19), so check before any scratch access.
    const translation = Flash.current_translation();
    if (!Flash.identity_mapped(translation, 0, image_end - hal.flash.XIP_BASE))
        return error.ImageNotIdentityMapped;
    const flash = try Flash.init_with_translation(translation, scratch, store_size);
    journal.* = try Flash.init_with_translation(translation, scratch + store_size, Flash.erase_size);
    return workload.run(Board, journal.*.?, .{
        .boot = boot,
        .raw_reset = raw_reset,
        .image_crc = workload.mapped_image_crc(hal.flash.XIP_BASE, image_end),
    }, flash);
}

fn poll_for(duration_us: u64) void {
    const start = hal.time.get_time_since_boot().to_us();
    while (hal.time.get_time_since_boot().to_us() - start < duration_us)
        usb_device.poll(&usb_controller);
}

pub fn main() void {
    const powman = microzig.chip.peripherals.POWMAN;
    const reset = powman.CHIP_RESET.read();
    // RP2350 Datasheet §§6.4 and 7.3.1. RUN and POR clear AON scratch.
    // A core-only reset can retain the previous chip-level reset reason.
    const booted_magic = 0x4b565354;
    const already_booted = powman.SCRATCH0.read().SCRATCH0 == booted_magic;
    powman.SCRATCH0.write(.{ .SCRATCH0 = booted_magic });
    const watchdog = hal.watchdog.caused_reboot();
    const boot: workload.Boot = if (watchdog == .UserInitiatedTimer)
        .cut_watchdog
    else if (!already_booted and watchdog == null and (reset.HAD_RUN_LOW == 1 or reset.HAD_POR == 1))
        .pin_or_power_on
    else
        .other;

    usb_device = .init();
    // Give the monitor time to reopen CDC after each watchdog reset.
    poll_for(2_000_000);
    // The upper word carries the raw watchdog reason alongside CHIP_RESET.
    const watchdog_reason: u32 = @bitCast(microzig.chip.peripherals.WATCHDOG.REASON.read());
    const raw_reset = (@as(u64, watchdog_reason) << 32) | @as(u32, @bitCast(reset));
    var journal: ?Flash = null;
    log_owner = .pending;
    const report = run(boot, raw_reset, &journal) catch |err| workload.setup_failed(boot, raw_reset, err);

    var input: [64]u8 = undefined;
    var line: [5]u8 = undefined;
    var len: usize = 0;
    var input_owner: ?cdc_write.Identity = null;
    while (true) {
        // Each copy of the report starts whole, on the terminal current when it starts.
        log_owner = .pending;
        report.report(Board.log);
        const start = hal.time.get_time_since_boot().to_us();
        while (hal.time.get_time_since_boot().to_us() - start < 1_000_000) {
            usb_device.poll(&usb_controller);
            const current = cdc_write.identity(&usb_controller);
            if (!cdc_write.Identity.eql(input_owner, current)) {
                input_owner = current;
                len = 0;
            }
            const owner = current orelse continue;
            log_owner = .{ .pinned = owner };
            const count = usb_controller.drivers().?.serial.read(&input);
            for (input[0..count]) |byte| {
                if (byte == '\r' or byte == '\n') {
                    defer len = 0;
                    if (len == 3 and std.mem.eql(u8, line[0..3], "uf2"))
                        hal.rom.reset_to_usb_boot();
                    if (len == line.len and std.mem.eql(u8, &line, "rerun")) {
                        if (journal) |flash| {
                            workload.erase_journal(flash) catch |err| {
                                Board.log("KV reset rerun could not erase journal: {s}", .{@errorName(err)});
                                continue;
                            };
                            hal.watchdog.apply(.{ .duration_us = 1_000, .pause_during_debug = false });
                            hal.watchdog.force();
                            hal.time.sleep_ms(500);
                            hal.watchdog.disable();
                            Board.log("KV reset rerun watchdog did not reset", .{});
                        }
                    }
                } else if (len <= line.len) {
                    if (len < line.len) line[len] = byte;
                    len += 1;
                }
            }
        }
    }
}
