//! Board-only checks for the XIAO nRF52840 Sense. No external wiring is needed.
const std = @import("std");
const microzig = @import("microzig");
const nrf = microzig.hal;
const board = microzig.board;
const harness = @import("harness.zig");
const imu_stream = @import("imu_stream");
const IMU = microzig.drivers.base.IMU;
const TimeSync = microzig.drivers.imu.TimeSync;
const time = nrf.time;
const I2C_Device = microzig.drivers.base.I2C_Device;
const LSM6DS3TR_C = microzig.drivers.sensor.LSM6DS3TR_C;

pub const panic = microzig.panic;
pub const init = harness.init;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{ .interrupts = .{
    .GPIOTE = .{ .c = imu_irq },
    .TIMER2 = .{ .c = imu_stream.timer_interrupt },
} };
pub const selftest_report_bytes = 6144;

comptime {
    _ = microzig.export_startup();
}

const suite = "sense";
const led = board.led_r;
const pwm: nrf.pwm.Pwm = .pwm0;
const countertop = 2000;
// Static EasyDMA storage stays valid even if a STOPPED wait expires.
var pwm_words: [4]u16 align(4) = undefined;
var duty_storage: [1]u16 align(4) = undefined;
var mic_samples: [1024]i16 align(4) = undefined;
var mic_sink: [1024]i16 align(4) = undefined;

pub fn main() void {
    check_pwm() catch |err| check(suite, "pwm", false, "{s}", .{@errorName(err)});
    check_pwm_shortcut(.seq1, "pwm_seq1_loop") catch |err| check(suite, "pwm_seq1_loop", false, "{s}", .{@errorName(err)});
    check_pwm_shortcut(.seq0, "pwm_seq0_early_stop") catch |err| check(suite, "pwm_seq0_early_stop", false, "{s}", .{@errorName(err)});
    check_imu() catch |err| check(suite, "imu", false, "{s}", .{@errorName(err)});
    check_mic() catch |err| check(suite, "pdm", false, "{s}", .{@errorName(err)});
    harness.append("SELFTEST sense {s}\r\n", .{if (sense_failed) "FAIL" else "PASS"});
    if (usb_started) harness.finish_started(suite, before_uf2, rerun);
    harness.finish_with_rerun(suite, rerun);
}

var sense_failed = false;
var usb_started = false;

fn before_uf2() void {}

fn rerun() !void {
    board.reset();
}

fn check(name: []const u8, case: []const u8, ok: bool, comptime fmt: []const u8, args: anytype) void {
    sense_failed = sense_failed or !ok;
    harness.check(name, case, ok, fmt, args);
}

fn now_us() u64 {
    return time.get_time_since_boot().to_us();
}

fn near(actual: u64, expected: u64, tolerance: u64) bool {
    return actual >= expected - tolerance and actual <= expected + tolerance;
}

fn wait_pwm(comptime event: nrf.pwm.Event) bool {
    const deadline = now_us() + 20_000;
    while (now_us() < deadline) {
        if (pwm.take_event(event)) return true;
    }
    return false;
}

fn wait_pwm_stopped_latched() bool {
    const event = &microzig.chip.peripherals.PWM0.EVENTS_STOPPED;
    const deadline = now_us() + 20_000;
    while (now_us() < deadline) {
        if (event.read().EVENTS_STOPPED == .Generated) return true;
    }
    return false;
}

