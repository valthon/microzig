//! Sends known bits through the I2S, the DMA ring and the filter of the microphone's driver, and listens to
//! the microphone of the Circuit Playground Express, at the end while the speaker plays a tone. See README.md
//! for the checks and the record. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const hal = microzig.hal;
const board = microzig.board;
const dmac = hal.dmac;
const p = microzig.chip.peripherals;
const i2s = p.I2S;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{
        .HardFault = self_test.hard_fault,
        .DMAC = .{ .c = dmac.interrupt },
        .USB = self_test.usb_interrupt,
    },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u4) {
    calls,
    start_up,
    rate,
    read_time,
    masked,
    late,
    paused,
    loop_back,
    restart,
    microphone,
    tone,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    calls,
    start_up,
    rate,
    read_time,
    masked,
    late,
    paused,
    loop_back,
    restart,
    microphone,
    tone,
    record,
    blink,
};

fn enter(step: Step) void {
    self_test.enter(step);
}

const Microphone = hal.pdm_microphone.Microphone(.{ .generator = .GCLK3 });
const frames = Microphone.frames;
const half_cycles = Microphone.clocks_per_sample * frames;

var speaker_enable: hal.drivers.Digital_IO = .{ .pin = board.speaker_enable };
/// At the rate of the microphone, so that the tone is at the same place in each half of the recording.
const Output = hal.dac_audio.Output(.{
    .clocks_per_sample = Microphone.clocks_per_sample,
    .amplifier = .{ .enable = speaker_enable.digital_io() },
});

const magic = 0x3132494d; // "MI21"

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 4,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// `DSU.DID`. Bits 8 to 11 are the silicon revision, 0 for A.
    device: u32 = 0,
    /// `Code` of the first unexpected result.
    first_error: u32 = @backingInt(Code.ok),
    init: u32 = @backingInt(Code.not_run),
    start: u32 = @backingInt(Code.not_run),
    /// CPU cycles from `start` to the first samples.
    start_up_cycles: u32 = 0,
    /// CPU cycles of a half of the ring, on average.
    half_cycles: u32 = 0,
    /// CPU cycles of a `read` that does not have to wait.
    read_cycles_min: u32 = 0xffff_ffff,
    read_cycles_max: u32 = 0,
    /// Halves that a `read` after 46 ms reported as lost.
    late_lost: u32 = 0,
    /// In all runs of the microphone, without those that were meant.
    unexpected_gaps: u32 = 0,
    overruns: u32 = 0,
    /// Loop-back: the place in the pattern of the first sample, in words, and the samples that differed from
    /// the expected ones by more than 1 there.
    pattern_offset: u32 = not_found,
    pattern_errors: u32 = 0,
    pattern_halves: u32 = 0,
    /// `I2S.INTFLAG` at the end of it.
    flags: u32 = 0,
    /// The microphone, after its offset has faded: the lowest and the highest sample, the sum of the samples and
    /// the average of their squares.
    lowest: i32 = 0,
    highest: i32 = 0,
    sum: i32 = 0,
    mean_square: u32 = 0,
    /// The first samples after a start, before the offset has faded.
    first_samples: [4]i16 = @splat(0),
    /// Times that the ring paused, went on and reported it as it should, those after which the DMAC had a bus
    /// error, and what went wrong, a mask of `PauseFault`.
    pauses: u32 = 0,
    pause_bus_errors: u32 = 0,
    pause_faults: u32 = 0,
    /// The speaker's output.
    tone_start: u32 = @backingInt(Code.not_run),
    /// Amplitudes in sixteenths of a sample's step: at the tone's frequency, and the largest one beside it.
    tone_level: u32 = 0,
    beside_level: u32 = 0,
    /// Pauses of the output, and halves that were not filled with the tone.
    tone_pauses: u32 = 0,
    tone_underruns: u32 = 0,
    reserved: [13]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

const not_found = 0xffff_ffff;

const Code = enum(u32) {
    ok,
    Busy,
    NotSupported,
    Timeout,
    ChannelInUse,
    ChannelLocked,
    NoChannel,
    BusError,
    NotRunning,
    other,
    not_run = 0xff,
};

fn code_of(result: anytype) Code {
    return if (result) |_| .ok else |err| switch (err) {
        inline else => |e| if (@hasField(Code, @errorName(e))) @field(Code, @errorName(e)) else .other,
    };
}

