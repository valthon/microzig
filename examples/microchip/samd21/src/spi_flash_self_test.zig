//! Reads the flash chip of the Circuit Playground Express, and erases and writes one of its sectors. The
//! sector's content waits in RAM meanwhile and comes back at the end. See README.md for the checks, the record
//! and what can still lose the content.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const crash_report = @import("crash_report.zig");
const options = @import("self_test_options");
const hal = microzig.hal;
const board = microzig.board;
const SPI_NOR = microzig.drivers.storage.SPI_NOR;
const sector_size = SPI_NOR.sector_size;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{ .HardFault = self_test.hard_fault, .USB = self_test.usb_interrupt },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u4) {
    nothing_left,
    identity,
    reads,
    saved,
    refused,
    erased,
    written,
    restored,
    neighbors,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    identity,
    reads,
    find_sector,
    save,
    refused,
    erase,
    write,
    restore,
    neighbors,
    record,
    blink,
};

const magic = 0x31324c46; // "FL21"

/// What became of the sector's content.
const Outcome = enum(u32) { nothing_to_do, verified, failed };

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// The first byte of the answer is the lowest.
    flash_id: u32 = 0,
    /// Bits 2 to 5 or 6 show blocks that the chip protects.
    flash_status: u32 = 0,
    size: u32 = 0,
    /// Address of the sector that the test changes.
    sector: u32 = 0,
    was_blank: u32 = 0,
    /// For the content that an earlier run left in RAM.
    recovered: Outcome = .nothing_to_do,
    restored: Outcome = .nothing_to_do,
    /// Of the last restore.
    attempts: u32 = 0,
    first_error: u32 = 0,
    saved_crc: u32 = 0,
    restored_crc: u32 = 0,
    /// CPU cycles.
    read_cycles: u32 = 0,
    find_cycles: u32 = 0,
    erase_cycles: u32 = 0,
    /// For `write_length` bytes.
    write_cycles: u32 = 0,
    /// From before the erase until the content is back and verified.
    exposed_cycles: u32 = 0,
    reserved: [26]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

var record: Record = .{};

/// In RAM that the linker leaves out, so that it outlives a reset.
const backup: *volatile Backup = @ptrFromInt(options.backup_address);

const Backup = extern struct {
    /// `valid` from before the erase until the content is back.
    magic: u32,
    flash_id: u32,
    address: u32,
    /// Of `data`.
    checksum: u32,
    data: [sector_size]u8,

    const valid = 0x4b43_4142; // "BACK"

    comptime {
        std.debug.assert(@sizeOf(Backup) == options.backup_size);
    }

    /// Orders accesses to `data`, by the CPU or by DMA, before a later write of `magic` and the reverse.
    fn barrier() void {
        asm volatile ("dmb" ::: .{ .memory = true });
    }

    /// The driver and the DMAC access it only during calls.
    fn content() *[sector_size]u8 {
        return @volatileCast(&backup.data);
    }

    fn is_valid() bool {
        // After power-up the RAM holds anything.
        return backup.magic == valid and std.hash.Crc32.hash(content()) == backup.checksum;
    }

    fn drop() void {
        backup.magic = 0;
        barrier();
    }
};

const Bus = hal.spi.Bus(.{
    .sercom = 3,
    .sck = board.flash_sck,
    .mosi = board.flash_mosi,
    .miso = board.flash_miso,
});
const FlashDevice = hal.drivers.SPI_Device(Bus);
var device: FlashDevice = undefined;
var clock: hal.drivers.ClockDevice = .{};

fn enter(step: Step) void {
    self_test.enter(step);
}

fn mark(check: Check, passed: bool) void {
    self_test.mark(&record, check, passed);
}

/// Records the error of a call to the driver, and returns whether there was none.
fn ok(result: (SPI_NOR.InitError || SPI_NOR.EraseError)!void) bool {
    result catch |err| {
        note(switch (err) {
            error.IoError => 1,
            error.Timeout => 2,
            error.DeviceBusy => 3,
            error.NoDevice => 4,
            error.UnknownCapacity => 5,
            error.WriteRefused => 6,
            else => 7,
        });
        return false;
    };
    return true;
}

