//!
//! This file implements driver abstractions based on HAL devices.
//!

const std = @import("std");
const hal = @import("../hal.zig");
const microzig = if (hal.serial_fixture) hal.serial_test else @import("microzig");
const gpio = if (hal.serial_fixture) hal.serial_test.gpio else hal.gpio;
const mdf = microzig.drivers;

const drivers = microzig.drivers.base;
const time = microzig.drivers.time;

const DatagramDevice = drivers.DatagramDevice;
const Digital_IO = drivers.Digital_IO;
const I2C_Error = drivers.I2C_Device.Error;
const I2C_Address = drivers.I2C_Device.Address;

///
/// A datagram device attached to an I²C bus.
///
pub const I2C_DatagramDevice = struct {
    pub const ConnectError = DatagramDevice.ConnectError;
    pub const WriteError = DatagramDevice.WriteError;
    pub const ReadError = DatagramDevice.ReadError;

    /// Selects I²C bus should be used.
    bus: hal.i2c.I2C,

    /// The address of our I²C device.
    address: I2C_Address,

    /// Default timeout duration
    timeout: ?mdf.time.Duration = null,

    pub fn init(bus: hal.i2c.I2C, address: hal.i2c.Address, timeout: ?mdf.time.Duration) I2C_DatagramDevice {
        return .{
            .bus = bus,
            .address = address,
            .timeout = timeout,
        };
    }

    pub fn datagram_device(dev: *I2C_DatagramDevice) DatagramDevice {
        return .{
            .ptr = dev,
            .vtable = &vtable,
        };
    }

    pub fn connect(dev: I2C_DatagramDevice) ConnectError!void {
        _ = dev;
    }

    pub fn disconnect(dev: I2C_DatagramDevice) void {
        _ = dev;
    }

    pub fn write(dev: I2C_DatagramDevice, datagram: []const u8) !void {
        try dev.bus.write_blocking(dev.address, datagram, dev.timeout);
    }

    pub fn writev(dev: I2C_DatagramDevice, datagrams: []const []const u8) !void {
        try dev.bus.writev_blocking(dev.address, datagrams, dev.timeout);
    }

    pub fn read(dev: I2C_DatagramDevice, datagram: []u8) !usize {
        try dev.bus.read_blocking(dev.address, datagram, dev.timeout);
        return datagram.len;
    }

    pub fn readv(dev: I2C_DatagramDevice, datagrams: []const []u8) !usize {
        try dev.bus.readv_blocking(dev.address, datagrams, dev.timeout);
        return microzig.utilities.SliceVector([]u8).init(datagrams).size();
    }

    pub fn writev_then_readv(
        dev: I2C_DatagramDevice,
        write_chunks: []const []const u8,
        read_chunks: []const []u8,
    ) !void {
        try dev.bus.writev_then_readv_blocking(dev.address, write_chunks, read_chunks, dev.timeout);
    }

    const vtable = DatagramDevice.VTable{
        .connect_fn = null,
        .disconnect_fn = null,
        .writev_fn = writev_fn,
        .readv_fn = readv_fn,
        .writev_then_readv_fn = writev_then_readv_fn,
    };

    fn writev_fn(dd: *anyopaque, chunks: []const []const u8) WriteError!void {
        const dev: *I2C_DatagramDevice = @ptrCast(@alignCast(dd));
        return dev.writev(chunks) catch |err| switch (err) {
            error.TargetAddressReserved,
            error.IllegalAddress,
            => error.Unsupported,

            error.BufferOverrun,
            error.BusStuck,
            error.DeviceNotPresent,
            error.NoAcknowledge,
            error.UnknownAbort,
            error.Overrun,
            => error.IoError,

            error.Timeout => error.Timeout,
            error.NoData => {},
        };
    }

    fn readv_fn(dd: *anyopaque, chunks: []const []u8) ReadError!usize {
        const dev: *I2C_DatagramDevice = @ptrCast(@alignCast(dd));
        return dev.readv(chunks) catch |err| switch (err) {
            error.TargetAddressReserved,
            error.IllegalAddress,
            => error.Unsupported,

            error.BufferOverrun,
            error.BusStuck,
            error.DeviceNotPresent,
            error.NoAcknowledge,
            error.UnknownAbort,
            error.Overrun,
            => error.IoError,

            error.Timeout => error.Timeout,
            error.NoData => 0,
        };
    }

    fn writev_then_readv_fn(
        dd: *anyopaque,
        write_chunks: []const []const u8,
        read_chunks: []const []u8,
    ) (WriteError || ReadError)!void {
        const dev: *I2C_DatagramDevice = @ptrCast(@alignCast(dd));
        return dev.writev_then_readv(write_chunks, read_chunks) catch |err| switch (err) {
            error.TargetAddressReserved,
            error.IllegalAddress,
            => error.Unsupported,

            error.BufferOverrun,
            error.BusStuck,
            error.DeviceNotPresent,
            error.NoAcknowledge,
            error.UnknownAbort,
            error.Overrun,
            => error.IoError,

            error.Timeout => error.Timeout,
            error.NoData => empty_combined_transfer(write_chunks, read_chunks),
        };
    }
};

