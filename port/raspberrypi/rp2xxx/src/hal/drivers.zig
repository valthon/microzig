//!
//! This file implements driver abstractions based on HAL devices.
//!

const std = @import("std");
const flash_geometry = @import("flash_geometry.zig");
const microzig = @import("microzig");
const hal = @import("../hal.zig");
const mdf = microzig.drivers;

const drivers = microzig.drivers.base;
const time = microzig.drivers.time;

const DatagramDevice = drivers.DatagramDevice;
const Digital_IO = drivers.Digital_IO;
const ClockDevice = drivers.ClockDevice;
const I2C_Error = drivers.I2C_Device.Error;
const I2C_Address = drivers.I2C_Device.Address;

///
/// A datagram device attached to an I²C bus.
///
pub const I2C_DatagramDevice = struct {
    pub const ConnectError = DatagramDevice.ConnectError;
    pub const WriteError = DatagramDevice.WriteError;
    pub const ReadError = DatagramDevice.ReadError;

    /// Selects which I²C bus should be used.
    bus: hal.i2c.I2C,

    /// The address of our I²C device.
    address: I2C_Address,

    /// Default timeout duration
    timeout: ?mdf.time.Duration = null,

    pub fn init(bus: hal.i2c.I2C, address: I2C_Address, timeout: ?mdf.time.Duration) I2C_DatagramDevice {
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

    pub fn write_then_read(dev: I2C_DatagramDevice, src: []const u8, dst: []u8) !void {
        try dev.bus.write_then_read_blocking(dev.address, src, dst, dev.timeout);
    }

    pub fn writev_then_readv(dev: I2C_DatagramDevice, write_chunks: []const []const u8, read_chunks: []const []u8) !void {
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
            error.DeviceNotPresent,
            error.NoAcknowledge,
            error.UnknownAbort,
            error.TxFifoFlushed,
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
            error.DeviceNotPresent,
            error.NoAcknowledge,
            error.UnknownAbort,
            error.TxFifoFlushed,
            => error.IoError,

            error.Timeout => error.Timeout,
            error.NoData => return 0,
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
            error.DeviceNotPresent,
            error.NoAcknowledge,
            error.UnknownAbort,
            error.TxFifoFlushed,
            => error.IoError,

            error.Timeout => error.Timeout,
            error.NoData => {}, // Both vectors are empty.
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
            error.TxFifoFlushed => I2C_Error.UnknownAbort,
            else => |e| e,
        };
    }

    pub fn writev(dev: I2C_Device, address: I2C_Address, chunks: []const []const u8) I2C_Error!void {
        return dev.bus.writev_blocking(address, chunks, dev.timeout) catch |err| switch (err) {
            error.TxFifoFlushed => I2C_Error.UnknownAbort,
            else => |e| e,
        };
    }

    pub fn read(dev: I2C_Device, address: I2C_Address, buf: []u8) I2C_Error!usize {
        dev.bus.read_blocking(address, buf, dev.timeout) catch |err| return switch (err) {
            error.TxFifoFlushed => I2C_Error.UnknownAbort,
            else => |e| e,
        };
        return buf.len;
    }

    pub fn readv(dev: I2C_Device, address: I2C_Address, chunks: []const []u8) I2C_Error!usize {
        dev.bus.readv_blocking(address, chunks, dev.timeout) catch |err| return switch (err) {
            error.TxFifoFlushed => I2C_Error.UnknownAbort,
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
            error.TxFifoFlushed => I2C_Error.UnknownAbort,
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

///
/// A datagram device attached to an SPI bus.
///
pub const SPI_Device = struct {
    pub const ConnectError = DatagramDevice.ConnectError;
    pub const WriteError = DatagramDevice.WriteError;
    pub const ReadError = DatagramDevice.ReadError;

    bus: hal.spi.SPI,
    chip_select: ?ChipSelect = null,
    rx_dummy_data: u8,

    pub const InitOptions = struct {
        /// Chip select options
        chip_select: ?ChipSelect = null,

        /// Which dummy byte should be sent during reads
        rx_dummy_data: u8 = 0x00,
    };

    pub const ChipSelect = struct {
        pin: hal.gpio.Pin,
        active_level: Digital_IO.State = .low,
    };

    pub fn init(bus: hal.spi.SPI, options: InitOptions) SPI_Device {
        if (options.chip_select) |cs| {
            cs.pin.set_function(.sio);
            cs.pin.set_direction(.out);
        }

        var dev: SPI_Device = .{
            .bus = bus,
            .chip_select = options.chip_select,
            .rx_dummy_data = options.rx_dummy_data,
        };
        // set the chip select to "deselect" the device
        dev.disconnect();
        return dev;
    }

    pub fn datagram_device(dev: *SPI_Device) DatagramDevice {
        return .{
            .ptr = dev,
            .vtable = &vtable,
        };
    }

    pub fn connect(dev: SPI_Device) !void {
        if (dev.chip_select) |cs| {
            const actual_level = cs.pin.read();

            const target_level: u1 = switch (cs.active_level) {
                .low => 0,
                .high => 1,
            };

            if (target_level == actual_level)
                return error.DeviceBusy;

            cs.pin.put(target_level);
        }
    }

    pub fn disconnect(dev: SPI_Device) void {
        if (dev.chip_select) |cs|
            cs.pin.put(switch (cs.active_level) {
                .low => 1,
                .high => 0,
            });
    }

    pub fn write(dev: SPI_Device, datagrams: []const u8) !void {
        dev.bus.write_blocking(u8, datagrams);
    }

    pub fn writev(dev: SPI_Device, datagrams: []const []const u8) !void {
        dev.bus.writev_blocking(u8, datagrams);
    }

    pub fn read(dev: SPI_Device, datagrams: []u8) !void {
        dev.bus.read_blocking(u8, dev.rx_dummy_data, datagrams);
    }

    pub fn readv(dev: SPI_Device, datagrams: []const []u8) !usize {
        dev.bus.readv_blocking(u8, dev.rx_dummy_data, datagrams);
        return microzig.utilities.SliceVector([]u8).init(datagrams).size();
    }

    const vtable = DatagramDevice.VTable{
        .connect_fn = connect_fn,
        .disconnect_fn = disconnect_fn,
        .writev_fn = writev_fn,
        .readv_fn = readv_fn,
    };

    fn connect_fn(dd: *anyopaque) ConnectError!void {
        const dev: *SPI_Device = @ptrCast(@alignCast(dd));
        try dev.connect();
    }

    fn disconnect_fn(dd: *anyopaque) void {
        const dev: *SPI_Device = @ptrCast(@alignCast(dd));
        dev.disconnect();
    }

    fn writev_fn(dd: *anyopaque, chunks: []const []const u8) WriteError!void {
        const dev: *SPI_Device = @ptrCast(@alignCast(dd));
        dev.bus.writev_blocking(u8, chunks);
    }

    fn readv_fn(dd: *anyopaque, chunks: []const []u8) ReadError!usize {
        const dev: *SPI_Device = @ptrCast(@alignCast(dd));
        return dev.readv(chunks);
    }
};

///
/// Implementation of a digital i/o device.
///
pub const GPIO_Device = struct {
    pub const SetDirError = Digital_IO.SetDirError;
    pub const SetBiasError = Digital_IO.SetBiasError;
    pub const WriteError = Digital_IO.WriteError;
    pub const ReadError = Digital_IO.ReadError;

    pub const State = Digital_IO.State;
    pub const Direction = Digital_IO.Direction;

    pin: hal.gpio.Pin,

    pub fn init(pin: hal.gpio.Pin) GPIO_Device {
        return .{ .pin = pin };
    }

    pub fn digital_io(dio: *GPIO_Device) Digital_IO {
        return Digital_IO{
            .ptr = dio,
            .vtable = &vtable,
        };
    }

    pub fn set_direction(dio: GPIO_Device, dir: Direction) SetDirError!void {
        dio.pin.set_direction(switch (dir) {
            .output => .out,
            .input => .in,
        });
    }

    pub fn set_bias(dio: GPIO_Device, maybe_bias: ?State) SetBiasError!void {
        dio.pin.set_pull(if (maybe_bias) |bias| switch (bias) {
            .low => .down,
            .high => .up,
        } else .disabled);
    }

    pub fn write(dio: GPIO_Device, state: State) WriteError!void {
        dio.pin.put(state.value());
    }

    pub fn read(dio: GPIO_Device) ReadError!State {
        return @fromBackingInt(dio.pin.read());
    }

    const vtable = Digital_IO.VTable{
        .set_direction_fn = set_direction_fn,
        .set_bias_fn = set_bias_fn,
        .write_fn = write_fn,
        .read_fn = read_fn,
    };

    fn set_direction_fn(io: *anyopaque, dir: Direction) SetDirError!void {
        const gpio: *GPIO_Device = @ptrCast(@alignCast(io));
        try gpio.set_direction(dir);
    }

    fn set_bias_fn(io: *anyopaque, bias: ?State) SetBiasError!void {
        const gpio: *GPIO_Device = @ptrCast(@alignCast(io));

        try gpio.set_bias(bias);
    }

    fn write_fn(io: *anyopaque, state: State) WriteError!void {
        const gpio: *GPIO_Device = @ptrCast(@alignCast(io));

        try gpio.write(state);
    }

    fn read_fn(io: *anyopaque) ReadError!State {
        const gpio: *GPIO_Device = @ptrCast(@alignCast(io));
        return try gpio.read();
    }
};

///
/// Implementation of a `ClockDevice` that uses the HAL's `time` module.
///
pub fn clock_device() ClockDevice {
    const S = struct {
        const vtable: ClockDevice.VTable = .{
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

const CYW43_PIO_SPI = microzig.hal.cyw49_pio_spi.CYW43_PIO_SPI;
const CYW43_SPI = microzig.drivers.wireless.CYW43_SPI;
const CYW43_Bus = microzig.drivers.wireless.CYW43_Bus;
const CYW43_Runner = microzig.drivers.wireless.CYW43_Runner;

pub const CYW43_PIO_DeviceConfig = struct {
    spi: hal.cyw49_pio_spi.CYW43_PIO_SPI_Config,
    pwr_pin: hal.gpio.Pin,
};

// TODO: CYW43 top level struct just for testing purpose (please redesign)
pub const CYW43_PIO_Device = struct {
    const Self = @This();
    pwr_pin: GPIO_Device = undefined,
    cyw43_pio_spi: CYW43_PIO_SPI = undefined,
    cyw43_spi: CYW43_SPI = undefined,
    cyw43_bus: CYW43_Bus = undefined,
    cyw43_runner: CYW43_Runner = undefined,

    pub fn init(self: *Self, config: CYW43_PIO_DeviceConfig) !void {
        std.log.info("before gpio init", .{});

        self.cyw43_pio_spi = try hal.cyw49_pio_spi.init(config.spi);
        errdefer self.cyw43_pio_spi.deinit();
        self.cyw43_spi = self.cyw43_pio_spi.cyw43_spi();

        config.pwr_pin.set_function(.sio);
        config.pwr_pin.set_direction(.out);
        var pwr_gpio = GPIO_Device.init(config.pwr_pin);

        self.cyw43_bus = .{ .pwr_pin = pwr_gpio.digital_io(), .spi = &self.cyw43_spi, .internal_delay_ms = hal.time.sleep_ms };
        self.cyw43_runner = .{ .bus = &self.cyw43_bus, .internal_delay_ms = hal.time.sleep_ms };

        try self.cyw43_runner.init();
    }

    pub fn test_loop(self: *Self) void {
        while (true) {
            _ = self.cyw43_runner.run();
        }
    }
};

pub const WiFi = struct {
    const Self = @This();
    pub const Chip = mdf.wireless.Cyw43439;
    pub const recv = Chip.recv_zc;
    pub const send = Chip.send_zc;
    pub const ready = Chip.ready;

    const SPI = @import("cyw43439_pio_spi.zig");
    pub const Options = struct {
        handle_irq: bool = false,
        country: Chip.InitOptions.Country = .{},
    };

    spi: ?SPI = null,
    chip: Chip = .{}, // cyw43 chip interface
    handle_irq: bool = false,

    pub fn init(self: *Self, opt: Options) !*Chip {
        if (self.spi != null) return error.WiFiAlreadyInitialized;
        self.spi = try SPI.init(.{});
        self.handle_irq = opt.handle_irq;
        try self.chip.init(
            .{
                .ptr = self,
                .vtable = &.{
                    .read = Self.read,
                    .write = Self.write,
                    .irq_cleared = Self.irq_cleared,
                },
            },
            hal.time.sleep_ms,
            .{ .country = opt.country },
        );
        if (opt.handle_irq) {
            self.set_irq_enabled(true);
        }
        return &self.chip;
    }

    /// Recover the chip using the PIO state machine and program claimed by init.
    pub fn restart(self: *Self, opt: Options) !*Chip {
        if (self.spi == null) return error.WiFiNotInitialized;
        var cycle: RestartCycle = .{ .wifi = self, .handle_irq = opt.handle_irq };
        try self.chip.restart(.{ .country = opt.country }, &cycle, RestartCycle.run);
        if (opt.handle_irq) self.set_irq_enabled(true);
        return &self.chip;
    }

    const RestartCycle = struct {
        wifi: *Self,
        handle_irq: bool,

        fn run(ptr: *anyopaque) !void {
            const cycle: *RestartCycle = @ptrCast(@alignCast(ptr));
            cycle.wifi.disable_irq();
            try cycle.wifi.spi.?.power_cycle();
            cycle.wifi.handle_irq = cycle.handle_irq;
        }
    };

    fn write(ptr: *anyopaque, words: []u32) void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        // Disable interrupts during spi communication
        const enabled = self.is_irq_enabled();
        if (enabled) self.set_irq_enabled(false);
        defer if (enabled) self.set_irq_enabled(true);

        self.spi.?.write(words);
    }

    fn read(ptr: *anyopaque, words: []u32) void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        // Disable interrupts during spi communication
        const enabled = self.is_irq_enabled();
        if (enabled) self.set_irq_enabled(false);
        defer if (enabled) self.set_irq_enabled(true);

        self.spi.?.read(words);
    }

    fn irq_cleared(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (!self.handle_irq) return;
        self.set_irq_enabled(true);
    }

    fn set_irq_enabled(self: *Self, enable: bool) void {
        if (self.spi) |*spi| spi.pins.io.set_irq_enabled(.{ .high = 1 }, enable);
    }

    // Returns true if this is source of interrupt
    pub fn disable_irq_if(self: *Self, trg: hal.gpio.IRQ_Trigger) bool {
        const spi = self.spi orelse return false;
        if (trg.pin == spi.pins.io and trg.events.high == 1) {
            self.set_irq_enabled(false);
            return true;
        }
        return false;
    }

    pub fn disable_irq(self: *Self) void {
        self.set_irq_enabled(false);
    }

    fn is_irq_enabled(self: *Self) bool {
        if (!self.handle_irq) return false;
        const spi = self.spi orelse return false;
        const events = irq_enabled_events(spi.pins.io);
        return events.high == 1;
    }

    fn irq_enabled_events(pin: hal.gpio.Pin) hal.gpio.IRQ_Events {
        const core_num = microzig.hal.get_cpu_id();
        const IO_BANK0 = microzig.chip.peripherals.IO_BANK0;
        const ints_base: [*]volatile u32 = switch (core_num) {
            0 => @ptrCast(&IO_BANK0.PROC0_INTE0),
            else => @ptrCast(&IO_BANK0.PROC1_INTE0),
        };
        const pin_num = @backingInt(pin);
        const bits: u4 = @truncate(ints_base[pin_num >> 3] & 0xF);
        const events: hal.gpio.IRQ_Events = @bitCast(bits);
        return events;
    }
};

/// A caller-owned flash interval in physical flash offsets, with the same
/// offsets in the XIP mapping. `init` refuses a region that does not use
/// identity address translation.
/// The caller must keep the other core and DMA
/// off XIP during mutation. See RP2040 Datasheet §§2.6.3 (XIP and SSI) and
/// 2.8.3.1.3 (ROM flash functions), and RP2350 Datasheet §§2.2.2 (XIP),
/// 12.14.5 (QMI direct mode), and 5.4.8.10–11 (ROM erase and program).
pub const Flash = struct {
    pub const Error = error{ OutOfBounds, Unaligned, TransferTooLarge };
    pub const InitError = Error || error{NotIdentityMapped};
    pub const write_size = flash_geometry.page_size;
    pub const read_size = 1;
    pub const erase_size = flash_geometry.sector_size;

    base: u32,
    size: u32,

    /// QMI ATRANS0–3 BASE and SIZE, which translate the CS0 XIP window in
    /// four 4 MiB windows, both in 4 KiB sectors. Reset is identity (RP2350
    /// Datasheet §12.14.4 and Table 1416). A partition boot maps the
    /// partition at 0x10000000 and sizes the mapping to it, and accesses
    /// past it bus-fault (§5.1.19).
    pub const Window = struct { base: u12, size: u11 };
    pub const Translation = [4]Window;
    pub const identity_translation: Translation = .{
        .{ .base = 0x000, .size = 0x400 },
        .{ .base = 0x400, .size = 0x400 },
        .{ .base = 0x800, .size = 0x400 },
        .{ .base = 0xc00, .size = 0x400 },
    };

    /// The live translation. RP2040 has no address translation.
    pub fn current_translation() Translation {
        return switch (hal.compatibility.chip) {
            .RP2040 => identity_translation,
            .RP2350 => blk: {
                const qmi = microzig.chip.peripherals.QMI;
                const regs = .{ qmi.ATRANS0.read(), qmi.ATRANS1.read(), qmi.ATRANS2.read(), qmi.ATRANS3.read() };
                var translation: Translation = undefined;
                inline for (regs, 0..) |reg, n| translation[n] = .{ .base = reg.BASE, .size = reg.SIZE };
                break :blk translation;
            },
        };
    }

    /// Whether XIP offsets [base, base + size) read the same physical
    /// offsets: every 4 MiB window they touch has BASE equal to its own
    /// start and a SIZE aperture that covers the part used. Sector offsets
    /// at or past SIZE bus-fault (§12.14.4).
    pub fn identity_mapped(translation: Translation, base: u32, size: u32) bool {
        const window_size = 1 << 22;
        const end = @as(u64, base) + size;
        var offset: u64 = base;
        while (offset < end) {
            const index = offset / window_size;
            if (index >= translation.len) return false;
            const window = translation[@intCast(index)];
            const window_start = index * window_size;
            const used_end = @min(end, window_start + window_size);
            if (window.base != index * (window_size / erase_size)) return false;
            if (used_end - window_start > @as(u64, window.size) * erase_size) return false;
            offset = used_end;
        }
        return true;
    }

    pub fn init(base: u32, size: u32) InitError!Flash {
        return init_with_translation(current_translation(), base, size);
    }

    pub fn init_with_translation(translation: Translation, base: u32, size: u32) InitError!Flash {
        // Only the primary flash aperture (CS0 on RP2350) is supported.
        const xip_size = flash_geometry.xip_size;
        if (size == 0 or base >= xip_size or size > xip_size - base) return error.OutOfBounds;
        if (base % erase_size != 0 or size % erase_size != 0) return error.Unaligned;
        if (!identity_mapped(translation, base, size)) return error.NotIdentityMapped;
        return .{ .base = base, .size = size };
    }

    pub fn read(flash: Flash, offset: u32, dest: []u8) Error!void {
        const address = try flash.transfer(offset, dest.len, read_size);
        if (dest.len == 0) return;
        const source: [*]const u8 = @ptrFromInt(hal.flash.XIP_BASE + address);
        @memcpy(dest, source[0..dest.len]);
    }

    pub fn write(flash: Flash, offset: u32, data: []const u8) Error!void {
        const address = try flash.transfer(offset, data.len, write_size);
        if (data.len == 0) return;
        // The source may itself be in XIP flash. The ROM reads it with XIP off.
        var page: [write_size]u8 align(4) = undefined;
        @memcpy(&page, data);
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        hal.flash.range_program(address, &page);
    }

    pub fn erase(flash: Flash, offset: u32) Error!void {
        const address = try flash.erase_address(offset);
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        hal.flash.range_erase(address, erase_size);
    }

    fn erase_address(flash: Flash, offset: u32) Error!u32 {
        return flash.access(offset, erase_size, erase_size);
    }

    fn transfer(flash: Flash, offset: u32, len: usize, alignment: u32) Error!u32 {
        if (len > write_size) return error.TransferTooLarge;
        return flash.access(offset, len, alignment);
    }

    fn access(flash: Flash, offset: u32, len: usize, alignment: u32) Error!u32 {
        if (offset > flash.size or len > flash.size - offset) return error.OutOfBounds;
        if (offset % alignment != 0 or len % alignment != 0) return error.Unaligned;
        return flash.base + offset;
    }
};

test "Flash translates caller-owned offsets and enforces the store geometry" {
    const sector = Flash.erase_size;
    const flash = try Flash.init_with_translation(Flash.identity_translation, 0x8000, 2 * sector);
    try std.testing.expectEqual(@as(u32, 0x8001), try flash.transfer(1, 256, 1));
    try std.testing.expectError(error.TransferTooLarge, flash.transfer(0, 257, 1));
    try std.testing.expectError(error.Unaligned, flash.transfer(4, 256, 256));
    try std.testing.expectError(error.Unaligned, flash.transfer(0, 4, 256));
    try std.testing.expectEqual(@as(u32, 0x8000 + sector), try flash.erase_address(sector));
    try std.testing.expectError(error.Unaligned, flash.erase_address(4));
    try std.testing.expectError(error.OutOfBounds, flash.erase_address(flash.size));
    try std.testing.expectError(error.OutOfBounds, flash.erase_address(0xfffff000));
    _ = try Flash.init_with_translation(Flash.identity_translation, 0x0100_0000 - sector, sector);
    try std.testing.expectError(error.OutOfBounds, Flash.init_with_translation(Flash.identity_translation, 0x0100_0000 - sector, 2 * sector));
    try std.testing.expectError(error.OutOfBounds, Flash.init_with_translation(Flash.identity_translation, 0xfffff000, sector));
    try std.testing.expectError(error.OutOfBounds, Flash.init_with_translation(Flash.identity_translation, 0, 0));
    try std.testing.expectError(error.Unaligned, Flash.init_with_translation(Flash.identity_translation, 1, sector));
    try std.testing.expectError(error.Unaligned, Flash.init_with_translation(Flash.identity_translation, 0, sector + 1));
}

test "Flash refuses regions outside an identity XIP mapping" {
    const sector = Flash.erase_size;
    const scratch = 4 * 1024 * 1024 - 3 * sector;
    // A 2 MiB partition booted from offset 0: identity, but SIZE ends at 2 MiB.
    const small: Flash.Translation = .{ .{ .base = 0, .size = 0x200 }, .{ .base = 0, .size = 0 }, .{ .base = 0, .size = 0 }, .{ .base = 0, .size = 0 } };
    try std.testing.expect(Flash.identity_mapped(small, 0, 0x20_0000));
    try std.testing.expectError(error.NotIdentityMapped, Flash.init_with_translation(small, scratch, 3 * sector));
    // RP2350 Datasheet §5.1.19 Table 461: 6 MB partition at 1 MB.
    const moved: Flash.Translation = .{ .{ .base = 0x100, .size = 0x400 }, .{ .base = 0x500, .size = 0x200 }, .{ .base = 0, .size = 0 }, .{ .base = 0, .size = 0 } };
    try std.testing.expect(!Flash.identity_mapped(moved, 0, sector));
    try std.testing.expectError(error.NotIdentityMapped, Flash.init_with_translation(moved, 0x10_0000, sector));
    // Reset state, and a region spanning two identity windows.
    _ = try Flash.init_with_translation(Flash.identity_translation, scratch, 3 * sector);
    try std.testing.expect(Flash.identity_mapped(Flash.identity_translation, 0x40_0000 - sector, 2 * sector));
    // The second window shrunk: the spanning region is refused.
    const short: Flash.Translation = .{ .{ .base = 0, .size = 0x400 }, .{ .base = 0x400, .size = 0 }, .{ .base = 0, .size = 0 }, .{ .base = 0, .size = 0 } };
    try std.testing.expect(!Flash.identity_mapped(short, 0x40_0000 - sector, 2 * sector));
    try std.testing.expect(Flash.identity_mapped(short, 0, 0x40_0000));
    // One sector short of the window: the last scratch sector is refused.
    var one_short = Flash.identity_translation;
    one_short[0].size = 0x3ff;
    try std.testing.expectError(error.NotIdentityMapped, Flash.init_with_translation(one_short, scratch, 3 * sector));
    _ = try Flash.init_with_translation(one_short, scratch - sector, 3 * sector);
}
