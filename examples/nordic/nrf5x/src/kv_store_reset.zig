//! Reset self-test of the key-value store on the XIAO nRF52840 Sense, over its internal and its QSPI
//! flash. The image idles until a host sends a command over USB CDC and writes no flash before that:
//!
//!   ping                          answers "KV GUARD ready", which also comes every two seconds
//!   hang                          hangs with interrupts masked: must end in the bootloader
//!   dump REGION                   prints what `run` overwrites in `internal` or `qspi`
//!   run                           starts the self-test from nothing
//!   put REGION OFFSET HEX         stages 128 bytes in RAM; both numbers are hexadecimal
//!   commit REGION CRC32           writes the staged region where it differs and reads it back
//!   uf2                           enters the bootloader without a running watchdog
//!
//! kv_store_reset_guard.zig says how each boot decides what it is, and how a hang ends.
const std = @import("std");
const microzig = @import("microzig");
const console = @import("cdc_console");
const workload = @import("kv_store_reset_workload");
const harness = @import("selftest/harness.zig");
const guards = @import("kv_store_reset_guard.zig");
const backups = @import("kv_store_reset_backup.zig");
const hal = microzig.hal;
const board = microzig.board;
const InternalFlash = hal.drivers.InternalFlash;
const QspiFlash = hal.drivers.QspiFlash;

pub const std_options = microzig.std_options(.{});

const boot_us = 120_000_000;
/// Without a command for so long, the image returns to the bootloader.
const idle_us = 60_000_000;
const region_count = 2;
const image = @This();

/// Read by the bootloader. kv_store_reset.ld places it.
export const single_tap: u32 linksection(".single_tap") = guards.single_tap_magic;

/// Not in the RAM of this image, which starts above it (build.zig).
const start_word: *volatile u32 = @ptrFromInt(guards.start_word_address);

const GuardPort = struct {
    pub fn now_us() u64 {
        return hal.time.get_time_since_boot().to_us();
    }
    pub const reload = hal.wdt.reload_enabled;
    pub const service = harness.poll_usb;

    pub fn plan(record: guards.Record) void {
        board.mark(@bitCast(record));
        start_word.* = switch (record.kind) {
            .cut, .cut_failed, .expire, .leave => guards.start_application,
            .unreadable, .running, .hang => 0,
        };
        microzig.cpu.dsb();
    }
};
var guard: guards.Guard(GuardPort) = .{};

/// Why this boot came, and what it is for.
var next: guards.Next = undefined;
var last: guards.Record = undefined;
var raw_reset: u32 = undefined;
/// The cuts of the run so far.
var cuts: u8 = 0;

var panicking = false;

/// Faults come here too. Reports to an open terminal and returns to the bootloader, by the watchdog
/// if it runs: a soft reset would leave it running under the application that follows.
pub const panic = std.debug.FullPanic(struct {
    fn return_to_bootloader(message: []const u8, _: ?usize) noreturn {
        if (!panicking) {
            panicking = true;
            harness.log("KV reset panic: {s}", .{message});
        }
        if (hal.wdt.is_running()) {
            GuardPort.plan(.{ .kind = .running });
            while (true) {}
        }
        board.reboot_to_bootloader();
    }
}.return_to_bootloader);

/// Root init hook, so that the watchdog also covers the start of the HAL.
pub fn init() void {
    const reason = hal.power.reset_reason();
    hal.power.clear_reset_reason(reason);
    raw_reset = @bitCast(reason);
    last = .decode(board.breadcrumb.*, board.breadcrumb_magic);
    // A pin reset can set DOG too (nRF52840 anomaly 136).
    const watchdog_reset = reason.DOG == .Detected and reason.RESETPIN != .Detected;
    next = guards.decide(watchdog_state(), watchdog_reset, last, region_count * workload.cycles);
    switch (next) {
        .expire => {
            GuardPort.plan(.{ .kind = .expire });
            while (true) {}
        },
        .bootloader => {
            GuardPort.plan(.{ .kind = .running });
            board.reboot_to_bootloader();
        },
        .idle, .verify => {},
    }
    GuardPort.plan(.{ .kind = .running });
    if (!hal.wdt.is_running()) {
        hal.wdt.configure(.{ .timeout_ticks = guards.timeout_ticks }) catch |err| switch (err) {
            error.AlreadyRunning, error.InvalidTimeout, error.NoReloadRegisters => unreachable, // Checked, and constant.
        };
        hal.wdt.start();
    }
    hal.init();
    guard.allow(boot_us);
    board.init();
}

/// "Ours" is any watchdog that behaves as the one that `init` starts.
fn watchdog_state() guards.Watchdog {
    if (!hal.wdt.is_running()) return .stopped;
    const regs = microzig.chip.peripherals.WDT;
    const ticks = @as(u33, regs.CRV.read().CRV) + 1;
    return if (ticks == guards.timeout_ticks and regs.CONFIG.read().SLEEP == .Run) .ours else .{ .foreign = ticks };
}