///
/// A Implementation of the I2C_Device interface
///
pub const I2C_Device = struct {
    /// Selects which I²C bus should be used.
    bus: hal.i2c.I2C,

    /// Default timeout duration
    timeout: ?mdf.time.Duration = null,

    pub fn init(bus: hal.i2c.I2C, timeout: ?mdf.time.Duration) I2C_Device {
        return .{
            .bus = bus,
            .timeout = timeout,
        };
    }

    pub fn i2c_device(dev: *I2C_Device) drivers.I2C_Device {
        return .{
            .ptr = dev,
            .vtable = &i2c_vtable,
        };
    }

    pub fn write(dev: I2C_Device, address: I2C_Address, buf: []const u8) I2C_Error!void {
        return dev.bus.write_blocking(address, buf, dev.timeout) catch |err| switch (err) {
            error.BusStuck, error.Overrun => I2C_Error.UnknownAbort,
            else => |e| e,
        };
    }

    pub fn writev(dev: I2C_Device, address: I2C_Address, chunks: []const []const u8) I2C_Error!void {
        return dev.bus.writev_blocking(address, chunks, dev.timeout) catch |err| switch (err) {
            error.BusStuck, error.Overrun => I2C_Error.UnknownAbort,
            else => |e| e,
        };
    }

    pub fn read(dev: I2C_Device, address: I2C_Address, buf: []u8) I2C_Error!usize {
        dev.bus.read_blocking(address, buf, dev.timeout) catch |err| return switch (err) {
            error.BusStuck, error.Overrun => I2C_Error.UnknownAbort,
            else => |e| e,
        };
        return buf.len;
    }

    pub fn readv(dev: I2C_Device, address: I2C_Address, chunks: []const []u8) I2C_Error!usize {
        dev.bus.readv_blocking(address, chunks, dev.timeout) catch |err| return switch (err) {
            error.BusStuck, error.Overrun => I2C_Error.UnknownAbort,
            else => |e| e,
        };
        return microzig.utilities.SliceVector([]u8).init(chunks).size();
    }

    pub fn write_then_read(dev: I2C_Device, address: I2C_Address, src: []const u8, dst: []u8) I2C_Error!void {
        return dev.writev_then_readv(address, &.{src}, &.{dst});
    }

    pub fn writev_then_readv(
        dev: I2C_Device,
        address: I2C_Address,
        write_chunks: []const []const u8,
        read_chunks: []const []u8,
    ) I2C_Error!void {
        return dev.bus.writev_then_readv_blocking(address, write_chunks, read_chunks, dev.timeout) catch |err| switch (err) {
            error.BusStuck, error.Overrun => I2C_Error.UnknownAbort,
            else => |e| e,
        };
    }

    const i2c_vtable = drivers.I2C_Device.VTable{
        .writev_fn = writev_fn,
        .readv_fn = readv_fn,
        .writev_then_readv_fn = writev_then_readv_fn,
    };

    fn writev_fn(dd: *anyopaque, address: I2C_Address, chunks: []const []const u8) I2C_Error!void {
        const dev: *I2C_Device = @ptrCast(@alignCast(dd));
        return dev.writev(address, chunks);
    }

    fn readv_fn(dd: *anyopaque, address: I2C_Address, chunks: []const []u8) I2C_Error!usize {
        const dev: *I2C_Device = @ptrCast(@alignCast(dd));
        return dev.readv(address, chunks);
    }

    fn writev_then_readv_fn(
        dd: *anyopaque,
        address: I2C_Address,
        write_chunks: []const []const u8,
        read_chunks: []const []u8,
    ) I2C_Error!void {
        const dev: *I2C_Device = @ptrCast(@alignCast(dd));
        return dev.writev_then_readv(address, write_chunks, read_chunks);
    }
};

