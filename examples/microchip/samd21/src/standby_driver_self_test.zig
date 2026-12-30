//! Uses the drivers of the port before and after a standby, and asks for one while they work.
//! See README.md for the checks and the record, and docs/design/samd21-low-power.md for the holds of the drivers.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const checks = @import("sleep_checks.zig");
const standby = @import("standby_checks.zig");
const trigger_timer = @import("trigger_timer.zig");
const hal = microzig.hal;
const board = microzig.board;
const adc = hal.adc;
const power = hal.power;
const Nothing = checks.Nothing;
const get_us = checks.get_us;
const note = checks.note;
const sleep = standby.sleep;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{
        .HardFault = self_test.hard_fault,
        .RTC = .{ .c = hal.rtc.interrupt },
        .WDT = .{ .c = hal.watchdog.interrupt },
        .EIC = .{ .c = hal.eic.interrupt },
        .DMAC = .{ .c = hal.dmac.interrupt },
        .SERCOM1 = .{ .c = checks.Bus.interrupt },
        .SERCOM4 = .{ .c = Serial.interrupt },
        .TC3 = .{ .c = Receiver.interrupt },
    },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u4) {
    before,
    after,
    clocks,
    // Each asks for a standby while something prevents it.
    dma,
    i2c,
    uart,
    audio,
    infrared,
    receiver,
    application,
    too_short,
    masks,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    before,
    after,
    clocks,
    dma,
    i2c,
    uart,
    audio,
    infrared,
    receiver,
    application,
    too_short,
    record,
    blink,
};

fn enter(step: Step) void {
    standby.enter(step);
}

/// A bit for each in the masks of the record.
const Driver = enum(u4) { i2c, spi, dma, adc, touch, eic, uart, audio, infrared };

const Flash = hal.spi.Bus(.{
    .sercom = 3,
    .sck = board.flash_sck,
    .mosi = board.flash_mosi,
    .miso = board.flash_miso,
});
const FlashDevice = hal.drivers.SPI_Device(Flash);
var flash: FlashDevice = undefined;

/// Loops back in its pad.
const Serial = hal.uart.Port(.{ .sercom = 4, .tx = board.uart_tx, .rx = board.uart_tx });
const touch_pad: hal.ptc.Pad = .from_pin(board.a1);
const Touch = hal.ptc.Touch(.{ .pads = &.{touch_pad}, .generator = .GCLK3 });
const audio_frames = 128;
const Audio = hal.dac_audio.Output(.{
    .rate_hz = 16_000,
    .frames = audio_frames,
    .queue_frames = 4 * audio_frames,
    .amplifier = null,
});
const Transmitter = hal.infrared.Transmitter(.{ .pin = board.ir_tx });
const Receiver = hal.infrared.Receiver(.{ .pin = board.ir_rx });

const magic = 0x31324453; // "SD21"

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 2,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// `checks.first_error`, and `Code` of the first error of another driver.
    first_error: u8 = 0,
    first_driver_error: u8 = 0,
    /// Calls after which a mask, a sleep mode or the RTC was not as before.
    disturbed: u16 = 0,
    calls: u32 = 0,
    /// A bit for each `Driver` that did not work before the first standby, and after one.
    failed_before: u16 = 0,
    failed_after: u16 = 0,
    /// Standbys with a use of every driver after it.
    rounds: u32 = 0,
    /// Of a standby after all this.
    clocks: standby.Counters = .{},
    /// The first reading, and the lowest and highest one after a standby.
    touch: Range = .{},
    supply_quarter: Range = .{},
    /// Of the DAC while it plays one level.
    level: Range = .{},
    reserved_half: u16 = 0,
    dma: Work = .{},
    i2c: Work = .{},
    uart: Work = .{},
    playing: Work = .{},
    /// Between two sounds.
    silent: Work = .{},
    infrared: Work = .{},
    receiver: Work = .{},
    application: Work = .{},
    too_short: Work = .{},
    reserved: [12]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

const Range = extern struct {
    first: u16 = 0,
    lowest: u16 = std.math.maxInt(u16),
    highest: u16 = 0,

    fn add(range: *Range, value: u16, is_first: bool) void {
        if (is_first) {
            range.first = value;
            return;
        }
        range.lowest = @min(range.lowest, value);
        range.highest = @max(range.highest, value);
    }
};

