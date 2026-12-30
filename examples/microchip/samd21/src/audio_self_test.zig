//! Plays samples through the DAC of the Circuit Playground Express with the speaker's amplifier off, and reads
//! the DAC back with the ADC. See README.md for the checks and the record. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const trigger_timer = @import("trigger_timer.zig");
const hal = microzig.hal;
const adc = hal.adc;
const board = microzig.board;
const dmac = hal.dmac;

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
    rest,
    levels,
    rate,
    flush,
    refill,
    flash,
    masked,
    restart,
    beside,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    calls,
    levels,
    rate,
    flush,
    refill,
    flash,
    masked,
    restart,
    beside,
    deinit,
    record,
    blink,
};

fn enter(step: Step) void {
    self_test.enter(step);
}

const Output = hal.dac_audio.Output(.{ .rate_hz = 16_000, .queue_frames = 4 * frames, .amplifier = null });
const frames = 128;
const half_cycles = Output.clocks_per_sample * frames;

const magic = 0x31324144; // "DA21"

/// A `Code` in place of a count, for a reading that failed.
const failed = 0x1_0000;

/// Over the whole range. The DAC gets their upper ten bits.
const levels = [_]i16{ -32768, -16384, 0, 16384, 32767 };

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// `Code` of the first unexpected result.
    first_error: u32 = @backingInt(Code.ok),
    init: u32 = @backingInt(Code.not_run),
    start: u32 = @backingInt(Code.not_run),
    /// CPU cycles of `start`, with the settle time.
    start_cycles: u32 = 0,
    // Counts of the ADC, 0 to `adc.full_scale`, or `failed` with a `Code`.
    /// The DAC before the first `start`.
    ready: u32 = failed,
    levels: [levels.len]u32 = @splat(failed),
    /// After the queue ran dry behind each level.
    faded: [levels.len]u32 = @splat(failed),
    stopped: u32 = failed,
    /// CPU cycles of a half of the ring, on average.
    half_cycles: u32 = 0,
    /// CPU cycles from a `write` that fills the queue, just after the end of a half, to the end of `flush`.
    flush_cycles: u32 = 0,
    /// The longest time that the foreground was interrupted for, in CPU cycles, with samples in the queue and
    /// with an empty one.
    refill_cycles: u32 = 0,
    fade_cycles: u32 = 0,
    /// While a flash row was erased and programmed several times.
    flash_halves: u32 = 0,
    flash_pauses: u32 = 0,
    flash_underruns: u32 = 0,
    /// Pauses that the output reports right after interrupts were masked for two and a half halves, and five
    /// halves later.
    early_pauses: u32 = 0,
    masked_pauses: u32 = 0,
    /// `start` while the other DMA ring ran, the halves of that ring, and its pauses, errors and wrong values.
    beside_start: u32 = @backingInt(Code.not_run),
    other_halves: u32 = 0,
    other_faults: u32 = 0,
    /// Of the output, in all other checks.
    unexpected_pauses: u32 = 0,
    reserved: [13]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

const Code = enum(u32) {
    ok,
    Busy,
    Timeout,
    ChannelInUse,
    ChannelLocked,
    NoChannel,
    BusError,
    NotReady,
    NotPlaying,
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
    self_test.init(.{ .name = "audio", .magic = magic, .console = .windows });
}

