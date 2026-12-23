//! GPIO-matrix and PCNT checks, Waveshare ESP32-S31-Zero schematic 8feb078e, page 1.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const irq = microzig.cpu.interrupt;
const p = microzig.chip.peripherals;
const i2s = hal.i2s;
const dma = hal.gdma;
const systimer = hal.systimer;
const unit = systimer.unit(0);
const alarm = systimer.alarm(2);
const line = microzig.cpu.Interrupt.interrupt25;
const bck = hal.gpio.num(54);
const ws = hal.gpio.num(49);
const sd = hal.gpio.num(48);

var port0: i2s.Port(0) = .{};
var port1: i2s.Instance(1).Port(1) = .{};
var counter: hal.pcnt.Group(.pcnt0) = .{};
var peer: dma.Copy(.ahb, 4) = .{};
var tx: [4092]u8 align(4) = undefined;
var rx: [4100]u8 align(4) = undefined;
var tx_desc: dma.Descriptor = undefined;
var rx_desc: dma.Descriptor = undefined;
var copy_source: [32736]u8 align(4) = undefined;
var copy_dest: [32736]u8 align(4) = undefined;
var copy_tx: [8]dma.Descriptor = undefined;
var copy_rx: [8]dma.Descriptor = undefined;
var injected = std.atomic.Value(bool).init(false);
var retained = false;

const ticks_per_us = systimer.ticks_per_us;
const Error = i2s.Error || hal.pcnt.Error || error{ WrongData, WrongEdges, WrongRate, WrongRefusal, PadsChanged, CopyFailed, InjectionFailed, Retained };
pub const Result = struct {
    passed: bool = false,
    stage: []const u8 = "claim",
    seen: []const u8 = "ok",
    edges: i16 = 0,
    ticks: u52 = 0,
    expected_ticks: u52 = 0,
    retained: bool = false,
};

pub fn timeout_interrupt(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    alarm.set_enabled(false);
    alarm.clear_interrupt();
    // Delay observation past the deadline, then launch a neighboring DMA copy
    // immediately before foreground returns to the I2S cleanup.
    unit.delay_ticks(@intCast(5_000 * ticks_per_us())) catch return;
    _ = peer.start(&copy_dest, &copy_source, &copy_tx, &copy_rx, 100_000, 100_000) catch return;
    injected.store(true, .release);
}

const PadState = struct {
    mux: u32,
    pin: u32,
    route: hal.gpio.Pin.OutputRouting,
    oe: bool,
    level: u1,

    fn save(comptime gpio: hal.gpio.Pin) PadState {
        const pin = @backingInt(gpio);
        const mask = @as(u32, 1) << @as(u5, @intCast(pin - 32));
        return .{
            .mux = @field(p.IO_MUX, std.fmt.comptimePrint("GPIO{d}", .{pin})).raw,
            .pin = @field(p.GPIO, std.fmt.comptimePrint("PIN{d}", .{pin})).raw,
            .route = gpio.get_output_routing(),
            .oe = p.GPIO.ENABLE1.raw & mask != 0,
            .level = @intFromBool(p.GPIO.OUT1.raw & mask != 0),
        };
    }

    fn restore(self: PadState, comptime gpio: hal.gpio.Pin) void {
        const pin = @backingInt(gpio);
        gpio.set_output_enabled(false);
        gpio.put(self.level);
        gpio.restore_output_routing(self.route);
        @field(p.GPIO, std.fmt.comptimePrint("PIN{d}", .{pin})).write_raw(self.pin);
        @field(p.IO_MUX, std.fmt.comptimePrint("GPIO{d}", .{pin})).write_raw(self.mux);
        gpio.set_output_enabled(self.oe);
    }
};

fn pads() [3]PadState {
    return .{ PadState.save(bck), PadState.save(ws), PadState.save(sd) };
}

fn refused(expected: anyerror, operation: anytype) Error!void {
    if (operation) |_| return error.WrongRefusal else |err| {
        if (err != expected) return err;
    }
}

fn sample() Error!u52 {
    return unit.try_read() catch error.SystimerUnavailable;
}

