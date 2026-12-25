//! Private SPI DMA sequencing (EFR32xG24 RM §§25.3–5, 25.7).
const mz = @import("microzig");
const hal = mz.hal;
const dma = mz.chip.peripherals.LDMA;
const xbar = mz.chip.peripherals.LDMAXBAR;
const clocks = hal.clocks;

pub const Error = error{ DmaFault, Timeout, FifoFault };
pub const rx: u8 = 1;
pub const tx: u8 = 2;
pub const pair = rx | tx;
pub const Request = enum(u6) { none = 0, usart0 = 4, eusart0 = 15, eusart1 = 16 };
pub const Descriptor = struct {
    src: usize,
    dst: usize,
    count: u11,
    request: Request = .none,
    word: bool = false,
    tx: bool = false,
};

pub fn init() void {
    clocks.enable(.ldma);
    dma.EN.write(hal.register_value(&dma.EN, .{ .EN = 1 }));
    dma.CTRL.write(hal.register_value(&dma.CTRL, .{ .NUMFIXED = 2 }));
    dma.IEN.write(hal.register_value(&dma.IEN, .{}));
    // Establish the same detached state when entering from earlier firmware.
    stop(Registers{}, pair, clocks.cpu_deadline(1000)) catch {};
}

pub fn prepare(io: anytype, channels: u8, descriptors: []const Descriptor, limit: anytype) error{Timeout}!void {
    if (limit.expired()) return error.Timeout;
    io.block(channels);
    io.clear_requests(channels);
    io.clear_flags(channels);
    for (descriptors, 0..) |descriptor, channel| io.install(channel, descriptor);
    io.barrier();
    for (descriptors, 0..) |descriptor, channel| io.select(channel, descriptor.request, descriptor.tx);
    if (limit.expired()) return error.Timeout;
    io.enable(channels);
}

pub fn admit_pair(io: anytype, limit: anytype) error{Timeout}!void {
    if (limit.expired()) return error.Timeout;
    io.admit(rx);
    if (limit.expired()) return error.Timeout;
    io.admit(tx);
}

pub fn wait(io: anytype, serial: anytype, channels: u8, limit: anytype) Error!void {
    for (0..@max(limit.budget, 1)) |_| {
        const sample = io.flags();
        if (sample.fault) return error.DmaFault;
        if (serial.fault()) return error.FifoFault;
        if (sample.done & channels == channels) return;
        if (limit.expired()) break;
    }
    return error.Timeout;
}

pub fn stop(io: Registers, channels: u8, limit: clocks.Deadline) error{DmaFault}!void {
    io.block(channels);
    io.disable(channels);
    if (!io.idle(channels, limit)) hal.power.request_reset();
    for (0..2) |channel| {
        if (channels & (@as(u8, 1) << @intCast(channel)) != 0)
            io.select(channel, .none, false);
    }
    const sample = io.flags();
    io.clear_flags(channels);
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

    pub fn software_request(_: Registers) void {
        dma.SWREQ.write(hal.register_value(&dma.SWREQ, .{ .SWREQ = rx }));
    }

    pub fn clear_flags(_: Registers, channels: u8) void {
        hal.write_alias(&dma.CHDONE, .clear, @bitCast(hal.register_value(&dma.CHDONE, .{
            .CHDONE0 = channels & rx,
            .CHDONE1 = channels >> 1 & 1,
        })));
        hal.write_alias(&dma.IF, .clear, @bitCast(hal.register_value(&dma.IF, .{
            .DONE0 = channels & rx,
            .DONE1 = channels >> 1 & 1,
            .ERROR = 1,
        })));
    }

    pub fn flags(_: Registers) Flags {
        const value = dma.IF.read();
        return .{
            .done = @as(u8, @backingInt(value.DONE0)) | (@as(u8, @backingInt(value.DONE1)) << 1),
            .fault = @backingInt(value.ERROR) != 0,
        };
    }

    pub fn select(_: Registers, channel: usize, request: Request, transmit: bool) void {
        const reg = &xbar.CH[channel].REQSEL;
        // SOURCESEL and SIGSEL encodings are in RM §25.5.
        reg.write(hal.register_value(reg, .{
            .SOURCESEL = @backingInt(request),
            .SIGSEL = if (!transmit) 0 else if (request == .usart0) 2 else @as(u4, 1),
        }));
    }

    pub fn install(_: Registers, channel: usize, desc: Descriptor) void {
        const reg = &dma.CH[channel];
        const peripheral = desc.request != .none;
        reg.CFG.write(hal.register_value(&reg.CFG, .{}));
        reg.LOOP.write(hal.register_value(&reg.LOOP, .{}));
        const Control = @TypeOf(reg.CTRL.read());
        reg.CTRL.write(hal.register_value(&reg.CTRL, .{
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
        }));
        reg.SRC.write(hal.register_value(&reg.SRC, .{ .SRCADDR = desc.src }));
        reg.DST.write(hal.register_value(&reg.DST, .{ .DSTADDR = desc.dst }));
        reg.LINK.write(hal.register_value(&reg.LINK, .{}));
    }

    pub fn idle(_: Registers, channels: u8, limit: clocks.Deadline) bool {
        for (0..@max(limit.budget, 1)) |_| {
            const enabled = @backingInt(dma.CHSTATUS.read().CHSTATUS);
            const busy = @backingInt(dma.CHBUSY.read().BUSY);
            if ((busy | enabled) & channels == 0) return true;
            if (limit.expired()) break;
        }
        return false;
    }

    pub fn no_pending(_: Registers, channels: u8, limit: clocks.Deadline) bool {
        const mask: u32 = @bitCast(hal.register_value(&dma.REQPEND, .{ .REQPEND = channels }));
        return clocks.wait(&dma.REQPEND, mask, 0, limit);
    }

    pub fn barrier(_: Registers) void {
        if (@import("builtin").is_test and @import("builtin").cpu.arch != .thumb) {
            mz.cpu.dma_barrier();
        } else {
            asm volatile ("dmb" ::: .{ .memory = true });
        }
    }
};
