//! CH32V307 native SD host.
//! Initialize the PolledClock after switching to the final HCLK.
const std = @import("std");
const microzig = @import("microzig");
const params = @import("sdio_params.zig");
const hal = microzig.hal;
const clock_driver = @import("clocks.zig");
const sd = microzig.drivers.base.SD_Host;
const dma = @import("dma.zig");

const sdio = microzig.chip.peripherals.SDIO;
const rcc = microzig.chip.peripherals.RCC;
const rcc_gate = @import("rcc_gate.zig");
const channel = dma.Channel.Dma2Ch4; // RM §11.2, DMA2 request mapping.
const Pin = hal.gpio.Pin;

pub const DataPins = params.DataPins;
pub const Route = params.Route;

pub fn ethmac_enabled() bool {
    return rcc.AHBPCENR.read().ETHMACEN != 0;
}

fn pin_pair(route: Route) [2]Pin {
    return switch (route) {
        .pc8_pc9 => .{ Pin.init(2, 8), Pin.init(2, 9) },
        .pb14_pb15 => .{ Pin.init(1, 14), Pin.init(1, 15) },
    };
}

fn bus_pins(route: Route) [6]Pin {
    // RM Table 28-1 and Table 10-44.
    return pin_pair(route) ++ .{ Pin.init(2, 10), Pin.init(2, 11), Pin.init(2, 12), Pin.init(3, 2) };
}

