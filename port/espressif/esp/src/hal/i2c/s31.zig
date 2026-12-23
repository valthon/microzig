//! S31 HP I2C master contract: segment planning over vectored buffers,
//! event decoding, the timeout field and the transaction state machine.
//! Pure; host tests import it without microzig.
//! TRM v0.2 §§26.4–26.6; IDF v6.1.1 esp_hal_i2c/esp32s31/include/hal/
//! i2c_ll.h:28-58 (FIFO, command set), 104-127 (bus timing), 1079-1100
//! (event priority).
const std = @import("std");
const i2c_logic = @import("../i2c_logic.zig");

pub const Command = i2c_logic.Command;
pub const Timing = i2c_logic.Timing;
/// FIFO depth and command registers (i2c_ll.h:28,30).
pub const fifo_bytes = 32;
pub const command_count = 8;
/// Data bytes in one segment; the first write segment also carries the
/// address byte, which keeps every segment within the FIFO.
pub const chunk_bytes = fifo_bytes - 1;
pub const Instance = enum { i2c0, i2c1 };
pub const Phase = enum { off, ready, active, draining, stopping, fault };
/// `done`: the final segment's STOP completed. `nack`: an ACK check failed
/// (missing slave or refused byte). `arbitration_lost`: unexpected with
/// arbitration detection disabled. `timeout`: SCL stuck (TO, SCL_ST_TO or
/// SCL_MAIN_ST_TO), or a stop that could not prove the bus idle.
/// `stopped`: the caller cancelled.
/// `execution_incomplete`: a FIFO fault, premature STOP or short read.
pub const Outcome = enum { done, nack, arbitration_lost, timeout, stopped, execution_incomplete };
/// Data bytes (address excluded) of completed segments, including the
/// received prefix of a short read.
pub const Completion = struct { generation: u64, outcome: Outcome, written: usize = 0, read: usize = 0 };
pub const Error = error{ Busy, Unavailable, Failed, GenerationExhausted, TargetAddressReserved, InvalidConfig, StartExpired };

/// INT_RAW bits (i2c_reg.h; asserted against the generated layout by the leaf).
pub const events = struct {
    pub const rx_fifo_overflow: u32 = 1 << 2;
    pub const end_detect: u32 = 1 << 3;
    pub const arbitration_lost: u32 = 1 << 5;
    pub const tx_fifo_underflow: u32 = 1 << 6;
    pub const trans_complete: u32 = 1 << 7;
    pub const time_out: u32 = 1 << 8;
    pub const nack: u32 = 1 << 10;
    pub const scl_st_to: u32 = 1 << 13;
    pub const scl_main_st_to: u32 = 1 << 14;
    pub const fifo_errors = rx_fifo_overflow | tx_fifo_underflow;
    pub const timeouts = time_out | scl_st_to | scl_main_st_to;
    pub const errors = fifo_errors | arbitration_lost | nack | timeouts;
    /// Every master event this driver records.
    pub const master = errors | end_detect | trans_complete;
    /// Events bits 0–18 (i2c_reg.h INT_CLR).
    pub const all: u32 = (1 << 19) - 1;
};

/// Bus timing for a source clock: i2c_logic's H2 model, because IDF's
/// S31 and H2 i2c_ll_master_cal_bus_clk and i2c_ll_master_set_bus_timing
/// differ only in the divider register. Rejects 0 and rates above 1 MHz.
pub fn calculate_timing(source_hz: u32, apb_hz: u32, frequency: u32) Error!Timing {
    return i2c_logic.calculate_timing(source_hz, apb_hz, frequency, .h2) catch error.InvalidConfig;
}

/// TO.TIME_OUT_VALUE: SCL stuck for 2^value divided I2C_SCLK cycles raises
/// TIME_OUT. About ten SCL periods, as i2c_ll.h:121-123 computes it.
pub fn timeout_value(timing: Timing) u5 {
    const period: u32 = @as(u32, timing.low) + 1 + timing.high + timing.wait_high;
    const half = @max(period / 2, 1);
    const bits: u32 = 32 - @clz(5 * half);
    return @intCast(@min(bits + 2, 23));
}

/// One loaded command list. `address` goes first into the TX FIFO.
pub const Segment = struct {
    commands: [command_count]u14 = @splat(0),
    count: u4 = 0,
    address: ?u8 = null,
    /// Data bytes from the write cursor.
    write_len: u8 = 0,
    /// Bytes the read commands leave in the RX FIFO.
    read_len: u8 = 0,
    /// Ends in STOP; END otherwise.
    final: bool = false,
    /// Cancellation list; any byte received by it is discarded with the FIFO.
    stop_only: bool = false,

    fn push(self: *Segment, command: Command) void {
        self.commands[self.count] = command.to_value();
        self.count += 1;
    }

    /// The list's WRITE command did not report done.
    fn missing_write(self: Segment, commands_done: u8) bool {
        const index: u3 = @intFromBool(self.address != null);
        const has_write = self.address != null or self.write_len != 0;
        return has_write and commands_done & (@as(u8, 1) << index) == 0;
    }

    fn stop_list(acked_read: bool) Segment {
        var segment: Segment = .{ .final = true, .stop_only = true };
        // TRM §26.6.8 and UM10204 §3.1.6: NACK the last byte before STOP.
        if (acked_read) {
            segment.push(.{ .read = .{ .ack_value = .nack, .length = 1 } });
            segment.read_len = 1;
        }
        segment.push(.stop);
        return segment;
    }
};

const ack_write = Command{ .write = .{ .ack_exp = .ack, .ack_check_en = true, .length = 1 } };

fn write_command(length: u8) Command {
    var command = ack_write;
    command.write.length = length;
    return command;
}

