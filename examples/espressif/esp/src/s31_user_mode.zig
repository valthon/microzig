const std = @import("std");
const microzig = @import("microzig");
const timer = @import("s31_user/timer.zig");
const usb = microzig.hal.usb_serial_jtag;
const mmu = microzig.hal.mmu;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = usb.logger.log });
pub const microzig_options: microzig.Options = .{
    .hal = .{ .usb_serial_jtag_log_interrupt = null },
    .interrupts = .{ .interrupt8 = .{ .c = timer.handler } },
};
comptime {
    microzig.export_startup();
}

const image: [4096]u8 align(4096) linksection(".text.s31_user_image") = @embedFile("user_image").*;
const user_entry = 0x1000_0000;
const user_data = 0x1001_0000;

var tables: [2][2]mmu.sv32.Table = undefined;
var pages: [2][4096]u8 align(4096) = @splat(@splat(0));

fn enter(space: *mmu.AddressSpace, context: *mmu.Context) !mmu.Trap {
    while (true) {
        const trap = try mmu.run(space, context);
        if (trap != .interrupt or timer.caused_trap(context.cause) and timer.expiries.load(.acquire) != 0) return trap;
    }
}

fn demo() !void {
    var spaces: [2]mmu.AddressSpace = undefined;
    var contexts: [2]mmu.Context = @splat(.init(user_entry, user_data + 4096));
    for (&spaces, &contexts, 0..) |*space, *context, i| {
        @memset(&pages[i], 0);
        pages[i][0] = @intCast(i);
        space.* = try .init(&tables[i]);
        try space.map(user_entry, @intFromPtr(&image), image.len, .read_execute);
        try space.map(user_data, @intFromPtr(&pages[i]), pages[i].len, .read_write);
        if (try enter(space, context) != .ecall) return error.ExpectedEcall;
        std.log.info("instance {d} at 0x{x}: counter={d}", .{ i, user_entry, pages[i][0] });
        context.skip_ecall();
    }

    switch (try enter(&spaces[1], &contexts[1])) {
        .page_fault => |fault| std.log.info("instance 1: {s} page fault at 0x{x}, pc=0x{x}", .{
            @tagName(fault.access), fault.address, contexts[1].pc,
        }),
        else => return error.ExpectedPageFault,
    }

    {
        timer.arm(2_000);
        defer timer.stop();
        if (try enter(&spaces[0], &contexts[0]) != .interrupt) return error.ExpectedTimerInterrupt;
    }
    std.log.info("instance 0 stopped by timer interrupt", .{});
}

pub fn main() void {
    usb.init() catch |err| @panic(@errorName(err));
    mmu.init();
    timer.init();
    microzig.cpu.interrupt.enable_interrupts();
    while (true) {
        demo() catch |err| @panic(@errorName(err));
        microzig.hal.time.sleep_ms(2_000);
    }
}
