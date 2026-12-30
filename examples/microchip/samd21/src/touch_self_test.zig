//! Checks the facts that the touch driver rests on, on the pads A1 to A7 of the Circuit Playground
//! Express, which nobody may touch. See README.md for the checks and the record.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const hal = microzig.hal;
const board = microzig.board;
const adc = hal.adc;
const ptc = hal.ptc;
const registers = ptc.registers;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{
        .HardFault = self_test.hard_fault,
        .TC3 = .{ .c = on_timer },
        .USB = self_test.usb_interrupt,
    },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u4) { init, registers, handshake, readings, samples, compensation, gain, lines, phases, beside_adc };

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    init,
    registers,
    handshake,
    readings,
    samples,
    compensation,
    gain,
    lines,
    beside_adc,
    phases,
    record,
    blink,
};

fn enter(step: Step) void {
    self_test.enter(step);
}

const pads = [_]ptc.Pad{
    .from_pin(board.a1),
    .from_pin(board.a2),
    .from_pin(board.a3),
    .from_pin(board.a4),
    .from_pin(board.a5),
    .from_pin(board.a6),
    .from_pin(board.a7),
};
const Touch = ptc.Touch(.{ .pads = &pads, .generator = .GCLK3 });

const sample_counts = [_]ptc.Samples{ .@"1", .@"2", .@"4", .@"8", .@"16", .@"32", .@"64" };
const compensations = [_]u14{ 0, 0x0800, 0x1000, 0x2000, 0x3000, 0x3fff };
const gains = [_]u6{ 0x01, 0x03, 0x07, 0x0f, 0x1f, 0x3f };

const defaults: ptc.Settings = .{};
const full_scale = defaults.samples.full_scale();
/// Far above the noise, and far below a change that matters.
const margin = full_scale / 128;

const magic = 0x31324f54; // "TO21"

const Readings = extern struct { average: u16 = 0, spread: u16 = 0 };

/// The readings of a pad with the pull-down and with the pull-up of its own pin, in steps of 64, and the largest
/// change by the pulls of all other pads.
const Pulled = extern struct { down: u8 = 0, up: u8 = 0, others: u16 = 0 };

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 2,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    readings: [pads.len]Readings = @splat(.{}),
    pulled: [pads.len]Pulled = @splat(.{}),
    sample_sums: [sample_counts.len]u16 = @splat(0),
    /// Of a quarter of the supply, beside measurements of the first pad.
    adc_readings: u16 = 0,
    sample_cycles: [sample_counts.len]u32 = @splat(0),
    compensation_sums: [compensations.len]u16 = @splat(0),
    gain_sums: [gains.len]u16 = @splat(0),
    gain_compensation: u32 = 0,
    register_mismatch: u32 = 0,
    first_error: u32 = 0,
    sync_polls: u32 = 0,
    /// Of the last conversion that the test started itself: until `SYNC` clears, then until `CONVERT` does.
    start_polls: u32 = 0,
    conversion_polls: u32 = 0,
    scan_cycles: u32 = 0,
    /// Of the first pad, right before `beside_adc`.
    without_adc: Readings = .{},
    beside_adc: Readings = .{},
    adc_lowest: u16 = 0,
    adc_highest: u16 = 0,
    adc_error: u32 = 0,
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

var record: Record = .{};

fn mark(check: Check, passed: bool) void {
    self_test.mark(&record, check, passed);
}

fn note(err: ptc.Error) void {
    if (record.first_error == 0) record.first_error = code_of(err);
}

fn code_of(err: (ptc.Error || adc.Error)) u32 {
    return switch (err) {
        error.Busy => 1,
        error.Timeout => 2,
        error.NotReady => 3,
        error.ChannelInUse => 4,
        error.ChannelLocked => 5,
    };
}

fn initialized() bool {
    Touch.init() catch |err| {
        note(err);
        return false;
    };
    return true;
}

/// 0, which no check accepts, after an error.
fn measure(comptime pad: ptc.Pad, settings: ptc.Settings) u16 {
    return Touch.measure(pad, settings) catch |err| {
        note(err);
        return 0;
    };
}

pub fn init() void {
    self_test.init(.{ .name = "touch", .magic = magic, .console = .windows });
}

