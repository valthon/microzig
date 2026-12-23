//! S31 GPSPI2/3 master contract: source pre-division, the SPI_CLOCK
//! divider, mode bits, length admission, CPU-buffer chunk planning and the
//! transfer state machine. Pure; host tests import it without microzig.
//! IDF v6.1.1 esp_hal_gpspi/esp32s31/include/hal/spi_ll.h:41-47 (lengths,
//! dividers), 233-241 (source pre-divider), 630-645 (modes), 832-905
//! (SPI_CLOCK); esp_driver_spi/src/gpspi/spi_master.c:409-425,684-688
//! (pre-divider choice).
const std = @import("std");
const gdma = @import("../gdma/s31.zig");

pub const Instance = enum { spi2, spi3 };
pub const Phase = enum { off, ready, active, draining, stopping, fault };
/// `done`: every byte shifted and, for RX, read back. `stopped`: cancelled
/// at a chunk boundary. `fifo_error`: a FIFO or async-FIFO error event.
/// `timeout`: a deadline expired. `dma_fault`: a channel failed.
pub const Outcome = enum { done, stopped, fifo_error, timeout, dma_fault };
/// Bytes of the CPU chunks that completed, or the full length of a
/// successful DMA transfer. Failed DMA transfers report zero bytes.
pub const Completion = struct { generation: u64, outcome: Outcome, transferred: usize = 0 };
pub const Error = error{ Busy, Unavailable, Failed, GenerationExhausted, InvalidLength, InvalidConfig, StartExpired };

/// The CPU data buffer is 16 words (spi_ll.h:42).
pub const fifo_bytes = 64;
/// XTAL / (HS 1 × MST 2): IDF keeps MST at 2 and the source pre-division
/// even and at least 2 so the timing-tuning clock is twice the functional
/// clock (spi_master.c:409-425,684-688).
pub const source_divider = 2;
/// SPI_CLKCNT_N + 1 ≤ 64 and SPI_CLKDIV_PRE + 1 ≤ 16 (spi_ll.h:45-47).
pub const max_divider = 64 * 16;

/// DMA_INT_RAW bits (spi_reg.h; asserted against the generated layout by
/// the leaf).
pub const events = struct {
    pub const infifo_full_err: u32 = 1 << 0;
    pub const outfifo_empty_err: u32 = 1 << 1;
    pub const trans_done: u32 = 1 << 12;
    pub const rx_afifo_wfull_err: u32 = 1 << 17;
    pub const tx_afifo_rempty_err: u32 = 1 << 18;
    pub const errors: u32 = infifo_full_err | outfifo_empty_err | rx_afifo_wfull_err | tx_afifo_rempty_err;
    pub const master: u32 = errors | trans_done;
    /// Event bits 0–20 (DMA_INT_CLR).
    pub const all: u32 = (1 << 21) - 1;
};

pub const Mode = enum(u2) { mode0, mode1, mode2, mode3 };
pub const BitOrder = enum(u1) { msb_first, lsb_first };

pub const Config = struct {
    frequency: u32 = 1_000_000,
    mode: Mode = .mode0,
    bit_order: BitOrder = .msb_first,
};

/// MISC.CK_IDLE_EDGE and USER.CK_OUT_EDGE (spi_ll.h:630-645).
pub const ModeBits = struct { ck_idle_edge: u1, ck_out_edge: u1 };

pub fn mode_bits(mode: Mode) ModeBits {
    return switch (mode) {
        .mode0 => .{ .ck_idle_edge = 0, .ck_out_edge = 0 },
        .mode1 => .{ .ck_idle_edge = 0, .ck_out_edge = 1 },
        .mode2 => .{ .ck_idle_edge = 1, .ck_out_edge = 1 },
        .mode3 => .{ .ck_idle_edge = 1, .ck_out_edge = 0 },
    };
}

/// SPI_CLOCK word and the SCK rate it produces from `source_hz`.
pub const Clock = struct { register: u32, hz: u32 };

/// Divider search of spi_ll_master_cal_clock (spi_ll.h:832-905), 50 % duty,
/// restricted to rates at or below `frequency` (never faster than the
/// device asked for) and rejected when the best rate is more than 1/16
/// below it. `source_hz` is the functional clock after pre-division.
pub fn calculate_clock(source_hz: u32, frequency: u32) Error!Clock {
    if (frequency == 0 or source_hz == 0 or frequency > source_hz) return error.InvalidConfig;
    if (frequency == source_hz) return .{ .register = 1 << 31, .hz = source_hz };
    var best: ?struct { n: u32, pre: u32, divider: u32 } = null;
    var n: u32 = 2;
    while (n <= 64) : (n += 1) {
        // Smallest pre with source / (pre × n) ≤ frequency.
        const pre = std.math.divCeil(u64, source_hz, @as(u64, n) * frequency) catch unreachable;
        if (pre > 16) continue;
        const divider = n * @as(u32, @intCast(pre));
        // As spi_ll.h: on equal error prefer the larger n (duty resolution).
        if (best == null or divider <= best.?.divider) best = .{ .n = n, .pre = @intCast(pre), .divider = divider };
    }
    const chosen = best orelse return error.InvalidConfig;
    // source / divider >= frequency * 15 / 16, before rounding the rate.
    if (16 * @as(u64, source_hz) < 15 * @as(u64, frequency) * chosen.divider) return error.InvalidConfig;
    const h = @max(1, (128 * chosen.n + 127) / 256);
    const register: u32 = (chosen.n - 1) | ((h - 1) << 6) | ((chosen.n - 1) << 12) | ((chosen.pre - 1) << 18);
    return .{ .register = register, .hz = source_hz / chosen.divider };
}

