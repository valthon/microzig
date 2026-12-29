//! The central for `thread_ble_commissioning.zig`, which needs nobody at it: it finds the node, pairs,
//! gives it the dataset of the build options, stays connected and reads the node's state at a steady
//! rate. It connects again whenever the link ends. The README describes the options and the log.
const std = @import("std");
const microzig = @import("microzig");
const ble_time = @import("ble_time.zig");
const protocol = @import("thread_commissioning_protocol.zig");
const options = @import("commissioner_options");

const hal = microzig.hal;
const rtos = hal.rtos;
const ble = hal.radio.bluetooth;
const is_h2 = hal.compatibility.chip == .esp32_h2;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .logFn = hal.usb_serial_jtag.logger.log,
    .log_scope_levels = &.{ .{ .scope = .esp_radio_osi, .level = .err }, .{ .scope = .esp_radio_timer, .level = .err } },
});
pub const microzig_options: microzig.Options = .{
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .interrupts = .{
        .interrupt29 = if (is_h2) hal.radio.ble_interrupt_handler else ble.interrupt_handler,
        .interrupt30 = if (is_h2) null else hal.radio.interrupt_handler,
        .interrupt31 = rtos.interrupt_handler,
    },
    .hal = .{
        .rtos = .{ .enable = true, .priority_bits = 5, .preempt_same_priority_tasks_on_tick = true },
        .radio = .{ .radios = .{ .wifi = false, .ble = true } },
    },
};

const clock_config: hal.clocks.Config = .init_comptime(if (is_h2) 96_000_000 else 160_000_000);

pub fn init() void {
    hal.init_sequence(clock_config);
}

comptime {
    _ = microzig.export_startup();
}

const connect_timeout_ms = 10_000;
/// Longer than a peer's scheduling hiccup, so that a link that failed is not at once tried again.
const retry_delay_ms = 1000;
const print_period_us = 5 * std.time.us_per_s;
/// Insufficient Encryption, Core v6.2 Vol 3 Part F §3.4.1.1.
const insufficient_encryption = 0x0f;

var controller: ble.Controller = .{};
var provider: ble.SecurityProvider = .{};
var host: ble.host.Host = undefined;

pub fn main() !void {
    if (microzig.config.has_board and @hasDecl(microzig.board, "antenna")) {
        const antenna = @import("antenna_options").antenna;
        microzig.board.antenna.apply(@field(microzig.board.antenna.Selection, @tagName(antenna)));
    }
    var heap: microzig.Allocator = try .init_with_heap(if (is_h2) 48 * 1024 else 160 * 1024);
    try controller.start(heap.allocator());
    host = .init(controller.transport());
    try host.initialize();
    const crypto = provider.interface();
    var irk: [16]u8 = undefined;
    try crypto.random(&irk);
    try host.configure_security(.{ .crypto = crypto, .irk = irk, .io = .no_input_output });
    std.log.info("looking for {s}", .{protocol.device_name});

    var commissioner: Commissioner = .{};
    while (true) {
        commissioner.run_session() catch |err| try commissioner.end_session(err);
        commissioner.print();
        rtos.sleep(.from_ms_at_least(retry_delay_ms));
    }
}