fn check_pwm() !void {
    // Keep the GPIO input buffer connected for the output readback. See nRF52840
    // PS v1.11 §6.9 GPIO and §6.17.4 PWM pin configuration.
    try pwm.init(.{
        .outputs = .{ .{ .pin = led, .idle = 1 }, null, null, null },
        .prescaler = .DIV_16,
        .countertop = countertop,
    });
    led.set_input_buffer(.connect);
    defer led.set_input_buffer(.disconnect);
    var running = false;
    defer {
        if (running) {
            pwm.request_stop();
            const stopped = wait_pwm(.stopped);
            check(suite, "pwm_stop", stopped, "STOPPED={}", .{stopped});
            if (stopped) pwm.deinit();
        } else {
            pwm.deinit();
        }
    }

    for (&pwm_words, [_]u8{ 25, 50, 75, 50 }) |*word, percent|
        word.* = try nrf.pwm.duty_word(countertop, percent, false);
    try pwm.set_sequence(.seq0, .{ .words = &pwm_words, .refresh = 1 });
    try pwm.start(.seq0);
    running = true;
    if (!wait_pwm(.seq0_started)) return error.PwmStartTimeout;
    const started_at = now_us();

    // PS §6.17.1–2. At 1 MHz the period is 2000 us. REFRESH=1 holds each
    // entry for two periods. SEQEND fires as the fourth entry takes effect,
    // then the last value keeps running. Observe eight periods in all.
    var seqends: u32 = 0;
    var periods: u32 = 0;
    var seqend_at: u64 = 0;
    var first_period_at: u64 = 0;
    var last_period_at: u64 = 0;
    while (now_us() - started_at < 17_000) {
        if (pwm.take_event(.seq0_end)) {
            seqends += 1;
            seqend_at = now_us() - started_at;
        }
        if (pwm.take_event(.period_end)) {
            last_period_at = now_us();
            if (periods == 0) first_period_at = last_period_at;
            periods += 1;
        }
    }
    check(suite, "pwm_seqend", seqends == 1 and near(seqend_at, 12_000, 300), "count={d} elapsed_us={d}", .{ seqends, seqend_at });
    const period_span = last_period_at - first_period_at;
    check(suite, "pwm_periodend", periods == 8 and near(period_span, 14_000, 300), "count={d} first_to_last_us={d}", .{ periods, period_span });
    if (seqends == 0) return error.PwmSequenceTimeout;

    try check_pwm_level("pwm_zero", 0, 0);
    try check_pwm_level("pwm_full", 100, 1);
}

fn check_pwm_level(case: []const u8, percent: u8, expected: u1) !void {
    try pwm.play_duty(&duty_storage, percent, false);
    if (!wait_pwm(.seq0_end)) return error.PwmDutyTimeout;
    time.sleep_us(100);
    const level = led.read();
    check(suite, case, level == expected, "pin={d} expected={d}", .{ level, expected });
}

fn check_pwm_shortcut(comptime slot: nrf.pwm.Slot, case: []const u8) !void {
    try pwm.init(.{
        .prescaler = .DIV_16,
        .countertop = countertop,
        .loops = 1,
        .shortcuts = switch (slot) {
            .seq0 => .{ .SEQEND0_STOP = .Enabled },
            .seq1 => .{ .LOOPSDONE_STOP = .Enabled },
        },
    });
    errdefer pwm.deinit(); // Errors before start leave DMA idle.

    pwm_words = @splat(try nrf.pwm.duty_word(countertop, 50, false));
    try pwm.set_sequence(slot, .{ .words = &pwm_words, .end_delay = if (slot == .seq0) 3 else 0 });
    try pwm.start(slot);
    // For SEQ0, leave STOPPED latched to check that start clears it.
    var stopped = if (slot == .seq0) wait_pwm_stopped_latched() else wait_pwm(.stopped);
    const configured_event = pwm.take_event(if (slot == .seq0) .seq0_end else .loops_done);
    const other_started = pwm.take_event(if (slot == .seq0) .seq1_started else .seq0_started);
    check(suite, case, stopped and configured_event and !other_started, "STOPPED={} shortcut_event={} other_started={}", .{ stopped, configured_event, other_started });
    if (slot == .seq0 and stopped) {
        try pwm.start(slot);
        const stale_stop = pwm.take_event(.stopped);
        stopped = wait_pwm(.stopped);
        check(suite, "pwm_restart", !stale_stop and stopped, "stale_stop={} new_stop={}", .{ stale_stop, stopped });
    }
    if (!stopped) pwm.request_stop();
    if (stopped or wait_pwm(.stopped)) pwm.deinit();
}

fn enable_sensor(power: nrf.gpio.Pin) void {
    power.set_drive_strength(.SOH1);
    power.put(1);
    power.set_direction(.out);
}

fn check_imu() !void {
    defer board.imu_power_enable.put(0);
    try imu_result("imu_setup", "setup_bus", imu_stream.setup_bus(), null);
    defer imu_stream.bus.reset();

    const imu: LSM6DS3TR_C = .{ .bus = imu_adapter.i2c_device(), .address = board.imu_address };
    try check_polled(imu);
    try check_stream();
}

