//! No peer or external wiring; run on a C6 or H2 image-boot target.
//! The first command failure ends the test and may leave advertising enabled.
//! Reset the board before the next test.
//! Evidence: port README, "BLE bench examples".
const std = @import("std");
const microzig = @import("microzig");
const hci_event = @import("selftest_ble_hci_event.zig");
const hal = microzig.hal;
const ble_time = @import("ble_time.zig");
const ble = hal.radio.bluetooth;
const is_h2 = hal.compatibility.chip == .esp32_h2;
pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .logFn = hal.usb_serial_jtag.logger.log,
    .log_scope_levels = &.{ .{ .scope = .esp_radio_osi, .level = .err }, .{ .scope = .esp_radio_timer, .level = .err } },
});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .interrupt29 = if (is_h2) hal.radio.ble_interrupt_handler else ble.interrupt_handler, .interrupt30 = if (is_h2) null else hal.radio.interrupt_handler, .interrupt31 = hal.rtos.interrupt_handler },
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .hal = .{ .rtos = .{ .enable = true, .priority_bits = 5, .preempt_same_priority_tasks_on_tick = true, .paint_stack_byte = if (is_h2) 0xa5 else null }, .radio = .{ .radios = .{ .wifi = false, .ble = true } } },
};
const clock_config: hal.clocks.Config = .init_comptime(if (is_h2) 96_000_000 else 160_000_000);
pub fn init() void {
    hal.init_sequence(clock_config);
}
comptime {
    _ = microzig.export_startup();
}
pub fn main() !void {
    // Reserve the startup task's stack. RTOS tasks and IRQs use separate stacks.
    var heap: microzig.Allocator = try .init_with_heap(if (is_h2) 48 * 1024 else 160 * 1024);
    var controller: ble.Controller = .{};
    hal.rtos.sleep(.from_ms_at_least(1500));
    var passed: u32 = 0;
    controller.start(heap.allocator()) catch |err| {
        std.log.err("SELFTEST ble_hci init: FAIL {t}", .{err});
        done(0, 1);
    };
    // Both pinned controllers announce readiness and the initial credits with
    // an opcode-zero Command Complete (IDF v6.1.1 NimBLE ble_ll_hci_send_noop).
    check(&controller, "controller_ready", null, 0) catch done(0, 1);
    const commands = [_]struct { name: []const u8, opcode: u16, len: u8 }{
        .{ .name = "reset", .opcode = 0x0c03, .len = 1 },
        .{ .name = "local_version", .opcode = 0x1001, .len = 9 },
        .{ .name = "bd_addr", .opcode = 0x1009, .len = 7 },
        .{ .name = "le_buffer_size", .opcode = 0x2002, .len = 4 },
    };
    for (commands) |command| {
        check(&controller, command.name, &.{ @truncate(command.opcode), @truncate(command.opcode >> 8), 0 }, command.len) catch done(passed, 1);
        passed += 1;
        std.log.info("SELFTEST ble_hci {s}: PASS", .{command.name});
    }
    check_advertising(&controller) catch done(passed, 1);
    passed += 1;
    std.log.info("SELFTEST ble_hci advertising: PASS", .{});
    const pool = controller.npl_event_pool_low_water();
    std.log.info("SELFTEST ble_hci NPL event pool lowest free: {d} / {d}", .{ pool.lowest_free, pool.capacity });
    if (is_h2) {
        if (controller.stack_high_water()) |used| {
            std.log.info("SELFTEST ble_hci controller stack high-water mark: {d} / {d} bytes", .{ used.used, used.capacity });
        } else {
            std.log.err("SELFTEST ble_hci controller stack: FAIL missing task", .{});
            done(passed, 1);
        }
    }
    done(passed, 0);
}

fn done(passed: u32, failed: u32) noreturn {
    while (true) {
        std.log.info("SELFTEST ble_hci DONE pass={d} fail={d}", .{ passed, failed });
        hal.rtos.sleep(.from_ms_at_least(3000));
    }
}
fn check_advertising(controller: *ble.Controller) !void {
    // LE Set Advertising Parameters: 100 ms, ADV_NONCONN_IND, public address,
    // all three primary channels.
    try check(controller, "advertising_parameters", &.{ 0x06, 0x20, 15, 0xa0, 0, 0xa0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 7, 0 }, 1);
    // LE Set Advertising Data: one Flags AD structure, padded to 31 bytes.
    const data = .{ 0x08, 0x20, 32, 3, 2, 1, 6 } ++ @as([28]u8, @splat(0));
    try check(controller, "advertising_data", &data, 1);
    try check(controller, "advertising_enable", &.{ 0x0a, 0x20, 1, 1 }, 1);
    // Leave time for several advertising events, then probe with advertising
    // still enabled. The first RF event used to abort the H2 controller.
    hal.rtos.sleep(.from_ms_at_least(350));
    try check(controller, "advertising_probe", &.{ 0x01, 0x10, 0 }, 9);
    try check(controller, "advertising_disable", &.{ 0x0a, 0x20, 1, 0 }, 1);
}

fn check(controller: *ble.Controller, step: []const u8, command: ?[]const u8, expected_len: u8) !void {
    var receiver: EventReceiver = .{ .controller = controller };
    command_complete(&receiver, command, expected_len) catch |err| {
        if (receiver.event_code) |code| {
            std.log.err("SELFTEST ble_hci {s}: FAIL {t} event=0x{X:0>2}", .{ step, err, code });
        } else {
            std.log.err("SELFTEST ble_hci {s}: FAIL {t}", .{ step, err });
        }
        return err;
    };
}

const EventReceiver = struct {
    controller: *ble.Controller,
    packet: ble.Packet = undefined,
    event_code: ?u8 = null,

    pub fn now_us(_: *const EventReceiver) u64 {
        return ble_time.now_us();
    }

    pub fn next_event(self: *EventReceiver, timeout_ms: u32) ![]const u8 {
        self.event_code = null;
        self.packet = try self.controller.receive(timeout_ms);
        if (self.packet.kind != .event) return error.UnexpectedPacket;
        const data = self.packet.data();
        if (data.len != 0) self.event_code = data[0];
        return data;
    }
};

// Each successful check returns with a credit for the next command.
fn command_complete(receiver: *EventReceiver, command: ?[]const u8, expected_len: u8) !void {
    const opcode = if (command) |bytes| std.mem.readInt(u16, bytes[0..2], .little) else 0;
    if (command) |bytes| try receiver.controller.send_command(bytes);
    const deadline_us = ble_time.deadline_after_ms(2000);
    const data = try hci_event.wait(receiver, deadline_us, opcode, expected_len);
    if (is_h2 and opcode == 0x1009) {
        var address = data[6..12][0..6].*;
        std.mem.reverse(u8, &address);
        const expected = hal.efuse.read_mac();
        if (!std.mem.eql(u8, &address, &expected)) return error.InvalidPublicAddress;
        std.log.info("SELFTEST ble_hci BD_ADDR {X}", .{&address});
    }
}