fn note(code: u32) void {
    if (record.first_error == 0) record.first_error = code;
}

/// Before anything else, content that a hang, a panic or a reset left in RAM goes back to the chip.
pub fn init() void {
    // On the board `self_test.init` does not return then, so that `hal.init` runs only once after `recover`.
    if (crash_report.crashed() and Backup.is_valid()) {
        hal.init();
        recover();
        crash_report.annotate(if (record.recovered == .verified) "restored. " else "NOT RESTORED. ");
    }
    self_test.init(.{ .name = "spi_flash", .magic = magic, .console = .windows });
    if (Backup.is_valid()) recover();
}

fn recover() void {
    record.recovered = if (open()) |flash| restore(flash) else .failed;
    // `run` opens it again.
    Bus.deinit();
}

pub fn main() void {
    enter(.identity);
    self_test.region.erase_row(self_test.row) catch {};
    run();
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

fn open() ?SPI_NOR {
    // Deselects the chip before the bus moves its clock.
    device = .init(board.flash_cs);
    Bus.init() catch {
        note(8);
        return null;
    };
    const flash = SPI_NOR.init(device.datagram_device(), clock.clock_device()) catch |err| {
        _ = ok(err);
        return null;
    };
    record.flash_id = std.mem.readInt(u24, std.mem.asBytes(&flash.identity), .little);
    return flash;
}

fn run() void {
    // Only the start of the next run may try again. This one would lose the content.
    mark(.nothing_left, record.recovered != .failed);
    if (record.recovered == .failed) return;

    const flash = open() orelse return mark(.identity, false);
    record.flash_status = read_status();
    record.size = flash.size;
    mark(.identity, flash.size == 2 * 1024 * 1024);

    enter(.reads);
    mark(.reads, reads_agree(flash));

    enter(.find_sector);
    find_sector(flash);
    const sector = record.sector;
    const before = neighbors_crc(flash, sector);

    enter(.save);
    const saved = before != null and save(flash, sector);
    mark(.saved, saved);
    if (!saved) return;

    enter(.refused);
    mark(.refused, refuses(flash));

    const start = hal.time.get_ticks();
    change(flash, sector);
    // Also after a failure in there.
    enter(.restore);
    record.restored = restore(flash);
    record.exposed_cycles = @truncate(hal.time.get_ticks() - start);
    mark(.restored, record.restored == .verified);

    enter(.neighbors);
    mark(.neighbors, neighbors_crc(flash, sector) == before);
}

fn read_status() u8 {
    const datagrams = device.datagram_device();
    var status: [1]u8 = undefined;
    datagrams.connect() catch return 0;
    defer datagrams.disconnect();
    datagrams.write_then_read(&.{0x05}, &status) catch return 0;
    return status[0];
}

var buffer: [sector_size]u8 = undefined;

/// One read against many short ones that start and end anywhere.
fn reads_agree(flash: SPI_NOR) bool {
    const start = hal.time.get_ticks();
    if (!ok(flash.read(0, &buffer))) return false;
    record.read_cycles = @truncate(hal.time.get_ticks() - start);
    var at: usize = 0;
    var length: usize = 1;
    while (at < buffer.len) : (length = length % 61 + 1) {
        var piece: [61]u8 = undefined;
        const part = piece[0..@min(length, buffer.len - at)];
        if (!ok(flash.read(@intCast(at), part))) return false;
        if (!std.mem.eql(u8, part, buffer[at..][0..part.len])) return false;
        at += part.len;
    }
    return true;
}

/// Chooses the last blank sector, where a loss would not matter, or the last one of the chip. Looks
/// at 2 MiB at most, for the watchdog.
fn find_sector(flash: SPI_NOR) void {
    const start = hal.time.get_ticks();
    defer record.find_cycles = @truncate(hal.time.get_ticks() - start);
    const last = flash.size - sector_size;
    record.sector = last;
    for (0..@min(512, flash.size / sector_size)) |i| {
        const sector = last - @as(u32, @intCast(i)) * sector_size;
        // Most sectors in use show it here.
        if (!is_blank(flash, sector, buffer[0..64])) continue;
        if (!is_blank(flash, sector, &buffer)) continue;
        record.sector = sector;
        record.was_blank = 1;
        return;
    }
}

fn is_blank(flash: SPI_NOR, address: u32, into: []u8) bool {
    return ok(flash.read(address, into)) and std.mem.allEqual(u8, into, 0xff);
}

fn neighbors_crc(flash: SPI_NOR, sector: u32) ?u32 {
    var crc: std.hash.Crc32 = .init();
    if (sector != 0) {
        if (!ok(flash.read(sector - sector_size, &buffer))) return null;
        crc.update(&buffer);
    }
    if (sector + sector_size != flash.size) {
        if (!ok(flash.read(sector + sector_size, &buffer))) return null;
        crc.update(&buffer);
    }
    return crc.final();
}

/// Two reads must agree before anything relies on the copy.
fn save(flash: SPI_NOR, sector: u32) bool {
    Backup.drop();
    if (!ok(flash.read(sector, Backup.content()))) return false;
    if (!ok(flash.read(sector, &buffer))) return false;
    if (!std.mem.eql(u8, Backup.content(), &buffer)) return false;
    record.saved_crc = std.hash.Crc32.hash(&buffer);
    backup.flash_id = record.flash_id;
    backup.address = sector;
    backup.checksum = record.saved_crc;
    Backup.barrier();
    backup.magic = Backup.valid;
    Backup.barrier();
    return Backup.is_valid();
}

fn refuses(flash: SPI_NOR) bool {
    var two: [2]u8 = @splat(0);
    const read_error = if (flash.read(flash.size - 1, &two)) |_| false else |err| err == error.OutOfRange;
    const write_error = if (flash.write(flash.size - 1, &two)) |_| false else |err| err == error.OutOfRange;
    const erase_error = if (flash.erase_sector(record.sector + 256)) |_| false else |err| err == error.Unaligned;
    return read_error and write_error and erase_error;
}

/// Starts and ends within a page.
const write_start = 100;
const write_length = 3000;

fn pattern(i: usize) u8 {
    return @truncate(i *% 13 +% i / 251 +% 0x35);
}

/// The time from here until the end of `restore` is the only one in which the chip lacks the content, so
/// everything else happens outside.
fn change(flash: SPI_NOR, sector: u32) void {
    const window = self_test.quiet();
    defer window.end();
    enter(.erase);
    var start = hal.time.get_ticks();
    if (!ok(flash.erase_sector(sector))) return mark(.erased, false);
    record.erase_cycles = @truncate(hal.time.get_ticks() - start);
    const erased = is_blank(flash, sector, &buffer);
    mark(.erased, erased);
    if (!erased) return;

    enter(.write);
    for (buffer[0..write_length], 0..) |*byte, i| byte.* = pattern(i);
    start = hal.time.get_ticks();
    if (!ok(flash.write(sector + write_start, buffer[0..write_length]))) return mark(.written, false);
    record.write_cycles = @truncate(hal.time.get_ticks() - start);
    mark(.written, ok(flash.read(sector, &buffer)) and holds_pattern());
}

fn holds_pattern() bool {
    for (buffer, 0..) |byte, i| {
        const written = i >= write_start and i < write_start + write_length;
        if (byte != if (written) pattern(i - write_start) else 0xff) return false;
    }
    return true;
}

/// Puts the content of a valid backup back and compares it. The backup stays valid if that fails.
fn restore(flash: SPI_NOR) Outcome {
    const sector = backup.address;
    // Not the chip that the content came from.
    if (backup.flash_id != record.flash_id) return .failed;
    record.attempts = 0;
    while (true) {
        if (ok(flash.read(sector, &buffer)) and std.mem.eql(u8, &buffer, Backup.content())) break;
        if (record.attempts == 3) return .failed;
        record.attempts += 1;
        if (!ok(flash.erase_sector(sector))) continue;
        // The erase has already done it for a blank sector.
        if (!std.mem.allEqual(u8, Backup.content(), 0xff)) _ = ok(flash.write(sector, Backup.content()));
    }
    Backup.drop();
    record.restored_crc = std.hash.Crc32.hash(&buffer);
    return .verified;
}