fn empty_combined_transfer(write_chunks: []const []const u8, read_chunks: []const []u8) error{Unsupported}!void {
    for (write_chunks) |chunk| if (chunk.len != 0) return error.Unsupported;
    for (read_chunks) |chunk| if (chunk.len != 0) return error.Unsupported;
}

///
/// Implementation of a time device
///
pub const ClockDevice = struct {
    pub fn clock_device(td: *ClockDevice) drivers.ClockDevice {
        _ = td;
        return drivers.ClockDevice{
            .ptr = undefined,
            .vtable = &vtable,
        };
    }
    const vtable = drivers.ClockDevice.VTable{
        .get_time_since_boot = get_time_since_boot_fn,
        .sleep = sleep_fn,
    };

    fn get_time_since_boot_fn(td: *anyopaque) time.Absolute {
        _ = td;
        const t = hal.time.get_time_since_boot().to_us();
        return @fromBackingInt(t);
    }

    fn sleep_fn(_: *anyopaque, time_us: u64) void {
        hal.time.sleep_us(time_us);
    }
};

///
/// A datagram device attached to an SPI bus.
/// Concrete transfers borrow DMA buffers through recovery after BusStuck.
/// Erased transfers use this adapter's staging in DMA-accessible RAM.
///
pub const SPI_Device = struct {
    pub const ConnectError = DatagramDevice.ConnectError;
    pub const WriteError = DatagramDevice.WriteError;
    pub const ReadError = DatagramDevice.ReadError;
    pub const ChipSelect = struct {
        pin: gpio.Pin,
        active_level: Digital_IO.State = .low,
    };

    const DMA_State = struct {
        bytes: [64]u8 align(4) = undefined,
        pending_bus: ?hal.spim.SPIM = null,
    };

    bus: hal.spim.SPIM,
    maybe_chip_select: ?ChipSelect = null,
    /// Default transfer timeout. Null waits indefinitely.
    timeout: ?time.Duration = null,
    // Internal to the erased slots. EasyDMA can retain bytes after a call.
    _dma: DMA_State = .{},

    pub fn init(bus: hal.spim.SPIM, maybe_chip_select: ?ChipSelect) SPI_Device {
        if (maybe_chip_select) |cs|
            cs.pin.set_direction(.out);

        var dev: SPI_Device = .{
            .bus = bus,
            .maybe_chip_select = maybe_chip_select,
        };
        // set the chip select to "deselect" the device
        dev.disconnect();
        return dev;
    }

    /// Keep dev stationary in RAM while borrowed and until the original bus
    /// confirms DMA release after IoError. Caller buffers can be reused on
    /// every return and must be disjoint from the adapter's DMA staging.
    /// Writable RX buffers must also be disjoint from the vector descriptors.
    pub fn datagram_device(dev: *SPI_Device) DatagramDevice {
        return .{
            .ptr = dev,
            .vtable = &vtable,
        };
    }

    pub fn connect(dev: *const SPI_Device) ConnectError!void {
        dev.wait_for_staging() catch return error.IoError;
        dev.bus.wait_for_dma() catch return error.IoError;
        if (dev.maybe_chip_select) |cs|
            cs.pin.put(switch (cs.active_level) {
                .low => 0,
                .high => 1,
            });
    }

    pub fn disconnect(dev: SPI_Device) void {
        if (dev.maybe_chip_select) |cs|
            cs.pin.put(switch (cs.active_level) {
                .low => 1,
                .high => 0,
            });
    }

    pub fn write(dev: SPI_Device, tx: []const u8) !void {
        return dev.bus.write_blocking(tx, dev.timeout);
    }

    pub fn writev(dev: SPI_Device, datagrams: []const []const u8) !void {
        return dev.bus.writev_blocking(datagrams, dev.timeout);
    }

    pub fn read(dev: SPI_Device, rx: []u8) !usize {
        try dev.bus.read_blocking(rx, dev.timeout);
        return rx.len;
    }

    pub fn readv(dev: SPI_Device, datagrams: []const []u8) !usize {
        try dev.bus.readv_blocking(datagrams, dev.timeout);
        return microzig.utilities.SliceVector([]u8).init(datagrams).size();
    }

    const vtable = DatagramDevice.VTable{
        .connect_fn = connect_fn,
        .disconnect_fn = disconnect_fn,
        .writev_fn = writev_fn,
        .readv_fn = readv_fn,
        .writev_then_readv_fn = null,
    };

    fn connect_fn(dd: *anyopaque) ConnectError!void {
        const dev: *SPI_Device = @ptrCast(@alignCast(dd));
        return dev.connect();
    }

    fn disconnect_fn(dd: *anyopaque) void {
        const dev: *SPI_Device = @ptrCast(@alignCast(dd));
        return dev.disconnect();
    }

    fn wait_for_staging(dev: *const SPI_Device) error{BusStuck}!void {
        const owner = dev._dma.pending_bus orelse return;
        if (owner.owns_staging(&dev._dma.bytes)) try owner.wait_for_dma();
    }

    fn staged_transfer(dev: *SPI_Device, comptime Slice: type, chunks: []const Slice) (hal.spim.TransactionError || error{InvalidStaging})!void {
        try dev.wait_for_staging();
        dev._dma.pending_bus = null;
        const staging: []u8 = &dev._dma.bytes;
        const bus = dev.bus;
        bus.staged_transfer_blocking(Slice, chunks, staging, dev.timeout) catch |err| {
            if (err == error.BusStuck and bus.owns_staging(staging.ptr)) dev._dma.pending_bus = bus;
            return err;
        };
    }

    fn writev_fn(dd: *anyopaque, chunks: []const []const u8) WriteError!void {
        const dev: *SPI_Device = @ptrCast(@alignCast(dd));
        return dev.staged_transfer([]const u8, chunks) catch |err| switch (err) {
            error.BusStuck => WriteError.IoError,
            error.Timeout => WriteError.Timeout,
            else => WriteError.Unsupported,
        };
    }

    fn readv_fn(dd: *anyopaque, chunks: []const []u8) ReadError!usize {
        const dev: *SPI_Device = @ptrCast(@alignCast(dd));
        dev.staged_transfer([]u8, chunks) catch |err| return switch (err) {
            error.BusStuck => ReadError.IoError,
            error.Timeout => ReadError.Timeout,
            else => ReadError.Unsupported,
        };
        return microzig.utilities.SliceVector([]u8).init(chunks).size();
    }
};

