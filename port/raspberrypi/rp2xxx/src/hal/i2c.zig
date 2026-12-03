//!
//! This file implements the I²C driver for the RP2 chip family.
//!
//! Useful links:
//!     (Unofficial) I²C Reference: https://www.i2c-bus.org/
//!
const std = @import("std");
const use_fake_registers = @import("i2c-test-options").use_fake_registers;
const microzig = @import("microzig");
const mdf = microzig.drivers;
const drivers = mdf.base;
const peripherals = microzig.chip.peripherals;
const I2C0 = peripherals.I2C0;
const I2C1 = peripherals.I2C1;

const clocks = @import("clocks.zig");
const dma = @import("dma");
const resets = @import("resets.zig");
const time = @import("time.zig");
const hw = @import("hw.zig");

pub const slave = @import("i2c_slave.zig");

const I2C_Regs = microzig.chip.types.peripherals.I2C0;
const DataCommand = @FieldType(I2C_Regs, "IC_DATA_CMD").underlying_type;
const AbortSource = @FieldType(I2C_Regs, "IC_TX_ABRT_SOURCE").underlying_type;

pub const Config = struct {
    clock_config: clocks.config.Global,
    repeated_start: bool = true,
    baud_rate: u32 = 100_000,
};

pub const Address = drivers.I2C_Device.Address;
pub const AddressError = drivers.I2C_Device.Address.Error;
pub const Error = drivers.I2C_Device.Error || error{TxFifoFlushed};

pub const ConfigError = error{
    UnsupportedBaudRate,
    InputFreqTooLow,
    InputFreqTooHigh,
    HoldCountViolation,
};

const TimingRegisterValues = struct {
    scl_hcnt: u16,
    scl_lcnt: u16,
    sda_tx_hold_count: u16,
    spklen: u8,
};

fn translate_baudrate(baud_rate: u32, freq_in: u32) ConfigError!TimingRegisterValues {
    if ((baud_rate < 1) or (baud_rate > 1e6)) {
        return ConfigError.UnsupportedBaudRate;
    }

    // Per spec, must suppress at least 50ns spikes
    const spklen_u32: u32 = @divFloor(50 - 1, (@divFloor(1_000_000_000 - 1, freq_in) + 1)) + 1;

    // You shouldn't be able to drive the sys clock high enough to meet this condition, but doesn't hurt to check
    if (spklen_u32 > std.math.maxInt(u8)) return ConfigError.InputFreqTooHigh;
    const spklen: u8 = @intCast(spklen_u32);

    // I2C clock period in peripheral clock counts, rounding up
    const period: u32 = (freq_in + baud_rate / 2) / baud_rate;

    // Setting SCL low time to 60% duty cycle should meet spec
    // no matter if the receiver is operating in normal, fast mode,
    // or fast mode+ across all of those supported frequency ranges.
    // Note that these desired counts are AFTER the internal clock cycle
    // additions described below.
    const scl_lcnt_with_additions: u32 = period * 3 / 5;
    const scl_hcnt_with_additions: u32 = period - scl_lcnt_with_additions;

    // In the case where a rounding error shifts a timing parameter out of spec,
    // that means the input clock frequency is too low (not granular enough).
    // This also serves as a nice sanity check that we're still in spec no matter
    // the baud rate.
    const scl_low_ns: u64 = @as(u64, scl_lcnt_with_additions) * 1_000_000_000 / freq_in;
    const scl_high_ns: u64 = @as(u64, scl_hcnt_with_additions) * 1_000_000_000 / freq_in;
    switch (baud_rate) {
        1...100_000 => {
            const i2c_normal_scl_low_min_ns = 4700;
            const i2c_normal_scl_high_min_ns = 4000;
            if (scl_low_ns < i2c_normal_scl_low_min_ns) return ConfigError.InputFreqTooLow;
            if (scl_high_ns < i2c_normal_scl_high_min_ns) return ConfigError.InputFreqTooLow;
        },
        100_001...400_000 => {
            const i2c_fm_scl_low_min_ns = 1300;
            const i2c_fm_scl_high_min_ns = 600;
            if (scl_low_ns < i2c_fm_scl_low_min_ns) return ConfigError.InputFreqTooLow;
            if (scl_high_ns < i2c_fm_scl_high_min_ns) return ConfigError.InputFreqTooLow;
        },
        400_001...1_000_000 => {
            const i2c_fmplus_scl_low_min_ns = 500;
            const i2c_fmplus_scl_high_min_ns = 260;
            if (scl_low_ns < i2c_fmplus_scl_low_min_ns) return ConfigError.InputFreqTooLow;
            if (scl_high_ns < i2c_fmplus_scl_high_min_ns) return ConfigError.InputFreqTooLow;
        },
        else => unreachable, // Already checked baud rate within spec
    }

    // Per RP2040 datasheet: "4.3.14.1. Minimum High and Low Counts in SS, FS, and FM+ Modes.":
    // - IC_FS_SCL_LCNT must be greater than: IC_FS_SPKLEN + 7
    // - Actual low count in clock cycles is: IC_FS_SCL_LCNT + 1
    const scl_lcnt_min_val = spklen + 7;
    const scl_lcnt_internal_additions = 1;
    // - IC_FS_SCL_HCNT must be greater than: IC_FS_SPKLEN + 5
    // - Actual high count in clock cycles is: IC_FS_SCL_HCNT + IC_FS_SPKLEN + 7
    const scl_hcnt_min_val = spklen + 5;
    const scl_hcnt_internal_additions = spklen + 7;
    // Check for violating minimum/maximum values for high/low count registers given counts "with additions"
    if (scl_hcnt_with_additions > std.math.maxInt(u16)) return ConfigError.InputFreqTooHigh;
    if (scl_lcnt_with_additions > std.math.maxInt(u16)) return ConfigError.InputFreqTooHigh;
    if (scl_hcnt_with_additions <= scl_hcnt_min_val + scl_hcnt_internal_additions) return ConfigError.InputFreqTooLow;
    if (scl_lcnt_with_additions <= scl_lcnt_min_val + scl_lcnt_internal_additions) return ConfigError.InputFreqTooLow;

    // Find the actual register settings given these adjustments
    const scl_hcnt = scl_hcnt_with_additions - scl_hcnt_internal_additions;
    const scl_lcnt = scl_lcnt_with_additions - scl_lcnt_internal_additions;

    // Per I2C-bus specification a device in standard or fast mode must
    // internally provide a hold time of at least 300ns for the SDA signal to
    // bridge the undefined region of the falling edge of SCL. A smaller hold
    // time of 120ns is used for fast mode plus.
    const sda_tx_hold_count: u32 = if (baud_rate < 1_000_000)
        // sda_tx_hold_count = freq_in [cycles/s] * 300ns * (1s / 1e9ns)
        // Reduce 300/1e9 to 3/1e7 to avoid numbers that don't fit in uint.
        // Add 1 to avoid division truncation.
        ((freq_in * 3) / 10_000_000) + 1
    else
        // sda_tx_hold_count = freq_in [cycles/s] * 120ns * (1s / 1e9ns)
        // Reduce 120/1e9 to 3/25e6 to avoid numbers that don't fit in uint.
        // Add 1 to avoid division truncation.
        ((freq_in * 3) / 25_000_000) + 1;

    // Per spec, hold count can't exceed lcnt - 2, and must be a u16
    if ((sda_tx_hold_count > scl_lcnt - 2) or (sda_tx_hold_count > std.math.maxInt(u16))) return ConfigError.HoldCountViolation;

    return .{
        .scl_hcnt = @intCast(scl_hcnt),
        .scl_lcnt = @intCast(scl_lcnt),
        .sda_tx_hold_count = @intCast(sda_tx_hold_count),
        .spklen = spklen,
    };
}

