//! Watches the data pin of the Circuit Playground Express's NeoPixels, and lends their SERCOM to an SPI bus
//! and a UART between frames. See README.md for the checks and the record. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const hal = microzig.hal;
const board = microzig.board;
const p = microzig.chip.peripherals;
const Color = hal.ws2812.Color;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{
        .HardFault = self_test.hard_fault,
        .DMAC = .{ .c = hal.dmac.interrupt },
        .SERCOM5 = .{ .c = Pad_UART.interrupt },
        .USB = self_test.usb_interrupt,
    },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u4) {
    low_at_rest,
    bits,
    bit_times,
    no_other_pulse,
    no_pull_up,
    sharing,
    ownership,
    masked,
    restart,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    low_at_rest,
    bits,
    no_other_pulse,
    no_pull_up,
    sharing,
    ownership,
    masked,
    restart,
    record,
    blink,
};

fn enter(step: Step) void {
    self_test.enter(step);
}

const led_count = 10;
const bit_count = 24 * led_count;
const Pixels = hal.ws2812.Ws2812(.{ .sercom = 5, .data = board.neopixels, .led_count = led_count });

/// Other drivers on the SERCOM of the LEDs. Nothing is connected to the pads, so the I2C bus has no
/// pull-ups, and the others read back what they send.
const PadBus = hal.i2c.Bus(.{ .sercom = 5, .sda = board.i2c_sda, .scl = board.i2c_scl });
const Pad_SPI = hal.spi.Bus(.{
    .sercom = 5,
    .sck = board.i2c_scl,
    .mosi = board.i2c_sda,
    .miso = board.i2c_sda,
    .rate_hz = 4_000_000,
});
const Pad_UART = hal.uart.Port(.{ .sercom = 5, .tx = board.i2c_sda, .rx = board.i2c_sda, .baud = 460_800 });

const magic = 0x3132504e; // "NP21"

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// CPU cycles of the samples of the first frame, and their number.
    sample_cycles: u32 = 0,
    samples: u32 = 0,
    /// Averages in 1/16 of a CPU cycle: the high time for a 0 and for a 1, and the time from one bit to the
    /// next.
    high_0: u32 = 0,
    high_1: u32 = 0,
    bit_time: u32 = 0,
    /// Pulses and wrong bits of the first frame that failed, or of the first frame.
    pulses: u32 = 0,
    wrong_bits: u32 = 0,
    /// Of the SERCOM's output after a frame, while the pin still belongs to it.
    idle_level: u32 = not_measured,
    /// Samples from one pulse to the next, over all frames.
    shortest_period: u32 = std.math.maxInt(u32),
    longest_period: u32 = 0,
    /// Frames without a pulse outside the colors, among those whose end the driver's handler saw in time.
    quiet_frames: u32 = 0,
    /// `Code` of each result.
    pad_init: u32 = @backingInt(Code.not_run),
    spi_init: u32 = @backingInt(Code.not_run),
    transfer_during_frame: u32 = @backingInt(Code.not_run),
    /// Transfers with the right bytes, and frames with the right bits, while both took turns.
    transfers: u32 = 0,
    shared_frames: u32 = 0,
    pad_init_during_frame: u32 = @backingInt(Code.not_run),
    uart_init_during_frame: u32 = @backingInt(Code.not_run),
    write_during_uart: u32 = @backingInt(Code.not_run),
    /// CPU cycles of an `init` of the I2C bus during a frame.
    pad_init_cycles: u32 = 0,
    /// CPU cycles of a short SPI transfer, after a frame and after another transfer.
    transfer_after_frame: u32 = 0,
    transfer_after_transfer: u32 = 0,
    /// CPU cycles of a `write` that does not have to wait, after a transfer and after another frame.
    write_after_transfer: u32 = 0,
    write_after_frame: u32 = 0,
    /// CPU cycles from the end of a `flush` to that of the next `write`.
    next_frame: u32 = 0,
    first_error: u32 = 0,
    reserved: [16]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

const not_measured = 0xff;

const Code = enum(u32) {
    ok,
    Busy,
    DmaFailed,
    Timeout,
    TooManyLeds,
    NoChannel,
    NoPullUp,
    BusStuck,
    Overrun,
    NotConnected,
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
    note_error(code);
    return code == 0;
}

fn note_error(code: u32) void {
    if (record.first_error == 0) record.first_error = code;
}

pub fn init() void {
    self_test.init(.{ .name = "neopixel", .magic = magic, .console = .windows });
}