/// Calls for a standby while something works.
const Work = extern struct {
    sleeps: u16 = 0,
    /// Calls that were a standby, or an idle for another reason.
    wrong: u16 = 0,
    /// All that they gave in `held_by`.
    held_by: u16 = 0,
    /// From the start of the work to its end.
    ms: u16 = 0,

    /// Whether one was asked for at all, and each was an idle.
    fn passes(work: Work) bool {
        return work.sleeps != 0 and work.wrong == 0;
    }
};

var record: Record = .{};

const Code = enum(u8) {
    ok,
    other,
    Busy,
    Timeout,
    NoChannel,
    NotReady,
    BusError,
    DmaFailed,
    Overrun,
    NotPlaying,
    ChannelInUse,
    ChannelLocked,
};

/// Keeps the first error, and returns whether there was none.
fn ok(result: anytype) bool {
    if (result) |_| return true else |err| {
        const code: Code = switch (err) {
            inline else => |e| if (@hasField(Code, @errorName(e))) @field(Code, @errorName(e)) else .other,
        };
        if (record.first_driver_error == 0) record.first_driver_error = @backingInt(code);
        return false;
    }
}

fn mark(check: Check, passed: bool) void {
    self_test.mark(&record, check, passed);
}

pub fn init() void {
    self_test.init(.{ .name = "standby-driver", .magic = magic, .console = .off });
}