test "i2c.translate_baudrate" {
    try std.testing.expectEqualDeep(
        TimingRegisterValues{ .scl_hcnt = 486, .scl_lcnt = 749, .sda_tx_hold_count = 38, .spklen = 7 },
        translate_baudrate(100_000, 125_000_000),
    );
    try std.testing.expectEqualDeep(
        TimingRegisterValues{ .scl_hcnt = 112, .scl_lcnt = 186, .sda_tx_hold_count = 38, .spklen = 7 },
        translate_baudrate(400_000, 125_000_000),
    );
    try std.testing.expectError(ConfigError.UnsupportedBaudRate, translate_baudrate(0, 125_000_000));
    // Taken directly from Table 450 to confirm our calculations match the datasheet's expectations
    try std.testing.expectError(ConfigError.InputFreqTooLow, translate_baudrate(100_000, 2_600_000));
    try std.testing.expectError(ConfigError.InputFreqTooLow, translate_baudrate(400_000, 11_900_000));
    try std.testing.expectError(ConfigError.InputFreqTooLow, translate_baudrate(1_000_000, 31_900_000));
}

pub const instance = struct {
    pub fn num(instance_number: u1) I2C {
        return @fromBackingInt(instance_number);
    }

    pub const I2C0 = num(0);
    pub const I2C1 = num(1);
};

