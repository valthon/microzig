//! What the self-tests of the sleep modes share: the sources that end a sleep, and how an end is judged.
//! "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const trigger_timer = @import("trigger_timer.zig");
const hal = microzig.hal;
const board = microzig.board;
const rtc = hal.rtc;

pub const Flag = std.atomic.Value(bool);

/// The most that the driver and the handlers of the RTC may take around the end of a sleep, with the slowest clocks.
pub const handlers_us = 3_000;

/// A check stops after as many bad rounds. With all of them the watchdog might end the test before its record.
pub const most_bad = 20;

/// An event at one moment after another around the entry into the sleep.
pub const Sweep = extern struct {
    rounds: u16 = 0,
    /// Rounds with a WFI. In the others the event was there before it.
    slept: u16 = 0,
    /// Rounds in which the call went on after the event.
    lost: u16 = 0,
    /// The first round with a WFI.
    first_slept: u16 = 0,
    /// CPU cycles from the event to the return, at most.
    delay: u32 = 0,

    pub fn judge(sweep: *Sweep, has_slept: bool, delay: u32, limit: u32) void {
        if (has_slept and sweep.slept == 0) sweep.first_slept = sweep.rounds;
        sweep.rounds += 1;
        sweep.slept += @intFromBool(has_slept);
        if (delay > limit) sweep.lost += 1 else sweep.delay = @max(sweep.delay, delay);
    }

    pub fn is_hopeless(sweep: Sweep) bool {
        return sweep.lost >= most_bad;
    }

    /// Whether events came on both sides of the entry, and none was lost.
    pub fn passes(sweep: Sweep) bool {
        return sweep.lost == 0 and sweep.slept != 0 and sweep.slept < sweep.rounds;
    }
};

pub const Error = hal.power.Error || rtc.InitError || hal.eic.Error || hal.watchdog.Error || error{
    NotRunning,
    NotSet,
    Bus,
    NoCompare,
    NoReference,
};

/// 0, or 1 + the index in `Error`.
pub var first_error: u8 = 0;

/// Keeps the first error, and returns whether there was none.
pub fn note(result: Error!void) bool {
    result catch |err| {
        if (first_error == 0) first_error = switch (err) {
            error.Timeout => 1,
            error.ChannelInUse => 2,
            error.ChannelLocked => 3,
            error.NotForeground => 4,
            error.RtcNotRunning => 5,
            error.NotRunning => 6,
            error.NotSet => 7,
            error.Busy => 8,
            error.AlwaysOn => 9,
            error.Bus => 10,
            error.NoCompare => 11,
            error.NoReference => 12,
        };
        return false;
    };
    return true;
}

pub fn is_error(result: anytype, expected: anyerror) bool {
    _ = result catch |err| return err == expected;
    return false;
}

pub fn get_us() u64 {
    return hal.time.get_time_since_boot().to_us();
}

pub fn stamp() rtc.Stamp {
    return rtc.stamp() catch |err| {
        _ = note(err);
        return .{ .count = 0, .cycles = 0, .delay = 0, .rounds = 0 };
    };
}

/// For an end by an interrupt or a time only.
pub const Nothing = struct {
    pub fn ready(_: Nothing) bool {
        return false;
    }
};

pub const Announced = struct {
    flag: *Flag,

    pub fn ready(guard: Announced) bool {
        return guard.flag.load(.acquire);
    }
};

/// Its handler announces a match of the first channel. The second one comes some time after it, to end a sleep that has
/// missed the first.
pub const timer = &microzig.chip.peripherals.TC4.COUNT16;
const Control = @TypeOf(timer.CTRLA.read());
pub const first_match = 1 << 4;
pub const second_match = 1 << 5;

pub var matched: Flag = .init(false);
/// `hal.time.get_offset` at the last match.
pub var matched_offset: u64 = 0;

pub fn timer_interrupt() callconv(.c) void {
    const flags = timer.INTFLAG.raw & (first_match | second_match);
    timer.INTFLAG.write_raw(flags);
    if (flags & first_match == 0) return;
    matched_offset = hal.time.get_offset();
    matched.store(true, .release);
}

/// From 0. Without the prescaler it counts CPU cycles.
pub fn start_timer(prescaler: @FieldType(Control, "PRESCALER")) Error!void {
    hal.clocks.open_bus(.tc4);
    try hal.clocks.connect(.TC4_TC5, .GCLK0);
    // DS 30.6.2.2 wants it disabled before a reset.
    timer.CTRLA.modify(.{ .ENABLE = 0 });
    try trigger_timer.reset(timer);
    var control: Control = @bitCast(@as(u16, 0));
    control.MODE = .COUNT16;
    control.PRESCALER = prescaler;
    control.ENABLE = 1;
    timer.CTRLA.write(control);
    try trigger_timer.wait(timer);
}

