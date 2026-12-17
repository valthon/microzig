const std = @import("std");
const microzig = @import("microzig");
const ff = @import("fatfs");
const Disk = @import("fat_disk.zig").Disk;
const options = @import("sd_options");
const usb_console = if (options.usb_console) @import("net/usb_console.zig") else void;
const Queue = @import("net/uart_log_queue.zig").Queue;
const status_log = @import("sd_status_log.zig");
const board = microzig.board;
const hal = microzig.hal;
const Card = microzig.drivers.storage.SD_Card(hal.sdio.Host);
const block_size = microzig.drivers.base.BlockDevice.block_size;
const log = std.log.scoped(.sd_card);

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .logFn = console_log,
    .log_scope_levels = &.{
        .{ .scope = .usb_dev, .level = .err },
        .{ .scope = .usb_ctrl, .level = .err },
        .{ .scope = .usb_cdc, .level = .err },
    },
});
comptime {
    _ = microzig.export_startup();
}

var host: hal.sdio.Host = undefined;
var card: Card = .{ .host = &host };
var fat_buffer: [4096]u8 align(4) = undefined;
var usb_logs: Queue = .{};
var uart_ready = false;
var clock_ready = false;
var servicing_usb = false;

const Outcome = enum { not_run, disabled, passed, failed };
const Summary = struct {
    identify: Outcome = .not_run,
    raw_multi: Outcome = if (options.raw_test) .not_run else .disabled,
    raw_unaligned: Outcome = if (options.raw_test) .not_run else .disabled,
    raw_restore: Outcome = if (options.raw_test) .not_run else .disabled,
    fat: Outcome = .not_run,
    route: ?hal.sdio.Route = null,
    ethmac_enabled: bool = false,
    block_addressed: bool = false,
    bus_width: microzig.drivers.base.SD_Host.BusWidth = .one_bit,
    clock_hz: u32 = 0,
    blocks: u64 = 0,
    write_us: u64 = 0,
    read_us: u64 = 0,

    fn print(self: Summary) void {
        if (self.route) |route| {
            const kind = if (!self.block_addressed) "SDSC" else if (self.blocks <= 32 * (1 << 30) / block_size) "SDHC" else "SDXC";
            log.info("Route {t}, ETHMACEN {}, {s}, {} blocks / {} B, {t}, {} Hz", .{
                route, self.ethmac_enabled, kind, self.blocks, self.blocks * block_size, self.bus_width, self.clock_hz,
            });
        } else {
            log.info("Requested route {t}, ETHMACEN {}", .{ host.data_pins, hal.sdio.ethmac_enabled() });
        }
        log.info("Identify {t}, raw multi {t}, raw unaligned {t}, raw restore {t}, FAT {t}", .{
            self.identify, self.raw_multi, self.raw_unaligned, self.raw_restore, self.fat,
        });
        if (options.raw_test and self.blocks >= 2)
            log.info("Raw: 2 x {} B aligned, 1 x {} B unaligned through block {}", .{ block_size, block_size, self.blocks - 1 });
        const bytes: u64 = fat_buffer.len * iterations;
        if (self.fat != .not_run) log.info("FAT test size {} B", .{bytes});
        if (self.write_us != 0) log.info("FAT write + sync {} B/s", .{bytes * 1_000_000 / self.write_us});
        if (self.read_us != 0) log.info("FAT read {} B/s", .{bytes * 1_000_000 / self.read_us});
    }
};

pub fn init() void {
    microzig.cpu.interrupt.disable_interrupts();
    host = .{ .clock = board.init(), .data_pins = @fromBackingInt(@intCast(@backingInt(options.data_pins))) };
    clock_ready = true;
}

pub fn main() void {
    if (usb_console != void) {
        usb_console.init();
        card.poll = .{ .context = &host, .function = service_usb };
        const deadline = host.clock.now_ms() + 15_000;
        while (!usb_console.is_open() and host.clock.now_ms() < deadline) service_usb(&host);
    } else {
        board.uart_setup.apply(.{ .baud_rate = 115200 });
        uart_ready = true;
    }

    var summary: Summary = .{};
    run_tests(&summary);
    summary.print();
    if (usb_console != void) {
        var next_report = host.clock.now_ms() + 5000;
        while (true) {
            service_usb(&host);
            const now = host.clock.now_ms();
            if (now >= next_report) {
                next_report = now + 5000;
                if (usb_console.is_open()) summary.print();
            }
        }
    }
}