comptime {
    _ = microzig.export_startup();
}

extern const microzig_flash_end: u8;
extern const microzig_data_load_start: u8;
// Startup writes here. If they were const, the compiler could drop that copy.
extern var microzig_data_start: u8;
extern var microzig_data_end: u8;

/// Adafruit S140/UF2 layout (port/nordic/nrf5x/build.zig): the stores, then the journal page. The
/// page behind them belongs to the storage self-test.
const application_start = 0x27000;
const internal_start = 0xe9000;
const internal_size = workload.store_sectors * InternalFlash.erase_size;
const journal_size = InternalFlash.erase_size;
/// The sector behind it belongs to the storage self-test.
const qspi_size = workload.store_sectors * QspiFlash.erase_size;
const qspi_start = board.flash_qspi_config.capacity - qspi_size - 2 * QspiFlash.erase_size;

var qspi: hal.qspi.QSPI = .{};
var internal_backup: backups.Backup(internal_size + journal_size) = .{};
var qspi_backup: backups.Backup(qspi_size) = .{};

const Board = struct {
    pub const WatchdogError = error{};
    pub const arm_before_io = true;
    pub const region_count = image.region_count;

    pub fn log(comptime fmt: []const u8, args: anytype) void {
        guard.poll();
        harness.log(fmt, args);
    }

    /// The workload asks for the time around every operation that it measures, which also keeps the
    /// watchdog fed.
    pub fn now_us() u64 {
        const now = GuardPort.now_us();
        guard.poll_at(now);
        return now;
    }

    pub fn seed() error{Timeout}!u32 {
        var entropy: u32 = 0;
        const start = hal.time.get_time_since_boot();
        try hal.rng.fill(std.mem.asBytes(&entropy), .enabled, start.add_duration(.from_ms(50)));
        return entropy;
    }

    pub fn exercise(session: anytype, context: Context) !void {
        if (session.checkpoint != null) if (context.reset_failure) |err| return err;
        try session.exercise(Board, context.flash, 0, "internal");
        const flash = try init_qspi();
        try session.exercise(Board, flash, 1, "qspi");
        try session.measure(Board, context.flash, 0, "internal");
        try session.measure(Board, flash, 1, "qspi");
        try qspi.deinit();
    }

    pub fn arm(delay_us: u32) WatchdogError!void {
        cuts += 1;
        guard.cut(delay_us, .{ .kind = .cut, .cuts = cuts });
    }

    pub fn record_io_failure() void {
        GuardPort.plan(.{ .kind = .cut_failed, .cuts = cuts });
    }

    pub fn wait_for_reset() error{WatchdogDidNotReset}!void {
        hal.time.sleep_ms(500);
        guard.missed();
        return error.WatchdogDidNotReset;
    }
};

const Context = struct {
    flash: InternalFlash,
    reset_failure: ?error{ArmedFlashOperationFailed},
};

fn image_end() usize {
    const data_end = @intFromPtr(&microzig_data_load_start) +
        (@intFromPtr(&microzig_data_end) - @intFromPtr(&microzig_data_start));
    return @max(@intFromPtr(&microzig_flash_end), data_end);
}

/// The linker keeps the image below these pages (build.zig).
fn internal_region(start: u32, size: u32) !InternalFlash {
    return InternalFlash.init(.{ .start = start, .end = start + size });
}

fn run(boot: workload.Boot, reset_failure: @FieldType(Context, "reset_failure")) !workload.Report {
    const journal = try internal_region(internal_start + internal_size, journal_size);
    // Only a cut continues a run.
    if (boot != .cut_watchdog) try workload.erase_journal(journal);
    return workload.run(Board, journal, .{
        .boot = boot,
        .raw_reset = raw_reset,
        .image_crc = workload.mapped_image_crc(application_start, image_end()),
    }, Context{
        .flash = try internal_region(internal_start, internal_size),
        .reset_failure = reset_failure,
    });
}

fn init_qspi() !QspiFlash {
    try qspi.init(board.flash_qspi_config);
    errdefer qspi.deinit() catch {};
    try qspi.wait_flash_ready();
    const id = try qspi.read_jedec_id();
    if (!std.mem.eql(u8, &id, &board.flash_jedec_id)) return error.UnexpectedJedecId;
    try board.enable_flash_quad(&qspi);
    return QspiFlash.init(&qspi, qspi_start, qspi_size);
}

fn dump(region: backups.Region) !void {
    switch (region) {
        .internal => try dump_flash(region, try internal_region(internal_start, internal_size + journal_size), internal_backup.bytes.len),
        .qspi => {
            const flash = try init_qspi();
            defer qspi.deinit() catch {};
            try dump_flash(region, flash, qspi_backup.bytes.len);
        },
    }
}

