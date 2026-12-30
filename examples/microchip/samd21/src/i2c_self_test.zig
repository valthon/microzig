//! Talks to the accelerometer of the Circuit Playground Express and breaks the bus in several ways.
//! See README.md for the checks and the record. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const hal = microzig.hal;
const board = microzig.board;
const i2c = hal.i2c;
const systick = microzig.cpu.peripherals.systick;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{
        .HardFault = self_test.hard_fault,
        .SERCOM1 = .{ .c = Bus.interrupt },
        .USB = self_test.usb_interrupt,
    },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u4) {
    identity,
    missing_device,
    lengths,
    chunks,
    ownership,
    rate,
    second_bus,
    masked,
    clock_timeout,
    stuck_bus,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    identity,
    missing_device,
    lengths,
    chunks,
    ownership,
    rate,
    handler,
    second_bus,
    masked,
    clock_timeout,
    stuck_bus,
    record,
    blink,
};

fn enter(step: Step) void {
    self_test.enter(step);
}

const bus_config: i2c.Config = .{
    .sercom = 1,
    .sda = board.accelerometer_sda,
    .scl = board.accelerometer_scl,
    .rate_hz = 400_000,
};
const Bus = i2c.Bus(bus_config);
/// The same pins and SERCOM without an interrupt handler.
const SlowBus = i2c.Bus(slow: {
    var config = bus_config;
    config.rate_hz = 100_000;
    break :slow config;
});

// LIS3DH, from its data sheet.
const accelerometer: i2c.Address = @fromBackingInt(0x19);
const who_am_i = 0x0f;
const identity = 0x33;
/// CTRL_REG0, the first of eight configuration registers in a row.
const first_configuration = 0x1e;
/// Without this bit every byte of a read comes from the same register.
const next_register = 0x80;

/// Nothing on the board has this address.
const missing: i2c.Address = @fromBackingInt(0x2a);

const read_lengths = [_]usize{ 1, 2, 255, 256, 600 };
/// As long as the accelerometer's full FIFO.
const long_length = 192;

const magic = 0x31324349; // "IC21"

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    identity: u32 = 0,
    /// A bit for each entry of `read_lengths`.
    length_failures: u32 = 0,
    /// Eight registers, read one by one and then with one read into two buffers.
    single_reads: [2]u32 = @splat(0),
    chunked_read: [2]u32 = @splat(0),
    /// CPU cycles of a read of `long_length` bytes.
    long_cycles: u32 = 0,
    slow_cycles: u32 = 0,
    /// CPU cycles that the handler took from the foreground during such a read, the longest single run,
    /// and how many there were.
    handler_cycles: u32 = 0,
    handler_longest: u32 = 0,
    handler_runs: u32 = 0,
    /// `Code` of each result.
    missing_write: u32 = @backingInt(Code.not_run),
    missing_read: u32 = @backingInt(Code.not_run),
    second_start: u32 = @backingInt(Code.not_run),
    timeout_result: u32 = @backingInt(Code.not_run),
    /// CPU cycles from the end of the masked time to the result.
    timeout_cycles: u32 = 0,
    /// Bit 0 is SDA and bit 1 is SCL: after the read was abandoned, and after `init`.
    stuck_lines: u32 = 0,
    freed_lines: u32 = 0,
    stuck_init: u32 = @backingInt(Code.not_run),
    stuck_init_cycles: u32 = 0,
    first_error: u32 = 0,
    reserved: [21]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

const Code = enum(u32) {
    ok,
    DeviceNotPresent,
    NoAcknowledge,
    ArbitrationLost,
    BusError,
    Timeout,
    BusStuck,
    Busy,
    NoData,
    NoPullUp,
    clock,
    not_run = 0xff,
};

