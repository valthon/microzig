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

// --- spi_dma_loopback ------------------------------------------------------

/// Lengths across the CPU buffer (64) and the 4092-byte descriptor.
const dma_lengths = [_]usize{ 1, 63, 64, 65, 4092, 4093, 8185 };
const dma_max = 8185;

pub const DMA_Result = struct {
    passed: bool = false,
    stage: []const u8 = "off",
    instance: []const u8 = "-",
    seen: []const u8 = "-",
    length: usize = 0,
    index: usize = 0,
    expected: u8 = 0,
    got: u8 = 0,
    /// Bus outcome and the last observed channel outcomes.
    outcome: []const u8 = "-",
    tx_outcome: []const u8 = "-",
    rx_outcome: []const u8 = "-",
    transferred: usize = 0,
    raw: u32 = 0,
    cmd: u32 = 0,
    dma_conf: u32 = 0,
};

// Statics: DMA SRAM (0x2f000000..0x2f07ffff), retained if a stop fails.
var other_bus: spi.Bus = .{};
const guard_byte = 0xa5;
const guard_len = 4;
var dma_tx: [dma_max]u8 align(4) = undefined;
var dma_rx: [dma_max + guard_len]u8 align(4) = undefined;
var dma_output: [3]spi.DMA_Descriptor = undefined;
var dma_input: [3]spi.DMA_Descriptor = undefined;
/// Constant data stays in flash, which DMA must refuse.
const flash_bytes: [16]u8 = @splat(0x5a);

fn dma_capture(result: *DMA_Result) void {
    const snapshot = bus.diagnostics() catch return;
    result.raw = snapshot.raw;
    result.cmd = snapshot.cmd;
    result.dma_conf = snapshot.dma_conf;
    if (snapshot.dma_tx) |completion| result.tx_outcome = @tagName(completion.outcome);
    if (snapshot.dma_rx) |completion| result.rx_outcome = @tagName(completion.outcome);
}

fn dma_fail(result: *DMA_Result, stage: []const u8, seen: []const u8) bool {
    result.stage = stage;
    result.seen = seen;
    dma_capture(result);
    return false;
}

fn dma_expect(result: *DMA_Result, comptime stage: []const u8, outcome: anytype, comptime expected: anyerror) bool {
    if (outcome) |_| {
        return dma_fail(result, stage, "success");
    } else |err| {
        if (err == expected) return true;
        return dma_fail(result, stage, @errorName(err));
    }
}

/// Twice the wire time at 1 MHz (8 µs a byte) plus 10 ms.
fn wire_budget_us(len: usize) u32 {
    return @intCast(16 * len + 10_000);
}

/// Wait for the transfer's terminal, bounded by `wire_budget_us` and by
/// iterations; a fault is reported, never waited out.
fn wait_dma(result: *DMA_Result, comptime stage: []const u8, len: usize) ?spi.Completion {
    const start = systimer.unit(0).try_read() catch {
        _ = dma_fail(result, stage, "systimer");
        return null;
    };
    const limit = @as(u64, wire_budget_us(len)) * systimer.ticks_per_us();
    var polls: u32 = 0;
    while (polls < 5_000_000) : (polls += 1) {
        const phase = bus.status() catch |err| {
            _ = dma_fail(result, stage, @errorName(err));
            return null;
        };
        if (phase == .fault) {
            _ = dma_fail(result, stage, "fault");
            return null;
        }
        const observed = bus.poll() catch |err| {
            _ = dma_fail(result, stage, @errorName(err));
            return null;
        };
        const now = systimer.unit(0).try_read() catch break;
        if (now -% start >= limit) break;
        if (observed) |completion| {
            result.outcome = @tagName(completion.outcome);
            result.transferred = completion.transferred;
            return completion;
        }
    }
    _ = dma_fail(result, stage, "deadline");
    return null;
}

fn dma_fill(seed: usize) void {
    for (&dma_tx, 0..) |*byte, index| byte.* = @truncate((index * 29 + seed * 7) ^ 0x3c);
}

fn dma_compare(result: *DMA_Result, comptime stage: []const u8, want: []const u8) bool {
    for (want, dma_rx[0..want.len], 0..) |sent, read, index| {
        if (sent != read) {
            result.index = index;
            result.expected = sent;
            result.got = read;
            return dma_fail(result, stage, "mismatch");
        }
    }
    return dma_guard(result, want.len);
}

fn dma_guard(result: *DMA_Result, len: usize) bool {
    for (dma_rx[len..][0..guard_len], len..) |got, index| {
        if (got != guard_byte) {
            result.index = index;
            result.expected = guard_byte;
            result.got = got;
            return dma_fail(result, "rx_guard", "overwritten");
        }
    }
    return true;
}