var record: Record = .{};

fn mark(check: Check, passed: bool) void {
    self_test.mark(&record, check, passed);
}

/// Records the first unexpected result.
fn is(wanted: Code, result: anytype) bool {
    const code = code_of(result);
    if (code == wanted) return true;
    if (record.first_error == @backingInt(Code.ok)) record.first_error = @backingInt(code);
    return false;
}

fn ok(result: anytype) bool {
    return is(.ok, result);
}

pub fn init() void {
    self_test.init(.{ .name = "microphone", .magic = magic, .console = .windows });
}

pub fn main() void {
    enter(.calls);
    self_test.region.erase_row(self_test.row) catch {};
    record.device = p.DSU.DID.raw;
    run();
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

var samples: [frames]i16 = undefined;

fn run() void {
    var passed = is(.NotRunning, Microphone.read(&samples, 0));
    record.init = @backingInt(code_of(Microphone.init()));
    if (record.init != 0) return mark(.calls, false);
    if (!ok(Microphone.stop())) passed = false;

    const start = hal.time.get_ticks();
    record.start = @backingInt(code_of(Microphone.start()));
    if (record.start != 0) return mark(.calls, false);
    if (!ok(Microphone.start()) or !is(.Busy, Microphone.init()) or !is(.Busy, Microphone.deinit())) passed = false;
    mark(.calls, passed);

    enter(.start_up);
    const first = Microphone.read(&samples, 500_000);
    record.start_up_cycles = @truncate(hal.time.get_ticks() - start);
    // Seven halves are dropped, and the next one is worked on.
    mark(.start_up, ok(first) and record.start_up_cycles >= 8 * half_cycles - half_cycles / 10 and
        record.start_up_cycles < 9 * half_cycles);

    enter(.rate);
    mark(.rate, has_the_rate());
    enter(.read_time);
    // With more, the waits in the next checks would be too long.
    mark(.read_time, measures_read() and record.read_cycles_max < half_cycles / 2);
    enter(.masked);
    mark(.masked, survives_masked_interrupts());
    enter(.late);
    mark(.late, reports_late_read());
    enter(.paused);
    mark(.paused, goes_on_after_pauses());

    enter(.loop_back);
    mark(.loop_back, receives_pattern());
    enter(.restart);
    const flags = Microphone.status();
    record.overruns = flags.overruns;
    mark(.restart, flags.phase == .recording and restarts());
    enter(.microphone);
    mark(.microphone, hears_something());
    enter(.tone);
    mark(.tone, hears_tone());
    record.overruns += Microphone.status().overruns;
    _ = ok(Microphone.stop());
    _ = ok(Microphone.deinit());
}

/// Reads, and expects no gap.
fn read() bool {
    const received = Microphone.read(&samples, 100_000);
    if (!ok(received)) return false;
    const gap = (received catch unreachable).gap;
    record.unexpected_gaps += @intFromBool(gap);
    return !gap;
}

/// The console must not delay either end of the measured time.
fn end_of_read(passed: *bool) u64 {
    const window = self_test.quiet();
    defer window.end();
    if (!read()) passed.* = false;
    return hal.time.get_ticks();
}

fn has_the_rate() bool {
    const halves = 64;
    var passed = true;
    const start = end_of_read(&passed);
    for (1..halves) |_| {
        if (!read()) passed = false;
    }
    const cycles: u32 = @truncate(end_of_read(&passed) - start);
    record.half_cycles = cycles / halves;
    // Both clocks are the same one. But the bits decide which lines of the flash cache a `read` uses, and right after
    // the start they differ most from later ones. So the first `read` can take thousands of cycles more than the last.
    const tolerance = 10_000 / halves;
    return passed and record.half_cycles >= half_cycles - tolerance and record.half_cycles <= half_cycles + tolerance;
}

fn measures_read() bool {
    for (0..8) |_| {
        if (!read()) return false;
        // A half lasts 15.02 ms, so the next one has ended by then.
        hal.time.sleep_ms(15);
        const window = self_test.quiet();
        defer window.end();
        const start = self_test.cycle_counter();
        const passed = read();
        const cycles = self_test.cycles_since(start);
        if (!passed) return false;
        record.read_cycles_min = @min(record.read_cycles_min, cycles);
        record.read_cycles_max = @max(record.read_cycles_max, cycles);
    }
    return true;
}

fn wait_masked(us: u32) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    hal.time.sleep_us(us);
}