///
/// Implementation of a `ClockDevice` that uses the HAL's `time` module.
///
pub fn clock_device() drivers.ClockDevice {
    const S = struct {
        const vtable: drivers.ClockDevice.VTable = .{
            .get_time_since_boot = get_time_since_boot_fn,
            .sleep = sleep_fn,
        };

        fn get_time_since_boot_fn(_: *anyopaque) time.Absolute {
            return hal.time.get_time_since_boot();
        }

        fn sleep_fn(_: *anyopaque, time_us: u64) void {
            hal.time.sleep_us(time_us);
        }
    };

    return .{
        .ptr = undefined,
        .vtable = &S.vtable,
    };
}

/// Internal code flash. The caller excludes firmware and reserved pages.
pub const InternalFlash = NvmcAdapter(hal.nvmc.Region);

fn NvmcAdapter(comptime Region: type) type {
    return struct {
        const Self = @This();
        pub const Error = error{ OutOfBounds, Unaligned, TransferTooLarge, NotErased, PowerFailWarning, Timeout, VerifyFailed };
        pub const write_size = @sizeOf(u32);
        pub const read_size = write_size;
        pub const erase_size = hal.nvmc.page_size;

        region: Region,

        pub fn init(region: Region) Error!Self {
            if (region.start >= region.end) return error.OutOfBounds;
            if (region.start % erase_size != 0 or region.end % erase_size != 0) return error.Unaligned;
            return .{ .region = region };
        }

        pub fn read(flash: Self, offset: u32, dest: []u8) Error!void {
            const address = try flash.transfer(offset, dest.len);
            for (0..dest.len / read_size) |i| {
                const pos = i * read_size;
                const word = flash.region.read_word(address + pos) catch |err| return map_error(err);
                std.mem.writeInt(u32, dest[pos..][0..read_size], word, .little);
            }
        }

        pub fn write(flash: Self, offset: u32, data: []const u8) Error!void {
            const address = try flash.transfer(offset, data.len);
            for (0..data.len / write_size) |i| {
                const pos = i * write_size;
                const word = std.mem.readInt(u32, data[pos..][0..write_size], .little);
                flash.region.program_word(address + pos, word) catch |err| return map_error(err);
            }
        }

        pub fn erase(flash: Self, offset: u32) Error!void {
            const address = try flash.erase_address(offset);
            flash.region.erase_page(address) catch |err| return map_error(err);
        }

        fn erase_address(flash: Self, offset: u32) Error!usize {
            return relative_address(flash.region.start, flash.region.end - flash.region.start, offset, erase_size, erase_size);
        }

        fn transfer(flash: Self, offset: u32, len: usize) Error!usize {
            if (len > 256) return error.TransferTooLarge;
            return relative_address(flash.region.start, flash.region.end - flash.region.start, offset, len, write_size);
        }

        fn map_error(err: hal.nvmc.Error) Error {
            return switch (err) {
                error.OutOfRegion => error.OutOfBounds,
                else => |e| e,
            };
        }
    };
}

