//! Loops UARTs back through their own output pads. See README.md for the checks and the record.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const hal = microzig.hal;
const board = microzig.board;
const uart = hal.uart;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{
        .HardFault = self_test.hard_fault,
        .DMAC = .{ .c = hal.dmac.interrupt },
        .SERCOM0 = .{ .c = Fast.interrupt },
        .SERCOM4 = .{ .c = Plain.interrupt },
        .SERCOM5 = .{ .c = Parity.interrupt },
        .USB = self_test.usb_interrupt,
    },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u4) {
    loop_back,
    lengths,
    rate,
    parity,
    late_handler,
    full_ring,
    masked,
    stream_device,
    log,
    claim,
    restart,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    loop_back,
    lengths,
    rate,
    parity,
    late_handler,
    full_ring,
    masked,
    stream_device,
    log,
    claim,
    restart,
    record,
    blink,
};

fn enter(step: Step) void {
    self_test.enter(step);
}

/// The board's UART pads, at the speed of a terminal.
const Plain = uart.Port(.{ .sercom = 4, .tx = board.uart_tx, .rx = board.uart_tx });
const Fast = uart.Port(.{
    .sercom = 0,
    .tx = board.a2,
    .rx = board.a2,
    .baud = fast_baud,
    .receive_size = fast_receive_size,
});
const Parity = uart.Port(.{
    .sercom = 5,
    .tx = board.i2c_sda,
    .rx = board.i2c_sda,
    .baud = parity_baud,
    .data_bits = 7,
    .parity = .even,
    .stop_bits = .two,
});
/// Another driver on the SERCOM of `Parity`, and on its pin.
const PadBus = hal.i2c.Bus(.{ .sercom = 5, .sda = board.i2c_sda, .scl = board.i2c_scl });

/// The receiver has room for two characters while the DMAC handler starts the next part of a transfer. That
/// limits the rates, more so with a slow clock. `hal.clocks` can't tell the clock here, since it depends on
/// `microzig_options`.
const is_slow = if (self_test.clock) |clock| clock.source == .osc8m else false;
const fast_baud = if (is_slow) 62_500 else 500_000;
const fast_receive_size = 64;
const parity_baud = if (is_slow) 57_600 else 460_800;

const lengths = [_]usize{ 1, 2, 255, 256, 257, 600 };
/// Bytes of a transfer whose time is measured.
const timed_length = 200;

const magic = 0x31324155; // "UA21"

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    fast_baud: u32 = fast_baud,
    /// A bit for each entry of `lengths`.
    length_failures: u32 = 0,
    /// CPU cycles of `timed_length` bytes from the end of `write` to that of `flush`.
    plain_cycles: u32 = 0,
    fast_cycles: u32 = 0,
    parity_cycles: u32 = 0,
    /// Bytes received while the handler was late, and the position of the third one in what was sent.
    late_bytes: u32 = 0,
    late_third: u32 = none,
    /// Bytes received into a ring that nobody reads.
    ring_bytes: u32 = 0,
    /// `Code` of each result.
    empty_read: u32 = @backingInt(Code.not_run),
    second_init: u32 = @backingInt(Code.not_run),
    write_after_deinit: u32 = @backingInt(Code.not_run),
    /// CPU cycles of a read without a byte and a time-out of 2 ms.
    empty_read_cycles: u32 = 0,
    first_error: u32 = 0,
    /// `uart.Errors` that no check expects: overrun in bit 0, frame, parity, failed transmission.
    unexpected: u32 = 0,
    reserved: [28]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

const Code = enum(u32) {
    ok,
    NotConnected,
    Timeout,
    DmaFailed,
    Busy,
    NoChannel,
    IoError,
    other,
    not_run = 0xff,
};

fn code_of(result: anytype) u32 {
    return @backingInt(if (result) |_| Code.ok else |err| switch (err) {
        inline else => |e| if (@hasField(Code, @errorName(e))) @field(Code, @errorName(e)) else Code.other,
    });
}

var record: Record = .{};

fn mark(check: Check, passed: bool) void {
    self_test.mark(&record, check, passed);
}

/// Records the first error, and returns whether there was none.
fn ok(result: anytype) bool {
    const code = code_of(result);
    if (record.first_error == 0) record.first_error = code;
    return code == 0;
}