/// One foreground owner holds SDIO and DMA2 channel 4 from successful
/// enable (card init) through disable, including between transfers. The
/// application must reserve that channel exclusively for the host and keep
/// it out of other DMA users and poll hooks for the entire interval.
pub const Host = struct {
    pub const dma_alignment = 4;
    pub const max_blocks = params.max_blocks;
    pub const EnableError = error{ PinsRoutedToEthernet, PinsInUse, DmaChannelInUse, UnsupportedClock };

    clock: hal.time.PolledClock,
    data_pins: DataPins = .auto,
    route: ?Route = null,
    clock_hz: u32 = 0,
    timer_hz: u32 = 0,
    bus_width: sd.BusWidth = .one_bit,
    command: ?sd.Command = null,
    direction: enum { idle, read, write_armed, write } = .idle,
    tail_until: ?u64 = null,
    data_complete: bool = false,
    dat0_valid_at: u64 = 0,
    flags: Flags = .{},

    pub const Flags = struct {
        command: u32 = 0,
        data: u32 = 0,
        dma: u32 = 0,
        first_fault: ?FaultSnapshot = null,
    };

    pub const FaultSnapshot = struct {
        path: enum { command, data },
        sta: u32,
        dma: u32,
    };

    fn record_fault(self: *Host, snapshot: FaultSnapshot) void {
        if (self.flags.first_fault == null) self.flags.first_fault = snapshot;
    }

    /// Start a new diagnostic interval. Retries and settlement retain its
    /// first fault until the application starts another interval.
    pub fn clear_fault(self: *Host) void {
        self.flags.first_fault = null;
    }

    pub fn enable(self: *Host, max_hz: u32) EnableError!void {
        if (!clock_driver.is_ready()) return error.UnsupportedClock;
        if (rcc.AHBPCENR.read().SDIOEN != 0) return error.PinsInUse;
        if (!@import("time.zig").is_usable()) return error.UnsupportedClock;
        const hclk = (clock_driver.try_get_freqs() orelse return error.UnsupportedClock).hclk;
        const bus_clock = try params.clock_for(hclk, @min(max_hz, 400_000));
        if (bus_clock.hz < 100_000) return error.UnsupportedClock;
        const route = try params.route_for(self.data_pins, ethmac_enabled());

        try enable_dma_clock();

        if (route == .pb14_pb15 and !ethmac_enabled())
            rcc_gate.modify(.AHBPCENR, .{ .ETHMACEN = 1 });
        rcc_gate.modify(.AHBPCENR, .{ .SDIOEN = 1 });
        for (bus_pins(route)) |pin| pin.configure_alternate_function(.push_pull, .max_50MHz);

        self.route = route;
        self.flags = .{};
        self.bus_width = .one_bit;
        self.dat0_valid_at = 0;
        // RM §§28.6.1–2, 28.6.4 and 28.6.9. Start with both paths idle
        // and leave clock gating and interrupts disabled.
        sdio.CMD.write_raw(0);
        sdio.DCTRL.write_raw(0);
        sdio.MASK.write_raw(0);
        sdio.CLKCR.write(.{ .CLKDIV = bus_clock.divider });
        sdio.POWER.write(.{ .PWRCTRL = 3 });
        self.clock_hz = bus_clock.hz;
        self.timer_hz = bus_clock.timer_hz;
        sdio.CLKCR.modify(.{ .CLKEN = 1 });
        clock_driver.note_claim();
    }

    pub fn disable(self: *Host) void {
        const route = self.route orelse return;
        self.stop_command();
        self.stop_data(null);
        // SD §4.4. Keep CK running through at least eight idle cycles
        // even if ETHMACEN changed the routing of D0/D1.
        const until = self.now_us() +| self.clock_wait_us(8);
        while (self.now_us() < until) {}
        sdio.CLKCR.modify(.{ .CLKEN = 0 });
        sdio.POWER.write(.{ .PWRCTRL = 0 });
        for (bus_pins(route)) |pin| pin.set_input_mode(.floating);
        rcc_gate.modify(.AHBPCENR, .{ .SDIOEN = 0 });
        self.route = null;
    }

    pub fn now_us(self: *Host) u64 {
        _ = self;
        return @import("time.zig").get_time_since_boot().to_us();
    }

    fn clock_wait_us(self: *const Host, clocks: u16) u64 {
        // Allow for truncation of the sampled start time to whole microseconds.
        const micros = @as(u64, clocks) * 1_000_000;
        return (micros + self.clock_hz - 1) / self.clock_hz + 1;
    }

    fn check_route(self: *const Host) sd.Error!Route {
        const route = self.route orelse return error.IoError;
        if ((route == .pb14_pb15) != ethmac_enabled()) return error.PinRouteChanged;
        return route;
    }

    fn require_idle(self: *const Host) sd.Error!void {
        _ = try self.check_route();
        if (self.command != null or self.direction != .idle) return error.IoError;
    }

    pub fn idle_clocks(self: *Host, delay_us: u32, clocks: u16, poll: ?sd.Poll) sd.Error!void {
        try self.require_idle();
        const until = self.now_us() +| (@as(u64, delay_us) + self.clock_wait_us(clocks));
        while (true) {
            sd.Poll.run(poll);
            _ = try self.check_route();
            if (self.now_us() >= until) return;
        }
    }

    pub fn set_clock(self: *Host, max_hz: u32) sd.Error!void {
        try self.require_idle();
        const hclk = (clock_driver.try_get_freqs() orelse return error.IoError).hclk;
        const bus_clock = try params.clock_for(hclk, max_hz);
        self.clock_hz = bus_clock.hz;
        self.timer_hz = bus_clock.timer_hz;
        sdio.CLKCR.modify(.{ .CLKDIV = bus_clock.divider });
    }

    pub fn set_bus_width(self: *Host, width: sd.BusWidth) sd.Error!void {
        try self.require_idle();
        sdio.CLKCR.modify(.{ .WIDBUS = @intFromBool(width == .four_bit) });
        self.bus_width = width;
    }

    pub fn start_command(self: *Host, command: sd.Command) sd.Error!void {
        _ = try self.check_route();
        if (self.command != null) return error.IoError;
        // Clear only CPSM flags: the receive path may already be running.
        sdio.ICR.write(.{ .CCRCFAILC = 1, .CTIMEOUTC = 1, .CMDRENDC = 1, .CMDSENTC = 1 });
        sdio.ARG.write(.{ .CMDARG = command.argument });
        self.command = command;
        sdio.CMD.write(.{
            .CMDINDEX = command.index,
            .WAITRESP = switch (command.response) {
                .none => 0,
                .r2 => 3,
                else => 1,
            },
            .CPSMEN = 1,
        });
    }

    pub fn command_status(self: *Host) sd.Error!sd.CommandStatus {
        _ = try self.check_route();
        const command = self.command orelse return error.IoError;
        const status = sdio.STA.read();
        self.flags.command = @bitCast(status);
        self.flags.dma = channel.get_regs().INTFR.raw;
        const snapshot: FaultSnapshot = .{ .path = .command, .sta = self.flags.command, .dma = self.flags.dma };
        if (status.CTIMEOUT != 0) {
            self.record_fault(snapshot);
            return .timeout;
        }
        if (command.response == .none)
            return if (status.CMDSENT != 0) .{ .response = 0 } else .pending;
        if (status.CCRCFAIL == 0 and status.CMDREND == 0) return .pending;

        // RM §28.6.6: RESP1 is the short response or the high word of R2.
        const payload = if (command.response == .r2)
            @as(u128, sdio.RESP1.raw) << 96 | @as(u128, sdio.RESP2.raw) << 64 |
                @as(u128, sdio.RESP3.raw) << 32 | sdio.RESP4.raw
        else
            @as(u128, sdio.RESP1.raw);

        if (status.CCRCFAIL != 0) {
            if (command.response != .r3) self.record_fault(snapshot);
            return .{ .crc_fail = payload };
        }
        command.validate_response_index(sdio.RESPCMD.read().RESPCMD) catch |err| {
            self.record_fault(snapshot);
            return err;
        };
        // Allow the R1b busy signal to reach DAT0 before the first sample.
        // SD §4.9.2 and the response-to-busy timing in §6.
        if (command.response == .r1b and self.dat0_valid_at == 0)
            self.dat0_valid_at = self.now_us() +| self.clock_wait_us(8);
        if (self.direction == .write_armed) {
            sdio.DCTRL.modify(.{ .DMAEN = 1, .DTEN = 1 });
            self.direction = .write;
        }
        return .{ .response = payload };
    }

    pub fn stop_command(self: *Host) void {
        if (self.command == null) return;
        sdio.CMD.write_raw(0);
        self.command = null;
    }

    pub fn dat0_high(self: *Host) sd.Error!bool {
        const route = try self.check_route();
        if (self.now_us() < self.dat0_valid_at) return false;
        self.dat0_valid_at = 0;
        return pin_pair(route)[0].read() != 0;
    }

    /// DMA accesses SRAM (RM §11, DS memory map), so the full span must lie
    /// in a RAM region. Flash-resident data is copied by the caller.
    pub fn dma_capable(_: *const Host, bytes: []const u8) bool {
        const address = @intFromPtr(bytes.ptr);
        return for (microzig.config.memory_regions) |region| {
            if (region.tag == .ram and address >= region.offset and
                address + @as(u64, bytes.len) <= region.offset + region.length) break true;
        } else false;
    }

    pub fn start_data(self: *Host, data: sd.Data, block_bytes: u16, timeout_us: u64) sd.Error!void {
        try self.require_idle();
        const bytes: []align(4) const u8 = switch (data) {
            .read => |buf| buf,
            .write => |buf| buf,
        };
        const shape = try params.transfer_for(bytes.len, block_bytes, timeout_us, self.timer_hz);
        if (!self.dma_capable(bytes)) return error.IoError;
        // The SDIO data path is idle. Claim DMA before changing its registers.
        try arm_dma(data, shape.words, .{ .addr = @intFromPtr(&sdio.FIFO) });

        sdio.ICR.write(.{
            .DCRCFAILC = 1,
            .DTIMEOUTC = 1,
            .TXUNDERRC = 1,
            .RXOVERRC = 1,
            .DATAENDC = 1,
            .STBITERRC = 1,
            .DBCKENDC = 1,
        });
        sdio.DTIMER.write(.{ .DATATIME = shape.timer });
        sdio.DLEN.write(.{ .DATALENGTH = @intCast(bytes.len) });
        self.direction = if (data == .read) .read else .write_armed;
        self.tail_until = null;
        self.data_complete = false;
        // Order DMA and SDIO configuration before enabling requests.
        asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
        sdio.DCTRL.write(.{
            .DBLOCKSIZE = shape.block_shift,
            .DTDIR = @intFromBool(data == .read),
            .DMAEN = @intFromBool(data == .read),
            .DTEN = @intFromBool(data == .read),
        });
    }

    const DataSample = struct {
        status: @TypeOf(sdio.STA).underlying_type,
        dma_done: bool,
        fault: ?sd.DataStatus.Fault,
    };

    fn sample_data(self: *Host) DataSample {
        const status = sdio.STA.read();
        const dma_status = channel.get_regs().INTFR.read();
        self.flags.data = @bitCast(status);
        self.flags.dma = @bitCast(dma_status);
        const fault: ?sd.DataStatus.Fault = if (status.DCRCFAIL != 0) .crc else if (status.DTIMEOUT != 0) .timeout else if (status.STBITERR != 0) .start_bit else if (status.RXOVERR != 0) .overrun else if (status.TXUNDERR != 0) .underrun else if (dma_status.TEIF4 != 0) .dma else null;
        if (fault != null) self.record_fault(.{ .path = .data, .sta = self.flags.data, .dma = self.flags.dma });
        return .{ .status = status, .dma_done = dma_status.TCIF4 != 0, .fault = fault };
    }

    pub fn data_status(self: *Host) sd.Error!sd.DataStatus {
        self.data_complete = false;
        const route = try self.check_route();
        if (self.direction == .idle) return error.IoError;
        const sample = self.sample_data();
        const pending: sd.DataStatus = .{
            .data_end = sample.status.DATAEND != 0,
            .dma_done = sample.dma_done,
            .fault = sample.fault,
        };
        if (pending.fault != null) return pending;
        if (!pending.data_end or !pending.dma_done or sample.status.RXACT != 0 or sample.status.TXACT != 0) {
            self.tail_until = null;
            return pending;
        }

        // RM §28.6.11 says DATAEND is counter zero and DBCKEND can be
        // latched by any block. Figure 28-3 puts Busy after the write
        // packet. Allow for the CRC trailer or write status token to
        // arrive before treating a high DAT0 as release (SD 3.01 §§3.6, 4.4).
        // The RM doesn't specify flag-to-wire timing. Verify this guard and
        // when DCRCFAIL becomes visible on hardware.
        const writing = self.direction == .write;
        const now = self.now_us();
        if (self.tail_until == null) self.tail_until = now +| self.clock_wait_us(if (writing) 64 else 18);
        // Wait out the window here: 64 or 18 SD clocks, rounded up to whole
        // microseconds plus one by clock_wait_us. Returning
        // pending would let a poll hook that ran up to the driver's deadline
        // turn an already-latched completion into a timeout.
        while (self.now_us() < self.tail_until.?) {}
        if (writing and pin_pair(route)[0].read() == 0) {
            // Still busy. A fault latched during the wait takes precedence.
            const busy = self.sample_data();
            return .{ .data_end = busy.status.DATAEND != 0, .dma_done = busy.dma_done, .fault = busy.fault };
        }

        // Sample STA again after observing release. A prior good block
        // cannot mask a latched fault from the final CRC/status token.
        const final = self.sample_data();
        const status: sd.DataStatus = .{
            .data_end = final.status.DATAEND != 0,
            .block_crc_ok = final.status.DBCKEND != 0 and final.status.RXACT == 0 and final.status.TXACT == 0,
            .dma_done = final.dma_done,
            .fault = final.fault,
        };
        self.data_complete = status.data_end and status.block_crc_ok and status.dma_done and status.fault == null;
        return status;
    }

    pub fn finish_data(self: *Host) sd.Error!void {
        _ = try self.check_route();
        if (!self.data_complete) return error.IoError;
        if (self.quiesce_data()) |fault| return if (fault == .timeout) error.Timeout else error.IoError;
    }

    pub fn stop_data(self: *Host, _: ?sd.Poll) void {
        if (self.direction != .idle) _ = self.quiesce_data();
    }

    fn quiesce_data(self: *Host) ?sd.DataStatus.Fault {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const before = self.sample_data();
        // RM §28.6.15: clearing DTEN in host mode flushes the FIFO. It
        // does not clear the STA latches (ICR, §28.6.12).
        sdio.DCTRL.write_raw(0);
        channel.stop();
        // Order the peripheral stop and the completed DMA writes before
        // foreground code accesses the buffer again.
        asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
        self.direction = .idle;
        self.data_complete = false;
        const after = self.sample_data();
        return before.fault orelse after.fault;
    }
};