fn qualify(port: anytype, comptime index: u1, result: *Result, input: anytype) Error!void {
    const config: i2s.Config = .{ .bck = bck, .ws = ws, .tx_data = sd, .rx_data = sd };
    const short: i2s.Transfer = .{ .tx = tx[0..4], .rx = rx[4..8], .tx_descriptor = &tx_desc, .rx_descriptor = &rx_desc };
    const loan = pads();
    const selector = input.raw;
    result.stage = "refusals";
    try refused(error.Busy, port.init());
    const Duplicate = struct {
        var handle: i2s.Instance(index).Port(2) = .{};
    };
    try refused(error.Busy, Duplicate.handle.init());
    var bad = config;
    bad.ws = bck;
    try refused(error.InvalidConfig, port.transfer(bad, short, 1000));
    bad = config;
    bad.bck = @fromBackingInt(29);
    try refused(error.InvalidPad, port.transfer(bad, short, 1000));
    try refused(error.InvalidDeadline, port.transfer(config, short, 232));
    var overlap = short;
    overlap.tx = overlap.rx.?;
    try refused(error.OverlappingMemory, port.transfer(config, overlap, 1000));
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try refused(error.Busy, port.transfer(config, short, 1000));
        try refused(error.Busy, port.deinit());
    }
    var lease: hal.clocks.PeripheralLease = .{};
    try lease.claim(if (index == 0) .i2s0 else .i2s1, .xtal);
    const reset_refusal = refused(error.Busy, port.transfer(config, short, 1000));
    try lease.deinit();
    try reset_refusal;

    for ([_]i2s.SampleBits{ .bits16, .bits32 }) |bits| {
        for ([_]enum { shortest, longest_integer, longest_fractional }{ .shortest, .longest_integer, .longest_fractional }) |size| {
            const long = size != .shortest;
            const len: usize = switch (bits) {
                .bits16 => if (long) 4092 else 4,
                .bits32 => if (long) 4088 else 8,
            };
            var cfg = config;
            cfg.bits = bits;
            if (size == .longest_fractional) cfg.fraction = .{ .numerator = 3, .denominator = 5 };
            for (tx[0..len], 0..) |*byte, i| byte.* = @truncate(i * 73 + len);
            for ([_]enum { duplex, tx_only, rx_only }{ .duplex, .tx_only, .rx_only }) |mode| {
                result.stage = @tagName(mode);
                @memset(&rx, 0xa5);
                const data: i2s.Transfer = .{
                    .tx = if (mode == .rx_only) null else tx[0..len],
                    .rx = if (mode == .tx_only) null else rx[4..][0..len],
                    .tx_descriptor = &tx_desc,
                    .rx_descriptor = &rx_desc,
                };
                try counter.clear(0);
                const start = try sample();
                const got = try port.transfer(cfg, data, 100_000);
                result.ticks = (try sample()) -% start;
                result.edges = try counter.count(0);
                const edges = 8 * len + @as(usize, if (mode == .rx_only) 2 else 1);
                if (result.edges != edges) return error.WrongEdges;
                if (got != if (mode == .tx_only) @as(usize, 0) else len) return error.WrongData;
                if (mode == .duplex and !std.mem.eql(u8, tx[0..len], rx[4..][0..len])) return error.WrongData;
                if (mode == .rx_only and !std.mem.allEqual(u8, rx[4..][0..len], 0xff)) return error.WrongData;
                if (!std.mem.allEqual(u8, rx[0..4], 0xa5) or !std.mem.allEqual(u8, rx[4 + len ..], 0xa5))
                    return error.WrongData;
                if (!std.meta.eql(loan, pads()) or input.raw != selector) return error.PadsChanged;
                if (long) {
                    const divider: u64 = if (cfg.fraction == null) 25 else 28;
                    result.expected_ticks = @intCast(@as(u64, edges) * 8 * divider * ticks_per_us() / (5 * 40));
                    const tolerance = result.expected_ticks / 20;
                    if (result.ticks + tolerance < result.expected_ticks or result.ticks > result.expected_ticks + tolerance)
                        return error.WrongRate;
                }
            }
        }
    }

    result.stage = "timeout";
    const start = try sample();
    injected.store(false, .release);
    alarm.set_target(start +% (30_000 * ticks_per_us()));
    alarm.set_enabled(true);
    const timed = port.transfer(config, .{
        .tx = &tx,
        .rx = rx[4..][0..tx.len],
        .tx_descriptor = &tx_desc,
        .rx_descriptor = &rx_desc,
    }, 33_000);
    alarm.set_enabled(false);
    alarm.clear_interrupt();
    try refused(error.Timeout, timed);
    if (!injected.load(.acquire)) return error.InjectionFailed;

    result.stage = "neighbor";
    if (p.AHB_DMA.IN_LINK_CH4.read().INLINK_PARK_CH != 0 and
        p.AHB_DMA.OUT_LINK_CH4.read().OUTLINK_PARK_CH != 0) return error.CopyFailed;
    for (0..100_000) |_| {
        if (try peer.poll()) |completion| {
            if (completion.outcome != .success or completion.valid_bytes != copy_source.len or
                !std.mem.eql(u8, &copy_source, &copy_dest)) return error.CopyFailed;
            break;
        }
    } else return error.CopyFailed;

    result.stage = "restart";
    @memcpy(tx[0..4], &[_]u8{ 0xaa, 0x53, 0x72, 0xbd });
    @memset(rx[4..8], 0);
    if (try port.transfer(config, short, 1000) != 4 or !std.mem.eql(u8, tx[0..4], rx[4..8]))
        return error.WrongData;
    try port.deinit();
    if (!std.meta.eql(loan, pads()) or input.raw != selector) return error.PadsChanged;
    try refused(error.Unavailable, port.transfer(config, short, 1000));
}

