const std = @import("std");
const sd = @import("sd-host");
const controller = @import("controller.zig");
const logic = @import("logic.zig");
const R = controller.Register;
const Mock = struct {
    pub const SetupError = error{};
    regs: [std.enums.values(R).len]u32 = @splat(0),
    us: u64 = 0,
    resets: usize = 0,
    disabled_dma_at_reset: bool = true,
    gates: bool = false,
    divider: u5 = 1,
    stall: ?R = null,
    ctrl_writes: usize = 0,
    stall_ctrl_write: usize = 0,
    invalidations: usize = 0,
    syncs: usize = 0,
    aliases: usize = 0,
    pub fn read(self: *Mock, comptime reg: R) u32 {
        return self.regs[@backingInt(reg)];
    }
    pub fn write(self: *Mock, comptime reg: R, value: u32) void {
        const ptr = &self.regs[@backingInt(reg)];
        if (reg == .RINTSTS or reg == .IDSTS) {
            ptr.* &= ~value;
            return;
        }
        ptr.* = value;
        if (reg == .CTRL and value & 7 != 0) {
            self.ctrl_writes += 1;
            if (self.stall != .CTRL or (self.stall_ctrl_write != 0 and self.ctrl_writes != self.stall_ctrl_write)) ptr.* &= ~@as(u32, 7);
        }
        if (reg == .BMOD and self.stall != .BMOD) ptr.* &= ~@as(u32, 1);
        if (reg == .CMD and self.stall != .CMD) ptr.* &= ~(@as(u32, 1) << 31);
    }
    pub fn now_us(self: *Mock) u64 {
        self.us += 100;
        return self.us;
    }
    pub fn setup(self: *Mock) SetupError!void {
        self.gates = true;
        self.reset();
    }
    pub fn reset(self: *Mock) void {
        self.resets += 1;
        self.disabled_dma_at_reset = self.disabled_dma_at_reset and self.read(.BMOD) & (1 << 7) == 0;
        self.regs = @splat(0);
    }
    pub fn shutdown(self: *Mock) void {
        self.gates = false;
    }
    pub fn set_divider(self: *Mock, div: u5) void {
        self.divider = div;
    }
    pub fn capable(_: *const Mock, bytes: []const u8) bool {
        return @intFromPtr(bytes.ptr) % 64 == 0;
    }
    pub fn address(_: *Mock, _: anytype) u32 {
        return 0x4ff40000;
    }
    pub fn prepare_chain(_: *Mock, _: *logic.Chain) void {}
    pub fn alias(self: *Mock, chain: *logic.Chain) *volatile logic.Chain {
        self.aliases += 1;
        return chain;
    }
    pub fn fence(_: *Mock) void {}
    pub fn sync(self: *Mock, _: []const u8, op: enum { writeback, writeback_invalidate, invalidate }) void {
        self.syncs += 1;
        if (op == .invalidate) self.invalidations += 1;
    }
    fn latch(self: *Mock, comptime reg: R, flags: u32) void {
        self.regs[@backingInt(reg)] |= flags;
    }
};
const Host = controller.Controller(Mock, sd);
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const expect_error = std.testing.expectError;
const cmd: sd.Command = .{ .index = 17, .argument = 0, .response = .r1 };
fn respond(host: *Host, flags: u32) void {
    host.backend.latch(.RINTSTS, flags);
    host.backend.regs[@backingInt(R.STATUS)] = @as(u32, host.command.index) << 11;
}

