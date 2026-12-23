//! No-wire SPI qualification on the Waveshare ESP32-S31-Zero. Each GPSPI
//! master takes GPIO35 as SCK and GPIO54 as both MOSI output and MISO input
//! (schematic page 1: pads outside the USB, SPI flash and strapping nets),
//! with the pad's pull-up on. The check proves matrix routing, the SCK idle
//! level of every mode, full-duplex loopback in modes 0–3 at 1 MHz across
//! the 64-byte chunk boundary, LSB-first loopback, the `SPI_Device`
//! adapter, a read that sees the idle-high MOSI line, a stop that lets the
//! shifting chunk finish, and refusal of unsupported lanes and invalid
//! lengths. It cannot prove CS timing, an external device's sampling,
//! high-speed pad timing or multi-line operation. Every pad register is
//! restored.
const microzig = @import("microzig");
const hal = microzig.hal;
const spi = hal.spi;
const systimer = hal.systimer;

const sck = hal.gpio.num(35);
const data = hal.gpio.num(54);
const frequency = 1_000_000;
/// Lengths below, at and across the 64-byte CPU buffer.
const lengths = [_]usize{ 1, 4, 63, 64, 65, 200 };

pub const Result = struct {
    passed: bool = false,
    /// First step that failed, or "done".
    stage: []const u8 = "off",
    instance: []const u8 = "-",
    /// Error or outcome seen at `stage`.
    seen: []const u8 = "-",
    mode: u2 = 0,
    length: usize = 0,
    /// First mismatching byte: its index, the byte sent and the byte read.
    index: usize = 0,
    expected: u8 = 0,
    got: u8 = 0,
    /// Bytes a stopped 200-byte transfer completed.
    stopped: usize = 0,
    raw: u32 = 0,
    cmd: u32 = 0,
    chunks: u32 = 0,
    clock: u32 = 0,
    clk_gate: u32 = 0,
    sck_level: u1 = 0,
};

var bus: spi.Bus = .{};
var tx: [200]u8 = undefined;
var rx: [200]u8 = undefined;

const Pads = struct { mux: [2]u32, pin: [2]u32, out_sel: [2]u32, enable: u32, out: u32, in_sel: [2]u32 };
const pad_bits: u32 = (1 << (35 - 32)) | (1 << (54 - 32));

fn save_pads() Pads {
    const p = microzig.chip.peripherals;
    var saved: Pads = undefined;
    saved.mux = .{ p.IO_MUX.GPIO35.raw, p.IO_MUX.GPIO54.raw };
    saved.pin = .{ p.GPIO.PIN35.raw, p.GPIO.PIN54.raw };
    saved.out_sel = .{ p.GPIO.FUNC35_OUT_SEL_CFG.raw, p.GPIO.FUNC54_OUT_SEL_CFG.raw };
    saved.enable = p.GPIO.ENABLE1.raw & pad_bits;
    saved.out = p.GPIO.OUT1.raw & pad_bits;
    saved.in_sel = .{ p.GPIO.FUNC48_IN_SEL_CFG.raw, p.GPIO.FUNC54_IN_SEL_CFG.raw };
    return saved;
}

fn restore_pads(saved: Pads) void {
    const p = microzig.chip.peripherals;
    p.GPIO.FUNC48_IN_SEL_CFG.write_raw(saved.in_sel[0]);
    p.GPIO.FUNC54_IN_SEL_CFG.write_raw(saved.in_sel[1]);
    p.GPIO.FUNC35_OUT_SEL_CFG.write_raw(saved.out_sel[0]);
    p.GPIO.FUNC54_OUT_SEL_CFG.write_raw(saved.out_sel[1]);
    p.GPIO.OUT1_W1TS.write_raw(saved.out);
    p.GPIO.OUT1_W1TC.write_raw(pad_bits & ~saved.out);
    p.GPIO.ENABLE1_W1TS.write_raw(saved.enable);
    p.GPIO.ENABLE1_W1TC.write_raw(pad_bits & ~saved.enable);
    p.GPIO.PIN35.write_raw(saved.pin[0]);
    p.GPIO.PIN54.write_raw(saved.pin[1]);
    p.IO_MUX.GPIO35.write_raw(saved.mux[0]);
    p.IO_MUX.GPIO54.write_raw(saved.mux[1]);
}

/// Wait until SCK reads `level`: at most 2 ms and 100000 reads.
fn wait_sck(level: u1) bool {
    const start = systimer.unit(0).try_read() catch return false;
    const limit = 2_000 * systimer.ticks_per_us();
    var reads: u32 = 0;
    while (reads < 100_000) : (reads += 1) {
        if (sck.read() == level) return true;
        const now = systimer.unit(0).try_read() catch return false;
        if (now -% start >= limit) return false;
    }
    return false;
}

