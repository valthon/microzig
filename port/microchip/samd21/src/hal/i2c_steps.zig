//! The transaction state machine of i2c.zig, without registers. See docs/design/samd21-sercom.md.
//! "DS" is DS40001882L.
const std = @import("std");
const sercom = @import("sercom.zig");

pub const Error = error{
    /// Nothing answered the address.
    DeviceNotPresent,
    /// The device refused a byte.
    NoAcknowledge,
    ArbitrationLost,
    BusError,
    Timeout,
    /// Something holds a line low, also after the recovery.
    BusStuck,
    /// The bus has a transaction, or another driver holds the SERCOM.
    Busy,
    /// A read of no bytes.
    NoData,
};

pub const Transaction = struct {
    address: u7,
    write: []const []const u8 = &.{},
    /// Without this, a transaction without any byte still sends the address.
    read: ?[]const []u8 = null,

    fn length(transaction: Transaction) usize {
        return size(transaction.write) + if (transaction.read) |chunks| size(chunks) else 0;
    }
};

/// Longer than one stretch of the clock, up to the longest that the hardware allows, plus twice the
/// time on the wire.
pub fn default_timeout_us(transaction: Transaction, slowest_hz: u32) u32 {
    // Both addresses, the START and the STOP.
    const bytes = transaction.length() + 3;
    const twice_byte_us = std.math.divCeil(u32, 2 * 9 * 1_000_000, slowest_hz) catch unreachable;
    return std.math.lossyCast(u32, 50_000 + @as(u64, bytes) * twice_byte_us);
}

pub const Phase = enum {
    off,
    idle,
    writing,
    reading,
    /// The STOP is under way, or the bus belongs to another host. The result waits for `poll`.
    stopping,
    /// The next transaction recovers the bus first.
    failed,
};

/// INTFLAG, DS 28.10.6.
pub const Flags = packed struct(u8) {
    controller_on_bus: bool = false,
    client_on_bus: bool = false,
    reserved: u5 = 0,
    @"error": bool = false,
};

/// STATUS, DS 28.10.7.
pub const Status = packed struct(u16) {
    bus_error: bool = false,
    arbitration_lost: bool = false,
    not_acknowledged: bool = false,
    reserved3: u1 = 0,
    bus_state: BusState = .unknown,
    low_timeout: bool = false,
    clock_hold: bool = false,
    controller_timeout: bool = false,
    client_timeout: bool = false,
    length_error: bool = false,
    reserved11: u5 = 0,
};

pub const BusState = enum(u2) { unknown, idle, owner, busy };
pub const Direction = enum(u1) { write, read };
pub const Line = enum { sda, scl };
pub const Pull = enum { none, up, down };

pub const Command = enum {
    /// Acknowledges the byte and reads the next one.
    acknowledge,
    /// Refuses the byte, if there is one, and ends the transaction.
    stop,
};

/// How long a call waits for a NeoPixel frame on the same SERCOM.
const claim_wait_us = 1_000;
/// Two time constants of the weakest pull, 60 kOhm, with 400 pF (DS Table 37-15).
const pull_us = 50;
/// Half a period of the recovery's clock.
const half_period_us = 5;
/// The rest of a byte, and its acknowledge (UM10204 3.1.16).
const recovery_pulses = 9;

