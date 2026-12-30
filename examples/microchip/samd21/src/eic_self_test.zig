//! Makes edges with the accelerometer's interrupt pin and with the pull resistors of pad A4, and measures a
//! level through the event system. See README.md for the checks and the record. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const hal = microzig.hal;
const board = microzig.board;
const eic = hal.eic;
const peripherals = microzig.chip.peripherals;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{
        .HardFault = self_test.hard_fault,
        .EIC = .{ .c = eic.interrupt },
        .SERCOM1 = .{ .c = Bus.interrupt },
        .USB = self_test.usb_interrupt,
    },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u4) {
    claim,
    accelerometer,
    pulls,
    quiet_attach,
    masked,
    detached,
    during_callback,
    event,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    claim,
    accelerometer,
    pulls,
    quiet_attach,
    masked,
    detached,
    during_callback,
    event,
    record,
    blink,
};

fn enter(step: Step) void {
    self_test.enter(step);
}

const Bus = hal.i2c.Bus(.{
    .sercom = 1,
    .sda = board.accelerometer_sda,
    .scl = board.accelerometer_scl,
    .rate_hz = 400_000,
});
// LIS3DH, from its data sheet.
const accelerometer: hal.i2c.Address = @fromBackingInt(0x19);
/// Zero for no interrupt on the pin INT1.
const ctrl_reg3 = 0x22;
/// Bit 1 inverts the pin.
const ctrl_reg6 = 0x25;
const polarity = 1 << 1;

const magic = 0x31324945; // "EI21"
const edges = std.enums.values(eic.Edge);
/// Of a pin, in each direction.
const edge_pairs = 4;
/// Nominal, in microseconds.
const mark_us = 400;
const period_us = 1_000;

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// `Code` of an `attach` of A5 while A0 holds the line.
    conflict: u32 = @backingInt(Code.not_run),
    /// Calls for rising, falling and both.
    accelerometer_calls: [edges.len]u32 = @splat(0),
    pull_calls: [edges.len]u32 = @splat(0),
    /// What A4 reads while the EIC has it: a bit for each edge that the pull made, the first in bit 0.
    pull_levels: u32 = 0,
    /// Calls that `attach` made, without an edge.
    attach_calls: u32 = 0,
    calls_while_masked: u32 = 0,
    calls_after_mask: u32 = 0,
    calls_after_detach: u32 = 0,
    calls_with_nested_edge: u32 = 0,
    /// In CPU cycles: of the low level and from one to the next. As the CPU made them, and as the timer saw
    /// them.
    made: [2]u32 = @splat(0),
    measured: [2]u32 = @splat(0),
    /// `INTFLAG` of the timer after the last capture.
    capture_flags: u32 = 0,
    first_error: u32 = 0,
    reserved: [23]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

const Code = enum(u32) { ok, Busy, Timeout, ChannelInUse, ChannelLocked, UnsupportedPull, bus, not_run = 0xff };

