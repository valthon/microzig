//! Sends frames with the infrared LED, watches its pin with the CPU, and listens for the light that comes back.
//! See README.md for the checks and the record. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const hal = microzig.hal;
const board = microzig.board;
const nec = microzig.drivers.ir.nec;
const peripherals = microzig.chip.peripherals;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{
        .HardFault = self_test.hard_fault,
        .DMAC = .{ .c = hal.dmac.interrupt },
        .TC3 = .{ .c = Receiver.interrupt },
        .USB = self_test.usb_interrupt,
    },
};
comptime {
    _ = microzig.export_startup();
}

const Transmitter = hal.infrared.Transmitter(.{ .pin = board.ir_tx });
const Receiver = hal.infrared.Receiver(.{ .pin = board.ir_rx });

const Check = enum(u4) {
    phases,
    envelope,
    carrier,
    stop,
    bus_error,
    proximity,
    receive,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    phases,
    envelope,
    carrier,
    stop,
    bus_error,
    proximity,
    receive,
    record,
    blink,
};

fn enter(step: Step) void {
    self_test.enter(step);
}

const magic = 0x31325249; // "IR21"
/// Above the 77 ms of the longest frame.
const frame_timeout_us = 150_000;
const unit_cycles = hal.clocks.main_hz / 1_000_000 * nec.unit_ns / 1_000;
const cycles_per_us = hal.clocks.main_hz / 1_000_000;
const frames = [_]nec.Frame{
    .{ .address = 0x00, .command = 0x00 },
    .{ .address = 0x04, .command = 0x1a },
    .{ .address = 0xbeef, .command = 0x80 },
    .{ .address = 0xffff, .command = 0x55 },
};

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 2,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// Units with carrier at the pin when there should be none, or without it, in the middle of the unit.
    wrong_units: u32 = not_run,
    /// CPU cycles of a frame, and those that it should last.
    frame_cycles: u32 = 0,
    expected_cycles: u32 = 0,
    /// Periods of the carrier at the pin, the CPU cycles that they took, and the share of the time, in
    /// thousandths, for which the pin was high.
    carrier_periods: u32 = 0,
    carrier_cycles: u32 = 0,
    high_share: u32 = 0,
    /// A bit for each `Check` after which the LED was not dark.
    still_lit: u32 = 0,
    /// `Code` of the waits after a transfer from an address without memory.
    bus_error: [2]u32 = @splat(not_run),
    /// CPU cycles from the start of the light for the proximity sensor to its end.
    lit_cycles: u32 = 0,
    /// Counts of the proximity sensor without the carrier, and with it.
    proximity: [2]u32 = @splat(not_run),
    /// Frames that came back as sent, and others.
    received: u32 = 0,
    wrong: u32 = 0,
    /// The first of the others: the command in the low byte, the address above it.
    wrong_frame: u32 = 0,
    dropped: u32 = 0,
    overruns: u32 = 0,
    first_error: u32 = 0,
    reserved: [24]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

const not_run = 0xffff_ffff;
const Code = enum(u32) { ok, Busy, NotReady, Timeout, TooLong, BusError, NoChannel, ChannelInUse, ChannelLocked };

fn code_of(result: anytype) Code {
    return if (result) |_| .ok else |err| switch (err) {
        inline else => |e| @field(Code, @errorName(e)),
    };
}

var record: Record = .{};

/// Records the first error, and returns whether there was none.
fn ok(result: anytype) bool {
    const code = code_of(result);
    if (record.first_error == 0) record.first_error = @backingInt(code);
    return code == .ok;
}

pub fn init() void {
    self_test.init(.{ .name = "infrared", .magic = magic, .console = .windows });
}