/// An API for interacting with the RP2040's I2C driver.
///
/// Note: Assumes proper GPIO configuration, does NOT configure GPIO pins.
///
/// General Call is supported for write-only transfers.
///
/// Features of the peripheral that are explicitly NOT supported by this API are:
/// - Start Byte and General Call reads
/// - 10 bit address mode
/// - Target mode
/// - Interrupt Driven/Asynchronous writes/reads
/// - DMA based writes/reads
pub const I2C = enum(u1) {
    _,

    pub inline fn get_regs(i2c: I2C) *volatile I2C_Regs {
        if (use_fake_registers) return &test_registers[@backingInt(i2c)];
        return switch (@backingInt(i2c)) {
            0 => I2C0,
            1 => I2C1,
        };
    }

    inline fn disable(i2c: I2C) void {
        i2c.get_regs().IC_ENABLE.write(.{
            .ENABLE = .DISABLED,
            .ABORT = .DISABLE,
            .TX_CMD_BLOCK = .NOT_BLOCKED,
        });
    }

    inline fn enable(i2c: I2C) void {
        i2c.get_regs().IC_ENABLE.write(.{
            .ENABLE = .ENABLED,
            .ABORT = .DISABLE,
            .TX_CMD_BLOCK = .NOT_BLOCKED,
        });
    }

    /// Initializes the I2C HW block per the Config provided
    /// Per the API limitations discussed above, the following settings are fixed and not configurable:
    /// - Controller Mode only
    /// - Fast Mode only (full backwards compatibility in the I2C spec means this is suitable even for standard mode baud rates, IE 100kHz)
    /// - TX_EMPTY_CTRL is always enabled for easy detection of TX finished
    /// - TX and RX FIFO detection thresholds set to 1, this makes polling for TX finished/RX ready much simpler
    /// - DREQ signalling is always enabled, harmless if DMA isn't configured to listen for this
    pub fn apply(i2c: I2C, comptime config: Config) void {
        i2c.disable();
        const regs = i2c.get_regs();
        regs.IC_CON.write(.{
            .MASTER_MODE = .ENABLED,
            .SPEED = .FAST,
            .IC_RESTART_EN = if (config.repeated_start) .ENABLED else .DISABLED,
            .IC_SLAVE_DISABLE = .SLAVE_DISABLED,
            .TX_EMPTY_CTRL = .ENABLED,
            .IC_10BITADDR_SLAVE = @fromBackingInt(0),
            .IC_10BITADDR_MASTER = @fromBackingInt(0),
            .STOP_DET_IFADDRESSED = @fromBackingInt(0),
            .RX_FIFO_FULL_HLD_CTRL = @fromBackingInt(0),
            .STOP_DET_IF_MASTER_ACTIVE = 0,
        });

        // TX and RX FIFO thresholds
        regs.IC_RX_TL.write(.{ .RX_TL = 0 });
        regs.IC_TX_TL.write(.{ .TX_TL = 0 });

        // DREQ signal control
        regs.IC_DMA_CR.write(.{
            .RDMAE = .ENABLED,
            .TDMAE = .ENABLED,
        });

        const peripheral_block_freq = (comptime config.clock_config.get_frequency(.clk_sys)) orelse @compileError("clk_sys must be set for I²C");

        const timings = comptime translate_baudrate(config.baud_rate, peripheral_block_freq) catch @compileError("baud_rate is not possible with the provided clock_config");

        // set_baudrate() enables I2C block before returning
        i2c.set_computed_baudrate(timings);
    }

    /// Disables I2C, returns peripheral registers to reset state.
    pub fn reset(i2c: I2C) void {
        i2c.disable();
    }

    /// Configures I2C to run at a specified baud rate given a peripheral clock frequency.
    ///
    /// Validates configuration to ensure it's both within I2C spec, and the peripheral
    /// block's configuration capabilities. Note that this does NOT take into account
    /// pin rise/fall time as that is board specific, so actual baud rates may be
    /// slightly lower than specified.
    pub fn set_baudrate(i2c: I2C, baud_rate: u32, freq_in: u32) ConfigError!void {
        const timings = try translate_baudrate(baud_rate, freq_in);
        i2c.set_computed_baudrate(timings);
    }

    /// Configures I2C to run at a specified baud rate given a peripheral clock frequency.
    ///
    /// Validates configuration to ensure it's both within I2C spec, and the peripheral
    /// block's configuration capabilities. Note that this does NOT take into account
    /// pin rise/fall time as that is board specific, so actual baud rates may be
    /// slightly lower than specified.
    pub fn set_computed_baudrate(i2c: I2C, timings: TimingRegisterValues) void {
        i2c.disable();
        const regs = i2c.get_regs();
        regs.IC_FS_SCL_HCNT.write(.{ .IC_FS_SCL_HCNT = timings.scl_hcnt });
        regs.IC_FS_SCL_LCNT.write(.{ .IC_FS_SCL_LCNT = timings.scl_lcnt });
        regs.IC_FS_SPKLEN.write(.{ .IC_FS_SPKLEN = timings.spklen });
        regs.IC_SDA_HOLD.modify(.{ .IC_SDA_TX_HOLD = timings.sda_tx_hold_count });
        i2c.enable();
    }

    pub inline fn tx_fifo_available_spaces(i2c: I2C) u5 {
        const IC_TX_BUFFER_DEPTH = 16;
        return IC_TX_BUFFER_DEPTH - i2c.get_regs().IC_TXFLR.read().TXFLR;
    }

    pub inline fn rx_fifo_bytes_ready(i2c: I2C) u5 {
        return i2c.get_regs().IC_RXFLR.read().RXFLR;
    }

    // TODO: Could move the check into read/write and remove this struct
    pub const AllowReserved = enum { allow_general, allow_reserved, dont_allow_reserved };
    fn set_address(i2c: I2C, addr: Address, allow_reserved: AllowReserved) Error!void {
        if (allow_reserved == .dont_allow_reserved)
            addr.check_reserved() catch return Error.IllegalAddress
        else if (allow_reserved == .allow_general)
            addr.check_reserved() catch |err| if (err != AddressError.GeneralCall)
                return Error.IllegalAddress;

        const general_call = addr == Address.general_call;
        // RP2040 datasheet 4.3.17 and RP2350 IC_TAR: General Call uses special
        // mode and ignores the target address. Keep the nonreserved reset value.
        i2c.disable();
        i2c.get_regs().IC_TAR.write(.{
            .IC_TAR = if (general_call) 0x55 else @backingInt(addr),
            .GC_OR_START = .GENERAL_CALL,
            .SPECIAL = if (general_call) .ENABLED else .DISABLED,
        });
        i2c.enable();
    }

    fn check_and_clear_abort(i2c: I2C) Error!void {
        const regs = i2c.get_regs();
        const abort_reason = regs.IC_TX_ABRT_SOURCE.read();
        if (@as(u32, @bitCast(abort_reason)) != 0) {
            i2c.clear_abort();

            // RP2040 datasheet 4.3.17 and RP2350 IC_TX_ABRT_SOURCE.
            if (abort_reason.ABRT_7B_ADDR_NOACK == .ACTIVE or
                abort_reason.ABRT_GCALL_NOACK == .ABRT_GCALL_NOACK_GENERATED)
            {
                // Address byte wasn't acknowledged by any targets on the bus
                return Error.DeviceNotPresent;
            } else if (abort_reason.ABRT_TXDATA_NOACK == .ABRT_TXDATA_NOACK_GENERATED) {
                // Address byte was acknowledged, but a data byte wasn't
                return Error.NoAcknowledge;
            } else if (abort_reason.TX_FLUSH_CNT > 0) {
                // A previous abort caused the TX FIFO to be flushed
                //
                return Error.TxFifoFlushed;
            } else {
                std.log.err("Unknown abort reason, IC_TX_ABRT_SOURCE=0x{X}", .{@as(u32, @bitCast(abort_reason))});
                return Error.UnknownAbort;
            }
        }
    }

    fn clear_abort(i2c: I2C) void {
        const regs = i2c.get_regs();
        // IC_CLR_TX_ABRT clears both the interrupt and its source on read.
        _ = regs.IC_CLR_TX_ABRT.read();
        if (use_fake_registers) {
            regs.IC_TX_ABRT_SOURCE.write_raw(0);
            regs.IC_RAW_INTR_STAT.modify_one("TX_ABRT", .INACTIVE);
        }
    }

    fn finish_transfer(i2c: I2C, deadline: mdf.time.Deadline, open: *bool) Error!void {
        try wait_for_stop(i2c, deadline, transfer_now);
        open.* = false;
    }

    // Separate software budget for each recovery wait, including reset.
    const recovery_budget: mdf.time.Duration = .from_ms(1);

    // RP2040 datasheet §4.3.10.4 and RP2350 datasheet §12.2.10.4.
    // ABORT issues STOP and flushes the TX FIFO after the current command.
    // IC_ENABLE.ABORT clears itself on completion even without an IRQ handler.
    fn abort_transfer(i2c: I2C) bool {
        const regs = i2c.get_regs();
        regs.IC_ENABLE.write(.{
            .ENABLE = .ENABLED,
            .ABORT = .ENABLED,
            .TX_CMD_BLOCK = .NOT_BLOCKED,
        });
        if (i2c.wait_for_recovery(abort_complete)) return true;
        return i2c.reset_after_abort_timeout();
    }

    fn abort_complete(i2c: I2C) bool {
        if (use_fake_registers) i2c.poll_test_abort();
        const regs = i2c.get_regs();
        const aborting = regs.IC_ENABLE.read().ABORT == .ENABLED;
        const status = regs.IC_STATUS.read();
        if (use_fake_registers and i2c.test_state().abort_polls == 1)
            test_clock_us += i2c.test_state().abort_observation_delay_us;
        return !aborting and status.MST_ACTIVITY == .IDLE and status.TFE == .EMPTY;
    }

    fn wait_for_recovery(i2c: I2C, comptime complete: fn (I2C) bool) bool {
        const deadline = mdf.time.Deadline.init_relative(transfer_now(), recovery_budget);
        while (true) {
            if (complete(i2c)) return true;
            // Recovery may finish late, including between the status and clock reads.
            if (deadline.is_reached_by(transfer_now())) return complete(i2c);
            hw.tight_loop_contents();
        }
    }

    fn reset_mask(i2c: I2C) resets.Mask {
        return if (@backingInt(i2c) == 0) .only(.i2c0) else .only(.i2c1);
    }

    fn reset_after_abort_timeout(i2c: I2C) bool {
        const regs = i2c.get_regs();
        // RP2040 datasheet §4.3.17 and RP2350 datasheet §12.2.17 list
        // the I2C registers. Preserve configuration from the HAL and get_regs()
        // callers. Recovery discards FIFO contents and status, and enable()
        // starts the controller with ABORT clear and TX_CMD_BLOCK unblocked.
        const config_registers = .{
            "IC_CON",         "IC_TAR",              "IC_SAR",
            "IC_SS_SCL_HCNT", "IC_SS_SCL_LCNT",      "IC_FS_SCL_HCNT",
            "IC_FS_SCL_LCNT", "IC_INTR_MASK",        "IC_RX_TL",
            "IC_TX_TL",       "IC_SDA_HOLD",         "IC_SLV_DATA_NACK_ONLY",
            "IC_DMA_CR",      "IC_DMA_TDLR",         "IC_DMA_RDLR",
            "IC_SDA_SETUP",   "IC_ACK_GENERAL_CALL", "IC_FS_SPKLEN",
        };
        var config: [config_registers.len]u32 = undefined;
        inline for (config_registers, &config) |name, *value| value.* = @bitCast(@field(regs, name).read());

        // IC_ENABLE cannot finish disabling a controller held on a command
        // without STOP (RP2040 §4.3.10.3). Reset only this peripheral and wait
        // for RESET_DONE before accessing its registers again.
        if (use_fake_registers) {
            i2c.test_state().resets += 1;
            regs.* = std.mem.zeroes(I2C_Regs);
            // Nonzero reset values exercised by the recovery tests.
            regs.IC_INTR_MASK.write_raw(0x8ff);
            regs.IC_ACK_GENERAL_CALL.write_raw(1);
        } else {
            const mask = i2c.reset_mask();
            resets.reset_block(mask);
            resets.unreset_block(mask);
        }
        if (!i2c.wait_for_recovery(reset_complete)) {
            if (!use_fake_registers) resets.reset_block(i2c.reset_mask());
            return false;
        }
        inline for (config_registers, config) |name, value| @field(regs, name).write_raw(value);
        i2c.enable();
        return true;
    }

    fn reset_complete(i2c: I2C) bool {
        if (!use_fake_registers) return resets.reset_done(i2c.reset_mask());
        const state = i2c.test_state();
        state.reset_polls += 1;
        if (state.reset_polls != 1 or state.reset_observation_delay_us == 0) return true;
        // Model RESET_DONE becoming set after the first sample, during a delay.
        test_clock_us += state.reset_observation_delay_us;
        return false;
    }

    pub fn tx(i2c: I2C) dma.DMA_WriteTarget {
        return .{
            .dreq = if (@backingInt(i2c) == 0) .i2c0_tx else .i2c1_tx,
            .addr = @intFromPtr(&i2c.get_regs().IC_DATA_CMD),
        };
    }

    pub fn rx(i2c: I2C) dma.DMA_ReadTarget {
        return .{
            .dreq = if (@backingInt(i2c) == 0) .i2c0_rx else .i2c1_rx,
            .addr = @intFromPtr(&i2c.get_regs().IC_DATA_CMD),
        };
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
        return i2c.transfer(addr, chunks, &.{}, timeout, .allow_general);
    }

    /// Attempts to read number of bytes in provided slice from target device and blocks until one of the following occurs:
    /// - Bytes have been read successfully
    /// - An error occurs and the transaction is aborted
    /// - The transaction times out (a null for timeout blocks indefinitely)
    ///
    pub fn read_blocking(i2c: I2C, addr: Address, dst: []u8, timeout: ?mdf.time.Duration) Error!void {
        return i2c.readv_blocking(addr, &.{dst}, timeout);
    }

    /// Attempts to read number of bytes in provided slice from target device and blocks until one of the following occurs:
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
        return i2c.transfer(addr, &.{}, chunks, timeout, .dont_allow_reserved);
    }

    /// Attempts to write number of bytes provided to target device and then immediately read bytes following a repeated
    /// start command (or STOP followed by START if repeated start is disabled). Blocks until one of the following occurs:
    /// - Bytes have been transmitted and read successfully
    /// - An error occurs and the transaction is aborted
    /// - The transaction times out (a null for timeout blocks indefinitely)
    ///
    /// This is useful for the common scenario of writing an address to a target device, and then immediately reading bytes from that address
    pub fn write_then_read_blocking(i2c: I2C, addr: Address, src: []const u8, dst: []u8, timeout: ?mdf.time.Duration) Error!void {
        return i2c.writev_then_readv_blocking(addr, &.{src}, &.{dst}, timeout);
    }

    /// Attempts to write number of bytes provided to target device and then immediately read bytes
    /// following a repeated start command (or STOP followed by START if repeated start is disabled). Blocks
    /// until one of the following occurs:
    /// - Bytes have been transmitted and read successfully
    /// - An error occurs and the transaction is aborted
    /// - The transaction times out (a null for timeout blocks indefinitely)
    ///
    /// With one empty vector, performs only the other phase. With two empty vectors,
    /// returns NoData for a valid address or IllegalAddress for a reserved address.
    ///
    /// NOTE: This function is a vectored `writev_blocking` and `readv_blocking` and takes an array
    ///       of arrays. This pattern allows one to create better zero-copy send routines as message
    ///       prefixes and suffixes won't need to be concatenated/inserted to the original buffer,
    ///       but can be managed in a separate memory.
    ///
    pub fn writev_then_readv_blocking(i2c: I2C, addr: Address, write_chunks: []const []const u8, read_chunks: []const []u8, timeout: ?mdf.time.Duration) Error!void {
        return i2c.transfer(addr, write_chunks, read_chunks, timeout, .dont_allow_reserved);
    }

    fn transfer(
        i2c: I2C,
        addr: Address,
        write_chunks: []const []const u8,
        read_chunks: []const []u8,
        timeout: ?mdf.time.Duration,
        empty_address_policy: AllowReserved,
    ) Error!void {
        if (!use_fake_registers and !resets.reset_done(i2c.reset_mask())) return error.Timeout;
        const write_vec = microzig.utilities.SliceVector([]const u8).init(write_chunks);
        const read_vec = microzig.utilities.SliceVector([]u8).init(read_chunks);
        const regs = i2c.get_regs();
        var open = false;
        errdefer {
            if (!open or i2c.abort_transfer()) {
                i2c.clear_abort();
                _ = regs.IC_CLR_STOP_DET.read();
            }
        }
        const framing = TransferFraming.init(
            write_vec.slices.len != 0,
            read_vec.slices.len != 0,
            regs.IC_CON.read().IC_RESTART_EN == .ENABLED,
        );
        try i2c.set_address(addr, switch (framing) {
            .write => .allow_general,
            .empty => empty_address_policy,
            else => .dont_allow_reserved,
        });
        if (framing == .empty) return error.NoData;

        const deadline = mdf.time.Deadline.init_relative(transfer_now(), timeout);
        i2c.clear_abort();
        _ = regs.IC_CLR_STOP_DET.read();

        try i2c.write_commands(write_vec, framing.stop_after_write(), deadline, &open);
        if (framing == .stop_start) {
            // Consume the write STOP before issuing the read commands.
            try i2c.finish_transfer(deadline, &open);
        }
        try i2c.read_commands(read_vec, framing == .repeated_start, deadline, &open);
        return i2c.finish_transfer(deadline, &open);
    }

    fn write_commands(
        i2c: I2C,
        write_vec: microzig.utilities.SliceVector([]const u8),
        stop: bool,
        deadline: mdf.time.Deadline,
        open: *bool,
    ) Error!void {
        const regs = i2c.get_regs();
        var write_iter = write_vec.iterator();
        while (write_iter.next_element()) |element| {
            try i2c.wait_for_tx_space(deadline);
            try deadline.check(transfer_now());
            i2c.queue_command(.{
                .RESTART = @fromBackingInt(0),
                .STOP = @fromBackingInt(@intFromBool(element.last and stop)),
                .CMD = .WRITE,
                .DAT = element.value,
                .FIRST_DATA_BYTE = .INACTIVE,
            });
            open.* = true;
        }

        if (stop) {
            // TX_EMPTY_CTRL keeps TX_EMPTY low until the last command is transmitted.
            while (true) {
                const tx_empty = regs.IC_RAW_INTR_STAT.read().TX_EMPTY == .ACTIVE;
                try deadline.check(transfer_now());
                try i2c.check_and_clear_abort();
                if (tx_empty) break;
                hw.tight_loop_contents();
            }
        }
    }

    fn wait_for_tx_space(i2c: I2C, deadline: mdf.time.Deadline) Error!void {
        while (true) {
            const has_space = i2c.tx_fifo_available_spaces() != 0;
            try deadline.check(transfer_now());
            // An abort flushes the FIFO and ignores writes until the abort is cleared.
            try i2c.check_and_clear_abort();
            if (has_space) return;
            hw.tight_loop_contents();
        }
    }

    fn read_commands(
        i2c: I2C,
        read_vec: microzig.utilities.SliceVector([]u8),
        restart: bool,
        deadline: mdf.time.Deadline,
        open: *bool,
    ) Error!void {
        const regs = i2c.get_regs();
        var read_iter = read_vec.iterator();
        while (read_iter.next_element_ptr()) |element| {
            try i2c.wait_for_tx_space(deadline);
            try deadline.check(transfer_now());
            i2c.queue_command(.{
                .RESTART = @fromBackingInt(@intFromBool(element.first and restart)),
                .STOP = @fromBackingInt(@intFromBool(element.last)),
                .CMD = .READ,
                .DAT = 0,
                .FIRST_DATA_BYTE = .INACTIVE,
            });
            open.* = true;

            while (true) {
                const has_data = i2c.rx_fifo_bytes_ready() != 0;
                try deadline.check(transfer_now());
                try i2c.check_and_clear_abort();
                if (has_data) break;
                hw.tight_loop_contents();
            }

            element.value_ptr.* = regs.IC_DATA_CMD.read().DAT;
        }
    }

    inline fn queue_command(i2c: I2C, command: DataCommand) void {
        const regs = i2c.get_regs();
        regs.IC_DATA_CMD.write(command);
        if (use_fake_registers) {
            const state = i2c.test_state();
            if (state.abort_on_command) |source| {
                state.abort_on_command = null;
                regs.IC_TX_ABRT_SOURCE.write(source);
                regs.IC_RAW_INTR_STAT.modify_one("TX_ABRT", .ACTIVE);
            }
        }
    }

    fn test_state(i2c: I2C) *TestTransfer {
        return &test_transfers[@backingInt(i2c)];
    }

    fn poll_test_abort(i2c: I2C) void {
        const regs = i2c.get_regs();
        if (regs.IC_ENABLE.read().ABORT != .ENABLED) return;
        const state = i2c.test_state();
        state.abort_polls += 1;
        if (state.abort_stalls or state.abort_polls < state.abort_at) return;
        regs.IC_ENABLE.modify_one("ABORT", .DISABLE);
        regs.IC_STATUS.modify(.{ .MST_ACTIVITY = .IDLE, .TFE = .EMPTY });
        regs.IC_TXFLR.modify_one("TXFLR", 0);
        regs.IC_RXFLR.modify_one("RXFLR", 0);
        regs.IC_RAW_INTR_STAT.modify_one("TX_ABRT", .ACTIVE);
        regs.IC_TX_ABRT_SOURCE.modify_one("ABRT_USER_ABRT", .ABRT_USER_ABRT_GENERATED);
    }
};