fn code_of(result: anytype) u32 {
    return @backingInt(if (result) |_| Code.ok else |err| switch (err) {
        inline else => |e| if (@hasField(Code, @errorName(e))) @field(Code, @errorName(e)) else Code.clock,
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

pub fn init() void {
    self_test.init(.{ .name = "i2c", .magic = magic, .console = .windows });
}

pub fn main() void {
    enter(.identity);
    self_test.region.erase_row(self_test.row) catch {};
    run();
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

fn run() void {
    if (!ok(Bus.init())) return mark(.identity, false);
    var device: hal.drivers.I2C_Device(Bus) = .init(null);
    var id: [1]u8 = undefined;
    if (ok(Bus.write_then_read(accelerometer, &.{who_am_i}, &id, null))) record.identity = id[0];
    const through_interface = if (device.i2c_device().write_then_read(accelerometer, &.{who_am_i}, &id)) |_| id[0] == identity else |_| false;
    mark(.identity, record.identity == identity and through_interface);

    enter(.missing_device);
    mark(.missing_device, refuses_missing_device());
    for (read_lengths, 0..) |length, i| {
        enter(.lengths);
        if (!reads(Bus, length)) record.length_failures |= @as(u32, 1) << @intCast(i);
    }
    mark(.lengths, record.length_failures == 0);
    enter(.chunks);
    mark(.chunks, reads_into_two_buffers());
    enter(.ownership);
    mark(.ownership, keeps_the_bus());

    enter(.rate);
    record.long_cycles = measure_read(Bus);
    mark(.rate, rate_fits(Bus, 400_000, record.long_cycles));
    enter(.handler);
    measure_handler();
    enter(.second_bus);
    mark(.second_bus, shares_the_sercom());
    enter(.masked);
    mark(.masked, masked: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        break :masked reads(Bus, 40);
    });
    enter(.clock_timeout);
    mark(.clock_timeout, times_out());
    enter(.stuck_bus);
    mark(.stuck_bus, frees_a_stuck_bus());
}

var buffer: [601]u8 = undefined;

/// The identity again and again.
fn reads(comptime Which: type, length: usize) bool {
    @memset(&buffer, 0xa5);
    if (!ok(Which.write_then_read(accelerometer, &.{who_am_i}, buffer[0..length], null))) return false;
    return std.mem.allEqual(u8, buffer[0..length], identity) and buffer[length] == 0xa5;
}

fn refuses_missing_device() bool {
    var byte: [1]u8 = undefined;
    record.missing_write = code_of(Bus.write(missing, "a", null));
    // `start` works only on an idle bus.
    if (!starts_read(1)) return false;
    record.missing_read = code_of(Bus.read(missing, &byte, null));
    if (!starts_read(2)) return false;
    const expected = @backingInt(Code.DeviceNotPresent);
    return record.missing_write == expected and record.missing_read == expected;
}

fn starts_read(length: usize) bool {
    if (!start_read(length, null)) return false;
    return ok(finish_read()) and std.mem.allEqual(u8, buffer[0..length], identity);
}

// They belong to the bus while a transaction runs.
var chunks: [1][]u8 = undefined;
const chunk_of_address: []const []const u8 = &.{&.{who_am_i}};

fn start_read(length: usize, timeout_us: ?u32) bool {
    chunks = .{buffer[0..length]};
    @memset(chunks[0], 0xa5);
    return ok(Bus.start(accelerometer, chunk_of_address, &chunks, timeout_us));
}

/// `poll` ends every transaction at its time-out.
fn finish_read() i2c.Error!void {
    while (true) if (Bus.poll()) |outcome| return outcome;
}

fn reads_into_two_buffers() bool {
    const single: *[8]u8 = @ptrCast(&record.single_reads);
    const chunked: *[8]u8 = @ptrCast(&record.chunked_read);
    for (single, first_configuration..) |*byte, register| {
        if (!ok(Bus.write_then_read(accelerometer, &.{@intCast(register)}, byte[0..1], null))) return false;
    }
    if (!ok(Bus.writev_then_readv(
        accelerometer,
        &.{&.{first_configuration | next_register}},
        &.{ chunked[0..3], chunked[3..] },
        null,
    ))) return false;
    // Equal bytes would hide a wrong order.
    return !std.mem.allEqual(u8, single, single[0]) and std.mem.eql(u8, single, chunked);
}

fn keeps_the_bus() bool {
    const window = self_test.quiet();
    defer window.end();
    if (!start_read(long_length, null)) return false;
    record.second_start = code_of(Bus.start(accelerometer, chunk_of_address, null, null));
    const undisturbed = ok(finish_read()) and std.mem.allEqual(u8, buffer[0..long_length], identity);
    if (!start_read(long_length, null)) return false;
    hal.time.sleep_us(500);
    Bus.cancel();
    return undisturbed and record.second_start == @backingInt(Code.Busy) and Bus.poll() == null and reads(Bus, 3);
}

/// 0 if the read fails.
fn measure_read(comptime Which: type) u32 {
    const window = self_test.quiet();
    defer window.end();
    const start = hal.time.get_ticks();
    if (!ok(Which.write_then_read(accelerometer, &.{who_am_i}, buffer[0..long_length], null))) return 0;
    return @truncate(hal.time.get_ticks() - start);
}

/// The two addresses and the register number come before the data.
const long_bytes = long_length + 3;
/// The handler holds the clock for each byte. This is a choice above the instruction count.
const hold_cycles_max = 600;

fn rate_fits(comptime Which: type, rate_hz: u32, cycles: u32) bool {
    // `slowest_hz` is for the longest rise time.
    const fastest = 9 * long_bytes * (hal.clocks.main_hz / rate_hz);
    const slowest = 9 * long_bytes * (hal.clocks.main_hz / Which.slowest_hz);
    return cycles >= fastest and cycles <= slowest + long_bytes * hold_cycles_max;
}

/// Watches the CPU's own time during a read. A gap between two looks is a run of the handler, with its
/// entry and exit.
fn measure_handler() void {
    const window = self_test.quiet();
    defer window.end();
    // Without a transfer the longest interval is the loop itself.
    const loop = watch(1_000, std.math.maxInt(u32)).longest;
    if (!start_read(long_length, null)) return;
    // Longer than the read.
    const seen = watch(hal.clocks.main_hz / 100, 2 * loop);
    if (!ok(finish_read())) return;
    record.handler_cycles = seen.total - seen.count * loop;
    record.handler_longest = seen.longest - loop;
    record.handler_runs = seen.count;
}

const Gaps = struct { count: u32 = 0, total: u32 = 0, longest: u32 = 0 };

/// `count` and `total` are for the intervals above `limit`.
fn watch(cycles: u32, limit: u32) Gaps {
    var gaps: Gaps = .{};
    var elapsed: u32 = 0;
    var last = systick.VAL.read().CURRENT;
    while (elapsed < cycles) {
        const now = systick.VAL.read().CURRENT;
        // The counter counts down and starts again after 262 ms.
        const interval = if (now <= last) last - now else 0;
        last = now;
        elapsed += interval;
        gaps.longest = @max(gaps.longest, interval);
        if (interval <= limit) continue;
        gaps.count += 1;
        gaps.total += interval;
    }
    return gaps;
}

fn shares_the_sercom() bool {
    if (!ok(SlowBus.init())) return false;
    // The other bus has its settings and pins back at its next transaction.
    if (!reads(Bus, 3)) return false;
    record.slow_cycles = measure_read(SlowBus);
    const slow_works = reads(SlowBus, 3);
    SlowBus.deinit();
    return slow_works and rate_fits(SlowBus, 100_000, record.slow_cycles) and reads(Bus, 3);
}

/// The hardware ends the transaction when the clock was held for too long, here by the masked handler.
fn times_out() bool {
    const window = self_test.quiet();
    defer window.end();
    // The time-out of the call is far away.
    if (!start_read(long_length, 1_000_000)) return false;
    hal.time.sleep_us(500);
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        hal.time.sleep_ms(60);
    }
    const start = hal.time.get_ticks();
    record.timeout_result = code_of(finish_read());
    record.timeout_cycles = @truncate(hal.time.get_ticks() - start);
    return record.timeout_result == @backingInt(Code.Timeout) and
        record.timeout_cycles < hal.clocks.main_hz / 1_000 and reads(Bus, 3);
}

/// Reads the identity by GPIO, but stops while the accelerometer drives a 0. That is what a reset in the
/// middle of a read leaves behind.
fn frees_a_stuck_bus() bool {
    const window = self_test.quiet();
    defer window.end();
    Bus.deinit();
    const present = Wire.start_read();
    // Its first two bits are 0. The second one is on the line.
    Wire.clock();
    Wire.set(Wire.scl, true);
    record.stuck_lines = Wire.levels();
    const start = hal.time.get_ticks();
    const result = Bus.init();
    record.stuck_init_cycles = @truncate(hal.time.get_ticks() - start);
    record.stuck_init = code_of(result);
    record.freed_lines = Wire.levels();
    if (record.stuck_init != 0) return false;
    return present and record.stuck_lines == 0b10 and record.freed_lines == 0b11 and reads(Bus, 3);
}

/// The bus by GPIO. `deinit` leaves both pins as inputs with a low latch.
const Wire = struct {
    const sda = board.accelerometer_sda;
    const scl = board.accelerometer_scl;

    fn delay() void {
        hal.time.sleep_us(5);
    }

    fn set(pin: hal.gpio.Pin, high: bool) void {
        pin.set_direction(if (high) .in else .out);
        delay();
    }

    fn levels() u32 {
        return @as(u32, sda.read()) | @as(u32, scl.read()) << 1;
    }

    fn clock() void {
        set(scl, true);
        set(scl, false);
    }

    /// Returns whether the byte was acknowledged.
    fn send(byte: u8) bool {
        for (0..8) |i| {
            set(sda, byte << @intCast(i) & 0x80 != 0);
            clock();
        }
        set(sda, true);
        set(scl, true);
        const acknowledged = sda.read() == 0;
        set(scl, false);
        return acknowledged;
    }

    /// Ends with the clock low and the first bit on the data line.
    fn start_read() bool {
        const address = @as(u8, @backingInt(accelerometer)) << 1;
        set(sda, false);
        set(scl, false);
        const written = send(address) and send(who_am_i);
        set(scl, true);
        set(sda, false);
        set(scl, false);
        return written and send(address | 1);
    }
};