/// Matrix readback (Matrix:103–147): SCK and MOSI outputs, MISO input.
fn routed(instance: spi.Instance) bool {
    const p = microzig.chip.peripherals;
    const sck_signal: u32, const mosi_signal: u32 = switch (instance) {
        .spi2 => .{ 53, 55 },
        .spi3 => .{ 47, 49 },
    };
    const miso_in = switch (instance) {
        .spi2 => selects(p.GPIO.FUNC54_IN_SEL_CFG.read(), 54),
        .spi3 => selects(p.GPIO.FUNC48_IN_SEL_CFG.read(), 54),
    };
    return p.GPIO.FUNC35_OUT_SEL_CFG.read().FUNC_OUT_SEL == sck_signal and
        p.GPIO.FUNC54_OUT_SEL_CFG.read().FUNC_OUT_SEL == mosi_signal and
        miso_in;
}

fn selects(input: anytype, pad: u32) bool {
    return input.FUNC_IN_SEL == pad and input.SIG_IN_SEL == 1;
}

fn capture(result: *Result) void {
    const snapshot = bus.diagnostics() catch return;
    result.raw = snapshot.raw;
    result.cmd = snapshot.cmd;
    result.chunks = snapshot.chunks;
    result.clock = snapshot.clock;
    result.clk_gate = snapshot.clk_gate;
    result.sck_level = sck.read();
}

fn fail(result: *Result, stage: []const u8, seen: []const u8) bool {
    result.stage = stage;
    result.seen = seen;
    capture(result);
    return false;
}

/// Expect `expected` from `outcome`; on any other result record it.
fn expect(result: *Result, comptime stage: []const u8, outcome: anytype, comptime expected: anyerror) bool {
    if (outcome) |_| {
        return fail(result, stage, "success");
    } else |err| {
        if (err == expected) return true;
        return fail(result, stage, @errorName(err));
    }
}

fn fill(seed: usize) void {
    for (&tx, 0..) |*byte, index| byte.* = @truncate((index * 37 + seed * 11) ^ 0xa5);
}

/// Compare `rx` against `want` over `len` bytes; record the first mismatch.
fn compare(result: *Result, comptime stage: []const u8, want: []const u8) bool {
    for (want, rx[0..want.len], 0..) |sent, read, index| {
        if (sent != read) {
            result.index = index;
            result.expected = sent;
            result.got = read;
            return fail(result, stage, "mismatch");
        }
    }
    return true;
}

fn run_instance(result: *Result, instance: spi.Instance) bool {
    result.instance = @tagName(instance);
    bus.claim(instance, .{ .frequency = frequency }) catch |err| return fail(result, "claim", @errorName(err));
    const passed = run_claimed(result, instance);
    // A failed step may leave the bus in fault: recover once so the lease
    // and controller are released for the checks that follow.
    bus.deinit() catch {
        bus.recover() catch |err| return if (passed) fail(result, "recover", @errorName(err)) else false;
        _ = bus.poll() catch |err| return if (passed) fail(result, "poll", @errorName(err)) else false;
        bus.deinit() catch |err| return if (passed) fail(result, "deinit", @errorName(err)) else false;
    };
    return passed;
}