fn dma_channel_in_use() bool {
    return !channel.available();
}

fn arm_dma(data: sd.Data, words: usize, fifo: dma.PeripheralTarget) sd.Error!void {
    const config: dma.TransferConfig = .{ .priority = .VeryHigh };
    switch (data) {
        .read => |buf| channel.try_setup_transfer(std.mem.bytesAsSlice(u32, buf)[0..words], fifo, config) catch return error.IoError,
        .write => |buf| channel.try_setup_transfer(fifo, std.mem.bytesAsSlice(u32, buf)[0..words], config) catch return error.IoError,
    }
}

test "SDIO reports busy DMA2 after hardware clears EN, before programming a transfer" {
    const regs = channel.get_regs();
    try channel.reserve_peripheral();
    defer channel.release_peripheral();
    regs.INTFR.write_raw(1 << 15); // TEIF4 can stay set while EN is clear.
    defer regs.INTFR.write_raw(0);
    try std.testing.expectEqual(0, regs.CFGR.read().EN);
    try std.testing.expect(dma_channel_in_use());

    const buffer: *align(4) [512]u8 = @ptrFromInt(0x2000_0000);
    const fifo: dma.PeripheralTarget = .{ .addr = 0x4000_0000 };
    try std.testing.expectError(error.IoError, arm_dma(.{ .read = buffer }, 128, fifo));
    try std.testing.expectError(error.IoError, arm_dma(.{ .write = buffer }, 128, fifo));
    try std.testing.expectEqual(0, regs.CFGR.read().EN);
    try std.testing.expectEqual(0, regs.CNTR.read().NDT);
    try std.testing.expectEqual(0, regs.INTFCR.raw);
}

fn enable_dma_clock() error{DmaChannelInUse}!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    // A software reservation can outlive EN (RM §11.3.3).
    const dma_clock_was_on = rcc.AHBPCENR.read().DMA2EN != 0;
    hal.clocks.enable_peripheral_clock(.DMA2);
    if (dma_channel_in_use()) {
        if (!dma_clock_was_on) rcc_gate.modify(.AHBPCENR, .{ .DMA2EN = 0 });
        return error.DmaChannelInUse;
    }
}

test "SDIO clock admission defers a competing interrupt until rollback is safe" {
    const gate = &rcc.AHBPCENR;
    gate.pending_isr = 1 << 1; // DMA2EN
    defer gate.* = .{};
    defer channel.get_regs().CFGR.modify(.{ .EN = 0 });

    const result = enable_dma_clock();
    gate.service_pending_isr();
    try std.testing.expectEqual(1, gate.read().DMA2EN);
    try result;
    try std.testing.expectError(error.DmaChannelInUse, enable_dma_clock());
    try std.testing.expectEqual(1, gate.read().DMA2EN);
}
