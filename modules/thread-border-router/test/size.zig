//! Compile-only fixture. Both variants use one FTD and the same lwIP backbone.
const std = @import("std");
const ot = @import("openthread");
const c = @import("lwip").c;
const kv = @import("microzig").drivers.kv_store;
const Flash = kv.TestFlash(4, 4, 4096);
const Store = kv.Store(*Flash, ot.settings.Key, ot.settings.store_options(*Flash, 5, .{}));
const Node = ot.Node(.{ .Settings = Store });

pub const std_options: std.Options = .{ .logFn = log };
fn log(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

var backbone: c.netif = undefined;
var node: Node = undefined;

export fn fixture_output(_: [*c]c.netif, _: [*c]c.pbuf) callconv(.c) c.err_t {
    return c.ERR_OK;
}

fn lan_init(netif: [*c]c.netif) callconv(.c) c.err_t {
    netif.*.hwaddr_len = 6;
    netif.*.hwaddr = .{ 2, 0, 0, 0, 0, 1 };
    netif.*.mtu = 1500;
    netif.*.flags = c.NETIF_FLAG_MLD6;
    netif.*.output_ip6 = c.ethip6_output;
    netif.*.linkoutput = fixture_output;
    return c.ERR_OK;
}

export fn lwip_rand() u32 {
    return @as(*volatile u32, @ptrFromInt(0x20001000)).*;
}

export fn lwip_sys_now() u32 {
    return @as(*volatile u32, @ptrFromInt(0x20001004)).*;
}

fn clock(_: ?*anyopaque) u64 {
    return lwip_sys_now();
}

fn no_op(_: ?*anyopaque) void {}

export fn _start() noreturn {
    const args: *volatile Node.Init = @ptrFromInt(0x20000000);
    node.init(args.*) catch @trap();
    c.lwip_init();
    if (c.netif_add_noaddr(&backbone, null, lan_init, c.ip6_input) == null) @trap();
    c.netif_set_default(&backbone);
    c.netif_create_ip6_linklocal_address(&backbone, 1);
    c.netif_set_up(&backbone);
    c.netif_set_link_up(&backbone);
    if (ot.border_router_enabled) {
        const Storage = struct {
            var border: @import("router").BorderRouter = undefined;
        };
        Storage.border.init(node.instance, &backbone, .{ .lock = no_op, .unlock = no_op, .wake = no_op, .now_ms = clock }) catch @trap();
        Storage.border.start() catch @trap();
        while (true) {
            node.process();
            c.sys_check_timeouts();
            Storage.border.process() catch @trap();
            if (lwip_sys_now() == 17) Storage.border.stop();
        }
    } else {
        if (ot.c.otIp6SetEnabled(node.instance, true) != ot.c.OT_ERROR_NONE) @trap();
        if (ot.c.otThreadSetEnabled(node.instance, true) != ot.c.OT_ERROR_NONE) @trap();
        while (true) {
            node.process();
            c.sys_check_timeouts();
        }
    }
}

export fn thread_fixture_assert(_: [*:0]const u8) noreturn {
    @trap();
}
