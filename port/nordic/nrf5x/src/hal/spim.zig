const std = @import("std");

const hal = @import("../hal.zig");
const microzig = if (hal.serial_fixture) hal.serial_test else @import("microzig");
const mdf = microzig.drivers;
const peripherals = microzig.chip.peripherals;
const compatibility = @import("compatibility.zig");

const Deadline = mdf.time.Deadline;
const Duration = mdf.time.Duration;

const gpio = @import("gpio.zig");
const time = if (hal.serial_fixture) hal.serial_test else @import("time.zig");

const version: enum {
    nrf5283x,
    nrf52840,
} = switch (compatibility.chip) {
    .nrf52, .nrf52833 => .nrf5283x,
    .nrf52840 => .nrf52840,
    else => compatibility.unsupported_chip("SPIM"),
};

const SPIM0 = peripherals.SPIM0;
const SPIM1 = peripherals.SPIM1;

const SpimRegs = microzig.chip.types.peripherals.SPIM0;

const EASY_DMA_SIZE = std.math.maxInt(
    @FieldType(@FieldType(@FieldType(SpimRegs, "TXD"), "MAXCNT").underlying_type, "MAXCNT"),
);

const Config = struct {
    sck_pin: gpio.Pin,
    miso_pin: ?gpio.Pin = null,
    mosi_pin: ?gpio.Pin = null,
    frequency: Frequency = .@"500KHz",
    mode: enum {
        mode0, // CPOL 0, CPHA 0
        mode1, // CPOL 0, CPHA 1
        mode2, // CPOL 1, CPHA 0
        mode3, // CPOL 1, CPHA 1
    } = .mode0,
    bit_order: enum(u1) { msb_first = 0, lsb_first = 1 } = .msb_first,
    overread_char: u8 = 0x00,
    sck_drive: gpio.DriveStrength = .SOS1,
    mosi_drive: gpio.DriveStrength = .SOS1,
};

const Frequency = switch (version) {
    .nrf5283x => enum { @"125KHz", @"250KHz", @"500KHz", @"1MHz", @"2MHz", @"4MHz", @"8MHz" },
    .nrf52840 => enum { @"125KHz", @"250KHz", @"500KHz", @"1MHz", @"2MHz", @"4MHz", @"8MHz", @"16MHz", @"32MHz" },
};

pub const TransactionError = error{
    BusStuck,
    Timeout,
    /// Anomaly 58 would clock an extra byte for RX count 1 and TX count 0 or 1.
    Unsupported,
    NoData,
    Overrun,
    UnknownAbort,
};

/// Selects SPIM0 or SPIM1.
pub fn num(n: u2) SPIM {
    return @fromBackingInt(@as(u1, @intCast(n)));
}

