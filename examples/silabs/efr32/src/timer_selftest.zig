const mz = @import("microzig");
const hal = mz.hal;
const clocks = hal.clocks;
const timer = hal.timer;
const selftest = @import("selftest.zig");
const p = mz.chip.peripherals;
const capture = p.TIMER2;
const pad = mz.board.user_led;
const outputs: [3]?timer.Output = .{ .{ .pin = pad, .inverted = true, .idle_high = true }, null, null };

pub const microzig_options: mz.Options = .{ .hal = .{
    .claims = &.{
        .{ .owner = "TIMER0 test", .resources = timer.resources(.TIMER0, outputs) },
        .{ .owner = "TIMER2 capture", .resources = &.{
            .{ .peripheral = .TIMER2 },
            .{ .sync_prs_channel = 0 },
            .{ .sync_prs_channel = 1 },
        } },
    },
} };
pub const panic = mz.panic;

comptime {
    mz.export_startup();
}

const Driver = timer.Timer(.TIMER0, outputs);
const Error = timer.Error || error{ CaptureTimeout, Overcapture };

fn limit(us: u32) clocks.Deadline {
    return clocks.cpu_deadline(us);
}

pub fn main() void {
    selftest.reopen_console();
    var results: selftest.Results = .{};
    run(&results) catch |err| results.check("TIMER operation", false, "{s}", .{@errorName(err)});
    results.repeat("timer_selftest");
}

fn run(results: *selftest.Results) Error!void {
    var timer0: Driver = .{};
    defer timer0.deinit() catch @panic("TIMER0 shutdown timed out");
    _ = try timer0.start_counter(2_000_000, limit(100));
    const before = try timer0.count(limit(100));
    hal.time.sleep_us(50);
    const after = try timer0.count(limit(100));
    results.check("free-running count advances", before != after, "{d} to {d}", .{ before, after });
    _ = try timer0.stop(limit(100));
    const stopped = try timer0.count(limit(100));
    hal.time.sleep_us(50);
    results.check("stopped count stays stable", stopped == try timer0.count(limit(100)), "{d}", .{stopped});

    // The completed shot leaves a stopped counter and consumes its latch.
    _ = try timer0.start_compare(2_000_000, 100, limit(100));
    const outcome = try timer0.wait_compare(limit(500));
    results.check("one fresh compare completion", outcome == .completed and try timer0.stop(limit(100)) == null, "{s}", .{@tagName(outcome)});
    _ = try timer0.start_compare(2_000_000, 10_000, limit(100));
    const cancelled = try timer0.stop(limit(100));
    results.check("new shot cancels without stale completion", cancelled == .cancelled, "explicit stop", .{});

    for ([_]enum { zero, interior, full }{ .zero, .interior, .full }) |duty_kind| {
        const source = clocks.kernel_clock(.timer0).source_hz;
        const period = (source + 9) / 10;
        const duty = switch (duty_kind) {
            .zero => 0,
            .interior => period / 2,
            .full => period,
        };
        const timing = try timer0.configure_pwm(10, .{ duty, 0, 0 }, limit(100));
        const pre = pad.get();
        const pre_count = try timer0.count(limit(100));
        try timer0.start_pwm(limit(100));
        const first = try pad_at(&timer0, timing.period_ticks / 4, timing.period_ticks * 3 / 8);
        const second = try pad_at(&timer0, timing.period_ticks * 3 / 4, timing.period_ticks * 7 / 8);
        _ = try timer0.stop(limit(100));
        results.check("PWM routed pad before START", pre_count == 0 and pre == (duty_kind == .zero), "{s}", .{@tagName(duty_kind)});
        results.check("PWM first period early phase", first == (duty_kind == .zero), "{s}", .{@tagName(duty_kind)});
        results.check("PWM first period late phase", second == (duty_kind != .full), "{s}", .{@tagName(duty_kind)});
        results.check("PWM stopped pad idle", pad.get(), "{s}", .{@tagName(duty_kind)});
    }
    try run_capture(&timer0, results);
}

fn pad_at(timer0: *Driver, first: u32, last: u32) Error!?bool {
    const deadline = limit(100_000);
    for (0..deadline.budget) |_| {
        const before = try timer0.count(deadline);
        if (@backingInt(p.TIMER0.IF.read().OF) != 0 or before > last) return null;
        if (before >= first) {
            const level = pad.get();
            const after = try timer0.count(deadline);
            if (after < before or after > last or @backingInt(p.TIMER0.IF.read().OF) != 0) return null;
            return level;
        }
        if (deadline.expired()) break;
    }
    return null;
}

// RM §§4.2.4.4.3 and 19.4. CC.CTRL, CNT, TOP and CMD share SYNCBUSY.
fn wait_capture_sync(deadline: clocks.Deadline) Error!void {
    if (!clocks.wait_bits(&capture.STATUS, &.{"SYNCBUSY"}, false, deadline) or deadline.expired())
        return error.Timeout;
}

fn disable_capture(deadline: clocks.Deadline) Error!void {
    if (@backingInt(capture.EN.read().EN) != 0) {
        if (!clocks.wait_bits(&capture.STATUS, &.{"SYNCBUSY"}, false, deadline)) return error.Timeout;
        capture.EN.write(hal.register_value(&capture.EN, .{ .EN = 0 }));
    }
    if (!clocks.wait_bits(&capture.EN, &.{ "EN", "DISABLING" }, false, deadline)) return error.Timeout;
}