test "off idle clock_update command armed data and off transitions" {
    var host: Host = .{};
    var bytes: [512]u8 align(64) = undefined;
    try expect_error(error.IoError, host.start_command(cmd));
    try expect_error(error.IoError, host.data_status());
    try host.enable(400_000);
    try equal(.idle, host.phase);
    try equal(@as(u5, 10), host.backend.divider);
    try equal(@as(u32, 20), host.backend.read(.CLKDIV));
    try host.set_clock(25_000_000);
    try equal(.idle, host.phase);
    try host.set_bus_width(.four_bit);
    try equal(@as(u32, 1), host.backend.read(.CTYPE));
    try host.start_command(.{ .index = 0, .argument = 0, .response = .none });
    try expect(host.backend.read(.CMD) & ((1 << 15) | (1 << 14)) == ((1 << 15) | (1 << 14)));
    respond(&host, 1 << 2);
    try equal(@as(u128, 0), (try host.command_status()).response);
    host.stop_command();
    try equal(.idle, host.phase);
    try host.start_data(.{ .read = &bytes }, 512, 100_000);
    try equal(.armed, host.phase);
    try expect_error(error.IoError, host.set_clock(400_000));
    try host.start_command(cmd);
    try equal(.command, host.phase);
    try expect(host.backend.read(.CMD) & ((1 << 9) | (1 << 13)) != 0);
    try equal(.pending, try host.command_status());
    respond(&host, 1 << 2);
    _ = try host.command_status();
    host.stop_command();
    try equal(.data, host.phase);
    try expect_error(error.IoError, host.finish_data());
    host.backend.latch(.RINTSTS, 1 << 3);
    host.backend.latch(.IDSTS, 2);
    try host.finish_data();
    try equal(@as(usize, 1), host.backend.invalidations);
    try equal(.data, host.phase);
    host.stop_data(null);
    try equal(.idle, host.phase);
    try equal(@as(u32, 0), host.backend.read(.BMOD));
    host.disable();
    try equal(.off, host.phase);
    try expect(!host.backend.gates);
    const resets = host.backend.resets;
    host.disable();
    try equal(resets, host.backend.resets);
}

test "response timeout stays armed; received CRC or response errors leave data live" {
    inline for (.{ @as(u32, 1 << 8), @as(u32, 1 << 6), @as(u32, 1 << 1) }) |flag| {
        var host: Host = .{};
        var bytes: [512]u8 align(64) = undefined;
        try host.enable(400_000);
        try host.start_data(.{ .write = &bytes }, 512, 750_000);
        try host.start_command(.{ .index = 24, .argument = 0, .response = .r1 });
        respond(&host, flag);
        if (flag == 1 << 1) try expect_error(error.IoError, host.command_status()) else _ = try host.command_status();
        host.stop_command();
        try equal(if (flag == 1 << 8) .armed else .data, host.phase);
        host.stop_data(null);
        try equal(.idle, host.phase);
        host.disable();
    }
}

test "command index validation, R3 CRC payload and fault priority" {
    var host: Host = .{};
    var bytes: [512]u8 align(64) = undefined;
    try host.enable(400_000);
    try host.start_command(cmd);
    host.backend.latch(.RINTSTS, 1 << 2);
    try expect_error(error.IoError, host.command_status());
    host.stop_command();
    try host.start_command(.{ .index = 41, .argument = 0, .response = .r3 });
    respond(&host, 1 << 6);
    host.backend.regs[@backingInt(R.RESP0)] = 0x80ff8000;
    try equal(@as(u128, 0x80ff8000), (try host.command_status()).crc_fail);
    host.stop_command();
    try host.start_data(.{ .read = &bytes }, 512, 100_000);
    host.backend.latch(.RINTSTS, (1 << 3) | (1 << 7));
    host.backend.latch(.IDSTS, 2);
    try equal(.crc, (try host.data_status()).fault.?);
    try expect(!(try host.data_status()).block_crc_ok);
    try expect_error(error.IoError, host.finish_data());
    host.stop_data(null);
    host.disable();
}

fn poll(context: *anyopaque) void {
    const turns: *usize = @ptrCast(@alignCast(context));
    turns.* += 1;
}