/// Transfer admission: at least one direction; full duplex needs equal
/// lengths (spi.zig prior art).
pub fn check_lengths(tx_total: usize, rx_total: usize) Error!usize {
    const len = @max(tx_total, rx_total);
    if (len == 0) return error.InvalidLength;
    if (tx_total != 0 and rx_total != 0 and tx_total != rx_total) return error.InvalidLength;
    return len;
}

/// SPI_MS_DLEN bears the bit count minus one in 18 bits (spi_ll.h:995–1000).
pub const max_dma_bytes = (1 << 18) / 8;

pub fn validate_dma(tx: gdma.Region, rx: gdma.Region, output: usize, output_count: usize, input: usize, input_count: usize) (Error || gdma.Error)!void {
    if (try check_lengths(tx.bytes, rx.bytes) > max_dma_bytes) return error.InvalidLength;
    var regions: [4]gdma.Region = undefined;
    var count: usize = 0;
    for ([_]gdma.Region{ tx, rx }, [_]usize{ output, input }, [_]usize{ output_count, input_count }) |buffer, address, capacity| {
        if (buffer.bytes == 0) continue;
        const descriptors: gdma.Region = .{
            .address = address,
            .bytes = gdma.descriptor_count(buffer.bytes) * @sizeOf(gdma.AxiDescriptor),
        };
        _ = try gdma.validate(.axi, descriptors, buffer, capacity);
        regions[count..][0..2].* = .{ buffer, descriptors };
        count += 2;
    }
    try gdma.validate_disjoint(regions[0..count]);
}

pub fn dma_events(transmit: bool, receive: bool) u32 {
    return events.trans_done | events.rx_afifo_wfull_err | events.tx_afifo_rempty_err |
        (if (receive) events.infifo_full_err else 0) | (if (transmit) events.outfifo_empty_err else 0);
}

/// SCK periods plus one per chunk for CS and setup, in microseconds.
pub fn wire_us(bytes: usize, hz: u32) u64 {
    const chunks = std.math.divCeil(usize, bytes, fifo_bytes) catch unreachable;
    const bits: u64 = @as(u64, bytes) * 8 + chunks;
    return std.math.divCeil(u64, bits * 1_000_000, hz) catch unreachable;
}

/// Events and the shift state captured under the mask, before W1C.
/// `shifting`: CMD.USR still set.
pub const Snapshot = struct {
    done: bool = false,
    fifo_error: bool = false,
    shifting: bool = false,

    pub fn decode(raw: u32, shifting: bool) Snapshot {
        return .{
            .done = raw & events.trans_done != 0,
            .fifo_error = raw & events.errors != 0,
            .shifting = shifting,
        };
    }
};

pub const Action = enum {
    none,
    /// Read `drain` bytes of the finished chunk, then load the next chunk.
    load,
};

pub const Step = struct {
    action: Action = .none,
    /// RX bytes of the chunk that just completed, at `drain_offset`.
    drain: u8 = 0,
    drain_offset: usize = 0,
};