inline fn transfer_now() mdf.time.Absolute {
    if (!use_fake_registers) return time.get_time_since_boot();
    defer test_clock_us += 1;
    return .from_us(test_clock_us);
}

var test_clock_us: u64 = 0;
var test_registers: [2]I2C_Regs = undefined;
var test_transfers: [2]TestTransfer = @splat(.{});

const TestTransfer = struct {
    abort_on_command: ?AbortSource = null,
    abort_at: usize = 1,
    abort_polls: usize = 0,
    abort_observation_delay_us: u64 = 0,
    abort_stalls: bool = false,
    resets: usize = 0,
    reset_polls: usize = 0,
    reset_observation_delay_us: u64 = 0,
};

// RP2040 and RP2350 datasheets, I2C IC_DATA_CMD STOP and RESTART fields.
const TransferFraming = enum {
    empty,
    write,
    read,
    repeated_start,
    stop_start,

    fn init(has_write: bool, has_read: bool, repeated_start: bool) TransferFraming {
        if (!has_write) return if (has_read) .read else .empty;
        if (!has_read) return .write;
        return if (repeated_start) .repeated_start else .stop_start;
    }

    fn stop_after_write(framing: TransferFraming) bool {
        return framing == .write or framing == .stop_start;
    }
};

// RP2040 and RP2350 datasheets, IC_RAW_INTR_STAT.STOP_DET and IC_STATUS.MST_ACTIVITY/TFE.
fn wait_for_stop(i2c: anytype, deadline: anytype, comptime now: anytype) Error!void {
    const regs = i2c.get_regs();
    while (true) {
        const stopped = regs.IC_RAW_INTR_STAT.read().STOP_DET == .ACTIVE;
        const status = regs.IC_STATUS.read();
        // Both observations must be made before the deadline. There is no STOP timestamp.
        if (deadline.is_reached_by(now())) return error.Timeout;
        // An abort can end the local transfer without a STOP on the bus.
        try i2c.check_and_clear_abort();
        // STOP_DET can record another controller's STOP. After local data progress,
        // the local FSM must also be idle with no commands queued.
        if (stopped and status.MST_ACTIVITY == .IDLE and status.TFE == .EMPTY)
            break;
        hw.tight_loop_contents();
    }
    _ = regs.IC_CLR_STOP_DET.read();
}