/// An interval of external flash on an initialized, borrowed QSPI handle.
/// Keep the handle stationary and exclusively owned while the store uses it.
pub const QspiFlash = QspiAdapter(hal.qspi.QSPI);

fn QspiAdapter(comptime Device: type) type {
    return struct {
        const Self = @This();
        pub const Error = error{ OutOfBounds, Unaligned, TransferTooLarge, Inactive, Timeout, Faulted };
        pub const write_size = @sizeOf(u32);
        pub const read_size = write_size;
        pub const erase_size = hal.qspi.sector_size;

        qspi: *Device,
        base: u32,
        size: u32,

        pub fn init(qspi: *Device, base: u32, size: u32) Error!Self {
            switch (qspi.state) {
                .idle => return error.Inactive,
                .faulted => return error.Faulted,
                .active => {},
            }
            const capacity = qspi.config.capacity;
            if (size == 0 or base > capacity or size > capacity - base) return error.OutOfBounds;
            if (base % erase_size != 0 or size % erase_size != 0) return error.Unaligned;
            return .{ .qspi = qspi, .base = base, .size = size };
        }

        pub fn read(flash: Self, offset: u32, dest: []u8) Error!void {
            const address = try flash.transfer(offset, dest.len);
            if (dest.len == 0) return;
            flash.qspi.read(address, dest) catch |err| return map_error(err);
        }

        pub fn write(flash: Self, offset: u32, data: []const u8) Error!void {
            const address = try flash.transfer(offset, data.len);
            if (data.len == 0) return;
            flash.qspi.program(address, data) catch |err| return map_error(err);
        }

        pub fn erase(flash: Self, offset: u32) Error!void {
            const address = try relative_address(flash.base, flash.size, offset, erase_size, erase_size);
            flash.qspi.erase(@intCast(address), .sector) catch |err| return map_error(err);
        }

        fn transfer(flash: Self, offset: u32, len: usize) Error!u32 {
            if (len > hal.qspi.max_transfer) return error.TransferTooLarge;
            return @intCast(try relative_address(flash.base, flash.size, offset, len, write_size));
        }

        fn map_error(err: hal.qspi.Error) Error {
            return switch (err) {
                error.InvalidLength => error.TransferTooLarge,
                error.InvalidConfig, error.AlreadyEnabled => unreachable, // QSPI.init errors only.
                else => |e| e,
            };
        }
    };
}