/// Cursor over one transaction: writes, then reads after a repeated START.
/// Zero writes and zero reads is an address-only probe (START, address,
/// STOP). Prior art: i2c.zig write/read operation chunking.
pub const Plan = struct {
    address: u7 = 0,
    write_total: usize = 0,
    read_total: usize = 0,
    written: usize = 0,
    read: usize = 0,
    write_started: bool = false,
    read_started: bool = false,

    pub fn init(address: u7, write_total: usize, read_total: usize) Plan {
        return .{ .address = address, .write_total = write_total, .read_total = read_total };
    }

    /// The next segment; call `commit` once it completes.
    pub fn next(self: *Plan) Segment {
        var segment: Segment = .{};
        const remaining_write = self.write_total - self.written;
        const remaining_read = self.read_total - self.read;
        if (!self.write_started and (self.write_total != 0 or self.read_total == 0)) {
            const n: u8 = @intCast(@min(remaining_write, chunk_bytes));
            segment.push(.start);
            segment.push(write_command(n + 1));
            segment.address = @as(u8, self.address) << 1;
            segment.write_len = n;
            segment.final = n == remaining_write and self.read_total == 0;
            self.write_started = true;
        } else if (remaining_write != 0) {
            const n: u8 = @intCast(@min(remaining_write, fifo_bytes));
            segment.push(write_command(n));
            segment.write_len = n;
            segment.final = n == remaining_write and self.read_total == 0;
        } else {
            std.debug.assert(remaining_read != 0);
            const n: u8 = @intCast(@min(remaining_read, chunk_bytes));
            if (!self.read_started) {
                // Repeated START after a write segment's END, or the first START.
                segment.push(.start);
                segment.push(write_command(1));
                segment.address = @as(u8, self.address) << 1 | 1;
                self.read_started = true;
            }
            const more = n != remaining_read;
            for (i2c_logic.read_commands(n, more)) |command| {
                if (command) |value| segment.push(value);
            }
            segment.read_len = n;
            segment.final = !more;
        }
        segment.push(if (segment.final) .stop else .end);
        return segment;
    }

    pub fn commit(self: *Plan, segment: Segment, received: u8) void {
        self.written += segment.write_len;
        self.read += received;
    }
};

/// Admission runs in foreground. Empty entries contribute no bytes.
pub fn admitted_total(chunks: anytype) error{InvalidConfig}!usize {
    var sum: usize = 0;
    for (chunks) |chunk| {
        sum = std.math.add(usize, sum, chunk.len) catch return error.InvalidConfig;
    }
    return sum;
}

/// A forward-only cursor that prepares at most one FIFO's worth of spans.
/// Preparation resumes at the next descriptor after a run of empty entries.
pub fn VectorCursor(comptime Slice: type, comptime capacity: usize) type {
    return struct {
        index: usize = 0,
        offset: usize = 0,
        spans: [capacity]Slice = undefined,
        span_count: usize = 0,
        prepared: usize = 0,

        const Self = @This();

        /// Visit at most capacity descriptors per call. Each cached span
        /// contains at least one byte, so copying visits at most length spans.
        pub fn prepare(self: *Self, chunks: []const Slice, length: usize) bool {
            std.debug.assert(length <= capacity);
            for (0..capacity) |_| {
                if (self.prepared >= length) break;
                const chunk = chunks[self.index];
                const n = @min(chunk.len - self.offset, length - self.prepared);
                if (n != 0) {
                    self.spans[self.span_count] = chunk[self.offset..][0..n];
                    self.span_count += 1;
                    self.prepared += n;
                    self.offset += n;
                }
                if (self.offset == chunk.len) {
                    self.index += 1;
                    self.offset = 0;
                }
            }
            return self.prepared >= length;
        }

        /// Move the prepared prefix. A shorter prefix is used only for a
        /// terminal short RX, when any unconsumed spans can be dropped.
        pub fn copy(self: *Self, bytes: if (Slice == []const u8) []u8 else []const u8) void {
            if (bytes.len == 0) return;
            std.debug.assert(bytes.len <= self.prepared);
            var remaining = bytes;
            for (self.spans[0..self.span_count]) |span| {
                const n = @min(span.len, remaining.len);
                if (Slice == []const u8) {
                    @memcpy(remaining[0..n], span[0..n]);
                } else {
                    @memcpy(span[0..n], remaining[0..n]);
                }
                remaining = remaining[n..];
                if (remaining.len == 0) break;
            }
            self.span_count = 0;
            self.prepared = 0;
        }
    };
}

/// Address admission, as i2c.zig: general call may be written; reads and
/// every other reserved address are refused.
pub fn check_address(address: u7, reads: bool) Error!void {
    switch (address) {
        0 => if (reads) return error.TargetAddressReserved,
        1...7, 0x78...0x7f => return error.TargetAddressReserved,
        else => {},
    }
}

/// Events captured under the mask, before W1C. `idle`: BUS_BUSY reads 0
/// and no command list is running.
pub const Snapshot = struct {
    boundary: bool = false,
    complete: bool = false,
    nack: bool = false,
    arbitration_lost: bool = false,
    timeout: bool = false,
    idle: bool = false,
    fifo_error: bool = false,
    rx_available: u8 = fifo_bytes,
    commands_done: u8 = 0xff,

    pub fn decode(raw: u32, bus_busy: bool, rx_available: u8, commands_done: u8) Snapshot {
        return .{
            .boundary = raw & events.end_detect != 0,
            .complete = raw & events.trans_complete != 0,
            .nack = raw & events.nack != 0,
            .arbitration_lost = raw & events.arbitration_lost != 0,
            .timeout = raw & events.timeouts != 0,
            .idle = !bus_busy,
            .fifo_error = raw & events.fifo_errors != 0,
            .rx_available = rx_available,
            .commands_done = commands_done,
        };
    }
};