test "I2C combined transfer with an empty read queues STOP on the final write" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = std.mem.zeroes(I2C_Regs);
    regs.IC_CON.modify_one("IC_RESTART_EN", .ENABLED);
    regs.IC_STATUS.modify_one("TFE", .EMPTY);
    // RAM-backed registers expose the completed status sample and retain the last command.
    regs.IC_RAW_INTR_STAT.modify(.{ .TX_EMPTY = .ACTIVE, .STOP_DET = .ACTIVE });

    try i2c.writev_then_readv_blocking(@fromBackingInt(0x42), &.{ &.{0x12}, &.{0x34} }, &.{&.{}}, .from_us(20));
    const command = regs.IC_DATA_CMD.read();
    try std.testing.expectEqual(.WRITE, command.CMD);
    try std.testing.expectEqual(@as(u8, 0x34), command.DAT);
    try std.testing.expectEqual(@as(u1, 1), @backingInt(command.STOP));
}

test "I2C combined transfer returns Timeout when the write drains without STOP" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = std.mem.zeroes(I2C_Regs);
    regs.IC_STATUS.modify_one("TFE", .EMPTY);
    regs.IC_RAW_INTR_STAT.modify_one("TX_EMPTY", .ACTIVE);

    try std.testing.expectError(error.Timeout, i2c.writev_then_readv_blocking(@fromBackingInt(0x42), &.{&.{0x34}}, &.{}, .from_us(20)));
}

