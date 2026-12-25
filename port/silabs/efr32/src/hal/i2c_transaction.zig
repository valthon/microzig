//! Foreground sequence shared by the MMIO host and the scripted register tests.

const std = @import("std");
const arithmetic = @import("time_arithmetic.zig");
const timing = @import("i2c_timing.zig");

pub const Error = error{
    NotInitialized,
    AlreadyInitialized,
    DeviceBusy,
    NeedsReinitialization,
    LifetimeExhausted,
    InvalidDeadline,
    InvalidTiming,
    TargetAddressReserved,
    BufferOverrun,
    DeviceNotPresent,
    NoAcknowledge,
    UnknownAbort,
    Timeout,
    CleanupFailed,
};

const setup_us = 100;
// Reserve the end of recovery for checking CORERST if STOP/quiescence fails.
const recovery_stop_us = 1000;
const recovery_abort_us = 1050;
const recovery_drain_us = 1100;
const recovery_us = 1200;
/// A BUSY bus with both lines high for this long has no leader. SMBus calls
/// a bus idle after 50 us, and the margin covers a leader driven by software.
pub const abandoned_bus_us = 1000;
/// An interrupt can hide bus activity between two samples, so the time alone
/// does not show that the lines stayed high.
pub const abandoned_bus_samples = 100;
pub const Observation = struct {
    start_commanded: bool = false,
    start_observed: bool = false,
    stop_observed: bool = false,
};

/// TXBL is absent: while the transmit buffer is empty, clearing it has no effect.
const consumed_flags = &.{
    "START",  "RSTART",  "TXC",  "RXDATAV", "ACK",   "NACK",   "MSTOP", "ARBLOST",
    "BUSERR", "BUSHOLD", "TXOF", "RXUF",    "SSTOP", "RXFULL", "CLERR",
};