/// What the leaf does next, inside the same mask.
pub const Action = enum {
    none,
    /// Load and start the next payload list.
    load,
    /// Load and start the cancellation list.
    send_stop,
    /// FSM reset and hardware bus clear (i2c_master.c:110-150).
    reset_fsm,
};

pub const Step = struct {
    action: Action = .none,
    /// RX bytes available from the segment that just completed.
    drain: u8 = 0,
    shortfall: u8 = 0,
};

/// One bus's transaction. The first failure is retained and wins over a
/// later STOP; a final segment that completed before a stop request wins
/// over stopped; an END boundary never completes a transaction.
pub const Machine = struct {
    phase: Phase = .off,
    generation: u64 = 0,
    terminal: ?Completion = null,
    outcome: ?Outcome = null,
    plan: Plan = .{},
    segment: Segment = .{},
    /// A command list is in flight or queued for this service step to trigger.
    segment_open: bool = false,
    /// END was committed and the next list has yet to be selected.
    end_pending: bool = false,
    /// A cancellation list was issued or a NACK triggered automatic STOP.
    stop_issued: bool = false,
    /// The service path has already requested an FSM reset this generation.
    fsm_reset: bool = false,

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

    pub fn check_submit(self: *const Machine, address: u7, read_total: usize, expired: bool) Error!void {
        try self.configure();
        try check_address(address, read_total != 0);
        if (self.generation == std.math.maxInt(u64)) return error.GenerationExhausted;
        if (expired) return error.StartExpired;
    }

    /// Admit a transaction and return the first segment to load.
    pub fn start(self: *Machine, address: u7, write_total: usize, read_total: usize) Error!u64 {
        try self.check_submit(address, read_total, false);
        self.generation += 1;
        self.outcome = null;
        self.plan = Plan.init(address, write_total, read_total);
        self.segment = self.plan.next();
        self.segment_open = true;
        self.end_pending = false;
        self.stop_issued = false;
        self.fsm_reset = false;
        self.phase = .active;
        return self.generation;
    }

    pub fn record(self: *Machine, snapshot: Snapshot) Step {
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
        // i2c_ll.h:1079-1100 priority: arbitration, NACK, timeout.
        const failure: ?Outcome = if (snapshot.arbitration_lost)
            .arbitration_lost
        else if (snapshot.nack)
            .nack
        else if (snapshot.timeout)
            .timeout
        else if (snapshot.fifo_error)
            .execution_incomplete
        else
            null;
        if (failure) |outcome| {
            // The first failure is kept; it replaces stopped and done.
            if (self.outcome == null or self.outcome == .stopped or self.outcome == .done) self.outcome = outcome;
            const acked_read = self.end_pending and self.segment.read_len != 0;
            // SCL held low at END can time out before the next service
            // (TRM §26.6.4.1). The list had finished, so keep its bytes.
            if (outcome == .timeout and self.segment_open and snapshot.boundary and
                !self.segment.final and !self.segment.missing_write(snapshot.commands_done))
            {
                step.drain = @min(self.segment.read_len, snapshot.rx_available);
                step.shortfall = self.segment.read_len - step.drain;
                self.plan.commit(self.segment, step.drain);
            }
            self.end_pending = false;
            self.segment_open = false;
            self.phase = .stopping;
            if (!self.fsm_reset) {
                // NACK alone normally sends STOP (i2c_master.c:588-605).
                // An error during STOP or a concurrent fault needs recovery
                // even if the controller already reports idle (TRM §26.4.9).
                if (self.stop_issued or acked_read or snapshot.arbitration_lost or snapshot.timeout or snapshot.fifo_error) {
                    self.fsm_reset = true;
                    step.action = .reset_fsm;
                } else {
                    self.stop_issued = true;
                }
            }
        } else if (self.end_pending and snapshot.complete) {
            self.end_pending = false;
            self.outcome = .execution_incomplete;
            self.phase = .stopping;
        } else if (self.segment_open) {
            const segment = self.segment;
            // TRANS_COMPLETE reports any STOP, including one before a
            // nonfinal list's END (TRM v0.2 §26.7).
            const missing_write = segment.missing_write(snapshot.commands_done);
            if (snapshot.complete and (!segment.final or missing_write)) {
                self.segment_open = false;
                self.outcome = .execution_incomplete;
                self.phase = .stopping;
            } else if (if (segment.final) snapshot.complete else snapshot.boundary) {
                self.segment_open = false;
                if (missing_write) {
                    self.outcome = .execution_incomplete;
                    self.phase = .stopping;
                } else if (!segment.stop_only) {
                    step.drain = @min(segment.read_len, snapshot.rx_available);
                    step.shortfall = segment.read_len - step.drain;
                    self.plan.commit(segment, step.drain);
                    if (step.shortfall != 0) {
                        self.outcome = .execution_incomplete;
                        self.phase = .stopping;
                    }
                }
                if (segment.final and !segment.stop_only) {
                    if (self.outcome == null or self.outcome == .stopped) self.outcome = .done;
                    if (self.phase == .active) self.phase = .draining;
                } else if (!segment.final) {
                    self.end_pending = true;
                }
            }
        }
        if (self.phase != .active and self.outcome != null and !self.segment_open and !self.end_pending and snapshot.idle and step.action == .none)
            self.finish();
        return step;
    }

    /// Select a list only after the completed segment's counts and RX data
    /// have been committed and the caller has authorized another launch.
    pub fn continue_at_end(self: *Machine) Action {
        if (!self.end_pending) return .none;
        self.end_pending = false;
        self.segment_open = true;
        if (self.phase == .active) {
            self.segment = self.plan.next();
            return .load;
        }
        self.segment = Segment.stop_list(self.segment.read_len != 0);
        self.stop_issued = true;
        return .send_stop;
    }

    // Host state-machine tests that model immediate continuation.
    pub fn reconcile(self: *Machine, snapshot: Snapshot) Step {
        var step = self.record(snapshot);
        if (step.action == .none) step.action = self.continue_at_end();
        return step;
    }

    /// Check the last raw read before the continuation trigger. If an error
    /// arrived since reconciliation, leave it latched for the next snapshot
    /// and drop the pending launch. Counts already committed at END stay.
    pub fn confirm_continuation(self: *Machine, raw: u32) bool {
        if (raw & events.errors == 0) return true;
        self.segment_open = false;
        self.stop_issued = false;
        return false;
    }

    /// Call only after reconciling latched events under the same mask. A
    /// running segment is never cut: STOP follows its END, or its own STOP
    /// ends the transaction.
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

    pub fn failed_stop(self: *Machine) void {
        if (self.phase == .active or self.phase == .draining or self.phase == .stopping) {
            self.outcome = .timeout;
            self.end_pending = false;
            self.segment_open = false;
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
        return .{ .generation = self.generation, .outcome = outcome, .written = self.plan.written, .read = self.plan.read };
    }

    fn finish(self: *Machine) void {
        self.terminal = self.completion(self.outcome.?);
        self.phase = .ready;
    }

    pub fn poll(self: *Machine) ?Completion {
        const result = self.terminal;
        self.terminal = null;
        if (result != null) self.outcome = null;
        return result;
    }

    pub fn deinit(self: *Machine) Error!void {
        if (self.phase == .off) return;
        try self.configure();
        self.phase = .off;
    }
};

fn decode_command(value: u14) struct { opcode: u3, length: u8, ack_check: bool, ack_value: u1 } {
    return .{
        .opcode = @intCast(value >> 11),
        .length = @truncate(value),
        .ack_check = value & (1 << 8) != 0,
        .ack_value = @intCast((value >> 10) & 1),
    };
}

const opcode_rstart = 6;
const opcode_write = 1;
const opcode_read = 3;
const opcode_stop = 2;
const opcode_end = 4;

/// Replays a plan's segments as a bus trace and checks the protocol:
/// RSTART before each addressed phase, write length = address + data,
/// every read byte counted, last read NACKed, exactly one STOP at the end.
const Trace = struct {
    starts: usize = 0,
    stops: usize = 0,
    writes: usize = 0,
    reads: usize = 0,
    last_read_nack: ?bool = null,
    segments: usize = 0,
};

fn replay(address: u7, write_total: usize, read_total: usize) !Trace {
    var plan = Plan.init(address, write_total, read_total);
    var trace: Trace = .{};
    while (true) {
        const segment = plan.next();
        trace.segments += 1;
        try std.testing.expect(segment.count <= command_count);
        var write_bytes: usize = 0;
        var read_bytes: usize = 0;
        for (segment.commands[0..segment.count], 0..) |value, index| {
            const command = decode_command(value);
            switch (command.opcode) {
                opcode_rstart => {
                    trace.starts += 1;
                    try std.testing.expect(segment.address != null);
                },
                opcode_write => {
                    try std.testing.expect(command.ack_check and command.length != 0);
                    write_bytes += command.length;
                },
                opcode_read => {
                    try std.testing.expect(command.length != 0);
                    read_bytes += command.length;
                    trace.last_read_nack = command.ack_value == 1;
                },
                opcode_stop => {
                    trace.stops += 1;
                    try std.testing.expectEqual(@as(usize, segment.count - 1), index);
                },
                opcode_end => try std.testing.expectEqual(@as(usize, segment.count - 1), index),
                else => return error.UnexpectedOpcode,
            }
        }
        const address_bytes: usize = @intFromBool(segment.address != null);
        try std.testing.expectEqual(write_bytes, segment.write_len + address_bytes);
        try std.testing.expectEqual(read_bytes, segment.read_len);
        try std.testing.expect(write_bytes <= fifo_bytes and read_bytes <= fifo_bytes);
        if (segment.address) |byte| try std.testing.expectEqual(@as(u8, address) << 1, byte & 0xfe);
        trace.writes += segment.write_len;
        trace.reads += segment.read_len;
        plan.commit(segment, segment.read_len);
        if (segment.final) break;
        if (trace.segments > 1000) return error.Runaway;
    }
    try std.testing.expectEqual(write_total, plan.written);
    try std.testing.expectEqual(read_total, plan.read);
    return trace;
}

test "s31_i2c_combined_nack_stop" {
    // Combined write/read: one START, one repeated START, last byte NACKed,
    // one STOP, across FIFO and command-list boundaries.
    for ([_]usize{ 0, 1, 30, 31, 32, 63, 64, 100 }) |writes| {
        for ([_]usize{ 0, 1, 2, 31, 32, 62, 63, 100 }) |reads| {
            const trace = try replay(0x42, writes, reads);
            try std.testing.expectEqual(writes, trace.writes);
            try std.testing.expectEqual(reads, trace.reads);
            try std.testing.expectEqual(@as(usize, 1), trace.stops);
            const expected_starts: usize = if (writes != 0 and reads != 0) 2 else 1;
            try std.testing.expectEqual(expected_starts, trace.starts);
            if (reads != 0) try std.testing.expectEqual(@as(?bool, true), trace.last_read_nack);
        }
    }
    // Address-only probe: START, address with write bit, STOP.
    var probe = Plan.init(0x42, 0, 0);
    const only = probe.next();
    try std.testing.expectEqual(@as(u4, 3), only.count);
    try std.testing.expectEqual(@as(?u8, 0x84), only.address);
    try std.testing.expect(only.final);
    // Read address carries the read bit.
    var read_plan = Plan.init(0x42, 0, 4);
    try std.testing.expectEqual(@as(?u8, 0x85), read_plan.next().address);

    // A missing slave NACKs the address: the outcome is nack, never done,
    // even though the controller's own STOP raises TRANS_COMPLETE.
    var machine: Machine = .{};
    try machine.claim();
    const generation = try machine.start(0x42, 4, 4);
    var step = machine.reconcile(.{ .nack = true, .complete = true });
    try std.testing.expectEqual(Action.none, step.action);
    try std.testing.expectEqual(Phase.stopping, machine.phase);
    try std.testing.expect(machine.poll() == null);
    // The bus is idle only after that STOP.
    step = machine.reconcile(.{ .idle = true });
    try std.testing.expectEqual(Completion{ .generation = generation, .outcome = .nack }, machine.poll().?);
    // NACK in a later segment keeps the completed segments' counts.
    _ = try machine.start(0x42, 40, 0);
    step = machine.reconcile(.{ .boundary = true });
    try std.testing.expectEqual(Action.load, step.action);
    try std.testing.expectEqual(@as(usize, 31), machine.plan.written);
    _ = machine.reconcile(.{ .nack = true, .idle = true });
    const partial = machine.poll().?;
    try std.testing.expectEqual(Outcome.nack, partial.outcome);
    try std.testing.expectEqual(@as(usize, 31), partial.written);
    // Arbitration loss wins over NACK and needs an FSM reset.
    _ = try machine.start(0x42, 1, 0);
    step = machine.reconcile(.{ .nack = true, .arbitration_lost = true });
    try std.testing.expectEqual(Action.reset_fsm, step.action);
    _ = machine.reconcile(.{ .idle = true });
    try std.testing.expectEqual(Outcome.arbitration_lost, machine.poll().?.outcome);
    // Reserved addresses: general call may be written, never read.
    _ = try machine.start(0, 1, 0);
    _ = machine.reconcile(.{ .complete = true, .idle = true });
    try std.testing.expectEqual(Outcome.done, machine.poll().?.outcome);
    try std.testing.expectError(error.TargetAddressReserved, machine.start(0, 0, 1));
    try std.testing.expectError(error.TargetAddressReserved, machine.start(0x78, 1, 0));
    try std.testing.expectError(error.TargetAddressReserved, machine.start(3, 1, 0));
}

test "s31_i2c_timing_boundaries" {
    const xtal = 40_000_000;
    // Standard, fast and fast-plus rates fit the S31 fields from XTAL.
    for ([_]u32{ 100_000, 400_000, 1_000_000 }) |rate| {
        const timing = try calculate_timing(xtal, 40_000_000, rate);
        const period = (@as(u64, timing.low) + 1 + timing.high + timing.wait_high) * (@as(u64, timing.divider) + 1);
        // The wire period is at least the requested one (no overclock).
        try std.testing.expect(period * rate >= xtal);
        try std.testing.expect(timing.sda_sample > timing.wait_high and timing.sda_sample < timing.high);
        const value = timeout_value(timing);
        try std.testing.expect(value >= 2 and value <= 23);
        // 2^value cycles exceed five half periods (i2c_ll.h:121-123).
        try std.testing.expect((@as(u64, 1) << value) >= 5 * (period / (@as(u64, timing.divider) + 1)) / 2);
    }
    // Zero, above Fast-mode Plus and unrepresentably slow rates are refused.
    try std.testing.expectError(error.InvalidConfig, calculate_timing(xtal, 40_000_000, 0));
    try std.testing.expectError(error.InvalidConfig, calculate_timing(xtal, 40_000_000, 1_000_001));
    try std.testing.expectError(error.InvalidConfig, calculate_timing(xtal, 40_000_000, 100));
    try std.testing.expectError(error.InvalidConfig, calculate_timing(0, 40_000_000, 100_000));
    // The slowest rate the divider and phase fields admit, and the one below it.
    var slowest: u32 = 1;
    while (std.meta.isError(calculate_timing(xtal, 40_000_000, slowest))) slowest += 1;
    try std.testing.expect(slowest > 1 and slowest <= 100_000);
    try std.testing.expectError(error.InvalidConfig, calculate_timing(xtal, 40_000_000, slowest - 1));
    try std.testing.expect(timeout_value(try calculate_timing(xtal, 40_000_000, slowest)) <= 23);
}

test "s31_i2c_transition_and_stop" {
    var machine: Machine = .{};
    try machine.claim();
    try std.testing.expectError(error.Busy, machine.claim());
    // A multi-segment write: END boundaries are progress, not completion.
    const first = try machine.start(0x10, 70, 5);
    var step = machine.reconcile(.{ .boundary = true, .idle = true });
    try std.testing.expectEqual(Action.load, step.action);
    try std.testing.expectEqual(Phase.active, machine.phase);
    try std.testing.expectError(error.Busy, machine.start(0x10, 1, 0));
    step = machine.reconcile(.{ .boundary = true });
    try std.testing.expectEqual(Action.load, step.action);
    // Last write segment ends with END for the repeated START.
    try std.testing.expect(!machine.segment.final);
    step = machine.reconcile(.{ .boundary = true });
    try std.testing.expectEqual(Action.load, step.action);
    try std.testing.expectEqual(@as(?u8, 0x21), machine.segment.address);
    // The read segment's STOP completes; draining waits for bus idle.
    step = machine.reconcile(.{ .complete = true });
    try std.testing.expectEqual(@as(u8, 5), step.drain);
    try std.testing.expectEqual(Phase.draining, machine.phase);
    try std.testing.expectError(error.Busy, machine.configure());
    _ = machine.reconcile(.{ .idle = true });
    try std.testing.expectEqual(Completion{ .generation = first, .outcome = .done, .written = 70, .read = 5 }, machine.poll().?);
    try std.testing.expect(machine.poll() == null);

    // Cancel mid-segment: the segment runs to END, then STOP; stopped.
    const cancelled = try machine.start(0x10, 40, 0);
    try machine.cancel();
    try std.testing.expectEqual(Phase.stopping, machine.phase);
    // Idle before the running segment reports is not a stop proof.
    _ = machine.reconcile(.{ .idle = true });
    try std.testing.expectEqual(Phase.stopping, machine.phase);
    step = machine.reconcile(.{ .boundary = true });
    try std.testing.expectEqual(Action.send_stop, step.action);
    try std.testing.expect(machine.segment.stop_only);
    _ = machine.reconcile(.{ .complete = true, .idle = true });
    try std.testing.expectEqual(Completion{ .generation = cancelled, .outcome = .stopped, .written = 31 }, machine.poll().?);
    // A final segment that completed before cancel wins over stopped.
    _ = try machine.start(0x10, 2, 0);
    try machine.cancel();
    _ = machine.reconcile(.{ .complete = true, .idle = true });
    try std.testing.expectEqual(Outcome.done, machine.poll().?.outcome);
    // Stale events in ready are acknowledged without a result.
    _ = machine.reconcile(.{ .complete = true, .nack = true, .idle = true });
    try std.testing.expect(machine.poll() == null);
    // Timeout: FSM reset, then the stop fails; recovery publishes timeout.
    _ = try machine.start(0x10, 1, 0);
    step = machine.reconcile(.{ .timeout = true });
    try std.testing.expectEqual(Action.reset_fsm, step.action);
    // A second error is not a second reset; the first failure is kept.
    step = machine.reconcile(.{ .nack = true });
    try std.testing.expectEqual(Action.none, step.action);
    try std.testing.expectEqual(Outcome.timeout, machine.outcome.?);
    machine.failed_stop();
    try std.testing.expect(machine.poll() == null);
    try std.testing.expectError(error.Failed, machine.start(0x10, 1, 0));
    try std.testing.expectError(error.Failed, machine.deinit());
    try std.testing.expectError(error.Failed, machine.cancel());
    try std.testing.expectError(error.Failed, machine.recover(false));
    try machine.recover(true);
    try std.testing.expectEqual(Outcome.timeout, machine.poll().?.outcome);
    try machine.deinit();
    try std.testing.expectEqual(Phase.off, machine.phase);
}

test "s31_peripheral_transition_matrix I2C admission covers every phase" {
    const phases = [_]Phase{ .off, .ready, .active, .draining, .stopping, .fault };
    const configure = [_]?Error{ error.Unavailable, null, error.Busy, error.Busy, error.Busy, error.Failed };
    const cancel = [_]?Error{ error.Unavailable, null, null, null, null, error.Failed };
    const recover = [_]?Error{ error.Unavailable, null, error.Busy, error.Busy, error.Busy, null };
    const deinit = [_]?Error{ null, null, error.Busy, error.Busy, error.Busy, error.Failed };
    for (phases, configure, cancel, recover, deinit) |phase, expected_configure, expected_cancel, expected_recover, expected_deinit| {
        var machine: Machine = .{ .phase = phase };
        try std.testing.expectError(expected_configure orelse error.StartExpired, machine.check_submit(0x10, 0, true));
        if (expected_configure) |err| try std.testing.expectError(err, machine.configure()) else try machine.configure();
        if (expected_configure) |err| try std.testing.expectError(err, machine.start(0x10, 1, 0)) else _ = try machine.start(0x10, 1, 0);
        machine = .{ .phase = phase };
        if (expected_recover) |err| try std.testing.expectError(err, machine.recover(true)) else try machine.recover(true);
        machine = .{ .phase = phase };
        if (expected_cancel) |err| try std.testing.expectError(err, machine.cancel()) else try machine.cancel();
        machine = .{ .phase = phase };
        if (expected_deinit) |err| try std.testing.expectError(err, machine.deinit()) else try machine.deinit();
    }
    var unread: Machine = .{ .phase = .ready, .terminal = .{ .generation = 1, .outcome = .done } };
    try std.testing.expectError(error.Busy, unread.check_submit(0x10, 0, true));
    try std.testing.expectError(error.TargetAddressReserved, (Machine{ .phase = .ready }).check_submit(1, 0, true));
    try std.testing.expectError(error.Busy, unread.start(0x10, 1, 0));
    try std.testing.expectError(error.Busy, unread.recover(true));
    try std.testing.expectError(error.Busy, unread.deinit());
    var exhausted: Machine = .{ .phase = .ready, .generation = std.math.maxInt(u64) };
    try std.testing.expectError(error.GenerationExhausted, exhausted.start(0x10, 1, 0));
}

test "vectored gather and scatter cross chunk boundaries" {
    const a = [_]u8{ 1, 2, 3 };
    const c = [_]u8{ 4, 5, 6, 7 };
    const chunks = [_][]const u8{ &a, &c };
    var out: [4]u8 = undefined;
    var tx_cursor: VectorCursor([]const u8, fifo_bytes) = .{ .offset = 2 };
    try std.testing.expect(tx_cursor.prepare(&chunks, out.len));
    tx_cursor.copy(&out);
    try std.testing.expectEqualSlices(u8, &.{ 3, 4, 5, 6 }, &out);
    try std.testing.expectEqual(@as(usize, 7), try admitted_total(&chunks));
    var x: [2]u8 = @splat(0);
    var y: [3]u8 = @splat(0);
    const sinks = [_][]u8{ &x, &y };
    var rx_cursor: VectorCursor([]u8, fifo_bytes) = .{ .offset = 1 };
    try std.testing.expect(rx_cursor.prepare(&sinks, 3));
    rx_cursor.copy(&.{ 9, 8, 7 });
    try std.testing.expectEqualSlices(u8, &.{ 0, 9 }, &x);
    try std.testing.expectEqualSlices(u8, &.{ 8, 7, 0 }, &y);
}

test "recovery action needs a later idle snapshot" {
    for ([_]bool{ false, true }) |arbitration| {
        var machine: Machine = .{};
        try machine.claim();
        _ = try machine.start(0x42, 1, 0);
        const step = machine.reconcile(.{ .timeout = !arbitration, .arbitration_lost = arbitration, .idle = true });
        try std.testing.expectEqual(Action.reset_fsm, step.action);
        try std.testing.expectEqual(Phase.stopping, machine.phase);
        try std.testing.expect(machine.poll() == null);
        try std.testing.expectError(error.Busy, machine.start(0x42, 1, 0));
        _ = machine.reconcile(.{});
        try std.testing.expect(machine.poll() == null);
        _ = machine.reconcile(.{ .idle = true });
        try std.testing.expectEqual(if (arbitration) Outcome.arbitration_lost else Outcome.timeout, machine.poll().?.outcome);
    }
}

fn expect_stop_list_recovery(raw: u32, outcome: Outcome) !void {
    var machine: Machine = .{};
    try machine.claim();
    const generation = try machine.start(0x42, 40, 0);
    try machine.cancel();
    try std.testing.expectEqual(Action.send_stop, machine.reconcile(.{ .boundary = true }).action);

    const failure = Snapshot.decode(raw, false, 0, 0);
    try std.testing.expectEqual(Action.reset_fsm, machine.reconcile(failure).action);
    try std.testing.expectEqual(Phase.stopping, machine.phase);
    try std.testing.expectEqual(null, machine.poll());

    // Another error while the bus clear is running must not reset again.
    try std.testing.expectEqual(Action.none, machine.reconcile(Snapshot.decode(raw, true, 0, 0)).action);
    try std.testing.expectEqual(null, machine.poll());
    try std.testing.expectEqual(Action.none, machine.reconcile(.{ .idle = true }).action);
    try std.testing.expectEqual(Completion{ .generation = generation, .outcome = outcome, .written = chunk_bytes }, machine.poll().?);
    try std.testing.expectEqual(null, machine.poll());
}

test "I2C timeout during STOP resets once" {
    try expect_stop_list_recovery(events.timeouts, .timeout);

    // A timeout can also interrupt the controller's automatic STOP.
    var machine: Machine = .{};
    try machine.claim();
    const generation = try machine.start(0x42, 1, 0);
    try std.testing.expectEqual(Action.none, machine.reconcile(.{ .nack = true }).action);
    try std.testing.expectEqual(Action.reset_fsm, machine.reconcile(.{ .timeout = true, .idle = true }).action);
    try std.testing.expectEqual(null, machine.poll());
    _ = machine.reconcile(.{ .idle = true });
    try std.testing.expectEqual(Completion{ .generation = generation, .outcome = .nack }, machine.poll().?);
}

test "I2C FIFO error during STOP resets once" {
    try expect_stop_list_recovery(events.tx_fifo_underflow, .execution_incomplete);
}

test "I2C arbitration loss during STOP resets once" {
    try expect_stop_list_recovery(events.arbitration_lost, .arbitration_lost);
}

test "I2C NACK during STOP resets once" {
    try expect_stop_list_recovery(events.nack, .nack);
}

test "I2C cancel after first or continuation launch and during STOP" {
    for ([_]bool{ false, true }) |continuation| {
        var machine: Machine = .{};
        try machine.claim();
        _ = try machine.start(0x20, 100, 0);
        if (continuation)
            try std.testing.expectEqual(Action.load, machine.reconcile(.{ .boundary = true }).action);
        machine.inhibit_load = true;
        try std.testing.expectEqual(Action.send_stop, machine.reconcile(.{ .boundary = true }).action);
        try machine.cancel();
        try std.testing.expectEqual(Action.none, machine.reconcile(.{}).action);
        try std.testing.expectEqual(Action.none, machine.reconcile(.{ .complete = true, .idle = true }).action);
        try std.testing.expectEqual(Outcome.stopped, machine.poll().?.outcome);
    }
}

test "I2C write_blocking empty scalar admission" {
    const src: []const u8 = &.{};
    var storage: [0]u8 = .{};
    const dst: []u8 = &storage;
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]const u8{src}));
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]u8{dst}));
}

