//! Force the startup drain deadline, then check every blocked entry twice.
//! No sleep or reset should be possible in this ownerless failure state.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const lp = hal.lp_timer;
const sleep = hal.sleep;
const p = microzig.chip.peripherals;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .logFn = hal.usb_serial_jtag.logger.log,
    .log_level = .info,
});

comptime {
    _ = microzig.export_startup();
}

pub fn init() void {
    lp.bench.startup_with_poll_limit(0);
    // Normal initialization must leave the sticky failure in place.
    hal.init();
}

fn run() !void {
    hal.gpio.num(10).apply(.{ .input_enable = true });
    const pmu = p.PMU.SLP_WAKEUP_CNTL2.raw;
    const gpio = p.GPIO.PIN10.raw;
    const ext = p.LP_AON.EXT_WAKEUP_CNTL.raw;
    const first = lp.now();
    var token: lp.Token = .{};
    for (0..2) |attempt| {
        if (lp.arm_after(&token, 512) != error.BootDrainFailed or
            lp.pending(&token) != error.BootDrainFailed or
            lp.acknowledge(&token) != error.BootDrainFailed or
            lp.disable(&token) != error.BootDrainFailed)
            return error.OwnedAfterBootFailure;
        hal.usb_serial_jtag.logger.flush(hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(150))) catch {
            // Keep the reset or sleep test bounded with no host reading.
        };
        if (sleep.enter_light_sleep(.{ .timer_ticks = 512 }) != error.BootDrainFailed or
            sleep.enter_deep_sleep(.{ .timer_ticks = 512 }) != error.BootDrainFailed or
            sleep.enter_light_sleep(.{ .digital_gpio = .{ .pin = 10, .level = 1 } }) != error.BootDrainFailed or
            sleep.enter_deep_sleep(.{ .gpio = .{ .pin = 10, .level = 1 } }) != error.BootDrainFailed)
            return error.SleepAcceptedAfterBootFailure;
        std.log.info("SELFTEST sleep_h2_boot_fault pass attempt={d}", .{attempt});
    }
    if (p.PMU.SLP_WAKEUP_CNTL2.raw != pmu or p.GPIO.PIN10.raw != gpio or p.LP_AON.EXT_WAKEUP_CNTL.raw != ext)
        return error.WakeRegistersChanged;
    if (sleep.rtc_ticks() == first) return error.ClockStopped;
}

pub fn main() void {
    hal.rom.delay_us(1_500_000);
    const passed = blk: {
        run() catch |err| {
            std.log.err("SELFTEST sleep_h2_boot_fault {s}", .{@errorName(err)});
            break :blk false;
        };
        break :blk true;
    };
    while (true) {
        std.log.info("SELFTEST sleep_h2_boot_fault DONE pass={d} fail={d}", .{
            @intFromBool(passed), @intFromBool(!passed),
        });
        hal.rom.delay_us(3_000_000);
    }
}