fn imu_failure(case: []const u8, operation: []const u8, err: anyerror, reasons: ?*const imu_stream.Stream.ServiceReasons) void {
    harness.append("SELFTEST {s} {s}_error: INFO operation={s} error={s}", .{ suite, case, operation, @errorName(err) });
    if (reasons) |counts| {
        for (std.enums.values(imu_stream.Stream.ServiceReason)) |reason| {
            const count = counts.get(reason);
            if (count != 0) harness.append(" {s}={d}", .{ @tagName(reason), count });
        }
    }
    harness.append("\r\n", .{});
}

fn imu_result(case: []const u8, operation: []const u8, result: anytype, reasons: ?*const imu_stream.Stream.ServiceReasons) @TypeOf(result) {
    return result catch |err| {
        imu_failure(case, operation, err, reasons);
        return err;
    };
}

fn check_polled(imu: LSM6DS3TR_C) !void {
    const id = try imu_result("imu_polled", "who_am_i", imu.who_am_i(), null);
    check(suite, "imu_who_am_i", id == LSM6DS3TR_C.device_id, "id=0x{x:0>2}", .{id});
    if (id != LSM6DS3TR_C.device_id) return error.NotFound;

    try imu_result("imu_polled", "configure", imu.configure(), null);
    time.sleep_ms(150);
    const deadline = now_us() + 100_000;
    while (!try imu_result("imu_polled", "data_ready", imu.data_ready(), null)) {
        if (now_us() >= deadline) return error.ImuDataTimeout;
        time.sleep_ms(1);
    }
    const sample = try imu_result("imu_polled", "read_sample", imu.read_sample(), null);

    // ST §4.1 Table 3 gives 0.061 mg/LSB and 8.75 mdps/LSB. Use vector
    // magnitudes so the checks do not depend on which way the board is lying.
    const accel_mg = magnitude(sample.accel) * LSM6DS3TR_C.accel_mg_per_lsb;
    const gyro_mdps = magnitude(sample.gyro) * LSM6DS3TR_C.gyro_mdps_per_lsb;
    check(suite, "imu_accel", accel_mg >= 700 and accel_mg <= 1300, "mg={d:.1}", .{accel_mg});
    check(suite, "imu_gyro", gyro_mdps <= 15_000, "mdps={d:.1}", .{gyro_mdps});
}

fn magnitude(vector: [3]i16) f32 {
    var squares: f32 = 0;
    for (vector) |axis| {
        const value: f32 = @floatFromInt(axis);
        squares += value * value;
    }
    return @sqrt(squares);
}

var imu_adapter: imu_stream.Bus = .init(imu_stream.bus, .from_ms(20));
var imu_clock: nrf.drivers.ClockDevice = .{};
var imu_driver: imu_stream.Stream = undefined;
var burst_delay_us: u64 = 0;

fn imu_irq() callconv(.c) void {
    imu_stream.notify(&imu_driver);
}

// Inject a delay between the driver's status snapshot and DMA start. The
// hardware FIFO keeps running, just as when foreground service is preempted.
const delayed_bus: I2C_Device.VTable = .{
    .writev_fn = write_imu,
    .readv_fn = null,
    .writev_then_readv_fn = read_imu,
};

fn write_imu(_: *anyopaque, address: I2C_Device.Address, writes: []const []const u8) I2C_Device.InterfaceError!void {
    return imu_adapter.i2c_device().writev(address, writes);
}

fn read_imu(_: *anyopaque, address: I2C_Device.Address, writes: []const []const u8, reads: []const []u8) I2C_Device.InterfaceError!void {
    if (writes.len == 1 and std.mem.eql(u8, writes[0], &.{0x3e}) and burst_delay_us != 0) {
        const delay = burst_delay_us;
        burst_delay_us = 0;
        time.sleep_us(delay);
    }
    return imu_adapter.i2c_device().writev_then_readv(address, writes, reads);
}

fn raw_read(reg: u8, bytes: []u8) !void {
    imu_adapter.i2c_device().write_then_read(board.imu_address, &.{reg}, bytes) catch |err| {
        var label: [16]u8 = undefined;
        const operation = std.fmt.bufPrint(&label, "read_0x{x:0>2}", .{reg}) catch unreachable;
        imu_failure("imu_raw", operation, err, null);
        return err;
    };
}