pub fn main() void {
    self_test.region.erase_row(self_test.row) catch {};
    inline for (.{
        .{ Step.phases, Check.phases, refuses_wrong_calls },
        .{ Step.envelope, Check.envelope, sends_the_envelope },
        .{ Step.carrier, Check.carrier, makes_the_carrier },
        .{ Step.stop, Check.stop, stops_in_a_mark },
        .{ Step.bus_error, Check.bus_error, reports_a_bus_error },
        .{ Step.proximity, Check.proximity, reads_the_proximity },
        .{ Step.receive, Check.receive, receives_what_it_sends },
    }) |test_case| {
        const step, const check, const run = test_case;
        enter(step);
        const passed = run();
        const dark = is_dark();
        if (!dark) record.still_lit |= @as(u32, 1) << @backingInt(check);
        self_test.mark(&record, check, passed and dark);
        Transmitter.stop();
    }
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

/// A little more than a period of the carrier.
const carrier_cycles = 1_400;

fn has_carrier() bool {
    const window = self_test.quiet();
    defer window.end();
    const start = self_test.cycle_counter();
    while (self_test.cycles_since(start) < carrier_cycles) {
        if (board.ir_tx.read() != 0) return true;
    }
    return false;
}

/// For three units, in which a frame that goes on would light it.
fn is_dark() bool {
    const window = self_test.quiet();
    defer window.end();
    const start = self_test.cycle_counter();
    while (self_test.cycles_since(start) < 3 * unit_cycles) {
        if (board.ir_tx.read() != 0) return false;
    }
    return true;
}

/// Waits for the first mark, and returns the time of its start.
fn wait_for_carrier() ?u32 {
    const start = self_test.cycle_counter();
    while (board.ir_tx.read() == 0) {
        if (self_test.cycles_since(start) > 3 * unit_cycles) return null;
    }
    return self_test.cycle_counter();
}

fn send(frame: nec.Frame) bool {
    var units: [nec.max_units]bool = undefined;
    return ok(Transmitter.send(units[0..nec.encode(frame, &units)]));
}

fn refuses_wrong_calls() bool {
    const too_long: [nec.max_units + 1]bool = @splat(false);
    var passed = code_of(Transmitter.send(&.{})) == .NotReady and code_of(Transmitter.wait(0)) == .NotReady;
    // The second call finds the transmitter on.
    if (!ok(Transmitter.init()) or !ok(Transmitter.init())) return false;
    passed = passed and code_of(Transmitter.send(&too_long)) == .TooLong;
    if (!send(frames[0])) return false;
    passed = passed and code_of(Transmitter.send(&.{})) == .Busy and code_of(Transmitter.init()) == .Busy and
        code_of(Transmitter.deinit()) == .Busy and code_of(Transmitter.wait(1_000)) == .Timeout;
    if (!ok(Transmitter.wait(frame_timeout_us)) or !ok(Transmitter.deinit())) return false;
    passed = passed and code_of(Transmitter.wait(0)) == .NotReady;
    return ok(Transmitter.init()) and passed;
}

/// With interrupts masked, so only the hardware makes the frame.
fn sends_the_envelope() bool {
    var units: [nec.max_units]bool = undefined;
    const used = nec.encode(frames[3], &units);
    record.expected_cycles = used * unit_cycles;
    record.wrong_units = 0;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (!ok(Transmitter.send(units[0..used]))) return false;
    const start = wait_for_carrier() orelse return false;
    for (units[0..used], 0..) |lit, i| {
        while (self_test.cycles_since(start) < i * unit_cycles + unit_cycles / 2) {}
        if (has_carrier() != lit) record.wrong_units += 1;
    }
    var last = self_test.cycles_since(start);
    while (self_test.cycles_since(start) - last < carrier_cycles) {
        if (board.ir_tx.read() != 0) last = self_test.cycles_since(start);
        if (last > (used + 2) * unit_cycles) return false;
    }
    record.frame_cycles = last;
    if (!ok(Transmitter.wait(frame_timeout_us))) return false;
    // A mark begins and ends with a period of the carrier, and the last pulse ends within its period. That makes two
    // periods.
    const difference = @max(record.frame_cycles, record.expected_cycles) - @min(record.frame_cycles, record.expected_cycles);
    return record.wrong_units == 0 and difference <= 2_600;
}

/// Samples the pin during a header.
fn makes_the_carrier() bool {
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!send(frames[0])) return false;
        const start = wait_for_carrier() orelse return false;
        // Every turn takes the same time, or the samples would favor a level.
        var samples: u32 = 0;
        var high: u32 = 0;
        while (self_test.cycles_since(start) < 4_000 * cycles_per_us) : (samples += 1) high += board.ir_tx.read();
        record.high_share = high * 1_000 / samples;

        var periods: u32 = 0;
        var first: u32 = 0;
        var last: u32 = 0;
        var before: u1 = 1;
        // Less than the 9 ms of the header.
        while (self_test.cycles_since(start) < 8_000 * cycles_per_us) {
            const level = board.ir_tx.read();
            defer before = level;
            if (level <= before) continue;
            last = self_test.cycles_since(start);
            if (first == 0) first = last else periods += 1;
        }
        if (periods == 0) return false;
        record.carrier_periods = periods;
        record.carrier_cycles = last - first;
    }
    if (!ok(Transmitter.wait(frame_timeout_us))) return false;
    const rate = @as(u64, record.carrier_periods) * hal.clocks.main_hz / record.carrier_cycles;
    return rate > 37_500 and rate < 38_500 and record.high_share > 250 and record.high_share < 420;
}

