//!
//! This file implements the SPI driver for the CH32V chip family
//!
//! Based on the WCH CH32V20x SPI peripheral implementation.
//! Reference: CH32V20x Reference Manual Section on SPI
//!
//! Pin Configuration Requirements:
//! ==============================
//! SPI1 Default Pins (config.remap = .default):
//!   PA5: SCK  (Alternate Function Push-Pull, 50MHz)
//!   PA6: MISO (Input Floating or Input Pull-up)
//!   PA7: MOSI (Alternate Function Push-Pull, 50MHz)
//!
//! SPI1 Remapped Pins (config.remap = .remap1):
//!   PB3: SCK  (Alternate Function Push-Pull, 50MHz)
//!   PB4: MISO (Input Floating or Input Pull-up)
//!   PB5: MOSI (Alternate Function Push-Pull, 50MHz)
//!
//! SPI2 Pins (no remap available):
//!   PB13: SCK  (Alternate Function Push-Pull, 50MHz)
//!   PB14: MISO (Input Floating or Input Pull-up)
//!   PB15: MOSI (Alternate Function Push-Pull, 50MHz)
//!
//! Chip Select (CS) Pin:
//! ====================
//! CS is NOT managed by this HAL - you must handle it manually.
//! For automatic CS management, use SPI_DatagramDevice wrapper (see drivers.zig).
//!
//! User must configure all pins before calling apply()
//!

const microzig = @import("microzig");
const mdf = microzig.drivers;
const hal = microzig.hal;
const gpio = hal.gpio;
const dma = @import("dma.zig");

const SPI1 = microzig.chip.peripherals.SPI1;
const SPI2 = microzig.chip.peripherals.SPI2;

const SPI_Regs = microzig.chip.types.peripherals.SPI1;

pub const Error = error{
    Timeout,
    Overrun,
    ModeFault,
    Disabled,
    CrcError,
    TransferTooLong,
    DmaTransferFailed,
    DmaBusy,
    ClockUnavailable,
    NoData,
};

/// Clock polarity configuration
pub const Polarity = enum(u1) {
    idle_low = 0, // Clock is low when idle (CPOL=0)
    idle_high = 1, // Clock is high when idle (CPOL=1)
};

/// Clock phase configuration
pub const Phase = enum(u1) {
    first_edge = 0, // Data captured on first clock edge (CPHA=0)
    second_edge = 1, // Data captured on second clock edge (CPHA=1)
};

/// Bit order configuration
pub const BitOrder = enum(u1) {
    msb_first = 0, // MSB transmitted first
    lsb_first = 1, // LSB transmitted first
};

/// Data frame format
pub const DataSize = enum(u1) {
    eight_bit = 0, // 8-bit data frames
    sixteen_bit = 1, // 16-bit data frames (not yet supported)
};

/// Pin remapping configuration for SPI peripherals
///
/// SPI1 has 2 configurations (1 bit: PCFR1.SPI1_RM):
///   .default (0): NSS=PA4, SCK=PA5, MISO=PA6, MOSI=PA7
///   .remap1  (1): NSS=PA15, SCK=PB3, MISO=PB4, MOSI=PB5
///
/// SPI2 has only 1 configuration (no remap available):
///   .default: NSS=PB12, SCK=PB13, MISO=PB14, MOSI=PB15
///
/// See CH32V Reference Manual AFIO_PCFR1 section for details
pub const Remap = enum(u1) {
    default = 0,
    remap1 = 1,
};

