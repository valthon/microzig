//! Print legacy advertisements and scan responses on the board console.
const std = @import("std");
const mz = @import("microzig");
const hal = mz.hal;
const ble = hal.ble;
const host = mz.drivers.ble.host;
const console = @import("selftest.zig");

pub const microzig_options: mz.Options = .{ .hal = .{
    .radio = .{},
    .bluetooth = .{},
    .claims = &.{ hal.se.resources(), hal.radioaes.resources() },
} };
pub const panic = mz.panic;

comptime {
    mz.export_startup();
}

var observer: host.Host = undefined;
var memory: ble.Memory = .{};

pub fn main() void {
    console.reopen_console();
    scan() catch |err| {
        console.print("BLE {s}\r\n", .{@errorName(err)});
        if (ble.fault()) |reason| console.print("controller fault {any}\r\n", .{reason});
    };
    // After a fault the radio can stay on until the chip resets.
    console.flush();
    hal.time.sleep_ms(1000);
    hal.power.request_reset();
}

fn scan() !void {
    try hal.se.init();
    try ble.enable(&memory);
    observer = .init(ble.transport());
    try observer.initialize();
    observer.on_advertisement = report;
    try observer.scan(true);
    while (true) observer.poll(1000) catch |err| switch (err) {
        error.Timeout => continue,
        else => return err,
    };
}

fn report(_: ?*anyopaque, ad: *const host.Advertisement) void {
    const a = ad.address;
    const name = ad.name() orelse "";
    var printable: [31]u8 = undefined;
    for (name, 0..) |c, i| printable[i] = if (std.ascii.isPrint(c)) c else '.';
    console.print("{X:0>2}:{X:0>2}:{X:0>2}:{X:0>2}:{X:0>2}:{X:0>2} {s} RSSI {d}\r\n", .{
        a[5], a[4], a[3], a[2], a[1], a[0], printable[0..name.len], ad.rssi,
    });
}
