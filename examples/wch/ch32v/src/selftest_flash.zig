const std = @import("std");
const microzig = @import("microzig");
const console = @import("selftest_console.zig");
const readback_check = @import("selftest_flash_readback.zig");
const hal = microzig.hal;
const flash = hal.flash;
const clock = hal.time;
const peripherals = microzig.chip.peripherals;
const TIM3 = peripherals.TIM3;
const TIM4 = peripherals.TIM4;
const period_us = 1000;
// The 512 ms block-erase deadline plus time for arming and teardown.
var dma_status_samples: [520]u32 = undefined;

pub const microzig_options: microzig.Options = .{
    // Leave space outside the debug image for the destructive scratch block.
    .panic_stack_trace = false,
    .overwrite_hal_interrupts = true,
    .hal = .{ .timebase = .systick },
    .interrupts = .{ .TIM3 = tim3_handler, .TIM4 = tim4_handler },
};

pub const ch32v_usbd = console.ch32v_usbd;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
    @export(&tim4_handler, .{ .name = "ch32v_flash_bench_allow_past_r0wait" });
}

const Sample = struct {
    irqs: u32 = 0,
    busy_irqs: u32 = 0,
    last_ticks: u32 = 0,
    longest_gap_ticks: u32 = 0,
};
var sample: Sample = .{};
var owned_region: ?flash.Region = null;

fn tim3_handler() linksection(".ch32v_flash_near_probe") callconv(microzig.cpu.riscv_calling_convention) void {
    sample_interrupt(TIM3);
}

fn tim4_handler() linksection(".ch32v_flash_probe") callconv(microzig.cpu.riscv_calling_convention) void {
    sample_interrupt(TIM4);
}

inline fn sample_interrupt(timer: anytype) void {
    if (timer.INTFR.read().UIF == 0) return;
    timer.INTFR.write_raw(hal.flag_clear.rw0(1, 1));
    const ticks = peripherals.PFIC.STK_CNTL.raw;
    sample.longest_gap_ticks = @max(sample.longest_gap_ticks, ticks -% sample.last_ticks);
    sample.last_ticks = ticks;
    sample.irqs += 1;
    if (peripherals.FLASH.STATR.read().BSY != 0) sample.busy_irqs += 1;
}

pub fn main() void {
    console.init();
    while (true) {
        console.wait_for_host();
        run() catch |err| console.print("FAIL flash {t}", .{err}) catch continue;
    }
}

fn run() !void {
    // A timeout retains the claim and the handle. Retry cleanup before
    // opening another region when the host requests a subsequent run.
    try close_region();
    run_trials() catch |err| {
        try close_region();
        return err;
    };
    try close_region();
}

fn run_trials() !void {
    const image = flash.Region.init(flash.base_address, flash.page_size);
    try expect_error(image, error.Overlap, "flash image overlap");
    const outside = flash.Region.init(flash.end_address, flash.page_size);
    try expect_error(outside, error.OutOfRange, "flash region bounds");
    try check_protection();

    const region = try open_region(flash.end_address - flash.block_size, flash.block_size);
    try expect_error(region.erase_page(flash.block_size), error.OutOfRange, "flash operation bounds");

    const page = flash.block_size - flash.page_size;
    var readback: [flash.page_size]u8 = undefined;
    const data = comptime pattern();
    try seed_page(region, page, &data);
    if (!try measure_erase(region, .TIM3, page, false)) return;
    try region.read(page, &readback);
    try console.check(is_erased(&readback), "flash page erase", "addr={x} word={x}", .{
        flash.end_address - flash.page_size, std.mem.readInt(u32, readback[0..4], .little),
    });
    const start_program = clock.get_time_since_boot().to_us();
    try region.program_page(page, &data);
    const program_us = clock.get_time_since_boot().to_us() - start_program;
    try region.read(page, &readback);
    try console.check(std.mem.eql(u8, &data, &readback), "flash program", "us={}", .{program_us});
    if (try measure_erase(region, .TIM4, page, false)) {
        try region.read(page, &readback);
        try console.check(is_erased(&readback), "flash page re-erase", "first_word=0x{x}", .{
            std.mem.readInt(u32, readback[0..4], .little),
        });
    } else {
        // Repeat the erase of this programmed page without the far ISR,
        // then continue to the block trials if the controller recovered.
        try region.read(page, &readback);
        try console.print("Page after TIM4 failure first_word=0x{x}", .{std.mem.readInt(u32, readback[0..4], .little)});
        _ = try measure_erase(region, .TIM3, page, false);
    }
    inline for (.{ .TIM3, .TIM4 }) |irq| {
        try seed_block(region, &data);
        _ = try measure_erase(region, irq, 0, true);
        const mismatch = try readback_check.first_mismatch(region, flash.page_size, flash.block_size, flash.erased_word);
        if (mismatch) |bad| {
            try console.check(false, @tagName(irq) ++ " block read-back", "off={x} word={x}", .{
                bad.offset, bad.word,
            });
        } else {
            try console.check(true, @tagName(irq) ++ " block read-back", "bytes={} word={x}", .{
                flash.block_size, flash.erased_word,
            });
        }
    }
}

fn open_region(address: u32, length: u32) flash.Error!*flash.Region {
    owned_region = try flash.Region.init(address, length);
    return &owned_region.?;
}

fn close_region() flash.Error!void {
    if (owned_region) |*region| {
        try region.deinit();
        owned_region = null;
    }
}

fn seed_block(region: *flash.Region, data: *const [flash.page_size]u8) !void {
    for (0..flash.block_size / flash.page_size) |page| {
        try seed_page(region, @intCast(page * flash.page_size), data);
        console.poll();
    }
}