test "I2C read_blocking empty scalar admission" {
    const src: []const u8 = &.{};
    var storage: [0]u8 = .{};
    const dst: []u8 = &storage;
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]const u8{src}));
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]u8{dst}));
}

test "I2C write_then_read_blocking empty scalar admission" {
    const src: []const u8 = &.{};
    var storage: [0]u8 = .{};
    const dst: []u8 = &storage;
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]const u8{src}));
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]u8{dst}));
}

test "SPI write_blocking empty scalar admission" {
    const src: []const u8 = &.{};
    var storage: [0]u8 = .{};
    const dst: []u8 = &storage;
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]const u8{src}));
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]u8{dst}));
}

test "SPI read_blocking empty scalar admission" {
    const src: []const u8 = &.{};
    var storage: [0]u8 = .{};
    const dst: []u8 = &storage;
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]const u8{src}));
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]u8{dst}));
}

test "SPI transceive_blocking empty scalar admission" {
    const src: []const u8 = &.{};
    var storage: [0]u8 = .{};
    const dst: []u8 = &storage;
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]const u8{src}));
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]u8{dst}));
}

test "I2C combined scalar admission permits either empty side" {
    var storage: [1]u8 = .{1};
    const empty: []u8 = storage[0..0];
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]const u8{empty}));
    try std.testing.expectEqual(@as(usize, 1), try admitted_total(&[_][]u8{&storage}));
    try std.testing.expectEqual(@as(usize, 1), try admitted_total(&[_][]const u8{&storage}));
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&[_][]u8{empty}));
}

