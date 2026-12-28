//! Polled EFR32xG24 LDMA channels (RM §§25.3–5, 25.7).
const mz = @import("microzig");
const hal = mz.hal;
const dma = mz.chip.peripherals.LDMA;
const xbar = mz.chip.peripherals.LDMAXBAR;
const clocks = hal.clocks;

pub const Request = enum(u6) { none = 0, usart0 = 4, eusart0 = 15, eusart1 = 16 };
pub const Descriptor = struct {
    src: usize,
    dst: usize,
    count: u11,
    request: Request = .none,
    word: bool = false,
    tx: bool = false,
};

/// Stop the claimed channels after init to detach earlier firmware.
pub fn init() void {
    clocks.enable(.ldma);
    dma.EN.write(hal.register_value(&dma.EN, .{ .EN = 1 }));
    dma.CTRL.write(hal.register_value(&dma.CTRL, .{ .NUMFIXED = 4 }));
    dma.IEN.write(hal.register_value(&dma.IEN, .{}));
}

pub fn stop(io: Registers, channels: u8, limit: clocks.Deadline) error{DmaFault}!void {
    io.block(channels);
    io.disable(channels);
    if (!io.idle(channels, limit)) hal.power.request_reset();
    for (0..8) |channel| {
        if (channels & (@as(u8, 1) << @intCast(channel)) != 0)
            io.select(channel, .none, false);
    }
    const sample = io.flags();
    io.clear_flags(channels, sample.fault);
    io.clear_requests(channels);
    if (!io.no_pending(channels, limit)) hal.power.request_reset();
    io.barrier();
    if (sample.fault) return error.DmaFault;
}

const Flags = struct { done: u8, fault: bool };

pub const Registers = struct {
    pub fn block(_: Registers, channels: u8) void {
        hal.write_alias(&dma.REQDIS, .set, @bitCast(hal.register_value(&dma.REQDIS, .{ .REQDIS = channels })));
    }

    pub fn admit(_: Registers, channels: u8) void {
        hal.write_alias(&dma.REQDIS, .clear, @bitCast(hal.register_value(&dma.REQDIS, .{ .REQDIS = channels })));
    }

    pub fn clear_requests(_: Registers, channels: u8) void {
        dma.REQCLEAR.write(hal.register_value(&dma.REQCLEAR, .{ .REQCLEAR = channels }));
    }

    pub fn enable(_: Registers, channels: u8) void {
        hal.write_alias(&dma.CHEN, .set, @bitCast(hal.register_value(&dma.CHEN, .{ .CHEN = channels })));
    }

    pub fn disable(_: Registers, channels: u8) void {
        dma.CHDIS.write(hal.register_value(&dma.CHDIS, .{ .CHDIS = channels }));
    }

    pub fn software_request(_: Registers, channels: u8) void {
        dma.SWREQ.write(hal.register_value(&dma.SWREQ, .{ .SWREQ = channels }));
    }

    pub fn clear_flags(_: Registers, channels: u8, fault: bool) void {
        hal.write_alias(&dma.CHDONE, .clear, channels);
        hal.write_alias(&dma.IF, .clear, channels | @as(u32, @bitCast(hal.register_value(&dma.IF, .{ .ERROR = @intFromBool(fault) }))));
    }

    pub fn flags(_: Registers) Flags {
        const value = dma.IF.read();
        // RM §25.7.21: DONE0..7 occupy the low byte.
        return .{ .done = @truncate(@as(u32, @bitCast(value))), .fault = @backingInt(value.ERROR) != 0 };
    }

    pub fn select(_: Registers, channel: usize, request: Request, transmit: bool) void {
        const reg = &xbar.CH[channel].REQSEL;
        // SOURCESEL and SIGSEL encodings are in RM §25.5.
        reg.write(hal.register_value(reg, .{
            .SOURCESEL = @backingInt(request),
            .SIGSEL = if (!transmit) 0 else if (request == .usart0) 2 else @as(u4, 1),
        }));
    }

    pub fn install(self: Registers, channel: usize, desc: Descriptor) void {
        self.configure(channel, desc, null);
    }

    /// RM §25.3.7: publish the same four words to the live channel
    /// and (for a ring) its word-aligned absolute reload descriptor.
    pub fn configure(_: Registers, channel: usize, desc: Descriptor, reload: ?*[4]u32) void {
        const reg = &dma.CH[channel];
        const peripheral = desc.request != .none;
        reg.CFG.write(hal.register_value(&reg.CFG, .{}));
        reg.LOOP.write(hal.register_value(&reg.LOOP, .{}));
        const Control = @TypeOf(reg.CTRL.read());
        const ctrl = hal.register_value(&reg.CTRL, .{
            .STRUCTTYPE = .TRANSFER,
            .XFERCNT = desc.count,
            .BLOCKSIZE = .UNIT1,
            .DONEIEN = 1,
            .REQMODE = @as(@FieldType(Control, "REQMODE"), if (peripheral) .BLOCK else .ALL),
            // USART0 raises a full request only with two bytes received, so
            // its last byte arrives with a single request.
            .IGNORESREQ = @intFromBool(peripheral and (desc.tx or desc.request != .usart0)),
            .SRCINC = @as(@FieldType(Control, "SRCINC"), if (peripheral and !desc.tx) .NONE else .ONE),
            .DSTINC = @as(@FieldType(Control, "DSTINC"), if (peripheral and desc.tx) .NONE else .ONE),
            .SIZE = @as(@FieldType(Control, "SIZE"), if (desc.word) .WORD else .BYTE),
        });
        const link = hal.register_value(&reg.LINK, .{
            .LINK = @intFromBool(reload != null),
            .LINKADDR = if (reload) |words| @intFromPtr(words) >> 2 else 0,
        });
        if (reload) |words| words.* = .{ @bitCast(ctrl), @intCast(desc.src), @intCast(desc.dst), @bitCast(link) };
        reg.CTRL.write(ctrl);
        reg.SRC.write(hal.register_value(&reg.SRC, .{ .SRCADDR = desc.src }));
        reg.DST.write(hal.register_value(&reg.DST, .{ .DSTADDR = desc.dst }));
        reg.LINK.write(link);
    }

    pub fn idle(_: Registers, channels: u8, limit: clocks.Deadline) bool {
        for (0..@max(limit.budget, 1)) |_| {
            const enabled = @backingInt(dma.CHSTATUS.read().CHSTATUS);
            const busy = @backingInt(dma.CHBUSY.read().BUSY);
            if ((busy | enabled) & channels == 0) return true;
            if (limit.expired()) break;
        }
        // The deadline may have passed in a callback after the busy sample.
        const enabled = @backingInt(dma.CHSTATUS.read().CHSTATUS);
        const busy = @backingInt(dma.CHBUSY.read().BUSY);
        return (busy | enabled) & channels == 0;
    }

    pub fn no_pending(_: Registers, channels: u8, limit: clocks.Deadline) bool {
        const mask: u32 = @bitCast(hal.register_value(&dma.REQPEND, .{ .REQPEND = channels }));
        return clocks.wait(&dma.REQPEND, mask, 0, limit) or @backingInt(dma.REQPEND.read().REQPEND) & channels == 0;
    }

    pub fn barrier(_: Registers) void {
        if (@import("builtin").is_test and @import("builtin").cpu.arch != .thumb) {
            mz.cpu.dma_barrier();
        } else {
            asm volatile ("dmb" ::: .{ .memory = true });
        }
    }
};
