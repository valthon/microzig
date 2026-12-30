//! Reads the flash chip of the Circuit Playground Express and loops SPI output back through its pad.
//! See README.md for the checks and the record. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const hal = microzig.hal;
const board = microzig.board;
const spi = hal.spi;
const DatagramDevice = microzig.drivers.base.DatagramDevice;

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
    flash_identity,
    dma_reads,
    loop_back,
    rate,
    modes,
    sharing,
    selection,
    masked,
    two_blocks,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    flash_identity,
    dma_reads,
    selection,
    loop_back,
    modes,
    sharing,
    masked,
    two_blocks,
    crossover,
    record,
    blink,
};

fn enter(step: Step) void {
    self_test.enter(step);
}

/// Requests for each step that the driver has near its limit, and some slower ones.
const requested_rates = [_]u32{ 8_000_000, 6_000_000, 4_800_000, 4_000_000, 3_000_000, 2_000_000, 1_000_000, 400_000, 100_000 };
const measured_lengths = [_]usize{ 4, 8, 16, 32 };

const magic = 0x31325053; // "SP21"

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// The first byte of the answer is the lowest.
    flash_id: u32 = 0,
    read_failures: u32 = 0,
    loop_failures: u32 = 0,
    mode_failures: u32 = 0,
    first_error: u32 = 0,
    loop_cycles: [requested_rates.len]u32 = @splat(0),
    crossover: u32 = 0,
    cpu_cycles: [measured_lengths.len]u32 = @splat(0),
    dma_cycles: [measured_lengths.len]u32 = @splat(0),
    two_block_cycles: u32 = 0,
    programmed_bytes: u32 = 0,
    reserved: [17]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

var record: Record = .{};

fn mark(check: Check, passed: bool) void {
    self_test.mark(&record, check, passed);
}

fn note(code: u32) void {
    if (record.first_error == 0) record.first_error = code;
}

/// Records the error of a transfer, and returns whether there was none.
fn ok(result: spi.Error!void) bool {
    result catch |err| {
        note(switch (err) {
            error.Busy => 1,
            error.Timeout => 2,
            error.Overrun => 3,
            error.DmaFailed => 4,
        });
        return false;
    };
    return true;
}

fn initialized(comptime Bus: type) bool {
    Bus.init() catch {
        note(5);
        return false;
    };
    return true;
}

const flash_config: spi.Config = .{
    .sercom = 3,
    .sck = board.flash_sck,
    .mosi = board.flash_mosi,
    .miso = board.flash_miso,
};
const Flash = spi.Bus(flash_config);

/// The output goes back in through its own pad. The flash sees clock and data, but is not selected.
fn LoopBack(comptime rate_hz: u32, comptime mode: spi.Mode, comptime dma_threshold: usize) type {
    return spi.Bus(.{
        .sercom = 3,
        .sck = board.flash_sck,
        .mosi = board.flash_mosi,
        .miso = board.flash_mosi,
        .rate_hz = rate_hz,
        .mode = mode,
        .dma_threshold = dma_threshold,
    });
}

pub fn init() void {
    self_test.init(.{ .name = "spi", .magic = magic, .console = .windows });
}

pub fn main() void {
    enter(.flash_identity);
    self_test.region.erase_row(self_test.row) catch {};
    // Deselects the flash before any bus moves its clock.
    var flash: FlashDevice = .init(board.flash_cs);
    run(&flash);
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

const FlashDevice = hal.drivers.SPI_Device(Flash);

fn run(flash: *FlashDevice) void {
    if (!initialized(Flash)) return mark(.flash_identity, false);

    const datagrams = flash.datagram_device();
    record.flash_id = read_identity(datagrams);
    // JEDEC identity: capacity 0x15 is 2^21 bytes in the chips that Adafruit has used.
    const manufacturer: u8 = @truncate(record.flash_id);
    mark(.flash_identity, record.flash_id >> 16 == 0x15 and manufacturer != 0 and manufacturer != 0xff);

    enter(.dma_reads);
    compare_reads(flash);
    enter(.selection);
    mark(.selection, selection_works(flash));

    inline for (requested_rates, 0..) |rate_hz, i| {
        enter(.loop_back);
        const Bus = LoopBack(rate_hz, .mode0, spi.dma_threshold);
        if (!loops_back(Bus)) record.loop_failures |= 1 << i;
        record.loop_cycles[i] = measure_long_transfer(Bus);
    }
    mark(.loop_back, record.loop_failures == 0);
    mark(.rate, rates_fit());

    enter(.modes);
    inline for (.{ .mode1, .mode2, .mode3 }) |mode| {
        if (!loops_back(LoopBack(8_000_000, mode, spi.dma_threshold)))
            record.mode_failures |= 1 << @backingInt(@as(spi.Mode, mode));
    }
    enter(.sharing);
    mark(.sharing, read_identity(datagrams) == record.flash_id);
    enter(.modes);
    if (!mode3_reads_identity()) record.mode_failures |= 1 << @backingInt(spi.Mode.mode3);
    mark(.modes, record.mode_failures == 0);

    enter(.masked);
    mark(.masked, masked: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        break :masked loops_back(LoopBack(8_000_000, .mode0, spi.dma_threshold)) and
            read_identity(datagrams) == record.flash_id;
    });
    enter(.two_blocks);
    mark(.two_blocks, writes_two_blocks());
    enter(.crossover);
    measure_crossover();
}