/// One bus's transfer. The CPU path shifts at most 64 bytes per
/// transaction; a longer transfer is a series of chunks, each joined with
/// its TRANS_DONE and the end of CMD.USR. A FIFO error ends the transfer
/// once the shift has ended; a chunk that completed before a stop request
/// still counts.
pub const Machine = struct {
    phase: Phase = .off,
    generation: u64 = 0,
    terminal: ?Completion = null,
    outcome: ?Outcome = null,
    total: usize = 0,
    transmit: bool = false,
    receive: bool = false,
    transferred: usize = 0,
    chunk: usize = 0,
    chunk_open: bool = false,

    // Retain the DMA loan through fault and through an unread terminal.
    dma: bool = false,
    dma_tx: ?gdma.Completion = null,
    dma_rx: ?gdma.Completion = null,

    inhibit_load: bool = false,

    pub fn claim(self: *Machine) Error!void {
        if (self.phase != .off) return error.Busy;
        self.phase = .ready;
    }

    pub fn configure(self: *const Machine) Error!void {
        if (self.phase == .off) return error.Unavailable;
        if (self.phase == .fault) return error.Failed;
        if (self.phase != .ready or self.terminal != null) return error.Busy;
    }

    pub fn check_submit(self: *const Machine, tx_total: usize, rx_total: usize, expired: bool) Error!usize {
        try self.configure();
        const len = try check_lengths(tx_total, rx_total);
        if (self.generation == std.math.maxInt(u64)) return error.GenerationExhausted;
        if (expired) return error.StartExpired;
        return len;
    }

    /// Admit a CPU-buffer transfer; the first chunk is `chunk` bytes.
    pub fn start(self: *Machine, tx_total: usize, rx_total: usize) Error!u64 {
        const len = try self.check_submit(tx_total, rx_total, false);
        self.generation += 1;
        self.outcome = null;
        self.dma_tx = null;
        self.dma_rx = null;
        self.total = len;
        self.transmit = tx_total != 0;
        self.receive = rx_total != 0;
        self.transferred = 0;
        self.chunk = @min(len, fifo_bytes);
        self.chunk_open = true;
        self.phase = .active;
        return self.generation;
    }

    pub fn refuse_active_dma(self: *const Machine) Error!void {
        if (self.dma and self.phase == .active) return error.Busy;
    }

    /// The first successful channel start commits the generation. The
    /// caller may trigger the SPI shift only if all requested starts worked.
    pub fn start_dma(self: *Machine, tx: usize, rx: usize, io: anytype) !u64 {
        _ = try self.check_submit(tx, rx, false);
        if (rx != 0) try io.start_channel(.rx) else try io.start_channel(.tx);
        const generation = self.start(tx, rx) catch unreachable; // Admission above, same foreground entry.
        self.chunk_open = false;
        self.dma = true;
        if (rx != 0 and tx != 0) io.start_channel(.tx) catch {
            self.dma_fault(.dma_fault, io);
        };
        return generation;
    }

    pub fn dma_fault(self: *Machine, cause: Outcome, io: anytype) void {
        io.disable_dma_requests();
        self.outcome = cause;
        self.phase = .fault;
    }

    pub fn service_dma(self: *Machine, expired: bool, io: anytype) void {
        if (expired) return self.dma_fault(.timeout, io);
        var failed = false;
        if (self.receive and self.dma_rx == null) {
            self.dma_rx = io.poll_channel(.rx) catch blk: {
                failed = true;
                break :blk null;
            };
        }
        if (self.transmit and self.dma_tx == null) {
            self.dma_tx = io.poll_channel(.tx) catch blk: {
                failed = true;
                break :blk null;
            };
        }
        const snapshot = io.dma_snapshot();
        if (snapshot.fifo_error) return self.dma_fault(.fifo_error, io);
        if (failed) return self.dma_fault(.dma_fault, io);
        for ([_]?gdma.Completion{ self.dma_rx, self.dma_tx }) |maybe| {
            if (maybe) |result| {
                if (result.outcome != .success or result.valid_bytes != self.total)
                    return self.dma_fault(.dma_fault, io);
            }
        }
        if (snapshot.done and !snapshot.shifting and
            (!self.receive or self.dma_rx != null) and (!self.transmit or self.dma_tx != null))
        {
            io.disable_dma_requests();
            self.transferred = self.total;
            self.outcome = .done;
            self.finish();
        }
    }

    pub fn recover_dma(self: *Machine, io: anytype) !void {
        try io.abort_channel(.rx);
        try io.abort_channel(.tx);
        try self.recover(true);
    }

    pub fn reconcile(self: *Machine, snapshot: Snapshot) Step {
        if (self.inhibit_load and self.phase == .active) {
            self.phase = .stopping;
            self.outcome = .stopped;
        }
        var step: Step = .{};
        switch (self.phase) {
            // Stale events in ready are acknowledged without a result.
            .off, .ready, .fault => return step,
            .active, .draining, .stopping => {},
        }
        if (snapshot.fifo_error) {
            // A FIFO error replaces stopped and done; no more chunks load.
            self.outcome = .fifo_error;
            self.phase = .stopping;
        }
        // A chunk ends when the shift has ended (CMD.USR clear) and either
        // TRANS_DONE or a FIFO error latched.
        const failed = self.outcome == .fifo_error;
        if (self.chunk_open and !snapshot.shifting and (snapshot.done or failed)) {
            self.chunk_open = false;
            if (!failed) {
                if (self.receive) {
                    step.drain = @intCast(self.chunk);
                    step.drain_offset = self.transferred;
                }
                self.transferred += self.chunk;
                if (self.transferred == self.total) {
                    self.outcome = .done;
                    if (self.phase == .active) self.phase = .draining;
                } else if (self.phase == .active) {
                    self.chunk = @min(self.total - self.transferred, fifo_bytes);
                    self.chunk_open = true;
                    step.action = .load;
                }
            }
        }
        if (self.phase != .active and !self.chunk_open and self.outcome != null) self.finish();
        return step;
    }

    /// Call only after reconciling latched events under the same mask. A
    /// shifting chunk is never cut; it completes and counts.
    pub fn cancel(self: *Machine) Error!void {
        switch (self.phase) {
            .off => return error.Unavailable,
            .fault => return error.Failed,
            .ready, .stopping => return,
            .draining => {},
            .active => self.outcome = .stopped,
        }
        self.phase = .stopping;
    }

    /// The controller did not accept its configuration (CMD.UPDATE never
    /// cleared) outside a transfer; recovery is the only way back.
    pub fn hardware_fault(self: *Machine) void {
        if (self.phase == .off) return;
        self.chunk_open = false;
        self.phase = .fault;
    }

    pub fn expire_stop(self: *Machine, io: anytype) void {
        if (self.dma) {
            self.dma_fault(.timeout, io);
        } else {
            self.failed_stop();
        }
    }

    pub fn failed_stop(self: *Machine) void {
        if (self.phase == .active or self.phase == .draining or self.phase == .stopping) {
            self.outcome = .timeout;
            self.chunk_open = false;
            self.phase = .fault;
        }
    }

    pub fn recover(self: *Machine, exclusive: bool) Error!void {
        if (self.phase == .off) return error.Unavailable;
        if (!exclusive) return error.Failed;
        if (self.terminal != null) {
            if (self.phase != .fault) return error.Busy;
            self.phase = .ready;
            return;
        }
        if (self.phase == .ready) return;
        if (self.phase != .fault) return error.Busy;
        if (self.outcome) |outcome| self.terminal = self.completion(outcome);
        self.phase = .ready;
    }

    fn completion(self: *const Machine, outcome: Outcome) Completion {
        return .{ .generation = self.generation, .outcome = outcome, .transferred = self.transferred };
    }

    fn finish(self: *Machine) void {
        self.terminal = self.completion(self.outcome.?);
        self.phase = .ready;
    }

    pub fn poll(self: *Machine) ?Completion {
        const result = self.terminal;
        self.terminal = null;
        if (result != null) {
            self.outcome = null;
            self.dma = false;
        }
        return result;
    }

    pub fn deinit(self: *Machine) Error!void {
        if (self.phase == .off) return;
        try self.configure();
        self.phase = .off;
    }
};

