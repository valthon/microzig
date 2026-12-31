//! ESP32-C3 Wi-Fi PHY and die-temperature bus stress over USB Serial/JTAG.
//! The station starts and stops without connecting. No AP or wiring is needed. The sensor must keep
//! its power when the radio closes.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const rtos = hal.rtos;
const wifi_driver = hal.radio.wifi;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log, .log_level = .info });
pub const microzig_options: microzig.Options = .{
    .interrupts = .{
        .interrupt30 = hal.radio.interrupt_handler,
        .interrupt31 = rtos.interrupt_handler,
    },
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .hal = .{
        .rtos = .{ .enable = true },
        .radio = .{ .wifi = .{ .on_event = on_wifi_event } },
    },
};

comptime {
    microzig.export_startup();
}

const time = microzig.drivers.time;
const settle_time = time.Duration.from_us(300);

const Sample = struct {
    dac: u8,
    raw: u8,
    powered: bool,
};

fn read_sample() Sample {
    // libphy can change the range. Capture both registers while the same IRQ
    // guard excludes PHY transactions, including the ROM wrapper's nested guard.
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const dac = hal.rom.regi2c_read_mask(0x69, 0, 6, 3, 0);
    const ctrl = microzig.chip.peripherals.APB_SARADC.APB_TSENS_CTRL.read();
    return .{ .dac = dac, .raw = ctrl.TSENS_OUT, .powered = ctrl.TSENS_PU != 0 };
}

const SampleResult = union(enum) {
    settling,
    invalid_dac,
    invalid_raw,
    plausible: f32,
};

fn classify_sample(sample: Sample, settled: bool) SampleResult {
    // ESP-IDF v6.1.1 esp_hal_ana_conv/esp32c3/temperature_sensor_periph.c
    // lists these DAC codes and their offsets.
    const offset: f32 = switch (sample.dac) {
        5 => -2,
        7 => -1,
        15 => 0,
        11 => 1,
        10 => 2,
        else => return .invalid_dac,
    };
    if (!sample.powered) return .invalid_raw;
    if (!settled) return .settling;
    // C3 TRM v1.4 §34.3.3 and IDF temperature_sensor.c
    // s_temperature_regval_2_celsius.
    const celsius = 0.4386 * @as(f32, @floatFromInt(sample.raw)) - 27.88 * offset - 20.52;
    if (sample.raw == 0 or sample.raw == 255 or celsius < -10 or celsius > 80) return .invalid_raw;
    return .{ .plausible = celsius };
}

const Samples = struct {
    settling: u32 = 0,
    invalid_dac: u32 = 0,
    invalid_raw: u32 = 0,
    plausible: u32 = 0,
    last_c: ?f32 = null,
};

const Sampler = struct {
    window: ?Samples = null,

    fn begin_window(self: *Sampler) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.window = .{};
    }

    fn end_window(self: *Sampler) Samples {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const report = self.window.?;
        self.window = null;
        return report;
    }

    fn record(self: *Sampler, sample: SampleResult) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const report = if (self.window) |*window| window else return;
        switch (sample) {
            .settling => report.settling += 1,
            .invalid_dac => report.invalid_dac += 1,
            .invalid_raw => report.invalid_raw += 1,
            .plausible => |celsius| {
                report.plausible += 1;
                report.last_c = celsius;
            },
        }
    }
};

fn sample_temperature(sampler: *Sampler) noreturn {
    var previous_dac: ?u8 = null;
    var was_powered = false;
    var settle_deadline: ?time.Deadline = null;
    while (true) {
        for (0..32) |_| {
            // The highest-priority sampler cannot be interrupted by the task
            // opening or closing the measurement window.
            const before = hal.time.get_time_since_boot();
            const sample = read_sample();
            if (sample.dac != previous_dac or (sample.powered and !was_powered)) {
                // ESP-IDF v6.1.1 temperature_sensor_hal_get_degree waits 300 us
                // after setting a DAC range. Time from observing the change.
                settle_deadline = .init_relative(hal.time.get_time_since_boot(), settle_time);
            }
            previous_dac = sample.dac;
            was_powered = sample.powered;
            const settled = if (settle_deadline) |deadline| deadline.is_reached_by(before) else true;
            sampler.record(classify_sample(sample, settled));
        }
        rtos.sleep(.from_ticks(1));
    }
}

const LifecycleEvent = struct {
    sequence: u32 = 0,
    arrival: time.Absolute = .from_us(0),

    fn read(self: *const LifecycleEvent) LifecycleEvent {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.*;
    }

    fn record(self: *LifecycleEvent) void {
        // Arrival means when the callback runs. Scheduling can delay its first
        // instruction, so each transition allows five seconds of margin.
        self.* = .{
            .sequence = self.sequence +% 1,
            .arrival = hal.time.get_time_since_boot(),
        };
    }
};

var starts: LifecycleEvent = .{};
var stops: LifecycleEvent = .{};

fn on_wifi_event(event: wifi_driver.Event) void {
    // Mask before dispatch so a scheduler tick cannot delay the timestamp.
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    switch (event) {
        .StaStart => starts.record(),
        .StaStop => stops.record(),
        else => {},
    }
}

