const std = @import("std");
const microzig = @import("microzig");
const workload = @import("kv_store_reset_workload");
const harness = @import("selftest/harness.zig");
const hal = microzig.hal;
const board = microzig.board;
const InternalFlash = hal.drivers.InternalFlash;
const QspiFlash = hal.drivers.QspiFlash;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

extern const microzig_flash_end: u8;
extern const microzig_data_load_start: u8;
// Startup writes here. If they were const, the compiler could drop that copy.
extern var microzig_data_start: u8;
extern var microzig_data_end: u8;

const name = "kv_store_reset";
const cut_stage = 0x4b56;
const io_failure_stage = 0x4b57;
const watchdog_failure_stage = 0x4b58;
const reporting_stage = 0x4b59;
const returning_from_uf2_stage = 0x4b5a;
const waiting_for_watchdog_stage = 0x4b5b;
var journal: ?InternalFlash = null;
var qspi: hal.qspi.QSPI = .{};

const Board = struct {
    pub const WatchdogError = error{ AlreadyRunning, InvalidTimeout, NoReloadRegisters };
    pub const arm_before_io = true;
    pub const log = harness.log;
    pub const region_count = 2;

    pub fn seed() error{Timeout}!u32 {
        var entropy: u32 = 0;
        const start = hal.time.get_time_since_boot();
        try hal.rng.fill(std.mem.asBytes(&entropy), .enabled, start.add_duration(.from_ms(50)));
        return entropy;
    }

    pub fn exercise(session: anytype, context: Context) !void {
        if (session.checkpoint != null) if (context.reset_failure) |err| return err;
        if (hal.wdt.is_running()) return wait_for_fallback_reset();
        try session.exercise(Board, context.flash, 0, "internal");
        const flash = try init_qspi();
        try session.exercise(Board, flash, 1, "qspi");
        try qspi.deinit();
    }

    pub fn arm(delay_us: u32) WatchdogError!void {
        // nRF52840 PS v1.11 §6.36. The HAL takes nominal LFCLK ticks.
        try hal.wdt.configure(.{ .timeout_ticks = @max(16, (delay_us * 32768 + 999_999) / 1_000_000) });
        board.mark(cut_stage);
        hal.wdt.start();
    }

    pub fn record_io_failure() void {
        board.mark(io_failure_stage);
    }

    pub fn wait_for_reset() error{WatchdogDidNotReset}!void {
        hal.time.sleep_ms(500);
        board.mark(watchdog_failure_stage);
        return error.WatchdogDidNotReset;
    }
};

const Context = struct {
    flash: InternalFlash,
    reset_failure: ?error{ ArmedFlashOperationFailed, UnexpectedWatchdogReset, WatchdogDidNotReset },
};

fn run(boot: workload.Boot, raw_reset: u32, reset_failure: @FieldType(Context, "reset_failure")) !workload.Report {
    // The XIAO target in port/nordic/nrf5x/build.zig cites the Adafruit
    // S140/UF2 bootloader layout. Leave the storage self-test's page alone.
    const store_size = workload.store_sectors * InternalFlash.erase_size;
    const end = 0xed000 - InternalFlash.erase_size;
    const start = end - store_size - InternalFlash.erase_size;
    const data_end = @intFromPtr(&microzig_data_load_start) +
        (@intFromPtr(&microzig_data_end) - @intFromPtr(&microzig_data_start));
    const image_end = @max(@intFromPtr(&microzig_flash_end), data_end);
    if (image_end <= 0x27000 or image_end > start) return error.ImageOverlapsScratch;
    const flash = try InternalFlash.init(.{ .start = start, .end = start + store_size });
    journal = try InternalFlash.init(.{ .start = start + store_size, .end = end });
    return workload.run(Board, journal.?, .{
        .boot = boot,
        .raw_reset = raw_reset,
        .image_crc = workload.mapped_image_crc(0x27000, image_end),
    }, Context{
        .flash = flash,
        .reset_failure = reset_failure,
    });
}

fn init_qspi() !QspiFlash {
    try qspi.init(board.flash_qspi_config);
    try qspi.wait_flash_ready();
    const id = try qspi.read_jedec_id();
    if (!std.mem.eql(u8, &id, &board.flash_jedec_id)) return error.UnexpectedJedecId;
    try board.enable_flash_quad(&qspi);
    // The XIAO links its image into internal flash. Leave the QSPI scratch
    // sector used by selftest/storage.zig alone.
    const store_size = workload.store_sectors * QspiFlash.erase_size;
    const end = board.flash_qspi_config.capacity - QspiFlash.erase_size;
    const start = end - store_size - QspiFlash.erase_size;
    return QspiFlash.init(&qspi, start, store_size);
}

fn mark_uf2_return() void {
    board.mark(returning_from_uf2_stage);
}