/// Pack `src` little-endian into data-buffer words, as spi_ll.h:493-501.
pub fn pack_words(src: []const u8, words: *[fifo_bytes / 4]u32) void {
    @memset(words, 0);
    for (src, 0..) |byte, index| words[index / 4] |= @as(u32, byte) << @intCast((index % 4) * 8);
}

/// Unpack `dst.len` bytes from data-buffer words, as spi_ll.h:545-556.
pub fn unpack_words(words: *const [fifo_bytes / 4]u32, dst: []u8) void {
    for (dst, 0..) |*byte, index| byte.* = @truncate(words[index / 4] >> @intCast((index % 4) * 8));
}

fn clock_fields(register: u32) struct { l: u32, h: u32, n: u32, pre: u32, equ: u32 } {
    return .{
        .l = register & 0x3f,
        .h = (register >> 6) & 0x3f,
        .n = (register >> 12) & 0x3f,
        .pre = (register >> 18) & 0xf,
        .equ = register >> 31,
    };
}

test "s31_spi_dividers_and_lengths" {
    const source = 40_000_000 / source_divider;
    // Exact rates: the register reproduces the reported rate.
    for ([_]u32{ 20_000_000, 10_000_000, 5_000_000, 1_000_000, 400_000, 100_000, 25_000 }) |rate| {
        const clock = try calculate_clock(source, rate);
        try std.testing.expectEqual(rate, clock.hz);
        const fields = clock_fields(clock.register);
        if (fields.equ == 1) {
            try std.testing.expectEqual(source, rate);
        } else {
            try std.testing.expectEqual(clock.hz, source / ((fields.pre + 1) * (fields.n + 1)));
            try std.testing.expectEqual(fields.n, fields.l);
            // Duty: high count about half the period, at least one.
            const n = fields.n + 1;
            const h = fields.h + 1;
            try std.testing.expect(2 * h >= n and 2 * h <= n + 2);
        }
    }
    // Inexact rates never exceed the request and stay within 1/16.
    var rate: u32 = 19_531;
    while (rate <= source) : (rate += 7_919) {
        const clock = calculate_clock(source, rate) catch continue;
        try std.testing.expect(clock.hz <= rate);
        try std.testing.expect(rate - clock.hz <= rate / 16);
    }
    // Zero, faster than the source, slower than the largest divider.
    try std.testing.expectError(error.InvalidConfig, calculate_clock(source, 0));
    try std.testing.expectError(error.InvalidConfig, calculate_clock(source, source + 1));
    try std.testing.expectError(error.InvalidConfig, calculate_clock(0, 1));
    const slowest = std.math.divCeil(u32, source, max_divider) catch unreachable;
    _ = try calculate_clock(source, slowest);
    try std.testing.expectError(error.InvalidConfig, calculate_clock(source, slowest - slowest / 8));
    // Just above an exact divider but below the next: 1/16 rule.
    try std.testing.expectError(error.InvalidConfig, calculate_clock(source, 10_999_999));

    try std.testing.expectEqual(@as(usize, 1), try check_lengths(1, 0));
    try std.testing.expectEqual(@as(usize, 64), try check_lengths(0, 64));
    try std.testing.expectEqual(@as(usize, 65), try check_lengths(65, 65));
    try std.testing.expectEqual(@as(usize, 32769), try check_lengths(32769, 0));
    try std.testing.expectError(error.InvalidLength, check_lengths(0, 0));
    try std.testing.expectError(error.InvalidLength, check_lengths(4, 5));

    // Wire time: 64 bytes at 1 MHz = 513 SCK periods.
    try std.testing.expectEqual(@as(u64, 513), wire_us(64, 1_000_000));
    try std.testing.expectEqual(@as(u64, 522), wire_us(65, 1_000_000));
}

