//! ESP32-C6 peer for the nRF pairing gate: the XIAO ESP32-C6 build
//! (xiao_esp32_c6_selftest_ble_gate_peer) or the bare-chip build for a Super Mini.
//! The default is run 1; build with -Dble_gate_peer_central=true for run 2.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const ble = hal.radio.bluetooth;
const Host = ble.host.Host;
const central = @import("ble_gate_options").central;
const antenna = @import("antenna_options").antenna;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .logFn = hal.usb_serial_jtag.logger.log,
    .log_scope_levels = &.{ .{ .scope = .esp_radio_osi, .level = .err }, .{ .scope = .esp_radio_timer, .level = .err } },
});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .interrupt29 = ble.interrupt_handler, .interrupt30 = hal.radio.interrupt_handler, .interrupt31 = hal.rtos.interrupt_handler },
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .hal = .{
        .rtos = .{ .enable = true, .priority_bits = 5, .preempt_same_priority_tasks_on_tick = true },
        .radio = .{ .radios = .{ .wifi = false, .ble = true } },
    },
};
const clocks: hal.clocks.Config = .init_comptime(160_000_000);

comptime {
    _ = microzig.export_startup();
}

pub fn init() void {
    hal.init_sequence(clocks);
}

const peripheral_name = "MZ-GATE-C6";
const central_target = "MZ-GATE-NRF";
// Core v6.2 Vol 4 Part E §7.8.12. Intervals in 1.25 ms, timeout in 10 ms.
const parameters: ble.host.ConnectionParameters = .{
    .interval_min = 6,
    .interval_max = 6,
    .latency = 0,
    .supervision_timeout = 10,
};
// The notification counter's high bit carries the responder's Public Key hold.
const public_key_held_flag: u32 = 1 << 31;

var controller: ble.Controller = .{};
var provider: ble.SecurityProvider = .{};
var host: Host = undefined;
var links: u32 = 0;

pub fn main() !void {
    // The XIAO ESP32-C6 leaves its rf switch unpowered at reset (board antenna docs).
    if (microzig.config.has_board) {
        if (@hasDecl(microzig.board, "antenna"))
            microzig.board.antenna.apply(@field(microzig.board.antenna.Selection, @tagName(antenna)));
    }
    var heap = try microzig.Allocator.init_with_heap(160 * 1024);
    try controller.start(heap.allocator());
    host = .init(controller.transport());
    host.initialize() catch |err| stop("hci_init", err);
    try host.configure_security(.{ .crypto = provider.interface(), .io = .no_input_output });
    std.log.info("BLE gate peer ready central={}", .{central});

    while (true) {
        const result = if (central) run_central() else run_peripheral();
        result catch |err| recover(err);
    }
}

fn poll(timeout_ms: u32) ble.host.Error!void {
    host.poll(timeout_ms) catch |err| switch (err) {
        error.Timeout, error.InvalidPacket => {},
        else => return err,
    };
}

fn run_central() ble.host.Error!void {
    try host.connect_named(central_target, 5_000, parameters);
    links += 1;
    const peer = try host.discover();
    try host.start_security();
    var writes: u32 = 0;
    while (host.connection != null) {
        try poll(0);
        if (host.connection == null) break;
        var value: [4]u8 = undefined;
        std.mem.writeInt(u32, &value, writes, .little);
        host.write(peer.read_write, &value, true) catch |err| switch (err) {
            error.Disconnected => break,
            else => return err,
        };
        writes +%= 1;
    }
    // The C6 completes DH before this poll loop can dispatch the Confirm.
    std.log.info("BLE gate peer link={d} writes={d} confirm_held=false reason={?x}", .{ links, writes, host.disconnect_reason });
}

fn run_peripheral() ble.host.Error!void {
    host.advertise(peripheral_name) catch |err| stop("advertise", err);
    while (host.connection == null) poll(10) catch |err| stop("advertising_wait", err);
    links += 1;
    var held = false;
    var notifications: u32 = 0;
    while (host.connection != null) {
        try poll(0);
        if (host.connection == null) break;
        if (host.security) |*session| {
            if (session.state == .key_pair and session.held.len != 0 and session.held.bytes[0] == 0x0c)
                held = true;
        }
        if (held) host.server.?.counter |= public_key_held_flag;
        if (try host.notify()) notifications +%= 1;
    }
    std.log.info("BLE gate peer link={d} notifications={d} public_key_held={} reason={?x}", .{ links, notifications, held, host.disconnect_reason });
}

fn recover(err: ble.host.Error) void {
    if (err == error.ReceiveOverflow) stop("traffic", err);
    if (err != error.Timeout or host.connection != null)
        std.log.warn("BLE gate peer links_seen={d} error={t}", .{ links, err });
    if (host.connection != null) host.disconnect() catch |disconnect_err| {
        if (disconnect_err == error.ReceiveOverflow) stop("disconnect", disconnect_err);
        std.log.err("BLE gate peer disconnect: {t}", .{disconnect_err});
        host.initialize() catch |reset_err| stop("recovery_init", reset_err);
    };
    hal.rtos.sleep(.from_ms_at_least(20));
}

fn stop(stage: []const u8, err: ble.host.Error) noreturn {
    // ReceiveOverflow stays latched for the life of this controller. Publish
    // the terminal result without attempting another HCI operation.
    std.log.err("BLE gate peer result=FAIL stage={s} error={t} links_seen={d}", .{ stage, err, links });
    while (true) hal.rtos.sleep(.from_ms_at_least(1000));
}