test "I2C combined transfer permits General Call only for a standalone write" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = std.mem.zeroes(I2C_Regs);
    regs.IC_STATUS.modify_one("TFE", .EMPTY);
    regs.IC_RAW_INTR_STAT.modify(.{ .TX_EMPTY = .ACTIVE, .STOP_DET = .ACTIVE });

    try i2c.write_blocking(.general_call, &.{0x12}, .from_us(20));
    const general_call_target = regs.IC_TAR.read();
    try std.testing.expectEqual(.ENABLED, general_call_target.SPECIAL);
    try std.testing.expectEqual(.GENERAL_CALL, general_call_target.GC_OR_START);
    try std.testing.expectEqual(@as(u10, 0x55), general_call_target.IC_TAR);

    try i2c.write_blocking(@fromBackingInt(0x42), &.{0x12}, .from_us(20));
    try std.testing.expectEqual(.DISABLED, regs.IC_TAR.read().SPECIAL);
    try std.testing.expectEqual(@as(u10, 0x42), regs.IC_TAR.read().IC_TAR);

    try i2c.write_then_read_blocking(.general_call, &.{0x12}, &.{}, .from_us(20));
    try std.testing.expectEqual(general_call_target, regs.IC_TAR.read());
    try i2c.write_blocking(@fromBackingInt(0x42), &.{0x12}, .from_us(20));
    try i2c.writev_then_readv_blocking(.general_call, &.{&.{0x34}}, &.{ &.{}, &.{} }, .from_us(20));
    try std.testing.expectEqual(general_call_target, regs.IC_TAR.read());
    const command = regs.IC_DATA_CMD.read();
    try std.testing.expectEqual(.WRITE, command.CMD);
    try std.testing.expectEqual(@as(u8, 0x34), command.DAT);
    try std.testing.expectEqual(@as(u1, 1), @backingInt(command.STOP));

    var byte: [1]u8 = .{0};
    try std.testing.expectError(error.IllegalAddress, i2c.write_then_read_blocking(.general_call, &.{}, &byte, .from_us(20)));
    try std.testing.expectError(error.IllegalAddress, i2c.write_then_read_blocking(.general_call, &.{0x56}, &byte, .from_us(20)));
    try std.testing.expectEqual(command, regs.IC_DATA_CMD.read());
}

test "I2C General Call address NACK takes precedence over a flushed TX FIFO" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = std.mem.zeroes(I2C_Regs);
    regs.IC_STATUS.modify_one("TFE", .EMPTY);
    regs.IC_RAW_INTR_STAT.modify(.{ .TX_EMPTY = .ACTIVE, .STOP_DET = .ACTIVE });
    var general_call_nack = regs.IC_TX_ABRT_SOURCE.read();
    general_call_nack.ABRT_GCALL_NOACK = .ABRT_GCALL_NOACK_GENERATED;
    general_call_nack.TX_FLUSH_CNT = 1;
    i2c.test_state().* = .{};
    i2c.test_state().abort_on_command = general_call_nack;
    try std.testing.expectError(error.DeviceNotPresent, i2c.write_blocking(.general_call, &.{0x12}, .from_us(20)));
    i2c.test_state().abort_on_command = general_call_nack;
    try std.testing.expectError(error.DeviceNotPresent, i2c.writev_blocking(.general_call, &.{&.{0x12}}, .from_us(20)));
    i2c.test_state().abort_on_command = general_call_nack;
    try std.testing.expectError(error.DeviceNotPresent, i2c.write_then_read_blocking(.general_call, &.{0x12}, &.{}, .from_us(20)));
    i2c.test_state().abort_on_command = general_call_nack;
    try std.testing.expectError(error.DeviceNotPresent, i2c.writev_then_readv_blocking(.general_call, &.{&.{0x12}}, &.{}, .from_us(20)));
}

test "I2C combined transfer leaves the write STOP queued as its last command when the deadline expires" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = std.mem.zeroes(I2C_Regs);
    regs.IC_CON.modify_one("IC_RESTART_EN", .DISABLED);
    regs.IC_STATUS.modify_one("TFE", .EMPTY);
    regs.IC_RAW_INTR_STAT.modify(.{ .TX_EMPTY = .ACTIVE, .STOP_DET = .ACTIVE });
    i2c.test_state().* = .{};

    var byte: [1]u8 = .{0};
    // The fifth tick is the first poll for TX space in the read phase.
    try std.testing.expectError(error.Timeout, i2c.writev_then_readv_blocking(@fromBackingInt(0x42), &.{&.{0x34}}, &.{&byte}, .from_us(5)));
    const command = regs.IC_DATA_CMD.read();
    try std.testing.expectEqual(.WRITE, command.CMD);
    try std.testing.expectEqual(@as(u8, 0x34), command.DAT);
    try std.testing.expectEqual(@as(u1, 1), @backingInt(command.STOP));
    try std.testing.expectEqual(@as(usize, 0), i2c.test_state().abort_polls);
}

test "I2C ready FIFO space cannot submit commands at expiry" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = std.mem.zeroes(I2C_Regs);
    const before = regs.IC_DATA_CMD.read();
    const addr: Address = @fromBackingInt(0x42);
    var byte: [1]u8 = .{0xff};
    try std.testing.expectError(error.Timeout, i2c.write_blocking(addr, &.{0x12}, .from_us(1)));
    try std.testing.expectError(error.Timeout, i2c.read_blocking(addr, &byte, .from_us(2)));
    try std.testing.expectEqual(before, regs.IC_DATA_CMD.read());
    try std.testing.expectEqual(@as(u8, 0xff), byte[0]);
}