fn wait_for_edge(imu: IMU, deadline: u64, poll_usb: bool) bool {
    while (!imu.pending() and now_us() < deadline) {
        if (poll_usb) harness.poll_usb();
        imu_stream.wait(imu);
    }
    return imu.pending();
}

fn near_overrun() !u16 {
    // DS §§9.53–9.54. Approach the 2048-word limit with room for the burst
    // to start. Sampling the count avoids relying on nominal ODR.
    const deadline = now_us() + 3_000_000;
    while (now_us() < deadline) {
        var state: [2]u8 = undefined;
        try raw_read(0x3a, &state);
        if (state[1] & 0x40 != 0) return error.EarlyOverrun;
        const words = @as(u16, state[0]) | (@as(u16, state[1] & 7) << 8);
        if (words >= 1998) return words;
        time.sleep_us(500);
    }
    return error.FifoDidNotFill;
}

const EmptyServices = struct {
    calls: u32 = 0,
    reasons: std.enums.EnumArray(imu_stream.Stream.ServiceReason, u32) = .initFill(0),

    fn record(self: *EmptyServices, serviced: IMU.Serviced) void {
        if (serviced.frames != 0) return;
        self.calls +|= 1;
        for (&self.reasons.values, imu_driver.service_reasons.values) |*total, count| {
            total.* +|= count;
        }
    }

    fn report(self: EmptyServices, case: []const u8) void {
        if (self.calls == 0) return;
        harness.append("SELFTEST {s} {s}_empty: INFO calls={d}", .{ suite, case, self.calls });
        for (std.enums.values(imu_stream.Stream.ServiceReason)) |reason| {
            const count = self.reasons.get(reason);
            if (count != 0) harness.append(" {s}={d}", .{ @tagName(reason), count });
        }
        harness.append("\r\n", .{});
    }
};

fn report_empty(case: []const u8, serviced: IMU.Serviced) void {
    var empty: EmptyServices = .{};
    empty.record(serviced);
    empty.report(case);
}

fn service_imu(imu: IMU, case: []const u8, out: []IMU.Frame) !IMU.Serviced {
    const serviced = try imu_result(case, "service", imu.service(out), &imu_driver.service_reasons);
    if (serviced.frames == 0) {
        if (imu_driver.take_deferred_error()) |err| {
            imu_failure(case, "service", err, &imu_driver.service_reasons);
            return err;
        }
    }
    return serviced;
}

