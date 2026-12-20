const std = @import("std");
const hal = @import("microzig").hal;
const root = @import("root");
const dormant = @import("low_power_selftest_dormant.zig");
const timer = hal.system_timer.num(0);
const wake_pin = hal.gpio.num(16);
const mark_pin = hal.gpio.num(17);
const edges: hal.gpio.IRQ_Events = .{ .rise = 1, .fall = 1 };
var active = false;
var writes: u32 = 0;
var entry_us: u64 = 0;
var wake_us: ?u64 = null;
var wake_latched = false;
var checked_id: ?u64 = null;
var last_run_id: ?u64 = null;

fn setup_pins() void {
    // Pico 2 W companion wiring; RP2350 §9.5 describes the pad edge latches.
    wake_pin.set_function(.sio);
    wake_pin.set_direction(.in);
    wake_pin.set_input_enabled(true);
    wake_pin.set_pull(.disabled);
    mark_pin.set_function(.sio);
    mark_pin.put(0);
    mark_pin.set_direction(.out);
}

pub fn command(line: []const u8) void {
    var parts = std.mem.splitScalar(u8, line, ' ');
    const verb = parts.next().?;
    const id = std.fmt.parseInt(u64, parts.next() orelse return, 10) catch return;
    if (parts.next() != null) return;
    if (std.mem.eql(u8, verb, "xosc-strobe-check")) {
        if (last_run_id == id) return;
        setup_pins();
        mark_pin.put(1);
        root.service_usb(10_000);
        mark_pin.put(0);
        checked_id = id;
    } else if (std.mem.eql(u8, verb, "xosc-run")) {
        if (last_run_id == id or checked_id != id) {
            report(id, 0, 0, 0, 0, 0);
            return;
        }
        last_run_id = id;
        checked_id = null;
        run(id);
    }
}

pub fn mark_entry() void {
    if (!active) return;
    entry_us = timer.read();
    writes += 1;
    mark_pin.put(1);
}

pub fn mark_wake() void {
    if (!active) return;
    mark_pin.put(0);
    wake_us = timer.read();
    wake_latched = hal.gpio.wake_event_pending(wake_pin, .{ .rise = 1 });
}

fn report(id: u64, count: u32, mask: u48, elapsed: u64, restore: u64, budget: u32) void {
    root.log("INFO XOSC id={} dormant_writes={} gpio={x} timer_us={} restore_us={} guard_budget_us={}", .{
        id, count, mask, elapsed, restore, budget,
    });
}

fn run(id: u64) void {
    writes = 0;
    wake_us = null;
    wake_latched = false;
    var mask: u48 = 0;
    var restore: u64 = 0;
    var budget: u32 = 0;
    defer report(id, writes, mask, if (wake_us) |end| end - entry_us else 0, restore, budget);
    defer root.end_case();
    enter(id, &mask, &restore, &budget) catch |err|
        root.log("INFO XOSC error={s} id={}", .{ @errorName(err), id });
}

fn enter(id: u64, mask: *u48, restore: *u64, budget: *u32) !void {
    try root.begin_case("xosc_companion", false);
    try root.ensure_core1_parked();
    setup_pins();
    if (wake_pin.read() != 0) return error.WakePinHigh;
    hal.gpio.clear_wake_edges(wake_pin, edges);
    defer hal.gpio.clear_wake_edges(wake_pin, edges);
    root.log("INFO XOSC READY id={}", .{id});
    const deadline = timer.read() + 1_000_000;
    while (!(hal.gpio.wake_event_pending(wake_pin, .{ .rise = 1 }) and
        hal.gpio.wake_event_pending(wake_pin, .{ .fall = 1 }) and wake_pin.read() == 0))
    {
        if (timer.read() >= deadline) return error.PreflightTimeout;
    }
    hal.gpio.clear_wake_edges(wake_pin, edges);
    root.log("INFO XOSC baseline id={} gpio16={}", .{ id, wake_pin.read() });
    root.usb_down();
    defer mark_pin.put(0);
    active = true;
    const pins = [_]hal.low_power.GPIO_Wake{.{ .pin = wake_pin, .events = .{ .rise = 1 } }};
    const wake = hal.low_power.dormant(.{ .gpio = &pins }, .xosc, .{});
    active = false;
    if (wake) |outcome| {
        if (wake_latched and !outcome.unknown and !outcome.gpio_unknown) mask.* = outcome.gpio;
        restore.* = dormant.guard_restore_us();
        budget.* = dormant.guard_budget_us();
    } else |err| {
        if (err == error.Timeout) try hal.low_power.retry_restore();
    }
    try root.usb_up();
    if (wake) |outcome| {
        root.log("INFO XOSC aon_ms={any} id={}", .{ outcome.slept_ms, id });
    } else |err| return err;
}