/// One full-duplex DMA transaction of `len` bytes, data compared.
fn dma_loopback(result: *DMA_Result, comptime stage: []const u8, len: usize, seed: usize) bool {
    result.length = len;
    dma_fill(seed);
    @memset(&dma_rx, guard_byte);
    const generation = bus.transfer_dma(dma_tx[0..len], dma_rx[0..len], &dma_output, &dma_input, wire_budget_us(len), 5_000_000) catch |err| return dma_fail(result, stage, @errorName(err));
    const completion = wait_dma(result, stage, len) orelse return false;
    if (completion.generation != generation or completion.outcome != .done) return dma_fail(result, stage, "outcome");
    if (completion.transferred != len) return dma_fail(result, stage, "count");
    return dma_compare(result, stage, dma_tx[0..len]);
}

fn run_dma_instance(result: *DMA_Result, instance: spi.Instance) bool {
    result.instance = @tagName(instance);
    bus.claim(instance, .{ .frequency = frequency }) catch |err| return dma_fail(result, "claim", @errorName(err));
    const passed = run_dma_claimed(result, instance);
    var released = true;
    bus.deinit() catch {
        bus.recover() catch {};
        _ = bus.poll() catch {};
        bus.deinit() catch {
            released = false;
        };
    };
    // Static storage keeps any loan whose cleanup could not prove idle.
    if (!released) return if (passed) dma_fail(result, "cleanup_retained", "deinit") else false;
    return passed;
}

