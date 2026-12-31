const std = @import("std");
const microzig = @import("microzig");
const workload = @import("kv_store_reset_workload");
const rtc_ticks = @import("rtc_ticks.zig").rtc_ticks;
const hal = microzig.hal;
const peripherals = microzig.chip.peripherals;
const Flash = hal.drivers.Flash;
const is_c3 = hal.compatibility.chip == .esp32_c3;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = hal.usb_serial_jtag.logger.log });

comptime {
    _ = microzig.export_startup();
}

var slow_hz: u64 = 0;
var hold_shift: u5 = 0;

const Board = struct {
    pub const WatchdogError = error{InvalidWatchdogHold};
    // Like the RP2xxx test, reset at a completed flash transaction so the
    // bootloader can immediately read its executable from the same NOR.
    pub const arm_before_io = false;
    pub const log = std.log.info;
    pub const region_count = 1;

    pub fn now_us() u64 {
        return hal.time.get_time_since_boot().to_us();
    }

    pub fn seed() error{}!u32 {
        // Mix in the independent RTC clock for C6 when only its
        // pseudo-random source is available (see hal.rng.random_u32).
        return hal.rng.random_u32() ^ @as(u32, @truncate(rtc_ticks()));
    }

    pub fn exercise(session: anytype, flash: Flash) !void {
        const name = @tagName(hal.compatibility.chip);
        try calibrate();
        try session.exercise(Board, flash, 0, name);
        try session.measure(Board, flash, 0, name);
    }

    pub fn arm(delay_us: u32) WatchdogError!void {
        // Same calibrated stage-0 hold as selftest_rwdt.zig (C3 TRM v1.4
        // §12.2.2.2, C6 TRM v1.2 §15.2.2.2, H2 TRM v1.2 §14.2.2.2).
        const hold = @max(1, (slow_hz * delay_us / 1_000_000) >> hold_shift);
        if (hold > std.math.maxInt(u32)) return error.InvalidWatchdogHold;
        hal.usb_serial_jtag.logger.flush(hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(150))) catch {
            // Keep the reset or sleep test bounded with no host reading.
        };
        hal.wdt.Rtc.configure(cut_stages(@intCast(hold)));
    }

    pub fn wait_for_reset() error{WatchdogDidNotReset}!void {
        hal.time.sleep_ms(500);
        hal.wdt.Rtc.disable();
        return error.WatchdogDidNotReset;
    }
};

/// The RWDT is in the RTC domain, so a core reset keeps it armed (C3 TRM v1.4
/// §12.2.2.2, C6 TRM v1.2 Table 15.2-1, H2 TRM v1.2 Table 14.2-1). With a
/// millisecond hold an ESP32-C3 then resets again and again in ROM. A system
/// reset also resets the RTC peripherals, including the RWDT, as flash boot
/// protection relies on (C3 §12.2.2.4, C6 §15.2.2.4, H2 §§14.2.2.4, 7.1.3).
/// See docs/design/kv-store.md, "ESP cut watchdog".
fn cut_stages(hold: u32) [4]hal.wdt.RtcStage {
    return .{
        .{ .timeout = hold, .action = .reset_system },
        .{ .timeout = 0 },
        .{ .timeout = 0 },
        .{ .timeout = 0 },
    };
}

comptime {
    // No cut may use an action that leaves the RWDT armed across the reset.
    for (cut_stages(1)) |stage| switch (stage.action) {
        .off, .reset_system => {},
        else => @compileError("the cut stages must use reset_system"),
    };
}

fn calibrate() error{WatchdogClockStopped}!void {
    const rtc_before = rtc_ticks();
    const us_before = hal.time.get_time_since_boot().to_us();
    hal.time.sleep_ms(100);
    const rtc_elapsed = rtc_ticks() -% rtc_before;
    const us_elapsed = hal.time.get_time_since_boot().to_us() - us_before;
    if (rtc_elapsed == 0 or us_elapsed == 0) return error.WatchdogClockStopped;
    slow_hz = @as(u64, rtc_elapsed) * 1_000_000 / us_elapsed;
    hold_shift = @as(u5, peripherals.EFUSE.RD_REPEAT_DATA1.read().WDT_DELAY_SEL) + 1;
}

extern const _start: u8;
extern const esp_app_desc: u8;