pub fn main() void {
    enter(.low_at_rest);
    self_test.region.erase_row(self_test.row) catch {};
    run();
    // For the eye: red, green, blue and white in turn, while the red LED blinks the result.
    Pixels.write(&.{ red, green, blue, white, red, green, blue, white, red, green }) catch {};
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

const red: Color = .{ .r = 8, .g = 0, .b = 0 };
const green: Color = .{ .r = 0, .g = 8, .b = 0 };
const blue: Color = .{ .r = 0, .g = 0, .b = 8 };
const white: Color = .{ .r = 6, .g = 6, .b = 6 };

fn run() void {
    if (!ok(Pixels.init())) return mark(.low_at_rest, false);
    // Without this the CPU's own port can read old levels (DS 23.6.2.2 and "CPU Local Bus").
    port.CTRL.write(.{ .SAMPLING = port.CTRL.read().SAMPLING | @as(u32, 1) << board.neopixels.number });
    mark(.low_at_rest, board.neopixels.read() == 0);

    enter(.bits);
    const first = shows(0, .held);
    record.samples = samples.len;
    record.sample_cycles = capture_cycles;
    mark(.bit_times, first and bit_times_fit());
    mark(.bits, first and for (1..16) |seed| {
        if (!shows(seed, .held)) break false;
    } else true);
    record.idle_level = samples[samples.len - 1] >> pin_bit;
    enter(.no_other_pulse);
    mark(.no_other_pulse, pulses_only_for_colors());

    enter(.no_pull_up);
    record.pad_init = code_of(PadBus.init());
    mark(.no_pull_up, record.pad_init == @backingInt(Code.NoPullUp));
    enter(.sharing);
    mark(.sharing, shares_the_sercom());
    enter(.ownership);
    mark(.ownership, leaves_the_sercom_to_a_uart());
    enter(.masked);
    mark(.masked, shows_two_frames_with_interrupts_masked());
    enter(.restart);
    mark(.restart, starts_again());
}

const port = &p.PORT.GROUP[@backingInt(board.neopixels.port)];
const pin_byte = board.neopixels.number / 8;
const pin_bit = board.neopixels.number % 8;

/// The input levels of eight pins, from the leading zeros of a frame until about 40 us after its end.
var samples: [samples_in_block * 450]u8 = undefined;
const samples_in_block = 12;
var capture_cycles: u32 = 0;

/// A sample takes 3 CPU cycles, and each block 4 more. A high time is a multiple of 8 cycles, and 40 cycles
/// for each block shift the samples by all multiples of 8 in a bit of 64. So the average number of samples
/// in a high time does not depend on where the first one is. In RAM, because the flash has wait states.
noinline fn capture() linksection(".ram_text") callconv(.c) void {
    var next: [*]u8 = &samples;
    var level: u32 = undefined;
    asm volatile (
        \\1:
        \\.irp offset, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
        \\  ldrb %[level], [%[input]]
        \\  strb %[level], [%[next], #\offset]
        \\.endr
        \\  adds %[next], #12
        \\  cmp %[next], %[end]
        \\  blo 1b
        : [level] "=&l" (level),
          [next] "+l" (next),
        : [input] "l" (@intFromPtr(&p.PORT_IOBUS.GROUP[@backingInt(board.neopixels.port)].IN) + pin_byte),
          [end] "l" (next + samples.len),
        : .{ .memory = true, .cpsr = true });
}

/// Different for each seed, and the first and the last bit are 1.
fn pattern(seed: usize) [led_count]Color {
    var colors: [led_count]Color = undefined;
    for (&colors, 0..) |*color, i| {
        const n: u8 = @truncate(seed * 29 + i * 7);
        color.* = .{ .r = n & 0x3f, .g = n *% 5 & 0x1f, .b = n *% 3 & 0x2f };
    }
    colors[0].g |= 0x80;
    colors[led_count - 1].b |= 0x01;
    return colors;
}

var frame_failed = false;

/// Writes a frame and reads all of its bits back from the pin.
fn shows(seed: usize, interrupt: Interrupt) bool {
    const window = self_test.quiet();
    defer window.end();
    const colors = pattern(seed);
    if (!capture_frame(&colors, interrupt)) return false;
    const taken_back = port.PINCFG[board.neopixels.number].read().PMUXEN == 0;
    if (!ok(Pixels.flush())) return false;
    const seen = decode(&colors);
    record.shortest_period = @min(record.shortest_period, seen.shortest_period);
    record.longest_period = @max(record.longest_period, seen.longest_period);
    const passed = seen.pulses == bit_count and seen.wrong_bits == 0 and
        // 64 cycles, with one or two of the gaps between blocks, and the steps of a sample at both ends.
        seen.shortest_period >= 17 and seen.longest_period <= 21 and switch (interrupt) {
        // The output can go high after the frame.
        .held => true,
        .on_time => taken_back and !seen.ends_high,
    };
    if (record.pulses == 0 or (!passed and !frame_failed)) {
        record.pulses = seen.pulses + @intFromBool(seen.ends_high);
        record.wrong_bits = seen.wrong_bits;
    }
    if (!passed) frame_failed = true;
    if (passed and interrupt == .on_time) record.quiet_frames += 1;
    if (seed == 0 and interrupt == .held) take_times(seen);
    return passed;
}

/// Whether the driver sees the end of the frame before the capture ends.
const Interrupt = enum { held, on_time };

/// The colors begin three bytes after the pin is attached, enough to get from there to the first sample.
fn capture_frame(colors: *const [led_count]Color, interrupt: Interrupt) bool {
    if (interrupt == .held) {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return write_and_capture(colors);
    }
    if (!ok(Pixels.flush())) return false;
    // A SysTick interrupt between two samples could hide a pulse. The latch time and the frame take less
    // than this.
    while (self_test.cycle_counter() < 100_000) {}
    return write_and_capture(colors);
}

fn write_and_capture(colors: *const [led_count]Color) bool {
    if (!ok(Pixels.write(colors))) return false;
    const start = self_test.cycle_counter();
    capture();
    capture_cycles = self_test.cycles_since(start);
    return true;
}

const Seen = struct {
    pulses: u32 = 0,
    wrong_bits: u32 = 0,
    /// After the last pulse.
    ends_high: bool = false,
    /// Samples from one rise to the next.
    shortest_period: u32 = std.math.maxInt(u32),
    longest_period: u32 = 0,
    /// Samples at high level, and pulses, for bits that are 0 and 1.
    high: [2]u32 = @splat(0),
    count: [2]u32 = @splat(0),
    first_rise: u32 = 0,
    last_rise: u32 = 0,
};

fn decode(colors: *const [led_count]Color) Seen {
    var seen: Seen = .{};
    var rise: u32 = 0;
    var was_high = false;
    for (&samples, 0..) |sample, i| {
        const is_high = sample >> pin_bit & 1 != 0;
        defer was_high = is_high;
        if (is_high and !was_high) {
            rise = @intCast(i);
            if (seen.pulses > 0 and seen.pulses < bit_count) {
                seen.shortest_period = @min(seen.shortest_period, rise - seen.last_rise);
                seen.longest_period = @max(seen.longest_period, rise - seen.last_rise);
            }
        }
        if (!is_high and was_high) {
            defer seen.pulses += 1;
            if (seen.pulses >= bit_count) continue;
            const length: u32 = @intCast(i - rise);
            if (seen.pulses == 0) seen.first_rise = rise;
            seen.last_rise = rise;
            // 16 and 32 cycles, with at most one of the gaps between blocks, and a cycle or two when the DMAC
            // has the RAM.
            const bit: u1 = switch (length) {
                3...6 => 0,
                8...11 => 1,
                else => {
                    seen.wrong_bits += 1;
                    continue;
                },
            };
            if (bit != bit_of(colors, seen.pulses)) seen.wrong_bits += 1;
            seen.high[bit] += length;
            seen.count[bit] += 1;
        }
    }
    seen.ends_high = was_high;
    return seen;
}

fn bit_of(colors: *const [led_count]Color, index: u32) u1 {
    const color = colors[index / 24];
    const word = @as(u24, color.g) << 16 | @as(u24, color.r) << 8 | color.b;
    return @truncate(word >> @intCast(23 - index % 24));
}

fn take_times(seen: Seen) void {
    if (seen.pulses < bit_count or seen.count[0] == 0 or seen.count[1] == 0) return;
    record.high_0 = cycles_of(seen.high[0], seen.count[0]);
    record.high_1 = cycles_of(seen.high[1], seen.count[1]);
    record.bit_time = cycles_of(seen.last_rise - seen.first_rise, bit_count - 1);
}

/// The average of `count` times, in 1/16 of a CPU cycle.
fn cycles_of(sample_count: u32, count: u32) u32 {
    return @intCast(16 * @as(u64, sample_count) * capture_cycles / (samples.len * count));
}

/// The SERCOM divides the CPU clock, so only the measurement has an error.
fn bit_times_fit() bool {
    return is_near(record.high_0, 16 * 16, 10) and
        is_near(record.high_1, 16 * 32, 10) and
        is_near(record.bit_time, 16 * 64, 2);
}

fn is_near(value: u32, nominal: u32, percent: u32) bool {
    return value >= nominal - nominal * percent / 100 and value <= nominal + nominal * percent / 100;
}

/// The handler takes the pin back before the output goes to its idle level. The samples show the pin until
/// long after that, but not while the CPU runs the driver's code that attaches and detaches it.
fn pulses_only_for_colors() bool {
    for (0..32) |seed| {
        if (!shows(seed, .on_time)) return false;
    }
    return true;
}

const rounds = 32;
var sent: [32]u8 = undefined;
var received: [32]u8 = undefined;

/// Bytes that differ from round to round, with lengths below and above the DMA threshold.
fn transfer(seed: usize) hal.spi.Error!void {
    const length = length_of(seed);
    fill(seed);
    try Pad_SPI.transceive(sent[0..length], received[0..length]);
}

fn length_of(seed: usize) usize {
    return if (seed % 2 == 0) 8 else sent.len;
}

fn transfer_loops_back(seed: usize) bool {
    if (!ok(transfer(seed))) return false;
    const length = length_of(seed);
    return std.mem.eql(u8, sent[0..length], received[0..length]);
}

fn fill(seed: usize) void {
    for (&sent, &received, 0..) |*out, *in, i| {
        out.* = @truncate(seed * 31 + i * 7 + 1);
        in.* = ~out.*;
    }
}

fn shares_the_sercom() bool {
    const window = self_test.quiet();
    defer window.end();
    record.spi_init = code_of(Pad_SPI.init());
    if (record.spi_init != 0) return false;
    defer Pad_SPI.deinit();
    for (0..rounds) |seed| {
        if (!ok(Pixels.write(&pattern(seed)))) return false;
        record.transfer_during_frame = code_of(transfer(seed));
        if (record.transfer_during_frame != @backingInt(Code.Busy)) return false;
        if (!ok(Pixels.flush())) return false;
        if (transfer_loops_back(seed)) record.transfers += 1;
        if (shows(seed, .on_time)) record.shared_frames += 1;
    }
    // The I2C bus waits for the end of the frame, on the pins of the SPI bus.
    if (!ok(Pixels.write(&pattern(0)))) return false;
    const start = hal.time.get_ticks();
    record.pad_init_during_frame = code_of(PadBus.init());
    record.pad_init_cycles = @truncate(hal.time.get_ticks() - start);
    const frame_is_done = ok(Pixels.flush());
    const works = transfer_loops_back(1) and shows(1, .on_time);
    measure_turns();
    // The end of `flush` comes a little after that of the frame.
    const latch = hal.clocks.main_hz / 1_000_000 * 290;
    return record.transfers == rounds and record.shared_frames == rounds and
        record.pad_init_during_frame == @backingInt(Code.NoPullUp) and frame_is_done and works and
        record.next_frame >= latch;
}

fn measure_turns() void {
    const colors = pattern(0);
    _ = ok(transfer(0));
    hal.time.sleep_us(400);
    record.write_after_transfer = cycles(Pixels.write, .{&colors});
    _ = ok(Pixels.flush());
    record.next_frame = cycles(Pixels.write, .{&colors});
    _ = ok(Pixels.flush());
    hal.time.sleep_us(400);
    record.write_after_frame = cycles(Pixels.write, .{&colors});
    _ = ok(Pixels.flush());
    record.transfer_after_frame = cycles(transfer, .{0});
    record.transfer_after_transfer = cycles(transfer, .{0});
}

fn cycles(comptime function: anytype, arguments: anytype) u32 {
    const start = hal.time.get_ticks();
    const result = @call(.auto, function, arguments);
    const end = hal.time.get_ticks();
    _ = ok(result);
    return @truncate(end - start);
}

/// A UART holds the SERCOM until its `deinit`.
fn leaves_the_sercom_to_a_uart() bool {
    const window = self_test.quiet();
    defer window.end();
    if (!ok(Pixels.write(&pattern(1)))) return false;
    const during_frame = Pad_UART.init();
    record.uart_init_during_frame = code_of(during_frame);
    if (during_frame) |_| Pad_UART.deinit() else |_| {}
    if (!ok(Pixels.flush()) or !ok(Pad_UART.init())) return false;
    const works = uart_goes_on();
    Pad_UART.deinit();
    return record.uart_init_during_frame == @backingInt(Code.Busy) and works and
        record.write_during_uart == @backingInt(Code.Busy) and shows(1, .on_time);
}

/// `write` tries to send a frame while the bytes of the UART are on their way.
fn uart_goes_on() bool {
    fill(3);
    const written = Pad_UART.write(&sent, null);
    record.write_during_uart = code_of(Pixels.write(&pattern(1)));
    if (!ok(written) or written catch 0 != sent.len) return false;
    var count: usize = 0;
    while (count < received.len) {
        const result = Pad_UART.read(received[count..], 10_000);
        if (!ok(result)) return false;
        count += result catch unreachable;
    }
    return std.meta.eql(Pad_UART.take_errors(), .{}) and std.mem.eql(u8, &sent, &received);
}

fn shows_two_frames_with_interrupts_masked() bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return shows(2, .held) and shows(3, .held) and board.neopixels.read() == 0;
}

fn starts_again() bool {
    if (!ok(Pixels.write(&pattern(4)))) return false;
    Pixels.deinit();
    const low = board.neopixels.read() == 0;
    return ok(Pixels.init()) and low and board.neopixels.read() == 0 and shows(5, .on_time);
}