fn check_stream() !void {
    imu_driver = .create(.{
        .bus = .{ .ptr = undefined, .vtable = &delayed_bus },
        .address = board.imu_address,
    }, imu_clock.clock_device(), imu_stream.int_pin(), imu_stream.scl_hz, imu_stream.Bus.max_read_bytes);
    const imu = imu_driver.imu();
    try imu_result("imu_stream", "init", imu.init(), &imu_driver.service_reasons);
    defer imu.deinit();
    const applied = try imu_result("imu_stream", "configure", imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = imu_stream.batch }), &imu_driver.service_reasons);
    try imu_stream.enable_irq();
    defer imu_stream.disable_irq();
    try imu_stream.start_wake_timer();
    defer imu_stream.stop_wake_timer();
    try imu_result("imu_stream", "start", imu.start(.{ .stream = true }), &imu_driver.service_reasons);

    var frames: [imu_stream.batch]IMU.Frame = undefined;
    const edge = wait_for_edge(imu, now_us() + 500_000, false);
    check(suite, "imu_watermark_irq", edge and board.imu_int1.read() == 1, "pending={} pin={d}", .{ edge, board.imu_int1.read() });
    if (!edge) return error.WatermarkTimeout;

    var first: ?u64 = null;
    var last: u64 = 0;
    var intervals: u32 = 0;
    var monotonic = true;
    var continuous = true;
    var more = true;
    // Sum the empty calls in one line so a fast retry loop cannot fill the report.
    var empty: EmptyServices = .{};
    defer empty.report("imu_fifo_timestamps");
    const end = now_us() + 1_250_000;
    while (now_us() < end) {
        if (!more and !wait_for_edge(imu, end, false)) break;
        const serviced = try service_imu(imu, "imu_fifo_timestamps", &frames);
        empty.record(serviced);
        continuous = continuous and !serviced.lost_since_last and serviced.lost_frames == 0;
        more = serviced.more;
        for (frames[0..serviced.frames]) |frame| {
            continuous = continuous and !frame.flags.gap_before;
            if (first == null) {
                first = frame.timestamp_us;
            } else {
                intervals += 1;
                monotonic = monotonic and last < frame.timestamp_us;
            }
            monotonic = monotonic and frame.timestamp_us <= now_us() + 2_000 and now_us() -| frame.timestamp_us < 200_000;
            last = frame.timestamp_us;
        }
    }
    const span = last -| (first orelse last);
    const measured_mhz: i64 = if (span > 0) @intCast(@as(u64, intervals) * 1_000_000_000 / span) else 0;
    const ppm = @divTrunc((measured_mhz - applied.rate_mhz) * 1_000_000, applied.rate_mhz);
    check(suite, "imu_fifo_timestamps", monotonic and continuous and intervals > 80 and @abs(ppm) < 100_000, "intervals={d} span_us={d} odr_mhz={d} odr_error_ppm={d} continuous={}", .{ intervals, span, measured_mhz, ppm, continuous });

    const near_words = try near_overrun();
    imu_driver.min_fifo_headroom_words = 2048;
    const guarded = try service_imu(imu, "imu_guard_margin", &frames);
    report_empty("imu_guard_margin", guarded);
    check(suite, "imu_guard_margin", guarded.frames > 0 and !guarded.lost_since_last, "queued_words={d} guard_margin_words={d} emitted={d} loss={}", .{ near_words, imu_driver.min_fifo_headroom_words, guarded.frames, guarded.lost_since_last });

    _ = try near_overrun();
    burst_delay_us = 100_000;
    const unsafe = service_imu(imu, "imu_overwrite_guard", &frames) catch |err| {
        burst_delay_us = 0;
        return err;
    };
    const injected = burst_delay_us == 0;
    burst_delay_us = 0;
    report_empty("imu_overwrite_guard", unsafe);
    check(suite, "imu_overwrite_guard", injected and unsafe.frames == 0 and unsafe.lost_since_last, "injected={} emitted={d} loss={}", .{ injected, unsafe.frames, unsafe.lost_since_last });

    // Delay service beyond FIFO capacity and require a gap on recovery.
    time.sleep_ms(2500);
    const late = try service_imu(imu, "imu_overrun_reset", &frames);
    report_empty("imu_overrun_reset", late);
    const reset = late.frames == 0 and late.lost_since_last;
    if (!wait_for_edge(imu, now_us() + 500_000, false)) return error.RecoveryWatermarkTimeout;
    const recovered = try service_imu(imu, "imu_overrun_recovery", &frames);
    report_empty("imu_overrun_recovery", recovered);
    const gap = recovered.frames != 0 and frames[0].flags.gap_before and frames[0].timestamp_us > last;
    check(suite, "imu_overrun_recovery", reset and gap and !recovered.lost_since_last and recovered.lost_frames == 0, "reset={} gap={} emitted={d} lost={?d}", .{ reset, gap, recovered.frames, recovered.lost_frames });
    try measure_timestamp_latch();
    try stop_imu(imu);
    try check_tap(imu);
}

fn read_timestamp() !u24 {
    var bytes: [3]u8 = undefined;
    try raw_read(0x40, &bytes);
    return std.mem.readInt(u24, &bytes, .little);
}

fn measure_timestamp_latch() !void {
    const limit = LSM6DS3TR_C.timestamp_pair_limit_us(imu_stream.scl_hz).?;
    var torn: usize = 0;
    const end = now_us() + 400_000;
    while (now_us() < end) {
        const t0 = now_us();
        const a0 = try read_timestamp();
        const t1 = now_us();
        const a1 = try read_timestamp();
        const t2 = now_us();
        const target = try read_timestamp();
        const t3 = now_us();
        const b0 = try read_timestamp();
        const t4 = now_us();
        const b1 = try read_timestamp();
        const t5 = now_us();
        if (t5 - t0 > limit) continue;
        if (TimeSync.validate(a0, a1, t0, t1, t2, limit) == null or
            TimeSync.validate(b0, b1, t3, t4, t5, limit) == null) continue;

        // Validated brackets establish the counter before and after the
        // target burst. Within 2 ms there can be only one low-byte carry.
        // A new upper word paired with a low byte in the old interval
        // proves the target read straddled that carry.
        const old_upper: u16 = @truncate(a1 >> 8);
        const new_upper: u16 = @truncate(b0 >> 8);
        const elapsed = (t5 - t0) / TimeSync.tick_us + 2;
        if (new_upper != old_upper +% 1 or b0 -% a1 > elapsed) continue;
        const target_low: u8 = @truncate(target);
        const before_low: u8 = @truncate(a1);
        const after_low: u8 = @truncate(b0);
        if (target >> 8 == new_upper and target_low >= before_low and
            target_low > after_low) torn += 1;
    }
    harness.append("SELFTEST sense imu_timestamp_latch_probe: INFO torn_bursts={d}\r\n", .{torn});
}