fn code_of(result: anytype) u32 {
    return @backingInt(if (result) |_| Code.ok else |err| switch (err) {
        inline else => |e| if (@hasField(Code, @errorName(e))) @field(Code, @errorName(e)) else Code.bus,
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
    self_test.init(.{ .name = "eic", .magic = magic, .console = .windows });
}

pub fn main() void {
    enter(.claim);
    self_test.region.erase_row(self_test.row) catch {};
    mark(.claim, refuses_second_pin());
    enter(.accelerometer);
    mark(.accelerometer, counts_accelerometer_edges());
    enter(.pulls);
    mark(.pulls, counts_pull_edges());
    enter(.quiet_attach);
    mark(.quiet_attach, attaches_quietly());
    enter(.masked);
    mark(.masked, merges_masked_edges());
    enter(.detached);
    mark(.detached, detaches_with_a_pending_edge());
    enter(.during_callback);
    mark(.during_callback, sees_an_edge_during_a_callback());
    enter(.event);
    mark(.event, measures_a_level());
    pull(.none);
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

var calls: u32 = 0;

fn call_count() u32 {
    return @as(*volatile u32, &calls).*;
}

fn count_call(_: ?*anyopaque) void {
    calls += 1;
}

const counter: eic.Callback = .init(&count_call, null);

fn refuses_second_pin() bool {
    const holder = board.a0;
    const other = board.a5;
    comptime std.debug.assert(eic.line_of(holder) == eic.line_of(other));
    if (!ok(holder.set_pull(.down)) or !ok(other.set_pull(.down))) return false;
    if (!ok(eic.attach(holder, .rising, counter))) return false;
    record.conflict = code_of(eic.attach(other, .rising, counter));
    // Only the pin that has the line gives it back.
    eic.detach(other);
    const again = code_of(eic.attach(holder, .rising, counter));
    eic.detach(holder);
    const free = ok(eic.attach(other, .rising, counter));
    eic.detach(other);
    if (!ok(holder.set_pull(.none)) or !ok(other.set_pull(.none))) return false;
    const busy = @backingInt(Code.Busy);
    return record.conflict == busy and again == busy and free;
}

fn counts_accelerometer_edges() bool {
    if (!ok(Bus.init())) return false;
    if (!ok(Bus.write(accelerometer, &.{ ctrl_reg3, 0 }, null)) or !invert_interrupt_pin(false)) return false;
    var passed = true;
    inline for (edges, &record.accelerometer_calls) |edge, *result| {
        calls = 0;
        if (!ok(eic.attach(board.accelerometer_interrupt, edge, counter))) return false;
        for (0..edge_pairs) |_| {
            if (!invert_interrupt_pin(true) or !invert_interrupt_pin(false)) passed = false;
        }
        eic.detach(board.accelerometer_interrupt);
        result.* = call_count();
        if (result.* != expected_calls(edge)) passed = false;
    }
    return passed;
}

fn invert_interrupt_pin(inverted: bool) bool {
    const written = ok(Bus.write(accelerometer, &.{ ctrl_reg6, if (inverted) polarity else 0 }, null));
    settle();
    return written;
}

fn expected_calls(edge: eic.Edge) u32 {
    return if (edge == .both) 2 * edge_pairs else edge_pairs;
}

/// Nothing on the board drives A4.
fn pull(direction: hal.gpio.Pin.Pull) void {
    pull_now(direction);
    settle();
}

/// Far above the time constant of a pull resistor and an open pad, and the time to enter the handler.
fn settle() void {
    hal.time.sleep_us(20);
}

fn counts_pull_edges() bool {
    var passed = true;
    pull(.down);
    inline for (edges, &record.pull_calls) |edge, *result| {
        calls = 0;
        if (!ok(eic.attach(board.a4, edge, counter))) return false;
        for (0..edge_pairs) |i| {
            for ([_]hal.gpio.Pin.Pull{ .up, .down }, 0..) |direction, j| {
                pull(direction);
                if (board.a4.read() != 0) record.pull_levels |= @as(u32, 1) << @intCast(2 * i + j);
            }
        }
        eic.detach(board.a4);
        result.* = call_count();
        if (result.* != expected_calls(edge)) passed = false;
    }
    return passed and record.pull_levels == 0b01010101;
}

fn attaches_quietly() bool {
    calls = 0;
    for ([_]hal.gpio.Pin.Pull{ .up, .down }) |level| {
        pull(level);
        inline for (edges) |edge| {
            if (!ok(eic.attach(board.a4, edge, counter))) return false;
            settle();
            eic.detach(board.a4);
        }
    }
    record.attach_calls = call_count();
    return record.attach_calls == 0;
}

fn merges_masked_edges() bool {
    pull(.down);
    calls = 0;
    if (!ok(eic.attach(board.a4, .both, counter))) return false;
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        pull(.up);
        pull(.down);
        record.calls_while_masked = call_count();
    }
    settle();
    record.calls_after_mask = call_count();
    eic.detach(board.a4);
    return record.calls_while_masked == 0 and record.calls_after_mask == 1;
}

fn detaches_with_a_pending_edge() bool {
    pull(.down);
    calls = 0;
    if (!ok(eic.attach(board.a4, .both, counter))) return false;
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        pull(.up);
        eic.detach(board.a4);
    }
    pull(.down);
    pull(.up);
    // The next user of the line does not get the old edges.
    if (!ok(eic.attach(board.a4, .both, counter))) return false;
    settle();
    eic.detach(board.a4);
    record.calls_after_detach = call_count();
    return record.calls_after_detach == 0;
}

fn sees_an_edge_during_a_callback() bool {
    pull(.down);
    calls = 0;
    if (!ok(eic.attach(board.a4, .both, .init(&count_and_make_edge, null)))) return false;
    pull(.up);
    settle();
    eic.detach(board.a4);
    record.calls_with_nested_edge = call_count();
    return record.calls_with_nested_edge == 2;
}

fn count_and_make_edge(_: ?*anyopaque) void {
    calls += 1;
    if (calls == 1) pull(.down);
}

const timer = &peripherals.TC3.COUNT16;
const prescaler = 16;
/// Of `EXTINT0`, DS Table 24-3. The lines follow it.
const first_eic_generator = 0x0c;
/// `USER` number of TC3, DS Table 24-2. A channel number there is one higher than the channel's.
const timer_user = 0x12;

/// The path that a timer capture uses: the line's level, the event system, and TC3.
fn measures_a_level() bool {
    const window = self_test.quiet();
    defer window.end();
    pull(.up);
    if (!ok(eic.attach_event(board.a4, .low))) return false;
    defer eic.detach(board.a4);
    if (!start_capture()) return false;
    defer stop_capture();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // The first low level starts the counter, and the next one ends the period.
    const start = self_test.cycle_counter();
    pull_now(.down);
    wait_until(start, mark_us);
    record.made[0] = self_test.cycles_since(start);
    pull_now(.up);
    // This period began before the first low level.
    _ = timer.CC[1].raw;
    timer.INTFLAG.write(.{ .OVF = 1, .ERR = 1, .SYNCRDY = 0, .MC0 = 0, .MC1 = 1 });
    wait_until(start, period_us);
    record.made[1] = self_test.cycles_since(start);
    pull_now(.down);
    wait_until(start, period_us + 20);
    record.capture_flags = timer.INTFLAG.raw;
    record.measured = .{
        @as(u32, timer.CC[0].read().CC) * prescaler,
        @as(u32, timer.CC[1].read().CC) * prescaler,
    };
    const flags: @TypeOf(timer.INTFLAG.read()) = @bitCast(@as(u8, @truncate(record.capture_flags)));
    if (flags.MC0 == 0 or flags.MC1 == 0 or flags.ERR != 0 or flags.OVF != 0) return false;
    for (record.made, record.measured) |made, measured| {
        // A step of the prescaler at both ends, and the time from the read of the cycle counter to the change.
        if (@max(made, measured) - @min(made, measured) > 200) return false;
    }
    return true;
}

fn pull_now(direction: hal.gpio.Pin.Pull) void {
    _ = ok(board.a4.set_pull(direction));
}

fn wait_until(start: u32, us: u32) void {
    while (self_test.cycles_since(start) < us * (hal.clocks.main_hz / 1_000_000)) {}
}

fn start_capture() bool {
    hal.clocks.open_bus(.evsys);
    hal.clocks.open_bus(.tc3);
    if (!ok(hal.clocks.connect(.TCC2_TC3, .GCLK0))) return false;
    if (!reset_timer()) return false;
    timer.CTRLC.write(.{ .INVEN0 = 0, .INVEN1 = 0, .CPTEN0 = 1, .CPTEN1 = 1 });
    timer.EVCTRL.write(.{ .EVACT = .PWP, .TCINV = 0, .TCEI = 1, .OVFEO = 0, .MCEO0 = 0, .MCEO1 = 0 });
    if (!timer_is_ready()) return false;
    timer.CTRLA.write(.{
        .SWRST = 0,
        .ENABLE = 1,
        .MODE = .COUNT16,
        .WAVEGEN = .NFRQ,
        .PRESCALER = .DIV16,
        .RUNSTDBY = 0,
        .PRESCSYNC = .GCLK,
    });
    if (!timer_is_ready()) return false;
    // DS 24.6.2.3 wants the user first.
    peripherals.EVSYS.USER.write(.{ .USER = timer_user, .CHANNEL = @fromBackingInt(1) });
    peripherals.EVSYS.CHANNEL.write(.{
        .CHANNEL = 0,
        .SWEVT = 0,
        .EVGEN = first_eic_generator + @as(u7, eic.line_of(board.a4)),
        .PATH = .ASYNCHRONOUS,
        .EDGSEL = .NO_EVT_OUTPUT,
    });
    return true;
}

fn stop_capture() void {
    peripherals.EVSYS.USER.write(.{ .USER = timer_user, .CHANNEL = @fromBackingInt(0) });
    peripherals.EVSYS.CHANNEL.write(.{ .CHANNEL = 0, .SWEVT = 0, .EVGEN = 0, .PATH = .SYNCHRONOUS, .EDGSEL = .NO_EVT_OUTPUT });
    _ = reset_timer();
}

fn reset_timer() bool {
    // DS 30.6.2.2 wants it disabled first.
    timer.CTRLA.modify(.{ .ENABLE = 0 });
    if (!timer_is_ready()) return false;
    timer.CTRLA.write_raw(1); // SWRST
    return timer_is_ready();
}

fn timer_is_ready() bool {
    var timeout: hal.time.Timeout = .init(1_000);
    while (timer.STATUS.read().SYNCBUSY != 0) {
        if (timeout.expired()) return false;
    }
    return true;
}