/// After error.BusStuck, the previous transfer's buffers remain owned by
/// EasyDMA. Keep them alive and untouched until a subsequent transfer,
/// apply, or deinit on the same instance returns without error.BusStuck.
pub const SPIM = enum(u1) {
    _,

    pub fn get_regs(spi: SPIM) *volatile SpimRegs {
        return switch (@backingInt(spi)) {
            0 => SPIM0,
            1 => SPIM1,
        };
    }

    pub fn apply(spi: SPIM, config: Config) !void {
        try hal.wait_for_shared_dma(@backingInt(spi));
        const regs = spi.get_regs();
        // nRF52840 PS v1.2 §6.25.3 requires SPIM disabled for PSEL writes.
        regs.ENABLE.write(.{ .ENABLE = .Disabled });
        hal.clear_shared_dma_registers(@backingInt(spi));

        // TODO: Chip-specific
        if (config.miso_pin) |miso| {
            miso.set_direction(.in);
            switch (version) {
                .nrf5283x => regs.PSEL.MISO.write(.{
                    .PIN = miso.index(),
                    .CONNECT = .Connected,
                }),
                .nrf52840 => regs.PSEL.MISO.write(.{
                    .PIN = miso.index(),
                    .PORT = miso.port(),
                    .CONNECT = .Connected,
                }),
            }
        } else regs.PSEL.MISO.modify(.{
            .CONNECT = .Disconnected,
        });
        if (config.mosi_pin) |mosi| {
            mosi.set_direction(.out);
            mosi.set_drive_strength(config.mosi_drive);
            switch (version) {
                .nrf5283x => regs.PSEL.MOSI.write(.{
                    .PIN = mosi.index(),
                    .CONNECT = .Connected,
                }),
                .nrf52840 => regs.PSEL.MOSI.write(.{
                    .PIN = mosi.index(),
                    .PORT = mosi.port(),
                    .CONNECT = .Connected,
                }),
            }
        } else regs.PSEL.MOSI.modify(.{
            .CONNECT = .Disconnected,
        });
        // TODO: Does MOSI idle change here?
        switch (config.mode) {
            .mode0 => regs.CONFIG.write(.{
                .ORDER = @fromBackingInt(@intFromBool(config.bit_order == .lsb_first)),
                .CPHA = .Leading,
                .CPOL = .ActiveHigh,
            }),
            .mode1 => regs.CONFIG.write(.{
                .ORDER = @fromBackingInt(@intFromBool(config.bit_order == .lsb_first)),
                .CPHA = .Trailing,
                .CPOL = .ActiveHigh,
            }),
            .mode2 => regs.CONFIG.write(.{
                .ORDER = @fromBackingInt(@intFromBool(config.bit_order == .lsb_first)),
                .CPHA = .Leading,
                .CPOL = .ActiveLow,
            }),
            .mode3 => regs.CONFIG.write(.{
                .ORDER = @fromBackingInt(@intFromBool(config.bit_order == .lsb_first)),
                .CPHA = .Trailing,
                .CPOL = .ActiveLow,
            }),
        }

        switch (version) {
            .nrf5283x => regs.FREQUENCY.write(.{ .FREQUENCY = switch (config.frequency) {
                .@"125KHz" => .K125,
                .@"250KHz" => .K250,
                .@"500KHz" => .K500,
                .@"1MHz" => .M1,
                .@"2MHz" => .M2,
                .@"4MHz" => .M4,
                .@"8MHz" => .M8,
            } }),
            .nrf52840 => regs.FREQUENCY.write(.{ .FREQUENCY = switch (config.frequency) {
                .@"125KHz" => .K125,
                .@"250KHz" => .K250,
                .@"500KHz" => .K500,
                .@"1MHz" => .M1,
                .@"2MHz" => .M2,
                .@"4MHz" => .M4,
                .@"8MHz" => .M8,
                .@"16MHz" => .M16,
                .@"32MHz" => .M32,
            } }),
        }

        regs.ORC.write(.{ .ORC = config.overread_char });

        config.sck_pin.set_direction(.out);
        config.sck_pin.set_drive_strength(config.sck_drive);
        switch (version) {
            .nrf5283x => regs.PSEL.SCK.write(.{
                .PIN = config.sck_pin.index(),
                .CONNECT = .Connected,
            }),
            .nrf52840 => regs.PSEL.SCK.write(.{
                .PIN = config.sck_pin.index(),
                .PORT = config.sck_pin.port(),
                .CONNECT = .Connected,
            }),
        }

        regs.ENABLE.write(.{ .ENABLE = .Enabled });
        regs.INTENCLR.write_raw(0xFFFFFFFF);
    }

    /// Disable the peripheral once EasyDMA has released any outstanding buffers.
    pub fn deinit(spi: SPIM) error{BusStuck}!void {
        try hal.wait_for_shared_dma(@backingInt(spi));
        spi.get_regs().ENABLE.write(.{ .ENABLE = .Disabled });
        hal.clear_shared_dma_registers(@backingInt(spi));
    }

    pub fn write_blocking(spi: SPIM, data: []const u8, timeout: ?Duration) TransactionError!void {
        try spi.wait_for_dma();
        const deadline: Deadline = .init_relative(time.get_time_since_boot(), timeout);
        try spi.inner_tx_rx(data, &.{}, deadline);
    }

    pub fn writev_blocking(spi: SPIM, chunks: []const []const u8, timeout: ?Duration) TransactionError!void {
        try spi.wait_for_dma();
        const deadline: Deadline = .init_relative(time.get_time_since_boot(), timeout);
        for (chunks) |chunk| try spi.inner_tx_rx(chunk, &.{}, deadline);
    }

    pub fn read_blocking(spi: SPIM, dst: []u8, timeout: ?Duration) TransactionError!void {
        try spi.wait_for_dma();
        const deadline: Deadline = .init_relative(time.get_time_since_boot(), timeout);
        try spi.inner_tx_rx(&.{}, dst, deadline);
    }

    pub fn readv_blocking(spi: SPIM, chunks: []const []u8, timeout: ?Duration) TransactionError!void {
        try spi.wait_for_dma();
        for (chunks) |chunk| try reject_anomaly_58(0, chunk.len);
        const deadline: Deadline = .init_relative(time.get_time_since_boot(), timeout);
        for (chunks) |chunk| try spi.inner_tx_rx(&.{}, chunk, deadline);
    }

    pub fn transceive_blocking(spi: SPIM, tx: []const u8, rx: []u8, timeout: ?Duration) TransactionError!void {
        try spi.wait_for_dma();
        const deadline: Deadline = .init_relative(time.get_time_since_boot(), timeout);
        try spi.inner_tx_rx(tx, rx, deadline);
    }

    /// Staging must be nonempty and disjoint from the vector and every chunk.
    /// Writable RX chunks must also be disjoint from the vector descriptors.
    /// Reads longer than one byte need enough staging to split without a
    /// one-byte DMA chunk. Recovery precedes validation. If DMA started and
    /// this returns BusStuck, keep staging alive and untouched until release.
    pub fn staged_transfer_blocking(
        spi: SPIM,
        comptime Slice: type,
        chunks: []const Slice,
        staging: []u8,
        timeout: ?Duration,
    ) (TransactionError || error{InvalidStaging})!void {
        comptime std.debug.assert(Slice == []const u8 or Slice == []u8);
        try spi.wait_for_dma();
        if (staging.len == 0 or dma_ranges_overlap(staging, std.mem.sliceAsBytes(chunks)))
            return error.InvalidStaging;
        const limit = @min(staging.len, EASY_DMA_SIZE);
        for (chunks) |chunk| {
            if (dma_ranges_overlap(staging, chunk)) return error.InvalidStaging;
            if (Slice == []u8) try reject_anomaly_58(0, chunk.len);
            if (Slice == []u8 and chunk.len > limit and (limit == 1 or (limit == 2 and chunk.len % 2 != 0)))
                return error.InvalidStaging;
        }

        const deadline = Deadline.init_relative(time.get_time_since_boot(), timeout);
        for (chunks) |chunk| {
            var rest = chunk;
            while (rest.len != 0) {
                var count = @min(rest.len, limit);
                // Nordic nRF52832 and nRF52840 Engineering A Errata, anomaly 58:
                // a one-byte RX chunk can clock an extra byte. Share the final
                // two bytes in a chunk when splitting a larger read.
                if (Slice == []u8 and count > 2 and rest.len - count == 1) count -= 1;
                const dma = staging[0..count];
                if (Slice == []const u8) {
                    @memcpy(dma, rest[0..count]);
                    if (!hal.serial_fixture) asm volatile ("dmb" ::: .{ .memory = true });
                    try spi.inner_tx_rx_chunk(dma, staging[0..0], deadline, staging.ptr);
                } else {
                    try spi.inner_tx_rx_chunk(staging[0..0], dma, deadline, staging.ptr);
                    if (!hal.serial_fixture) asm volatile ("dmb" ::: .{ .memory = true });
                    @memcpy(rest[0..count], dma);
                }
                rest = rest[count..];
            }
        }
    }

    fn prepare_dma_transfer(spi: SPIM, tx: []const u8, rx: []u8) TransactionError!void {
        const regs = spi.get_regs();
        regs.RXD.PTR.write_raw(@truncate(@intFromPtr(rx.ptr)));
        regs.RXD.MAXCNT.write(.{ .MAXCNT = @truncate(rx.len) });

        regs.TXD.PTR.write_raw(@truncate(@intFromPtr(tx.ptr)));
        regs.TXD.MAXCNT.write(.{ .MAXCNT = @truncate(tx.len) });

        regs.EVENTS_END.write(.{ .EVENTS_END = .NotGenerated });
        regs.EVENTS_STOPPED.write(.{ .EVENTS_STOPPED = .NotGenerated });
        regs.INTENSET.modify(.{ .END = .Enabled });

        regs.TASKS_START.write(.{ .TASKS_START = .Trigger });
    }

    fn release_dma(regs: *volatile SpimRegs) void {
        regs.RXD.MAXCNT.write(.{ .MAXCNT = 0 });
        regs.TXD.MAXCNT.write(.{ .MAXCNT = 0 });
    }

    /// Waits for STOPPED and END before the caller reuses its DMA buffers.
    pub fn wait_for_dma(spi: SPIM) error{BusStuck}!void {
        return hal.wait_for_shared_dma(@backingInt(spi));
    }

    pub fn owns_staging(spi: SPIM, staging: [*]const u8) bool {
        return hal.pending_dma_owns_staging(@backingInt(spi), staging);
    }

    /// Completes an already-requested SPIM STOP for the shared recovery guard.
    pub fn finish_dma_stop(spi: SPIM) error{BusStuck}!mdf.time.Absolute {
        const regs = spi.get_regs();
        // nRF52840 PS v1.2 §§6.25.4–5 require END for DMA release and STOPPED
        // before disabling after STOP. At 250 kbps or faster the minimum wins.
        const frequency: u32 = if (regs.FREQUENCY.read().FREQUENCY == .K125) 125_000 else 250_000;
        const cleanup = Deadline.init_relative(time.get_time_since_boot(), .from_us(hal.stop_budget_us(frequency, 8)));
        const observed_at = try hal.wait_for_stop(regs, cleanup, time.get_time_since_boot, true);
        release_dma(regs);
        return observed_at;
    }

    fn inner_tx_rx(spi: SPIM, write_data: []const u8, read_data: []u8, deadline: Deadline) TransactionError!void {
        // TODO: DMA won't work if they are trying to copy from Flash (e.g. program memory). In that
        // case we'd have to copy it to RAM before doing this, buf it that's the case, maybe they
        // should just use the non-DMA peripheral? We could return an error in that case.

        // Chunkify into slices that fit in the max length for a DMA transfer
        const xfer_len = @max(write_data.len, read_data.len);
        var offset: usize = 0;
        while (offset < xfer_len) {
            const remaining = xfer_len - offset;
            var count: usize = @min(remaining, EASY_DMA_SIZE);
            // Nordic anomaly 58: avoid a one-byte RX remainder, including
            // when TX continues beyond RX. Balance a one-byte bus tail too.
            if (remaining - count == 1 or read_data.len -| offset == count + 1) count -= 1;
            const rx_chunk = dma_chunk(read_data, offset, count);
            const tx_chunk = dma_chunk(write_data, offset, count);
            try spi.inner_tx_rx_chunk(tx_chunk, rx_chunk, deadline, null);
            offset += count;
        }
    }

    fn inner_tx_rx_chunk(spi: SPIM, write_data: []const u8, read_data: []u8, deadline: Deadline, staging: ?[*]const u8) TransactionError!void {
        try reject_anomaly_58(write_data.len, read_data.len);
        if (deadline.is_reached_by(time.get_time_since_boot())) return TransactionError.Timeout;

        const regs = spi.get_regs();
        if (regs.ENABLE.read().ENABLE != .Enabled) return TransactionError.UnknownAbort;
        try spi.prepare_dma_transfer(write_data, read_data);

        // nRF52840 Product Specification, SPIM, "EasyDMA": END means both
        // channels have finished accessing RAM.
        while (true) {
            const ended = regs.EVENTS_END.read().EVENTS_END == .Generated;
            const expired = deadline.is_reached_by(time.get_time_since_boot());
            if (ended) {
                release_dma(regs);
                // END has no timestamp. Require a clock sample before the deadline.
                if (expired) return TransactionError.Timeout;
                return;
            }
            if (expired) {
                regs.TASKS_STOP.write(.{ .TASKS_STOP = .Trigger });
                _ = try hal.finish_dma_stop(@backingInt(spi), .{ .mode = .spim, .staging = staging });
                return TransactionError.Timeout;
            }
        }
    }
};

