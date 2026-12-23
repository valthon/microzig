//! `selftest_ieee802154_timed_measure` in an image that shares the radio with
//! Wi-Fi or BLE, at 160 MHz. Each measurement is made with the other protocol
//! not started, started and idle, and active: BLE advertises, Wi-Fi scans all
//! channels again and again. Neither needs a peer of its own.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const image = @import("selftest_ieee802154_timed_measure.zig");
const timed = @import("selftest_ieee802154_timed.zig");
const stack_usage = @import("stack_usage.zig");
const options = @import("pair_options");
const microzig = bench.microzig;
const hal = bench.hal;
const radio = hal.radio;
const Load = image.Load;

pub const suite = if (options.wifi) "ieee802154_timed_measure_wifi" else "ieee802154_timed_measure_ble";
pub const label = image.label;
pub const measure = image.measure;
pub const report_launch = image.report_launch;
pub const report_len = 48 * 1024;

// No panic path may run from flash while the cache is off.
pub const panic = std.debug.no_panic;
pub const std_options = image.std_options;
pub const esp_ieee802154_portable = image.esp_ieee802154_portable;
pub const ieee802154_enhanced = image.ieee802154_enhanced;
pub const esp_ieee802154_launch_bench = image.esp_ieee802154_launch_bench;
pub const esp_ieee802154_launch_probe = image.esp_ieee802154_launch_probe;
pub const main = image.main;
pub const microzig_options: microzig.Options = .{
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .interrupts = .{
        .interrupt26 = if (options.wifi) radio.wifi_connect_154_interrupt_handler else null,
        .interrupt28 = if (options.ble) radio.bluetooth.interrupt_handler else null,
        .interrupt29 = radio.ieee802154_portable.interrupt_handler,
        .interrupt30 = radio.interrupt_handler,
        .interrupt31 = hal.rtos.interrupt_handler,
    },
    .hal = .{
        .usb_serial_jtag_log_hold_size = 0,
        .rtos = .{ .enable = true, .priority_bits = 5, .preempt_same_priority_tasks_on_tick = true, .paint_stack_byte = if (options.wifi) 0xa5 else null },
        .radio = .{ .radios = .{ .wifi = options.wifi, .ble = options.ble, .ieee802154 = true } },
    },
};
comptime {
    bench.export_startup();
}

const clock_config: hal.clocks.Config = .init_comptime(cpu_clk_hz);
pub const cpu_clk_hz = 160_000_000;

pub fn init() void {
    hal.init_sequence(clock_config);
}

var shared_storage: [112 * 1024]u8 align(16) = undefined;
var shared_heap: radio.SharedHeap = undefined;

pub fn prepare_radio() !void {
    shared_heap = try .init(&shared_storage);
    try radio.attach_shared_heap(&shared_heap);
}

pub const partner = if (options.wifi) Wifi else Ble;

const Ble = struct {
    const bluetooth = radio.bluetooth;
    var controller: bluetooth.Controller = .{};
    var host: bluetooth.host.Host = undefined;

    pub fn enter(load: Load) !void {
        switch (load) {
            .none => {},
            .idle => {
                try controller.start(timed.heap.allocator());
                current = .idle;
                host = .init(controller.transport());
                try host.initialize();
            },
            .active => {
                try host.configure_advertising("MZ-TIMED");
                try host.resume_advertising();
            },
        }
        current = load;
    }

    var current: Load = .none;

    /// A central that connects ends the advertising.
    pub fn report() !void {
        if (current == .none) return;
        while (true) host.poll(0) catch |err| switch (err) {
            error.Timeout => break,
            else => return err,
        };
        const advertising = blk: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            break :blk r_ble_ll_adv_enabled() != 0;
        };
        timed.print("RESULT {s} partner=ble advertising={}", .{ label(), advertising });
        if (advertising != (current == .active)) return error.WrongLoad;
    }

    pub fn leave() !void {
        if (current == .none) return;
        if (current == .active) try host.stop_advertising();
        current = .none;
        try controller.stop_for_coex();
    }

    // The C6 archive supplies the controller query declared in the ESP-IDF
    // NimBLE controller/ble_ll_adv.h (with the vendor's r_ prefix).
    extern fn r_ble_ll_adv_enabled() u8;
};

const Wifi = struct {
    var wifi: radio.wifi.Wifi = .{};
    var current: Load = .none;
    var scanner: ?*hal.rtos.Task = null;
    var stopping: std.atomic.Value(bool) = .init(false);
    var scans: std.atomic.Value(u32) = .init(0);
    var failed: std.atomic.Value(u32) = .init(0);
    var scans_before: u32 = 0;

    pub fn enter(load: Load) !void {
        switch (load) {
            .none => {},
            .idle => {
                try wifi.init(timed.heap.allocator(), .{});
                current = .idle;
                // Never joined.
                try wifi.apply(.{ .sta = .{ .ssid = "MZ-TIMED" } });
                try wifi.start();
            },
            .active => scanner = try hal.rtos.spawn(timed.heap.allocator(), scan, .{}, .{ .name = "scan", .priority = @fromBackingInt(2), .stack_size = 8192 }),
        }
        current = load;
        scans_before = scans.load(.monotonic);
    }

    fn scan() void {
        while (!stopping.load(.acquire)) {
            if (scan_once()) {
                _ = scans.fetchAdd(1, .monotonic);
            } else |_| _ = failed.fetchAdd(1, .monotonic);
            hal.rtos.sleep(.from_ms(20));
        }
    }

    fn scan_once() !void {
        const found = try wifi.scan(.{ .type = .{ .active = .{ .min = .from_ms(20), .max = .from_ms(40) } } });
        try found.deinit();
    }

    pub fn report() !void {
        if (current == .none) return;
        const made = scans.load(.monotonic) - scans_before;
        timed.print("RESULT {s} partner=wifi scans={d} failed_scans={d}", .{ label(), made, failed.load(.monotonic) });
        if ((made != 0) != (current == .active)) return error.WrongLoad;
    }

    pub fn leave() !void {
        if (current == .none) return;
        if (scanner) |task| {
            stopping.store(true, .release);
            hal.rtos.join(task);
            timed.session.judge_stack("stack_scan", .{ .size = task.stack.len, .free = stack_usage.task_untouched(task) });
            hal.rtos.free_exited_task(timed.heap.allocator(), task);
            scanner = null;
        }
        current = .none;
        try wifi.deinit();
    }
};