/// `Io` accesses the SERCOM, the pins and the time, so that host tests can run this on a model.
pub fn Engine(comptime Io: type) type {
    return struct {
        const Self = @This();
        const Timeout = @TypeOf(@as(Io, undefined).timeout(0));
        const Result = Error!void;

        io: Io,
        phase: Phase = .off,
        /// Set while a finished transaction waits for `poll`. The SERCOM stays claimed until then.
        result: ?Result = null,
        address: u7 = undefined,
        /// The byte in flight is the address.
        addressing: bool = undefined,
        write: Cursor([]const u8) = .{},
        read: Cursor([]u8) = .{},
        deadline: Timeout = undefined,

        pub fn init(self: *Self) (Error || error{NoPullUp})!void {
            if (self.phase != .off) @panic("the I2C bus is already initialized");
            _ = self.claim() catch return error.Busy;
            self.set_up() catch |err| {
                self.io.leave();
                return err;
            };
            self.phase = .idle;
            self.io.release();
        }

        fn set_up(self: *Self) (Error || error{NoPullUp})!void {
            self.io.release_lines();
            if (!try self.is_pulled_up()) {
                // A reset in the middle of a read leaves a device driving SDA.
                try self.free_lines();
                if (!try self.is_pulled_up()) return error.BusStuck;
            }
            try self.io.configure();
        }

        /// False if something holds a line low. Drives neither line.
        fn is_pulled_up(self: *Self) error{NoPullUp}!bool {
            const lines = [_]Line{ .sda, .scl };
            defer for (lines) |line| self.io.pull(line, .none);
            for (lines) |line| self.io.pull(line, .down);
            self.io.delay_us(pull_us);
            var held = false;
            for (lines) |line| {
                if (self.io.is_high(line)) continue;
                self.io.pull(line, .up);
                self.io.delay_us(pull_us);
                if (self.io.is_high(line)) return error.NoPullUp;
                held = true;
            }
            return !held;
        }

        pub fn deinit(self: *Self) void {
            if (self.phase == .off) return;
            self.cancel();
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            self.io.leave();
            self.phase = .off;
        }

        /// The transaction's memory belongs to the bus until `poll` returns the result or `cancel`
        /// returns.
        pub fn start(self: *Self, transaction: Transaction, timeout_us: u32) Error!void {
            self.begin(transaction, timeout_us) catch |err| return switch (err) {
                error.LentOut, error.BusTaken => error.Busy,
                else => |e| e,
            };
        }

        /// Waits for a frame on the same SERCOM and for another host on the bus, up to the time-out,
        /// then runs the transaction with the same time-out.
        pub fn run(self: *Self, transaction: Transaction, timeout_us: u32) Error!void {
            var timeout = self.io.timeout(timeout_us);
            while (true) {
                const expired = timeout.expired();
                if (self.begin(transaction, timeout_us)) |_| break else |err| switch (err) {
                    error.LentOut => if (expired) return error.Timeout,
                    error.BusTaken => if (expired) {
                        const cs = self.io.enter_critical_section();
                        defer cs.leave();
                        // The other host may have gone without a STOP.
                        if (self.phase == .idle) self.phase = .failed;
                        return error.Timeout;
                    },
                    else => |e| return e,
                }
            }
            while (true) {
                if (self.poll()) |result| return result;
            }
        }

        const BeginError = Error || error{
            /// To a driver whose claim ends by itself.
            LentOut,
            /// By another host.
            BusTaken,
        };

        fn begin(self: *Self, transaction: Transaction, timeout_us: u32) BeginError!void {
            if (self.phase == .off) @panic("a transaction on an I2C bus that is off");
            if (transaction.read) |chunks| if (size(chunks) == 0) return error.NoData;
            // A transaction holds the claim, so with it the phase is `idle` or `failed`.
            const acquired = try self.claim();
            self.prepare(acquired) catch |err| {
                self.fail();
                return err;
            };
            if (self.io.status().bus_state != .idle) {
                self.io.release();
                return error.BusTaken;
            }

            const cs = self.io.enter_critical_section();
            defer cs.leave();
            // Until the result is taken.
            self.io.prevent_standby();
            self.address = transaction.address;
            self.addressing = true;
            self.write = .init(transaction.write);
            self.read = .init(transaction.read orelse &.{});
            self.deadline = self.io.timeout(timeout_us);
            const direction: Direction = if (self.write.left == 0 and self.read.left > 0) .read else .write;
            self.phase = if (direction == .read) .reading else .writing;
            self.io.clear_flags();
            self.io.enable_interrupts();
            self.io.send_address(self.address, direction);
        }

        fn claim(self: *Self) error{ Busy, LentOut }!sercom.Acquired {
            var timeout = self.io.timeout(claim_wait_us);
            while (true) {
                const expired = timeout.expired();
                return self.io.acquire() catch {
                    if (!self.io.advance()) return error.Busy;
                    if (expired) return error.LentOut;
                    continue;
                };
            }
        }

        fn prepare(self: *Self, acquired: sercom.Acquired) Error!void {
            if (self.phase == .failed) return self.free_bus();
            if (acquired == .ready) return;
            // The pins were GPIO inputs while another driver had the block.
            if (self.io.is_high(.scl) and self.io.is_high(.sda)) return self.io.configure();
            try self.free_bus();
        }

        /// Takes one step if an event is due, also when the interrupt can't run. Returns the result of a
        /// transaction once.
        pub fn poll(self: *Self) ?Result {
            // Read before the look, so that an event that came during a preemption still counts.
            const expired = switch (self.phase) {
                .off => @panic("polled an I2C bus that is off"),
                .idle, .failed => false,
                .writing, .reading, .stopping => self.deadline.expired(),
            };
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            self.service();
            switch (self.phase) {
                .off, .idle => return null,
                .writing, .reading => if (!expired) return null,
                .stopping => {
                    const result = self.result;
                    if (self.end()) return result;
                    if (!expired) return null;
                },
                .failed => {
                    const result = self.result orelse return null;
                    self.fail();
                    self.io.allow_standby();
                    return result;
                },
            }
            self.abandon();
            return error.Timeout;
        }

        /// Ends a transaction and drops its result. Returns with the memory free and the SERCOM
        /// released.
        pub fn cancel(self: *Self) void {
            var timeout = self.io.timeout(claim_wait_us);
            while (true) {
                const expired = timeout.expired();
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                switch (self.phase) {
                    .off => @panic("cancelled on an I2C bus that is off"),
                    .idle => return,
                    .writing, .reading => return self.abandon(),
                    .stopping => {
                        if (self.end()) return;
                        if (expired) return self.abandon();
                    },
                    .failed => {
                        if (self.result != null) {
                            self.fail();
                            self.io.allow_standby();
                        }
                        return;
                    },
                }
            }
        }

        /// Takes the block out of reset and frees a line that a device holds low.
        pub fn recover(self: *Self) Error!void {
            if (self.phase == .off) @panic("recovered an I2C bus that is off");
            _ = self.claim() catch return error.Busy;
            self.free_bus() catch |err| {
                self.fail();
                return err;
            };
            self.io.release();
        }

        fn free_bus(self: *Self) error{ Timeout, BusStuck }!void {
            // DS 28.6.2.3. A protocol violation can hang the block.
            try self.io.reset();
            self.io.release_lines();
            try self.free_lines();
            try self.io.configure();
            self.phase = .idle;
        }

        fn free_lines(self: *Self) error{BusStuck}!void {
            try self.release_clock();
            var pulses: u32 = 0;
            while (!self.io.is_high(.sda)) {
                if (pulses >= recovery_pulses) return error.BusStuck;
                pulses += 1;
                self.io.drive_low(.scl);
                self.io.delay_us(half_period_us);
                try self.release_clock();
                if (!self.io.is_high(.sda)) continue;

                // The STOP needs another pulse. If the device drives its next bit low there, the pulses go
                // on.
                pulses += 1;
                self.io.drive_low(.scl);
                self.io.delay_us(half_period_us);
                self.io.drive_low(.sda);
                self.io.delay_us(half_period_us);
                try self.release_clock();
                self.io.release_line(.sda);
                self.io.delay_us(half_period_us);
            }
        }

        /// Waits for a device that stretches the clock, then for half a period.
        fn release_clock(self: *Self) error{BusStuck}!void {
            self.io.release_line(.scl);
            var timeout = self.io.timeout(1_000);
            while (true) {
                const expired = timeout.expired();
                if (self.io.is_high(.scl)) break;
                if (expired) return error.BusStuck;
            }
            self.io.delay_us(half_period_us);
        }

        pub fn interrupt(self: *Self) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            self.service();
        }

        /// One step of the transaction, from one look at the block. Every exit leaves no flag set with
        /// its interrupt enabled. Runs with interrupts masked.
        fn service(self: *Self) void {
            if (self.phase != .writing and self.phase != .reading) return;
            const flags = self.io.flags();
            const status = self.io.status();
            if (@as(u8, @bitCast(flags)) == 0) return;

            // A bus error also sets `arbitration_lost`, a time-out also `bus_error`, and each can come
            // with a byte (DS 28.10.1, 28.10.7).
            if (status.low_timeout or status.controller_timeout or status.client_timeout)
                return self.give_up(.failed, error.Timeout);
            if (status.bus_error) return self.give_up(.failed, error.BusError);
            if (status.arbitration_lost) return self.give_up(.stopping, error.ArbitrationLost);
            const expects_byte = self.phase == .reading;
            const refused = flags.controller_on_bus and status.not_acknowledged;
            if (flags.@"error" or flags.controller_on_bus == flags.client_on_bus or
                (if (expects_byte) flags.controller_on_bus and !refused else flags.client_on_bus))
                return self.give_up(.failed, error.BusError);

            if (refused) {
                self.stop(if (self.addressing) error.DeviceNotPresent else error.NoAcknowledge);
            } else if (expects_byte) {
                self.addressing = false;
                self.read.next().?.* = self.io.receive();
                if (self.read.left == 0) self.stop({}) else self.io.command(.acknowledge);
            } else if (self.write.next()) |byte| {
                self.addressing = false;
                self.io.send(byte.*);
            } else if (self.read.left > 0) {
                self.addressing = true;
                self.phase = .reading;
                self.io.send_address(self.address, .read);
            } else {
                self.stop({});
            }
            // Until then the old flag can still be set (DS 28.10.8).
            self.io.synchronize() catch self.give_up(.failed, error.BusError);
        }

        fn stop(self: *Self, result: Result) void {
            self.io.disable_interrupts();
            self.io.command(.stop);
            self.phase = .stopping;
            self.result = result;
        }

        /// Without a command, which the block allows only while it owns the bus (DS 28.6.2.4.2).
        fn give_up(self: *Self, phase: Phase, err: Error) void {
            self.io.disable_interrupts();
            self.io.clear_flags();
            self.phase = phase;
            self.result = err;
        }

        /// From `stopping` to `idle`, when the STOP is done or the bus is not ours. Runs with interrupts
        /// masked.
        fn end(self: *Self) bool {
            const lost = if (self.result.?) |_| false else |err| err == error.ArbitrationLost;
            if (!lost and self.io.status().bus_state != .idle) return false;
            self.result = null;
            self.phase = .idle;
            self.io.release();
            self.io.allow_standby();
            return true;
        }

        fn abandon(self: *Self) void {
            self.io.disable_interrupts();
            self.io.clear_flags();
            self.fail();
            self.io.allow_standby();
        }

        /// The reset in `leave` lets go of the bus.
        fn fail(self: *Self) void {
            self.result = null;
            self.phase = .failed;
            self.io.leave();
        }
    };
}

/// Walks through the bytes of a list of chunks.
fn Cursor(comptime Chunk: type) type {
    return struct {
        chunks: []const Chunk = &.{},
        used: usize = 0,
        left: usize = 0,

        fn init(chunks: []const Chunk) @This() {
            return .{ .chunks = chunks, .left = size(chunks) };
        }

        fn next(cursor: *@This()) ?@TypeOf(&@as(Chunk, undefined)[0]) {
            if (cursor.left == 0) return null;
            while (cursor.used == cursor.chunks[0].len) {
                cursor.chunks = cursor.chunks[1..];
                cursor.used = 0;
            }
            defer {
                cursor.used += 1;
                cursor.left -= 1;
            }
            return &cursor.chunks[0][cursor.used];
        }
    };
}

pub fn size(chunks: anytype) usize {
    var total: usize = 0;
    for (chunks) |chunk| total += chunk.len;
    return total;
}