// ESP-IDF v5.4, components/hal/{esp32c3,esp32c6,esp32h2}/include/hal/mmu_ll.h
// and components/soc/*/include/soc/ext_mem_defs.h describe the entry layouts.
fn image_start(app_desc_addr: u32) error{UnknownImageLayout}!u32 {
    // elf2image puts the DROM segment containing esp_app_desc immediately
    // after the file and segment headers. Its MMU page identifies the active
    // app even when another slot has the same entry point.
    if (app_desc_addr & 0xffff != 32) return error.UnknownImageLayout;
    const mmu_index = (app_desc_addr & 0x007f_ffff) >> 16;
    if (is_c3) {
        const Entry = microzig.mmio.Mmio(packed struct(u32) {
            page: u8,
            invalid: bool,
            reserved: u23,
        });
        // ESP-IDF v5.4, esp32c3/register/soc/reg_base.h, DR_REG_MMU_TABLE.
        const first: *volatile Entry = @ptrFromInt(0x600c5000 + mmu_index * @sizeOf(Entry));
        const mapping = first.read();
        if (mapping.invalid) return error.UnknownImageLayout;
        return @as(u32, mapping.page) << 16;
    }

    const spi = peripherals.SPI0;
    if (spi.SPI_MEM_MMU_POWER_CTRL.read().SPI_MMU_PAGE_SIZE != 0) return error.UnknownImageLayout;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const index = spi.SPI_MEM_MMU_ITEM_INDEX.read();
    spi.SPI_MEM_MMU_ITEM_INDEX.write(.{ .SPI_MMU_ITEM_INDEX = mmu_index });
    const mapping = spi.SPI_MEM_MMU_ITEM_CONTENT.read().SPI_MMU_ITEM_CONTENT;
    spi.SPI_MEM_MMU_ITEM_INDEX.write(index);
    if (mapping & (1 << 9) == 0) return error.UnknownImageLayout;
    return (mapping & 0x1ff) << 16;
}

fn image_crc(device: hal.flash.Flash) !u32 {
    const app_desc_addr = @intFromPtr(&esp_app_desc);
    const start = try image_start(app_desc_addr);
    var header: [32]u8 = undefined;
    try device.read(start, &header);
    if (header[0] != 0xe9 or header[1] == 0 or header[1] > 16 or header[23] > 1 or
        std.mem.readInt(u32, header[4..8], .little) != @intFromPtr(&_start) or
        std.mem.readInt(u32, header[24..28], .little) != app_desc_addr)
        return error.UnknownImageLayout;

    // ESP image boot has no contiguous linker flash-end symbol. Follow the
    // same segment and trailer layout as Flash.data_region's overlap check
    // (tools/esp-image/src/elf2image.zig), including RAM-loaded segments.
    var end = start + 24;
    for (0..header[1]) |_| {
        var segment: [8]u8 = undefined;
        try device.read(end, &segment);
        end += segment.len;
        const size = std.mem.readInt(u32, segment[4..8], .little);
        if (size % 4 != 0 or size > device.size - end) return error.UnknownImageLayout;
        end += size;
    }
    end = std.mem.alignForward(u32, end + 1, 16) + @as(u32, if (header[23] == 1) 32 else 0);
    if (end > device.size) return error.UnknownImageLayout;

    var crc: std.hash.Crc32 = .init();
    var bytes: [256]u8 = undefined;
    var offset = start;
    while (offset < end) {
        const len = @min(bytes.len, end - offset);
        try device.read(offset, bytes[0..len]);
        crc.update(bytes[0..len]);
        offset += len;
    }
    return crc.final();
}

fn run(boot: workload.Boot, cause: u32) !workload.Report {
    if (is_c3) {
        peripherals.RTC_CNTL.OPTION1.modify(.{ .FORCE_DOWNLOAD_BOOT = 0 });
    } else {
        peripherals.LP_AON.SYS_CFG.modify(.{ .FORCE_DOWNLOAD_BOOT = 0 });
    }

    const device = try hal.flash.Flash.init(.{});
    const partition = try hal.partition_table.find_data(device, @fromBackingInt(0x40), "kv_reset") orelse
        return error.MissingScratchPartition;
    const store_size = workload.store_sectors * Flash.erase_size;
    if (partition.flags != 0 or partition.size != store_size + Flash.erase_size)
        return error.InvalidScratchPartition;
    const flash = Flash.init(try device.data_region(partition.offset, store_size));
    const journal = Flash.init(try device.data_region(partition.offset + store_size, Flash.erase_size));
    return workload.run(Board, journal, .{
        .boot = boot,
        .raw_reset = cause,
        .image_crc = try image_crc(device),
    }, flash);
}

pub fn main() void {
    // Reset-cause and forced-download handling as in selftest_rwdt.zig.
    const cause: u32 = if (is_c3)
        peripherals.RTC_CNTL.RESET_STATE.read().RESET_CAUSE_PROCPU
    else
        peripherals.LP_CLKRST.RESET_CAUSE.read().RESET_CAUSE;
    // C3 TRM v1.4 §6.1.4, C6 TRM v1.2 §8.1.4 and H2 TRM v1.2 §7.1.4 and
    // Table 7.1-1. A power cycle or EN reset produces the chip power-on reset cause; 0x10 is an RWDT
    // system reset. Flash boot protection also produces 0x10, but only a
    // journal with a pending cut accepts it.
    const boot: workload.Boot = switch (cause) {
        0x01 => .pin_or_power_on,
        0x10 => .cut_watchdog,
        else => .other,
    };
    // Give the USB monitor time to reconnect before the next ARM report.
    hal.time.sleep_ms(1500);
    const report = run(boot, cause) catch |err| workload.setup_failed(boot, cause, err);
    while (true) {
        report.report(Board.log);
        hal.time.sleep_ms(1000);
    }
}