test "portable scalar vtable lists admit arbitrary zero-total vectors" {
    const entries: [4096][]const u8 = @splat(&.{});
    try std.testing.expectEqual(@as(usize, 0), try admitted_total(&entries));
}

test "short final I2C RX publishes only the received prefix" {
    var machine: Machine = .{};
    try machine.claim();
    const generation = try machine.start(0x3c, 0, 5);
    const step = machine.reconcile(.{ .complete = true, .rx_available = 2 });
    try std.testing.expectEqual(@as(u8, 2), step.drain);
    try std.testing.expectEqual(@as(u8, 3), step.shortfall);
    try std.testing.expect(machine.poll() == null);
    _ = machine.reconcile(.{ .idle = true });
    try std.testing.expectEqual(Completion{ .generation = generation, .outcome = .execution_incomplete, .read = 2 }, machine.poll().?);
}

test "short I2C RX at END stops without loading another read" {
    var machine: Machine = .{};
    try machine.claim();
    const generation = try machine.start(0x3c, 1, 65);
    try std.testing.expectEqual(Action.load, machine.reconcile(.{ .boundary = true }).action);
    try std.testing.expectEqual(Action.load, machine.reconcile(.{ .boundary = true, .rx_available = 31 }).action);
    const step = machine.reconcile(.{ .boundary = true, .rx_available = 3 });
    try std.testing.expectEqual(Action.send_stop, step.action);
    try std.testing.expectEqual(@as(u8, 3), step.drain);
    try std.testing.expectEqual(@as(u8, 28), step.shortfall);
    try std.testing.expect(machine.poll() == null);
    _ = machine.reconcile(.{ .complete = true, .idle = true });
    try std.testing.expectEqual(Completion{ .generation = generation, .outcome = .execution_incomplete, .written = 1, .read = 34 }, machine.poll().?);
}

