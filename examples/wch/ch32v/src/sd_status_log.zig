const std = @import("std");
const Host = @import("microzig").hal.sdio.Host;

pub fn report(comptime scope: @TypeOf(.enum_literal), flags: Host.Flags) void {
    const log = std.log.scoped(scope);
    log.err("Latest SDIO command {x:0>8}, data {x:0>8}, DMA2 {x:0>8}", .{
        flags.command, flags.data, flags.dma,
    });
    if (flags.first_fault) |fault| {
        log.err("First SDIO {t} fault STA {x:0>8}, DMA2 {x:0>8}", .{ fault.path, fault.sta, fault.dma });
    } else {
        log.err("No SDIO hardware fault sampled", .{});
    }
}