fn run_dma_claimed(result: *DMA_Result, instance: spi.Instance) bool {
    bus.connect_pins(.{ .sck = sck, .mosi = data, .miso = data }) catch |err| return dma_fail(result, "pins", @errorName(err));
    data.set_pull(.up);
    if (!routed(instance)) return dma_fail(result, "routing", "readback");
    if (!dma_expect(result, "unattached", bus.transfer_dma(dma_tx[0..4], dma_rx[0..4], &dma_output, &dma_input, 10_000, 1_000), error.Unavailable)) return false;
    bus.claim_dma(0) catch |err| return dma_fail(result, "claim_dma", @errorName(err));
    if (!dma_expect(result, "claim_twice", bus.claim_dma(1), error.Busy)) return false;

    // Refusals leave the bus ready: flash source, in-place duplex, short
    // descriptor list, unequal and empty lengths.
    if (!dma_expect(result, "flash", bus.transfer_dma(&flash_bytes, dma_rx[0..16], &dma_output, &dma_input, 10_000, 1_000), error.InvalidMemory)) return false;
    if (!dma_expect(result, "in_place", bus.transfer_dma(dma_tx[0..64], dma_tx[0..64], &dma_output, &dma_input, 10_000, 1_000), error.OverlappingMemory)) return false;
    if (!dma_expect(result, "descriptors", bus.transfer_dma(dma_tx[0..4093], dma_rx[0..4093], dma_output[0..1], &dma_input, 10_000, 1_000), error.InsufficientDescriptors)) return false;
    if (!dma_expect(result, "lengths", bus.transfer_dma(dma_tx[0..4], dma_rx[0..5], &dma_output, &dma_input, 10_000, 1_000), error.InvalidLength)) return false;
    if (!dma_expect(result, "empty", bus.transfer_dma(dma_tx[0..0], dma_rx[0..0], &dma_output, &dma_input, 10_000, 1_000), error.InvalidLength)) return false;

    if (!dma_expect(result, "descriptor_overlap", bus.transfer_dma(dma_tx[0..4], dma_rx[0..4], &dma_output, &dma_output, 10_000, 1_000), error.OverlappingMemory)) return false;
    if (!dma_expect(result, "invalid_deadline", bus.transfer_dma(dma_tx[0..4], dma_rx[0..4], &dma_output, &dma_input, 0, 1_000), error.InvalidDeadline)) return false;

    // Full duplex across the CPU-buffer and descriptor boundaries.
    for (dma_lengths, 0..) |len, seed| {
        if (!dma_loopback(result, "loopback", len, seed)) return false;
    }

    // Buffers at every byte alignment, guarded on both sides.
    for (1..4) |offset| {
        for ([_]usize{ 1, 3, 65, 4093 }) |len| {
            if (!dma_unaligned(result, offset, len)) return false;
        }
    }

    // One direction each: transmit only, then a read of the idle-high
    // MOSI line (D_POL = 1, spi_ll.h:936-943) through the pull-up.
    result.length = 4093;
    dma_fill(11);
    const sent = bus.transfer_dma(dma_tx[0..4093], dma_rx[0..0], &dma_output, &dma_input, wire_budget_us(4093), 5_000_000) catch |err| return dma_fail(result, "tx_only", @errorName(err));
    const tx_done = wait_dma(result, "tx_only", 4093) orelse return false;
    if (tx_done.generation != sent or tx_done.outcome != .done or tx_done.transferred != 4093) return dma_fail(result, "tx_only", "outcome");
    @memset(&dma_rx, guard_byte);
    const read = bus.transfer_dma(dma_tx[0..0], dma_rx[0..4093], &dma_output, &dma_input, wire_budget_us(4093), 5_000_000) catch |err| return dma_fail(result, "rx_only", @errorName(err));
    const rx_done = wait_dma(result, "rx_only", 4093) orelse return false;
    if (rx_done.generation != read or rx_done.outcome != .done or rx_done.transferred != 4093) return dma_fail(result, "rx_only", "outcome");
    for (dma_rx[0..4093], 0..) |got, index| {
        if (got != 0xff) {
            result.index = index;
            result.expected = 0xff;
            result.got = got;
            return dma_fail(result, "idle_read", "mismatch");
        }
    }

    if (!dma_guard(result, 4093)) return false;

    // DMA requests end with the transaction: the CPU buffer path follows.
    const cpu = bus.handle();
    result.length = 65;
    fill(4);
    @memset(&rx, 0);
    cpu.transceive_blocking(tx[0..65], rx[0..65]) catch |err| return dma_fail(result, "cpu_after", @errorName(err));
    for (tx[0..65], rx[0..65], 0..) |want, got, index| {
        if (want != got) {
            result.index = index;
            result.expected = want;
            result.got = got;
            return dma_fail(result, "cpu_after", "mismatch");
        }
    }

    // A stop never cuts the one transaction: requested while CMD.USR reads
    // 1, the transfer still completes with every byte.
    result.length = dma_max;
    dma_fill(13);
    @memset(&dma_rx, guard_byte);
    const long = bus.transfer_dma(dma_tx[0..dma_max], dma_rx[0..dma_max], &dma_output, &dma_input, wire_budget_us(dma_max), 5_000_000) catch |err| return dma_fail(result, "stop_start", @errorName(err));
    const shifting = (bus.diagnostics() catch return dma_fail(result, "stop_window", "diagnostics")).cmd & (1 << 24) != 0;
    if (!shifting) return dma_fail(result, "stop_window", "idle");
    if (!dma_expect(result, "active_configure", bus.configure(.{}), error.Busy)) return false;
    if (!dma_expect(result, "active_pins", bus.connect_pins(.{}), error.Busy)) return false;
    if (!dma_expect(result, "active_claim", bus.claim_dma(1), error.Busy)) return false;
    if (!dma_expect(result, "active_cpu", bus.transfer(&.{dma_tx[0..4]}, &.{}), error.Busy)) return false;
    if (!dma_expect(result, "active_dma", bus.transfer_dma(dma_tx[0..4], &.{}, &dma_output, &.{}, 10_000, 1_000), error.Busy)) return false;
    if (!dma_expect(result, "active_blocking", cpu.write_blocking(dma_tx[0..4], .single_two_wires), error.IoError)) return false;
    if (!dma_expect(result, "active_empty", cpu.write_blocking(&.{}, .single_two_wires), error.IoError)) return false;
    bus.cancel() catch |err| return dma_fail(result, "cancel", @errorName(err));
    bus.stop(wire_budget_us(dma_max), 5_000_000) catch |err| return dma_fail(result, "stop", @errorName(err));
    const whole = (bus.poll() catch |err| return dma_fail(result, "stop_poll", @errorName(err))) orelse return dma_fail(result, "stop_poll", "none");
    result.outcome = @tagName(whole.outcome);
    result.transferred = whole.transferred;
    if (whole.generation != long or whole.outcome != .done or whole.transferred != dma_max) return dma_fail(result, "stop_outcome", @tagName(whole.outcome));
    if (!dma_compare(result, "stop_data", dma_tx[0..dma_max])) return false;

    const other: spi.Instance = if (instance == .spi2) .spi3 else .spi2;
    other_bus.claim(other, .{ .frequency = frequency }) catch |err| return dma_fail(result, "other_claim", @errorName(err));
    const passed = dma_deadline(result);
    other_bus.deinit() catch |err| return dma_fail(result, "other_deinit", @errorName(err));
    return passed;
}

