//! Host CPU and register backend for the SPI tests.
const std = @import("std");
const real_hal = @import("spi_register_tests").port;
pub const chip = @import("chip");
pub const drivers = @import("drivers");
pub const config = struct {
    pub const has_board = false;
};
pub const options = struct {
    pub const hal = .{
        .clock = @as(?real_hal.clocks.Config, .fsrco_20mhz),
        .time_base = real_hal.clocks.TimeBase.none,
    };
};
pub const hal = struct {
    pub const clocks = real_hal.clocks;
    pub const register_value = real_hal.register_value;
    pub const write_alias = real_hal.write_alias;
    pub const write_alias_bits = real_hal.write_alias_bits;
    pub const power = struct {
        pub fn request_reset() noreturn {
            if (model.expect_reset) std.os.linux.exit(99);
            @panic("unexpected reset");
        }
    };
};

pub const interrupt = struct {
    pub fn enter_critical_section() struct {
        pub fn leave(_: @This()) void {}
    } {
        return .{};
    }
};

pub const cpu = struct {
    pub fn cycles() u32 {
        defer model.now +%= model.cycle_step;
        return model.now;
    }

    pub fn dma_barrier() void {
        model.record(.barrier, 0, 0);
    }
};

pub const mmio = struct {
    pub fn Mmio(comptime Packed: type) type {
        const Int = @Int(.unsigned, @bitSizeOf(Packed));
        return packed struct(Int) {
            raw: Int,
            pub const underlying_type = Packed;

            pub fn read(reg: *volatile @This()) Packed {
                return @bitCast(@as(Int, @truncate(model.read(@intFromPtr(reg)))));
            }

            pub fn write(reg: *volatile @This(), value: Packed) void {
                reg.write_raw(@bitCast(value));
            }

            pub fn write_raw(reg: *volatile @This(), value: Int) void {
                model.write(@intFromPtr(reg), @intCast(value));
            }

            pub fn modify_one(reg: *volatile @This(), comptime field: []const u8, value: @FieldType(Packed, field)) void {
                var current = reg.read();
                @field(current, field) = value;
                reg.write(current);
            }
        };
    }
};

const p = chip.peripherals;
const dma = p.LDMA;
const serial = p.EUSART1;

pub const Access = struct {
    kind: enum { read, write, barrier },
    address: usize,
    value: u32,
    cycle: u32 = 0,
};

pub var model: Model = .{};