fn run_tests(summary: *Summary) void {
    summary.identify = .failed;
    card.init() catch |err| {
        report("identify", err);
        return;
    };
    defer card.deinit() catch |err| report("deinit", err);
    summary.route = host.route;
    summary.ethmac_enabled = hal.sdio.ethmac_enabled();
    summary.block_addressed = card.block_addressed;
    summary.bus_width = host.bus_width;
    summary.clock_hz = host.clock_hz;
    summary.blocks = card.block_count() catch |err| {
        report("capacity", err);
        return;
    };
    summary.identify = .passed;
    if (options.raw_test) {
        host.clear_fault();
        raw_test(summary) catch return;
    }
    host.clear_fault();
    summary.fat = .failed;
    test_file(summary) catch return;
    summary.fat = .passed;
}

fn service_usb(_: *anyopaque) void {
    if (servicing_usb) return;
    servicing_usb = true;
    defer servicing_usb = false;
    usb_console.poll(host.clock.now_ms());
    usb_logs.drain(usb_console.Port{});
}

/// Stamps lines with the polled clock: TIM2 is not running.
fn console_log(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    // A panic in board.init logs before the clock exists.
    if (!clock_ready or (usb_console == void and !uart_ready)) return;
    var buffer: [256]u8 = undefined;
    const line = std.mem.print(&buffer, "[{} ms] {s} ({s}) " ++ format ++ "\r\n", .{ host.clock.now_ms(), level.asText(), @tagName(scope) } ++ args) catch {
        usb_logs.dropped +%= 1;
        return;
    };
    if (usb_console != void) {
        // A failure report and the summary arrive with no poll between
        // them. Send queued bytes to a host that has the port open rather than drop lines.
        const deadline = host.clock.now_ms() + 100;
        while (line.len > usb_logs.bytes.len - usb_logs.len and !servicing_usb and
            usb_console.is_open() and host.clock.now_ms() < deadline) service_usb(&host);
        usb_logs.enqueue(line);
    } else _ = board.uart_setup.instance.write_blocking(line, .no_deadline) catch {};
}

fn report(phase: []const u8, err: anyerror) void {
    log.err("{s} failed with {t}", .{ phase, err });
    status_log.report(.sd_card, host.flags);
}

fn check_fat(phase: []const u8, result: ff.FRESULT, disk: *const Disk) error{FatError}!void {
    if (result == ff.FR_OK) return;
    log.err("{s} failed with FatFs result {}", .{ phase, result });
    if (disk.last_error) |err| log.err("Disk error {t}", .{err});
    status_log.report(.sd_card, host.flags);
    return error.FatError;
}

const filename = "0:/SDTEST.BIN";
const iterations = 16;

fn pattern(chunk: usize, offset: usize) u8 {
    return @truncate(chunk * 53 + offset * 17 + offset / block_size);
}

fn test_file(summary: *Summary) !void {
    var disk: Disk = .{ .device = card.block_device() };
    disk.attach() catch |err| {
        report("attach", err);
        return err;
    };
    defer disk.detach();

    var volume: ff.FATFS = undefined;
    // Even a failed immediate mount registers the volume object.
    defer check_fat("unmount", ff.f_mount(null, "0:", 0), &disk) catch {};
    try check_fat("mount", ff.f_mount(&volume, "0:", 1), &disk);
    var file: ff.FIL = undefined;
    try check_fat("create SDTEST.BIN", ff.f_open(&file, filename, ff.FA_WRITE | ff.FA_READ | ff.FA_CREATE_NEW), &disk);
    var file_open = true;
    errdefer {
        // Best effort, so that a failed run does not block the next one.
        // FatFs forbids unlinking an open file, so keep it if close fails.
        const closed = !file_open or ff.f_close(&file) == ff.FR_OK;
        if (closed) _ = ff.f_unlink(filename);
    }

    const write_start = host.now_us();
    for (0..iterations) |chunk| {
        for (&fat_buffer, 0..) |*byte, offset| byte.* = pattern(chunk, offset);
        var written: ff.UINT = undefined;
        try check_fat("write", ff.f_write(&file, &fat_buffer, fat_buffer.len, &written), &disk);
        if (written != fat_buffer.len) {
            report("write", error.ShortWrite);
            return error.ShortWrite;
        }
    }
    try check_fat("sync", ff.f_sync(&file), &disk);
    summary.write_us = @max(1, host.now_us() - write_start);
    try check_fat("rewind", ff.f_lseek(&file, 0), &disk);
    var read_time: u64 = 0;
    for (0..iterations) |chunk| {
        for (&fat_buffer, 0..) |*byte, offset| byte.* = ~pattern(chunk, offset);
        var got: ff.UINT = undefined;
        const chunk_start = host.now_us();
        try check_fat("read", ff.f_read(&file, &fat_buffer, fat_buffer.len, &got), &disk);
        read_time += host.now_us() - chunk_start;
        if (got != fat_buffer.len) {
            report("read", error.ShortRead);
            return error.ShortRead;
        }
        for (&fat_buffer, 0..) |byte, offset| {
            if (byte == pattern(chunk, offset)) continue;
            report("compare", error.DataMismatch);
            return error.DataMismatch;
        }
    }
    summary.read_us = @max(1, read_time);
    try check_fat("close", ff.f_close(&file), &disk);
    file_open = false;
    try check_fat("remove test file", ff.f_unlink(filename), &disk);
}