fn survives_masked_interrupts() bool {
    // As long as the erasure of a flash row, before and across the end of a half.
    for (0..8) |i| {
        if (!read()) return false;
        hal.time.sleep_ms(@intCast(i));
        wait_masked(6_000);
        if (!read()) return false;
    }
    // The last one may have returned late in a half.
    if (!read()) return false;
    const timed_out = blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        // One half ends in this time, and the next `read` still has the time to compute it. The last one
        // returned some milliseconds after the end of its half.
        break :blk is(.Timeout, Microphone.read(&samples, 14_000));
    };
    return timed_out and read() and read();
}

fn reports_late_read() bool {
    if (!read()) return false;
    const before = Microphone.status().lost_halves;
    // Three halves end in this time.
    hal.time.sleep_ms(46);
    const received = Microphone.read(&samples, 0);
    record.late_lost = Microphone.status().lost_halves - before;
    if (!ok(received)) return false;
    return (received catch unreachable).gap and record.late_lost == 2 and read();
}

const PauseFault = enum {
    /// A `read` or a new start failed.
    failed,
    /// The masked time did not cost a word, so the ring did not pause.
    no_pause,
    /// The status does not have the one lost half, or it has overruns.
    count,
    /// The first half after the pause came without the flag.
    no_gap,
    /// A later one had it.
    late_gap,
    /// The DMAC had a bus error after the pause.
    bus_error,
};

/// Both halves of the ring end while interrupts are masked, so the DMAC has nowhere to write.
fn goes_on_after_pauses() bool {
    // A word lasts 29 us, and the ring goes on at another time in one in each round.
    const rounds = 32;
    for (0..rounds) |round| {
        // Clears the watchdog.
        enter(.paused);
        const result = pause(@intCast(34_000 + round)) catch |err| fault: {
            if (err != error.BusError) break :fault PauseFault.failed;
            record.pause_bus_errors += 1;
            if (!ok(Microphone.stop()) or !ok(Microphone.start()) or !ok(Microphone.read(&samples, 500_000)))
                break :fault PauseFault.failed;
            break :fault PauseFault.bus_error;
        };
        if (result) |fault| {
            record.pause_faults |= @as(u32, 1) << @backingInt(fault);
            if (fault == .failed) break;
        } else {
            record.pauses += 1;
        }
    }
    return record.pauses == rounds;
}

fn pause(us: u32) hal.pdm_microphone.ReadError!?PauseFault {
    const window = self_test.quiet();
    defer window.end();
    _ = try Microphone.read(&samples, 100_000);
    const before = Microphone.status();
    // `read` returned early in a half, so two of them end in this time.
    wait_masked(us);
    // The words that the pause cost are an overrun, which alone would set the flags below.
    if (i2s.INTFLAG.read().RXOR1 == 0) return .no_pause;
    i2s.INTFLAG.write(.{
        .RXRDY0 = 0,
        .RXRDY1 = 0,
        .RXOR0 = 0,
        .RXOR1 = 1,
        .TXRDY0 = 0,
        .TXRDY1 = 0,
        .TXUR0 = 0,
        .TXUR1 = 0,
    });
    // The second of the two halves, then the one that began after the pause.
    const lost = (try Microphone.read(&samples, 0)).gap;
    const paused = (try Microphone.read(&samples, 100_000)).gap;
    const next = (try Microphone.read(&samples, 100_000)).gap;
    const after = Microphone.status();
    if (!lost or after.lost_halves != before.lost_halves +% 1 or after.overruns != before.overruns) return .count;
    if (!paused) return .no_gap;
    return if (next) .late_gap else null;
}

const pattern_words = 256;
const pattern_samples = pattern_words / 2;