fn check_tap(imu: IMU) !void {
    // AN5130 §5.5.4 uses 416 Hz for tap recognition.
    _ = try imu_result("imu_tap", "configure", imu.configure(.{ .rate_mhz = 416_000, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 0 }), &imu_driver.service_reasons);
    try imu_result("imu_tap", "configure_events", imu.configure_events(.{
        .enabled = .{ .single_tap = true },
        .tap_threshold_mg = 500,
        .tap_shock_ms = 20,
        .tap_quiet_ms = 10,
    }), &imu_driver.service_reasons);
    try imu_result("imu_tap", "start", imu.start(.{ .stream = false }), &imu_driver.service_reasons);
    harness.start_usb();
    usb_started = true;
    const deadline = now_us() + 6_000_000;
    var prompt_at: u64 = 0;
    var tap_seen = false;
    while (now_us() < deadline and !tap_seen) {
        if (now_us() >= prompt_at) {
            harness.log("Tap the XIAO nRF52840 Sense", .{});
            prompt_at = now_us() + 1_000_000;
        }
        if (imu.pending() or board.imu_int1.read() != 0) {
            var more = true;
            while (more and now_us() < deadline) {
                const serviced = try service_imu(imu, "imu_tap", &.{});
                more = serviced.more;
                while (imu.next_event()) |event| {
                    if (event == .tap and !event.tap.double) tap_seen = true;
                }
            }
        } else {
            harness.poll_usb();
            imu_stream.wait(imu);
        }
    }
    if (!tap_seen) {
        // Read before stop acknowledges the event sources or powers down.
        inline for (.{
            .{ "CTRL1_XL", 0x10 },    .{ "TAP_CFG", 0x58 },
            .{ "TAP_THS_6D", 0x59 },  .{ "INT_DUR2", 0x5a },
            .{ "WAKE_UP_THS", 0x5b }, .{ "MD1_CFG", 0x5e },
            .{ "TAP_SRC", 0x1c },     .{ "FUNC_SRC1", 0x53 },
        }) |reg| {
            var value: [1]u8 = undefined;
            try raw_read(reg[1], &value);
            harness.append("SELFTEST sense imu_tap: " ++ reg[0] ++ "=0x{x:0>2}\r\n", .{value[0]});
        }
        harness.append("SELFTEST sense imu_tap: SKIP no tap within 6 s\r\n", .{});
        harness.append("SELFTEST sense imu_event_power_down: SKIP no latched tap\r\n", .{});
        try stop_imu(imu);
        return;
    }
    check(suite, "imu_tap", true, "latched single tap", .{});

    // Leave a second tap unacknowledged across power-down. This intentionally
    // bypasses stop's before/after reads to measure what the chip retains.
    harness.log("Tap again to measure the latched source after sensor power-down", .{});
    const second_deadline = now_us() + 3_000_000;
    while (now_us() < second_deadline and board.imu_int1.read() == 0) {
        harness.poll_usb();
        // The pending flag may still describe the previous event.
        time.sleep_ms(1);
    }
    if (board.imu_int1.read() == 0) {
        harness.append("SELFTEST sense imu_event_power_down: SKIP no latched tap\r\n", .{});
    } else {
        try imu_result("imu_event_power_down", "write_ctrl", imu_adapter.i2c_device().write(board.imu_address, &.{ 0x10, 0, 0 }), null);
        time.sleep_ms(10);
        var source: [1]u8 = undefined;
        try raw_read(0x1c, &source);
        check(suite, "imu_event_power_down", true, "survived={} tap_src=0x{x}", .{ source[0] & 0x40 != 0, source[0] });
    }
    try stop_imu(imu);
}