pub fn main() void {
    enter(.calls);
    // The reset gives this pad to the debug port, with a pull-up (DS 13.5.1).
    board.speaker_enable.put(0);
    board.speaker_enable.set_direction(.out);
    board.speaker_enable.set_function(null);
    self_test.region.erase_row(self_test.row) catch {};
    run();
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

var samples: [4 * frames]i16 = undefined;

fn run() void {
    var passed = Output.write(&samples) == 0 and is(.NotReady, Output.start()) and ok(Output.stop()) and ok(Output.deinit());
    record.init = @backingInt(code_of(Output.init()));
    if (record.init != 0 or !ok(adc.init())) return mark(.calls, false);
    if (!ok(Output.init()) or !ok(Output.flush(0)) or !ok(Output.stop())) passed = false;
    // Far above the start-up time of the DAC, 10 us (DS Table 37-33).
    hal.time.sleep_us(50);
    record.ready = read_dac();

    const start = self_test.cycle_counter();
    record.start = @backingInt(code_of(Output.start()));
    record.start_cycles = self_test.cycles_since(start);
    if (record.start != 0) return mark(.calls, false);
    if (record.start_cycles < hal.clocks.main_hz / 20) passed = false;
    if (!is(.Busy, Output.start()) or !is(.Busy, Output.init()) or !is(.Busy, Output.deinit())) passed = false;

    enter(.levels);
    mark(.levels, plays_levels());
    enter(.rate);
    mark(.rate, has_the_rate());
    enter(.flush);
    mark(.flush, flushes());
    enter(.refill);
    // Two characters at 115,200 baud, which a UART's receiver holds.
    const limit = hal.clocks.main_hz / 5_760;
    mark(.refill, measures_refill() and record.refill_cycles < limit and record.fade_cycles < limit);
    enter(.flash);
    mark(.flash, plays_during_flash_writes());
    record.unexpected_pauses = Output.status().pauses;
    enter(.masked);
    mark(.masked, counts_the_pause());
    enter(.restart);
    mark(.restart, restarts());
    var rests = is_near(record.ready, 0) and is_near(record.stopped, 0);
    for (record.faded) |count| rests = rests and is_near(count, 0);
    mark(.rest, rests);
    enter(.beside);
    mark(.beside, plays_beside_a_ring());

    enter(.deinit);
    if (!ok(Output.stop()) or !ok(Output.deinit()) or !is(.NotReady, Output.start())) passed = false;
    if (microzig.chip.peripherals.PM.APBCMASK.read().DAC_ != 0) passed = false;
    if (!ok(Output.init()) or !ok(Output.deinit()) or !ok(adc.deinit())) passed = false;
    mark(.calls, passed);
}

fn read_dac() u32 {
    const result = adc.read(.dac);
    return if (ok(result)) (result catch unreachable).count else failed | @backingInt(code_of(result));
}

/// The output is linear from 50 mV to 50 mV below the supply, 62 counts (DS Table 37-32). The rest is for the
/// errors of both converters.
fn is_near(count: u32, level: i16) bool {
    const expected = @as(u32, @intCast(@as(i32, level) + 32768)) * adc.full_scale / 65535;
    return count + 100 >= expected and count <= expected + 100;
}

/// Fills the queue. The samples begin one to two halves later, and last for four.
fn play(level: i16) bool {
    @memset(&samples, level);
    return Output.write(&samples) == samples.len;
}

/// Reads the DAC in the middle of the level and after it.
fn measure(level: i16, during: *u32, after: *u32) bool {
    if (!play(level)) return false;
    hal.time.sleep_ms(24);
    during.* = read_dac();
    if (!ok(Output.flush(100_000))) return false;
    // The fade takes about 140 samples, 9 ms.
    hal.time.sleep_ms(12);
    after.* = read_dac();
    return is_near(during.*, level);
}

fn plays_levels() bool {
    var passed = true;
    var before: u32 = 0;
    for (levels, &record.levels, &record.faded) |level, *count, *faded| {
        if (!measure(level, count, faded) or count.* < before) passed = false;
        before = count.*;
    }
    return passed and Output.status().underruns != 0;
}

/// Returns just after the end of a half.
fn wait_for_end() bool {
    const before = Output.status().halves;
    var timeout: hal.time.Timeout = .init(50_000);
    while (true) {
        const expired = timeout.expired();
        if (Output.status().halves != before) return true;
        if (expired) return false;
    }
}

/// The console must not delay either end of the measured time.
fn time_of_end(passed: *bool) u64 {
    const window = self_test.quiet();
    defer window.end();
    if (!wait_for_end()) passed.* = false;
    return hal.time.get_ticks();
}

fn has_the_rate() bool {
    const halves = 100;
    var passed = true;
    const start = time_of_end(&passed);
    for (1..halves) |_| {
        if (!wait_for_end()) return false;
    }
    record.half_cycles = @intCast((time_of_end(&passed) - start) / halves);
    // Both clocks are the same one.
    return passed and record.half_cycles >= half_cycles - 10 and record.half_cycles <= half_cycles + 10;
}

/// The handler takes the last samples at the fourth end. They begin at the fifth one and end at the sixth.
fn flushes() bool {
    const window = self_test.quiet();
    defer window.end();
    if (!wait_for_end()) return false;
    const start = self_test.cycle_counter();
    if (!play(0) or !is(.Timeout, Output.flush(100)) or !ok(Output.flush(100_000))) return false;
    record.flush_cycles = self_test.cycles_since(start);
    return record.flush_cycles > 5 * half_cycles + half_cycles / 2 and record.flush_cycles < 6 * half_cycles + half_cycles / 2;
}

/// The queue lasts for four ends.
fn measures_refill() bool {
    if (!wait_for_end() or !play(12345)) return false;
    record.refill_cycles = get_longest_gap();
    // The first ends of the next measurement still find samples.
    if (!ok(Output.flush(100_000))) return false;
    if (!wait_for_end() or Output.status().queued != 0) return false;
    record.fade_cycles = get_longest_gap();
    return true;
}

/// While three halves end.
fn get_longest_gap() u32 {
    const window = self_test.quiet();
    defer window.end();
    const start = self_test.cycle_counter();
    var before = start;
    var longest: u32 = 0;
    while (true) {
        const now = self_test.cycle_counter();
        // The counter runs down. A wrap is left out.
        if (now <= before) longest = @max(longest, before - now);
        before = now;
        if (self_test.cycles_since(start) > 3 * half_cycles + half_cycles / 2) return longest;
    }
}

/// The row is the one for the record, and is erased again at the end.
fn plays_during_flash_writes() bool {
    if (!wait_for_end() or !play(0)) return false;
    const before = Output.status();
    var passed = true;
    // An erasure takes less than 6 ms (DS Table 37-45), often far less, so their number does not say how many
    // halves end.
    for (0..64) |_| {
        if (Output.status().halves - before.halves >= 4) break;
        if (!ok(self_test.region.erase_row(self_test.row))) passed = false;
        _ = Output.write(&samples);
        for (0..3) |page| {
            const page_size = hal.flash.page_size;
            if (!ok(self_test.region.program_page(self_test.row + page * page_size, @as([*]const u8, @ptrCast(&samples))[0..page_size]))) passed = false;
        }
        _ = Output.write(&samples);
    }
    const after = Output.status();
    record.flash_halves = after.halves - before.halves;
    record.flash_pauses = after.pauses - before.pauses;
    record.flash_underruns = after.underruns - before.underruns;
    if (!ok(self_test.region.erase_row(self_test.row))) passed = false;
    return passed and record.flash_pauses == 0 and record.flash_underruns == 0 and record.flash_halves >= 4;
}

/// Two halves end in the masked time, and then the ring waits.
fn counts_the_pause() bool {
    const window = self_test.quiet();
    defer window.end();
    if (!wait_for_end()) return false;
    const before = Output.status();
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        hal.time.sleep_ms(20);
    }
    const after = Output.status();
    // The half that began late has not ended yet.
    record.early_pauses = after.pauses - before.pauses;
    if (after.halves - before.halves != 2 or !wait_for_end()) return false;
    const is_counted = Output.status().pauses - before.pauses == 1;
    for (0..4) |_| {
        if (!wait_for_end()) return false;
    }
    record.masked_pauses = Output.status().pauses - before.pauses;
    return record.early_pauses == 0 and is_counted and record.masked_pauses == 1 and Output.status().phase == .playing;
}

