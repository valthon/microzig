const std = @import("std");
const Rcp = @import("openthread").Rcp;

pub const std_options: std.Options = .{ .logFn = log };

fn log(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

export fn _start() noreturn {
    const io: *volatile struct { rcp: *Rcp, args: Rcp.Init } = @ptrFromInt(0x20000000);
    const rcp = io.rcp;
    rcp.init(io.args) catch @trap();
    while (true) rcp.process();
}