pub fn Host(comptime drivers: type, comptime Backend: type) type {
    const I2C_Device = drivers.base.I2C_Device;
    const DatagramDevice = drivers.base.DatagramDevice;
    const Address = I2C_Device.Address;

    return struct {
        const Self = @This();
        const Deadline = Backend.Deadline;
        const Operation = enum { write, read, combined };
        const State = enum { closed, open, active, faulted };

        const Flags = @TypeOf(Backend.read(undefined, "IF"));
        const Sample = struct {
            status: @TypeOf(Backend.read(undefined, "STATUS")),
            state: @TypeOf(Backend.read(undefined, "STATE")),
            flags: Flags,

            fn quiet(self: Sample) bool {
                return idle(self.state) and empty(self.status);
            }
        };

        const Transfer = struct {
            seen: Flags = @bitCast(@as(u32, 0)),
            stop_sent: bool = false,
            stop_seen: bool = false,
        };

        backend: Backend = .{},
        state: State = .closed,
        generation: u32 = 0,
        observation: Observation = .{},

        pub fn init(self: *Self, config: timing.Config) Error!timing.Timing {
            if (self.state != .closed) return error.AlreadyInitialized;
            const speed = try Backend.choose_timing(config);
            self.generation = std.math.add(u32, self.generation, 1) catch return error.LifetimeExhausted;
            self.backend.setup(speed);
            self.backend.write("EN", .{ .EN = 1 });
            // ABORT after enable even if BUSY is already clear (RM §22.3.2).
            self.backend.write("CMD", .{ .ABORT = 1 });
            const setup_limit = self.backend.deadline(setup_us);
            if (!self.finish_setup(setup_limit)) {
                self.force_quiet(self.backend.deadline(setup_us));
                try self.deinit();
                return error.CleanupFailed;
            }
            self.backend.clear(consumed_flags);
            self.backend.route(true);
            self.state = .open;
            return speed;
        }

        fn finish_setup(self: *Self, limit: Deadline) bool {
            for (0..@max(limit.budget, 1)) |_| {
                if (@backingInt(self.backend.read("STATUS").PABORT) == 0) {
                    self.backend.write("CMD", .{ .CLEARPC = 1, .CLEARTX = 1 });
                    return self.drain(limit);
                }
                if (self.backend.expired(limit)) break;
            }
            return false;
        }

        /// Retires existing adapters before disabling the host.
        pub fn deinit(self: *Self) Error!void {
            if (self.state == .active) return error.DeviceBusy;
            if (self.state == .closed) return error.NotInitialized;
            self.state = .faulted;
            self.backend.write("EN", .{ .EN = 0 });
            if (!self.backend.disabled(self.backend.deadline(setup_us))) return error.CleanupFailed;
            self.backend.route(false);
            self.backend.shutdown();
            self.state = .closed;
        }

        pub fn writev(self: *Self, address: Address, tx: []const []const u8, limit: Deadline) Error!void {
            _ = try self.transfer(.write, address, tx, &.{}, limit);
        }

        pub fn readv(self: *Self, address: Address, rx: []const []u8, limit: Deadline) Error!usize {
            return self.transfer(.read, address, &.{}, rx, limit);
        }

        pub fn writev_then_readv(
            self: *Self,
            address: Address,
            tx: []const []const u8,
            rx: []const []u8,
            limit: Deadline,
        ) Error!void {
            _ = try self.transfer(.combined, address, tx, rx, limit);
        }

        fn transfer(
            self: *Self,
            operation: Operation,
            address: Address,
            tx: []const []const u8,
            rx: []const []u8,
            limit: Deadline,
        ) Error!usize {
            switch (self.state) {
                .closed => return error.NotInitialized,
                .faulted => return error.NeedsReinitialization,
                .active => return error.DeviceBusy,
                .open => {},
            }
            self.observation = .{};
            if (limit.budget > arithmetic.longest_budget) return error.InvalidDeadline;
            const tx_len = try total(tx);
            const rx_len = try total(rx);
            address.check_reserved() catch |err| {
                if (err != error.GeneralCall or operation != .write or tx_len == 0)
                    return error.TargetAddressReserved;
            };
            const write_phase = operation == .write or tx_len != 0;
            if (!write_phase and rx_len == 0) return 0;

            self.state = .active;
            defer if (self.state == .active) {
                self.state = .open;
            };

            // Discard flags from before this transfer, using the same sampling
            // and acknowledgement path as the active transfer.
            var previous: Transfer = .{};
            self.acknowledge(self.sample(&previous).flags, consumed_flags);
            self.observation = .{};

            var transfer_record: Transfer = .{};
            const result = self.run(address, write_phase, tx, rx, rx_len, limit, &transfer_record);
            const cleanup = self.recover(&transfer_record);
            try result;
            try cleanup;
            return rx_len;
        }

        fn run(
            self: *Self,
            address: Address,
            write_phase: bool,
            tx: []const []const u8,
            rx: []const []u8,
            rx_len: usize,
            limit: Deadline,
            record: *Transfer,
        ) Error!void {
            try self.admit(limit, record);
            self.exchange(address, write_phase, tx, rx, rx_len, limit, record) catch |err| switch (err) {
                error.DeviceNotPresent, error.NoAcknowledge => {
                    self.stop(limit, record) catch return err;
                    return err;
                },
                else => return err,
            };
            try self.stop(limit, record);
        }

        fn sample(self: *Self, record: *Transfer) Sample {
            const status = self.backend.read("STATUS");
            const state = self.backend.read("STATE");
            const flags = self.backend.read("IF");
            record.seen = @bitCast(@as(u32, @bitCast(record.seen)) | @as(u32, @bitCast(flags)));
            self.observation.start_observed = raised(record.seen, "START");
            record.stop_seen = record.stop_seen or (record.stop_sent and raised(flags, "MSTOP"));
            if (record.stop_seen and !faulted(record.seen) and !owns(state)) self.observation.stop_observed = true;
            return .{ .status = status, .state = state, .flags = flags };
        }

        fn acknowledge_mask(flags: Flags, comptime names: []const []const u8) u32 {
            var mask: u32 = 0;
            inline for (names) |name| {
                if (raised(flags, name)) mask |= @as(u32, 1) << @bitOffsetOf(Flags, name);
            }
            return mask;
        }

        fn acknowledge(self: *Self, flags: Flags, comptime names: []const []const u8) void {
            const mask = acknowledge_mask(flags, names);
            if (mask != 0) self.backend.clear_mask(mask);
        }

        fn admit(self: *Self, limit: Deadline, record: *Transfer) Error!void {
            var high_since: Deadline = undefined;
            var high_samples: u32 = 0;
            var busy = false;
            var aborted = false;
            for (0..@max(limit.budget, 1)) |_| {
                const current = try self.checked_sample(record);
                const high = self.backend.lines_released();
                const expired = self.backend.expired(limit);
                // A change of BUSY begins another window.
                if (raised(current.state, "BUSY") != busy) {
                    busy = !busy;
                    high_samples = 0;
                }
                if (!idle(current.state) or !high or raised(current.status, "PABORT")) {
                    high_samples = 0;
                } else if (!busy) {
                    // An interrupt before ABORT can hide a START, which ABORT
                    // then erases. The clocks after it show within the samples.
                    high_samples += 1;
                    if (!expired and (!aborted or high_samples >= abandoned_bus_samples)) return;
                } else {
                    // BUSY outlives a START without a STOP and a STOP that the
                    // controller missed. ABORT clears it (RM §22.3.8.4).
                    if (high_samples == 0)
                        high_since = .{ .start = self.backend.cycles(), .budget = abandoned_bus_us * Backend.cpu_mhz };
                    high_samples += 1;
                    // A sample takes more than one cycle, so the count alone
                    // ends the window after a debugger stopped the counter.
                    const abandoned = high_samples >= high_since.budget or
                        (high_samples >= abandoned_bus_samples and self.backend.expired(high_since));
                    if (abandoned and !self.backend.expired(limit)) {
                        self.backend.write("CMD", .{ .ABORT = 1 });
                        aborted = true;
                        high_samples = 0;
                    }
                }
                if (expired) break;
            }
            return error.Timeout;
        }

        fn exchange(
            self: *Self,
            address: Address,
            write_phase: bool,
            tx: []const []const u8,
            rx: []const []u8,
            rx_len: usize,
            limit: Deadline,
            record: *Transfer,
        ) Error!void {
            const address_byte = @as(u8, @backingInt(address)) << 1;
            if (write_phase) {
                try self.start(address_byte, false, false, limit, record);
                for (tx) |chunk| for (chunk) |byte| {
                    const current = try self.before_work(limit, record);
                    self.backend.write("TXDATA", .{ .TXDATA = byte });
                    self.acknowledge(current.flags, &.{"BUSHOLD"});
                    try self.reply(limit, record, error.NoAcknowledge);
                };
            }

            if (rx_len == 0) return;
            try self.start(address_byte | 1, write_phase, rx_len == 1, limit, record);
            var remaining = rx_len;
            for (rx) |chunk| for (chunk) |*byte| {
                const current = try self.wait_receive(limit, record, true);
                byte.* = @backingInt(self.backend.read("RXDATA").RXDATA);
                self.acknowledge(current.flags, &.{"RXDATAV"});
                remaining -= 1;
                if (remaining != 0) {
                    const held = try self.before_work(limit, record);
                    self.backend.write("CMD", .{ .ACK = 1 });
                    if (remaining == 1) {
                        _ = try self.checked_sample(record);
                        self.backend.write("CMD", .{ .NACK = 1 });
                    }
                    self.acknowledge(held.flags, &.{"BUSHOLD"});
                }
            };
            // RXDATAV can precede consumption of the pending final NACK.
            _ = try self.wait_receive(limit, record, false);
        }

        fn start(self: *Self, byte: u8, repeated: bool, single_read: bool, limit: Deadline, record: *Transfer) Error!void {
            var current = try self.before_work(limit, record);
            if (single_read) {
                self.backend.write("CMD", .{ .NACK = 1 });
                current = try self.checked_sample(record);
            }
            // A write-to-read transition must select START before giving
            // TXDATA to the state machine (RM §22.3.8.2).
            if (repeated) {
                self.backend.write("CMD", .{ .START = 1 });
                self.observation.start_commanded = true;
                self.acknowledge(current.flags, &.{"BUSHOLD"});
                _ = try self.checked_sample(record);
            }
            self.backend.write("TXDATA", .{ .TXDATA = byte });
            if (!repeated) {
                current = try self.before_work(limit, record);
                self.backend.write("CMD", .{ .START = 1 });
                self.observation.start_commanded = true;
                self.acknowledge(current.flags, &.{"BUSHOLD"});
            }
            try self.reply(limit, record, error.DeviceNotPresent);
        }

        fn reply(self: *Self, limit: Deadline, record: *Transfer, nack: Error) Error!void {
            for (0..@max(limit.budget, 1)) |_| {
                const current = try self.checked_sample(record);
                if (raised(current.flags, "NACK") or raised(current.flags, "ACK")) {
                    self.acknowledge(current.flags, &.{ "ACK", "NACK" });
                    if (raised(current.flags, "NACK")) return nack;
                    return;
                }
                if (self.backend.expired(limit)) break;
            }
            return error.Timeout;
        }

        fn wait_receive(self: *Self, limit: Deadline, record: *Transfer, byte_ready: bool) Error!Sample {
            for (0..@max(limit.budget, 1)) |_| {
                const current = try self.checked_sample(record);
                if (if (byte_ready) raised(current.status, "RXDATAV") else !raised(current.status, "PNACK"))
                    return current;
                if (self.backend.expired(limit)) break;
            }
            return error.Timeout;
        }

        fn before_work(self: *Self, limit: Deadline, record: *Transfer) Error!Sample {
            const current = try self.checked_sample(record);
            if (self.backend.expired(limit)) return error.Timeout;
            return current;
        }

        fn checked_sample(self: *Self, record: *Transfer) Error!Sample {
            const current = self.sample(record);
            if (faulted(record.seen)) {
                self.acknowledge(current.flags, &.{ "ARBLOST", "BUSERR", "CLERR", "TXOF", "RXUF" });
                return error.UnknownAbort;
            }
            return current;
        }

        fn stop(self: *Self, limit: Deadline, record: *Transfer) Error!void {
            self.acknowledge(self.sample(record).flags, &.{"MSTOP"});
            const current = try self.before_work(limit, record);
            if (!owns(current.state)) return error.UnknownAbort;
            self.command_stop(current, record, false);

            for (0..@max(limit.budget, 1)) |_| {
                _ = try self.checked_sample(record);
                if (self.observation.stop_observed) return;
                if (self.backend.expired(limit)) break;
            }
            return error.Timeout;
        }

        fn command_stop(self: *Self, current: Sample, record: *Transfer, nack: bool) void {
            // Ownership can change at the CMD write itself. Recovery samples
            // again and cancels pending commands if the controller lost the bus.
            self.backend.write("CMD", .{ .STOP = 1, .NACK = @as(u1, @intFromBool(nack)) });
            record.stop_sent = true;
            self.acknowledge(current.flags, &.{"BUSHOLD"});
        }

        fn recover(self: *Self, record: *Transfer) Error!void {
            const stop_limit = self.backend.deadline(recovery_stop_us);
            const abort_limit = self.backend.deadline(recovery_abort_us);
            const drain_limit = self.backend.deadline(recovery_drain_us);
            const reset_limit = self.backend.deadline(recovery_us);

            if (!record.stop_sent) self.backend.write("CMD", .{ .CLEARPC = 1 });
            owned: {
                var nack_sent = false;
                for (0..stop_limit.budget) |_| {
                    if (self.backend.expired(stop_limit)) break;
                    const current = self.sample(record);
                    if (!owns(current.state) or raised(record.seen, "ARBLOST")) break :owned;
                    if (self.bus_error_after_state(current)) continue;
                    // RM Table 22.4: a held leader receiver in DATA needs a reply.
                    const nack = receiving_data(current.state);
                    if (!record.stop_sent or (nack and !nack_sent and !record.stop_seen)) {
                        if (!record.stop_sent and raised(current.flags, "MSTOP")) {
                            self.acknowledge(current.flags, &.{"MSTOP"});
                            continue;
                        }
                        self.command_stop(current, record, nack);
                        nack_sent = nack;
                    }
                }

                var abort_sent = false;
                for (0..abort_limit.budget - stop_limit.budget) |_| {
                    if (self.backend.expired(abort_limit)) break;
                    const stop_seen = record.stop_seen;
                    const current = self.sample(record);
                    if (!owns(current.state) or raised(record.seen, "ARBLOST")) break;
                    if (self.bus_error_after_state(current)) continue;
                    // A new MSTOP may be newer than the sampled ownership.
                    if (!abort_sent and stop_seen == record.stop_seen) {
                        // The CMD write has the same ownership window as STOP.
                        self.backend.write("CMD", .{ .ABORT = 1 });
                        abort_sent = true;
                    }
                }
            }

            self.backend.write("CMD", .{ .CLEARPC = 1, .CLEARTX = 1 });
            if (self.settle(record, drain_limit)) {
                if (faulted(record.seen)) return error.UnknownAbort;
                return;
            }

            self.backend.route(false);
            self.backend.core_reset();
            self.backend.write("CMD", .{ .CLEARPC = 1, .CLEARTX = 1 });
            self.state = .faulted;
            if (!self.settle(record, reset_limit)) self.backend.reset_mcu();
            return error.CleanupFailed;
        }

        /// A bus error can release the bus after STATE was read. Acknowledge
        /// it and let the next sample decide who owns the bus.
        fn bus_error_after_state(self: *Self, current: Sample) bool {
            if (!raised(current.flags, "BUSERR")) return false;
            self.acknowledge(current.flags, &.{"BUSERR"});
            return true;
        }

        fn settle(self: *Self, record: *Transfer, limit: Deadline) bool {
            // Sample again at expiry: a command can finish after STATUS and
            // STATE were read, and the RX FIFO holds two bytes (RM §22.3.7).
            var final_samples: u3 = 4;
            for (0..@max(limit.budget, 1)) |_| {
                const expired = self.backend.expired(limit);
                const current = self.sample(record);
                const mask = acknowledge_mask(current.flags, consumed_flags);
                if (raised(current.status, "RXDATAV")) {
                    _ = self.backend.read("RXDATA");
                } else if (mask == 0) {
                    if (current.quiet()) return true;
                }
                if (mask != 0) self.backend.clear_mask(mask);
                if (expired) {
                    final_samples -= 1;
                    if (final_samples == 0) break;
                }
            }
            return false;
        }

        fn force_quiet(self: *Self, limit: Deadline) void {
            self.backend.route(false);
            self.backend.core_reset();
            self.backend.write("CMD", .{ .CLEARPC = 1, .CLEARTX = 1 });
            if (!self.drain(limit)) self.backend.reset_mcu();
            self.backend.clear(consumed_flags);
            self.state = .faulted;
        }

        fn drain(self: *Self, limit: Deadline) bool {
            for (0..@max(limit.budget, 1)) |_| {
                const status = self.backend.read("STATUS");
                const state = self.backend.read("STATE");
                if (@backingInt(status.RXDATAV) != 0) {
                    _ = self.backend.read("RXDATA");
                } else if (idle(state) and empty(status)) return true;
                if (self.backend.expired(limit)) break;
            }
            return false;
        }

        pub fn local_quiet(self: *Self) bool {
            if (self.state != .open) return false;
            return idle(self.backend.read("STATE")) and empty(self.backend.read("STATUS"));
        }

        pub fn deadline_for(self: *Self, timeout_us: u32) Error!Deadline {
            const budget = try timeout_budget(timeout_us);
            return .{ .start = self.backend.cycles(), .budget = budget };
        }

        fn timeout_budget(timeout_us: u32) Error!u32 {
            if (timeout_us == 0) return error.InvalidDeadline;
            return arithmetic.cycle_budget(timeout_us, Backend.cpu_mhz) orelse error.InvalidDeadline;
        }

        pub fn bind_i2c(self: *Self, timeout_us: u32) Error!I2C_Binding {
            if (self.state != .open) return error.NotInitialized;
            return .{ .host = self, .generation = self.generation, .budget = try timeout_budget(timeout_us) };
        }

        pub fn bind_address(self: *Self, address: Address, timeout_us: u32) Error!DatagramBinding {
            address.check_reserved() catch |err| if (err != error.GeneralCall) return error.TargetAddressReserved;
            return .{ .binding = try self.bind_i2c(timeout_us), .address = address };
        }

        pub const I2C_Binding = struct {
            host: *Self,
            generation: u32,
            budget: u32,

            pub fn i2c_device(self: *I2C_Binding) I2C_Device {
                return .{ .ptr = self, .vtable = &.{ .writev_fn = write, .readv_fn = read, .writev_then_readv_fn = combined } };
            }

            fn live(self: *const I2C_Binding) bool {
                return self.generation == self.host.generation and
                    (self.host.state == .open or self.host.state == .active);
            }

            fn deadline(self: *const I2C_Binding) Deadline {
                return .{ .start = self.host.backend.cycles(), .budget = self.budget };
            }

            fn write(ctx: *anyopaque, address: Address, tx: []const []const u8) I2C_Device.InterfaceError!void {
                const self: *I2C_Binding = @ptrCast(@alignCast(ctx));
                if (!self.live()) return error.Unsupported;
                return self.host.writev(address, tx, self.deadline()) catch |err| return map_i2c(err);
            }

            fn read(ctx: *anyopaque, address: Address, rx: []const []u8) I2C_Device.InterfaceError!usize {
                const self: *I2C_Binding = @ptrCast(@alignCast(ctx));
                if (!self.live()) return error.Unsupported;
                return self.host.readv(address, rx, self.deadline()) catch |err| return map_i2c(err);
            }

            fn combined(ctx: *anyopaque, address: Address, tx: []const []const u8, rx: []const []u8) I2C_Device.InterfaceError!void {
                const self: *I2C_Binding = @ptrCast(@alignCast(ctx));
                if (!self.live()) return error.Unsupported;
                return self.host.writev_then_readv(address, tx, rx, self.deadline()) catch |err| return map_i2c(err);
            }
        };

        pub const DatagramBinding = struct {
            binding: I2C_Binding,
            address: Address,

            pub fn datagram_device(self: *DatagramBinding) DatagramDevice {
                return .{ .ptr = self, .vtable = &.{
                    .connect_fn = connect,
                    .disconnect_fn = null,
                    .writev_fn = write,
                    .readv_fn = read,
                    .writev_then_readv_fn = combined,
                    .transceivev_fn = transceive,
                } };
            }

            fn connect(ctx: *anyopaque) DatagramDevice.ConnectError!void {
                const self: *DatagramBinding = @ptrCast(@alignCast(ctx));
                if (!self.binding.live()) return error.IoError;
            }

            fn write(ctx: *anyopaque, tx: []const []const u8) DatagramDevice.WriteError!void {
                const self: *DatagramBinding = @ptrCast(@alignCast(ctx));
                if (!self.binding.live()) return error.NotConnected;
                return self.binding.host.writev(self.address, tx, self.binding.deadline()) catch |err| return map_datagram(err);
            }

            fn read(ctx: *anyopaque, rx: []const []u8) DatagramDevice.ReadError!usize {
                const self: *DatagramBinding = @ptrCast(@alignCast(ctx));
                if (!self.binding.live()) return error.NotConnected;
                return self.binding.host.readv(self.address, rx, self.binding.deadline()) catch |err| return map_datagram(err);
            }

            fn combined(ctx: *anyopaque, tx: []const []const u8, rx: []const []u8) (DatagramDevice.WriteError || DatagramDevice.ReadError)!void {
                const self: *DatagramBinding = @ptrCast(@alignCast(ctx));
                if (!self.binding.live()) return error.NotConnected;
                return self.binding.host.writev_then_readv(self.address, tx, rx, self.binding.deadline()) catch |err| return map_datagram(err);
            }

            fn transceive(ctx: *anyopaque, _: []const []const u8, _: []const []u8) (DatagramDevice.WriteError || DatagramDevice.ReadError)!void {
                const self: *DatagramBinding = @ptrCast(@alignCast(ctx));
                return if (self.binding.live()) error.Unsupported else error.NotConnected;
            }
        };

        fn map_i2c(err: Error) I2C_Device.InterfaceError {
            return switch (err) {
                error.TargetAddressReserved => error.TargetAddressReserved,
                error.DeviceNotPresent => error.DeviceNotPresent,
                error.NoAcknowledge => error.NoAcknowledge,
                error.Timeout => error.Timeout,
                error.BufferOverrun => error.BufferOverrun,
                error.NotInitialized, error.NeedsReinitialization => error.Unsupported,
                else => error.UnknownAbort,
            };
        }

        fn map_datagram(err: Error) error{ IoError, Timeout, NotConnected } {
            return switch (err) {
                error.Timeout => error.Timeout,
                error.NotInitialized, error.NeedsReinitialization => error.NotConnected,
                else => error.IoError,
            };
        }
    };
}