fn restarts() bool {
    if (!play(32767) or !ok(Output.stop())) return false;
    record.stopped = read_dac();
    const stopped = Output.status();
    if (stopped.phase != .ready or stopped.queued != 0) return false;
    if (!ok(Output.start())) return false;
    const started = Output.status();
    var during: u32 = undefined;
    var after: u32 = undefined;
    const has_level = measure(16384, &during, &after) and is_near(after, 0);
    const pauses = Output.status().pauses;
    record.unexpected_pauses += pauses;
    return started.pauses == 0 and started.underruns == 0 and pauses == 0 and has_level;
}

/// The other ring stores the number of triggers so far at each beat, so its values count up.
var counts: [2][64]u16 = undefined;
var next_count: u16 = 0;
/// Only the interrupt handler writes these while the ring runs.
var other_halves: u32 = 0;
var other_faults: u32 = 0;

fn check_counts(_: ?*anyopaque, half: dmac.Half) void {
    var faults: u32 = 0;
    switch (half) {
        .ended => |ended| {
            if (ended.paused) faults += 1;
            const values = &counts[ended.half];
            if (other_halves == 0) next_count = values[0];
            for (values) |value| {
                if (value != next_count) faults += 1;
                next_count = value +% 1;
            }
            @atomicStore(u32, &other_halves, other_halves +% 1, .monotonic);
        },
        .bus_error => faults += 1,
    }
    @atomicStore(u32, &other_faults, other_faults +% faults, .monotonic);
}

/// The other ring runs on a timer of its own.
fn plays_beside_a_ring() bool {
    const ring = dmac.claim_ring() catch |err| return ok(@as(@TypeOf(err)!void, err));
    defer ring.release();
    if (!ok(ring.start(.{
        .buffer = @intFromPtr(&counts),
        .half_length = counts[0].len,
        .register = @intFromPtr(trigger_timer.count_register),
        .direction = .to_memory,
        .beat = .half_word,
        .trigger = trigger_timer.trigger,
        .on_half = .{ .function = check_counts, .context = null },
    }))) return false;
    // A beat every 20 us.
    const is_timer_on = ok(trigger_timer.start(.DIV8, 120));
    const passed = is_timer_on and restarts_beside();
    ring.stop() catch @panic("a DMA ring does not stop");
    if (is_timer_on) trigger_timer.stop();
    return passed;
}

fn restarts_beside() bool {
    if (!ok(Output.stop())) return false;
    record.beside_start = @backingInt(code_of(Output.start()));
    if (record.beside_start != @backingInt(Code.ok)) return false;
    var during: u32 = undefined;
    var after: u32 = undefined;
    const has_level = measure(16384, &during, &after) and is_near(after, 0);
    const pauses = Output.status().pauses;
    record.unexpected_pauses += pauses;
    record.other_halves = @atomicLoad(u32, &other_halves, .monotonic);
    record.other_faults = @atomicLoad(u32, &other_faults, .monotonic);
    // One of its halves lasts 1.3 ms, and the two settle times alone 100 ms.
    return has_level and pauses == 0 and record.other_faults == 0 and record.other_halves > 60;
}