fn change_station_state(wifi: *wifi_driver.Wifi, comptime state: wifi_driver.StaState) !void {
    const event = switch (state) {
        .started => &starts,
        .stopped => &stops,
        else => unreachable,
    };
    const previous = event.read().sequence;
    const deadline = time.Deadline.init_relative(hal.time.get_time_since_boot(), .from_ms(5000));
    switch (state) {
        .started => try wifi.start(),
        .stopped => try wifi.stop(),
        else => unreachable,
    }

    while (true) {
        // Sample the clock before inspecting the event so that a callback
        // which posts between these reads is still considered.
        const now = hal.time.get_time_since_boot();
        const observed = event.read();
        if (observed.sequence != previous) {
            try deadline.check(observed.arrival);
            if (wifi.get_sta_state() == state) return;
        }
        try deadline.check(now);
        rtos.sleep(.from_ms(10));
    }
}

fn establish_stopped(wifi: *wifi_driver.Wifi, gpa: std.mem.Allocator) !void {
    // An idle radio has no periodic PHY tracking to sample beside.
    try wifi.init(gpa, .{ .disconnected_power_save = false });
    try wifi.set_mode(.sta);
    // Stopping a never-started station posts no event. Prime it with an
    // uncounted start and stop to establish the first observed stopped phase.
    try change_station_state(wifi, .started);
    try change_station_state(wifi, .stopped);
}

fn cycle_wifi(wifi: *wifi_driver.Wifi, sampler: *Sampler, samples: *Samples) !void {
    if (wifi.get_sta_state() != .stopped) return error.StationNotStopped;
    try change_station_state(wifi, .started);
    sampler.begin_window();
    rtos.sleep(.from_ms(1200)); // Include the periodic PHY tracking callback.
    samples.* = sampler.end_window();
    try change_station_state(wifi, .stopped);
}

/// libphy: select the range for a die temperature in °C, coming from the range with this index.
extern fn tsens_dac_cal1(celsius: c_int, index: u8) u8;

/// The public reading must follow a range that the library selects, here as if the die were hot.
fn range_change_followed() bool {
    const default_index = 2;
    hal.temperature.init();
    const before = hal.temperature.read_celsius();
    _ = tsens_dac_cal1(90, default_index);
    const after = hal.temperature.read_celsius();
    const changed = read_sample().dac == 7;
    hal.temperature.init();
    return changed and @abs(after - before) <= 4;
}

fn result(ok: bool) []const u8 {
    return if (ok) "PASS" else "FAIL";
}

pub fn main() void {
    rtos.sleep(.from_ms(4000));
    run() catch |err| report_setup_failure(err);
}

fn report_setup_failure(err: anyerror) noreturn {
    while (true) {
        std.log.err("SELFTEST wifi_phy_i2c setup: FAIL {t}", .{err});
        report_summary(0, 0);
        rtos.sleep(.from_ms(3000));
    }
}

fn run() !void {
    var heap = try microzig.Allocator.init_with_heap(72 * 1024);
    const gpa = heap.allocator();
    var sampler: Sampler = .{};
    hal.temperature.init();
    _ = try rtos.spawn(gpa, sample_temperature, .{&sampler}, .{ .name = "tsens", .priority = .highest });

    // Stay in this frame once the sampler owns a pointer into it.
    var wifi: wifi_driver.Wifi = .{};
    establish_stopped(&wifi, gpa) catch |err| report_setup_failure(err);
    var cycle: u32 = 0;
    var passed: u32 = 0;
    while (true) {
        cycle +%= 1;
        var samples: Samples = .{};
        const before_hooks = hal.radio.phy_i2c_counts();
        const wifi_error: ?anyerror = if (cycle_wifi(&wifi, &sampler, &samples)) |_| null else |err| err;
        const after_hooks = hal.radio.phy_i2c_counts();
        const entered = after_hooks.entered -% before_hooks.entered;
        const exited = after_hooks.exited -% before_hooks.exited;
        const phy_ok = entered != 0 and entered == exited;
        const powered = microzig.chip.peripherals.APB_SARADC.APB_TSENS_CTRL.read().TSENS_PU != 0;
        // Powers the sensor again, so only after `powered` is taken.
        const range_ok = range_change_followed();
        const sensor_ok = samples.plausible != 0 and samples.invalid_dac == 0 and powered and range_ok;
        passed +%= @intFromBool(wifi_error == null and phy_ok and sensor_ok);

        std.log.info("SELFTEST wifi_phy_i2c wifi: {s} cycle={d} {s}", .{ result(wifi_error == null), cycle, if (wifi_error) |err| @errorName(err) else "started and stopped" });
        std.log.info("SELFTEST wifi_phy_i2c hooks: {s} entered={d} exited={d}", .{ result(phy_ok), entered, exited });
        std.log.info("SELFTEST wifi_phy_i2c temperature: {s} settling={d} invalid_dac={d} invalid_raw={d} plausible={d} last_celsius={?d:.1} powered_after_stop={} range_change_followed={}", .{
            result(sensor_ok), samples.settling, samples.invalid_dac, samples.invalid_raw, samples.plausible, samples.last_c, powered, range_ok,
        });
        report_summary(cycle, passed);
        // StaStop can precede an error in hardware shutdown. Any lifecycle
        // failure ends the run, since another call cannot prove a clean phase.
        if (wifi_error != null) while (true) {
            rtos.sleep(.from_ms(3000));
            report_summary(cycle, passed);
        };
        rtos.sleep(.from_ms(1000));
    }
}

fn report_summary(cycle: u32, passed: u32) void {
    std.log.info("SELFTEST wifi_phy_i2c DONE cycles={d} pass={d} fail={d}", .{ cycle, passed, cycle -% passed });
}