fn run_claimed(result: *Result, instance: spi.Instance) bool {
    bus.connect_pins(.{ .sck = sck, .mosi = data, .miso = data }) catch |err| return fail(result, "pins", @errorName(err));
    data.set_pull(.up);
    if (!routed(instance)) return fail(result, "routing", "readback");
    const handle = bus.handle();

    for ([_]spi.Mode{ .mode0, .mode1, .mode2, .mode3 }) |mode| {
        result.mode = @backingInt(mode);
        bus.configure(.{ .frequency = frequency, .mode = mode }) catch |err| return fail(result, "configure", @errorName(err));
        // CPOL: modes 2 and 3 idle high (spi_ll.h:630-645).
        const idle: u1 = if (mode == .mode2 or mode == .mode3) 1 else 0;
        if (!wait_sck(idle)) return fail(result, "sck_idle", if (idle == 1) "low" else "high");
        for (lengths) |len| {
            result.length = len;
            fill(len + result.mode);
            @memset(&rx, 0);
            handle.transceive_blocking(tx[0..len], rx[0..len]) catch |err| return fail(result, "loopback", @errorName(err));
            if (!compare(result, "loopback", tx[0..len])) return false;
        }
        if (!wait_sck(idle)) return fail(result, "sck_after", if (idle == 1) "low" else "high");
    }

    // LSB-first on both directions still loops back unchanged.
    result.mode = 0;
    result.length = 65;
    bus.configure(.{ .frequency = frequency, .bit_order = .lsb_first }) catch |err| return fail(result, "lsb_configure", @errorName(err));
    fill(3);
    @memset(&rx, 0);
    handle.transceive_blocking(tx[0..65], rx[0..65]) catch |err| return fail(result, "lsb", @errorName(err));
    if (!compare(result, "lsb", tx[0..65])) return false;
    bus.configure(.{ .frequency = frequency }) catch |err| return fail(result, "msb_configure", @errorName(err));

    // The portable adapter over the same handle; no chip select.
    var device = hal.drivers.SPI_Device.init(handle, .single_two_wires, null);
    const datagram = device.datagram_device();
    datagram.write(tx[0..65]) catch |err| return fail(result, "device_write", @errorName(err));
    datagram.writev(&.{ tx[0..10], tx[10..80] }) catch |err| return fail(result, "device_writev", @errorName(err));
    // SSD1306 and SH1106 submit an empty preamble over SPI.
    datagram.writev(&.{ &.{}, &.{0x8d}, &.{0x14} }) catch |err| return fail(result, "ssd1306_command", @errorName(err));
    datagram.writev(&.{ &.{}, &.{0xae}, &.{} }) catch |err| return fail(result, "sh1106_command", @errorName(err));
    // A read drives no MOSI data: the line idles high (D_POL = 1,
    // spi_ll.h:936-943) and the pull-up holds it.
    result.length = 70;
    @memset(&rx, 0);
    const read = datagram.readv(&.{ rx[0..5], rx[5..70] }) catch |err| return fail(result, "device_read", @errorName(err));
    if (read != 70) return fail(result, "device_read", "short");
    const ones: [70]u8 = @splat(0xff);
    if (!compare(result, "idle_read", &ones)) return false;

    // Refusals: lanes, mismatched duplex lengths, an empty transfer, a rate
    // the dividers cannot reach.
    if (!expect(result, "quad", handle.write_blocking(tx[0..4], .quad), error.Unsupported)) return false;
    if (!expect(result, "one_wire", handle.write_blocking(tx[0..4], .single_one_wire), error.Unsupported)) return false;
    if (!expect(result, "mismatch", handle.transceive_blocking(tx[0..3], rx[0..4]), error.IoError)) return false;
    if (!expect(result, "lengths", bus.transfer(&.{tx[0..3]}, &.{rx[0..4]}), error.InvalidLength)) return false;
    if (!expect(result, "empty", bus.transfer(&.{}, &.{}), error.InvalidLength)) return false;
    if (!expect(result, "rate", bus.configure(.{ .frequency = 1_000 }), error.InvalidConfig)) return false;

    // Stop: cancel while the first chunk of a 200-byte transfer shifts
    // (CMD.USR reads 1), so exactly that chunk completes.
    result.length = 200;
    fill(9);
    const generation = bus.transfer(&.{tx[0..200]}, &.{rx[0..200]}) catch |err| return fail(result, "stop_start", @errorName(err));
    const shifting = (bus.diagnostics() catch return fail(result, "stop_window", "diagnostics")).cmd & (1 << 24) != 0;
    bus.stop(10_000, 1_000_000) catch |err| return fail(result, "stop", @errorName(err));
    if (!expect(result, "empty_while_pending", bus.transfer(&.{}, &.{}), error.Busy)) return false;
    if (!expect(result, "unequal_while_pending", bus.transfer(&.{tx[0..3]}, &.{rx[0..4]}), error.Busy)) return false;
    const stopped = (bus.poll() catch |err| return fail(result, "stop_poll", @errorName(err))) orelse return fail(result, "stop_poll", "none");
    result.stopped = stopped.transferred;
    if (!shifting) return fail(result, "stop_window", "idle");
    if (stopped.generation != generation or stopped.outcome != .stopped) return fail(result, "stop_outcome", @tagName(stopped.outcome));
    if (stopped.transferred != 64) return fail(result, "stop_bytes", "count");
    if (!compare(result, "stop_data", tx[0..64])) return false;

    // The bus still works after the stop.
    result.length = 65;
    fill(5);
    @memset(&rx, 0);
    handle.transceive_blocking(tx[0..65], rx[0..65]) catch |err| return fail(result, "after", @errorName(err));
    if (!compare(result, "after", tx[0..65])) return false;
    return true;
}

pub fn run() Result {
    var result: Result = .{};
    const saved = save_pads();
    defer restore_pads(saved);
    for ([_]spi.Instance{ .spi2, .spi3 }) |instance| {
        if (!run_instance(&result, instance)) return result;
    }
    result.stage = "done";
    result.passed = true;
    return result;
}
