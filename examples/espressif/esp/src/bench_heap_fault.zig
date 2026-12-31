//! Radio heap exhaustion bench (docs/design/esp-radio.md, "Test plan"). The
//! radio allocators get a slice of the image's `.heap` region, and the root's
//! `esp_radio_heap_fault` fails the first allocation at one blob slot. The
//! slot's production failure handling then stops the radio, and the fail-stop
//! repeats `PASS <step>; heap fault <site> fired in task <name>` and the
//! exhaustion line once a second on UART0 and USB Serial/JTAG. If the radio
//! does not stop, the image repeats a FAIL line that says whether the fault
//! fired and what the radio start returned. No peer or wiring; run from a
//! fresh boot.
const std = @import("std");
const microzig = @import("microzig");
const options = @import("heap_fault_options");
const hal = microzig.hal;
const radio = hal.radio;
const rtos = hal.rtos;
const ble = radio.bluetooth;
const is_h2 = hal.compatibility.chip == .esp32_h2;
const wifi_image = std.mem.eql(u8, options.radios, "wifi");
const ble_image = std.mem.eql(u8, options.radios, "ble");
const triple = std.mem.eql(u8, options.radios, "triple");

// The fail-stop prints from RAM; no flash-backed panic logger.
pub const panic = std.debug.no_panic;
pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .logFn = hal.usb_serial_jtag.logger.log,
    .log_scope_levels = &.{ .{ .scope = .esp_radio_osi, .level = .err }, .{ .scope = .esp_radio_timer, .level = .err } },
});

pub const esp_radio_heap_fault: radio.HeapFaultSite = @field(radio.HeapFaultSite, options.site);
pub const esp_coex_expected_fatal: ?[]const u8 = switch (esp_radio_heap_fault) {
    .timer_setfn => "radio timer_setfn: out of memory",
    .npl_eventq_init => "BLE NPL allocation failed",
    .blob_malloc => "radio heap allocation failed",
};
pub var esp_coex_fault_reached = false;
pub const esp_ieee802154_portable = if (triple) radio.Portable802154{ .wake = .cpu_interrupt_1 } else {};

pub const microzig_options: microzig.Options = .{
    .interrupts = .{
        .interrupt26 = if (triple) radio.wifi_connect_154_interrupt_handler else null,
        .interrupt28 = if (triple) ble.interrupt_handler else null,
        .interrupt29 = if (triple)
            radio.ieee802154_portable.interrupt_handler
        else if (ble_image)
            (if (is_h2) radio.ble_interrupt_handler else ble.interrupt_handler)
        else
            null,
        .interrupt30 = if (is_h2) null else radio.interrupt_handler,
        .interrupt31 = rtos.interrupt_handler,
    },
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .hal = .{
        .rtos = .{ .enable = true, .priority_bits = 5, .preempt_same_priority_tasks_on_tick = true },
        .radio = .{
            .radios = if (wifi_image)
                .{}
            else if (ble_image)
                .{ .wifi = false, .ble = true }
            else
                .{ .wifi = true, .ble = true, .ieee802154 = true },
            .fail_stop_on_allocation_failure = options.fail_stop,
        },
    },
};

comptime {
    _ = microzig.export_startup();
}

const clock_config: hal.clocks.Config = .init_comptime(if (is_h2) 96_000_000 else 160_000_000);

pub fn init() void {
    hal.init_sequence(clock_config);
}

/// Bytes of `.heap` left to the startup task's stack.
const stack_reserve = 24 * 1024;
/// The triple's shared radio heap, as in the coexistence self-tests.
const shared_heap_bytes = 110 * 1024;
var shared_heap: radio.SharedHeap = undefined;
var controller: ble.Controller = .{};
var wifi: radio.wifi.Wifi = .{};
var ieee802154: if (triple) radio.ieee802154_portable.Radio else void = if (triple) .{} else {};
/// The channel the triple's 802.15.4 radio receives on; no peer transmits.
const ieee802154_channel = 25;

pub fn main() void {
    // Leave the capture host time to open the port after reset.
    rtos.sleep(.from_ms_at_least(1500));
    std.log.info("HEAPFAULT start site={s} radios={s}", .{ options.site, options.radios });
    const failure: ?anyerror = if (run()) null else |err| err;
    while (true) {
        const record = radio.heap_exhaustion();
        const landing = if (esp_coex_fault_reached) "fired without a stop" else "never fired";
        if (failure) |err| {
            std.log.err("FAIL heap fault {s} {s}: radio start returned {t} count={d}", .{ options.site, landing, err, record.count });
        } else {
            std.log.err("FAIL heap fault {s} {s}: radio start succeeded count={d}", .{ options.site, landing, record.count });
        }
        rtos.sleep(.from_ms_at_least(1000));
    }
}

fn run() !void {
    const region = microzig.Allocator.heap(stack_reserve);
    if (triple) {
        const start = std.mem.alignForward(usize, @intFromPtr(region.ptr), 16) - @intFromPtr(region.ptr);
        shared_heap = try .init(region[start..][0..shared_heap_bytes]);
        try radio.attach_shared_heap(&shared_heap);
        const gpa = shared_heap.heap.allocator();
        // 802.15.4, then Wi-Fi, then BLE: the NPL fault lands with the other
        // two radios running, and the timer fault on the first registration
        // the Wi-Fi blob makes. 802.15.4 registers only the HAL's PHY
        // tracking timer, which is not a fault site.
        try ieee802154.init(gpa);
        const link = ieee802154.ieee802154_radio();
        try link.enable();
        try link.receive(ieee802154_channel);
        try start_wifi(gpa);
        try controller.start(gpa);
    } else {
        var heap: microzig.Allocator = try .init_with_buffer(region);
        const gpa = heap.allocator();
        if (wifi_image) try start_wifi(gpa) else try controller.start(gpa);
    }
    // The blob's own tasks allocate while the station looks for an absent AP.
    rtos.sleep(.from_ms_at_least(10_000));
}

fn start_wifi(gpa: std.mem.Allocator) !void {
    try wifi.init(gpa, .{ .power_save_mode = .none });
    try wifi.apply(.{ .sta = .{ .ssid = "microzig-heap-fault", .password = "", .auth_method = .none } });
    try wifi.start();
    try wifi.connect();
}