/// Records errors that the caller did not cause.
fn clean(comptime Which: type) bool {
    const bits = error_bits(Which.take_errors());
    record.unexpected |= bits;
    return bits == 0;
}

fn error_bits(errors: uart.Errors) u32 {
    return @as(u32, @intFromBool(errors.overrun)) | @as(u32, @intFromBool(errors.frame)) << 1 |
        @as(u32, @intFromBool(errors.parity)) << 2 | @as(u32, @intFromBool(errors.transmit_failed)) << 3;
}

const only_overrun = 1;
const none = 0xff;

var pattern: [600]u8 = undefined;
var buffer: [601]u8 = undefined;

pub fn init() void {
    self_test.init(.{ .name = "uart", .magic = magic, .console = .windows });
}

pub fn main() void {
    enter(.loop_back);
    self_test.region.erase_row(self_test.row) catch {};
    // The period is not a power of two, so a lost or doubled byte shows.
    for (&pattern, 0..) |*byte, i| byte.* = @truncate(i * 7 + i / 251 + 3);
    run();
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

fn run() void {
    const started = ok(Plain.init()) and ok(Fast.init()) and ok(Parity.init());
    // The idle line is high, and the pad shows it.
    const idle = board.uart_tx.read() == 1 and board.a2.read() == 1 and board.i2c_sda.read() == 1;
    mark(.loop_back, started and idle and loops(Plain, 20));
    if (!started) return;

    for (lengths, 0..) |length, i| {
        // For each length, since a loop that fails ends at a long time-out.
        enter(.lengths);
        if (!loops(Fast, length)) record.length_failures |= @as(u32, 1) << @intCast(i);
    }
    mark(.lengths, record.length_failures == 0);

    enter(.rate);
    record.plain_cycles = measure(Plain);
    record.fast_cycles = measure(Fast);
    record.parity_cycles = measure(Parity);
    mark(.rate, rate_fits(record.plain_cycles, 115_200, 10) and
        rate_fits(record.fast_cycles, fast_baud, 10) and
        rate_fits(record.parity_cycles, parity_baud, 11));

    enter(.parity);
    mark(.parity, loops_seven_bits());
    enter(.late_handler);
    mark(.late_handler, keeps_the_buffer());
    enter(.full_ring);
    mark(.full_ring, keeps_what_fits());
    enter(.masked);
    mark(.masked, works_masked());
    enter(.stream_device);
    mark(.stream_device, streams());
    enter(.log);
    mark(.log, logs());
    enter(.claim);
    mark(.claim, keeps_the_sercom());
    enter(.restart);
    mark(.restart, restarts());
}

/// Sends and receives at the same time, since the length can be above that of the rings. A `write` that waits
/// for space would leave the bytes that arrive to the receive ring alone.
fn loops(comptime Which: type, length: usize) bool {
    const window = self_test.quiet();
    defer window.end();
    @memset(&buffer, 0xa5);
    var sent: usize = 0;
    var received: usize = 0;
    while (received < length) {
        if (sent < length) sent += Which.write(pattern[sent..length], 0) catch |err| switch (err) {
            error.Timeout => 0,
            else => return ok(@as(uart.Error!void, err)),
        };
        received += Which.read(buffer[received..length], null) catch |err| return ok(@as(uart.Error!void, err));
    }
    if (!ok(Which.flush(null)) or !clean(Which)) return false;
    return std.mem.eql(u8, pattern[0..length], buffer[0..length]) and buffer[length] == 0xa5;
}

/// 0 if it fails.
fn measure(comptime Which: type) u32 {
    const window = self_test.quiet();
    defer window.end();
    if (!ok(Which.write(pattern[0..timed_length], null))) return 0;
    // `write` copies all the bytes before it starts the DMA.
    const start = hal.time.get_ticks();
    if (!ok(Which.flush(null))) return 0;
    const cycles = hal.time.get_ticks() - start;
    drop_received(Which);
    // The receive ring of one of them is shorter.
    _ = Which.take_errors();
    return @truncate(cycles);
}

fn rate_fits(cycles: u32, baud: u32, bits: u32) bool {
    const nominal = @as(u64, timed_length) * hal.clocks.main_hz * bits / baud;
    // The driver's own time comes on top, once.
    return cycles > nominal - nominal / 50 and cycles < nominal + nominal / 50 + 2_000;
}

fn drop_received(comptime Which: type) void {
    // A byte can still be on its way to the handler.
    hal.time.sleep_us(200);
    while (Which.read(&buffer, 0)) |_| {} else |_| {}
}

fn loops_seven_bits() bool {
    for (0..128) |i| pattern[i] = @intCast(i);
    return loops(Parity, 128);
}

/// Nobody takes the bytes while interrupts are masked. The buffer has two, and the shift register one more.
fn keeps_the_buffer() bool {
    const window = self_test.quiet();
    defer window.end();
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!ok(Plain.write(pattern[0..10], null)) or !ok(Plain.flush(null))) return false;
    }
    hal.time.sleep_us(200);
    record.late_bytes = @truncate(Plain.read(&buffer, 0) catch 0);
    if (record.late_bytes < 2 or record.late_bytes > 3) return false;
    // The data sheet does not say which byte this is.
    if (record.late_bytes == 3) record.late_third = @truncate(std.mem.indexOfScalar(u8, pattern[0..10], buffer[2]) orelse none);
    return std.mem.eql(u8, pattern[0..2], buffer[0..2]) and
        error_bits(Plain.take_errors()) == only_overrun and loops(Plain, 20);
}