const Model = struct {
    now: u32 = 0,
    cycle_step: u32 = 1,
    trace: [4096]Access = undefined,
    len: usize = 0,
    registers: [96]struct { address: usize, value: u32 } = undefined,
    reg_count: usize = 0,
    dma_flags: []const u32 = &.{},
    busy_reads: []const u32 = &.{},
    enabled_reads: []const u32 = &.{},
    pending_reads: []const u32 = &.{},
    dma_error: bool = false,
    shifter_delay: u32 = 0,
    shifter_left: u32 = 0,
    rx_stalled: bool = false,
    replies: []const u8 = &.{},
    reset_stalled: bool = false,
    expect_reset: bool = false,
    wire: [1024]u8 = undefined,
    wire_len: usize = 0,

    pub fn record(self: *Model, kind: @FieldType(Access, "kind"), address: usize, value: u32) void {
        self.trace[self.len] = .{ .kind = kind, .address = address, .value = value, .cycle = self.now };
        self.len += 1;
    }

    fn slot(self: *Model, address: usize) *u32 {
        for (self.registers[0..self.reg_count]) |*reg| {
            if (reg.address == address) return &reg.value;
        }
        self.registers[self.reg_count] = .{ .address = address, .value = 0 };
        defer self.reg_count += 1;
        return &self.registers[self.reg_count].value;
    }

    pub fn seed(self: *Model, reg: anytype, value: u32) void {
        self.slot(@intFromPtr(reg)).* = value;
    }

    fn sample(self: *Model, address: usize, script: *[]const u32) u32 {
        if (script.len == 0) return self.slot(address).*;
        defer script.* = script.*[1..];
        return script.*[0];
    }

    fn read(self: *Model, address: usize) u32 {
        const value = switch (address) {
            @intFromPtr(&dma.IF) => self.sample(address, &self.dma_flags),
            @intFromPtr(&dma.CHBUSY) => self.sample(address, &self.busy_reads),
            @intFromPtr(&dma.CHSTATUS) => self.sample(address, &self.enabled_reads),
            @intFromPtr(&dma.REQPEND) => self.sample(address, &self.pending_reads),
            @intFromPtr(&serial.STATUS) => blk: {
                const status = self.slot(address).*;
                if (self.shifter_left == 0) break :blk status;
                self.shifter_left -= 1;
                break :blk status & ~@as(u32, 0x20);
            },
            @intFromPtr(&serial.RXDATA) => blk: {
                self.slot(@intFromPtr(&serial.STATUS)).* &= ~@as(u32, 0x80);
                break :blk self.slot(address).*;
            },
            else => self.slot(address).*,
        };
        self.record(.read, address, value);
        return value;
    }

    fn write(self: *Model, address: usize, value: u32) void {
        self.record(.write, address, value);
        const base = address & ~@as(usize, 0x3000);
        const reg = self.slot(base);
        switch (address & 0x3000) {
            0 => reg.* = value,
            0x1000 => reg.* |= value,
            0x2000 => reg.* &= ~value,
            0x3000 => reg.* ^= value,
            else => unreachable,
        }

        switch (address) {
            @intFromPtr(&dma.CHEN) + 0x1000 => self.slot(@intFromPtr(&dma.CHSTATUS)).* |= value,
            @intFromPtr(&dma.CHDIS) => self.slot(@intFromPtr(&dma.CHSTATUS)).* &= ~value,
            @intFromPtr(&dma.REQCLEAR) => self.slot(@intFromPtr(&dma.REQPEND)).* &= ~value,
            @intFromPtr(&dma.SWREQ) => if (value & 1 != 0) self.copy_dma(),
            @intFromPtr(&dma.REQDIS) + 0x2000 => if (value & 2 != 0) self.shift_dma(),
            @intFromPtr(&serial.CMD) => {
                const status = self.slot(@intFromPtr(&serial.STATUS));
                if (value & 5 == 5) status.* = 0x43;
                if (value & 10 == 10 and !self.reset_stalled) status.* = 0;
            },
            @intFromPtr(&p.EUSART0.CMD) => {
                if (value & 5 == 5) self.seed(&p.EUSART0.STATUS, 3);
                if (value & 10 == 10) self.seed(&p.EUSART0.STATUS, 0);
            },
            @intFromPtr(&p.USART0.CMD) => {
                if (value & 5 == 5) self.seed(&p.USART0.STATUS, 3);
                if (value & 10 == 10) self.seed(&p.USART0.STATUS, 0);
            },
            @intFromPtr(&serial.TXDATA) => {
                const reply = self.shift_byte(@truncate(value));
                self.seed(&serial.RXDATA, reply);
                self.slot(@intFromPtr(&serial.STATUS)).* |= if (self.rx_stalled) 0 else 0xa0;
                self.shifter_left = self.shifter_delay;
                if (!self.rx_stalled and self.slot(@intFromPtr(&p.LDMAXBAR.CH[0].REQSEL)).* != 0)
                    self.seed(&dma.REQPEND, 1);
            },
            else => {},
        }
    }

    fn shift_byte(self: *Model, byte: u8) u8 {
        self.wire[self.wire_len] = byte;
        self.wire_len += 1;
        if (self.replies.len == 0) return byte ^ 0x5a;
        defer self.replies = self.replies[1..];
        return self.replies[0];
    }

    fn shift_dma(self: *Model) void {
        if (self.dma_error) {
            self.seed(&dma.IF, 0x8000_0003);
            return;
        }
        std.debug.assert(self.slot(@intFromPtr(&dma.CH[0].SRC)).* == @intFromPtr(&serial.RXDATA));
        std.debug.assert(self.slot(@intFromPtr(&dma.CH[1].DST)).* == @intFromPtr(&serial.TXDATA));
        const source: [*]const u8 = @ptrFromInt(self.slot(@intFromPtr(&dma.CH[1].SRC)).*);
        const dest: [*]u8 = @ptrFromInt(self.slot(@intFromPtr(&dma.CH[0].DST)).*);
        const count = (self.slot(@intFromPtr(&dma.CH[0].CTRL)).* >> 4 & 0x7ff) + 1;
        for (source[0..count], dest[0..count]) |byte, *reply| reply.* = self.shift_byte(byte);
        self.seed(&dma.IF, 3);
        self.slot(@intFromPtr(&serial.STATUS)).* |= 0x20;
        self.shifter_left = self.shifter_delay;
    }

    fn copy_dma(self: *Model) void {
        const src: [*]const u8 = @ptrFromInt(self.slot(@intFromPtr(&dma.CH[0].SRC)).*);
        const dst: [*]u8 = @ptrFromInt(self.slot(@intFromPtr(&dma.CH[0].DST)).*);
        const ctrl = self.slot(@intFromPtr(&dma.CH[0].CTRL)).*;
        const count = ((ctrl >> 4 & 0x7ff) + 1) << @as(u5, @truncate(ctrl >> 26 & 3));
        @memcpy(dst[0..count], src[0..count]);
        self.seed(&dma.IF, 1);
    }
};