var saved: [2 * block_size]u8 align(4) = undefined;
var test_blocks: [2 * block_size]u8 align(4) = undefined;
var received: [2 * block_size + 1]u8 align(4) = undefined;

fn raw_test(summary: *Summary) !void {
    summary.raw_multi = .failed;
    const blocks = summary.blocks;
    if (blocks < 2) {
        report("raw range", error.InvalidBlock);
        return error.InvalidBlock;
    }
    const first = blocks - 2;
    log.warn("Destructive raw test on blocks {} and {}", .{ first, first + 1 });
    card.read_blocks(first, &saved) catch |err| {
        report("raw backup", err);
        return err;
    };
    // Read the backup twice: a read that reports success without filling its
    // buffer must not lead to writing the wrong data back.
    const again = received[0..saved.len];
    for (again, &saved) |*byte, expected| byte.* = ~expected;
    card.read_blocks(first, again) catch |err| {
        report("raw backup check", err);
        return err;
    };
    if (!std.mem.eql(u8, &saved, again)) {
        report("raw backup compare", error.DataMismatch);
        return error.DataMismatch;
    }
    for (&test_blocks, &saved) |*test_byte, old| test_byte.* = ~old;

    const cid = card.cid;
    var phase: []const u8 = undefined;
    const result: ?anyerror = if (raw_compare(first, &phase, summary)) |_| null else |err| failed: {
        report(phase, err);
        break :failed err;
    };
    host.clear_fault();
    summary.raw_restore = .failed;
    if (result != null and card.block_count() == error.NotInitialized) {
        // A terminal transfer failure disables the host. Reidentify before
        // attempting to put the original blocks back.
        card.init() catch |err| {
            report("raw restore identify", err);
            return err;
        };
        if (card.cid != cid) {
            report("raw restore identity", error.CardChanged);
            return error.CardChanged;
        }
    }
    card.write_blocks(first, &saved) catch |err| {
        report("raw restore write", err);
        return err;
    };
    card.sync() catch |err| {
        report("raw restore sync", err);
        return err;
    };
    const restored = received[0..saved.len];
    for (restored, &saved) |*byte, expected| byte.* = ~expected;
    card.read_blocks(first, restored) catch |err| {
        report("raw restore read", err);
        return err;
    };
    if (!std.mem.eql(u8, &saved, restored)) {
        report("raw restore compare", error.DataMismatch);
        return error.DataMismatch;
    }
    summary.raw_restore = .passed;
    if (result) |err| return err;
    log.info("Raw compare passed and original blocks restored", .{});
}

fn raw_compare(first: u64, phase: *[]const u8, summary: *Summary) !void {
    phase.* = "raw multi-block write";
    try card.write_blocks(first, &test_blocks);
    const multi = received[0..test_blocks.len];
    for (multi, &test_blocks) |*byte, expected| byte.* = ~expected;
    phase.* = "raw multi-block read through last block";
    try card.read_blocks(first, multi);
    phase.* = "raw multi-block compare";
    if (!std.mem.eql(u8, &test_blocks, multi)) return error.DataMismatch;

    summary.raw_multi = .passed;
    summary.raw_unaligned = .failed;
    const unaligned = received[1..][0..block_size];
    const last = first + 1;
    // Use a distinct value for the unaligned write so the following read
    // cannot pass by returning the previous multi-block write.
    @memcpy(unaligned, saved[block_size..]);
    phase.* = "raw unaligned write";
    try card.write_blocks(last, unaligned);
    for (unaligned, saved[block_size..]) |*byte, expected| byte.* = ~expected;
    // The driver reads into its bounce block, which still holds this data.
    for (&card.bounce, saved[block_size..]) |*byte, expected| byte.* = ~expected;
    phase.* = "raw unaligned read";
    try card.read_blocks(last, unaligned);
    phase.* = "raw unaligned compare";
    if (!std.mem.eql(u8, saved[block_size..], unaligned)) return error.DataMismatch;
    summary.raw_unaligned = .passed;
}
