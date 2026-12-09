const std = @import("std");
const drivers = @import("microzig").drivers;
const settings = ot.settings;

pub const std_options: std.Options = .{ .logFn = log };

fn log(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

const ot = @import("openthread");

export fn _start() noreturn {
    // The fixture is linked only. Calling the normal package entry points
    // keeps the platform and instance lifecycle in the link.
    const io: *volatile struct { node: *Fixture, args: Fixture.Init, line: [:0]u8 } = @ptrFromInt(0x20000000);
    const node = io.node;
    node.init(io.args) catch @trap();
    if (@import("check_options").cli) {
        ot.cli.init(node.instance, write);
        ot.cli.input_line(io.line);
    }
    while (true) node.process();
}

fn write(_: []const u8) void {}

const Fixture = ot.Node(.{ .Settings = Store });

const Flash = drivers.kv_store.TestFlash(4, 4, 4096);
const Store = drivers.kv_store.Store(*Flash, settings.Key, settings.store_options(*Flash, 5, .{}));
