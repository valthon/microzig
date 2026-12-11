//! Tagged notification echo mode for the coexistence BLE peer.
const std = @import("std");
const coex_bench = @import("coex_bench.zig");
const microzig = @import("microzig");
const hal = microzig.hal;
const ble = hal.radio.bluetooth;
const qualification = @import("coex_qualification.zig");
const ProbeFailure = qualification.NetworkFailure;
const peer_image = @import("selftest_coex_ble_peer.zig");
const options = @import("pair_options");
const antenna = @import("antenna_options").antenna;

pub const panic = peer_image.panic;
pub const std_options = peer_image.std_options;
pub const microzig_options = peer_image.microzig_options;
pub const ble_observation = .echo_peer;
pub const init = peer_image.init;

comptime {
    _ = microzig.export_startup();
}

var controller: ble.Controller = .{};
var pending: [256]u8 = undefined;
var read_index: u8 = 0;
var write_index: u8 = 0;
var failures: [256]?ProbeFailure = @splat(null);

fn queue_echo(value: []const u8) void {
    if (value.len != 4 or std.mem.readInt(u32, value[0..4], .little) >> 8 != options.run) return;
    const next = write_index +% 1;
    if (next == read_index) {
        failures[value[0]] = .ble_echo_overflow;
        return;
    }
    pending[write_index] = value[0];
    write_index = next;
}

pub fn main() void {
    coex_bench.capture_start("selftest_coex_ble_peer", options.run);
    run() catch |err| std.log.err("COEX BLE peer FAIL error={t}", .{err});
}

fn run() !void {
    if (@hasDecl(microzig.board, "antenna"))
        microzig.board.antenna.apply(@field(microzig.board.antenna.Selection, @tagName(antenna)));
    var heap = try microzig.Allocator.init_with_heap(160 * 1024);
    try controller.start(heap.allocator());
    var observations: ble.host.Observations = .{ .on_notification = queue_echo };
    var host: ble.host.Host = .init_observing(controller.transport(), &observations);
    try host.initialize();
    var discovery: Discovery = .{};
    while (true) {
        while (read_index != write_index) : (read_index +%= 1)
            failures[pending[read_index]] = .ble_echo_disconnected;
        const peer = connect(&host, &discovery) catch |err| {
            std.log.warn("COEX BLE peer link attempt error={t}", .{err});
            hal.rtos.sleep(.from_ms(100));
            continue;
        };
        discovery.expected = discovery.observed +% 1;
        if (discovery.observed == 0) failures = @splat(null);
        while (host.connection != null) {
            for (&failures, 0..) |*failure, index| {
                const cause = failure.* orelse continue;
                const evidence = cause.encode(options.run, @intCast(index));
                host.write(peer.read_write, &evidence, true) catch |err| {
                    std.log.warn("COEX BLE peer evidence run={d} seq={d} cause={t} error={t}", .{ options.run, index, cause, err });
                    break;
                };
                failure.* = null;
            }
            if (read_index == write_index) {
                host.poll(100) catch |err| switch (err) {
                    error.Timeout => continue,
                    else => if (host.connection != null) return err else break,
                };
                continue;
            }
            const seq = pending[read_index];
            read_index +%= 1;
            const tag = [4]u8{ seq, options.run, 0, 0 };
            // FFF1 supports Write Command. The DUT's tagged echo reception
            // is the end-to-end acknowledgement.
            const sent = if (host.write(peer.read_write, &tag, true)) |_| true else |err| blk: {
                failures[seq] = if (host.connection == null) .ble_echo_disconnected else .ble_echo_write;
                std.log.warn("COEX BLE peer write seq={d} error={t}", .{ seq, err });
                break :blk false;
            };
            std.log.info("COEX run={d} direction=ble_peer seq={d} {s}", .{
                options.run, seq, if (sent) "PASS" else "FAIL",
            });
        }
    }
}

const Discovery = struct {
    expected: u8 = 0,
    observed: u8 = 0,
    advertiser: ?ble.host.Advertisement = null,
    next_name: []const u8 = "",
    reboot_name: []const u8 = "",
    advertisement: ?ble.host.Advertisement = null,
    scan_start: u64 = 0,

    fn observe(context: ?*anyopaque, ad: *const ble.host.Advertisement) void {
        const self: *Discovery = @ptrCast(@alignCast(context.?));
        if (self.advertisement != null) return;
        const at = ad.received_us orelse return;
        if (at < self.scan_start) return;
        if (self.advertiser) |known| {
            if (known.address_type != ad.address_type or !std.mem.eql(u8, &known.address, &ad.address)) return;
        }
        const name = ad.name() orelse return;
        if (std.mem.eql(u8, self.next_name, name)) {
            self.observed = self.expected;
        } else if (self.advertiser != null and std.mem.eql(u8, self.reboot_name, name)) {
            // The central can outlive a fresh boot of this DUT.
            self.observed = 0;
        } else return;
        self.advertisement = ad.*;
    }
};

fn connect(host: *ble.host.Host, scan: *Discovery) !ble.host.Peer {
    // A failed attempt can leave scanning on, and the controller can refuse
    // new scan parameters until it is off. Drain its last reports before observing.
    try host.scan(false);
    var next_name: [20]u8 = undefined;
    var reboot_name: [20]u8 = undefined;
    scan.next_name = try std.fmt.bufPrint(&next_name, "MZ-COEX-{d}-{d}", .{ options.run, scan.expected });
    scan.reboot_name = try std.fmt.bufPrint(&reboot_name, "MZ-COEX-{d}-0", .{options.run});
    scan.advertisement = null;
    host.advertisement_context = scan;
    host.on_advertisement = Discovery.observe;
    defer {
        host.on_advertisement = null;
        host.advertisement_context = null;
        scan.next_name = "";
        scan.reboot_name = "";
    }
    const Host = ble.host.Host;
    const discovery_us = qualification.ble_discovery_us(Host.advertising_interval_us, Host.scan_interval_us, Host.scan_window_us);
    const start = hal.time.get_time_since_boot().to_us();
    scan.scan_start = start;
    const cutoff = start + discovery_us;
    try host.scan(true);
    var drain: usize = ble.Controller.receive_queue_capacity;
    while (scan.advertisement == null) {
        const expired = hal.time.get_time_since_boot().to_us() >= cutoff;
        if (expired) {
            if (drain == 0) break;
            drain -= 1;
        }
        host.poll(if (expired) 0 else 50) catch |err| {
            if (err != error.Timeout) return err;
            if (expired) break;
        };
    }
    const at = if (scan.advertisement) |ad| ad.received_us else null;
    const pass = qualification.meets_deadline(start, at, discovery_us);
    try host.scan(false);
    std.log.info("COEX run={d} direction=ble_advertising seq={d} {s} discovery_us={?d} expected_seq={d}", .{
        options.run, if (scan.advertisement != null) scan.observed else scan.expected, if (pass) "PASS" else "FAIL", if (at) |received| received - start else null, scan.expected,
    });
    if (!pass) return error.AdvertisingTimeout;
    const ad = scan.advertisement.?;
    const initiation_us = qualification.ble_discovery_us(Host.advertising_interval_us, Host.initiating_scan_us, Host.initiating_scan_us);
    try host.connect_address(ad, (initiation_us + 6 * Host.max_connection_interval_us) / 1000, ble.host.ConnectionParameters.default);
    errdefer host.disconnect() catch |err| std.log.warn("COEX BLE peer disconnect error={t}", .{err});
    const peer = try host.discover();
    try host.subscribe(peer);
    scan.advertiser = ad;
    return peer;
}