fn setup_capture(divisor: u32, deadline: clocks.Deadline) Error!void {
    clocks.enable(.prs);
    clocks.enable(.timer2);
    try disable_capture(deadline);
    if (deadline.expired()) return error.Timeout;
    // RM Table 13.4 and §§13.5.64–65: TIMER0 CC0 pulse and OF.
    const prs = p.PRS;
    prs.SYNC_CH[0].CTRL.write(hal.register_value(&prs.SYNC_CH[0].CTRL, .{ .SOURCESEL = 1, .SIGSEL = 2 }));
    prs.SYNC_CH[1].CTRL.write(hal.register_value(&prs.SYNC_CH[1].CTRL, .{ .SOURCESEL = 1, .SIGSEL = 1 }));
    prs.CONSUMER_TIMER2_CC0.write(hal.register_value(&prs.CONSUMER_TIMER2_CC0, .{ .SPRSSEL = 0 }));
    prs.CONSUMER_TIMER2_CC1.write(hal.register_value(&prs.CONSUMER_TIMER2_CC1, .{ .SPRSSEL = 1 }));
    capture.CFG.write(hal.register_value(&capture.CFG, .{ .PRESC = divisor - 1 }));
    for (capture.CC[0..2]) |*cc|
        cc.CFG.write(hal.register_value(&cc.CFG, .{ .MODE = .INPUTCAPTURE, .INSEL = .PRSSYNC }));
    capture.EN.write(hal.register_value(&capture.EN, .{ .EN = 1 }));
    for (capture.CC[0..2]) |*cc| {
        try wait_capture_sync(deadline);
        cc.CTRL.write(hal.register_value(&cc.CTRL, .{ .ICEDGE = .RISING, .ICEVCTRL = .EVERYEDGE }));
    }
    try wait_capture_sync(deadline);
    capture.CNT.write(hal.register_value(&capture.CNT, .{ .CNT = 0 }));
    try wait_capture_sync(deadline);
    capture.TOP.write(hal.register_value(&capture.TOP, .{ .TOP = 0xffff }));
    hal.write_alias_bits(&capture.IF, .clear, &.{ "CC0", "CC1", "ICFOF0", "ICFOF1" });
    try wait_capture_sync(deadline);
    capture.CMD.write(hal.register_value(&capture.CMD, .{ .START = 1 }));
}

fn quiet_capture() void {
    disable_capture(limit(100)) catch @panic("TIMER2 shutdown timed out");
    const prs = p.PRS;
    for (0..2) |i| prs.SYNC_CH[i].CTRL.write(hal.register_value(&prs.SYNC_CH[i].CTRL, .{}));
    clocks.disable(.timer2);
}

fn check_capture_fault() Error!void {
    const flags = capture.IF.read();
    if (@backingInt(flags.ICFOF0) != 0 or @backingInt(flags.ICFOF1) != 0) return error.Overcapture;
}

fn read_capture(comptime channel: usize, deadline: clocks.Deadline) Error!u16 {
    for (0..@max(deadline.budget, 1)) |_| {
        try check_capture_fault();
        const status = capture.STATUS.read();
        const empty = if (channel == 0) status.ICFEMPTY0 else status.ICFEMPTY1;
        if (@backingInt(empty) == 0) return @backingInt(capture.CC[channel].ICF.read().ICF);
        if (deadline.expired()) break;
    }
    return error.CaptureTimeout;
}

fn near(measured: u16, expected: u32) bool {
    // Independent counter phase and PRS edge observation can quantize a delta.
    return @abs(@as(i32, measured) - @as(i32, @intCast(expected))) <= 1;
}

fn run_capture(timer0: *Driver, results: *selftest.Results) Error!void {
    const source = clocks.kernel_clock(.timer0).source_hz;
    const period = (source + 999) / 1000;
    const old = period / 4;
    const new = period / 2;
    const timing = try timer0.configure_pwm(1000, .{ old, 0, 0 }, limit(100));
    const divisor = (timing.period_ticks + 65534) / 65535;
    defer quiet_capture();
    try setup_capture(divisor, limit(100));
    // Stop the producer before capture teardown on error paths too.
    errdefer _ = timer0.stop(limit(100)) catch @panic("TIMER0 stop timed out");
    const time_before = hal.time.get_time_since_boot();
    try timer0.start_pwm(limit(100));
    const deadline = limit(6000);
    _ = try read_capture(0, deadline);
    const wrap0 = try read_capture(1, deadline);
    try timer0.set_duty(0, period * 3 / 8, limit(100));
    try timer0.set_duty(0, new, limit(100));
    const old_edge = try read_capture(0, deadline);
    const wrap1 = try read_capture(1, deadline);
    const new_edge = try read_capture(0, deadline);
    _ = try timer0.stop(limit(100));
    try check_capture_fault();

    // Drain residual events only once their producer has stopped.
    inline for (0..2) |channel| {
        for (0..4) |_| {
            _ = read_capture(channel, limit(0)) catch |err| switch (err) {
                error.CaptureTimeout => break,
                else => return err,
            };
        }
    }
    hal.time.sleep_us(2500);
    try check_capture_fault();
    const status = capture.STATUS.read();
    results.check("PRS capture period", near(wrap1 -% wrap0, timing.period_ticks / divisor), "{d}", .{wrap1 -% wrap0});
    results.check("PRS compare offset before buffered update", near(old_edge -% wrap0, old / divisor), "{d}", .{old_edge -% wrap0});
    results.check("PRS compare offset after buffered update", near(new_edge -% wrap1, new / divisor), "{d}", .{new_edge -% wrap1});
    results.check("no captures after producer stop", @backingInt(status.ICFEMPTY0) != 0 and @backingInt(status.ICFEMPTY1) != 0, "capture FIFOs empty", .{});
    results.check("TIMER1 still advances", hal.time.get_time_since_boot() > time_before, "time base", .{});
}