pub fn main() void {
    // The input of the amplifier is the DAC's pin.
    board.speaker_enable.put(0);
    board.speaker_enable.set_direction(.out);
    board.speaker_enable.set_function(null);
    enter(.before);
    self_test.region.erase_row(self_test.row) catch {};
    standby.start_backstop();
    flash = .init(board.flash_cs);
    const works = start_clock() and note(checks.connect_accelerometer()) and ok(Flash.init()) and ok(adc.init()) and
        ok(Touch.init()) and note(hal.eic.attach(edge_pin, .rising, .init(&count_edge, null)));
    record.failed_before = use_all(true);
    mark(.before, works and record.failed_before == 0);
    check_after();
    enter(.clocks);
    // A driver could leave a request for a clock behind, and a DMA ring did run.
    mark(.clocks, standby.count_through(.standby, &record.clocks) and record.clocks.are_of_standby());
    check_work();
    mark(.masks, standby.disturbed == 0);
    record.first_error = checks.first_error;
    record.disturbed = standby.disturbed;
    record.calls = standby.calls;
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

/// An alarm needs a date. One that an earlier test has left stays.
fn start_clock() bool {
    return note(hal.rtc.init()) and (hal.rtc.is_set() or note(hal.rtc.set_time(0)));
}

/// The drivers that are on stay on. The others prevent the standby, so they go off before it.
fn check_after() void {
    var works = true;
    while (works and record.rounds < 10 and record.failed_after == 0) : (record.rounds += 1) {
        enter(.after);
        const end = get_us() + 10_000 + checks.random(40_000);
        const slept = sleep(.standby, end, Nothing{});
        works = works and standby.is_standby(slept) and slept.reason == .deadline;
        record.failed_after = use_all(false);
    }
    mark(.after, works and record.failed_after == 0);
}

/// A bit for each driver that did not work.
fn use_all(is_first: bool) u16 {
    var failed: u16 = 0;
    inline for (comptime std.enums.values(Driver)) |driver| {
        const works = switch (driver) {
            .i2c => use_i2c(),
            .spi => use_spi(),
            .dma => use_dma(),
            .adc => use_adc(is_first),
            .touch => use_touch(is_first),
            .eic => use_eic(),
            .uart => use_uart(),
            .audio => use_audio(is_first),
            .infrared => use_infrared(),
        };
        failed |= @as(u16, @intFromBool(!works)) << @backingInt(driver);
    }
    return failed;
}

const who_am_i = 0x0f;
const identity = 0x33;

fn use_i2c() bool {
    var byte: [1]u8 = undefined;
    return ok(checks.Bus.write_then_read(checks.accelerometer, &.{who_am_i}, &byte, null)) and byte[0] == identity;
}

/// The JEDEC identity of the flash.
fn use_spi() bool {
    var answer: [3]u8 = undefined;
    // What comes after it does not matter, but the DMAC has to bring it.
    var rest: [2 * hal.spi.dma_threshold]u8 = undefined;
    flash.connect() catch return false;
    defer flash.disconnect();
    if (!ok(flash.writev(&.{&.{0x9f}})) or !ok(flash.readv(&.{&answer})) or !ok(flash.readv(&.{&rest}))) return false;
    // The capacity of 2^21 bytes.
    return answer[2] == 0x15;
}

var source: [256]u16 = undefined;
var copy: [source.len]u16 = undefined;
var has_copied: checks.Flag = .init(false);

fn end_copy(_: ?*anyopaque, result: hal.dmac.Result) void {
    has_copied.store(result == .done, .release);
}

/// One beat every 1920 CPU cycles, so 10 ms at 48 MHz.
fn start_copy(channel: hal.dmac.Channel) bool {
    for (&source, &copy) |*from, *to| {
        from.* = @truncate(checks.random(1 << 16));
        to.* = ~from.*;
    }
    has_copied.store(false, .monotonic);
    return ok(trigger_timer.start(.DIV16, 120)) and ok(channel.start(.{
        .source = .{ .increment = @intFromPtr(&source) },
        .destination = .{ .increment = @intFromPtr(&copy) },
        .beat = .half_word,
        .count = source.len,
        .trigger = trigger_timer.trigger,
        .on_done = .init(end_copy, null),
    }));
}

/// Returns whether all of it has arrived.
fn finish_copy(channel: hal.dmac.Channel) bool {
    var timeout: hal.time.Timeout = .init(50_000);
    while (!has_copied.load(.acquire) and !timeout.expired()) {}
    trigger_timer.stop();
    // DS 30.6.2.2 wants it disabled before the reset by the next `start`.
    checks.timer.CTRLA.modify(.{ .ENABLE = 0 });
    const has_stopped = ok(channel.stop());
    channel.release();
    return has_stopped and has_copied.load(.acquire) and std.mem.eql(u16, &source, &copy);
}

fn use_dma() bool {
    const channel = hal.dmac.claim() catch |err| return ok(@as(@TypeOf(err)!void, err));
    const has_started = start_copy(channel);
    return finish_copy(channel) and has_started;
}

fn use_adc(is_first: bool) bool {
    const reading = adc.read(.supply_quarter) catch |err| return ok(@as(adc.Error!void, err));
    record.supply_quarter.add(reading.count, is_first);
    return is_near(reading.count, adc.full_scale / 4, 30);
}

fn is_near(value: u32, expected: u32, most: u32) bool {
    return value + most >= expected and value <= expected + most;
}

fn use_touch(is_first: bool) bool {
    const settings: hal.ptc.Settings = .{};
    const full_scale = settings.samples.full_scale();
    const sum = Touch.measure(touch_pad, settings) catch |err| return ok(@as(hal.ptc.Error!void, err));
    record.touch.add(sum, is_first);
    // Nobody touches it, so it reads as before.
    return sum != 0 and sum != full_scale and is_near(sum, record.touch.first, full_scale / 64);
}

/// Nothing drives it but its own pull resistor.
const edge_pin = board.a4;
var edges: std.atomic.Value(u32) = .init(0);

fn count_edge(_: ?*anyopaque) void {
    _ = edges.fetchAdd(1, .monotonic);
}

fn use_eic() bool {
    edge_pin.set_pull(.down) catch {};
    hal.time.sleep_us(20);
    const before = edges.load(.monotonic);
    edge_pin.set_pull(.up) catch {};
    hal.time.sleep_us(20);
    defer edge_pin.set_pull(.down) catch {};
    return edges.load(.monotonic) == before + 1;
}

const text = "A transfer that is longer than the buffers of the SERCOM, and than a call of sleep.";

/// Reads what is there, up to all of `text`.
fn receive(buffer: *[text.len]u8, count: *usize, timeout_us: u32) bool {
    count.* += Serial.read(buffer[count.*..], timeout_us) catch |err| return err == error.Timeout;
    return true;
}

fn use_uart() bool {
    var buffer: [text.len]u8 = undefined;
    var count: usize = 0;
    if (!ok(Serial.init())) return false;
    defer Serial.deinit();
    if (!ok(Serial.write(text, null)) or !ok(Serial.flush(null))) return false;
    while (count < text.len) if (!receive(&buffer, &count, 1_000)) return false;
    return std.mem.eql(u8, text, &buffer);
}

const level = 16_384;
/// Of the ADC, against the same supply.
const level_count = (level + 32_768) * adc.full_scale / 65_535;

fn start_audio() bool {
    const samples: [audio_frames]i16 = @splat(level);
    if (!ok(Audio.init())) return false;
    for (0..4) |_| if (Audio.write(&samples) != samples.len) return false;
    return ok(Audio.start());
}

fn use_audio(is_first: bool) bool {
    const has_started = start_audio();
    // In the middle of the 32 ms.
    hal.time.sleep_ms(16);
    const count = if (adc.read(.dac)) |reading| reading.count else |_| 0;
    record.level.add(count, is_first);
    return end_audio() and has_started and is_near(count, level_count, 100);
}

fn end_audio() bool {
    const has_played = ok(Audio.flush(100_000));
    return ok(Audio.stop()) and ok(Audio.deinit()) and has_played;
}

/// Of 562 us each. The first one is lit.
const units = [_]bool{ true, true, false, true, false, false, true, false };

fn use_infrared() bool {
    if (!ok(Transmitter.init()) or !ok(Transmitter.send(&units))) return false;
    var timeout: hal.time.Timeout = .init(1_000);
    while (board.ir_tx.read() == 0 and !timeout.expired()) {}
    const is_lit = board.ir_tx.read() != 0;
    const has_ended = ok(Transmitter.wait(20_000));
    return ok(Transmitter.deinit()) and has_ended and is_lit;
}

/// Asks for a standby, and expects an idle for `needed` and for nothing outside of `allowed`. The last part of an idle can
/// be too short as well, since the compare of the RTC is early.
fn ask(work: *Work, needed: power.Holds, allowed: power.Holds, until: ?u64) void {
    const slept = sleep(.standby, until, Nothing{});
    const held_by: u16 = @backingInt(slept.held_by);
    work.sleeps += 1;
    work.held_by |= held_by;
    if (slept.depth != .idle or held_by & @backingInt(needed) != @backingInt(needed) or
        held_by & ~@backingInt(allowed.with(.{ .too_short = true })) != 0) work.wrong += 1;
}

/// Asks once, with an end that is far enough.
fn ask_once(work: *Work, needed: power.Holds) void {
    const start = get_us();
    ask(work, needed, needed, start + 5_000);
    work.ms = self_test.narrow(u16, (get_us() - start) / 1_000);
}

/// What an earlier check has left behind would show here too.
fn can_stand_by() bool {
    return standby.is_standby(sleep(.standby, get_us() + 5_000, Nothing{}));
}

fn check_work() void {
    enter(.dma);
    mark(.dma, works_with_dma() and can_stand_by());
    enter(.i2c);
    mark(.i2c, works_with_i2c() and can_stand_by());
    enter(.uart);
    mark(.uart, works_with_uart() and can_stand_by());
    enter(.audio);
    mark(.audio, works_with_audio() and can_stand_by());
    enter(.infrared);
    mark(.infrared, works_with_infrared() and can_stand_by());

    enter(.receiver);
    const has_receiver = ok(Receiver.init());
    ask_once(&record.receiver, .{ .infrared = true });
    Receiver.deinit();
    mark(.receiver, has_receiver and record.receiver.passes() and can_stand_by());

    enter(.application);
    // Two parts of a program, each with its own reason.
    power.hold(.application);
    power.hold(.application);
    ask_once(&record.application, .{ .application = true });
    power.release(.application);
    ask_once(&record.application, .{ .application = true });
    power.release(.application);
    mark(.application, record.application.passes() and can_stand_by());

    enter(.too_short);
    // Enough for an idle.
    const end = get_us() + 1_500;
    ask(&record.too_short, .{ .too_short = true }, .{ .too_short = true }, end);
    mark(.too_short, record.too_short.passes() and get_us() >= end);
}

/// Until the last beat a channel is enabled. The sleep that comes after it could be a standby, so nothing asks then.
fn works_with_dma() bool {
    const work = &record.dma;
    const channel = hal.dmac.claim() catch |err| return ok(@as(@TypeOf(err)!void, err));
    const start = get_us();
    const has_started = start_copy(channel);
    // The transfer lasts 10 ms.
    while (has_started and get_us() < start + 6_500) ask(work, .{ .dma = true }, .{ .dma = true }, get_us() + 3_000);
    const is_whole = finish_copy(channel);
    work.ms = self_test.narrow(u16, (get_us() - start) / 1_000);
    return is_whole and work.passes();
}

/// The bus holds until its result is taken.
fn works_with_i2c() bool {
    const work = &record.i2c;
    var buffer: [64]u8 = undefined;
    @memset(&buffer, 0);
    const start = get_us();
    if (!ok(checks.Bus.start(checks.accelerometer, &.{&.{who_am_i}}, &.{&buffer}, null))) return false;
    var result: ?(hal.i2c.Error!void) = null;
    while (result == null and !standby.is_late()) : (result = checks.Bus.poll()) {
        ask(work, .{ .i2c = true }, .{ .i2c = true }, get_us() + 5_000);
    }
    work.ms = self_test.narrow(u16, (get_us() - start) / 1_000);
    // Without the bit for more than one byte it reads the same register again and again.
    return ok(result orelse return false) and std.mem.allEqual(u8, &buffer, identity) and work.passes();
}

/// Between two bytes nobody waits for the handler of the RTC, which can take longer than the receiver has room.
fn works_with_uart() bool {
    microzig.cpu.interrupt.set_priority(.RTC, .lowest);
    defer microzig.cpu.interrupt.set_priority(.RTC, .highest);
    const work = &record.uart;
    var buffer: [text.len]u8 = undefined;
    var count: usize = 0;
    if (!ok(Serial.init())) return false;
    defer Serial.deinit();
    const start = get_us();
    if (!ok(Serial.write(text, null))) return false;
    while (count < text.len and !standby.is_late()) {
        ask(work, .{ .uart = true }, .{ .uart = true, .dma = true }, get_us() + 5_000);
        if (!receive(&buffer, &count, 0)) return false;
    }
    work.ms = self_test.narrow(u16, (get_us() - start) / 1_000);
    return std.mem.eql(u8, text, &buffer) and work.passes();
}

fn works_with_audio() bool {
    const start = get_us();
    const has_started = start_audio();
    while (has_started and Audio.status().queued != 0 and !standby.is_late()) {
        ask(&record.playing, .{ .audio_output = true, .dma = true }, .{ .audio_output = true, .dma = true }, get_us() + 5_000);
    }
    const has_played = ok(Audio.flush(100_000)) and Audio.status().pauses == 0;
    const has_stopped = ok(Audio.stop());
    record.playing.ms = self_test.narrow(u16, (get_us() - start) / 1_000);
    ask_once(&record.silent, .{ .audio_output = true });
    return ok(Audio.deinit()) and has_started and has_played and has_stopped and record.playing.passes() and record.silent.passes();
}

fn works_with_infrared() bool {
    const work = &record.infrared;
    if (!ok(Transmitter.init())) return false;
    const start = get_us();
    const has_started = ok(Transmitter.send(&units));
    var has_ended = false;
    while (has_started and !has_ended and !standby.is_late()) {
        ask(work, .{ .infrared = true }, .{ .infrared = true, .dma = true }, get_us() + 5_000);
        has_ended = if (Transmitter.wait(0)) |_| true else |err| if (err == error.Timeout) false else return ok(@as(@TypeOf(err)!void, err));
    }
    const us = get_us() - start;
    work.ms = self_test.narrow(u16, us / 1_000);
    // The frame needs its time, whatever sleeps.
    return ok(Transmitter.deinit()) and has_ended and us >= (units.len - 1) * 560 and work.passes();
}
