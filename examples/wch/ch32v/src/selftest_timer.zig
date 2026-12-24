//! QT Py CH32V203 timer bench with internal TIM1 -> TIM3 routing.
const microzig = @import("microzig");
const usb = @import("usb_cdc.zig");
const hal = microzig.hal;
const timer = hal.timer;
const Tim1 = timer.Timer(.tim1);
const Tim3 = timer.Timer(.tim3);
const Duration = microzig.drivers.time.Duration;
const timeout: Duration = .from_ms(50);
const tim1_regs = microzig.chip.peripherals.TIM1;

// 48 MHz CK_INT on both buses, divided by 48. Up-counting periods are ARR+1
// (RM §3.3.1, §14.3.1 and §15.3.1).
const tick_prescaler = 47;
const original_period = 1000;
const changed_period = 2000;

pub const panic = microzig.panic;
pub const ch32v_usb_serial = microzig.board.selftest_serial_string;
pub const ch32v_usbd = usb.ch32v_usbd;
pub const std_options = microzig.std_options(.{});

pub const microzig_options: microzig.Options = .{ .hal = .{ .timebase = .systick } };

comptime {
    _ = microzig.export_startup();
}

pub fn main() void {
    microzig.board.init();
    usb.usb_dev.init();
    while (true) {
        if (!usb.command_received()) continue;
        i2c_dma_contention() catch |err| usb.usb_cdc_write("FAIL I2C DMA reservation: {s}\r\n", .{@errorName(err)});
        run() catch |err| usb.usb_cdc_write("FAIL timer bench: {s}\r\n", .{@errorName(err)});
    }
}

fn i2c_dma_contention() !void {
    const board = microzig.board;
    const config: hal.i2c.Config = .{
        .baud_rate = 100_000,
        .dma = .{ .tx_channel = .Ch6, .rx_channel = .Ch7 },
    };
    board.i2c_setup.apply(config);
    const bus = board.i2c_setup.instance;
    const addr: hal.i2c.Address = @fromBackingInt(0x50);
    var data: [1]u8 = .{0};
    inline for (.{ hal.dma.Channel.Ch6, hal.dma.Channel.Ch7 }) |channel| {
        try channel.reserve_peripheral();
        defer channel.release_peripheral();
        const result = if (channel == .Ch6)
            bus.write_dma(config, addr, &data, timeout)
        else
            bus.read_dma(config, addr, &data, timeout);
        const refused = if (result) |_| false else |err| err == error.DmaBusy;
        usb.usb_cdc_write("{s} I2C {s} DMA contention before START\r\n", .{
            pass(refused), if (channel == .Ch6) "TX" else "RX",
        });
    }
}