test "s31_spi_modes_and_invalid_lengths" {
    // Mode 0: idle low, launch on the falling edge; mode 1 launches on the
    // rising edge; modes 2/3 idle high (spi_ll.h:630-645).
    try std.testing.expectEqual(ModeBits{ .ck_idle_edge = 0, .ck_out_edge = 0 }, mode_bits(.mode0));
    try std.testing.expectEqual(ModeBits{ .ck_idle_edge = 0, .ck_out_edge = 1 }, mode_bits(.mode1));
    try std.testing.expectEqual(ModeBits{ .ck_idle_edge = 1, .ck_out_edge = 1 }, mode_bits(.mode2));
    try std.testing.expectEqual(ModeBits{ .ck_idle_edge = 1, .ck_out_edge = 0 }, mode_bits(.mode3));

    var machine: Machine = .{};
    try machine.claim();
    try std.testing.expectError(error.InvalidLength, machine.start(0, 0));
    try std.testing.expectError(error.InvalidLength, machine.start(3, 4));
    try std.testing.expectEqual(Phase.ready, machine.phase);

    // Chunking: every length transfers exactly, in chunks of at most 64.
    for ([_]usize{ 1, 4, 63, 64, 65, 127, 128, 129, 200, 4096 }) |len| {
        for ([_]bool{ false, true }) |receive| {
            const generation = try machine.start(len, if (receive) len else 0);
            var drained: usize = 0;
            var chunks: usize = 0;
            while (machine.phase == .active) {
                try std.testing.expect(machine.chunk >= 1 and machine.chunk <= fifo_bytes);
                const step = machine.reconcile(.{ .done = true });
                chunks += 1;
                if (receive) {
                    try std.testing.expectEqual(drained, step.drain_offset);
                    drained += step.drain;
                } else try std.testing.expectEqual(@as(u8, 0), step.drain);
            }
            try std.testing.expectEqual(std.math.divCeil(usize, len, fifo_bytes) catch unreachable, chunks);
            if (receive) try std.testing.expectEqual(len, drained);
            const done = machine.poll().?;
            try std.testing.expectEqual(generation, done.generation);
            try std.testing.expectEqual(Outcome.done, done.outcome);
            try std.testing.expectEqual(len, done.transferred);
        }
    }
}