test "I2C ready TX and RX events cannot complete their waits at expiry" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = std.mem.zeroes(I2C_Regs);
    regs.IC_RAW_INTR_STAT.modify_one("TX_EMPTY", .ACTIVE);
    regs.IC_RXFLR.modify_one("RXFLR", 1);
    i2c.test_state().* = .{};
    const addr: Address = @fromBackingInt(0x42);
    var byte: [1]u8 = .{0xff};
    // Both paths sample their first data-phase event at tick three.
    const start = test_clock_us;
    try std.testing.expectError(error.Timeout, i2c.write_blocking(addr, &.{0x12}, .from_us(3)));
    // The only additional clock sample initializes abort recovery.
    try std.testing.expectEqual(start + 5, test_clock_us);
    regs.IC_RXFLR.modify_one("RXFLR", 1);
    try std.testing.expectError(error.Timeout, i2c.read_blocking(addr, &byte, .from_us(3)));
    try std.testing.expectEqual(@as(u8, 0xff), byte[0]);
}

test "I2C timeout aborts an open write before STOP or repeated START is queued" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    const state = i2c.test_state();
    const addr: Address = @fromBackingInt(0x42);
    for ([_]bool{ false, true }) |combined| {
        regs.* = std.mem.zeroes(I2C_Regs);
        regs.IC_STATUS.modify(.{ .MST_ACTIVITY = .ACTIVE, .TFE = .EMPTY });
        state.* = .{ .abort_at = 3 };
        if (combined) {
            regs.IC_CON.modify_one("IC_RESTART_EN", .ENABLED);
            var byte: [1]u8 = .{0xff};
            try std.testing.expectError(error.Timeout, i2c.write_then_read_blocking(addr, &.{0x12}, &byte, .from_us(3)));
            try std.testing.expectEqual(@as(u8, 0xff), byte[0]);
        } else {
            try std.testing.expectError(error.Timeout, i2c.write_blocking(addr, &.{ 0x12, 0x34 }, .from_us(3)));
        }
        const command = regs.IC_DATA_CMD.read();
        try std.testing.expectEqual(.WRITE, command.CMD);
        try std.testing.expectEqual(@as(u8, 0x12), command.DAT);
        try std.testing.expectEqual(@as(u1, 0), @backingInt(command.STOP));
        try std.testing.expectEqual(@as(usize, 3), state.abort_polls);
        try std.testing.expectEqual(.IDLE, regs.IC_STATUS.read().MST_ACTIVITY);
        try std.testing.expectEqual(.INACTIVE, regs.IC_RAW_INTR_STAT.read().TX_ABRT);
    }
}

test "I2C timeout acknowledges a pending NACK before the next address" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = std.mem.zeroes(I2C_Regs);
    regs.IC_STATUS.modify_one("MST_ACTIVITY", .ACTIVE);
    var nack = regs.IC_TX_ABRT_SOURCE.read();
    nack.ABRT_7B_ADDR_NOACK = .ACTIVE;
    i2c.test_state().* = .{ .abort_on_command = nack };
    var dest: [1]u8 = .{0xff};
    try std.testing.expectError(error.Timeout, i2c.read_blocking(@fromBackingInt(0x42), &dest, .from_us(3)));
    try std.testing.expectEqual(@as(u8, 0xff), dest[0]);
    try std.testing.expectEqual(.INACTIVE, regs.IC_RAW_INTR_STAT.read().TX_ABRT);
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(regs.IC_TX_ABRT_SOURCE.read())));

    regs.IC_RAW_INTR_STAT.modify(.{ .TX_EMPTY = .ACTIVE, .STOP_DET = .ACTIVE });
    try i2c.write_blocking(@fromBackingInt(0x43), &.{0x56}, .from_us(20));
    try std.testing.expectEqual(@as(u10, 0x43), regs.IC_TAR.read().IC_TAR);
    try std.testing.expectEqual(@as(u8, 0x56), regs.IC_DATA_CMD.read().DAT);
}

test "I2C reset observed past the recovery deadline permits a retry" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = std.mem.zeroes(I2C_Regs);
    regs.IC_STATUS.modify_one("MST_ACTIVITY", .ACTIVE);
    regs.IC_CON.modify_one("IC_RESTART_EN", .ENABLED);
    regs.IC_FS_SCL_LCNT.modify_one("IC_FS_SCL_LCNT", 123);
    const state = i2c.test_state();
    state.* = .{ .abort_stalls = true, .reset_observation_delay_us = I2C.recovery_budget.to_us() + 1 };
    defer state.* = .{};

    try std.testing.expectError(error.Timeout, i2c.write_blocking(@fromBackingInt(0x42), &.{0x12}, .from_us(3)));
    try std.testing.expectEqual(@as(usize, 1), state.resets);
    try std.testing.expectEqual(@as(usize, 2), state.reset_polls);
    try std.testing.expectEqual(.DISABLE, regs.IC_ENABLE.read().ABORT);
    try std.testing.expectEqual(.IDLE, regs.IC_STATUS.read().MST_ACTIVITY);
    try std.testing.expectEqual(.ENABLED, regs.IC_CON.read().IC_RESTART_EN);
    try std.testing.expectEqual(@as(u16, 123), regs.IC_FS_SCL_LCNT.read().IC_FS_SCL_LCNT);

    regs.IC_STATUS.modify_one("TFE", .EMPTY);
    regs.IC_RAW_INTR_STAT.modify(.{ .TX_EMPTY = .ACTIVE, .STOP_DET = .ACTIVE });
    try i2c.write_blocking(@fromBackingInt(0x43), &.{0x56}, .from_us(20));
    try std.testing.expectEqual(@as(u8, 0x56), regs.IC_DATA_CMD.read().DAT);
}

test "I2C abort completed by the final recovery sample preserves interrupt configuration" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = std.mem.zeroes(I2C_Regs);
    regs.IC_STATUS.modify_one("MST_ACTIVITY", .ACTIVE);
    regs.IC_INTR_MASK.modify_one("M_STOP_DET", .DISABLED);
    const state = i2c.test_state();
    state.* = .{ .abort_at = 2, .abort_observation_delay_us = I2C.recovery_budget.to_us() + 1 };
    defer state.* = .{};

    try std.testing.expectError(error.Timeout, i2c.write_blocking(@fromBackingInt(0x42), &.{0x12}, .from_us(3)));
    try std.testing.expectEqual(@as(usize, 2), state.abort_polls);
    try std.testing.expectEqual(@as(usize, 0), state.resets);
    try std.testing.expectEqual(.IDLE, regs.IC_STATUS.read().MST_ACTIVITY);
    try std.testing.expectEqual(.DISABLED, regs.IC_INTR_MASK.read().M_STOP_DET);
}