fn run() !void {
    const pwm = try Tim1.init_frequency(1000, original_period);
    defer pwm.deinit();
    const capture = try Tim3.init(.{ .prescaler = tick_prescaler, .period = 0xffff });
    defer capture.deinit();

    try pwm.pwm(.ch1, .{ .compare = original_period / 2 });
    try pwm.set_outputs_enabled(true);
    const moe = tim1_regs.BDTR.read().MOE;
    usb.usb_cdc_write("{s} TIM1 PWM MOE={} PSC={} ARR={}\r\n", .{
        pass(moe == 1 and tim1_regs.PSC.read().PSC == tick_prescaler and tim1_regs.ATRLR.raw == original_period - 1),
        moe,
        tim1_regs.PSC.read().PSC,
        tim1_regs.ATRLR.raw,
    });
    try pwm.master(.oc1ref);
    // RM §15.4.8: CC1S=11 takes the internal trigger selected by TS.
    // Let TIM3 free-run. Resetting CNT with that same trigger would make
    // capture vs. reset ordering determine the sampled value.
    try capture.capture(.ch1, .{ .source = .trc });
    try capture.slave(.{ .timer = .tim1 }, .disabled);
    capture.start();
    pwm.start();

    const first = try capture.read_capture(.ch1, timeout);
    const second = try capture.read_capture(.ch1, timeout);
    // Arm while OC1REF is high immediately after the polled rising edge.
    var single_dma: [2]u16 = undefined;
    const single = try capture.capture_dma(.ch1, .Ch6, &single_dma, timeout);
    report_period("TRC polled", second -% first, original_period);
    usb.usb_cdc_write("{s} TRC phase reference={} first measurement={}\r\n", .{
        pass(single.reference == single_dma[0] and single.samples.ptr == single_dma[1..].ptr),
        single.reference,
        single.samples[0],
    });
    var dma: [6]u16 = undefined;
    const result_dma = try capture.capture_dma(.ch1, .Ch6, &dma, timeout);
    const samples = result_dma.samples;
    for (samples[0 .. samples.len - 1], samples[1..]) |previous, current|
        report_period("TRC DMA", current -% previous, original_period);

    const repetition: u16 = @truncate(tim1_regs.RPTCR.raw);
    const compare: u16 = changed_period / 2;
    try pwm.burst_dma(.Ch5, .atrlr, 3, &.{ changed_period - 1, repetition, compare }, timeout);
    const arr = tim1_regs.ATRLR.raw;
    const rpt = tim1_regs.RPTCR.raw;
    const ccr = tim1_regs.CH1CVR.raw;
    usb.usb_cdc_write("{s} TIM1 burst ARR={} RPTCR={} CH1CVR={}\r\n", .{
        pass(arr == changed_period - 1 and rpt == repetition and ccr == compare), arr, rpt, ccr,
    });
    // Allow a preload update and a full period before measuring again.
    _ = try capture.read_capture(.ch1, timeout);
    const changed_first = try capture.read_capture(.ch1, timeout);
    const changed_second = try capture.read_capture(.ch1, timeout);
    report_period("TRC after burst", changed_second -% changed_first, changed_period);

    // This compare fits the new ARR and exceeds the original one.
    const running_pwm = pwm.pwm(.ch2, .{ .compare = changed_period * 3 / 4 });
    const rejected = if (running_pwm) |_| false else |err| err == error.Busy;
    usb.usb_cdc_write("{s} PWM running reconfiguration rejected={}\r\n", .{ pass(rejected), rejected });
    pwm.stop();
    try pwm.pwm(.ch2, .{ .compare = changed_period * 3 / 4 });
    pwm.start();
    const second_compare = tim1_regs.CH2CVR.raw;
    usb.usb_cdc_write("{s} PWM after burst CH2CVR={}\r\n", .{
        pass(second_compare == changed_period * 3 / 4), second_compare,
    });

    const expired_burst = pwm.burst_dma(.Ch5, .atrlr, 1, &.{original_period - 1}, .from_us(0));
    const expired = if (expired_burst) |_| false else |err| err == error.Timeout;
    const current_arr = tim1_regs.ATRLR.raw;
    usb.usb_cdc_write("{s} expired burst timeout={} ARR={}\r\n", .{
        pass(expired and current_arr == changed_period - 1), expired, current_arr,
    });

    const capture_regs = microzig.chip.peripherals.TIM3;
    capture_regs.DMAINTENR.modify(.{ .CC2DE = 1 });
    const request_state = capture_regs.DMAINTENR.raw;
    const request_source = capture_regs.CTLR2.raw;
    const capture_enable = capture_regs.CCER.raw;
    var busy_probe = [_]u16{ 0xa55a, 0xa55a };
    const capture_busy = capture.capture_dma(.ch1, .Ch6, &busy_probe, timeout);
    const busy_refused = if (capture_busy) |_| false else |err| err == error.Busy;
    usb.usb_cdc_write("{s} shared CCDS contention preserves capture configuration and staging\r\n", .{
        pass(busy_refused and capture_regs.DMAINTENR.raw == request_state and capture_regs.CTLR2.raw == request_source and
            capture_regs.CCER.raw == capture_enable and busy_probe[0] == 0xa55a and busy_probe[1] == 0xa55a),
    });
    capture_regs.DMAINTENR.modify(.{ .CC2DE = 0 });

    var probe = [_]u16{ 0xa55a, 0xa55a };
    const read_expired = pwm.burst_read_dma(.Ch5, .atrlr, 1, probe[0..1], .from_us(0));
    const read_refused = if (read_expired) |_| false else |err| err == error.Timeout;
    const capture_expired = capture.capture_dma(.ch1, .Ch6, &probe, .from_us(0));
    const capture_refused = if (capture_expired) |_| false else |err| err == error.Timeout;
    usb.usb_cdc_write("{s} expired burst read and capture preserve the buffer\r\n", .{
        pass(read_refused and capture_refused and probe[0] == 0xa55a and probe[1] == 0xa55a),
    });

    const sentinel: u16 = 0xa55a;
    var stack: [8]u16 = @splat(sentinel);
    const destination = stack[0..5];
    // A 2.5-period window allows a priming word and at least one
    // usable capture, even if arming produces no synthetic timestamp.
    _ = try capture.read_capture(.ch1, timeout);
    const result = capture.capture_dma(.ch1, .Ch6, destination, .from_us(5 * changed_period / 2));
    const timed_out = if (result) |_| false else |err| blk: {
        if (err != error.Timeout) return err;
        break :blk true;
    };
    const remaining = hal.dma.Channel.Ch6.get_remaining_count();
    const snapshot = stack;
    hal.time.delay_us(changed_period * 8);
    // Re-read actual memory after more edges, since DMA is outside the CPU.
    const observed: [*]const volatile u16 = &stack;
    const transferred = if (remaining <= destination.len) destination.len - remaining else 0;
    var untouched = true;
    for (snapshot, 0..) |before, index| {
        untouched = untouched and observed[index] == before;
        if (index >= transferred) untouched = untouched and before == sentinel;
    }
    usb.usb_cdc_write("{s} capture timeout={} staging words={} first word={} guard={x} stable={}\r\n", .{
        pass(timed_out and transferred > 1 and transferred < destination.len and untouched),
        timed_out,
        transferred,
        snapshot[0],
        observed[destination.len],
        untouched,
    });
    const retry = try capture.capture_dma(.ch1, .Ch6, destination[0..3], timeout);
    report_period("TRC DMA after timeout", retry.samples[1] -% retry.samples[0], changed_period);
}

fn report_period(name: []const u8, ticks: u16, expected: u16) void {
    // Consecutive captures on a free-running 1 MHz counter have one tick
    // of quantization (RM §§15.3.1, 15.3.4).
    usb.usb_cdc_write("{s} {s} period={} ticks expected={} +/-1\r\n", .{
        pass(ticks >= expected - 1 and ticks <= expected + 1), name, ticks, expected,
    });
}

fn pass(ok: bool) []const u8 {
    return if (ok) "PASS" else "FAIL";
}
