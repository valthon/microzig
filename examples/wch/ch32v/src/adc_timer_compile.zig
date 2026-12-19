//! Compile the family-specific ADC and timer paths the QT Py does not exercise.
const microzig = @import("microzig");
const hal = microzig.hal;
const timer = hal.timer;
const Duration = microzig.drivers.time.Duration;
const timeout: Duration = .from_us(100);
const v30x = @hasDecl(microzig.chip.peripherals, "TIM6");

pub const microzig_options: microzig.Options = .{
    .overwrite_hal_interrupts = true,
    .hal = .{ .use_tim2_timebase = false },
};

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

pub fn main() !void {
    hal.init();
    const boot_deadline = microzig.drivers.time.Deadline.init_relative(hal.time.get_time_since_boot(), timeout);
    try hal.systick_deadline.BootDeadline.init(boot_deadline).check();
    const Tim2 = timer.Timer(.tim2);
    const tim2 = try Tim2.init(.{ .prescaler = 0, .period = 999 });
    defer tim2.deinit();
    try tim2.compare(.ch1, .toggle, 200);
    try tim2.set_compare(.ch1, 300);
    try tim2.encoder(.ti12, 0);
    timer.debug_freeze(.{ .tim2 = true });

    const Tim5 = timer.Timer(.tim5);
    const tim5 = try Tim5.init(.{ .prescaler = 0, .period = if (v30x) 999 else 100_000 });
    defer tim5.deinit();
    try tim5.capture(.ch1, .{ .source = .indirect, .edge = .falling });
    var values: [3]Tim5.Counter = undefined;
    _ = try tim5.capture_dma(.ch1, if (v30x) .Ch5 else .Ch7, &values, timeout);
    var burst: [2]u16 = undefined;
    try tim5.burst_read_dma(if (v30x) .Ch2 else .Ch8, .psc, 2, &burst, timeout);

    if (v30x) {
        inline for (.{ timer.Instance.tim6, .tim7 }) |instance| {
            const Basic = timer.Timer(instance);
            const tim = try Basic.init_frequency(1000, 8);
            defer tim.deinit();
            try tim.master(.update);
            tim.start();
            tim.stop();
            _ = tim.count();
        }
        const Tim10 = timer.Timer(.tim10);
        const tim10 = try Tim10.init(.{ .prescaler = 0, .period = 999 });
        defer tim10.deinit();
        try tim10.configure_outputs(.{ .dead_time_ticks = 300, .break_input = .active_low });
        try tim10.pwm(.ch2, .{ .compare = 500, .complementary = true });
        try tim10.set_outputs_enabled(true);
        try tim10.burst_dma(.Ch11, .atrlr, 3, &.{ 999, 0, 500 }, timeout);
        var second = try hal.adc.Adc(.adc2).init(.{});
        defer second.deinit();
        _ = try second.read(.in0, timeout);
    }

    var first = try hal.adc.Adc(.adc1).init(.{});
    defer first.deinit();
    var sample: [1]u16 = undefined;
    try first.scan(.Ch1, &.{.in0}, &sample, timeout);
}