pub const Config = struct {
    /// DMA configuration for SPI transfers (optional)
    /// When configured, enables DMA for transfers >= threshold bytes
    /// Smaller transfers automatically use polling mode
    pub const DMA_Config = struct {
        tx_channel: dma.Channel,
        rx_channel: dma.Channel,
        priority: dma.Priority = .Medium,
        /// Minimum transfer size in bytes to use DMA (smaller uses polling)
        /// Default: 16 bytes (conservative heuristic)
        threshold: usize = 16,
    };

    baud_rate: u32 = 1_000_000,
    polarity: Polarity = .idle_low,
    phase: Phase = .first_edge,
    bit_order: BitOrder = .msb_first,
    data_size: DataSize = .eight_bit,

    /// Optional DMA configuration - null means polling-only mode
    /// Example: .dma = .{ .tx_channel = .Ch3, .rx_channel = .Ch2 }
    dma: ?DMA_Config = null,

    // NOTE: Chip select (CS) must be managed manually by the caller.
    // This SPI HAL is stateless and does not manage CS pins.
    // See SPI_DatagramDevice in drivers.zig for automatic CS management.
};

pub const Setup = struct {
    instance: SPI,
    sck_pin: gpio.Pin,
    mosi_pin: ?gpio.Pin = null,
    miso_pin: ?gpio.Pin = null,
    /// AFIO pin remap — must match the pins chosen above.
    /// See the Remap enum doc comment for which pins each setting maps to.
    remap: Remap = .default,

    /// Apply settings: configure whichever pins are present, then apply
    /// the SPI peripheral config (clock, baud rate, etc.).
    pub fn apply(comptime self: Setup, comptime config: Config) void {
        if (!hal.clocks.is_ready() or hal.clocks.try_get_freqs() == null) @panic("ClockUnavailable");
        self.sck_pin.configure_alternate_function(.push_pull, .max_50MHz);
        if (self.mosi_pin) |mosi| mosi.configure_alternate_function(.push_pull, .max_50MHz);
        if (self.miso_pin) |miso| {
            miso.enable_clock();
            miso.set_input_mode(.floating);
        }
        self.instance.apply(config, self.remap);
    }
};

pub const instance = struct {
    pub const SPI1: SPI = @fromBackingInt(0);
    pub const SPI2: SPI = @fromBackingInt(1);
    pub fn num(instance_number: u2) SPI {
        return @fromBackingInt(instance_number - 1);
    }
};

