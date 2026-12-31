//! USB measurement console for the ESP32-C6 Thread border router.
const std = @import("std");
const microzig = @import("microzig");
const thread = @import("openthread");
const platform = @import("thread_wifi.zig");
const app = @import("thread_border_router.zig");
const Control = @import("thread_border_router_control.zig");
const Probe = @import("bench_openthread_wifi.zig").Probe;
const hal = microzig.hal;
const c = @import("lwip").c;
const cli = @import("openthread_console").CommandLine(thread, app.Serial);
pub const panic = app.panic;
pub const std_options = platform.std_options;
pub const esp_ieee802154_portable = app.esp_ieee802154_portable;
pub const ieee802154_enhanced = app.ieee802154_enhanced;
pub const rng_sar_entropy = app.rng_sar_entropy;
pub const microzig_options = app.microzig_options;
pub const openthread_crypto = app.openthread_crypto;
pub const init = app.init;
pub const protect = microzig.interrupt.enter_critical_section;
extern fn esp_rom_software_reset_system() callconv(.c) noreturn;

var heap: [86 * 1024]u8 align(16) = undefined;
var timer: Control.WifiTimer = .{};
pub var access_point_absent: std.atomic.Value(bool) = .init(false);
var pending_reset: ?struct { at_us: u64, loader: bool } = null;
var probe_started = false;
var dhcp_running = false;
var retry_at: u64 = 0;
var next_echo: u64 = 0;
var last_load: u32 = 0;

comptime {
    _ = platform;
}

pub fn main() void {
    app.boot(&heap, 12 * 1024, measure) catch |err| radio_fatal_error(@errorName(err));
    thread.cli.init(platform.node.instance, cli.out.reply);
    while (true) {
        // Command formatting must unwind before the next routing pass.
        if (app.process()) @call(.never_inline, cli.step, .{});
        app.idle();
    }
}

fn measure(link: bool) void {
    const now = platform.now_us();
    {
        c.LOCK_TCPIP_CORE();
        defer c.UNLOCK_TCPIP_CORE();
        if (!probe_started) {
            Probe.init() catch return;
            probe_started = true;
        }
        if (link and c.netif_is_up(&platform.netif) != 0) {
            if (!dhcp_running and now >= retry_at) {
                retry_at = now + 250_000;
                const result = c.dhcp_start(&platform.netif);
                dhcp_running = result == c.ERR_OK;
                if (result == c.ERR_MEM) _ = platform.counters.dhcp_refused.fetchAdd(1, .monotonic);
            }
        } else if (dhcp_running) {
            c.dhcp_stop(&platform.netif);
            dhcp_running = false;
            retry_at = 0;
        }
    }
    const load = Probe.load.load(.acquire);
    const period = @as(u64, load >> 16) * 1000;
    if (load != last_load) next_echo = now;
    last_load = load;
    if (link and dhcp_running and period != 0 and now >= next_echo and Probe.ready()) {
        next_echo = if (now - next_echo < period) next_echo + period else now + period;
        Probe.send(@truncate(load));
    }
}

pub fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    cli.out.print("[" ++ @tagName(scope) ++ "] " ++ level.asText() ++ " " ++ fmt ++ "\r\n", args);
}

pub fn radio_fatal(cause: thread.FatalCause) noreturn {
    if (cause == .reset_request) hal.system.restart();
    if (cause == .radio) router_stats();
    radio_fatal_error(@tagName(cause));
}

fn radio_fatal_error(reason: []const u8) noreturn {
    std.log.err("border router: {s}", .{reason});
    while (true) {
        cli.out.send();
        hal.rtos.sleep(.from_ms(10));
    }
}

pub fn router_tick(drained: bool) bool {
    const now = platform.now_us();
    if (timer.tick(now, platform.carrier.load(.acquire))) |on| platform.wanted.store(on, .release);
    if (pending_reset) |reset| {
        if (drained or now >= reset.at_us) restart(reset.loader);
        return true;
    }
    return false;
}