test "I2C abort timeout restores caller register settings after reset" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = std.mem.zeroes(I2C_Regs);
    regs.IC_STATUS.modify_one("MST_ACTIVITY", .ACTIVE);
    const state = i2c.test_state();
    state.* = .{ .abort_stalls = true };
    defer state.* = .{};

    // Unmask STOP_DET only. A reset masks STOP_DET and unmasks other sources.
    const settings = .{
        .IC_INTR_MASK = 1 << 9,
        .IC_DMA_TDLR = 3,
        .IC_DMA_RDLR = 5,
        .IC_SS_SCL_HCNT = 101,
        .IC_SS_SCL_LCNT = 123,
        .IC_SAR = 0x24,
        .IC_SDA_SETUP = 9,
        .IC_SLV_DATA_NACK_ONLY = 1,
        .IC_ACK_GENERAL_CALL = 0,
    };
    const names = @typeInfo(@TypeOf(settings)).@"struct".field_names;
    inline for (names) |name|
        @field(regs, name).write_raw(@field(settings, name));

    try std.testing.expectError(error.Timeout, i2c.write_blocking(@fromBackingInt(0x42), &.{0x12}, .from_us(3)));
    try std.testing.expectEqual(@as(usize, 1), state.resets);
    inline for (names) |name| {
        std.testing.expectEqual(@as(u32, @field(settings, name)), @as(u32, @bitCast(@field(regs, name).read()))) catch |err| {
            std.debug.print("register {s}\n", .{name});
            return err;
        };
    }
    try std.testing.expectEqual(@as(u10, 0x42), regs.IC_TAR.read().IC_TAR);
    try std.testing.expectEqual(.ENABLED, regs.IC_ENABLE.read().ENABLE);
}

test "I2C STOP wait requires a STOP and local completion, or returns an abort" {
    const Fake = struct {
        IC_RAW_INTR_STAT: RawStatus,
        IC_STATUS: LocalStatus,
        IC_CLR_STOP_DET: Clear = .{},
        abort_at: ?usize = null,

        const RawStatus = struct {
            polls: usize = 0,
            stop_at: usize,

            fn read(raw: *@This()) struct { STOP_DET: enum { INACTIVE, ACTIVE } } {
                raw.polls += 1;
                return .{ .STOP_DET = if (raw.polls >= raw.stop_at) .ACTIVE else .INACTIVE };
            }
        };
        const LocalStatus = struct {
            const Sample = struct {
                MST_ACTIVITY: enum { IDLE, ACTIVE },
                TFE: enum { EMPTY, NON_EMPTY },
            };
            polls: *const usize,
            samples: []const Sample,

            fn read(local: @This()) Sample {
                return local.samples[@min(local.polls.* - 1, local.samples.len - 1)];
            }
        };
        const Clear = struct {
            cleared: bool = false,

            fn read(clear: *@This()) void {
                clear.cleared = true;
            }
        };
        const Deadline = struct {
            polls: *const usize,

            fn is_reached_by(deadline: @This(), limit: usize) bool {
                return deadline.polls.* >= limit;
            }
        };

        fn now() usize {
            return 3;
        }

        fn get_regs(fake: *@This()) *@This() {
            return fake;
        }

        fn check_and_clear_abort(fake: *@This()) Error!void {
            if (fake.abort_at == fake.IC_RAW_INTR_STAT.polls) {
                fake.abort_at = null;
                return error.DeviceNotPresent;
            }
        }
    };

    const idle: Fake.LocalStatus.Sample = .{ .MST_ACTIVITY = .IDLE, .TFE = .EMPTY };
    const active: Fake.LocalStatus.Sample = .{ .MST_ACTIVITY = .ACTIVE, .TFE = .EMPTY };
    const queued: Fake.LocalStatus.Sample = .{ .MST_ACTIVITY = .IDLE, .TFE = .NON_EMPTY };
    var regs: Fake = undefined;
    const polls = &regs.IC_RAW_INTR_STAT.polls;
    const deadline = Fake.Deadline{ .polls = polls };

    regs = .{ .IC_RAW_INTR_STAT = .{ .stop_at = 2 }, .IC_STATUS = .{ .polls = polls, .samples = &.{idle} } };
    try wait_for_stop(&regs, deadline, Fake.now);
    try std.testing.expectEqual(@as(usize, 2), polls.*);
    try std.testing.expect(regs.IC_CLR_STOP_DET.cleared);

    // STOP and local completion first observed at the deadline are too late.
    regs = .{ .IC_RAW_INTR_STAT = .{ .stop_at = 3 }, .IC_STATUS = .{ .polls = polls, .samples = &.{idle} } };
    try std.testing.expectError(error.Timeout, wait_for_stop(&regs, deadline, Fake.now));
    try std.testing.expectEqual(@as(usize, 3), polls.*);
    try std.testing.expect(!regs.IC_CLR_STOP_DET.cleared);

    regs = .{ .IC_RAW_INTR_STAT = .{ .stop_at = 4 }, .IC_STATUS = .{ .polls = polls, .samples = &.{idle} } };
    try std.testing.expectError(error.Timeout, wait_for_stop(&regs, deadline, Fake.now));
    try std.testing.expect(!regs.IC_CLR_STOP_DET.cleared);

    // A foreign STOP latches before the local START and stays set throughout the transfer.
    regs = .{
        .IC_RAW_INTR_STAT = .{ .stop_at = 1 },
        .IC_STATUS = .{ .polls = polls, .samples = &.{ queued, idle } },
    };
    try wait_for_stop(&regs, deadline, Fake.now);
    try std.testing.expectEqual(@as(usize, 2), polls.*);
    try std.testing.expect(regs.IC_CLR_STOP_DET.cleared);

    regs = .{ .IC_RAW_INTR_STAT = .{ .stop_at = 1 }, .IC_STATUS = .{ .polls = polls, .samples = &.{active} } };
    try std.testing.expectError(error.Timeout, wait_for_stop(&regs, deadline, Fake.now));
    try std.testing.expect(!regs.IC_CLR_STOP_DET.cleared);

    // A late NACK can arrive while the bus is still busy, with no STOP latched.
    regs = .{
        .IC_RAW_INTR_STAT = .{ .stop_at = 4 },
        .IC_STATUS = .{ .polls = polls, .samples = &.{active} },
        .abort_at = 2,
    };
    try std.testing.expectError(error.DeviceNotPresent, wait_for_stop(&regs, deadline, Fake.now));
    try std.testing.expectEqual(@as(usize, 2), polls.*);
    try std.testing.expectEqual(null, regs.abort_at);
    try std.testing.expect(!regs.IC_CLR_STOP_DET.cleared);
}