pub const SPI = enum(u1) {
    _,

    pub inline fn get_regs(spi: SPI) *volatile SPI_Regs {
        return switch (@backingInt(spi)) {
            0 => @ptrCast(SPI1),
            1 => @ptrCast(SPI2),
        };
    }

    inline fn disable(spi: SPI) void {
        spi.get_regs().CTLR1.modify(.{ .SPE = 0 });
    }

    inline fn enable(spi: SPI) void {
        spi.get_regs().CTLR1.modify(.{ .SPE = 1 });
    }

    /// Initializes the SPI HW block per the Config provided
    pub fn apply(comptime spi: SPI, comptime config: Config, comptime remap: Remap) void {
        spi.try_apply(config, remap) catch |err| @panic(@errorName(err));
    }

    pub fn try_apply(comptime spi: SPI, comptime config: Config, comptime remap: Remap) error{ClockUnavailable}!void {
        if (!hal.clocks.is_ready()) return error.ClockUnavailable;
        const rcc_clocks = hal.clocks.try_get_freqs() orelse return error.ClockUnavailable;
        const regs = spi.get_regs();

        // Compile-time DMA validation
        if (comptime config.dma) |dma_cfg| {
            const tx_peripheral = comptime if (@backingInt(spi) == 0)
                dma.Peripheral.SPI1_TX
            else
                dma.Peripheral.SPI2_TX;
            const rx_peripheral = comptime if (@backingInt(spi) == 0)
                dma.Peripheral.SPI1_RX
            else
                dma.Peripheral.SPI2_RX;

            // Validate channels (compile error if invalid)
            comptime tx_peripheral.ensure_compatible_with(dma_cfg.tx_channel);
            comptime rx_peripheral.ensure_compatible_with(dma_cfg.rx_channel);
        }

        // Enable peripheral clock
        hal.clocks.enable_peripheral_clock(switch (@backingInt(spi)) {
            0 => .SPI1,
            1 => .SPI2,
        });

        // Configure AFIO remap (SPI1 only)
        hal.clocks.enable_afio_clock();
        const AFIO = microzig.chip.peripherals.AFIO;
        switch (@backingInt(spi)) {
            0 => AFIO.PCFR1.modify(.{ .SPI1_RM = @backingInt(remap) }),
            // SPI2 does not have remap support on CH32V20x
            1 => {},
        }

        // Get peripheral clock frequency
        const pclk = if (@backingInt(spi) == 0) rcc_clocks.pclk2 else rcc_clocks.pclk1;

        // Calculate baud rate prescaler
        // SPI baud rate = PCLK / (2^(BR+1))
        // BR values: 000=/2, 001=/4, 010=/8, 011=/16, 100=/32, 101=/64, 110=/128, 111=/256
        const target_div = pclk / config.baud_rate;
        var br: u3 = 0;
        var actual_div: u32 = 2;
        while (br < 7 and actual_div < target_div) : (br += 1) {
            actual_div = actual_div * 2;
        }

        // Disable peripheral for configuration
        spi.disable();

        // Configure CTLR1
        regs.CTLR1.write(.{
            .CPHA = @backingInt(config.phase),
            .CPOL = @backingInt(config.polarity),
            .MSTR = 1, // Master mode
            .BR = br,
            .SPE = 0, // Keep disabled for now
            .LSBFIRST = @backingInt(config.bit_order),
            .SSI = 1, // Internal slave select
            .SSM = 1, // Software slave management
            .RXONLY = 0, // Full duplex
            .DFF = @backingInt(config.data_size),
            .CRCNEXT = 0,
            .CRCEN = 0,
            .BIDIOE = 0,
            .BIDIMODE = 0,
        });

        // Configure CTLR2
        regs.CTLR2.modify(.{
            .RXDMAEN = 0,
            .TXDMAEN = 0,
            .SSOE = 0,
            .ERRIE = 0,
            .RXNEIE = 0,
            .TXEIE = 0,
        });

        // Enable peripheral
        spi.enable();
        hal.clocks.note_claim();
    }

    /// Reset and disable SPI peripheral
    pub fn reset(spi: SPI) void {
        spi.disable();
    }

    fn begin_transfer(spi: SPI, timeout: ?mdf.time.Duration) Error!mdf.time.Deadline {
        try require_enabled(spi.get_regs().CTLR1.read().SPE);
        return .init_relative(hal.time.get_time_since_boot(), timeout orelse .from_ms(1000));
    }

    fn pulse_reset(spi: SPI) void {
        const rcc_gate = @import("rcc_gate.zig");
        // CH32F/V20x_V30x_V31x RM §3.4.4–5: pulse this SPI instance's APB reset.
        switch (@backingInt(spi)) {
            0 => rcc_gate.pulse_reset(.APB2PRSTR, "SPI1RST"),
            1 => rcc_gate.pulse_reset(.APB1PRSTR, "SPI2RST"),
        }
    }

    fn abort_transfer(spi: SPI) void {
        restore_after_abort(spi, pulse_reset);
    }

    fn wait_for_flag(spi: SPI, comptime flag: enum { tx_empty, rx_not_empty, idle }, deadline: mdf.time.Deadline) Error!void {
        const Poll = struct {
            fn ready(bus: SPI) StatusError!bool {
                const status = bus.get_regs().STATR.read();
                try check_status(status);
                return switch (flag) {
                    .tx_empty => status.TXE == 1,
                    .rx_not_empty => status.RXNE == 1,
                    .idle => status.BSY == 0,
                };
            }
        };
        try hal.time.wait_until_ready(spi, Poll.ready, deadline, hal.time.get_time_since_boot, 100_000);
    }

    /// Write data blocking (polling mode)
    /// Discards received data
    pub fn write_blocking(
        spi: SPI,
        data: []const u8,
        timeout: ?mdf.time.Duration,
    ) Error!void {
        if (!hal.time.is_usable()) return error.ClockUnavailable;
        if (data.len == 0) return Error.NoData;

        const deadline = try spi.begin_transfer(timeout);

        const regs = spi.get_regs();
        errdefer spi.abort_transfer();

        for (data) |byte| {
            // Wait for TX buffer empty
            try spi.wait_for_flag(.tx_empty, deadline);

            // Write data
            regs.DATAR.modify(.{ .DR = byte });

            // Wait for RX buffer to have data (dummy read)
            try spi.wait_for_flag(.rx_not_empty, deadline);

            // Discard received byte
            _ = regs.DATAR.read().DR;
        }

        // Wait for transmission to complete
        try spi.wait_for_flag(.idle, deadline);
    }

    /// Write multiple buffers blocking (vectored I/O)
    /// Useful for zero-copy command+data operations
    pub fn writev_blocking(
        spi: SPI,
        chunks: []const []const u8,
        timeout: ?mdf.time.Duration,
    ) Error!void {
        if (!hal.time.is_usable()) return error.ClockUnavailable;
        const write_vec = microzig.utilities.SliceVector([]const u8).init(chunks);
        if (write_vec.size() == 0) return Error.NoData;

        const deadline = try spi.begin_transfer(timeout);

        const regs = spi.get_regs();
        errdefer spi.abort_transfer();
        var iter = write_vec.iterator();

        while (iter.next_element()) |element| {
            // Wait for TX buffer empty
            try spi.wait_for_flag(.tx_empty, deadline);

            // Write data
            regs.DATAR.modify(.{ .DR = element.value });

            // Wait for RX buffer to have data (dummy read)
            try spi.wait_for_flag(.rx_not_empty, deadline);

            // Discard received byte
            _ = regs.DATAR.read().DR;
        }

        // Wait for transmission to complete
        try spi.wait_for_flag(.idle, deadline);
    }

    /// Read data blocking (polling mode)
    /// Sends 0xFF as dummy data
    pub fn read_blocking(
        spi: SPI,
        data: []u8,
        timeout: ?mdf.time.Duration,
    ) Error!void {
        if (!hal.time.is_usable()) return error.ClockUnavailable;
        if (data.len == 0) return Error.NoData;

        const deadline = try spi.begin_transfer(timeout);

        const regs = spi.get_regs();
        errdefer spi.abort_transfer();

        for (data) |*byte| {
            // Wait for TX buffer empty
            try spi.wait_for_flag(.tx_empty, deadline);

            // Write dummy byte (0xFF)
            regs.DATAR.modify(.{ .DR = 0xFF });

            // Wait for RX buffer to have data
            try spi.wait_for_flag(.rx_not_empty, deadline);

            // Read received byte
            byte.* = @truncate(regs.DATAR.read().DR);
        }

        // Wait for transmission to complete
        try spi.wait_for_flag(.idle, deadline);
    }

    /// Read multiple buffers blocking (vectored I/O)
    pub fn readv_blocking(
        spi: SPI,
        chunks: []const []u8,
        timeout: ?mdf.time.Duration,
    ) Error!void {
        if (!hal.time.is_usable()) return error.ClockUnavailable;
        const read_vec = microzig.utilities.SliceVector([]u8).init(chunks);
        if (read_vec.size() == 0) return Error.NoData;

        const deadline = try spi.begin_transfer(timeout);

        const regs = spi.get_regs();
        errdefer spi.abort_transfer();
        var iter = read_vec.iterator();

        while (iter.next_element_ptr()) |element| {
            // Wait for TX buffer empty
            try spi.wait_for_flag(.tx_empty, deadline);

            // Write dummy byte (0xFF)
            regs.DATAR.modify(.{ .DR = 0xFF });

            // Wait for RX buffer to have data
            try spi.wait_for_flag(.rx_not_empty, deadline);

            // Read received byte
            element.value_ptr.* = @truncate(regs.DATAR.read().DR);
        }

        // Wait for transmission to complete
        try spi.wait_for_flag(.idle, deadline);
    }

    /// Simultaneous read and write blocking (full duplex)
    pub fn transceive_blocking(
        spi: SPI,
        tx_data: []const u8,
        rx_data: []u8,
        timeout: ?mdf.time.Duration,
    ) Error!void {
        if (!hal.time.is_usable()) return error.ClockUnavailable;
        if (tx_data.len == 0 or rx_data.len == 0) return Error.NoData;
        if (tx_data.len != rx_data.len) return Error.NoData;

        const deadline = try spi.begin_transfer(timeout);

        const regs = spi.get_regs();
        errdefer spi.abort_transfer();

        for (tx_data, rx_data) |tx_byte, *rx_byte| {
            // Wait for TX buffer empty
            try spi.wait_for_flag(.tx_empty, deadline);

            // Write data
            regs.DATAR.modify(.{ .DR = tx_byte });

            // Wait for RX buffer to have data
            try spi.wait_for_flag(.rx_not_empty, deadline);

            // Read received byte
            rx_byte.* = @truncate(regs.DATAR.read().DR);
        }

        // Wait for transmission to complete
        try spi.wait_for_flag(.idle, deadline);
    }

    // ========================================================================
    // DMA Functions
    // ========================================================================

    /// Write data using DMA
    /// Requires config.dma to be non-null
    /// SPI DMA requires both TX and RX channels (uses dummy RX buffer)
    pub fn write_dma(
        spi: SPI,
        comptime config: Config,
        data: []const u8,
        timeout: ?mdf.time.Duration,
    ) Error!void {
        if (!hal.time.is_usable()) return error.ClockUnavailable;
        const dma_cfg = comptime config.dma orelse @compileError("DMA config required for write_dma");

        if (data.len == 0) return Error.NoData;

        const deadline = try spi.begin_transfer(timeout);

        const count = try dma.checked_transfer_count(data.len);
        const target: dma.PeripheralTarget = .{ .addr = @intFromPtr(&spi.get_regs().DATAR) };

        var dummy_rx: u8 = undefined;
        try transfer_dma(spi, dma_cfg, target, .{ .rx = &dummy_rx, .tx = data }, count, deadline, hal.time.get_time_since_boot);
    }

    /// Read data using DMA
    /// Requires config.dma to be non-null
    /// Sends 0xFF as dummy data while reading
    pub fn read_dma(
        spi: SPI,
        comptime config: Config,
        data: []u8,
        timeout: ?mdf.time.Duration,
    ) Error!void {
        if (!hal.time.is_usable()) return error.ClockUnavailable;
        const dma_cfg = comptime config.dma orelse @compileError("DMA config required for read_dma");

        if (data.len == 0) return Error.NoData;

        const deadline = try spi.begin_transfer(timeout);

        const count = try dma.checked_transfer_count(data.len);
        const target: dma.PeripheralTarget = .{ .addr = @intFromPtr(&spi.get_regs().DATAR) };

        var dummy_tx: u8 = 0xFF;
        try transfer_dma(spi, dma_cfg, target, .{ .rx = data, .tx = @as(*const u8, &dummy_tx) }, count, deadline, hal.time.get_time_since_boot);
    }

    fn enable_dma_requests(spi: SPI, deadline: mdf.time.Deadline, comptime _: anytype) error{Timeout}!void {
        const release = @import("systick_deadline.zig").BootDeadline.init(deadline);
        const ctlr2 = &spi.get_regs().CTLR2;
        var config = ctlr2.read();
        config.RXDMAEN = 1;
        config.TXDMAEN = 1;
        try release.check();
        ctlr2.write(config);
    }

    fn disable_dma_requests(spi: SPI) void {
        spi.get_regs().CTLR2.modify(.{ .RXDMAEN = 0, .TXDMAEN = 0 });
    }

    fn poll_errors(spi: SPI) StatusError!void {
        try check_status(spi.get_regs().STATR.read());
    }

    fn wait_for_dma(spi: SPI, comptime config: Config.DMA_Config, deadline: mdf.time.Deadline) Error!void {
        const Poll = struct {
            fn ready(bus: SPI) Error!bool {
                return dma.poll_peripheral_transfer(bus, poll_errors, .{ config.tx_channel, config.rx_channel });
            }
        };
        try hal.time.wait_until_ready(spi, Poll.ready, deadline, hal.time.get_time_since_boot, null);
        try spi.wait_for_flag(.idle, deadline);
    }

    /// Write data with automatic DMA/polling selection based on threshold
    pub fn write_auto(
        spi: SPI,
        comptime config: Config,
        data: []const u8,
        timeout: ?mdf.time.Duration,
    ) Error!void {
        if (comptime config.dma) |dma_cfg| {
            if (data.len >= dma_cfg.threshold) {
                return spi.write_dma(config, data, timeout);
            }
        }
        return spi.write_blocking(data, timeout);
    }

    /// Read data with automatic DMA/polling selection based on threshold
    pub fn read_auto(
        spi: SPI,
        comptime config: Config,
        data: []u8,
        timeout: ?mdf.time.Duration,
    ) Error!void {
        if (comptime config.dma) |dma_cfg| {
            if (data.len >= dma_cfg.threshold) {
                return spi.read_dma(config, data, timeout);
            }
        }
        return spi.read_blocking(data, timeout);
    }

    /// Write multiple buffers with automatic DMA/polling selection
    pub fn writev_auto(
        spi: SPI,
        comptime config: Config,
        chunks: []const []const u8,
        timeout: ?mdf.time.Duration,
    ) Error!void {
        if (comptime config.dma) |dma_cfg| {
            // Calculate total length at runtime
            var total_len: usize = 0;
            for (chunks) |chunk| {
                total_len += chunk.len;
            }

            if (total_len >= dma_cfg.threshold) {
                // For vectored DMA, we need to send chunks sequentially
                // TODO: Optimize with scatter-gather DMA in the future
                for (chunks) |chunk| {
                    try spi.write_dma(config, chunk, timeout);
                }
                return;
            }
        }
        return spi.writev_blocking(chunks, timeout);
    }

    /// Read multiple buffers with automatic DMA/polling selection
    pub fn readv_auto(
        spi: SPI,
        comptime config: Config,
        chunks: []const []u8,
        timeout: ?mdf.time.Duration,
    ) Error!void {
        if (comptime config.dma) |dma_cfg| {
            // Calculate total length at runtime
            var total_len: usize = 0;
            for (chunks) |chunk| {
                total_len += chunk.len;
            }

            if (total_len >= dma_cfg.threshold) {
                // For vectored DMA, we need to read chunks sequentially
                // TODO: Optimize with scatter-gather DMA in the future
                for (chunks) |chunk| {
                    try spi.read_dma(config, @constCast(chunk), timeout);
                }
                return;
            }
        }
        return spi.readv_blocking(chunks, timeout);
    }
};

