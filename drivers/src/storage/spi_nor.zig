//! SPI NOR flash with the commands that chips of up to 16 MiB have in common: single data line, addresses of three
//! bytes, pages of 256 bytes and sectors of 4 KiB. Polled.
//!
//! The commands and times are those of
//! - GigaDevice GD25Q16C, data sheet rev. 3.0,
//! - Winbond W25Q16JV, data sheet rev. H,
//! - Cypress S25FL216K, data sheet 002-00719 rev. *K,
//! - Puya P25Q32SH, data sheet v2.0.

const std = @import("std");
const mdf = @import("../root.zig");
const DatagramDevice = mdf.base.DatagramDevice;
const ClockDevice = mdf.base.ClockDevice;

const Command = enum(u8) {
    program_page = 0x02,
    read = 0x03,
    read_status = 0x05,
    enable_write = 0x06,
    erase_sector = 0x20,
    read_identity = 0x9f,
    release = 0xab,
    power_down = 0xb9,
};

const Status = packed struct(u8) {
    busy: bool,
    write_enabled: bool,
    /// The chips differ here.
    other: u6,
};

pub const SPI_NOR = struct {
    device: DatagramDevice,
    clock: ClockDevice,
    identity: Identity,
    /// In bytes.
    size: u32,

    pub const page_size = 256;
    pub const sector_size = 4096;

    /// The answer to command 0x9F.
    pub const Identity = extern struct {
        /// JEDEC JEP106.
        manufacturer: u8,
        memory_type: u8,
        /// The base 2 logarithm of the size.
        capacity: u8,
    };

    pub const Error = DatagramDevice.AnyError || error{
        /// Reaches beyond the end of the chip.
        OutOfRange,
        /// The chip did not accept the write enable command.
        WriteRefused,
    };
    pub const InitError = DatagramDevice.AnyError || error{
        /// Nothing answers.
        NoDevice,
        /// The capacity byte of the identity is not that of a chip from 64 KiB to 16 MiB.
        UnknownCapacity,
    };
    pub const EraseError = Error || error{Unaligned};

    /// The longest times in the data sheets are 6 ms for a page, 500 ms for a sector (GD25Q16C at 125 °C) and
    /// 10 ms from power-up to the first write (S25FL216K).
    const program_us = 10_000;
    const erase_us = 1_000_000;
    const power_up_us = 12_000;
    /// A chip can be selected 1.8 ms after its supply is there (GD25Q16C, tVSL).
    const select_us = 2_000;

    /// The bus must be in SPI mode 0 or 3, and the supply at the chip's operating voltage. A chip that is still
    /// erasing, because only the processor was reset, holds this up until it is done.
    pub fn init(device: DatagramDevice, clock: ClockDevice) InitError!SPI_NOR {
        var flash: SPI_NOR = .{ .device = device, .clock = clock, .identity = undefined, .size = undefined };
        clock.sleep_us(select_us);
        // A processor reset can leave the chip asleep. A busy chip ignores ABh.
        try flash.wake();
        // A busy chip does not answer with its identity.
        var status: Status = undefined;
        flash.wait_until_ready(erase_us, &status) catch |err| {
            const absent = @as(u8, @bitCast(status)) == 0xff;
            return if (err == error.Timeout and absent) error.NoDevice else err;
        };
        var id: [3]u8 = undefined;
        try flash.command(&.{@backingInt(Command.read_identity)}, &id);
        if (std.mem.allEqual(u8, &id, 0) or std.mem.allEqual(u8, &id, 0xff)) return error.NoDevice;
        flash.identity = .{ .manufacturer = id[0], .memory_type = id[1], .capacity = id[2] };
        if (id[2] < 16 or id[2] > 24) return error.UnknownCapacity;
        flash.size = @as(u32, 1) << @intCast(id[2]);
        return flash;
    }

    /// Wait for any previous operation. Only wake may follow this command.
    pub fn deep_power_down(flash: SPI_NOR) DatagramDevice.AnyError!void {
        try flash.wait_for_previous();
        try flash.power_command(.power_down);
    }

    /// Release without reading the electronic signature. Retry after a bus error.
    pub fn wake(flash: SPI_NOR) DatagramDevice.AnyError!void {
        try flash.power_command(.release);
    }

    fn power_command(flash: SPI_NOR, opcode: Command) DatagramDevice.AnyError!void {
        // B9h and ABh, AC characteristics tDP and tRES1 in the four
        // data sheets above. Allow margin over Puya's 3 and 8 us.
        // Even a failed transfer may have clocked the entire command.
        defer flash.clock.sleep_us(20);
        try flash.send(&.{&.{@backingInt(opcode)}});
    }

    pub fn read(flash: SPI_NOR, address: u32, buffer: []u8) Error!void {
        try flash.check_range(address, buffer.len);
        if (buffer.len == 0) return;
        try flash.wait_for_previous();
        try flash.command(&with_address(.read, address), buffer);
    }

    /// Clears bits; only `erase_sector` sets them. A protected part of the chip ignores this without an error, so
    /// read back if the chip can be protected. After an error the range can be written in part.
    pub fn write(flash: SPI_NOR, address: u32, data: []const u8) Error!void {
        try flash.check_range(address, data.len);
        var at = address;
        var rest = data;
        while (rest.len > 0) {
            // A longer write would go on at the start of the page.
            const length = @min(rest.len, page_size - at % page_size);
            try flash.change(&.{ &with_address(.program_page, at), rest[0..length] }, program_us);
            at += @intCast(length);
            rest = rest[length..];
        }
    }

    /// Sets the 4 KiB from `address`, a multiple of `sector_size`, to 0xFF. A protected part of the chip ignores
    /// this without an error.
    pub fn erase_sector(flash: SPI_NOR, address: u32) EraseError!void {
        if (address % sector_size != 0) return error.Unaligned;
        try flash.check_range(address, sector_size);
        try flash.change(&.{&with_address(.erase_sector, address)}, erase_us);
    }

    fn check_range(flash: SPI_NOR, address: u32, length: usize) error{OutOfRange}!void {
        if (address > flash.size or length > flash.size - address) return error.OutOfRange;
    }

    /// A program or erase and all that belongs to it.
    fn change(flash: SPI_NOR, chunks: []const []const u8, limit_us: u64) Error!void {
        try flash.wait_for_previous();
        try flash.enable_write();
        try flash.send(chunks);
        var status: Status = undefined;
        try flash.wait_until_ready(limit_us, &status);
    }

    /// Repeated, since a chip ignores it for a while after power-up.
    fn enable_write(flash: SPI_NOR) Error!void {
        const timeout = flash.clock.make_timeout(.from_us(power_up_us));
        while (true) {
            const late = timeout.is_reached();
            try flash.send(&.{&.{@backingInt(Command.enable_write)}});
            if ((try flash.read_status()).write_enabled) return;
            if (late) return error.WriteRefused;
        }
    }

    /// The chip is busy here only after a call that ended with an error. It ignores all commands but the status read
    /// then.
    fn wait_for_previous(flash: SPI_NOR) DatagramDevice.AnyError!void {
        var status: Status = undefined;
        try flash.wait_until_ready(erase_us, &status);
    }

    /// `last` gets the last status read, also with a `Timeout` from here.
    fn wait_until_ready(flash: SPI_NOR, limit_us: u64, last: *Status) DatagramDevice.AnyError!void {
        last.* = @bitCast(@as(u8, 0));
        const timeout = flash.clock.make_timeout(.from_us(limit_us));
        while (true) {
            // Looked at first, so that a caller who was held up still sees a chip that is done.
            const late = timeout.is_reached();
            last.* = try flash.read_status();
            if (!last.busy) return;
            if (late) return error.Timeout;
        }
    }

    fn read_status(flash: SPI_NOR) DatagramDevice.AnyError!Status {
        var status: [1]u8 = undefined;
        try flash.command(&.{@backingInt(Command.read_status)}, &status);
        return @bitCast(status[0]);
    }

    fn command(flash: SPI_NOR, bytes: []const u8, answer: []u8) DatagramDevice.AnyError!void {
        try flash.device.connect();
        defer flash.device.disconnect();
        try flash.device.write_then_read(bytes, answer);
    }

    /// The chip starts a program or erase when it is deselected.
    fn send(flash: SPI_NOR, chunks: []const []const u8) DatagramDevice.AnyError!void {
        try flash.device.connect();
        defer flash.device.disconnect();
        try flash.device.writev(chunks);
    }

    fn with_address(command_byte: Command, address: u32) [4]u8 {
        return .{ @backingInt(command_byte), @truncate(address >> 16), @truncate(address >> 8), @truncate(address) };
    }
};

test {
    _ = @import("spi_nor_test.zig");
}