test "s31_spi_transition_and_stop" {
    var machine: Machine = .{};
    try machine.claim();
    // TRANS_DONE while USR still reads 1 is not completion.
    _ = try machine.start(10, 10);
    try std.testing.expectEqual(Action.none, machine.reconcile(.{ .done = true, .shifting = true }).action);
    try std.testing.expectEqual(Phase.active, machine.phase);
    _ = machine.reconcile(.{ .done = true });
    try std.testing.expectEqual(Outcome.done, machine.poll().?.outcome);

    // Cancel mid-transfer: the shifting chunk completes and counts; no new
    // chunk is loaded.
    _ = try machine.start(200, 200);
    _ = machine.reconcile(.{ .done = true });
    try machine.cancel();
    try std.testing.expectEqual(Phase.stopping, machine.phase);
    const step = machine.reconcile(.{ .done = true });
    try std.testing.expectEqual(Action.none, step.action);
    try std.testing.expectEqual(@as(u8, 64), step.drain);
    const stopped = machine.poll().?;
    try std.testing.expectEqual(Outcome.stopped, stopped.outcome);
    try std.testing.expectEqual(@as(usize, 128), stopped.transferred);

    // Completion latched before cancel wins: reconciled first.
    _ = try machine.start(8, 0);
    _ = machine.reconcile(.{ .done = true });
    try machine.cancel();
    try std.testing.expectEqual(Outcome.done, machine.poll().?.outcome);

    // FIFO error: kept over stopped, the shifting chunk does not count.
    _ = try machine.start(100, 100);
    try machine.cancel();
    _ = machine.reconcile(.{ .fifo_error = true, .shifting = true });
    try std.testing.expectEqual(Phase.stopping, machine.phase);
    _ = machine.reconcile(.{ .done = true });
    const failed = machine.poll().?;
    try std.testing.expectEqual(Outcome.fifo_error, failed.outcome);
    try std.testing.expectEqual(@as(usize, 0), failed.transferred);

    // FIFO error without TRANS_DONE ends once the shift has ended.
    _ = try machine.start(4, 4);
    _ = machine.reconcile(.{ .fifo_error = true });
    try std.testing.expectEqual(Outcome.fifo_error, machine.poll().?.outcome);

    // A failed stop faults; recovery publishes timeout once.
    _ = try machine.start(4, 0);
    try machine.cancel();
    machine.failed_stop();
    try std.testing.expectEqual(Phase.fault, machine.phase);
    try std.testing.expectEqual(@as(?Completion, null), machine.poll());
    try std.testing.expectError(error.Failed, machine.recover(false));
    try machine.recover(true);
    try std.testing.expectEqual(Outcome.timeout, machine.poll().?.outcome);
    // Stale events in ready are ignored.
    try std.testing.expectEqual(Action.none, machine.reconcile(.{ .done = true }).action);
    try std.testing.expectEqual(@as(?Completion, null), machine.poll());

    // A configuration fault outside a transfer recovers without a result.
    machine.hardware_fault();
    try std.testing.expectError(error.Failed, machine.start(1, 0));
    try machine.recover(true);
    try std.testing.expectEqual(@as(?Completion, null), machine.poll());
    try std.testing.expectEqual(Phase.ready, machine.phase);
}

test "s31_peripheral_transition_matrix SPI admission covers every phase" {
    inline for (@typeInfo(Phase).@"enum".field_names) |name| {
        const phase = @field(Phase, name);
        var machine: Machine = .{ .phase = phase };
        const configured = machine.configure();
        const refused = if (configured) |_| error.StartExpired else |err| err;
        try std.testing.expectError(refused, machine.check_submit(1, 1, true));
        const started = machine.start(1, 1);
        var copy: Machine = .{ .phase = phase };
        const cancelled = copy.cancel();
        var recovering: Machine = .{ .phase = phase };
        const recovered = recovering.recover(true);
        var releasing: Machine = .{ .phase = phase };
        const released = releasing.deinit();
        switch (phase) {
            .off => {
                try std.testing.expectError(error.Unavailable, configured);
                try std.testing.expectError(error.Unavailable, started);
                try std.testing.expectError(error.Unavailable, cancelled);
                try std.testing.expectError(error.Unavailable, recovered);
                try released;
            },
            .ready => {
                try configured;
                _ = try started;
                try cancelled;
                try recovered;
                try released;
                try std.testing.expectEqual(Phase.off, releasing.phase);
            },
            .active, .draining, .stopping => {
                try std.testing.expectError(error.Busy, configured);
                try std.testing.expectError(error.Busy, started);
                try cancelled;
                try std.testing.expectEqual(Phase.stopping, copy.phase);
                try std.testing.expectError(error.Busy, recovered);
                try std.testing.expectError(error.Busy, released);
            },
            .fault => {
                try std.testing.expectError(error.Failed, configured);
                try std.testing.expectError(error.Failed, started);
                try std.testing.expectError(error.Failed, cancelled);
                try recovered;
                try std.testing.expectError(error.Failed, released);
            },
        }
    }
    // An unread terminal blocks configure, start, recover and deinit.
    var machine: Machine = .{};
    try machine.claim();
    _ = try machine.start(1, 0);
    _ = machine.reconcile(.{ .done = true });
    try std.testing.expectError(error.Busy, machine.configure());
    try std.testing.expectError(error.Busy, machine.check_submit(1, 0, true));
    try std.testing.expectError(error.InvalidLength, (Machine{ .phase = .ready }).check_submit(1, 2, true));
    try std.testing.expectError(error.Busy, machine.start(1, 0));
    try std.testing.expectError(error.Busy, machine.recover(true));
    try std.testing.expectError(error.Busy, machine.deinit());
    _ = machine.poll();
    machine.generation = std.math.maxInt(u64);
    try std.testing.expectError(error.GenerationExhausted, machine.start(1, 0));
}

test "data-buffer words round trip in byte order" {
    var words: [fifo_bytes / 4]u32 = undefined;
    var bytes: [fifo_bytes]u8 = undefined;
    for (&bytes, 0..) |*byte, index| byte.* = @intCast(index * 3 + 1);
    pack_words(bytes[0..7], &words);
    try std.testing.expectEqual(@as(u32, 0x0a070401), words[0]);
    try std.testing.expectEqual(@as(u32, 0x0013100d), words[1]);
    var back: [7]u8 = undefined;
    unpack_words(&words, &back);
    try std.testing.expectEqualSlices(u8, bytes[0..7], &back);
}