const StatusError = error{ Overrun, ModeFault, CrcError, ClockUnavailable };

// CH32F/V20x_V30x_V31x RM §20.2.7: check error flags in both polling and DMA.
fn check_status(status: anytype) StatusError!void {
    if (status.MODF != 0) return error.ModeFault;
    if (status.OVR != 0) return error.Overrun;
    if (status.CRCERR != 0) return error.CrcError;
}

fn transfer_dma(
    spi: anytype,
    comptime config: anytype,
    target: dma.PeripheralTarget,
    buffers: anytype,
    count: u16,
    deadline: anytype,
    comptime now: anytype,
) !void {
    const priority: dma.TransferConfig = .{ .priority = config.priority };
    var tx_started = false;
    errdefer if (tx_started) spi.abort_transfer();

    // RM §20.2.6: RXNE and TXE drive separate requests. Arm RX before
    // TX can clock a frame, checking the deadline before each channel.
    // Time can still advance between a deadline sample and the separate
    // channel-enable write that lets DMA service the request.
    try deadline.check(now());
    if (@TypeOf(buffers.rx) == *u8) {
        config.rx_channel.try_setup_fixed_transfer(buffers.rx, target, count, priority) catch return error.DmaBusy;
    } else {
        config.rx_channel.try_setup_transfer(buffers.rx, target, priority) catch return error.DmaBusy;
    }
    var tx_armed = false;
    defer {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (tx_armed) config.tx_channel.stop();
        config.rx_channel.stop();
        spi.disable_dma_requests();
    }

    try deadline.check(now());
    if (@TypeOf(buffers.tx) == *const u8) {
        config.tx_channel.try_setup_fixed_transfer(target, buffers.tx, count, priority) catch return error.DmaBusy;
    } else {
        config.tx_channel.try_setup_transfer(target, buffers.tx, priority) catch return error.DmaBusy;
    }
    tx_armed = true;
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try spi.enable_dma_requests(deadline, now);
        tx_started = true;
    }

    try spi.wait_for_dma(config, deadline);
}