pub fn main() void {
    enter(.init);
    self_test.region.erase_row(self_test.row) catch {};
    const started = initialized();
    mark(.init, started);
    if (started) run();
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

fn run() void {
    enter(.registers);
    mark(.registers, registers_hold_values());
    // An error turned the block off, and the raw accesses need its clocks.
    if (record.first_error != 0) return;
    enter(.handshake);
    mark(.handshake, handshake_works());

    var all_clear = true;
    inline for (pads, &record.readings) |pad, *reading| {
        enter(.readings);
        if (!reads_clear_of_limits(pad, reading)) all_clear = false;
    }
    const start = hal.time.get_ticks();
    inline for (pads) |pad| _ = measure(pad, .{});
    record.scan_cycles = @truncate(hal.time.get_ticks() - start);
    mark(.readings, all_clear);

    enter(.samples);
    mark(.samples, samples_add_up());
    enter(.compensation);
    inline for (compensations, &record.compensation_sums) |compensation, *sum|
        sum.* = measure(pads[0], .{ .compensation = compensation });
    mark(.compensation, one_direction(&record.compensation_sums));
    enter(.gain);
    const compensation = off_balance();
    record.gain_compensation = compensation;
    for (gains, &record.gain_sums) |gain, *sum|
        sum.* = measure(pads[0], .{ .compensation = compensation, .gain = gain });
    mark(.gain, one_direction(&record.gain_sums));
    if (record.first_error != 0) return;

    enter(.lines);
    mark(.lines, lines_match_pads());
    if (record.first_error != 0) return;
    enter(.beside_adc);
    mark(.beside_adc, reads_beside_adc());
    enter(.phases);
    mark(.phases, starts_again());
}

/// Raw accesses, which the driver does not offer. All follow a wait for `SYNC`.
fn synchronized() bool {
    var timeout: hal.time.Timeout = .init(Touch.timeouts.sync_us);
    while (registers.read(.SYNC).BUSY != 0) if (timeout.expired()) return false;
    return true;
}

fn expect(comptime register: ptc.Register, value: u8) void {
    if (!synchronized() or @as(u8, @bitCast(registers.read(register))) != value)
        record.register_mismatch |= @as(u32, 1) << (@backingInt(register) & 0x1f);
}

fn registers_hold_values() bool {
    inline for (.{
        ptc.Settings{ .samples = .@"8", .series_resistor = .@"50k", .compensation = 0x2aaa, .gain = 0x15 },
        ptc.Settings{ .samples = .@"16", .series_resistor = .@"20k", .compensation = 0x1555, .gain = 0x2a },
    }) |settings| {
        inline for (.{ pads[0], pads[6] }) |pad| {
            _ = Touch.measure(pad, settings) catch |err| {
                note(err);
                return false;
            };
            const line = @as(u16, 1) << pad.line;
            expect(.YSELECTL, @truncate(line));
            expect(.YSELECTH, @truncate(line >> 8));
            expect(.CONVCTRL, @backingInt(settings.samples));
            expect(.SERRES, @backingInt(settings.series_resistor));
            expect(.COMPCAPL, @truncate(settings.compensation));
            expect(.COMPCAPH, settings.compensation >> 8);
            expect(.INTCAP, settings.gain);
        }
    }
    comptime var lines: u16 = 0;
    inline for (pads) |pad| lines |= 1 << pad.line;
    expect(.YENABLEL, @truncate(lines));
    expect(.YENABLEH, lines >> 8);
    // ENABLE.
    expect(.CTRLA, 2);
    return record.register_mismatch == 0;
}

/// `SYNC` and `CONVERT` are seen set and then clear.
fn handshake_works() bool {
    const window = self_test.quiet();
    defer window.end();
    // Nobody says which registers cross the clock domains, so one of these is enough. Each is written
    // with what it holds.
    inline for (.{ .CTRLA, .CONVCTRL, .INTCAP }) |register| {
        if (!synchronized()) return false;
        const value = registers.read(register);
        if (!synchronized()) return false;
        registers.write(register, value);
        const polls = polls_until_clear(.SYNC, "BUSY") orelse return false;
        record.sync_polls = @max(record.sync_polls, polls);
    }
    if (!convert()) return false;
    // At 8 MHz the CPU can come too late to see `SYNC` set.
    const sync_seen = record.sync_polls != 0 or hal.clocks.main_hz < 48_000_000;
    return sync_seen and record.conversion_polls != 0;
}

/// Repeats the last measurement without taking the pin back. Returns whether it ended.
fn convert() bool {
    if (!synchronized()) return false;
    registers.write(.INTFLAG, .{ .EOC = 1, .WCO = 1 });
    if (!synchronized()) return false;
    var control = registers.read(.CONVCTRL);
    control.CONVERT = 1;
    if (!synchronized()) return false;
    registers.write(.CONVCTRL, control);
    record.start_polls = polls_until_clear(.SYNC, "BUSY") orelse return false;
    record.conversion_polls = polls_until_clear(.CONVCTRL, "CONVERT") orelse return false;
    return synchronized();
}

/// Looks at once, since the bit can be set for less time than it takes to read the clock.
fn polls_until_clear(comptime register: ptc.Register, comptime field: []const u8) ?u32 {
    if (@field(registers.read(register), field) == 0) return 0;
    var timeout: hal.time.Timeout = .init(Touch.timeouts.conversion_us);
    var polls: u32 = 1;
    while (@field(registers.read(register), field) != 0) : (polls += 1) {
        if (timeout.expired()) return null;
    }
    return polls;
}

fn reads_clear_of_limits(comptime pad: ptc.Pad, reading: *Readings) bool {
    const count = 100;
    var sum: u32 = 0;
    var lowest: u16 = std.math.maxInt(u16);
    var highest: u16 = 0;
    for (0..count) |_| {
        const value = measure(pad, .{});
        sum += value;
        lowest = @min(lowest, value);
        highest = @max(highest, value);
    }
    reading.* = .{ .average = @intCast(sum / count), .spread = highest - lowest };
    return lowest > margin and highest < full_scale - margin;
}

fn samples_add_up() bool {
    const window = self_test.quiet();
    defer window.end();
    for (sample_counts, &record.sample_sums, &record.sample_cycles) |samples, *sum, *cycles| {
        const start = hal.time.get_ticks();
        sum.* = measure(pads[0], .{ .samples = samples });
        cycles.* = @truncate(hal.time.get_ticks() - start);
    }
    const expected: i32 = record.sample_sums[6];
    for (sample_counts, record.sample_sums) |samples, sum| {
        // A 32nd of full scale for the noise of a single sample.
        if (sum > samples.full_scale() or
            @abs(@as(i32, sum) * (64 / samples.count()) - expected) > 64 * 32) return false;
    }
    // The differences do not contain the time to set up the block.
    const cycles = record.sample_cycles;
    if (cycles[6] <= cycles[5] or cycles[5] <= cycles[4]) return false;
    const longer = cycles[6] - cycles[5];
    const shorter = 2 * (cycles[5] - cycles[4]);
    return @max(longer, shorter) - @min(longer, shorter) < shorter / 10;
}

/// The sums rise or fall, apart from noise, and the ends are far apart.
fn one_direction(sums: []const u16) bool {
    const first = sums[0];
    const last = sums[sums.len - 1];
    if (@max(first, last) - @min(first, last) < full_scale / 32) return false;
    for (sums[0 .. sums.len - 1], sums[1..]) |earlier, later| {
        const back = if (last > first) earlier -| later else later -| earlier;
        if (back > margin) return false;
    }
    return true;
}

/// The compensation whose reading is farthest from the middle of the range, but clear of the
/// limits. In the middle, where the pad and the compensation cancel, the gain may change nothing.
fn off_balance() u14 {
    var best = defaults.compensation;
    var best_distance: u16 = 0;
    for (compensations, record.compensation_sums) |compensation, sum| {
        if (sum <= margin or sum >= full_scale - margin) continue;
        const distance = @max(sum, full_scale / 2) - @min(sum, full_scale / 2);
        if (distance > best_distance) {
            best = compensation;
            best_distance = distance;
        }
    }
    return best;
}

/// The pull of its own pin takes the reading of a pad to a limit, and those of the others change it much less.
fn lines_match_pads() bool {
    var match = true;
    inline for (pads, 0..) |pad, i| {
        const floating = measure(pad, .{});
        // The error turned the block off, and the raw accesses need its clocks.
        if (record.first_error != 0) return false;
        const own = read_pulled(i, true) orelse return false;
        const others = read_pulled(i, false) orelse return false;
        var change: u16 = 0;
        for (others) |reading| change = @max(change, @max(reading, floating) - @min(reading, floating));
        record.pulled[i] = .{ .down = @intCast(own[0] >> 6), .up = @intCast(own[1] >> 6), .others = change };
        if (own[0] < full_scale - full_scale / 8 or own[1] > full_scale / 8 or
            change > @min(own[0] -| floating, floating -| own[1]) / 2) match = false;
    }
    return match;
}

/// Repeats the last measurement with the pull-down on and then with the pull-up on, at the pad with this index
/// or at all others.
fn read_pulled(index: usize, own: bool) ?[2]u16 {
    var readings: [2]u16 = undefined;
    for ([_]hal.gpio.Pin.Pull{ .down, .up }, &readings) |pull, *reading| {
        for (pads, 0..) |pad, i| {
            if ((i == index) != own) continue;
            // The data sheet does not say what a pull does under function B.
            pad.pin.set_function(null);
            // Only PA24 and PA25 refuse a pull.
            pad.pin.set_pull(pull) catch unreachable;
        }
        if (!convert()) return null;
        reading.* = registers.read(.RESULT).SUM;
    }
    for (pads) |pad| {
        pad.pin.set_pull(.none) catch unreachable;
        pad.pin.set_function(.b);
    }
    return readings;
}

const timer = &microzig.chip.peripherals.TC3.COUNT16;
const adc_period_ms = 2;
const adc_count = 100;

/// While the handler converts with the ADC, the foreground does nothing but measure a pad. How much
/// noise that makes is stored, and not judged.
fn reads_beside_adc() bool {
    // Not `readings`: at that time the driver did not hold the pins of the other pads yet.
    if (!reads_clear_of_limits(pads[0], &record.without_adc)) return false;
    const quiet = record.without_adc.average;
    adc.init() catch |err| {
        record.adc_error = code_of(err);
        return false;
    };
    defer adc.deinit() catch {};
    record.adc_lowest = std.math.maxInt(u16);
    if (!start_timer()) return false;

    // `on_timer` writes to it.
    const seen: *volatile Record = &record;
    var timeout: hal.time.Timeout = .init(5 * adc_count * adc_period_ms * 1_000);
    var sum: u32 = 0;
    var count: u32 = 0;
    var lowest: u16 = std.math.maxInt(u16);
    var highest: u16 = 0;
    while (seen.adc_readings < adc_count and record.first_error == 0 and !timeout.expired()) : (count += 1) {
        const value = measure(pads[0], .{});
        sum += value;
        lowest = @min(lowest, value);
        highest = @max(highest, value);
    }
    if (!stop_timer() or count == 0) return false;

    const average: u16 = @intCast(sum / count);
    record.beside_adc = .{ .average = average, .spread = highest - lowest };
    // The tolerance of a quarter in `adc_self_test`.
    const quarter = adc.full_scale / 4;
    return seen.adc_readings == adc_count and seen.adc_error == 0 and
        seen.adc_lowest >= quarter - 30 and seen.adc_highest <= quarter + 30 and
        lowest > margin and highest < full_scale - margin and
        @max(average, quiet) - @min(average, quiet) < 2 * margin;
}

fn on_timer() callconv(.c) void {
    timer.INTFLAG.write(.{ .OVF = 1, .ERR = 0, .SYNCRDY = 0, .MC0 = 0, .MC1 = 0 });
    if (record.adc_readings == adc_count or record.adc_error != 0) return;
    const reading = adc.read(.supply_quarter) catch |err| {
        record.adc_error = code_of(err);
        return;
    };
    record.adc_lowest = @min(record.adc_lowest, reading.count);
    record.adc_highest = @max(record.adc_highest, reading.count);
    record.adc_readings += 1;
}

fn start_timer() bool {
    hal.clocks.open_bus(.tc3);
    hal.clocks.connect(.TCC2_TC3, .GCLK0) catch return false;
    if (!stop_timer()) return false;
    timer.CTRLA.write(.{
        .SWRST = 0,
        .ENABLE = 0,
        .MODE = .COUNT16,
        // Overflows at the value of `CC0`, DS 30.6.2.6.2.
        .WAVEGEN = .MFRQ,
        .PRESCALER = .DIV16,
        .RUNSTDBY = 0,
        .PRESCSYNC = .GCLK,
    });
    if (!timer_is_ready()) return false;
    timer.CC[0].write(.{ .CC = hal.clocks.main_hz / 16 / 1_000 * adc_period_ms - 1 });
    if (!timer_is_ready()) return false;
    timer.INTENSET.write(.{ .OVF = 1, .ERR = 0, .SYNCRDY = 0, .MC0 = 0, .MC1 = 0 });
    microzig.interrupt.enable(.TC3);
    timer.CTRLA.modify(.{ .ENABLE = 1 });
    return timer_is_ready();
}

fn stop_timer() bool {
    microzig.interrupt.disable(.TC3);
    // DS 30.6.2.2 wants it disabled before the reset.
    timer.CTRLA.modify(.{ .ENABLE = 0 });
    if (!timer_is_ready()) return false;
    timer.CTRLA.write_raw(1); // SWRST
    return timer_is_ready();
}

fn timer_is_ready() bool {
    var timeout: hal.time.Timeout = .init(1_000);
    while (timer.STATUS.read().SYNCBUSY != 0) if (timeout.expired()) return false;
    return true;
}

fn starts_again() bool {
    const before = measure(pads[0], .{});
    Touch.deinit() catch |err| {
        note(err);
        return false;
    };
    if (microzig.chip.peripherals.PM.APBCMASK.read().PTC_ != 0) return false;
    if (Touch.measure(pads[0], .{})) |_| return false else |err| if (err != error.NotReady) return false;
    if (!initialized()) return false;
    const after = measure(pads[0], .{});
    return after != 0 and @max(before, after) - @min(before, after) < 2 * margin;
}