const Commissioner = struct {
    /// Links that were established, and those that ended other than by `options.reconnect_s`.
    connections: u32 = 0,
    losses: u32 = 0,
    /// Times that the node was not found, or did not answer the connection request.
    misses: u32 = 0,
    /// Datasets the node took, and those it refused.
    datasets: u32 = 0,
    refusals: u32 = 0,
    /// Writes that the node should have refused and did not, or refused with another error.
    unprotected: u32 = 0,
    pings: u32 = 0,
    /// Since the last line.
    slowest_ping_us: u64 = 0,
    notifications: u32 = 0,
    /// Those of this connection that are counted and shown.
    seen_notifications: u32 = 0,
    status: ?protocol.Status = null,
    next_print_us: u64 = 0,

    fn run_session(self: *Commissioner) !void {
        host.disconnect_reason = null;
        try host.connect_named(protocol.device_name, connect_timeout_ms, .default);
        self.connections +%= 1;
        const started_us = ble_time.now_us();
        const node = try host.discover();
        // A chunk that no dataset starts with, so that a node that takes it by mistake keeps its network.
        const stray = [_]u8{ 1, 0 };
        try self.expect_refusal(node, &stray, insufficient_encryption);
        try host.secure();
        try host.subscribe(node);
        try self.expect_refusal(node, &stray, protocol.att_error(error.OutOfSequence));
        try self.send_dataset(node, self.next_dataset());

        self.seen_notifications = 0;
        var next_ping_us = ble_time.now_us();
        while (true) {
            try self.show_notification();
            const now_us = ble_time.now_us();
            if (now_us >= self.next_print_us) self.print();
            if (options.reconnect_s != 0 and now_us - started_us >= @as(u64, options.reconnect_s) * std.time.us_per_s) {
                try host.disconnect();
                std.log.info("disconnected as asked, reason={?x}", .{host.disconnect_reason});
                return;
            }
            if (now_us >= next_ping_us) {
                next_ping_us = now_us + @as(u64, options.ping_ms) * std.time.us_per_ms;
                try self.ping(node);
                continue;
            }
            const wait_ms = @min(10, (next_ping_us - now_us) / std.time.us_per_ms + 1);
            host.poll(@intCast(wait_ms)) catch |err| switch (err) {
                error.Timeout, error.InvalidPacket => {}, // Idle, or a packet the host skipped.
                else => return err,
            };
            if (host.connection == null) return error.Disconnected;
        }
    }

    /// Say why the link ended, and leave none behind. An error of the controller itself is returned.
    fn end_session(self: *Commissioner, err: anyerror) !void {
        switch (err) {
            error.ControllerReset, error.HardwareError, error.TransportFailed, error.ReceiveOverflow, error.NotEnabled => return err,
            else => {},
        }
        if (host.connection != null) host.disconnect() catch |disconnect_err| switch (disconnect_err) {
            error.Disconnected, error.NoConnection => {},
            else => return disconnect_err,
        };
        const linked = host.disconnect_reason != null;
        if (linked) self.losses +%= 1 else self.misses +%= 1;
        std.log.warn("{s}: {t} reason={?x} att={x} hci={x}", .{
            if (linked) "link lost" else "not connected", err, host.disconnect_reason, host.last_att_error, host.last_hci_status,
        });
    }

    /// With two datasets the connections take turns, so each one moves the node to the other network.
    fn next_dataset(self: *const Commissioner) []const u8 {
        const second = options.second_dataset.len != 0 and self.connections % 2 == 0;
        return if (second) options.second_dataset else options.dataset;
    }

    fn send_dataset(self: *Commissioner, node: ble.host.Peer, dataset: []const u8) !void {
        var chunks: protocol.Chunks = .init(dataset);
        var buffer: [protocol.value_len]u8 = undefined;
        while (chunks.next(&buffer)) |chunk| host.write(node.read_write, chunk, false) catch |err| {
            if (err != error.AttError) return err;
            self.refusals +%= 1;
            std.log.err("dataset refused at byte {d}, att={x}", .{ chunks.sent, host.last_att_error });
            return;
        };
        self.datasets +%= 1;
        std.log.info("dataset of {d} bytes sent", .{dataset.len});
    }

    fn expect_refusal(self: *Commissioner, node: ble.host.Peer, chunk: []const u8, code: u8) !void {
        if (host.write(node.read_write, chunk, false)) |_| {
            self.unprotected +%= 1;
            std.log.err("a write was taken instead of refused with att={x}", .{code});
        } else |err| {
            if (err != error.AttError) return err;
            if (host.last_att_error == code) return;
            self.unprotected +%= 1;
            std.log.err("a write was refused with att={x} instead of {x}", .{ host.last_att_error, code });
        }
    }

    fn ping(self: *Commissioner, node: ble.host.Peer) !void {
        var value: [protocol.value_len]u8 = undefined;
        const started_us = ble_time.now_us();
        const len = try host.read(node.notify, &value);
        self.slowest_ping_us = @max(self.slowest_ping_us, ble_time.now_us() - started_us);
        self.pings +%= 1;
        // One that arrived during the read is older than the answer.
        try self.show_notification();
        try self.show(value[0..len]);
    }

    fn show_notification(self: *Commissioner) !void {
        if (host.notifications == self.seen_notifications) return;
        self.notifications +%= host.notifications -% self.seen_notifications;
        self.seen_notifications = host.notifications;
        try self.show(host.notification[0..host.notification_len]);
    }

    fn show(self: *Commissioner, value: []const u8) !void {
        const status = try protocol.Status.decode(value);
        if (self.status) |last| if (std.meta.eql(last, status)) return;
        self.status = status;
        std.log.info("node: state={t} rloc16={x:0>4} failure={t} datasets={d}", .{ status.state, status.rloc16, status.failure, status.datasets });
    }

    fn print(self: *Commissioner) void {
        const now_us = ble_time.now_us();
        self.next_print_us = now_us + print_period_us;
        std.log.info("STATUS s={d} link={s} connections={d} losses={d} misses={d} datasets={d} refusals={d} unprotected={d} pings={d} slowest_ping_us={d} notifications={d}", .{
            now_us / std.time.us_per_s,
            if (host.connection != null) "up" else "down",
            self.connections,
            self.losses,
            self.misses,
            self.datasets,
            self.refusals,
            self.unprotected,
            self.pings,
            self.slowest_ping_us,
            self.notifications,
        });
        self.slowest_ping_us = 0;
    }
};