pub fn router_stats() void {
    var reasons = platform.node.adapter.faults.iterator();
    cli.out.print("radio faults: {d}\r\n", .{platform.node.adapter.fault_total()});
    while (reasons.next()) |reason| {
        if (reason.value.* != 0) cli.out.print("radio fault.{t}: {d}\r\n", .{ reason.key, reason.value.* });
    }
    // Each repair of a clock unit explains one `clock_stalled`.
    const repairs = hal.systimer_guard.status().repairs;
    cli.out.print("clock repairs: {d}\r\nlast connect: {d} us\r\n", .{ repairs[0] + repairs[1], platform.counters.connect_us.load(.monotonic) });
}

pub fn router_command(input: []const u8) bool {
    if (std.mem.eql(u8, input, "memory")) {
        cli.out.print("main stack: {d} of {d} bytes never used\r\nradio heap: {d} of {d} bytes free\r\nDone\r\n> ", .{
            platform.stack.untouched(), platform.stack.len(), platform.shared_heap.heap.free_heap(), heap.len,
        });
        return true;
    }
    const command = Control.parse(input) orelse return false;
    if (command == .invalid) {
        cli.out.write("Error 7: InvalidArgs\r\n> ");
        return true;
    }
    if (command == .reset_wifi_counters and !command.reset_wifi_counters) {
        cli.out.print("scan errors: {d}\r\n", .{platform.counters.scan_errors.load(.monotonic)});
        Probe.print(cli.out);
        return true;
    }
    execute(command) catch |err| {
        cli.out.print("Error 1: {s}\r\n> ", .{@errorName(err)});
        return true;
    };
    cli.out.write("Done\r\n> ");
    return true;
}

fn execute(command: Control.Command) !void {
    switch (command) {
        .invalid => unreachable,
        .status => print_router(),
        .start => try app.start(),
        .stop => app.router.stop(),
        .wifi => |request| {
            const failure = platform.failure.load(.acquire);
            if (failure != 0) return @errorFromInt(failure);
            timer.set(request);
            platform.wanted.store(request.on, .release);
        },
        .sleep => |mode| try platform.wifi.set_power_save_mode(switch (mode) {
            inline else => |tag| @field(hal.radio.wifi.PowerSaveMode, @tagName(tag)),
        }),
        .access_point => |present| access_point_absent.store(!present, .release),
        .netif => |up| {
            c.LOCK_TCPIP_CORE();
            defer c.UNLOCK_TCPIP_CORE();
            if (up) c.netif_set_up(&platform.netif) else c.netif_set_down(&platform.netif);
        },
        .load => |load| {
            if (load.bytes > Probe.max_len) return error.InvalidArgs;
            Probe.load.store(@as(u32, load.period_ms) << 16 | load.bytes, .release);
        },
        .reset_wifi_counters => Probe.reset(),
        // Let the USB response leave before the port re-enumerates.
        .restart, .loader => pending_reset = .{ .at_us = platform.now_us() + 500_000, .loader = command == .loader },
    }
}

fn restart(loader: bool) noreturn {
    if (loader) {
        // ESP32-C6 TRM v1.2 §12.10, LP_AON_SYS_CFG_REG.
        microzig.interrupt.disable_interrupts();
        microzig.chip.peripherals.LP_AON.SYS_CFG.modify(.{ .FORCE_DOWNLOAD_BOOT = 1 });
        asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
        esp_rom_software_reset_system();
    }
    hal.system.restart();
}

fn print_router() void {
    const router = &app.router;
    // out.print only appends to the bounded console ring. USB I/O happens
    // later, after releasing the lock protecting this view of the routes.
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    const record = router.backbone_record;
    const table = &router.table;
    const drops = router.drops;
    Control.print_epochs(cli.out.print, @tagName(router.phase), record.epoch, router.seen_epoch, router.stop_epoch, record.losses, record.reset_loss, router.stop_losses);
    for (table.entries[0..table.count]) |route| {
        const prefix: Control.Prefix = .{ .address = route.prefix.address, .length = route.prefix.length };
        cli.out.print("route: {f} {t} preference={d}", .{ prefix, std.meta.activeTag(route.via), route.preference });
        if (route.via == .router) cli.out.print(" via {f}", .{Control.Prefix{ .address = route.via.router, .length = 128 }});
        cli.out.write("\r\n");
    }
    cli.out.print("drop.route_table: {d}\r\n", .{table.dropped});
    inline for (comptime std.meta.fieldNames(@TypeOf(drops))) |name|
        cli.out.print("drop.{s}: {d}\r\n", .{ name, @field(drops, name) });
}