fn relative_address(base: usize, size: usize, offset: u32, len: usize, alignment: usize) error{ OutOfBounds, Unaligned }!usize {
    if (offset > size or len > size - offset) return error.OutOfBounds;
    if (offset % alignment != 0 or len % alignment != 0) return error.Unaligned;
    return base + offset;
}

test "NVMC adapter validates regions and erase offsets and maps errors" {
    const page = InternalFlash.erase_size;
    const flash = try InternalFlash.init(.{ .start = page, .end = 3 * page });
    try std.testing.expectEqual(@as(usize, page + 4), try flash.transfer(4, 256));
    try std.testing.expectError(error.Unaligned, flash.transfer(1, 4));
    try std.testing.expectError(error.Unaligned, flash.transfer(0, 5));
    try std.testing.expectError(error.TransferTooLarge, flash.transfer(0, 260));
    try std.testing.expectError(error.OutOfBounds, flash.transfer(2 * page, 4));
    try std.testing.expectError(error.Unaligned, flash.erase_address(4));
    try std.testing.expectError(error.OutOfBounds, flash.erase_address(2 * page));
    try std.testing.expectError(error.OutOfBounds, InternalFlash.init(.{ .start = page, .end = page }));
    try std.testing.expectError(error.Unaligned, InternalFlash.init(.{ .start = 4, .end = page }));
    try std.testing.expectEqual(error.OutOfBounds, InternalFlash.map_error(error.OutOfRegion));
    try std.testing.expectEqual(error.PowerFailWarning, InternalFlash.map_error(error.PowerFailWarning));
}

test "flash adapters program over words that do not read erased" {
    // Like NOR flash, a second program only clears bits.
    const Chip = struct {
        var words: [2]u32 = undefined;

        start: usize = 0x1000,
        end: usize = 0x2000,
        state: enum { idle, active, faulted } = .active,
        config: struct { capacity: u32 } = .{ .capacity = 0x4000 },

        fn write_word(_: @This(), address: usize, value: u32) hal.nvmc.Error!void {
            const word = &words[(address - 0x1000) / 4];
            if (word.* != 0xffffffff) return error.NotErased;
            word.* = value;
        }

        fn program_word(_: @This(), address: usize, value: u32) hal.nvmc.Error!void {
            words[(address - 0x1000) / 4] &= value;
        }

        fn program(_: *@This(), offset: u32, data: []const u8) hal.qspi.Error!void {
            for (words[(offset - 0x1000) / 4 ..][0 .. data.len / 4], 0..) |*word, i|
                word.* &= std.mem.readInt(u32, data[i * 4 ..][0..4], .little);
        }
    };
    var chip: Chip = .{};
    const internal = try NvmcAdapter(Chip).init(chip);
    const qspi = try QspiAdapter(Chip).init(&chip, 0x1000, 0x1000);
    inline for (.{ internal, qspi }) |flash| {
        Chip.words = .{ 0xffff_0ff0, 0 };
        try flash.write(0, &.{ 0x3c, 0x3c, 0x3c, 0x3c, 0xff, 0xff, 0xff, 0xff });
        try std.testing.expectEqualSlices(u32, &.{ 0x3c3c_0c30, 0 }, &Chip.words);
    }
}