fn dump_flash(region: backups.Region, flash: anytype, size: u32) !void {
    var crc = std.hash.Crc32.init();
    var bytes: [32]u8 align(4) = undefined;
    var offset: u32 = 0;
    while (offset < size) : (offset += bytes.len) {
        guard.poll();
        try flash.read(offset, &bytes);
        crc.update(&bytes);
        harness.log("KV DUMP {t} {x} {x}", .{ region, offset, bytes });
    }
    harness.log("KV DUMP {t} END bytes={d} crc={x:0>8}", .{ region, size, crc.final() });
}

fn put(staged: backups.Command.Put) !void {
    switch (staged.region) {
        inline else => |region| try backup_of(region).put(staged.offset, staged.hex),
    }
    harness.log("KV PUT {t} {x} ok", .{ staged.region, staged.offset });
}

fn commit(wanted: backups.Command.Commit) !void {
    const written = switch (wanted.region) {
        .internal => try internal_backup.commit(
            try internal_region(internal_start, internal_size + journal_size),
            wanted.crc,
            poll_guard,
        ),
        .qspi => blk: {
            const flash = try init_qspi();
            defer qspi.deinit() catch {};
            break :blk try qspi_backup.commit(flash, wanted.crc, poll_guard);
        },
    };
    harness.log("KV COMMIT {t} ok crc={x:0>8} sectors_written={d}", .{ wanted.region, wanted.crc, written });
}

fn backup_of(comptime region: backups.Region) switch (region) {
    .internal => @TypeOf(&internal_backup),
    .qspi => @TypeOf(&qspi_backup),
} {
    return switch (region) {
        .internal => &internal_backup,
        .qspi => &qspi_backup,
    };
}

fn poll_guard() void {
    guard.poll();
}

/// No fault, no interrupt and no feeding: only the watchdog ends it.
fn hang() noreturn {
    harness.log("KV GUARD hangs with interrupts masked", .{});
    GuardPort.plan(.{ .kind = .hang });
    microzig.cpu.interrupt.disable_interrupts();
    while (true) {}
}

fn leave() noreturn {
    harness.log("KV GUARD leaves in {d} ms", .{guards.timeout_us / 1000});
    GuardPort.plan(.{ .kind = .leave });
    guard.expiring = true;
    while (true) harness.poll_usb();
}

fn log_ready() void {
    harness.log("KV GUARD ready last={t} cuts={d} reset=0x{x} watchdog_ms={d}", .{
        last.kind, last.cuts, raw_reset, guards.timeout_us / 1000,
    });
}

/// Returns the report of a run that needed no reset, which only a failed one does.
fn execute(command: backups.Command) !?workload.Report {
    switch (command) {
        .ping => log_ready(),
        .uf2 => leave(),
        .hang => hang(),
        .run => {
            cuts = 0;
            guard.allow(boot_us);
            return start_run(.other, null);
        },
        .dump => |region| try dump(region),
        .put => |staged| try put(staged),
        .commit => |wanted| try commit(wanted),
    }
    return null;
}

/// The workload and its report stay on the terminal that they start on.
fn start_run(boot: workload.Boot, reset_failure: @FieldType(Context, "reset_failure")) workload.Report {
    harness.pin_log();
    return run(boot, reset_failure) catch |err| workload.setup_failed(boot, raw_reset, err);
}

pub fn main() void {
    harness.start_usb();
    var report: ?workload.Report = null;
    if (next == .verify) {
        cuts = last.cuts;
        const began = GuardPort.now_us();
        while (Board.now_us() - began < 2_000_000) harness.poll_usb();
        report = start_run(.cut_watchdog, if (next.verify.io_failed) error.ArmedFlashOperationFailed else null);
    }

    var lines: console.Lines = .{};
    var said_us: u64 = 0;
    guard.allow(idle_us);
    while (true) {
        guard.poll();
        harness.poll_usb();
        const current = harness.terminal();
        lines.sync(console.Identity.key(current));
        const owner = current orelse continue;
        // What follows in this pass is for one terminal.
        harness.pin_log();

        const now = GuardPort.now_us();
        if (now - said_us >= 2_000_000) {
            said_us = now;
            log_ready();
            if (report) |result| result.report(harness.log);
        }

        var buffer: [64]u8 = undefined;
        for (buffer[0..harness.receive(owner, &buffer)]) |byte| {
            const line = lines.push(byte) orelse continue;
            const command = backups.Command.parse(line) orelse {
                harness.log("KV GUARD does not know this command", .{});
                continue;
            };
            guard.allow(idle_us);
            if (execute(command)) |result| {
                if (result) |done| report = done;
            } else |err| harness.log("KV GUARD {t} FAIL error={s}", .{ command, @errorName(err) });
            guard.allow(idle_us);
            // The command polled: the rest of this batch belongs to its terminal only.
            if (!console.Identity.eql(harness.terminal(), owner)) break;
        }
    }
}