test "I2C rejects premature STOP and an unexecuted write" {
    var machine: Machine = .{};
    try machine.claim();
    const early = try machine.start(0x3c, 40, 0);
    _ = machine.reconcile(.{ .complete = true, .idle = true });
    try std.testing.expectEqual(Completion{ .generation = early, .outcome = .execution_incomplete }, machine.poll().?);

    const missing = try machine.start(0x3c, 1, 0);
    _ = machine.reconcile(.{ .complete = true, .idle = true, .commands_done = 0b001 });
    try std.testing.expectEqual(Completion{ .generation = missing, .outcome = .execution_incomplete }, machine.poll().?);

    const probe = try machine.start(0x3c, 0, 0);
    _ = machine.reconcile(.{ .complete = true, .idle = true, .commands_done = 0b001 });
    try std.testing.expectEqual(Completion{ .generation = probe, .outcome = .execution_incomplete }, machine.poll().?);

    const continued = try machine.start(0x3c, 70, 0);
    try std.testing.expectEqual(Action.load, machine.reconcile(.{ .boundary = true, .commands_done = 0b010 }).action);
    try std.testing.expectEqual(Action.send_stop, machine.reconcile(.{ .boundary = true, .commands_done = 0 }).action);
    _ = machine.reconcile(.{ .complete = true, .idle = true });
    try std.testing.expectEqual(Completion{ .generation = continued, .outcome = .execution_incomplete, .written = chunk_bytes }, machine.poll().?);
}