/// One half is a tone of 1 kHz from a second-order modulator. The other one is random, so that each place in
/// the pattern gives other samples.
const pattern: [pattern_words]u32 = blk: {
    @setEvalBranchQuota(1_000_000);
    var words: [pattern_words]u32 = undefined;
    var first = 0.0;
    var second = 0.0;
    var bit = 0;
    for (words[0 .. pattern_words / 2]) |*word| {
        word.* = 0;
        for (0..32) |_| {
            const input = 0.5 * @sin(2.0 * std.math.pi * 4.0 * bit / (32.0 * pattern_words / 2));
            const output: f64 = if (second >= 0) 1 else -1;
            first = @as(f64, first) + 0.5 * (input - output);
            second = @as(f64, second) + 0.5 * (first - output);
            word.* = word.* << 1 | @intFromBool(output > 0);
            bit += 1;
        }
    }
    var random: std.Random.DefaultPrng = .init(21);
    for (words[pattern_words / 2 ..]) |*word| word.* = random.random().int(u32);
    break :blk words;
};

/// What the driver must make of the pattern, if a sample begins with an even word and with an odd one.
var expected: [2][pattern_samples]i16 = undefined;

fn compute_expected() void {
    for (&expected, 0..) |*result, first| {
        var words: [pattern_words]u32 = undefined;
        for (&words, 0..) |*word, i| word.* = pattern[(i + first) % pattern_words];
        var decimator: hal.pdm_decimator.Decimator = .{};
        // Until the high-pass has settled.
        for (0..16) |_| decimator.decimate(&words, result);
    }
}

/// DS 29.6.11. Serializer 0 sends the pattern, and serializer 1 receives it instead of the microphone.
/// The driver's own settings stay.
fn receives_pattern() bool {
    compute_expected();
    const ring = dmac.claim_ring() catch |err| return ok(@as(@TypeOf(err)!void, err));
    defer ring.release();
    // DS 29.6.11. A serializer must be off while its settings change.
    if (!ok(set_serializers(0, 0))) return false;
    var settings = i2s.SERCTRL[1].read();
    settings.RXLOOP = 1;
    i2s.SERCTRL[1].write(settings);
    settings.RXLOOP = 0;
    settings.SERMODE = .TX;
    i2s.SERCTRL[0].write(settings);
    if (!ok(ring.start(.{
        .buffer = @intFromPtr(&pattern),
        .half_length = pattern_words / 2,
        .register = @intFromPtr(&i2s.DATA[0]),
        .direction = .from_memory,
        .beat = .word,
        // I2S TX 0, DS 20.8.19.
        .trigger = @fromBackingInt(0x2b),
        .on_half = .{ .function = ignore_half, .context = null },
    }))) return false;
    defer ring.stop() catch @panic("a DMA ring does not stop");
    if (!ok(set_serializers(1, 1))) return false;

    // The change of the settings can cost words, and the high-pass must settle.
    for (0..16) |_| {
        if (!ok(Microphone.read(&samples, 100_000))) return false;
    }
    var passed = true;
    for (0..8) |half| {
        if (!read()) passed = false;
        if (half == 0) record.pattern_offset = find_pattern();
        if (record.pattern_offset == not_found) return false;
        const errors = count_errors(&samples, record.pattern_offset);
        record.pattern_errors += errors;
        record.pattern_halves += @intFromBool(errors == 0);
    }
    record.flags = i2s.INTFLAG.raw;
    return passed and record.pattern_errors == 0;
}

fn ignore_half(_: ?*anyopaque, _: dmac.Half) void {}

/// The driver has enabled the I2S and clock unit 0.
fn set_serializers(transmitter: u1, receiver: u1) error{Timeout}!void {
    i2s.CTRLA.write(.{ .SWRST = 0, .ENABLE = 1, .CKEN0 = 1, .CKEN1 = 0, .SEREN0 = transmitter, .SEREN1 = receiver });
    for (0..100_000) |_| {
        const busy = i2s.SYNCBUSY.read();
        if (busy.SEREN0 == 0 and busy.SEREN1 == 0) return;
    }
    return error.Timeout;
}

fn find_pattern() u32 {
    for (0..pattern_words) |offset| {
        // Most places differ in the first samples, and the next half comes soon.
        if (count_errors(samples[0..4], @intCast(offset)) == 0 and count_errors(&samples, @intCast(offset)) == 0)
            return @intCast(offset);
    }
    return not_found;
}

/// The high-pass rounds, so a sample may differ by 1.
fn count_errors(received: []const i16, offset: u32) u32 {
    var errors: u32 = 0;
    for (received, offset / 2..) |sample, i| {
        const difference = @as(i32, sample) - expected[offset % 2][i % pattern_samples];
        if (@abs(difference) > 1) errors += 1;
    }
    return errors;
}

