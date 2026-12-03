const std = @import("std");

const hal = @import("../hal.zig");
const microzig = if (hal.serial_fixture) hal.serial_test else @import("microzig");
const mdf = microzig.drivers;
const peripherals = microzig.chip.peripherals;
const compatibility = @import("compatibility.zig");
const drivers = mdf.base;

const gpio = @import("gpio.zig");
const time = if (hal.serial_fixture) hal.serial_test else @import("time.zig");

const version: enum {
    nrf5283x,
    nrf52840,
} = switch (compatibility.chip) {
    .nrf52, .nrf52833 => .nrf5283x,
    .nrf52840 => .nrf52840,
    else => compatibility.unsupported_chip("I2C"),
};

const I2C0 = peripherals.TWI0;
const I2C1 = peripherals.TWI1;

const I2C_Regs = microzig.chip.types.peripherals.TWI0;

const Config = struct {
    scl_pin: gpio.Pin,
    sda_pin: gpio.Pin,
    frequency: enum {
        @"100000",
        @"250000",
        @"400000",
    } = .@"100000",
};

pub const Address = drivers.I2C_Device.Address;
pub const AddressError = drivers.I2C_Device.Address.Error;
pub const Error = drivers.I2C_Device.Error || error{ BusStuck, Overrun };

pub fn num(n: u1) I2C {
    return @fromBackingInt(n);
}