test "I2C FIFO transfer errors take precedence over completion" {
    for ([_]u32{ events.tx_fifo_underflow, events.rx_fifo_overflow }) |flag| {
        var machine: Machine = .{};
        try machine.claim();
        const generation = try machine.start(0x3c, 1, 0);
        const step = machine.reconcile(Snapshot.decode(events.trans_complete | flag, false, 1, 0xff));
        try std.testing.expectEqual(Action.reset_fsm, step.action);
        try std.testing.expectEqual(@as(u8, 0), step.drain);
        try std.testing.expect(machine.poll() == null);
        _ = machine.reconcile(.{ .idle = true });
        try std.testing.expectEqual(Completion{ .generation = generation, .outcome = .execution_incomplete }, machine.poll().?);
    }
}

test "I2C cancelled read NACKs and discards the tail" {
    for ([_]bool{ false, true }) |short| {
        for ([_]bool{ false, true }) |timeout| {
            var machine: Machine = .{};
            try machine.claim();
            const generation = try machine.start(0x42, 0, 40);
            if (!short) try machine.cancel();
            const received: u8 = if (short) 3 else chunk_bytes;
            const step = machine.reconcile(.{ .boundary = true, .rx_available = received });
            try std.testing.expectEqual(Action.send_stop, step.action);
            try std.testing.expectEqual(received, step.drain);
            try std.testing.expectEqual(@as(u4, 2), machine.segment.count);
            try std.testing.expectEqual((Command{ .read = .{ .ack_value = .nack, .length = 1 } }).to_value(), machine.segment.commands[0]);
            try std.testing.expectEqual((@as(Command, .stop)).to_value(), machine.segment.commands[1]);

            if (timeout) {
                try std.testing.expectEqual(Action.reset_fsm, machine.reconcile(.{ .timeout = true }).action);
                try std.testing.expectEqual(Action.none, machine.reconcile(.{ .timeout = true }).action);
            }
            const end = machine.reconcile(.{ .complete = !timeout, .idle = true, .rx_available = 1 });
            try std.testing.expectEqual(@as(u8, 0), end.drain);
            const outcome: Outcome = if (short) .execution_incomplete else if (timeout) .timeout else .stopped;
            try std.testing.expectEqual(Completion{ .generation = generation, .outcome = outcome, .read = received }, machine.poll().?);
        }
    }
}
