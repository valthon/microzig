//! GPIO0/1 sample PWM A/B through their own input buffers. PCNT counts A.
//! No external wiring. TRM v1.2 §36.3.2–36.3.3, §31.2, §7.4.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const is_h2 = hal.compatibility.chip == .esp32_h2;
// ESP32-H2 datasheet v1.3 §§2.3.1–2.3.3: free GPIO pads outside USB and flash.
const pad_a = if (is_h2) 10 else 0;
const pad_b = if (is_h2) 11 else 1;
pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = hal.usb_serial_jtag.logger.log });
comptime {
    _ = microzig.export_startup();
}
const Sample = struct { hz: u64, a: u32, b: u32, overlap: u32, gap: u32, transitions_ok: bool };

const Gaps = struct {
    previous: u2 = 0,
    fell_from: u2 = 0,
    fell_at: u64 = 0,
    to_a: u32 = 0,
    to_b: u32 = 0,
    invalid: bool = false,

    fn observe(self: *Gaps, value: u2, now: u64) void {
        if (value == self.previous) return;
        defer self.previous = value;
        if (value == 3 or (value != 0 and self.previous != 0)) {
            self.invalid = true; // overlap or an A/B handoff with no gap
        } else if (value == 0) {
            self.fell_from = self.previous;
            self.fell_at = now;
        } else if (self.fell_from != 0) {
            // The clocks below give 1 us timer ticks. H2 TRM v1.2
            // §36.3.3.2 describes separate rising/falling delay paths.
            const gap_us = now - self.fell_at;
            if (value == self.fell_from or gap_us < 85 or gap_us > 115) self.invalid = true;
            if (value == 1) self.to_a += 1 else self.to_b += 1;
            self.fell_from = 0;
        }
    }
};

fn sample(check_transitions: bool) Sample {
    const unit = hal.pcnt.unit(0);
    unit.clear();
    unit.pause(false);
    var a: u32 = 0;
    var b: u32 = 0;
    var overlap: u32 = 0;
    var gap: u32 = 0;
    var total: u32 = 0;
    const start = hal.time.get_time_since_boot().to_us();
    var gaps: Gaps = .{};
    while (true) {
        const now = hal.time.get_time_since_boot().to_us();
        if (now - start >= 100_000) break;
        // A single GPIO input snapshot avoids false overlap across an edge.
        const inputs = microzig.chip.peripherals.GPIO.IN.read().DATA_NEXT;
        const x = (inputs >> pad_a) & 1;
        const y = (inputs >> pad_b) & 1;
        if (check_transitions) gaps.observe(@intCast(x | (y << 1)), now);
        a += x;
        b += y;
        overlap += x & y;
        gap += @intFromBool(x == 0 and y == 0);
        total += 1;
    }
    unit.pause(true);
    const elapsed = hal.time.get_time_since_boot().to_us() - start;
    const edges: u64 = @intCast(@max(0, unit.count()));
    return .{ .hz = edges * 1_000_000 / elapsed, .a = a * 1000 / total, .b = b * 1000 / total, .overlap = overlap * 1000 / total, .gap = gap * 1000 / total, .transitions_ok = !check_transitions or (!gaps.invalid and gaps.to_a >= 80 and gaps.to_b >= 80) };
}
fn run(dead_ticks: u16, clock_source: hal.mcpwm.ClockSource, divider: u9) Sample {
    const a = hal.gpio.num(pad_a);
    const b = hal.gpio.num(pad_b);
    // Disconnect both pads during group reset/reconfiguration.
    a.apply(.{});
    b.apply(.{});
    hal.mcpwm.apply(.{ .dead_ticks = dead_ticks, .clock_source = clock_source, .group_divider = divider }) catch unreachable;
    a.apply(.{ .input_enable = true, .output_enable = true });
    b.apply(.{ .input_enable = true, .output_enable = true });
    hal.mcpwm.connect_pin(.a, a);
    hal.mcpwm.connect_pin(.b, b);
    hal.time.sleep_ms(2);
    return sample(is_h2 and dead_ticks != 0);
}
pub fn main() void {
    hal.pcnt.apply();
    hal.pcnt.unit(0).apply(.{}) catch unreachable;
    hal.pcnt.unit(0).connect_pin(hal.gpio.num(pad_a));
    // ESP32-H2 TRM v1.2 Tables 7.2-1 and 7.2-2: 32 MHz XTAL and 96 MHz PLL.
    const xtal_mhz = if (is_h2) hal.clocks.xtal_clk_freq / 1_000_000 else 40;
    const normal = run(0, .xtal_clk, xtal_mhz);
    const delayed = run(100, .xtal_clk, xtal_mhz);
    const pll = if (is_h2) run(100, .pll_f96m_clk, 96) else run(100, .pll_f160m_clk, 160);
    hal.gpio.num(pad_a).apply(.{});
    hal.gpio.num(pad_b).apply(.{});
    hal.mcpwm.pause(true);
    const checks = [_]bool{
        normal.hz >= 970 and normal.hz <= 1030,
        normal.a >= 470 and normal.a <= 530 and normal.b >= 470 and normal.b <= 530 and
            (!is_h2 or (normal.overlap <= 5 and normal.gap <= 5)),
        delayed.hz >= 970 and delayed.hz <= 1030,
        delayed.a >= 370 and delayed.a <= 430 and delayed.b >= 370 and delayed.b <= 430,
        delayed.overlap <= 5 and delayed.gap >= 170 and delayed.gap <= 230 and delayed.transitions_ok,
        pll.hz >= 970 and pll.hz <= 1030 and pll.a >= 370 and pll.a <= 430 and pll.transitions_ok,
    };
    const names = [_][]const u8{ "pcnt_frequency", "complementary_duty", "deadtime_frequency", "deadtime_duty", "deadtime_gap", "pll_frequency" };
    hal.time.sleep_ms(1500);
    while (true) {
        var passed: usize = 0;
        for (checks, names) |ok, name| {
            if (ok) passed += 1;
            std.log.info("SELFTEST mcpwm {s}: {s}", .{ name, if (ok) @as([]const u8, "PASS") else "FAIL" });
        }
        std.log.info("SELFTEST mcpwm measurements: normal_hz={} dead_hz={} a={} b={} gap={} overlap={} pll_hz={}", .{ normal.hz, delayed.hz, delayed.a, delayed.b, delayed.gap, delayed.overlap, pll.hz });
        std.log.info("SELFTEST mcpwm DONE pass={} fail={}", .{ passed, checks.len - passed });
        hal.time.sleep_ms(1000);
    }
}