/// 0 if the transfer fails.
fn read_identity(device: DatagramDevice) u32 {
    var id: [3]u8 = undefined;
    device.connect() catch return 0;
    defer device.disconnect();
    device.write_then_read(&.{0x9f}, &id) catch return 0;
    return std.mem.readInt(u24, &id, .little);
}

fn mode3_reads_identity() bool {
    comptime var config = flash_config;
    config.mode = .mode3;
    const Bus = spi.Bus(config);
    if (!initialized(Bus)) return false;
    defer Bus.deinit();
    var device: hal.drivers.SPI_Device(Bus) = .init(board.flash_cs);
    const datagrams = device.datagram_device();
    datagrams.connect() catch return false;
    defer datagrams.disconnect();
    // The same command in both directions at once. The answer follows the command byte, and the
    // chunks end at different places.
    var command: [1]u8 = undefined;
    var id: [3]u8 = undefined;
    datagrams.transceivev(&.{ &.{ 0x9f, 0 }, &.{ 0, 0 } }, &.{ &command, &id }) catch return false;
    return std.mem.readInt(u24, &id, .little) == record.flash_id;
}

const read_lengths = [_]usize{ 1, 2, 15, 16, 17, 18, 31, 32, 33, 64, 255, 256, 257, 1024 };
var reference: [1024]u8 = undefined;
var buffer: [1024]u8 = undefined;

/// Reads the start of the flash in pieces that the CPU moves, then in whole pieces.
fn compare_reads(flash: *FlashDevice) void {
    var pieces: [std.math.divCeil(usize, reference.len, spi.dma_threshold - 1) catch unreachable][]u8 = undefined;
    for (&pieces, 0..) |*piece, i| {
        const start = i * (spi.dma_threshold - 1);
        piece.* = reference[start..@min(start + spi.dma_threshold - 1, reference.len)];
    }
    if (!read_flash(flash, &pieces)) return mark(.dma_reads, false);
    for (reference) |byte| record.programmed_bytes += @intFromBool(byte != 0xff);

    for (read_lengths, 0..) |length, i| {
        // Differs from the reference in every byte.
        for (&buffer, reference) |*byte, expected| byte.* = ~expected;
        const matches = read_flash(flash, &.{buffer[0..length]}) and
            std.mem.eql(u8, reference[0..length], buffer[0..length]) and
            (length == buffer.len or buffer[length] == ~reference[length]);
        if (!matches) record.read_failures |= @as(u32, 1) << @intCast(i);
    }
    mark(.dma_reads, record.read_failures == 0);
}

fn read_flash(flash: *FlashDevice, chunks: []const []u8) bool {
    flash.connect() catch return false;
    defer flash.disconnect();
    // Read data from address 0.
    flash.writev(&.{&.{ 0x03, 0, 0, 0 }}) catch return false;
    _ = flash.readv(chunks) catch return false;
    return true;
}

fn selection_works(flash: *FlashDevice) bool {
    var byte: [1]u8 = undefined;
    if (flash.readv(&.{&byte})) |_| return false else |err| if (err != error.NotConnected) return false;
    var other = flash.*;
    flash.connect() catch return false;
    const refused = if (other.connect()) |_| false else |err| err == error.DeviceBusy;
    const busy = if (Flash.write("x")) |_| false else |err| err == error.Busy;
    // It does not own the select, so this changes nothing.
    other.disconnect();
    const still_selected = board.flash_cs.read() == 0;
    flash.disconnect();
    return refused and busy and still_selected and board.flash_cs.read() == 1;
}