test "cancel reconciliation never loads another spi chunk" {
    var machine: Machine = .{};
    try machine.claim();
    _ = try machine.start(200, 0);
    machine.inhibit_load = true;
    const step = machine.reconcile(.{ .done = true });
    try std.testing.expect(step.action != .load);
    try std.testing.expectEqual(Outcome.stopped, machine.outcome.?);
}

test "SPI tolerance uses the exact divider rate" {
    const clock = try calculate_clock(20_000_000, 7_111_111);
    try std.testing.expectEqual(@as(u32, 6_666_666), clock.hz);
    try std.testing.expectEqual(@as(u32, 2), clock.register & 0x3f);
    try std.testing.expectError(error.InvalidConfig, calculate_clock(20_000_000, 7_111_112));
}

const Test_DMA = struct {
    starts: [2]gdma.Direction = undefined,
    started: usize = 0,
    tx_start_fails: bool = false,
    rx_aborts: usize = 0,
    tx_abort_fails: bool = false,
    requests: bool = true,
    polls: usize = 0,
    fifo_on_poll: bool = false,
    snapshot: Snapshot = .{},
    tx: ?gdma.Completion = null,
    rx: ?gdma.Completion = null,

    pub fn start_channel(self: *Test_DMA, comptime direction: gdma.Direction) error{Failed}!void {
        self.starts[self.started] = direction;
        self.started += 1;
        if (direction == .tx and self.tx_start_fails) return error.Failed;
    }

    pub fn poll_channel(self: *Test_DMA, comptime direction: gdma.Direction) error{}!?gdma.Completion {
        self.polls += 1;
        if (self.fifo_on_poll) self.snapshot.fifo_error = true;
        return if (direction == .tx) self.tx else self.rx;
    }

    pub fn disable_dma_requests(self: *Test_DMA) void {
        self.requests = false;
    }

    pub fn dma_snapshot(self: *Test_DMA) Snapshot {
        return self.snapshot;
    }

    pub fn abort_channel(self: *Test_DMA, comptime direction: gdma.Direction) error{Failed}!void {
        if (direction == .rx) self.rx_aborts += 1;
        if (direction == .tx and self.tx_abort_fails) return error.Failed;
    }
};

test "DMA refuses with TRANS_DONE latched and completes only after all three conditions" {
    const good: gdma.Completion = .{ .generation = 1, .outcome = .success, .valid_bytes = 9 };
    var machine: Machine = .{ .phase = .ready };
    var io: Test_DMA = .{ .rx = good, .tx = good };
    const generation = try machine.start_dma(9, 9, &io);
    try std.testing.expectEqualSlices(gdma.Direction, &.{ .rx, .tx }, io.starts[0..io.started]);
    machine.service_dma(false, &io);
    try std.testing.expectEqual(.active, machine.phase); // No TRANS_DONE.
    io.snapshot = .{ .done = true, .shifting = true };
    try std.testing.expectError(error.Busy, machine.refuse_active_dma());
    try std.testing.expectError(error.Busy, machine.configure());
    try std.testing.expectError(error.Busy, machine.start_dma(9, 9, &io));
    try std.testing.expectEqual(@as(usize, 2), io.started);
    machine.service_dma(false, &io);
    try std.testing.expectEqual(.active, machine.phase); // USR still set.
    io.snapshot.shifting = false;
    machine.service_dma(false, &io);
    try std.testing.expectEqual(Completion{ .generation = generation, .outcome = .done, .transferred = 9 }, machine.poll().?);
    try std.testing.expectEqual(@as(usize, 2), io.polls);
    try std.testing.expect(!io.requests);
}

test "DMA waits for every used channel and checks its full length" {
    var machine: Machine = .{ .phase = .ready };
    var io: Test_DMA = .{ .snapshot = .{ .done = true }, .rx = .{ .generation = 1, .outcome = .success, .valid_bytes = 9 } };
    _ = try machine.start_dma(9, 9, &io);
    machine.service_dma(false, &io);
    try std.testing.expectEqual(.active, machine.phase);
    io.tx = .{ .generation = 1, .outcome = .success, .valid_bytes = 8 };
    machine.service_dma(false, &io);
    try std.testing.expectEqual(.fault, machine.phase);
    try std.testing.expectEqual(Outcome.dma_fault, machine.outcome.?);
    try std.testing.expectEqual(@as(usize, 3), io.polls);
}