fn wait_for_fallback_reset() error{WatchdogDidNotReset}!void {
    // nRF52840 PS v1.11 §§5.3.6.8 and 6.36. A soft reset keeps the
    // watchdog running and its timeout locked. Let it expire before
    // configuring the short cut watchdog. A start record can have no cuts yet.
    board.mark(waiting_for_watchdog_stage);
    harness.log("KV reset waiting for retained watchdog to reset", .{});
    // PS v1.11 §6.36 gives (CRV + 1) / 32768 seconds. Round up and
    // allow one extra second for the reset. Use u64 for the full CRV range.
    const crv = microzig.chip.peripherals.WDT.CRV.read().CRV;
    const timeout_us = ((@as(u64, crv) + 1) * 1_000_000 + 32767) / 32768;
    hal.time.sleep_us(timeout_us + 1_000_000);
    return error.WatchdogDidNotReset;
}

fn rerun() anyerror!void {
    try workload.erase_journal(journal orelse return error.JournalUnavailable);
    if (!hal.wdt.is_running()) {
        try hal.wdt.configure(.{ .timeout_ticks = 33 });
        board.mark(waiting_for_watchdog_stage);
        hal.wdt.start();
        hal.time.sleep_ms(500);
        return error.WatchdogDidNotReset;
    }
    return wait_for_fallback_reset();
}

fn append_report(comptime fmt: []const u8, args: anytype) void {
    harness.append(fmt ++ "\r\n", args);
}

pub fn main() void {
    const reason = hal.power.reset_reason();
    hal.power.clear_reset_reason(reason);
    // nRF52840 PS v1.11 §§5.3.6.8 and 5.3.7.11. Pin reset is explicit.
    // POR and brownout both clear RESETREAS and cannot be distinguished.
    const raw_reset: u32 = @bitCast(reason);
    const fresh = reason.RESETPIN == .Detected or raw_reset == 0;
    const watchdog_reset = !fresh and reason.DOG == .Detected;
    const breadcrumb = board.breadcrumb.*;
    if (watchdog_reset and breadcrumb == (board.breadcrumb_magic | reporting_stage)) {
        // The fallback expired after reporting. Offer UF2 once regardless
        // of the verdict or whether the journal saved it.
        mark_uf2_return();
        board.reboot_to_bootloader();
    }
    const returned_from_uf2 = !fresh and breadcrumb == (board.breadcrumb_magic | returning_from_uf2_stage);
    const reset_failure: @FieldType(Context, "reset_failure") = if (watchdog_reset) switch (breadcrumb) {
        board.breadcrumb_magic | cut_stage, board.breadcrumb_magic | waiting_for_watchdog_stage => null,
        board.breadcrumb_magic | io_failure_stage => error.ArmedFlashOperationFailed,
        board.breadcrumb_magic | watchdog_failure_stage => error.WatchdogDidNotReset,
        else => error.UnexpectedWatchdogReset,
    } else null;
    const boot: workload.Boot = if (fresh)
        .pin_or_power_on
    else if (returned_from_uf2)
        .uf2_return
    else if (watchdog_reset)
        .cut_watchdog
    else
        .other;
    if (!returned_from_uf2) board.mark(0);

    if (hal.wdt.is_running()) board.feed_bootloader_fallback();
    harness.start_usb();
    // The workload, its report and the rerun batch stay on the terminal they start on.
    harness.pin_log();
    const start = hal.time.get_time_since_boot().to_us();
    while (hal.time.get_time_since_boot().to_us() - start < 2_000_000)
        harness.poll_usb();

    const report = run(boot, raw_reset, reset_failure) catch |err|
        workload.setup_failed(boot, raw_reset, err);
    if (!returned_from_uf2) board.mark(reporting_stage);
    report.report(harness.log);
    report.report(append_report);
    const verdict = report.verdict;
    const suite = if (verdict.replayed) name ++ " REPLAY" else name;
    const internal_passed = @min(verdict.passed, workload.cycles);
    const qspi_passed = verdict.passed - internal_passed;
    harness.check(suite, "internal", internal_passed == workload.cycles, "resets_checked={d}", .{internal_passed});
    harness.check(suite, "qspi", qspi_passed == workload.cycles and verdict.failed == 0, "resets_checked={d}", .{qspi_passed});
    harness.check(suite, "result", verdict.failed == 0, "pass={d} fail={d} {s}", .{
        verdict.passed, verdict.failed, verdict.detail(),
    });
    // Keep the CDC 'uf2' command available and use the standard fallback once
    // the intentional resets are finished. Starting it earlier would lock WDT.
    if (!returned_from_uf2) _ = board.arm_bootloader_fallback(harness.fallback_ms);
    harness.finish_started(suite, mark_uf2_return, rerun);
}
