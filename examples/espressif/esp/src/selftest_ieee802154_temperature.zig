//! The public temperature sensor beside the 802.15.4 radio, whose library uses the same sensor. Runs
//! alone: no peer and no wiring. Channel 26, receive only.
//!
//! The library changes the measuring range when the die leaves the current one, and removes the
//! sensor's power when the radio closes. The test calls the library's own range selection as if the die
//! were hot, so the range changes while the temperature does not.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const microzig = bench.microzig;
const hal = bench.hal;
const adc = microzig.chip.peripherals.APB_SARADC;

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.options();
pub const esp_ieee802154_portable: hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
comptime {
    bench.export_startup();
}

/// libphy: select the range for a die temperature in °C, coming from the range with this index. It
/// writes nothing if that range covers the temperature.
extern fn tsens_dac_cal_new(celsius: c_int, index: u8) u8;
const default_range_index = 2;

const suite = "ieee802154_temperature";
const channel = 26;
const cycles = 3;
/// A range step is 27.88 °C or about 64 counts.
const least_step = 56;
/// Die warming between two readings, and the ranges' different errors.
const tolerance_c = 4;

var heap: microzig.Allocator = undefined;
var device: bench.Driver = .{};
var report: @import("result_report.zig").Report(6 * 1024) = .{};
var passed: u32 = 0;
var failed: u32 = 0;

pub fn main() void {
    run() catch |err| check("execution", false, "error={s}", .{@errorName(err)});
    while (true) {
        report.replay(suite);
        std.log.info("SELFTEST {s} DONE pass={d} fail={d}", .{ suite, passed, failed });
        bench.pause_ms(2000);
    }
}

fn check(name: []const u8, ok: bool, comptime fmt: []const u8, args: anytype) void {
    if (ok) passed += 1 else failed += 1;
    report.line("SELFTEST {s} {s} {s} " ++ fmt, .{ suite, name, if (ok) "PASS" else "FAIL" } ++ args);
}

noinline fn run() !void {
    heap = try microzig.Allocator.init_with_heap(24 * 1024);
    try hal.temperature.init();
    check_reading("radio_never_opened", hal.temperature.read_celsius());

    const radio = try bench.open(&device, heap.allocator(), 1);
    for (0..cycles) |_| {
        try radio.receive(channel);
        // Two periods of the library's temperature tracking.
        bench.pause_ms(2100);
        check_reading("receiving", hal.temperature.read_celsius());
        check_range_change("range_for_hot_die", 90);
        bench.pause_ms(2100);
        check_reading("tracked_after_range_change", hal.temperature.read_celsius());

        try radio.disable();
        check_reading("closed", hal.temperature.read_celsius());
        check_range_change("closed_range_for_hot_die", 90);
        try radio.enable();
    }
    try radio.disable();
    try device.deinit();
    check_reading("radio_deinitialized", hal.temperature.read_celsius());
}

/// The sensor must have power, and the reading must be that of a die at room temperature.
fn check_reading(name: []const u8, celsius: f32) void {
    const sensor = adc.APB_TSENS_CTRL.read();
    check(name, sensor.TSENS_PU != 0 and celsius > 10 and celsius < 70, "celsius={d:.1} raw={d} powered={d}", .{ celsius, sensor.TSENS_OUT, sensor.TSENS_PU });
}

fn check_range_change(name: []const u8, die_c: c_int) void {
    // Start from the default range.
    hal.temperature.init() catch |err| return check(name, false, "error={s}", .{@errorName(err)});
    const before_c = hal.temperature.read_celsius();
    const before_raw = adc.APB_TSENS_CTRL.read().TSENS_OUT;
    _ = tsens_dac_cal_new(die_c, default_range_index);
    const after_c = hal.temperature.read_celsius();
    const after_raw = adc.APB_TSENS_CTRL.read().TSENS_OUT;
    // Without this step the library did not change the range and nothing is tested.
    const changed = @abs(@as(i16, before_raw) - after_raw) >= least_step;
    check(name, changed and @abs(after_c - before_c) <= tolerance_c, "range_changed={} celsius={d:.1}->{d:.1} raw={d}->{d}", .{ changed, before_c, after_c, before_raw, after_raw });
}