pub fn timer_count() u16 {
    // DS 14.3.1.4.
    timer.READREQ.write(.{ .ADDR = @intCast(@intFromPtr(&timer.COUNT) - @intFromPtr(timer)), .RCONT = 0, .RREQ = 1 });
    _ = note(trigger_timer.wait(timer));
    return timer.COUNT.raw;
}

/// How long after the first match the second one comes.
pub const backstop_cycles = 8_000;

/// Lets the timer match `cycles` after this call, up to what the start takes, and if `has_second` once more after
/// `backstop_cycles`.
pub fn start_match(cycles: u16, has_second: bool) Error!void {
    // With ONESHOT, which stays on, it stops at its overflow. So each value matches once.
    timer.CTRLBSET.write(.{ .DIR = 0, .ONESHOT = 1, .CMD = .STOP });
    try trigger_timer.wait(timer);
    timer.COUNT.write_raw(0);
    try trigger_timer.wait(timer);
    timer.CC[0].write_raw(cycles);
    try trigger_timer.wait(timer);
    timer.CC[1].write_raw(cycles + backstop_cycles);
    try trigger_timer.wait(timer);
    timer.INTFLAG.write_raw(first_match | second_match);
    timer.INTENCLR.write_raw(second_match);
    timer.INTENSET.write_raw(if (has_second) first_match | second_match else first_match);
    matched.store(false, .monotonic);
    // DS 30.6.2.5.2: it goes on from the count that it has.
    timer.CTRLBSET.write(.{ .DIR = 0, .ONESHOT = 0, .CMD = .RETRIGGER });
}

/// Before anything else uses TC4.
pub fn ignore_matches() void {
    timer.INTENCLR.write_raw(first_match | second_match);
}

/// As the board has it, with its own clock.
pub const Bus = hal.i2c.Bus(.{
    .sercom = 1,
    .sda = board.accelerometer_sda,
    .scl = board.accelerometer_scl,
    .rate_hz = 400_000,
});
// LIS3DH, from its data sheet.
pub const accelerometer: hal.i2c.Address = @fromBackingInt(0x19);
const ctrl_reg1 = 0x20;
const ctrl_reg3 = 0x22;
const ctrl_reg5 = 0x24;
pub const ctrl_reg6 = 0x25;
const out_x_l = 0x28;
const fifo_ctrl_reg = 0x2e;

pub fn write_accelerometer(register: u8, value: u8) Error!void {
    Bus.write(accelerometer, &.{ register, value }, null) catch return error.Bus;
}

/// 100 samples a second into its FIFO. The interrupt pin rises with the sample number `samples`, or the one after it.
pub fn start_accelerometer(samples: u5) Error!void {
    try write_accelerometer(ctrl_reg5, 0x40); // FIFO_EN
    try write_accelerometer(fifo_ctrl_reg, 0x40 | @as(u8, samples)); // FIFO mode
    try write_accelerometer(ctrl_reg3, 0x04); // I1_WTM
    try write_accelerometer(ctrl_reg1, 0x5f); // 100 Hz, low power, all axes
}

/// Without the FIFO, in Hz. The interrupt pin rises with each sample and falls when it is read.
pub fn start_samples(rate: enum(u8) { @"10" = 0x27, @"200" = 0x67, @"1344" = 0x97 }) Error!void {
    try write_accelerometer(ctrl_reg3, 0x10); // I1_ZYXDA
    try write_accelerometer(ctrl_reg1, @backingInt(rate));
}

pub fn read_sample() Error!void {
    var sample: [6]u8 = undefined;
    // With the bit for more than one byte.
    Bus.write_then_read(accelerometer, &.{out_x_l | 0x80}, &sample, null) catch return error.Bus;
}

pub fn stop_accelerometer() Error!void {
    try write_accelerometer(ctrl_reg1, 0x07); // power down
    try write_accelerometer(ctrl_reg3, 0);
    try write_accelerometer(fifo_ctrl_reg, 0);
    try write_accelerometer(ctrl_reg5, 0);
}

pub var announced: Flag = .init(false);
pub var announcements: std.atomic.Value(u32) = .init(0);
/// Of the last alarm.
pub var rung_date: u64 = 0;

pub fn announce() void {
    _ = announcements.fetchAdd(1, .monotonic);
    announced.store(true, .release);
}

pub fn ring() void {
    rung_date = rtc.get_time() catch 0;
    announce();
}

pub fn connect_accelerometer() Error!void {
    Bus.init() catch return error.Bus;
    try stop_accelerometer();
}

var random_state: u32 = 0x2545_f491;

/// Below `limit`. Marsaglia's xorshift, always the same numbers.
pub fn random(limit: u32) u32 {
    random_state ^= random_state << 13;
    random_state ^= random_state >> 17;
    random_state ^= random_state << 5;
    return random_state % limit;
}
