//! Reads the internal inputs, the DAC and the analog sensors of the Circuit Playground Express.
//! See README.md for the checks and the record. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const hal = microzig.hal;
const board = microzig.board;
const adc = hal.adc;
const peripherals = microzig.chip.peripherals;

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
    phases,
    supply_quarter,
    bandgap,
    dac,
    time,
    masked,
    thermistor,
    light,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    init,
    internal,
    dac,
    time,
    masked,
    pull,
    sensors,
    deinit,
    record,
    blink,
};

fn enter(step: Step) void {
    self_test.enter(step);
}

const magic = 0x31324441; // "AD21"

/// A `Code` in place of a count, for a reading that failed.
const failed = 0x1_0000;

/// DAC codes, over the whole range.
const levels = [_]u16{ 0, 256, 512, 768, 1023 };

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    // Counts, 0 to `adc.full_scale`, or `failed` with a `Code`.
    supply_quarter: u32 = failed,
    bandgap: u32 = failed,
    /// From the bandgap's typical voltage.
    supply_mv: u32 = 0,
    dac: [levels.len]u32 = @splat(failed),
    /// Of the pad A4, with its pull-up and with its pull-down.
    pulled: [2]u32 = @splat(failed),
    thermistor: u32 = failed,
    light: u32 = failed,
    proximity: u32 = failed,
    /// CPU cycles of one reading, the shortest and the longest of several.
    shortest_cycles: u32 = std.math.maxInt(u32),
    longest_cycles: u32 = 0,
    /// Lowest and highest of those readings.
    lowest: u32 = std.math.maxInt(u32),
    highest: u32 = 0,
    masked: u32 = failed,
    first_error: u32 = 0,
    reserved: [23]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

const Code = enum(u32) { ok, Timeout, ChannelInUse, ChannelLocked, Busy, NotReady };