test "every abort bound turns off IDMAC and pulses reset before releasing read buffer" {
    // CTRL first reset, DMA request, second FIFO reset, IDMAC SWR, CIU update.
    for (0..5) |stage| {
        var host: Host = .{};
        var bytes: [512]u8 align(64) = undefined;
        try host.enable(400_000);
        try host.start_data(.{ .read = &bytes }, 512, 100_000);
        try host.start_command(cmd);
        respond(&host, 1 << 2);
        _ = try host.command_status();
        host.stop_command();
        host.backend.stall = switch (stage) {
            0, 2 => .CTRL,
            1 => .STATUS,
            3 => .BMOD,
            else => .CMD,
        };
        if (stage == 2) host.backend.stall_ctrl_write = host.backend.ctrl_writes + 2;
        if (stage == 1) host.backend.latch(.STATUS, 1 << 31);
        const resets = host.backend.resets;
        var turns: usize = 0;
        host.stop_data(.{ .context = &turns, .function = poll });
        try equal(.broken, host.phase);
        try equal(resets + 1, host.backend.resets);
        try expect(host.backend.disabled_dma_at_reset);
        try equal(@as(u32, 0), host.backend.read(.BMOD));
        try expect(host.data == null);
        try equal(@as(usize, 1), host.backend.invalidations);
        try expect(turns >= 4999);
        // All hardware-mutating entry points reject broken; only disable exits it.
        const before = host.backend.regs;
        try expect_error(error.IoError, host.enable(400_000));
        try expect_error(error.IoError, host.set_clock(400_000));
        try expect_error(error.IoError, host.set_bus_width(.one_bit));
        try expect_error(error.IoError, host.start_data(.{ .read = &bytes }, 512, 1));
        try expect_error(error.IoError, host.start_command(cmd));
        try expect_error(error.IoError, host.command_status());
        try expect_error(error.IoError, host.data_status());
        try expect_error(error.IoError, host.finish_data());
        host.stop_command();
        host.stop_data(null);
        _ = try host.dat0_high();
        try host.idle_clocks(1, 8, null);
        try expect(host.dma_capable(&bytes));
        try equal(before, host.backend.regs);
        host.disable();
        try equal(.off, host.phase);
        host.backend.stall = null;
        try host.enable(400_000);
        try equal(.idle, host.phase);
        host.disable();
    }
}

test "broken on enable and set_clock timeout; disable from every phase is bounded" {
    var host: Host = .{};
    host.backend.stall = .CTRL;
    try expect_error(error.Timeout, host.enable(400_000));
    try equal(.broken, host.phase);
    host.disable();
    host.backend.stall = null;
    try host.enable(400_000);
    host.backend.stall = .CMD;
    try expect_error(error.Timeout, host.set_clock(50_000_000));
    try equal(.broken, host.phase);
    host.disable();
    inline for (.{ .idle, .armed, .command, .data, .broken }) |phase| {
        host.backend.stall = null;
        try host.enable(400_000);
        host.phase = phase;
        host.backend.stall = .CMD;
        const began = host.backend.us;
        host.disable();
        try equal(.off, host.phase);
        try expect(host.backend.us - began < 2000);
    }
}

test "status and stop commands preserve data ownership; stop_data aborts command and releases armed" {
    var bytes: [512]u8 align(64) = undefined;
    inline for (.{ @as(u6, 12), @as(u6, 13) }) |index| {
        var host: Host = .{};
        try host.enable(400_000);
        try host.start_data(.{ .write = &bytes }, 512, 750_000);
        try host.start_command(.{ .index = 25, .argument = 0, .response = .r1 });
        respond(&host, 1 << 2);
        _ = try host.command_status();
        host.stop_command();
        try host.start_command(.{ .index = index, .argument = 0, .response = .r1 });
        try expect(host.backend.read(.CMD) & ((1 << 9) | (1 << 13) | (1 << 12)) == 0);
        try equal(index == 12, host.backend.read(.CMD) & (1 << 14) != 0);
        respond(&host, 1 << 2);
        _ = try host.command_status();
        host.stop_command();
        try equal(.data, host.phase);
        host.stop_data(null);
        try equal(.idle, host.phase);
        try expect(host.data == null);
        host.disable();
    }
    inline for (.{ false, true }) |command_active| {
        var host: Host = .{};
        try host.enable(400_000);
        try host.start_data(.{ .read = &bytes }, 512, 100_000);
        if (command_active) try host.start_command(cmd);
        host.stop_data(null);
        try equal(.idle, host.phase);
        try equal(@as(usize, 1), host.backend.invalidations);
        host.disable();
    }
}