fn require_enabled(spe: u1) error{Disabled}!void {
    if (spe == 0) return error.Disabled;
}

// Reset after stopping DMA so neither an in-flight frame nor a buffered RX
// word survives an abort. Restore SPI master configuration before the next call.
fn restore_after_abort(spi: anytype, comptime pulse_reset: anytype) void {
    const regs = spi.get_regs();
    var control = regs.CTLR1.read();
    const requests = regs.CTLR2.read();
    const polynomial = regs.CRCR.read();

    pulse_reset(spi);

    // MODF can clear MSTR and SPE. HAL transfers always use master mode.
    control.MSTR = 1;
    control.SPE = 0;
    control.CRCNEXT = 0;
    regs.CTLR1.write(control);
    regs.CRCR.write(polynomial);
    regs.CTLR2.write(requests);
    control.SPE = 1;
    regs.CTLR1.write(control);
}

test "SPI abort discards pending RX and restores master configuration" {
    const Fake = struct {
        fn Register(comptime T: type) type {
            return struct {
                value: T,

                fn read(reg: @This()) T {
                    return reg.value;
                }

                fn write(reg: *@This(), value: T) void {
                    reg.value = value;
                }
            };
        }

        const Control = struct { MSTR: u1 = 0, SPE: u1 = 0, CRCNEXT: u1 = 0, prescaler: u3 = 0 };
        CTLR1: Register(Control) = .{ .value = .{} },
        CTLR2: Register(u8) = .{ .value = 0 },
        CRCR: Register(u16) = .{ .value = 0 },
        pending_rx: bool = false,
        frame_in_flight: bool = false,

        fn get_regs(bus: *@This()) *@This() {
            return bus;
        }

        fn pulse_reset(bus: *@This()) void {
            bus.* = .{};
        }
    };

    var bus: Fake = .{
        .CTLR1 = .{ .value = .{ .CRCNEXT = 1, .prescaler = 4 } },
        .CTLR2 = .{ .value = 3 },
        .CRCR = .{ .value = 7 },
        .pending_rx = true,
        .frame_in_flight = true,
    };
    restore_after_abort(&bus, Fake.pulse_reset);
    const testing = @import("std").testing;
    try testing.expect(!bus.pending_rx and !bus.frame_in_flight);
    try testing.expectEqual(Fake.Control{ .MSTR = 1, .SPE = 1, .prescaler = 4 }, bus.CTLR1.value);
    try testing.expectEqual(3, bus.CTLR2.value);
    try testing.expectEqual(7, bus.CRCR.value);
}