fn reject_anomaly_58(tx_count: usize, rx_count: usize) error{Unsupported}!void {
    if (rx_count == 1 and tx_count <= 1 and anomaly_58_applies()) return error.Unsupported;
}

fn anomaly_58_applies() bool {
    const chip = if (hal.serial_fixture) hal.serial_test.spim_chip() else compatibility.chip;
    switch (chip) {
        // nrfx v3.11.0 mdk/nrf52_erratas.h, nrf52_errata_58:
        // every nRF52832 revision is affected. The nrf52 target is nRF52832.
        .nrf52 => return true,
        .nrf52840 => {
            if (hal.serial_fixture) return hal.serial_test.spim_factory_revision() == 0;
            // nrfx checks these factory words to identify Engineering A.
            const Register = microzig.mmio.Mmio(packed struct(u32) { value: u32 });
            const part: *volatile Register = @ptrFromInt(0x10000130);
            const revision: *volatile Register = @ptrFromInt(0x10000134);
            return part.raw == 0x08 and revision.raw == 0;
        },
        else => return false,
    }
}

fn dma_ranges_overlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const a_start = @intFromPtr(a.ptr);
    const b_start = @intFromPtr(b.ptr);
    return if (a_start <= b_start) b_start - a_start < a.len else a_start - b_start < b.len;
}

fn dma_chunk(data: anytype, offset: usize, limit: usize) @TypeOf(data) {
    const start = @min(offset, data.len);
    return data[start..][0..@min(limit, data.len - start)];
}