fn pattern(i: usize) u8 {
    return @truncate(i *% 13 +% i / 251 +% 0x35);
}

fn loops_back(comptime Bus: type) bool {
    if (!initialized(Bus)) return false;
    defer Bus.deinit();
    for (&reference, 0..) |*byte, i| byte.* = pattern(i);
    for ([_]usize{ 1, 2, 15, 16, 17, 64, 256 }) |length| {
        // A byte that this leaves in the receiver would be the first of the next transfer.
        if (!ok(Bus.write(reference[300..340]))) return false;
        for (buffer[0 .. length + 1], reference[0 .. length + 1]) |*byte, expected| byte.* = ~expected;
        if (!ok(Bus.transceive(reference[0..length], buffer[0..length]))) return false;
        if (!std.mem.eql(u8, reference[0..length], buffer[0..length])) return false;
        if (buffer[length] != ~reference[length]) return false;
        // The output repeats the fill byte.
        if (!ok(Bus.read(buffer[0..length])) or !std.mem.allEqual(u8, buffer[0..length], 0)) return false;
    }
    return true;
}

const long_length = 256;

fn measure_long_transfer(comptime Bus: type) u32 {
    if (!initialized(Bus)) return 0;
    defer Bus.deinit();
    // The first transfer configures the block.
    if (!ok(Bus.write(reference[0..1]))) return 0;
    return measure(Bus, long_length);
}

fn measure(comptime Bus: type, length: usize) u32 {
    const window = self_test.quiet();
    defer window.end();
    const start = hal.time.get_ticks();
    if (!ok(Bus.transceive(reference[0..length], buffer[0..length]))) return 0;
    return @truncate(hal.time.get_ticks() - start);
}

fn rates_fit() bool {
    inline for (requested_rates, record.loop_cycles) |rate_hz, cycles| {
        const Bus = LoopBack(rate_hz, .mode0, spi.dma_threshold);
        // The CPU and the SERCOM run from the same clock.
        const wire = long_length * 8 * (hal.clocks.main_hz / Bus.rate_hz);
        if (cycles < wire or cycles > 2 * wire) return false;
    }
    return true;
}

fn writes_two_blocks() bool {
    const window = self_test.quiet();
    defer window.end();
    const Bus = LoopBack(8_000_000, .mode0, spi.dma_threshold);
    if (!initialized(Bus)) return false;
    defer Bus.deinit();
    // Any memory of this length will do. This is the start of the image and the flash after it.
    const image: [*]const u8 = @ptrFromInt(0x2000);
    const length = 70_000;
    const start = hal.time.get_ticks();
    if (!ok(Bus.write(image[0..length]))) return false;
    record.two_block_cycles = @truncate(hal.time.get_ticks() - start);
    const wire = length * 8 * (hal.clocks.main_hz / Bus.rate_hz);
    if (record.two_block_cycles < wire or record.two_block_cycles > 2 * wire) return false;
    return ok(Bus.transceive(reference[0..5], buffer[0..5])) and std.mem.eql(u8, reference[0..5], buffer[0..5]);
}

fn measure_crossover() void {
    const longest = 32;
    var cycles: [2][longest + 1]u32 = undefined;
    inline for (.{ longest + 1, 1 }, &cycles) |threshold, *of_path| {
        const Bus = LoopBack(8_000_000, .mode0, threshold);
        if (!initialized(Bus)) return;
        defer Bus.deinit();
        if (!ok(Bus.write(reference[0..1]))) return;
        for (1..longest + 1) |length| {
            // The SysTick handler can run during one of them.
            of_path[length] = @min(measure(Bus, length), measure(Bus, length));
        }
    }
    const by_cpu, const by_dma = cycles;
    for (measured_lengths, &record.cpu_cycles, &record.dma_cycles) |length, *cpu, *dma| {
        cpu.* = by_cpu[length];
        dma.* = by_dma[length];
    }
    record.crossover = longest + 1;
    while (record.crossover > 1 and by_dma[record.crossover - 1] <= by_cpu[record.crossover - 1])
        record.crossover -= 1;
}