test "completed release timeout also resets; fault maps cover both transfer directions" {
    var bytes: [512]u8 align(64) = undefined;
    inline for (.{ false, true }) |writing| {
        const cases = .{
            .{ @as(u32, 1 << 7), sd.DataStatus.Fault.crc },
            .{ @as(u32, 1 << 15), sd.DataStatus.Fault.crc },
            .{ @as(u32, 1 << 9), sd.DataStatus.Fault.timeout },
            .{ @as(u32, 1 << 13), sd.DataStatus.Fault.start_bit },
            .{ @as(u32, 1 << 10), if (writing) sd.DataStatus.Fault.underrun else sd.DataStatus.Fault.overrun },
            .{ @as(u32, 1 << 11), if (writing) sd.DataStatus.Fault.underrun else sd.DataStatus.Fault.overrun },
            .{ @as(u32, 1 << 12), sd.DataStatus.Fault.dma },
        };
        var host: Host = .{};
        try host.enable(400_000);
        try host.start_data(if (writing) .{ .write = &bytes } else .{ .read = &bytes }, 512, 100_000);
        inline for (cases) |case| {
            host.backend.regs[@backingInt(R.RINTSTS)] = case[0] | (1 << 3);
            try equal(case[1], (try host.data_status()).fault.?);
        }
        host.backend.regs[@backingInt(R.RINTSTS)] = 0;
        inline for (.{ @as(u32, 1 << 2), @as(u32, 1 << 4), @as(u32, 1 << 5), @as(u32, 1 << 9) }) |flag| {
            host.backend.regs[@backingInt(R.IDSTS)] = flag;
            try equal(.dma, (try host.data_status()).fault.?);
            try expect_error(error.IoError, host.start_command(cmd));
        }
        host.backend.regs[@backingInt(R.IDSTS)] = 0;
        try host.start_command(cmd);
        respond(&host, 1 << 2);
        _ = try host.command_status();
        host.stop_command();
        host.backend.latch(.RINTSTS, 1 << 3);
        host.backend.latch(.IDSTS, if (writing) 1 else 2);
        host.backend.stall = .CTRL;
        host.stop_data(null);
        try equal(.broken, host.phase);
        try equal(@as(u32, 0), host.backend.read(.BMOD));
        try expect(host.backend.disabled_dma_at_reset);
        host.disable();
    }
}

test "entry point phase guards do not mutate registers and command accept timeout preserves phase" {
    var bytes: [512]u8 align(64) = undefined;
    inline for (.{ .off, .armed, .command, .data, .clock_update, .broken }) |phase| {
        var host: Host = .{};
        host.phase = phase;
        const before = host.backend.regs;
        try expect_error(error.IoError, host.set_clock(25_000_000));
        try expect_error(error.IoError, host.set_bus_width(.four_bit));
        try expect_error(error.IoError, host.start_data(.{ .read = &bytes }, 512, 1));
        if (phase != .armed) try expect_error(error.IoError, host.start_command(cmd));
        try equal(before, host.backend.regs);
    }
    var host: Host = .{};
    try host.enable(400_000);
    host.backend.latch(.CMD, @as(u32, 1) << 31);
    try expect_error(error.Timeout, host.start_command(cmd));
    try equal(.idle, host.phase);
    host.disable();
}