test "QSPI adapter validates regions and erase offsets and maps device failures" {
    const Device = struct {
        state: enum { idle, active, faulted } = .idle,
        config: struct { capacity: u32 } = .{ .capacity = 0x4000 },

        fn read(_: *@This(), offset: u32, _: []u8) error{InvalidLength}!void {
            std.debug.assert(offset == 0x1004);
            return error.InvalidLength;
        }

        fn erase(_: *@This(), offset: u32, _: enum { sector }) error{Timeout}!void {
            std.debug.assert(offset == 0x2000);
            return error.Timeout;
        }
    };
    const Adapter = QspiAdapter(Device);
    const sector = Adapter.erase_size;
    var device: Device = .{};
    try std.testing.expectError(error.Inactive, Adapter.init(&device, sector, 2 * sector));
    device.state = .faulted;
    try std.testing.expectError(error.Faulted, Adapter.init(&device, sector, 2 * sector));
    device.state = .active;
    try std.testing.expectError(error.OutOfBounds, Adapter.init(&device, sector, 0));
    try std.testing.expectError(error.OutOfBounds, Adapter.init(&device, 0xfffff000, sector));
    try std.testing.expectError(error.OutOfBounds, Adapter.init(&device, 3 * sector, 2 * sector));
    try std.testing.expectError(error.Unaligned, Adapter.init(&device, sector + 4, sector));
    const qspi = try Adapter.init(&device, sector, 2 * sector);
    var word: [4]u8 = @splat(0xff);
    try std.testing.expectError(error.Unaligned, qspi.read(1, &word));
    try std.testing.expectError(error.OutOfBounds, qspi.read(0xfffffffc, &word));
    var too_large: [260]u8 = @splat(0xff);
    try std.testing.expectError(error.TransferTooLarge, qspi.read(4, &too_large));
    try std.testing.expectError(error.TransferTooLarge, qspi.read(4, &word));
    try std.testing.expectError(error.Unaligned, qspi.erase(4));
    try std.testing.expectError(error.OutOfBounds, qspi.erase(2 * sector));
    try std.testing.expectError(error.Timeout, qspi.erase(sector));
}