fn dma_deadline(result: *DMA_Result) bool {
    if (!dma_expect(result, "pair_busy", other_bus.claim_dma(0), error.Busy)) return false;
    other_bus.claim_dma(1) catch |err| return dma_fail(result, "other_pair", @errorName(err));
    // A 1 ms deadline expires during the 65 ms shift. Recovery may only
    // reset this bus and its own channels while the other pair is claimed.
    dma_fill(17);
    const began = systimer.unit(0).try_read() catch return dma_fail(result, "deadline_clock", "systimer");
    const short = bus.transfer_dma(dma_tx[0..dma_max], dma_rx[0..dma_max], &dma_output, &dma_input, 1_000, 5_000_000) catch |err| return dma_fail(result, "deadline_start", @errorName(err));
    const live = (bus.diagnostics() catch return dma_fail(result, "deadline_window", "diagnostics")).cmd & (1 << 24) != 0;
    if (!live) return dma_fail(result, "deadline_window", "idle");
    const ended = wait_terminal_or_fault(result) orelse return false;
    if (ended != .fault) return dma_fail(result, "deadline_fault", "ready");
    const faulted = systimer.unit(0).try_read() catch return dma_fail(result, "deadline_clock", "systimer");
    if (faulted -% began < 1_000 * systimer.ticks_per_us()) return dma_fail(result, "deadline_fault", "early");
    // SPI_DMA_CONF DMA_RX_ENA and DMA_TX_ENA (IDF spi_reg.h:939–952).
    const dma_enable = (1 << 27) | (1 << 28);
    const fault = bus.diagnostics() catch |err| return dma_fail(result, "deadline_conf", @errorName(err));
    if (fault.dma_conf & dma_enable != 0) return dma_fail(result, "deadline_conf", "DMA requests enabled");
    bus.recover() catch |err| return dma_fail(result, "deadline_recover", @errorName(err));
    const failed = (bus.poll() catch |err| return dma_fail(result, "deadline_poll", @errorName(err))) orelse return dma_fail(result, "deadline_poll", "none");
    result.outcome = @tagName(failed.outcome);
    result.transferred = failed.transferred;
    dma_capture(result);
    if (failed.generation != short or (failed.outcome != .dma_fault and failed.outcome != .timeout) or failed.transferred != 0)
        return dma_fail(result, "deadline_outcome", @tagName(failed.outcome));
    if ((bus.poll() catch |err| return dma_fail(result, "deadline_repoll", @errorName(err))) != null)
        return dma_fail(result, "deadline_repoll", "duplicate");
    return dma_loopback(result, "after", 4093, 19);
}

const Ended = enum { ready, fault };

fn dma_unaligned(result: *DMA_Result, offset: usize, len: usize) bool {
    const stage = "unaligned";
    result.length = len;
    dma_fill(offset + len);
    @memset(&dma_rx, guard_byte);
    const want = dma_tx[offset..][0..len];
    const generation = bus.transfer_dma(want, dma_rx[offset..][0..len], &dma_output, &dma_input, wire_budget_us(len), 5_000_000) catch |err| return dma_fail(result, stage, @errorName(err));
    const completion = wait_dma(result, stage, len) orelse return false;
    if (completion.generation != generation or completion.outcome != .done or completion.transferred != len) return dma_fail(result, stage, "outcome");
    for (dma_rx[0 .. offset + len + guard_len], 0..) |got, index| {
        const expected = if (index >= offset and index < offset + len) want[index - offset] else guard_byte;
        if (got != expected) {
            result.index = index;
            result.expected = expected;
            result.got = got;
            return dma_fail(result, stage, "mismatch");
        }
    }
    return true;
}

/// Service until the bus is ready with a result or faulted: at most 1 s
/// and 5000000 iterations.
fn wait_terminal_or_fault(result: *DMA_Result) ?Ended {
    const start = systimer.unit(0).try_read() catch {
        _ = dma_fail(result, "deadline_wait", "systimer");
        return null;
    };
    const limit = 1_000_000 * systimer.ticks_per_us();
    var polls: u32 = 0;
    while (polls < 5_000_000) : (polls += 1) {
        const phase = bus.status() catch |err| {
            _ = dma_fail(result, "deadline_wait", @errorName(err));
            return null;
        };
        const now = systimer.unit(0).try_read() catch break;
        if (now -% start >= limit) break;
        if (phase == .fault) return .fault;
        if (phase == .ready) return .ready;
    }
    _ = dma_fail(result, "deadline_wait", "deadline");
    return null;
}

/// `spi_dma_loopback`: both controllers in turn on AXI pair 0, same pads
/// as `run`.
pub fn run_dma() DMA_Result {
    var result: DMA_Result = .{};
    const saved = save_pads();
    defer restore_pads(saved);
    for ([_]spi.Instance{ .spi2, .spi3 }) |instance| {
        if (!run_dma_instance(&result, instance)) return result;
    }
    result.stage = "done";
    result.passed = true;
    return result;
}