fn stop_imu(imu: IMU) !void {
    try imu_result("imu_stop", "stop", imu.stop(), &imu_driver.service_reasons);
    _ = try service_imu(imu, "imu_stop", &.{});
}

fn wait_pdm(pdm: *nrf.pdm.Pdm, comptime event: nrf.pdm.Event) bool {
    const deadline = now_us() + 100_000;
    while (now_us() < deadline) {
        if (pdm.take_event(event)) return true;
    }
    return false;
}

fn fill_mic_buffer(pdm: *nrf.pdm.Pdm) !void {
    if (!wait_pdm(pdm, .started)) return error.PdmStartTimeout;
    // Use a shorter view of a full-sized allocation so a regression cannot
    // make DMA overwrite adjacent storage.
    if (pdm.queue_buffer(mic_sink[0 .. mic_sink.len / 2])) |_| {
        return error.PdmAcceptedShortBuffer;
    } else |err| {
        if (err != error.InvalidBufferLength) return err;
    }
    try pdm.queue_buffer(&mic_sink);
    if (!wait_pdm(pdm, .end)) return error.PdmEndTimeout;
    check(suite, "pdm_buffer_length", true, "short replacement rejected", .{});
}

fn check_mic() !void {
    enable_sensor(board.mic_power_enable);
    defer board.mic_power_enable.put(0);
    // MSM261D3526H1CPM v1.2 p. 3. Allow 20 ms for power-up and choose a
    // 1.28 MHz clock within the microphone's standard performance range.
    time.sleep_ms(25);
    board.mic_data.set_pull(.down);
    defer board.mic_data.set_pull(.disabled);
    var pdm = try nrf.pdm.Pdm.init(.{
        .clk = board.mic_clk,
        .din = board.mic_data,
        .frequency = .@"1280K",
        .ratio = .Ratio80,
        .operation = .Stereo,
    });
    var dma_idle = true;
    defer if (dma_idle) {
        pdm.deinit() catch |err| check(suite, "pdm_deinit", false, "{s}", .{@errorName(err)});
    };

    try pdm.start(&mic_samples);
    const filled = fill_mic_buffer(&pdm);
    // STOPPED confirms DMA is done even if the replacement missed its boundary.
    pdm.request_stop();
    dma_idle = wait_pdm(&pdm, .stopped);
    check(suite, "pdm_stop", dma_idle, "STOPPED={}", .{dma_idle});
    try filled;
    if (!dma_idle) return;

    // Check both sampling edges separately. Stereo stores alternating samples
    // from the two edges, and the board has one mic. Drop 12 ms for the mic
    // mode-change time and decimator startup (MSM261D3526H1CPM v1.2 p. 3
    // and nRF52840 PS §6.15.4).
    const settled = mic_samples[384..];
    var min = [2]i16{ std.math.maxInt(i16), std.math.maxInt(i16) };
    var max = [2]i16{ std.math.minInt(i16), std.math.minInt(i16) };
    for (settled, 0..) |sample, i| {
        const channel = i % 2;
        min[channel] = @min(min[channel], sample);
        max[channel] = @max(max[channel], sample);
    }
    check(suite, "pdm_samples", min[0] < max[0] or min[1] < max[1], "left={d}..{d} right={d}..{d}", .{ min[0], max[0], min[1], max[1] });
    // With EDGE = LeftFalling the right slot holds the rising-edge sample. The
    // board's mic has L/R tied to ground and drives the rising edge (measured
    // on this board: board.mic_edge); the falling-edge slot reads the
    // pulled-down data line, a constant near negative full scale.
    const mic = 1 - @as(usize, @intFromBool(board.mic_edge == .LeftFalling));
    const idle = 1 - mic;
    const mic_moves = @as(i32, max[mic]) - min[mic] > 100 and min[mic] > -25_000;
    const idle_low = max[idle] < -25_000;
    check(suite, "pdm_mic_edge", mic_moves and idle_low, "mic={d}..{d} idle={d}..{d}", .{ min[mic], max[mic], min[idle], max[idle] });
}