fn keeps_what_fits() bool {
    const window = self_test.quiet();
    defer window.end();
    if (!ok(Fast.write(pattern[0..100], null)) or !ok(Fast.flush(null))) return false;
    hal.time.sleep_us(200);
    record.ring_bytes = @truncate(Fast.read(&buffer, 0) catch 0);
    return record.ring_bytes == fast_receive_size and std.mem.eql(u8, pattern[0..fast_receive_size], buffer[0..fast_receive_size]) and
        error_bits(Fast.take_errors()) == only_overrun and loops(Fast, 20);
}

/// More than the ring, so that a write has to wait for the DMA without its interrupt.
fn works_masked() bool {
    const window = self_test.quiet();
    defer window.end();
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        var sent: usize = 0;
        while (sent < 600) sent += Fast.write(pattern[sent..600], null) catch |err| return ok(@as(uart.Error!void, err));
        if (!ok(Fast.flush(null))) return false;
    }
    drop_received(Fast);
    return error_bits(Fast.take_errors()) == only_overrun and loops(Fast, 20);
}

fn streams() bool {
    const window = self_test.quiet();
    defer window.end();
    var adapter: hal.drivers.UART_StreamDevice(Plain) = .init(.{ .read = .from_ms(2) });
    const device = adapter.stream_device();
    const start = hal.time.get_ticks();
    record.empty_read = code_of(device.read(buffer[0..1]));
    record.empty_read_cycles = @truncate(hal.time.get_ticks() - start);
    const written = device.writev(&.{ "stream ", "device" }) catch return false;
    var received: usize = 0;
    while (received < written) received += device.read(buffer[received..written]) catch return false;
    return record.empty_read == @backingInt(Code.Timeout) and
        record.empty_read_cycles >= hal.clocks.main_hz / 500 and record.empty_read_cycles < hal.clocks.main_hz / 100 and
        std.mem.eql(u8, "stream device", buffer[0..received]) and clean(Plain);
}

fn logs() bool {
    Plain.log(.info, .default, "{d} and {s}", .{ 42, "text" });
    const expected = "info: 42 and text\r\n";
    var received: usize = 0;
    while (received < expected.len) received += Plain.read(buffer[received..expected.len], null) catch |err| return ok(@as(uart.Error!void, err));
    return std.mem.eql(u8, expected, buffer[0..received]) and clean(Plain);
}

fn keeps_the_sercom() bool {
    record.second_init = code_of(PadBus.init());
    return record.second_init == @backingInt(Code.Busy) and board.i2c_sda.read() == 1 and loops(Parity, 20);
}

/// Ends the port in the middle of a transfer.
fn restarts() bool {
    if (!ok(Plain.write(pattern[0..50], null))) return false;
    hal.time.sleep_ms(1);
    Plain.deinit();
    const idle = board.uart_tx.read() == 1;
    record.write_after_deinit = code_of(Plain.write("a", null));
    if (!ok(Plain.init())) return false;
    return idle and record.write_after_deinit == @backingInt(Code.NotConnected) and loops(Plain, 200);
}