/// The next `start` must reset what `receives_pattern` changed.
fn restarts() bool {
    if (!ok(Microphone.stop()) or !is(.NotRunning, Microphone.read(&samples, 0))) return false;
    if (!ok(Microphone.start())) return false;
    const received = Microphone.read(&samples, 500_000);
    if (!ok(received)) return false;
    record.first_samples = samples[0..4].*;
    const status = Microphone.status();
    return i2s.SERCTRL[1].read().RXLOOP == 0 and status.lost_halves == 0 and read();
}

fn hears_something() bool {
    // Until the offset has faded.
    for (0..10) |_| {
        if (!read()) return false;
    }
    const halves = 16;
    record.lowest = std.math.maxInt(i16);
    record.highest = std.math.minInt(i16);
    var energy: u64 = 0;
    for (0..halves) |_| {
        if (!read()) return false;
        for (samples) |sample| {
            record.lowest = @min(record.lowest, sample);
            record.highest = @max(record.highest, sample);
            record.sum += sample;
            energy += @intCast(@as(i32, sample) * sample);
        }
    }
    record.mean_square = @intCast(energy / (halves * frames));
    // A data line that does not move gives zeros.
    return record.highest > record.lowest and
        record.highest < std.math.maxInt(i16) and record.lowest > std.math.minInt(i16);
}

/// The frequencies of the tone and beside it, in periods per half of the microphone. A half begins at the same
/// place in each of them.
const tone_bin = 16;
const bins = [_]u32{ tone_bin, 12, 14, 18, 20 };

const sine: [frames]i8 = blk: {
    var table: [frames]i8 = undefined;
    for (&table, 0..) |*value, i| value.* = @round(127.0 * @sin(2.0 * std.math.pi * @as(f64, i) / frames));
    break :blk table;
};

fn hears_tone() bool {
    if (!ok(Output.init())) return false;
    defer _ = ok(Output.deinit());
    var place: u32 = 0;
    queue_tone(&place);
    const started = Output.start();
    record.tone_start = @backingInt(code_of(started));
    const passed = ok(started) and records_tone(&place);
    const status = Output.status();
    record.tone_pauses = status.pauses;
    record.tone_underruns = status.underruns;
    return ok(Output.stop()) and passed and record.tone_pauses == 0 and record.tone_underruns == 0;
}

/// Fills the queue of the output. Its loudness is a quarter of full scale.
fn queue_tone(place: *u32) void {
    while (true) {
        const sample = @as(i16, sine[place.* * tone_bin % frames]) * 64;
        if (Output.write(&.{sample}) == 0) return;
        place.* += 1;
    }
}

fn records_tone(place: *u32) bool {
    // While `start` waited, samples were lost. The tone comes some halves later.
    for (0..10) |_| {
        if (!ok(Microphone.read(&samples, 100_000))) return false;
        queue_tone(place);
    }
    // Over all halves, so that a sound of another frequency adds up to little.
    var sums: [bins.len][2]i64 = @splat(@splat(0));
    for (0..16) |_| {
        if (!read()) return false;
        queue_tone(place);
        for (&sums, bins) |*sum, bin| {
            for (sum, [_]u32{ 0, frames / 4 }) |*part, shift| {
                var product: i32 = 0;
                for (samples, 0..) |sample, i| product += @as(i32, sample) * sine[(i * bin + shift) % frames];
                part.* += product;
            }
        }
    }
    var powers: [bins.len]u64 = undefined;
    for (&powers, sums) |*power, sum| {
        const sin = @divTrunc(sum[0], 128);
        const cos = @divTrunc(sum[1], 128);
        power.* = @intCast(sin * sin + cos * cos);
    }
    const beside = std.mem.max(u64, powers[1..]);
    record.tone_level = level_of(powers[0]);
    record.beside_level = level_of(beside);
    // Four times the amplitude. Noise alone gives that once in some thousand runs.
    return powers[0] >= 16 * @max(beside, 1);
}

/// An amplitude of 1/16 gives a sum of 4096 / 16 * 127 / 2, which is 127 * 128.
fn level_of(power: u64) u32 {
    return @intCast(std.math.sqrt(power) / 127);
}