pub const I2C = enum(u1) {
    _,

    fn get_regs(i2c: I2C) *volatile I2C_Regs {
        return switch (@backingInt(i2c)) {
            0 => I2C0,
            1 => I2C1,
        };
    }

    inline fn disable(i2c: I2C) void {
        i2c.get_regs().ENABLE.write(.{
            .ENABLE = .Disabled,
        });
    }

    inline fn enable(i2c: I2C) void {
        i2c.get_regs().ENABLE.write(.{
            .ENABLE = .Enabled,
        });
    }

    /// Returns BusStuck while the shared instance has an unfinished STOP.
    pub fn apply(i2c: I2C, config: Config) !void {
        try hal.wait_for_shared_dma(@backingInt(i2c));
        i2c.disable();
        hal.clear_shared_dma_registers(@backingInt(i2c));
        defer i2c.enable();

        const regs = i2c.get_regs();

        // Pins must be setup as INPUT with SOD1 drive strength
        config.scl_pin.set_direction(.in);
        config.scl_pin.set_drive_strength(.SOD1);
        switch (version) {
            .nrf5283x => regs.PSELSCL.raw = @backingInt(config.scl_pin),
            .nrf52840 => regs.PSEL.SCL.write(.{
                .PIN = config.scl_pin.index(),
                .PORT = config.scl_pin.port(),
                .CONNECT = .Connected,
            }),
        }

        config.sda_pin.set_direction(.in);
        config.sda_pin.set_drive_strength(.SOD1);
        switch (version) {
            .nrf5283x => regs.PSELSDA.raw = @backingInt(config.sda_pin),
            .nrf52840 => regs.PSEL.SDA.write(.{
                .PIN = config.sda_pin.index(),
                .PORT = config.sda_pin.port(),
                .CONNECT = .Connected,
            }),
        }

        regs.FREQUENCY.write(.{
            .FREQUENCY = switch (config.frequency) {
                .@"100000" => .K100,
                .@"250000" => .K250,
                .@"400000" => .K400,
            },
        });
    }

    /// Resets the peripheral when possible. Use deinit to report a stuck bus.
    pub fn reset(i2c: I2C) void {
        i2c.deinit() catch {
            std.log.warn("TWI reset deferred while STOP recovery is pending", .{});
        };
    }

    /// Disables I2C and resets its registers once the shared instance is free.
    pub fn deinit(i2c: I2C) error{BusStuck}!void {
        try hal.wait_for_shared_dma(@backingInt(i2c));
        i2c.disable();
        hal.clear_shared_dma_registers(@backingInt(i2c));
        const regs = i2c.get_regs();
        regs.SHORTS.raw = 0x00000000;
        regs.INTENSET.raw = 0x00000000;
        regs.ERRORSRC.raw = 0xFFFFFFFF;
        switch (version) {
            .nrf5283x => {
                regs.PSELSCL.raw = 0xFFFFFFFF;
                regs.PSELSDA.raw = 0xFFFFFFFF;
            },
            .nrf52840 => {
                regs.PSEL.SCL.raw = 0xFFFFFFFF;
                regs.PSEL.SDA.raw = 0xFFFFFFFF;
            },
        }
        regs.FREQUENCY.raw = 0x04000000;
        regs.ADDRESS.raw = 0x00000000;
    }

    fn write_byte(i2c: I2C, byte: u8, deadline: mdf.time.Deadline) Error!void {
        const regs = i2c.get_regs();
        regs.TXD.write(.{ .TXD = byte });
        try i2c.wait_for_byte(.tx, deadline);
        regs.EVENTS_TXDSENT.raw = 0;
    }

    fn read_byte(i2c: I2C, deadline: mdf.time.Deadline) Error!u8 {
        const regs = i2c.get_regs();
        try i2c.wait_for_byte(.rx, deadline);
        const v = regs.RXD.read().RXD;
        regs.EVENTS_RXDREADY.raw = 0;
        return v;
    }

    fn wait_for_byte(i2c: I2C, comptime direction: enum { tx, rx }, deadline: mdf.time.Deadline) Error!void {
        const regs = i2c.get_regs();
        while (true) {
            const ready = switch (direction) {
                .tx => regs.EVENTS_TXDSENT.read().EVENTS_TXDSENT == .Generated,
                .rx => regs.EVENTS_RXDREADY.read().EVENTS_RXDREADY == .Generated,
            };
            const byte_error = i2c.check_and_clear_error();
            // The byte events have no timestamps. Check the clock after observing
            // the event and before accepting it.
            if (deadline.is_reached_by(time.get_time_since_boot())) {
                try i2c.stop_transaction();
                return error.Timeout;
            }
            byte_error catch |err| {
                try i2c.stop_transaction();
                return err;
            };
            if (ready) return;
        }
    }

    fn clear_shorts(i2c: I2C) void {
        const regs = i2c.get_regs();
        regs.SHORTS.raw = 0x00000000;
    }

    fn stop_transaction(i2c: I2C) error{BusStuck}!void {
        const regs = i2c.get_regs();
        if (regs.EVENTS_STOPPED.read().EVENTS_STOPPED == .Generated) return;

        // nRF52840 Product Specification v1.2, TWI, "Master read sequence"
        // and "Low power": leave TWI enabled until STOPPED. Clear the byte
        // boundary suspend shortcut before resuming to stop.
        i2c.clear_shorts();
        regs.TASKS_RESUME.write(.{ .TASKS_RESUME = .Trigger });
        regs.TASKS_STOP.write(.{ .TASKS_STOP = .Trigger });
        _ = try hal.finish_dma_stop(@backingInt(i2c), .{ .mode = .twi });
    }

    fn wait_for_transaction_stop(i2c: I2C, deadline: mdf.time.Deadline) Error!void {
        // The STOP task or byte-boundary shortcut is already armed. Give it a
        // bounded cleanup window even if the transfer deadline expires first.
        const observed_at = try hal.finish_dma_stop(@backingInt(i2c), .{ .mode = .twi });
        if (deadline.is_reached_by(observed_at)) return error.Timeout;
    }

    /// Completes an already-requested TWI STOP for the shared recovery guard.
    pub fn finish_stop(i2c: I2C) error{BusStuck}!mdf.time.Absolute {
        const regs = i2c.get_regs();
        const frequency: u32 = switch (regs.FREQUENCY.read().FREQUENCY) {
            .K250 => 250_000,
            .K400 => 400_000,
            else => 100_000,
        };
        const cleanup = mdf.time.Deadline.init_relative(time.get_time_since_boot(), .from_us(hal.stop_budget_us(frequency, 9)));
        return hal.wait_for_stop(regs, cleanup, time.get_time_since_boot, false);
    }

    fn clear_events(i2c: I2C) void {
        const regs = i2c.get_regs();
        regs.EVENTS_SUSPENDED.raw = 0;
        regs.EVENTS_STOPPED.raw = 0;
        regs.EVENTS_ERROR.raw = 0;
        regs.EVENTS_TXDSENT.raw = 0;
        regs.EVENTS_RXDREADY.raw = 0;
    }

    fn clear_errors(i2c: I2C) void {
        const regs = i2c.get_regs();
        regs.ERRORSRC.raw = 0xFFFFFFFF;
    }

    fn disable_interrupts(i2c: I2C) void {
        const regs = i2c.get_regs();
        // NOTE: Ignore `.Enabled`, this is write to clear
        regs.INTENCLR.modify(.{
            .STOPPED = .Enabled,
            .ERROR = .Enabled,
            .SUSPENDED = .Enabled,
        });
    }

    // TODO: Could move the check into read/write and remove this struct
    pub const AllowReserved = enum { allow_general, allow_reserved, dont_allow_reserved };
    fn set_address(i2c: I2C, addr: Address, allow_reserved: AllowReserved) Error!void {
        try hal.wait_for_shared_dma(@backingInt(i2c));
        if (allow_reserved == .dont_allow_reserved)
            addr.check_reserved() catch return Error.IllegalAddress
        else if (allow_reserved == .allow_general)
            addr.check_reserved() catch |err| if (err != AddressError.GeneralCall)
                return Error.IllegalAddress;

        const was_enabled = i2c.get_regs().ENABLE.read().ENABLE == .Enabled;
        i2c.disable();
        if (!was_enabled) hal.clear_shared_dma_registers(@backingInt(i2c));
        defer i2c.enable();
        i2c.get_regs().ADDRESS.write(.{
            .ADDRESS = @backingInt(addr),
        });
    }

    fn check_and_clear_error(i2c: I2C) Error!void {
        const regs = i2c.get_regs();
        const error_generated = regs.EVENTS_ERROR.read().EVENTS_ERROR == .Generated;
        if (error_generated) {
            // Clear error
            regs.EVENTS_ERROR.raw = 0x0000000;
            // We expect this to return an error, if it doesn't then we don't understand the error
            const error_src = try i2c.check_error();
            if (error_src != 0) {
                std.log.err("Unknown error source, EVENTS_ERROR=0x{X}", .{error_src});
                return Error.UnknownAbort;
            }
        }
    }

    fn check_error(i2c: I2C) Error!u32 {
        const regs = i2c.get_regs();
        const error_src = regs.ERRORSRC.read();

        if (error_src.OVERRUN == .Present) {
            // Byte was received before we read the last one
            return Error.Overrun;
        } else if (error_src.ANACK == .Present) {
            // NACK received after address (device not present)
            return Error.DeviceNotPresent;
        } else if (error_src.DNACK == .Present) {
            // NACK received after sending data
            return Error.NoAcknowledge;
        }
        return @bitCast(error_src);
    }

    /// Attempts to write number of bytes provided to target device and blocks until one of the following occurs:
    /// - Bytes have been transmitted successfully
    /// - An error occurs and the transaction is aborted
    /// - The transaction times out (a null for timeout blocks indefinitely)
    ///
    pub fn write_blocking(i2c: I2C, addr: Address, data: []const u8, timeout: ?mdf.time.Duration) Error!void {
        return i2c.writev_blocking(addr, &.{data}, timeout);
    }

    /// Attempts to write number of bytes provided to target device and blocks until one of the following occurs:
    /// - Bytes have been transmitted successfully
    /// - An error occurs and the transaction is aborted
    /// - The transaction times out (a null for timeout blocks indefinitely)
    ///
    /// NOTE: This function is a vectored version of `write_blocking` and takes an array of arrays.
    ///       This pattern allows one to create better zero-copy send routines as message prefixes and
    ///       suffixes won't need to be concatenated/inserted to the original buffer, but can be managed
    ///       in a separate memory.
    ///
    pub fn writev_blocking(i2c: I2C, addr: Address, chunks: []const []const u8, timeout: ?mdf.time.Duration) Error!void {
        try i2c.set_address(addr, .allow_general);

        const write_vec = microzig.utilities.SliceVector([]const u8).init(chunks);
        if (write_vec.size() == 0)
            return Error.NoData;

        const regs = i2c.get_regs();
        const deadline = mdf.time.Deadline.init_relative(time.get_time_since_boot(), timeout);

        i2c.clear_shorts();
        i2c.clear_events();
        i2c.clear_errors();
        // Probably not needed, we never set them
        i2c.disable_interrupts();

        regs.TASKS_STARTTX.write(.{ .TASKS_STARTTX = .Trigger });

        var iter = write_vec.iterator();
        while (iter.next_element()) |element|
            try i2c.write_byte(element.value, deadline);

        regs.TASKS_STOP.write(.{ .TASKS_STOP = .Trigger });
        try i2c.wait_for_transaction_stop(deadline);
    }

    /// Attempts to read number of bytes in provided slice from target device and blocks until one
    /// of the following occurs:
    /// - Bytes have been read successfully
    /// - An error occurs and the transaction is aborted
    /// - The transaction times out (a null for timeout blocks indefinitely)
    ///
    pub fn read_blocking(i2c: I2C, addr: Address, dst: []u8, timeout: ?mdf.time.Duration) Error!void {
        return try i2c.readv_blocking(addr, &.{dst}, timeout);
    }

    /// Attempts to read number of bytes in provided slice from target device and blocks until one
    /// of the following occurs:
    /// - Bytes have been read successfully
    /// - An error occurs and the transaction is aborted
    /// - The transaction times out (a null for timeout blocks indefinitely)
    ///
    /// NOTE: This function is a vectored version of `read_blocking` and takes an array of arrays.
    ///       This pattern allows one to create better zero-copy send routines as message prefixes and
    ///       suffixes won't need to be concatenated/inserted to the original buffer, but can be managed
    ///       in a separate memory.
    ///
    pub fn readv_blocking(i2c: I2C, addr: Address, chunks: []const []u8, timeout: ?mdf.time.Duration) Error!void {
        try i2c.set_address(addr, .dont_allow_reserved);

        const read_vec = microzig.utilities.SliceVector([]u8).init(chunks);
        if (read_vec.size() == 0)
            return Error.NoData;

        const regs = i2c.get_regs();
        const deadline = mdf.time.Deadline.init_relative(time.get_time_since_boot(), timeout);

        i2c.clear_shorts();
        i2c.clear_events();
        i2c.clear_errors();
        // Probably not needed, we never set them
        i2c.disable_interrupts();

        var iter = read_vec.iterator();
        var count: usize = 0;
        const total_len = read_vec.size();
        // If we want to read more than one byte, then we have to suspend between bytes,
        // otherwise automatically trigger a stop
        if (total_len > 1) {
            regs.SHORTS.modify(.{ .BB_SUSPEND = .Enabled });
        } else {
            regs.SHORTS.modify(.{ .BB_STOP = .Enabled });
        }

        // Start reception
        regs.TASKS_STARTRX.write(.{ .TASKS_STARTRX = .Trigger });

        // Read bytes
        while (iter.next_element_ptr()) |element| {
            // Handle last byte specially
            if (count == total_len - 1) {
                // Stop after last byte
                regs.SHORTS.modify(.{ .BB_SUSPEND = .Disabled, .BB_STOP = .Enabled });
                regs.TASKS_RESUME.write(.{ .TASKS_RESUME = .Trigger });
                element.value_ptr.* = try i2c.read_byte(deadline);
                break;
            }

            regs.TASKS_RESUME.write(.{ .TASKS_RESUME = .Trigger });
            element.value_ptr.* = try i2c.read_byte(deadline);
            count += 1;
        }
        try i2c.wait_for_transaction_stop(deadline);
    }

    /// Attempts to write number of bytes provided to target device and then immediately read bytes
    /// following a repeated start command. Blocks
    /// until one of the following occurs:
    /// - Bytes have been transmitted and read successfully
    /// - An error occurs and the transaction is aborted
    /// - The transaction times out (a null for timeout blocks indefinitely)
    ///
    /// This is useful for the common scenario of writing an address to a target device, and then
    /// immediately reading bytes from that address
    ///
    /// NOTE: This function is a vectored `writev_blocking` and `readv_blocking` and takes an array
    ///       of arrays. This pattern allows one to create better zero-copy send routines as message
    ///       prefixes and suffixes won't need to be concatenated/inserted to the original buffer,
    ///       but can be managed in a separate memory.
    ///
    pub fn writev_then_readv_blocking(i2c: I2C, addr: Address, write_chunks: []const []const u8, read_chunks: []const []u8, timeout: ?mdf.time.Duration) Error!void {
        try i2c.set_address(addr, .dont_allow_reserved);

        const write_vec = microzig.utilities.SliceVector([]const u8).init(write_chunks);
        const read_vec = microzig.utilities.SliceVector([]u8).init(read_chunks);

        if (write_vec.size() == 0)
            return Error.NoData;
        if (read_vec.size() == 0)
            return Error.NoData;

        const regs = i2c.get_regs();
        const deadline = mdf.time.Deadline.init_relative(time.get_time_since_boot(), timeout);

        i2c.clear_shorts();
        i2c.clear_events();
        i2c.clear_errors();
        // Probably not needed, we never set them
        i2c.disable_interrupts();

        regs.TASKS_STARTTX.write(.{ .TASKS_STARTTX = .Trigger });

        // Write provided bytes to device
        var write_iter = write_vec.iterator();
        while (write_iter.next_element()) |element|
            try i2c.write_byte(element.value, deadline);

        // Read back requested bytes immediately following a repeated start
        var read_iter = read_vec.iterator();
        var count: usize = 0;
        const total_len = read_vec.size();
        // If we want to read more than one byte, then we have to suspend between bytes,
        // otherwise automatically trigger a stop
        if (total_len > 1) {
            regs.SHORTS.modify(.{ .BB_SUSPEND = .Enabled });
        } else {
            regs.SHORTS.modify(.{ .BB_STOP = .Enabled });
        }

        // nRF52840 Product Specification, TWI, "Master repeated start sequence":
        // STARTRX after TX begins the read phase without a STOP between phases.
        regs.TASKS_STARTRX.write(.{ .TASKS_STARTRX = .Trigger });

        // Read bytes
        while (read_iter.next_element_ptr()) |element| {
            // Handle last byte specially
            if (count == total_len - 1) {
                // Stop after last byte
                regs.SHORTS.modify(.{ .BB_SUSPEND = .Disabled, .BB_STOP = .Enabled });
                regs.TASKS_RESUME.write(.{ .TASKS_RESUME = .Trigger });
                element.value_ptr.* = try i2c.read_byte(deadline);
                break;
            }

            regs.TASKS_RESUME.write(.{ .TASKS_RESUME = .Trigger });
            element.value_ptr.* = try i2c.read_byte(deadline);
            count += 1;
        }
        try i2c.wait_for_transaction_stop(deadline);
    }
};