fn total(chunks: anytype) Error!usize {
    var count: usize = 0;
    for (chunks) |chunk| count = std.math.add(usize, count, chunk.len) catch return error.BufferOverrun;
    return count;
}

fn raised(bits: anytype, comptime name: []const u8) bool {
    return @backingInt(@field(bits, name)) != 0;
}

fn faulted(flags: anytype) bool {
    return raised(flags, "ARBLOST") or raised(flags, "BUSERR") or raised(flags, "CLERR") or
        raised(flags, "TXOF") or raised(flags, "RXUF");
}

fn owns(state: anytype) bool {
    return raised(state, "MASTER");
}

fn receiving_data(state: anytype) bool {
    return state.STATE == .DATA and @backingInt(state.TRANSMITTER) == 0 and @backingInt(state.BUSHOLD) != 0;
}

fn released(state: anytype) bool {
    return !owns(state) and !raised(state, "BUSHOLD");
}

fn idle(state: anytype) bool {
    return released(state) and state.STATE == .IDLE;
}

fn empty(status: anytype) bool {
    return @backingInt(status.PSTART) == 0 and @backingInt(status.PSTOP) == 0 and
        @backingInt(status.PACK) == 0 and @backingInt(status.PNACK) == 0 and
        @backingInt(status.PCONT) == 0 and @backingInt(status.PABORT) == 0 and
        @backingInt(status.TXBL) != 0 and @backingInt(status.TXBUFCNT) == 0 and
        @backingInt(status.RXDATAV) == 0 and @backingInt(status.RXFULL) == 0;
}