/// Addressed TWIM adapter. Keep this object stationary in EasyDMA-accessible RAM
/// until wait_for_dma succeeds on the original bus after a stuck STOP.
pub fn I2C_DMA_Device(comptime tx_bytes: usize, comptime rx_bytes: usize) type {
    if (tx_bytes == 0 or tx_bytes > hal.i2cdma.max_tx_bytes or
        rx_bytes == 0 or rx_bytes > hal.i2cdma.max_rx_bytes)
        @compileError("TWIM storage must fit the TXD and RXD.MAXCNT registers");

    return struct {
        const Self = @This();
        const InterfaceError = drivers.I2C_Device.InterfaceError;
        pub const max_read_bytes = rx_bytes;
        pub const max_write_bytes = tx_bytes;

        bus: hal.i2cdma.I2C,
        timeout: mdf.time.Duration,
        tx: [tx_bytes]u8 align(4) = undefined,
        rx: [rx_bytes]u8 align(4) = undefined,
        held_bus: ?hal.i2cdma.I2C = null,

        pub fn init(bus: hal.i2cdma.I2C, timeout: ?mdf.time.Duration) Self {
            return .{ .bus = bus, .timeout = timeout orelse .from_ms(20) };
        }

        pub fn i2c_device(self: *Self) drivers.I2C_Device {
            return .{ .ptr = self, .vtable = &vtable };
        }

        const vtable: drivers.I2C_Device.VTable = .{
            .writev_fn = writev,
            .readv_fn = readv,
            .writev_then_readv_fn = writev_then_readv,
        };

        fn vector_len(chunks: anytype, capacity: usize) InterfaceError!usize {
            var length: usize = 0;
            for (chunks) |chunk| {
                if (chunk.len > capacity - length) return error.Unsupported;
                length += chunk.len;
            }
            if (length == 0) return error.NoData;
            return length;
        }

        fn prepare(self: *Self) InterfaceError!void {
            if (self.held_bus) |bus| {
                bus.wait_for_dma() catch return error.UnknownAbort;
                self.held_bus = null;
            }
            self.bus.wait_for_dma() catch return error.UnknownAbort;
        }

        fn stage(self: *Self, chunks: []const []const u8) void {
            var offset: usize = 0;
            for (chunks) |chunk| {
                @memcpy(self.tx[offset..][0..chunk.len], chunk);
                offset += chunk.len;
            }
            asm volatile ("dmb" ::: .{ .memory = true });
        }

        fn copy_out(self: *Self, chunks: []const []u8) void {
            asm volatile ("dmb" ::: .{ .memory = true });
            var offset: usize = 0;
            for (chunks) |chunk| {
                @memcpy(chunk, self.rx[offset..][0..chunk.len]);
                offset += chunk.len;
            }
        }

        fn bus_error(self: *Self, err: hal.i2cdma.Error) InterfaceError {
            return switch (err) {
                error.BusStuck => blk: {
                    self.held_bus = self.bus;
                    break :blk error.UnknownAbort;
                },
                error.TooMuchData => error.Unsupported,
                error.Overrun, error.Receive, error.Transmit => error.UnknownAbort,
                else => |other| other,
            };
        }

        fn writev(ptr: *anyopaque, address: I2C_Address, chunks: []const []const u8) InterfaceError!void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            const length = try vector_len(chunks, tx_bytes);
            try self.prepare();
            self.stage(chunks);
            self.bus.write_blocking(address, self.tx[0..length], self.timeout) catch |err| return self.bus_error(err);
        }

        fn readv(ptr: *anyopaque, address: I2C_Address, chunks: []const []u8) InterfaceError!usize {
            const self: *Self = @ptrCast(@alignCast(ptr));
            const length = try vector_len(chunks, rx_bytes);
            try self.prepare();
            self.bus.read_blocking(address, self.rx[0..length], self.timeout) catch |err| return self.bus_error(err);
            self.copy_out(chunks);
            return length;
        }

        fn writev_then_readv(ptr: *anyopaque, address: I2C_Address, writes: []const []const u8, reads: []const []u8) InterfaceError!void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            const send = try vector_len(writes, tx_bytes);
            const receive = try vector_len(reads, rx_bytes);
            try self.prepare();
            self.stage(writes);
            self.bus.write_then_read_blocking(address, self.tx[0..send], self.rx[0..receive], self.timeout) catch |err| return self.bus_error(err);
            self.copy_out(reads);
        }
    };
}

/// Adapts a GPIO pin to Digital_IO. Keep this handle alive while it is borrowed.
pub const GPIO_Device = struct {
    pin: hal.gpio.Pin,

    pub fn digital_io(self: *GPIO_Device) Digital_IO {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Digital_IO.VTable = .{
        .set_direction_fn = set_direction,
        .set_bias_fn = set_bias,
        .write_fn = write,
        .read_fn = read,
    };

    fn get_pin(ctx: *anyopaque) hal.gpio.Pin {
        const self: *GPIO_Device = @ptrCast(@alignCast(ctx));
        return self.pin;
    }

    fn set_direction(ctx: *anyopaque, direction: Digital_IO.Direction) Digital_IO.SetDirError!void {
        const pin = get_pin(ctx);
        pin.set_direction(if (direction == .input) .in else .out);
        // Keep read() meaningful when the pin is driving an output.
        pin.set_input_buffer(.connect);
    }

    fn set_bias(ctx: *anyopaque, bias: ?Digital_IO.State) Digital_IO.SetBiasError!void {
        get_pin(ctx).set_pull(if (bias) |side| switch (side) {
            .low => .down,
            .high => .up,
        } else .disabled);
    }

    fn write(ctx: *anyopaque, state: Digital_IO.State) Digital_IO.WriteError!void {
        get_pin(ctx).put(state.value());
    }

    fn read(ctx: *anyopaque) Digital_IO.ReadError!Digital_IO.State {
        return @fromBackingInt(@intCast(get_pin(ctx).read()));
    }
};