fn seed_page(region: *flash.Region, offset: u32, data: *const [flash.page_size]u8) !void {
    var readback: [flash.page_size]u8 = undefined;
    try region.read(offset, &readback);
    if (!is_erased(&readback)) try region.erase_page(offset);
    try region.program_page(offset, data);
}

fn pattern() [flash.page_size]u8 {
    var bytes: [flash.page_size]u8 = undefined;
    for (&bytes, 0..) |*byte, index| byte.* = @truncate(index ^ 0xa5);
    return bytes;
}

fn is_erased(bytes: *const [flash.page_size]u8) bool {
    for (0..flash.page_size / 4) |index| {
        if (std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little) != flash.erased_word) return false;
    }
    return true;
}

fn expect_error(result: anytype, expected: flash.Error, comptime name: []const u8) !void {
    const value = result catch |err| {
        try console.check(err == expected, name, "{t}", .{err});
        return;
    };
    if (@TypeOf(value) == flash.Region) {
        owned_region = value;
        try close_region();
    }
    try console.check(false, name, "operation succeeded", .{});
}

fn check_protection() !void {
    const wpr = peripherals.FLASH.WPR.raw;
    // Sectors wholly outside the first 36 KiB keep this negative check away
    // from the running image and the far interrupt handler. RM §32.6.
    var sector: u32 = 9;
    while (sector < 31) : (sector += 1) {
        if (wpr & (@as(u32, 1) << @as(u5, @intCast(sector))) != 0) continue;
        const address = flash.base_address + sector * 4096;
        const region = open_region(address, flash.page_size) catch |err| switch (err) {
            error.Overlap => continue,
            else => return err,
        };
        try expect_error(region.erase_page(0), error.WriteProtected, "flash WriteProtected");
        try close_region();
        return;
    }
    try console.print("SKIP WriteProtected unprotected scratch WPR=0x{x:0>8}", .{wpr});
}

fn measure_erase(region: *flash.Region, comptime irq: microzig.cpu.Interrupt, offset: u32, comptime block: bool) !bool {
    const timer = if (irq == .TIM3) TIM3 else TIM4;
    const freq = hal.clocks.get_freqs();
    const timer_hz = if (freq.hclk == freq.pclk1) freq.pclk1 else freq.pclk1 * 2;
    microzig.hal.clocks.enable_peripheral_clock(if (irq == .TIM3) .TIM3 else .TIM4);
    timer.CTLR1.modify(.{ .CEN = 0 });
    timer.PSC.write(.{ .PSC = @intCast(timer_hz / 1_000_000 - 1) });
    timer.ATRLR.write_raw(period_us - 1);
    timer.SWEVGR.write(.{ .UG = 1 });
    timer.INTFR.write_raw(0);
    sample = .{ .last_ticks = peripherals.PFIC.STK_CNTL.raw };
    // RM Table 11-5 routes TIM3_UP to DMA1 channel 3 and TIM4_UP to
    // channel 7. Sample FLASH_STATR on the very same update event that
    // requests the ISR, even when the CPU stalls fetching the handler.
    const channel: hal.dma.Channel = if (irq == .TIM3) .Ch3 else .Ch7;
    try hal.dma_bounds.check(@intFromPtr(&dma_status_samples), dma_status_samples.len, @sizeOf(u32));
    try channel.try_setup_transfer(&dma_status_samples, hal.dma.PeripheralTarget{
        .addr = @intFromPtr(&peripherals.FLASH.STATR),
    }, .{});
    timer.DMAINTENR.modify(.{ .UIE = 1, .UDE = 1 });
    microzig.cpu.interrupt.enable(irq);
    timer.CTLR1.modify(.{ .CEN = 1 });

    const started = clock.get_time_since_boot().to_us();
    const result = if (block) region.erase_block(offset) else region.erase_page(offset);
    const finished = clock.get_time_since_boot().to_us();
    channel.stop();
    timer.DMAINTENR.modify(.{ .UDE = 0 });
    const transferred = dma_status_samples.len - channel.get_remaining_count();
    const dma_ok = if (channel.poll_completion()) |_| true else |_| false;
    const snapshots: *const volatile [dma_status_samples.len]u32 = &dma_status_samples;
    var busy_updates: usize = 0;
    for (0..transferred) |index| busy_updates += @intFromBool(snapshots[index] & 1 != 0);
    const elapsed = finished - started;
    const status = peripherals.FLASH.STATR.raw;
    const control = peripherals.FLASH.CTLR.raw;
    // Wait one update so the recorded maximum includes any gap that ended
    // with the operation. Stop the source before reading ISR-owned data.
    hal.time.delay_us(period_us + 1);
    microzig.cpu.interrupt.disable(irq);
    timer.CTLR1.modify(.{ .CEN = 0 });
    timer.DMAINTENR.modify(.{ .UIE = 0 });

    const verified = if (result) |_| true else |_| false;
    const serviced = if (irq == .TIM3) sample.busy_irqs != 0 else sample.irqs != 0;
    const stimulated = dma_ok and busy_updates != 0 and serviced;
    const trial = @tagName(irq) ++ (if (block) " block" else " page");
    try console.check(verified and stimulated, trial ++ " erase", "us={} period={}", .{ elapsed, period_us });
    try console.print(trial ++ " DMA busy={}/{} ok={}", .{ @as(u16, @intCast(busy_updates)), @as(u16, @intCast(transferred)), dma_ok });
    try console.print(trial ++ " IRQs={} busy={}", .{ sample.irqs, sample.busy_irqs });
    try console.print(trial ++ " gap_us={}", .{@as(u64, sample.longest_gap_ticks) * 1_000_000 / freq.hclk});
    if (result) |_| {} else |err| {
        try console.print(trial ++ " erase {t}", .{err});
        try console.print(trial ++ " sr={x} cr={x}", .{ status, control });
    }
    return verified;
}