test "SPI rejects a disabled instance at transfer admission" {
    try @import("std").testing.expectError(error.Disabled, require_enabled(0));
    try require_enabled(1);
}

test "SPI DMA checks expiry before either channel and rolls back a partial arm" {
    const Fake = struct {
        const Deadline = struct {
            expires_at: u8,

            fn check(deadline: @This(), current: u8) error{Timeout}!void {
                if (current >= deadline.expires_at) return error.Timeout;
            }
        };
        const Channel = enum {
            rx,
            tx,

            fn try_setup_transfer(ch: @This(), _: anytype, _: anytype, comptime _: dma.TransferConfig) error{Busy}!void {
                armed[@backingInt(ch)] = true;
                starts += 1;
            }

            fn try_setup_fixed_transfer(ch: @This(), write: anytype, read: anytype, _: u16, comptime transfer_config: dma.TransferConfig) error{Busy}!void {
                try ch.try_setup_transfer(write, read, transfer_config);
            }

            fn stop(ch: @This()) void {
                armed[@backingInt(ch)] = false;
            }
        };
        const config = .{ .rx_channel = Channel.rx, .tx_channel = Channel.tx, .priority = dma.Priority.Medium };
        var tick: u8 = 0;
        var starts: u8 = 0;
        var armed: [2]bool = @splat(false);
        var aborts: u8 = 0;
        var abort_while_armed = false;

        fn now() u8 {
            defer tick += 1;
            return tick;
        }

        fn enable_dma_requests(_: @This(), deadline: Deadline, comptime clock: anytype) error{Timeout}!void {
            try deadline.check(clock());
        }

        fn disable_dma_requests(_: @This()) void {}

        fn abort_transfer(_: @This()) void {
            aborts += 1;
            abort_while_armed = armed[0] or armed[1];
        }

        fn wait_for_dma(_: @This(), comptime _: @TypeOf(config), _: Deadline) error{ModeFault}!void {
            return error.ModeFault;
        }
    };

    const testing = @import("std").testing;
    const spi: Fake = .{};
    const target: dma.PeripheralTarget = .{ .addr = 0 };
    var byte: u8 = 0xff;
    var data: [2]u8 = .{ 0, 0 };
    const write_buffers = .{ .rx = &byte, .tx = @as([]const u8, &data) };
    const read_buffers = .{ .rx = @as([]u8, &data), .tx = @as(*const u8, &byte) };
    inline for (.{ write_buffers, read_buffers }) |buffers| {
        Fake.tick = 0;
        try testing.expectError(
            error.Timeout,
            transfer_dma(spi, Fake.config, target, buffers, data.len, Fake.Deadline{ .expires_at = 0 }, Fake.now),
        );
        try testing.expectEqual(0, Fake.starts);
        try testing.expectEqual(0, Fake.aborts);
    }

    Fake.tick = 0;
    try testing.expectError(
        error.Timeout,
        transfer_dma(spi, Fake.config, target, read_buffers, data.len, Fake.Deadline{ .expires_at = 1 }, Fake.now),
    );
    try testing.expectEqual(1, Fake.starts);
    try testing.expectEqual([2]bool{ false, false }, Fake.armed);
    try testing.expectEqual(0, Fake.aborts);

    Fake.tick = 0;
    try testing.expectError(
        error.ModeFault,
        transfer_dma(spi, Fake.config, target, read_buffers, data.len, Fake.Deadline{ .expires_at = 5 }, Fake.now),
    );
    try testing.expectEqual(3, Fake.starts);
    try testing.expectEqual([2]bool{ false, false }, Fake.armed);
    try testing.expectEqual(1, Fake.aborts);
    try testing.expect(!Fake.abort_while_armed);
}