test "DMA samples FIFO last and ignores unused directions" {
    var machine: Machine = .{ .phase = .ready };
    var io: Test_DMA = .{
        .snapshot = .{ .done = true },
        .rx = .{ .generation = 1, .outcome = .success, .valid_bytes = 9 },
        .fifo_on_poll = true,
    };
    _ = try machine.start_dma(0, 9, &io);
    machine.service_dma(false, &io);
    try std.testing.expectEqual(@as(usize, 1), io.started);
    try std.testing.expectEqual(@as(usize, 1), io.polls);
    try std.testing.expectEqual(.fault, machine.phase);
    try std.testing.expectEqual(Outcome.fifo_error, machine.outcome.?);
    try std.testing.expect(!io.requests);
}

test "DMA stop expiry keeps loans until a successful retry of recovery" {
    var machine: Machine = .{ .phase = .ready };
    var io: Test_DMA = .{ .tx_abort_fails = true };
    const generation = try machine.start_dma(9, 9, &io);
    machine.expire_stop(&io);
    try std.testing.expectEqual(.fault, machine.phase);
    try std.testing.expect(!io.requests);
    try std.testing.expect(machine.dma);
    try std.testing.expectEqual(null, machine.poll());
    try std.testing.expectError(error.Failed, machine.recover_dma(&io));
    try std.testing.expectEqual(.fault, machine.phase);
    try std.testing.expect(machine.dma);
    try std.testing.expectEqual(null, machine.poll());
    io.tx_abort_fails = false;
    try machine.recover_dma(&io);
    try std.testing.expectEqual(@as(usize, 2), io.rx_aborts);
    try std.testing.expect(machine.dma);
    try std.testing.expectEqual(Completion{ .generation = generation, .outcome = .timeout }, machine.poll().?);
    try std.testing.expect(!machine.dma);
    try std.testing.expectEqual(null, machine.poll());
}

test "DMA refusing admission starts nothing, but TX failure after RX faults the generation" {
    var machine: Machine = .{ .phase = .ready };
    var io: Test_DMA = .{ .tx_start_fails = true };
    try std.testing.expectError(error.InvalidLength, machine.start_dma(0, 0, &io));
    try std.testing.expectError(error.InvalidLength, machine.start_dma(8, 9, &io));
    machine.generation = std.math.maxInt(u64);
    try std.testing.expectError(error.GenerationExhausted, machine.start_dma(9, 9, &io));
    try std.testing.expectEqual(@as(usize, 0), io.started);
    machine.generation = 0;
    const generation = try machine.start_dma(9, 9, &io);
    try std.testing.expectEqualSlices(gdma.Direction, &.{ .rx, .tx }, io.starts[0..io.started]);
    try std.testing.expectEqual(.fault, machine.phase);
    try std.testing.expect(!io.requests);
    try std.testing.expectEqual(null, machine.poll());
    try machine.recover_dma(&io);
    try std.testing.expectEqual(Completion{ .generation = generation, .outcome = .dma_fault }, machine.poll().?);
}

test "DMA validates every used region before a channel can start" {
    const tx: gdma.Region = .{ .address = 0x2f000000, .bytes = 4093 };
    const rx: gdma.Region = .{ .address = 0x2f002000, .bytes = 4093 };
    const output = 0x2f004000;
    const input = output + 32;
    try validate_dma(tx, rx, output, 2, input, 2);
    try validate_dma(tx, .{ .address = 0, .bytes = 0 }, output, 2, 0, 0);
    try std.testing.expectError(error.InvalidLength, validate_dma(.{ .address = tx.address, .bytes = max_dma_bytes + 1 }, .{ .address = 0, .bytes = 0 }, output, 9, 0, 0));
    try std.testing.expectError(error.InvalidMemory, validate_dma(tx, .{ .address = 0x2f07ffff, .bytes = rx.bytes }, output, 2, input, 2));
    try std.testing.expectError(error.InvalidMemory, validate_dma(tx, rx, output + 1, 2, input, 2));
    try std.testing.expectError(error.InsufficientDescriptors, validate_dma(tx, rx, output, 2, input, 1));
    try std.testing.expectError(error.OverlappingMemory, validate_dma(tx, tx, output, 2, input, 2));
    try std.testing.expectError(error.OverlappingMemory, validate_dma(tx, rx, output, 2, output + 8, 2));
    try std.testing.expectError(error.OverlappingMemory, validate_dma(tx, rx, rx.address, 2, input, 2));
}

test "DMA deadline faults before any channel poll or controller sample" {
    var machine: Machine = .{ .phase = .ready };
    var io: Test_DMA = .{ .snapshot = .{ .done = true, .fifo_error = true } };
    _ = try machine.start_dma(9, 9, &io);
    machine.service_dma(true, &io);
    try std.testing.expectEqual(.fault, machine.phase);
    try std.testing.expectEqual(Outcome.timeout, machine.outcome.?);
    try std.testing.expectEqual(@as(usize, 0), io.polls);
    try std.testing.expect(!io.requests);
    try std.testing.expect(machine.dma);
}