fn code_of(result: anytype) u32 {
    return @backingInt(if (result) |_| Code.ok else |err| switch (err) {
        inline else => |e| @field(Code, @errorName(e)),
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

fn count_of(input: adc.Input) u32 {
    const result = adc.read(input);
    return if (ok(result)) (result catch unreachable).count else failed | code_of(result);
}

pub fn init() void {
    self_test.init(.{ .name = "adc", .magic = magic, .console = .windows });
}

pub fn main() void {
    enter(.init);
    self_test.region.erase_row(self_test.row) catch {};
    run();
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

fn run() void {
    const early = code_of(adc.read(.bandgap)) == @backingInt(Code.NotReady);
    // The second call finds the ADC on.
    const started = ok(adc.init()) and ok(adc.init());

    enter(.internal);
    record.supply_quarter = count_of(.supply_quarter);
    mark(.supply_quarter, is_quarter(record.supply_quarter));
    record.bandgap = count_of(.bandgap);
    if (record.bandgap > 0 and record.bandgap <= adc.full_scale) record.supply_mv = 1100 * adc.full_scale / record.bandgap;
    // The bandgap is within 1.08 to 1.12 V (DS Table 37-38).
    mark(.bandgap, record.supply_mv >= 3000 - 3000 * 20 / 1100 and record.supply_mv <= 3600 + 3600 * 20 / 1100);

    enter(.dac);
    mark(.dac, reads_dac());
    enter(.time);
    mark(.time, takes_its_time());
    enter(.masked);
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        record.masked = count_of(.supply_quarter);
    }
    mark(.masked, is_quarter(record.masked));

    enter(.pull);
    read_with_pulls();
    enter(.sensors);
    record.thermistor = count_of(.from_pin(board.thermistor));
    mark(.thermistor, record.thermistor >= thermistor_count(0) and record.thermistor <= thermistor_count(50));
    record.light = count_of(.from_pin(board.light_sensor));
    mark(.light, record.light < adc.full_scale);
    record.proximity = count_of(.from_pin(board.ir_proximity));

    enter(.deinit);
    const stopped = ok(adc.deinit()) and ok(adc.deinit()) and peripherals.PM.APBCMASK.read().ADC_ == 0;
    const late = code_of(adc.read(.bandgap)) == @backingInt(Code.NotReady);
    const again = ok(adc.init()) and is_quarter(count_of(.supply_quarter));
    mark(.phases, early and started and stopped and late and again);
}

/// 1 % for the reference and 0.4 % for the gain, plus a total error of 15 at gain one (DS Tables 37-24
/// and 37-27).
fn is_quarter(count: u32) bool {
    const quarter = adc.full_scale / 4;
    return count >= quarter - 30 and count <= quarter + 30;
}

/// The DAC against the same supply. Its output goes to the ADC only, since the pin keeps its function.
fn reads_dac() bool {
    const dac = peripherals.DAC;
    // The DAC's pin is the input of the speaker's amplifier.
    board.speaker_enable.put(0);
    board.speaker_enable.set_direction(.out);
    // The reset gives this pad to the debug port (DS 13.5.1).
    board.speaker_enable.set_function(null);
    hal.clocks.open_bus(.dac);
    if (!ok(hal.clocks.connect(.DAC, .GCLK0))) return false;
    dac.CTRLA.write(.{ .SWRST = 1, .ENABLE = 0, .RUNSTDBY = 0 });
    if (!dac_is_ready()) return false;
    dac.CTRLB.write(.{ .EOEN = 1, .IOEN = 0, .LEFTADJ = 0, .VPD = 0, .BDWP = 0, .REFSEL = .AVCC });
    dac.CTRLA.write(.{ .SWRST = 0, .ENABLE = 1, .RUNSTDBY = 0 });
    if (!dac_is_ready()) return false;
    var passed = true;
    var before: u32 = 0;
    for (levels, &record.dac) |level, *count| {
        dac.DATA.write(.{ .DATA = level });
        if (!dac_is_ready()) return false;
        // Far above the start-up time of 10 us and the conversion time of 2.9 us (DS Table 37-33).
        hal.time.sleep_us(50);
        count.* = count_of(.dac);
        // The output is linear from 50 mV to 50 mV below the supply, 62 counts (DS Table 37-32). The
        // rest is for the errors of both converters.
        const expected = @as(u32, level) * adc.full_scale / 1023;
        if (count.* + 100 < expected or count.* > expected + 100 or count.* < before) passed = false;
        before = count.*;
    }
    dac.CTRLA.write(.{ .SWRST = 0, .ENABLE = 0, .RUNSTDBY = 0 });
    if (!dac_is_ready()) return false;
    if (!ok(hal.clocks.disconnect(.DAC))) return false;
    hal.clocks.disable_bus(.dac);
    return passed;
}

/// DS 35.6.7 discards an access while the one before is synchronized.
fn dac_is_ready() bool {
    var timeout: hal.time.Timeout = .init(1_000);
    while (peripherals.DAC.STATUS.read().SYNCBUSY != 0) {
        if (timeout.expired()) return false;
    }
    return true;
}

fn takes_its_time() bool {
    const window = self_test.quiet();
    defer window.end();
    for (0..16) |_| {
        const start = self_test.cycle_counter();
        const count = count_of(.supply_quarter);
        const cycles = self_test.cycles_since(start);
        record.shortest_cycles = @min(record.shortest_cycles, cycles);
        record.longest_cycles = @max(record.longest_cycles, cycles);
        record.lowest = @min(record.lowest, count);
        record.highest = @max(record.highest, count);
    }
    // Sixteen samples of 20 us or more, in less than 1 ms, by a CPU clock that both share.
    const ms = hal.clocks.main_hz / 1_000;
    return record.shortest_cycles > 16 * 20 * ms / 1_000 and record.longest_cycles < ms;
}

/// Nothing on the board drives A4. The data sheet does not say what a pull does under function B.
fn read_with_pulls() void {
    const pin = board.a4;
    for (&record.pulled, [_]hal.gpio.Pin.Pull{ .up, .down }) |*count, pull| {
        if (pin.set_pull(pull)) |_| {
            hal.time.sleep_us(100);
            count.* = count_of(.from_pin(pin));
        } else |_| {}
    }
    pin.set_pull(.none) catch {};
    pin.set_function(null);
}

/// A thermistor of 10 kOhm at 25 degrees, with a B value of 3380, above a resistor of 10 kOhm:
/// THERMISTORNOMINAL, BCOEFFICIENT and SERIESRESISTOR in Adafruit_Circuit_Playground.h of Adafruit's
/// library Adafruit_CircuitPlayground.
fn thermistor_count(comptime celsius: comptime_float) u32 {
    const ratio = @exp(3380.0 * (1.0 / (celsius + 273.15) - 1.0 / 298.15));
    return @trunc(@as(comptime_float, adc.full_scale) / (1.0 + ratio));
}