fn stops_in_a_mark() bool {
    const window = self_test.quiet();
    defer window.end();
    if (!send(frames[1])) return false;
    _ = wait_for_carrier() orelse return false;
    hal.time.sleep_us(2_000);
    const was_lit = has_carrier();
    Transmitter.stop();
    if (!was_lit or !is_dark() or !ok(Transmitter.wait(0))) return false;
    // The next frame is whole.
    if (!send(frames[1])) return false;
    _ = wait_for_carrier() orelse return false;
    return ok(Transmitter.wait(frame_timeout_us));
}

/// DS Figure 9-1. No bus client answers here.
const reserved_address = 0x5000_0000;
/// DS 20.10.
const Descriptor = extern struct { control: u16, count: u16, source: u32, destination: u32, next: u32 };

fn reports_a_bus_error() bool {
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!send(frames[1])) return false;
        // The descriptor, and the DMAC's own copy of it, which can be there before the first beat.
        for ([_]u32{ peripherals.DMAC.BASEADDR.raw, peripherals.DMAC.WRBADDR.raw }) |section| {
            const descriptors: [*]volatile Descriptor = @ptrFromInt(section);
            for (descriptors[0..12]) |*descriptor| {
                if (descriptor.destination == @intFromPtr(&peripherals.TCC0.CCB[1])) descriptor.source = reserved_address;
            }
        }
    }
    for (&record.bus_error) |*code| code.* = @backingInt(code_of(Transmitter.wait(frame_timeout_us)));
    // It is reported once.
    if (record.bus_error[0] != @backingInt(Code.BusError) or record.bus_error[1] != 0 or !is_dark()) return false;
    return send(frames[1]) and ok(Transmitter.wait(frame_timeout_us));
}

/// The sensor answers to pulsed light, and the LED is near enough for it without an object.
fn reads_the_proximity() bool {
    const window = self_test.quiet();
    defer window.end();
    if (!ok(hal.adc.init())) return false;
    record.proximity[0] = read_proximity();
    const start = self_test.cycle_counter();
    if (!ok(Transmitter.send(&@as([4]bool, @splat(true)))) or wait_for_carrier() == null) return false;
    hal.time.sleep_ms(1);
    record.proximity[1] = read_proximity();
    if (!ok(Transmitter.wait(3_000))) return false;
    record.lit_cycles = self_test.cycles_since(start);
    if (!ok(hal.adc.deinit()) or record.proximity[1] == not_run) return false;
    return record.proximity[1] > record.proximity[0] + 10 and record.lit_cycles < 4_000 * cycles_per_us;
}

fn read_proximity() u32 {
    const result = hal.adc.read(.from_pin(board.ir_proximity));
    return if (ok(result)) (result catch unreachable).count else not_run;
}

fn receives_what_it_sends() bool {
    // The line belongs to someone else.
    if (!ok(hal.eic.attach_event(board.ir_rx, .low))) return false;
    const conflict = code_of(Receiver.init());
    hal.eic.detach(board.ir_rx);
    if (conflict != .Busy or !ok(Receiver.init()) or !ok(Receiver.init())) return false;
    for (frames) |frame| {
        if (!send(frame) or !ok(Transmitter.wait(frame_timeout_us))) return false;
        // Frames start at least 108 ms apart, and a receiver module stretches marks.
        hal.time.sleep_ms(60);
        const received = Receiver.poll() orelse continue;
        if (std.meta.eql(received, frame)) {
            record.received += 1;
            continue;
        }
        if (record.wrong == 0) record.wrong_frame = @as(u32, received.address) << 8 | received.command;
        record.wrong += 1;
    }
    const status = Receiver.status();
    record.dropped = status.dropped;
    record.overruns = status.overruns;
    Receiver.deinit();
    // The light need not come back, but a frame that does is whole.
    return record.wrong == 0 and record.overruns == 0 and Receiver.poll() == null;
}
