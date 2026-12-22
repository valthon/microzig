//! Polled DMA for ADC and timers. Request owners clear their enable bit
//! between stop and release. Both controllers share reservations with the public DMA HAL where its channels overlap.
const std = @import("std");
const microzig = @import("microzig");
const dma_hal = @import("dma.zig");
const clocks = @import("clocks.zig");
const systick = @import("systick_deadline.zig");
const hal_time = @import("time.zig");

pub const DMA2_Channel = enum(u4) {
    Ch1 = 1,
    Ch2,
    Ch3,
    Ch4,
    Ch5,
    Ch6,
    Ch7,
    Ch8,
    Ch9,
    Ch10,
    Ch11,
};

pub fn Transfer(comptime controller: enum { dma1, dma2 }, comptime channel: u4) type {
    const Names = struct {
        fn field(comptime prefix: []const u8) []const u8 {
            return std.fmt.comptimePrint("{s}{d}", .{ prefix, channel });
        }
    };

    const dma = switch (controller) {
        .dma1 => microzig.chip.peripherals.DMA1,
        .dma2 => microzig.chip.peripherals.DMA2,
    };
    const extended = controller == .dma2 and channel > 7;
    const status = if (extended) &dma.EXTEN_INTFR else &dma.INTFR;
    const clear_reg = if (extended) &dma.EXTEN_INTFCR else &dma.INTFCR;
    const cfg = &@field(dma.*, Names.field("CFGR"));
    const count = &@field(dma.*, Names.field("CNTR"));
    const paddr = &@field(dma.*, Names.field("PADDR"));
    const maddr = &@field(dma.*, Names.field("MADDR"));
    const shift: u5 = @intCast(@as(u8, channel - (if (extended) @as(u4, 8) else 1)) * 4);

    return struct {
        const Self = @This();
        const direct_channel: dma_hal.Channel = if (extended)
            undefined
        else
            @fromBackingInt(channel + @as(u4, if (controller == .dma2) 8 else 0));
        var claim: @import("claim.zig").Claim = .{};
        pub const global: u32 = 1 << shift;
        pub const complete: u32 = global << 1;
        pub const half: u32 = global << 2;
        pub const failed: u32 = global << 3;

        pub fn validate(memory: usize, len: usize, comptime size: Size) !u16 {
            const elements = dma_hal.checked_transfer_count(len) catch return error.OutOfRange;
            if (controller == .dma1)
                try @import("dma_bounds.zig").check(memory, len, @as(usize, 1) << @backingInt(size));
            return elements;
        }

        const Size = enum(u2) { halfword = 1, word = 2 };

        pub fn reserve() !void {
            if (!clocks.is_ready()) return error.ClockUnavailable;
            if (extended) try claim.acquire() else try direct_channel.reserve();
            errdefer release_reservation();
            const enabled = if (controller == .dma1)
                microzig.chip.peripherals.RCC.AHBPCENR.read().DMA1EN != 0
            else
                microzig.chip.peripherals.RCC.AHBPCENR.read().DMA2EN != 0;
            if (enabled and cfg.read().EN != 0) return error.Busy;
        }

        pub fn arm(peripheral: usize, memory: usize, len: usize, comptime size: Size, to_peripheral: bool, circular: bool) !void {
            const elements = try validate(memory, len, size);
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try reserve();
            program(peripheral, memory, elements, size, to_peripheral, circular);
        }

        pub fn program(peripheral: usize, memory: usize, elements: u16, comptime size: Size, to_peripheral: bool, circular: bool) void {
            clocks.enable_peripheral_clock(if (controller == .dma1) .DMA1 else .DMA2);
            clear(global);
            count.write(.{ .NDT = elements });
            paddr.write_raw(@intCast(peripheral));
            maddr.write_raw(@intCast(memory));
            cfg.write(.{
                .MINC = 1,
                .MSIZE = @backingInt(size),
                .PSIZE = @backingInt(size),
                .PL = 1,
                .DIR = @intFromBool(to_peripheral),
                .CIRC = @intFromBool(circular),
            });
            asm volatile ("" ::: .{ .memory = true });
            cfg.modify(.{ .EN = 1 });
            clocks.note_claim();
        }

        pub fn remaining() u16 {
            return count.read().NDT;
        }

        pub fn flags() u32 {
            return status.raw;
        }

        pub fn clear(mask: u32) void {
            clear_reg.write_raw(mask);
        }

        pub fn stop() void {
            cfg.modify(.{ .EN = 0 });
            asm volatile ("" ::: .{ .memory = true });
        }

        pub fn release() void {
            clear(global);
            release_reservation();
        }

        pub fn release_reservation() void {
            if (extended) claim.release() else direct_channel.release_peripheral();
        }

        fn ready(_: void) error{DmaTransferFailed}!bool {
            const pending = flags();
            if (pending & failed != 0) return error.DmaTransferFailed;
            return pending & complete != 0;
        }

        pub fn wait(deadline: systick.TickDeadline) error{ Timeout, DmaTransferFailed }!void {
            try hal_time.wait_until_ready({}, Self.ready, deadline, hal_time.get_ticks, null);
        }
    };
}