fn execute(comptime index: u1, result: *Result) Error!void {
    if (retained) return error.Retained;
    const port = if (index == 0) &port0 else &port1;
    const input = if (index == 0) &p.GPIO.FUNC28_IN_SEL_CFG else &p.GPIO.FUNC34_IN_SEL_CFG;
    const original = pads();
    defer {
        if (!retained) {
            inline for (original, .{ bck, ws, sd }) |state, pin| state.restore(pin);
        }
    }
    bck.apply(.{ .input_enable = true, .pull = .down, .open_drain = true });
    ws.apply(.{ .open_drain = true });
    sd.apply(.{ .pull = .up, .drive_strength = .@"10mA" });
    const pulse_signal = hal.gpio.signals.input.pcnt0_sig_ch0_in0;
    const pcnt_input = &@field(p.GPIO, std.fmt.comptimePrint("FUNC{d}_IN_SEL_CFG", .{@backingInt(pulse_signal)}));
    const pcnt_route = pcnt_input.raw;
    defer pcnt_input.write_raw(pcnt_route);
    try counter.init();
    errdefer {
        counter.stop(0) catch {};
        counter.deinit() catch {
            retained = true;
        };
    }
    try counter.configure(0, .{ .channels = .{ .{ .signal = .{ .pin = bck }, .rising = .increment }, null } });
    try counter.start(0);

    try port.init();
    errdefer port.deinit() catch {
        retained = true;
    };
    try peer.claim(null, null);
    var peer_claimed = true;
    errdefer if (peer_claimed) {
        peer.stop(100_000, 100_000) catch {
            retained = true;
        };
        if (!retained) {
            _ = peer.poll() catch blk: {
                retained = true;
                break :blk null;
            };
            peer.deinit() catch {
                retained = true;
            };
        }
    };
    for (&copy_source, 0..) |*byte, i| byte.* = @truncate(i * 19 + index);
    @memset(&copy_dest, 0xa5);
    alarm.set_enabled(false);
    alarm.set_interrupt_enabled(false);
    alarm.clear_interrupt();
    const priority = irq.get_priority(line);
    irq.set_type(line, .level);
    irq.set_priority(line, .lowest);
    irq.map(alarm.interrupt_source(), line);
    irq.clear_pending(line);
    irq.enable(line);
    alarm.set_unit(unit);
    alarm.set_mode(.target);
    alarm.set_interrupt_enabled(true);
    defer {
        alarm.set_enabled(false);
        alarm.set_interrupt_enabled(false);
        alarm.clear_interrupt();
        irq.disable(line);
        irq.map(alarm.interrupt_source(), null);
        irq.clear_pending(line);
        irq.set_priority(line, priority);
    }

    try qualify(port, index, result, input);
    result.stage = "release";
    try peer.deinit();
    peer_claimed = false;
    try counter.stop(0);
    try counter.deinit();
}

pub fn run(comptime index: u1) Result {
    const enabled = irq.globally_enabled();
    const threshold = irq.get_priority_threshold();
    irq.set_priority_threshold(.zero);
    irq.enable_interrupts();
    defer {
        if (!enabled) irq.disable_interrupts();
        irq.set_priority_threshold(threshold);
    }
    var result: Result = .{};
    execute(index, &result) catch |err| {
        result.seen = @errorName(err);
        result.retained = retained;
        return result;
    };
    result.passed = true;
    result.stage = "done";
    return result;
}
