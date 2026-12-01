//! GPIO0 drives its own PCNT input through the matrix; no wiring.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const is_h2 = hal.compatibility.chip == .esp32_h2;
// ESP32-H2 datasheet v1.3 §§2.3.1–2.3.3: free GPIO pads outside USB and flash.
const pad_a = if (is_h2) 10 else 0;
pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = hal.usb_serial_jtag.logger.log });
comptime {
    _ = microzig.export_startup();
}
fn pulses(n: usize, width_us: u32) void {
    const pin = hal.gpio.num(pad_a);
    for (0..n) |_| {
        pin.put(1);
        hal.rom.delay_us(width_us);
        pin.put(0);
        hal.rom.delay_us(width_us);
    }
}
const Watchpoints = struct {
    edges: bool,
    threshold0: bool,
    high: bool,
    paused: bool,
    threshold1: bool,
    low: bool,
};

fn h2_direction(unit: hal.pcnt.Unit, direction: hal.pcnt.EdgeAction) struct { edges: bool, threshold: bool, limit: bool } {
    unit.apply(.{ .low_limit = -5, .high_limit = 5, .threshold0 = 3, .threshold1 = -3, .rising = direction }) catch unreachable;
    unit.pause(false);
    const forward = direction == .increment;
    const before = unit.events();
    var threshold = !before.threshold0 and !before.threshold1;
    var limit = !before.high_limit and !before.low_limit;
    var edges = unit.count() == 0;
    // Clear each observed event so a latch from one pulse cannot satisfy
    // a later watchpoint. Read after every pulse, including the first.
    for (1..6) |index| {
        pulses(1, 100);
        const count: i16 = @intCast(index);
        edges = edges and unit.count() == if (index == 5) 0 else if (forward) count else -count;
        const events = unit.events();
        threshold = threshold and events.threshold0 == (forward and index == 3) and
            events.threshold1 == (!forward and index == 3);
        limit = limit and events.high_limit == (forward and index == 5) and
            events.low_limit == (!forward and index == 5);
        unit.clear_events();
    }
    return .{ .edges = edges, .threshold = threshold and edges, .limit = limit and edges };
}

fn h2_watchpoints(unit: hal.pcnt.Unit) Watchpoints {
    const forward = h2_direction(unit, .increment);
    pulses(2, 100);
    const before_pause = unit.count();
    unit.pause(true);
    pulses(2, 100);
    const paused = before_pause == 2 and unit.count() == before_pause;
    const backward = h2_direction(unit, .decrement);
    return .{
        .edges = forward.edges and backward.edges,
        .threshold0 = forward.threshold,
        .high = forward.limit,
        .paused = paused,
        .threshold1 = backward.threshold,
        .low = backward.limit,
    };
}

fn c6_watchpoints(unit: hal.pcnt.Unit) Watchpoints {
    unit.apply(.{ .low_limit = -5, .high_limit = 5, .threshold0 = 3, .threshold1 = -3 }) catch unreachable;
    unit.pause(false);
    pulses(3, 100);
    const count = unit.count();
    const threshold = unit.events().threshold0;
    unit.clear_events();
    pulses(2, 100);
    const high = unit.count() == 0 and unit.events().high_limit;
    unit.pause(true);
    pulses(2, 100);
    const paused = unit.count() == 0;
    unit.apply(.{ .low_limit = -5, .high_limit = 5, .rising = .decrement, .threshold0 = -3 }) catch unreachable;
    unit.pause(false);
    pulses(3, 100);
    const negative = unit.count() == -3 and unit.events().threshold0;
    unit.clear_events();
    pulses(2, 100);
    const low = unit.count() == 0 and unit.events().low_limit;
    return .{ .edges = count == 3, .threshold0 = threshold, .high = high, .paused = paused, .threshold1 = negative, .low = low };
}

pub fn main() void {
    const pin = hal.gpio.num(pad_a);
    pin.apply(.{ .input_enable = true, .output_enable = true });
    pin.put(0);
    hal.pcnt.apply();
    const unit = hal.pcnt.unit(0);
    unit.connect_pin(pin);
    const watch = if (is_h2) h2_watchpoints(unit) else c6_watchpoints(unit);
    const unfiltered = if (is_h2) blk: {
        unit.apply(.{}) catch unreachable;
        unit.pause(false);
        pulses(20, 2);
        break :blk unit.count() == 20;
    } else true;
    unit.apply(.{ .filter_cycles = 1023 }) catch unreachable;
    unit.pause(false);
    pulses(20, 2);
    const short_count = unit.count();
    const rejected = unfiltered and short_count == 0;
    pulses(4, 100);
    const accepted = unit.count() == 4 and (!is_h2 or short_count == 0);
    unit.pause(true);
    unit.clear();
    const cleared = (!is_h2 or accepted) and unit.count() == 0;
    pin.apply(.{});
    const checks = [_]bool{ watch.edges, watch.threshold0, watch.high, watch.paused, watch.threshold1, watch.low, rejected, accepted, cleared };
    const names = [_][]const u8{ "edges", if (is_h2) "threshold0" else "threshold", "high_limit", "pause", if (is_h2) "threshold1" else "decrement", "low_limit", "filter_reject", "filter_accept", "clear" };
    hal.time.sleep_ms(1500);
    while (true) {
        var passed: usize = 0;
        for (checks, names) |ok, name| {
            if (ok) passed += 1;
            std.log.info("SELFTEST pcnt {s}: {s}", .{ name, if (ok) @as([]const u8, "PASS") else "FAIL" });
        }
        std.log.info("SELFTEST pcnt DONE pass={} fail={}", .{ passed, checks.len - passed });
        hal.time.sleep_ms(1000);
    }
}
