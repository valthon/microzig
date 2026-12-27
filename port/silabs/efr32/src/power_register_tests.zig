const std = @import("std");
pub const port = @import("hal.zig");
const model = @import("hal/power_model.zig");
const hw = &model.device;
pub const Backend = model.Backend;

const mz = @import("microzig");
const p = mz.chip.peripherals;
const core = mz.cpu.peripherals;
const gpio = p.GPIO;
const timer = p.TIMER1;
const rtc = p.SYSRTC0;
const burtc = p.BURTC;
const bit = port.field_mask;

const Guard = struct {
    pub fn ready(_: Guard) bool {
        return false;
    }
};

fn boot(cause: u32) void {
    hw.reset();
    port.power.reset_model_state();
    port.time.reset_model_state();
    port.clocks.read_hfxo_limits();
    port.power.init(cause, false, .external_dvdd);
    port.time.init();
    if (mz.services) {
        port.clocks.enable(.semailbox);
        port.clocks.gate_barrier();
        port.se.selftest.set_mailbox_state(.idle);
        port.radioaes.selftest.set_block_state(.idle);
    }
}

test "EM1 wakes through TIMER1 channel 1" {
    boot(1);
    const until = port.time.get_time_since_boot() + 500;
    const slept = try port.power.sleep(.em1, until, Guard{});
    try std.testing.expectEqual(.deadline, slept.reason);
    try std.testing.expectEqual(.em1, slept.depth);
    try std.testing.expectEqual(@as(usize, 1), hw.light_waits);
    try std.testing.expect(port.time.get_time_since_boot() >= until);
    try std.testing.expect(!hw.pending(.TIMER1));
    try std.testing.expectEqual(@as(usize, 0), hw.timer_handlers);
    try std.testing.expect(hw.irq_enabled(.TIMER1));
    try std.testing.expectEqual(@as(u32, 0), hw.get(&timer.IF));
    try std.testing.expectEqual(bit(&timer.IEN, &.{ "CC0", "OF" }), hw.get(&timer.IEN));
}

test "entry order" {
    try deep_sleep(40);
}

test "restore order" {
    try deep_sleep(100);
}

test "restore beyond the lead" {
    try deep_sleep(2500);
}

fn deep_sleep(lock_us: u32) !void {
    if (port.options.low_power == null) return;
    boot(1 << 3);
    hw.start_sleep_clock();
    hw.dpll_lock_us = lock_us;
    const until = port.time.get_time_since_boot() + 8000;
    const slept = try port.power.sleep(.em2, until, Guard{});
    try std.testing.expectEqual(.deadline, slept.reason);
    try std.testing.expectEqual(.em2, slept.depth);
    try std.testing.expectEqual(@as(usize, 1), hw.deep_waits);
    try std.testing.expect(port.time.get_time_since_boot() >= until);
    try std.testing.expect(!hw.pending(.SYSRTC_APP));
    try std.testing.expect(!hw.irq_enabled(.SYSRTC_APP));
    try std.testing.expect(hw.dpll_locked);
    const sysclk: @TypeOf(p.CMU.SYSCLKCTRL.read()) = @bitCast(hw.get(&p.CMU.SYSCLKCTRL));
    const em01a: @TypeOf(p.CMU.EM01GRPACLKCTRL.read()) = @bitCast(hw.get(&p.CMU.EM01GRPACLKCTRL));
    const em01c: @TypeOf(p.CMU.EM01GRPCCLKCTRL.read()) = @bitCast(hw.get(&p.CMU.EM01GRPCCLKCTRL));
    try std.testing.expectEqual(.HFRCODPLL, sysclk.CLKSEL);
    try std.testing.expectEqual(.HFRCODPLL, em01a.CLKSEL);
    try std.testing.expectEqual(.HFRCODPLL, em01c.CLKSEL);
    try std.testing.expectEqual(.DIV2, sysclk.PCLKPRESC);
    try std.testing.expectEqual(.DIV2, sysclk.RHCLKPRESC);
    try std.testing.expectEqual(@as(u32, 0), hw.get(&p.HFXO0.CTRL) & bit(&p.HFXO0.CTRL, &.{"FORCEEN"}));
    try std.testing.expect(!hw.masked);
    try std.testing.expect(hw.get(&core.scb.SCR) & bit(&core.scb.SCR, &.{"SLEEPDEEP"}) == 0);
    if (lock_us > 1500) try std.testing.expectEqual(@as(usize, 0), hw.light_waits);
}

test "power init captures reset flags before clearing the cause" {
    hw.reset();
    const cause = bit(&p.EMU.RSTCAUSE, &.{"EM4"});
    hw.seed(&p.EMU.RSTCAUSE, cause);
    hw.seed(&burtc.IF, bit(&burtc.IF, &.{"COMP"}));
    hw.seed(&gpio.IF, 1 << @bitOffsetOf(@TypeOf(gpio.IF.read()), "EM4WU"));
    port.power.init(cause, true, .external_dvdd);
    try std.testing.expectEqual(@as(u32, 0), hw.get(&p.EMU.RSTCAUSE));
    try std.testing.expectEqual(port.power.reset_control_word, hw.get(&p.EMU.RSTCTRL));
    const ctrl: @TypeOf(p.EMU.CTRL.read()) = @bitCast(hw.get(&p.EMU.CTRL));
    try std.testing.expectEqual(@as(u1, 1), @backingInt(ctrl.EM2DBGEN));
    if (port.options.low_power != null) {
        try std.testing.expectEqual(.VSCALE0, ctrl.EM23VSCALE);
        try std.testing.expectEqual(port.power.Em4Wake{
            .timed = true,
            .pins = if (mz.even_only) 0 else 1,
        }, port.power.em4_wake().?);
    } else {
        try std.testing.expectEqual(.VSCALE2, ctrl.EM23VSCALE);
        try std.testing.expectEqual(null, port.power.em4_wake());
    }
}

test "retained words are checked" {
    if (port.options.low_power == null) return;
    hw.reset();
    const Retained = port.power.Retained(u32, 7);
    const value: u32 = 0x8fe1_791a;
    Retained.save(value);
    try std.testing.expectEqual(value, Retained.load().?);
    for (0..3) |i| {
        const reg = &p.BURAM.RET[i].REG;
        const original = hw.get(reg);
        for (0..32) |b| {
            hw.seed(reg, original ^ (@as(u32, 1) << @intCast(b)));
            try std.testing.expectEqual(null, Retained.load());
        }
        hw.seed(reg, original);
    }
    const OtherVersion = port.power.Retained(u32, 8);
    try std.testing.expectEqual(null, OtherVersion.load());
    hw.before_access = struct {
        fn interrupted(address: usize, write: bool) void {
            if (!write) return;
            const words = &p.BURAM.RET;
            if (address == @intFromPtr(&words[2].REG)) {
                std.debug.assert(hw.get(&words[0].REG) == 0);
            } else if (address == @intFromPtr(&words[1].REG) and hw.get(&words[0].REG) != 0) {
                const expect = @import("hal/power_rules.zig").RetainedHeader.init(7, std.mem.asBytes(&value));
                std.debug.assert(hw.get(&words[1].REG) == ~expect.checksum);
            }
        }
    }.interrupted;
    Retained.save(value);
    hw.before_access = null;
    Retained.clear();
    try std.testing.expectEqual(null, Retained.load());
}

fn assert_em4_disarmed() !void {
    try std.testing.expect(!hw.masked);
    try std.testing.expectEqual(@as(u32, 0), hw.get(&burtc.EM4WUEN));
    try std.testing.expectEqual(@as(u32, 0), hw.get(&gpio.EM4WUEN));
    try std.testing.expectEqual(@as(u32, 0), hw.get(&p.EMU.EM4CTRL));
    try std.testing.expectEqual(@as(u32, 0), hw.get(&timer.IEN) & bit(&timer.IEN, &.{"CC1"}));
    try std.testing.expectEqual(@as(u32, 0), hw.get(&timer.IF) & bit(&timer.IF, &.{"CC1"}));
    try std.testing.expect(!hw.pending(.TIMER1));
    const clock: @TypeOf(p.CMU.SYSCLKCTRL.read()) = @bitCast(hw.get(&p.CMU.SYSCLKCTRL));
    try std.testing.expectEqual(.HFRCODPLL, clock.CLKSEL);
    try std.testing.expect(hw.get(&p.LFXO.CTRL) & bit(&p.LFXO.CTRL, &.{"FORCEEN"}) != 0);
}

fn try_em4(after_us: ?u64) port.power.Em4Error!void {
    port.power.enter_em4(.{ .after_us = after_us }) catch |err| return err;
}

test "BURTC order" {
    if (port.options.low_power == null) return;
    boot(1 << 3);
    hw.start_sleep_clock();
    hw.seed(&burtc.IF, bit(&burtc.IF, &.{ "OF", "COMP" }));
    hw.seed(&burtc.IEN, bit(&burtc.IEN, &.{"COMP"}));
    hw.seed(&burtc.PRECNT, 17);
    hw.seed(&burtc.CNT, 5);
    for ([_]u64{ 12_000, 20_000 }) |us| {
        const waits = hw.light_waits;
        try std.testing.expectError(error.EntryBlocked, try_em4(us));
        try std.testing.expectEqual(waits + 1, hw.light_waits);
        const cfg: @TypeOf(burtc.CFG.read()) = @bitCast(hw.get(&burtc.CFG));
        try std.testing.expectEqual(.DIV32, cfg.CNTPRESC);
        try std.testing.expectEqual(@as(u32, 0), hw.get(&burtc.IF));
        try std.testing.expectEqual(@as(u32, 0), hw.get(&burtc.IEN));
        try std.testing.expect(hw.get(&burtc.CNT) <= 2);
        try std.testing.expectEqual(try @import("hal/power_rules.zig").burtc_ticks(us), hw.get(&burtc.COMP));
        try std.testing.expect(hw.get(&burtc.STATUS) & bit(&burtc.STATUS, &.{"RUNNING"}) != 0);
        try assert_em4_disarmed();
    }
    try std.testing.expectEqual(@as(usize, 2), hw.em4_entries);
}

test "EM4 entry sequence" {
    if (port.options.low_power == null or mz.even_only) return;
    if (@import("builtin").os.tag != .linux) return;
    const linux = std.os.linux;
    for ([_]bool{ false, true }) |timed| {
        const pid = linux.fork();
        if (pid == 0) {
            boot(1 << 3);
            hw.start_sleep_clock();
            hw.em4_blocked = false;
            const Reset = struct {
                var from_timer: bool = false;
                fn reset() noreturn {
                    const cause = hw.get(&p.EMU.RSTCAUSE);
                    hw.masked = false;
                    port.power.init(cause, false, .external_dvdd);
                    const wake = port.power.em4_wake() orelse linux.exit(2);
                    const pins: u32 = if (from_timer) 0 else 1;
                    linux.exit(if (wake.timed == from_timer and wake.pins == pins) 0 else 3);
                }
            };
            Reset.from_timer = timed;
            hw.on_em4_reset = Reset.reset;
            if (!timed) {
                hw.on_step = struct {
                    fn pin() void {
                        if (hw.em4_entries != 0) hw.drive_pin(0, 5, false);
                    }
                }.pin;
            }
            try_em4(if (timed) 12_000 else null) catch linux.exit(1);
            unreachable;
        }
        var status: i32 = 0;
        try std.testing.expectEqual(pid, linux.waitpid(@intCast(pid), &status, 0));
        try std.testing.expectEqual(@as(i32, 0), status);
    }
}

test "BURTC timeout and retry" {
    if (port.options.low_power == null) return;
    for ([_]u32{
        bit(&burtc.SYNCBUSY, &.{"CNT"}),
        bit(&burtc.SYNCBUSY, &.{"PRECNT"}),
        bit(&burtc.SYNCBUSY, &.{"COMP"}),
        bit(&burtc.SYNCBUSY, &.{"START"}),
        bit(&burtc.SYNCBUSY, &.{"STOP"}),
        0,
    }) |stuck| {
        boot(1 << 3);
        hw.start_sleep_clock();
        try std.testing.expectError(error.EntryBlocked, try_em4(12_000));
        hw.stuck_register = if (stuck == 0) @intFromPtr(&burtc.EN) else @intFromPtr(&burtc.SYNCBUSY);
        hw.stuck_bits = if (stuck == 0) bit(&burtc.EN, &.{"DISABLING"}) else stuck;
        for (0..2) |_| {
            const before = hw.micros;
            try std.testing.expectError(error.ClockStopped, try_em4(12_000));
            try assert_em4_disarmed();
            try std.testing.expect(hw.micros - before < 6500);
        }
        hw.stuck_register = null;
        try std.testing.expectError(error.EntryBlocked, try_em4(12_000));
        try std.testing.expectEqual(@as(usize, 2), hw.em4_entries);
    }
    boot(1 << 3);
    hw.start_sleep_clock();
    hw.burtc_start_stalled = true;
    for (0..2) |_| {
        try std.testing.expectError(error.ClockStopped, try_em4(12_000));
        try assert_em4_disarmed();
    }
    hw.burtc_start_stalled = false;
    try std.testing.expectError(error.EntryBlocked, try_em4(12_000));
}

test "EM4 refusals change nothing" {
    if (port.options.low_power == null or mz.even_only) return;
    boot(1 << 3);
    hw.start_sleep_clock();
    try std.testing.expectError(error.EntryBlocked, try_em4(20_000));
    const enable = hw.get(&burtc.EN);
    const compare = hw.get(&burtc.COMP);
    hw.seed(&core.dcb.DHCSR, 1);
    try std.testing.expectError(error.DebuggerAttached, try_em4(11_000));
    hw.seed(&core.dcb.DHCSR, 0);
    hw.drive_pin(0, 5, false);
    try std.testing.expectError(error.WakeActive, try_em4(11_000));
    try std.testing.expectError(error.TooShort, try_em4(0));
    try std.testing.expectEqual(enable, hw.get(&burtc.EN));
    try std.testing.expectEqual(compare, hw.get(&burtc.COMP));
    try assert_em4_disarmed();
}

test "EM4 errors have one outcome" {
    if (port.options.low_power == null or mz.even_only) return;
    boot(1 << 3);
    hw.start_sleep_clock();
    hw.before_access = struct {
        fn pulse(address: usize, write: bool) void {
            if (write or address != @intFromPtr(&gpio.P0.DIN) or hw.get(&gpio.EM4WUEN) == 0) return;
            hw.before_access = null;
            hw.drive_pin(0, 5, false);
            hw.drive_pin(0, 5, true);
        }
    }.pulse;
    try std.testing.expectError(error.WakeActive, try_em4(15_000));
    try assert_em4_disarmed();
    try std.testing.expectError(error.EntryBlocked, try_em4(null));
    try assert_em4_disarmed();
}

test "shared GPIO cleanup delivers application events only" {
    if (port.options.low_power == null) return;
    for ([_]bool{ false, true }) |application| {
        boot(1 << 3);
        if (application) {
            hw.enable_irq(.GPIO_EVEN);
            hw.seed(&gpio.EXTIRISE, 1 << 2);
            hw.seed(&gpio.EXTIPINSELL, 2 << 8);
            hw.seed(&gpio.IEN, 1 << 2);
        }
        hw.on_step = struct {
            fn pulse() void {
                if (hw.light_waits == 0) return;
                hw.on_step = null;
                hw.drive_pin(0, 5, false);
                hw.drive_pin(0, 5, true);
                hw.drive_pin(0, 2, true);
                hw.drive_pin(0, 2, false);
            }
        }.pulse;
        const slept = try port.power.sleep(.em1, 2000, Guard{});
        try std.testing.expectEqual(.pin, slept.reason);
        try std.testing.expectEqual(@as(usize, @intFromBool(application)), hw.gpio_handlers[0]);
        try std.testing.expectEqual(if (application) @as(u32, 1 << 2) else 0, hw.gpio_flags_delivered);
        try std.testing.expectEqual(if (application) @as(u32, 1 << 2) else 0, hw.get(&gpio.IEN));
    }
}

test "a wake pin is never missed" {
    if (port.options.low_power == null or mz.even_only) return;
    const before_access = struct {
        var pin_index: usize = 0;

        fn pulse(address: usize, write: bool) void {
            if (write or address != @intFromPtr(&gpio.P0.DIN)) return;
            hw.before_access = null;
            drive();
        }

        fn drive() void {
            switch (pin_index) {
                0 => {
                    hw.drive_pin(0, 5, false);
                    hw.drive_pin(0, 5, true);
                },
                1 => {
                    hw.drive_pin(1, 3, true);
                    hw.drive_pin(1, 3, false);
                },
                2 => {
                    hw.drive_pin(2, 0, false);
                    hw.drive_pin(2, 0, true);
                },
                3 => {
                    hw.drive_pin(3, 2, true);
                    hw.drive_pin(3, 2, false);
                },
                4 => {
                    hw.drive_pin(0, 9, true);
                    hw.drive_pin(0, 9, false);
                },
                else => unreachable,
            }
        }
    };
    for (0..5) |pin| {
        for ([_]bool{ false, true }) |in_wait| {
            boot(1 << 3);
            before_access.pin_index = pin;
            if (in_wait) {
                hw.on_step = struct {
                    fn pulse() void {
                        if (hw.light_waits == 0) return;
                        hw.on_step = null;
                        before_access.drive();
                    }
                }.pulse;
            } else hw.before_access = before_access.pulse;
            const slept = try port.power.sleep(.em1, 2000, Guard{});
            try std.testing.expectEqual(.pin, slept.reason);
            try std.testing.expect(port.time.get_time_since_boot() < 1000);
            try std.testing.expectEqual([2]usize{ 0, 0 }, hw.gpio_handlers);
            try std.testing.expectEqual(@as(u32, 0), hw.get(&gpio.IEN));
            try std.testing.expectEqual(@as(u32, 0), hw.get(&gpio.EXTIRISE));
            try std.testing.expectEqual(@as(u32, 0), hw.get(&gpio.EXTIFALL));
            try std.testing.expectEqual(@as(u32, 0), hw.get(&gpio.EM4WUEN));
        }
    }
}

test "channel 1 with a half period" {
    boot(1 << 3);
    const boundary = port.time.Boundary.half_period;
    _ = port.time.preset_boundary_for_selftest(boundary);
    hw.seed(&timer.CNT, 0x7fff_ffb0);
    hw.before_access = struct {
        fn check(address: usize, write: bool) void {
            if (!write or address != @intFromPtr(&core.nvic.ICPR[0]) or hw.light_waits == 0) return;
            // GPIO teardown drains other bits in the same NVIC word.
            if (port.options.low_power == null or hw.get(&gpio.IEN) != 0)
                std.debug.assert(hw.get(&timer.IF) & bit(&timer.IF, &.{"CC0"}) == 0);
        }
    }.check;
    const until = port.time.get_time_since_boot() + 79;
    const slept = try port.power.sleep(.em1, until, Guard{});
    try std.testing.expectEqual(.interrupt, slept.reason);
    const sample = port.time.boundary_sample_for_selftest();
    try std.testing.expectEqual(boundary.event(), sample.interrupts);
    try std.testing.expectEqual(@as(u32, 1), sample.epoch);
    try std.testing.expectEqual(@as(usize, 1), hw.timer_handlers);
}

test "a GPIO pulse during disarm still ends sleep" {
    if (port.options.low_power == null) return;
    boot(1 << 3);
    hw.before_access = struct {
        var pulse_at: u32 = 0;

        fn disarm(address: usize, write: bool) void {
            if (!write or address != @intFromPtr(&gpio.IEN) + 0x2000 or hw.light_waits == 0) return;
            hw.before_access = null;
            pulse_at = hw.micros + 2;
            hw.on_step = pulse;
        }

        fn pulse() void {
            if (hw.micros != pulse_at) return;
            hw.on_step = null;
            hw.drive_pin(0, 5, false);
            hw.drive_pin(0, 5, true);
        }
    }.disarm;
    const slept = try port.power.sleep(.em1, 2000, Guard{});
    try std.testing.expectEqual(.pin, slept.reason);
    try std.testing.expectEqual([2]usize{ 0, 0 }, hw.gpio_handlers);
}

test "deadline passes while arming EM1" {
    boot(1 << 3);
    port.time.ensure_alarm();
    hw.before_access = struct {
        fn pass_deadline(address: usize, write: bool) void {
            if (address != @intFromPtr(&timer.CC[1].OC) or !write) return;
            hw.before_access = null;
            hw.seed(&timer.CNT, hw.get(&timer.CNT) + 80);
        }
    }.pass_deadline;
    const until = port.time.get_time_since_boot() + 50;
    const slept = try port.power.sleep(.em1, until, Guard{});
    try std.testing.expectEqual(.deadline, slept.reason);
    try std.testing.expectEqual(@as(usize, 0), hw.light_waits);
    try std.testing.expect(hw.before_access == null);
}

test "LFXO ready at every step" {
    if (port.options.low_power == null) return;
    for (20..95) |delay| {
        boot(1 << 3);
        hw.lfxo_at = hw.micros + @as(u32, @intCast(delay));
        const until = port.time.get_time_since_boot() + 8500;
        const slept = try port.power.sleep(.em2, until, Guard{});
        try std.testing.expectEqual(.deadline, slept.reason);
        try std.testing.expectEqual(.em2, slept.depth);
        try std.testing.expect(!hw.pending(.LFXO));
        try std.testing.expect(!hw.irq_enabled(.LFXO));
        try std.testing.expectEqual(@as(u32, 0), hw.get(&p.LFXO.IEN));
        try std.testing.expectEqual(@as(u32, 0), hw.get(&rtc.GRP0_IEN));
    }
}

test "SYSRTC arm order" {
    if (port.options.low_power == null) return;
    boot(1 << 3);
    hw.start_sleep_clock();
    hw.seed(&rtc.GRP0_IF, bit(&rtc.GRP0_IF, &.{"CMP0"}));
    hw.pend(.SYSRTC_APP);
    const slept = try port.power.sleep(.em2, 8500, Guard{});
    try std.testing.expectEqual(.em2, slept.depth);
    try std.testing.expectEqual(@as(usize, 1), hw.deep_waits);
    try std.testing.expectEqual(@as(u32, 0), hw.get(&rtc.GRP0_IEN));
    try std.testing.expectEqual(@as(u32, 0), hw.get(&rtc.GRP0_IF));
    try std.testing.expect(!hw.pending(.SYSRTC_APP));
    try std.testing.expect(!hw.irq_enabled(.SYSRTC_APP));
}

test "SYSRTC target passes" {
    if (port.options.low_power == null) return;
    for ([_]usize{ @intFromPtr(&rtc.GRP0_CMP0VALUE), @intFromPtr(&p.CMU.DPLLREFCLKCTRL) }) |target| {
        boot(1 << 3);
        hw.start_sleep_clock();
        hw.seed(&rtc.CNT, 0xffff_fff0);
        const Jump = struct {
            var address_to_watch: usize = 0;

            fn pass_target(address: usize, write: bool) void {
                if (!write or address != address_to_watch) return;
                hw.before_access = null;
                hw.seed(&rtc.CNT, hw.get(&rtc.CNT) +% 300);
            }
        };
        Jump.address_to_watch = target;
        hw.before_access = Jump.pass_target;
        const slept = try port.power.sleep(.em2, 4000, Guard{});
        try std.testing.expectEqual(.deadline, slept.reason);
        try std.testing.expectEqual(@as(usize, 0), hw.deep_waits);
        try std.testing.expect(!hw.pending(.SYSRTC_APP));
        try std.testing.expect(!hw.irq_enabled(.SYSRTC_APP));
    }
}

test "interrupt at every step" {
    if (port.options.low_power == null) return;
    for (25..100) |delay| {
        boot(1 << 3);
        hw.seed(&gpio.EXTIRISE, 1 << 3);
        hw.seed(&gpio.EXTIPINSELL, 3 << 12);
        hw.seed(&gpio.IEN, 1 << 3);
        hw.enable_irq(.GPIO_ODD);
        hw.start_sleep_clock();
        const Interrupt = struct {
            var at: u32 = 0;
            fn fire() void {
                if (hw.micros != at) return;
                hw.on_step = null;
                hw.drive_pin(0, 3, true);
            }
        };
        Interrupt.at = hw.micros + @as(u32, @intCast(delay));
        hw.on_step = Interrupt.fire;
        const slept = try port.power.sleep(.em2, 8500, Guard{});
        try std.testing.expectEqual(.interrupt, slept.reason);
        try std.testing.expectEqual(@as(usize, 1), hw.gpio_handlers[1]);
        try std.testing.expectEqual(@as(u32, 1 << 3), hw.get(&gpio.IEN));
        try std.testing.expect(hw.dpll_locked);
        try std.testing.expect(!hw.masked);
    }
}

test "foreground and the guard share the actual interrupt mask" {
    boot(1 << 3);
    hw.in_handler = true;
    try std.testing.expectError(error.NotForeground, port.power.sleep(.em1, 900, Guard{}));
    if (port.options.low_power != null)
        try std.testing.expectError(error.NotForeground, try_em4(12_000));
    hw.in_handler = false;
    const Reentry = struct {
        pub fn ready(_: @This()) bool {
            const nested = port.power.sleep(.em1, null, Guard{});
            std.testing.expectError(error.NotForeground, nested) catch unreachable;
            return true;
        }
    };
    const slept = try port.power.sleep(.em1, null, Reentry{});
    try std.testing.expectEqual(.ready, slept.reason);
    try std.testing.expect(!hw.masked);
    try std.testing.expectEqual(@as(usize, 0), hw.light_waits);
}

test "idle checks respect the peripheral gate and live status" {
    if (port.options.low_power == null) return;
    inline for ([_]port.clocks.Gate{ .timer0, .usart0 }) |gate| {
        boot(1 << 3);
        hw.start_sleep_clock();
        // Both status words would hold EM1 if read through the open gate.
        hw.seed(&p.TIMER0.STATUS, bit(&p.TIMER0.STATUS, &.{"RUNNING"}));
        hw.seed(&p.USART0.STATUS, bit(&p.USART0.STATUS, &.{"TXENS"}));
        port.clocks.enable(gate);
        port.clocks.gate_barrier();
        const slept = try port.power.sleep(.em2, 8500, Guard{});
        try std.testing.expectEqual(.em1, slept.depth);
        try std.testing.expectEqual(if (gate == .timer0) port.ownership.Peripheral.TIMER0 else .USART0, slept.held_by.peripheral);
        try std.testing.expectError(error.Busy, try_em4(12_000));
    }
}

test "pending application interrupts remain visible in every NVIC bank" {
    inline for (.{ mz.cpu.Interrupt.TIMER0, .HOSTMAILBOX, .KEYSCAN }) |line| {
        boot(1 << 3);
        const Interrupt = struct {
            pub fn ready(_: @This()) bool {
                hw.enable_irq(line);
                hw.pend(line);
                return false;
            }
        };
        const slept = try port.power.sleep(.em1, 900, Interrupt{});
        try std.testing.expectEqual(.interrupt, slept.reason);
        try std.testing.expectEqual(.awake, slept.depth);
        try std.testing.expect(hw.pending(line));
    }
    for ([_]u32{
        bit(&core.scb.ICSR, &.{"PENDSTSET"}),
        bit(&core.scb.ICSR, &.{"PENDSVSET"}),
    }) |pending| {
        boot(1 << 3);
        hw.seed(&core.scb.ICSR, pending);
        const slept = try port.power.sleep(.em1, 900, Guard{});
        try std.testing.expectEqual(.interrupt, slept.reason);
        try std.testing.expectEqual(.awake, slept.depth);
    }
}

test "EM1-only sleep leaves a configured channel 1 owner's compare alone" {
    if (port.options.low_power != null) return;
    boot(1 << 3);
    const alarm = bit(&timer.IF, &.{"CC1"});
    hw.seed(&timer.IEN, hw.get(&timer.IEN) | alarm);
    hw.seed(&timer.CC[1].OC, 9000);
    const slept = try port.power.sleep(.em1, 500, Guard{});
    try std.testing.expectEqual(.awake, slept.depth);
    try std.testing.expectEqual(.deadline, slept.reason);
    try std.testing.expectEqual(@as(usize, 0), hw.light_waits);
    try std.testing.expectEqual(@as(u32, 9000), hw.get(&timer.CC[1].OC));
    try std.testing.expect(hw.get(&timer.IEN) & alarm != 0);

    const PendingAlarm = struct {
        pub fn ready(_: @This()) bool {
            hw.seed(&timer.IF, alarm);
            return false;
        }
    };
    const pending = try port.power.sleep(.em1, 1000, PendingAlarm{});
    try std.testing.expectEqual(.interrupt, pending.reason);
    try std.testing.expectEqual(.awake, pending.depth);
    try std.testing.expect(hw.get(&timer.IF) & alarm != 0);
}

test "a shared GPIO request re-pends if it arrives at NVIC clear" {
    if (port.options.low_power == null) return;
    boot(1 << 3);
    hw.enable_irq(.GPIO_EVEN);
    hw.seed(&gpio.EXTIRISE, 1 << 2);
    hw.seed(&gpio.EXTIPINSELL, 2 << 8);
    hw.seed(&gpio.IEN, 1 << 2);
    hw.before_access = struct {
        fn at_clear(address: usize, write: bool) void {
            if (!write or address != @intFromPtr(&core.nvic.ICPR[0]) or hw.light_waits == 0) return;
            // The alarm also writes this bank. Wait for GPIO sources to
            // be disarmed before injecting the application edge.
            if (hw.get(&gpio.IEN) != 1 << 2) return;
            hw.before_access = null;
            hw.drive_pin(0, 2, true);
            hw.drive_pin(0, 2, false);
        }
    }.at_clear;
    const slept = try port.power.sleep(.em1, 1500, Guard{});
    try std.testing.expectEqual(.interrupt, slept.reason);
    try std.testing.expectEqual(@as(usize, 1), hw.gpio_handlers[0]);
    try std.testing.expectEqual(@as(u32, 1 << 2), hw.gpio_flags_delivered);
}

test "every wait is bounded" {
    if (port.options.low_power == null) return;
    for ([_]struct { address: usize, mask: u32 }{
        .{ .address = @intFromPtr(&rtc.SYNCBUSY), .mask = bit(&rtc.SYNCBUSY, &.{"START"}) },
        .{ .address = @intFromPtr(&rtc.GRP0_SYNCBUSY), .mask = bit(&rtc.GRP0_SYNCBUSY, &.{"CTRL"}) },
        .{ .address = @intFromPtr(&rtc.GRP0_SYNCBUSY), .mask = bit(&rtc.GRP0_SYNCBUSY, &.{"CMP0VALUE"}) },
    }) |fault| {
        boot(1 << 3);
        hw.start_sleep_clock();
        hw.stuck_register = fault.address;
        hw.stuck_bits = fault.mask;
        const slept = try port.power.sleep(.em2, 9000, Guard{});
        try std.testing.expectEqual(.deadline, slept.reason);
        try std.testing.expectEqual(.em1, slept.depth);
        try std.testing.expectEqual(.low_frequency_clock, slept.held_by);
        try std.testing.expect(!hw.pending(.SYSRTC_APP));
    }
}

test "GPIO detection arms the requested edge and removes stale routes" {
    if (port.options.low_power == null or mz.even_only) return;
    boot(1 << 3);
    const exti = (1 << 0) | (1 << 4) | (1 << 8);
    hw.seed(&gpio.EXTIRISE, exti);
    hw.seed(&gpio.EXTIFALL, exti);
    // PC0, PD2: RM Table 24.2 and DS Table 6.5.
    const em4 = (1 << 6) | (1 << 9);
    const enable_shift = @bitOffsetOf(@TypeOf(gpio.EM4WUEN.read()), "EM4WUEN");
    const polarity_shift = @bitOffsetOf(@TypeOf(gpio.EM4WUPOL.read()), "EM4WUPOL");
    hw.seed(&gpio.EM4WUEN, em4 << enable_shift);
    hw.seed(&gpio.EM4WUPOL, 1 << (6 + polarity_shift));
    hw.seed(&gpio.IF, exti | (em4 << @bitOffsetOf(@TypeOf(gpio.IF.read()), "EM4WU")));
    hw.before_access = struct {
        fn verify(address: usize, write: bool) void {
            if (write and address == @intFromPtr(&gpio.EXTIPSELL)) {
                std.debug.assert(hw.get(&gpio.EXTIRISE) & exti == 0);
                std.debug.assert(hw.get(&gpio.EXTIFALL) & exti == 0);
                std.debug.assert(hw.get(&gpio.EM4WUEN) & (em4 << enable_shift) == 0);
            }
            if (!write and address == @intFromPtr(&gpio.P0.DIN)) {
                hw.before_access = null;
                std.debug.assert(hw.get(&gpio.EXTIRISE) == (1 << 0) | (1 << 8));
                std.debug.assert(hw.get(&gpio.EXTIFALL) == 1 << 4);
                std.debug.assert(hw.get(&gpio.EM4WUPOL) == 1 << (9 + polarity_shift));
            }
        }
    }.verify;
    const slept = try port.power.sleep(.em1, 550, Guard{});
    try std.testing.expectEqual(.deadline, slept.reason);
    try std.testing.expect(hw.before_access == null);
}

test "EM4 GPIO polarity is valid before entry" {
    if (port.options.low_power == null or mz.even_only) return;
    boot(1 << 3);
    hw.start_sleep_clock();
    const enable_shift = @bitOffsetOf(@TypeOf(gpio.EM4WUEN.read()), "EM4WUEN");
    const polarity_shift = @bitOffsetOf(@TypeOf(gpio.EM4WUPOL.read()), "EM4WUPOL");
    hw.seed(&gpio.EM4WUEN, ((1 << 0) | (1 << 9)) << enable_shift);
    hw.seed(&gpio.EM4WUPOL, 1 << polarity_shift);
    hw.seed(&gpio.IF, 1 << @bitOffsetOf(@TypeOf(gpio.IF.read()), "EM4WU"));
    hw.seed(&burtc.EM4WUEN, bit(&burtc.EM4WUEN, &.{"COMPEM4WUEN"}));
    hw.before_access = struct {
        fn verify(address: usize, write: bool) void {
            if (!write) return;
            if (address == @intFromPtr(&gpio.EM4WUPOL) + 0x2000)
                std.debug.assert(hw.get(&gpio.EM4WUEN) == 0);
            if (address != @intFromPtr(&p.EMU.EM4CTRL)) return;
            hw.before_access = null;
            std.debug.assert(hw.get(&gpio.EM4WUEN) == ((1 << 0) | (1 << 9)) << enable_shift);
            std.debug.assert(hw.get(&gpio.EM4WUPOL) == (1 << 9) << polarity_shift);
            std.debug.assert(hw.get(&burtc.EM4WUEN) == 0);
            std.debug.assert(hw.get(&p.LFXO.CTRL) & bit(&p.LFXO.CTRL, &.{"FORCEEN"}) == 0);
        }
    }.verify;
    try std.testing.expectError(error.EntryBlocked, try_em4(null));
    try std.testing.expect(hw.before_access == null);
}

test "an old EM23 flag cannot turn a pending interrupt into deep sleep" {
    if (port.options.low_power == null) return;
    boot(1 << 3);
    hw.start_sleep_clock();
    hw.enable_irq(.GPIO_EVEN);
    hw.seed(&gpio.EXTIRISE, 1 << 2);
    hw.seed(&gpio.EXTIPINSELL, 2 << 8);
    hw.seed(&gpio.IEN, 1 << 2);
    hw.seed(&p.EMU.IF, bit(&p.EMU.IF, &.{"EM23WAKEUP"}));
    hw.before_access = struct {
        fn edge(address: usize, write: bool) void {
            if (!write or address != @intFromPtr(&p.CMU.DPLLREFCLKCTRL)) return;
            hw.before_access = null;
            hw.drive_pin(0, 2, true);
        }
    }.edge;
    const slept = try port.power.sleep(.em2, 8500, Guard{});
    try std.testing.expectEqual(.interrupt, slept.reason);
    try std.testing.expectEqual(.em1, slept.depth);
    try std.testing.expectEqual(@as(usize, 1), hw.gpio_handlers[0]);
}

test "GPIO teardown clears both pending lines and keeps application enables" {
    if (port.options.low_power == null or mz.even_only) return;
    inline for (.{ mz.cpu.Interrupt.GPIO_EVEN, .GPIO_ODD }) |line| {
        for ([_]bool{ false, true }) |enabled| {
            boot(1 << 3);
            if (enabled) hw.enable_irq(line);
            hw.on_step = struct {
                fn pulse() void {
                    if (hw.light_waits == 0) return;
                    hw.on_step = null;
                    if (line == .GPIO_EVEN) {
                        hw.drive_pin(0, 5, false);
                        hw.drive_pin(0, 5, true);
                    } else {
                        hw.drive_pin(3, 2, true);
                        hw.drive_pin(3, 2, false);
                    }
                }
            }.pulse;
            const slept = try port.power.sleep(.em1, 900, Guard{});
            try std.testing.expectEqual(.pin, slept.reason);
            try std.testing.expectEqual(enabled, hw.irq_enabled(line));
            try std.testing.expect(!hw.pending(line));
            try std.testing.expectEqual([2]usize{ 0, 0 }, hw.gpio_handlers);
        }
    }
}

test "a single even wake pin needs only its own NVIC line" {
    if (!mz.even_only) return;
    boot(1 << 3);
    hw.on_step = struct {
        fn edge() void {
            if (hw.light_waits == 0) return;
            hw.on_step = null;
            std.debug.assert(hw.irq_enabled(.GPIO_EVEN));
            std.debug.assert(!hw.irq_enabled(.GPIO_ODD));
            hw.drive_pin(0, 5, false);
            hw.drive_pin(0, 5, true);
        }
    }.edge;
    const slept = try port.power.sleep(.em1, 1000, Guard{});
    try std.testing.expectEqual(.pin, slept.reason);
    try std.testing.expect(port.time.get_time_since_boot() < 500);
    try std.testing.expect(!hw.irq_enabled(.GPIO_EVEN));
    try std.testing.expect(!hw.pending(.GPIO_EVEN));
}

test "the last GPIO disarm removes a flag latched during teardown" {
    if (port.options.low_power == null) return;
    boot(1 << 3);
    hw.before_access = struct {
        fn edge(address: usize, write: bool) void {
            if (!write or address != @intFromPtr(&gpio.EXTIFALL) + 0x2000 or hw.light_waits == 0) return;
            hw.before_access = null;
            hw.drive_pin(0, 5, false);
            hw.drive_pin(0, 5, true);
        }
    }.edge;
    const slept = try port.power.sleep(.em1, 500, Guard{});
    try std.testing.expectEqual(.deadline, slept.reason);
    try std.testing.expect(hw.before_access == null);
    try std.testing.expectEqual(@as(u32, 0), hw.get(&gpio.IF));
}

test "time init clears stale flags and installs the time-base configuration" {
    hw.reset();
    port.time.reset_model_state();
    hw.masked = true;
    const events = bit(&timer.IF, &.{ "CC0", "OF" });
    hw.seed(&timer.IF, events);
    hw.seed(&timer.CNT, 1234);
    hw.pend(.TIMER1);
    port.time.init();
    try std.testing.expect(!hw.pending(.TIMER1));
    try std.testing.expectEqual(@as(u32, 0), hw.get(&timer.IF));
    try std.testing.expectEqual(events, hw.get(&timer.IEN));
    try std.testing.expectEqual(@as(u32, 0x70), hw.get(&core.nvic.IPR[@backingInt(mz.cpu.Interrupt.TIMER1)]));
    try std.testing.expectEqual(@as(u32, 0xffff_ffff), hw.get(&timer.TOP));
    try std.testing.expectEqual(@as(u32, 0x8000_0000), hw.get(&timer.CC[0].OC));
    const cfg: @TypeOf(timer.CC[0].CFG.read()) = @bitCast(hw.get(&timer.CC[0].CFG));
    try std.testing.expectEqual(.OUTPUTCOMPARE, cfg.MODE);
    try std.testing.expect(port.time.get_time_since_boot() < 10);
}

test "lazy EM1 alarm setup restores TIMER1 after its disable" {
    if (port.options.low_power != null) return;
    boot(1 << 3);
    port.time.ensure_alarm();
    try std.testing.expectEqual(@as(u32, 0xffff_ffff), hw.get(&timer.TOP));
    try std.testing.expectEqual(@as(u32, 0x8000_0000), hw.get(&timer.CC[0].OC));
    hw.before_access = struct {
        fn check(address: usize, write: bool) void {
            std.debug.assert(!write or address != @intFromPtr(&timer.EN));
        }
    }.check;
    port.time.ensure_alarm();
    try std.testing.expect(!hw.masked);
}

test "TIMER1 restores past a boundary without delivering a stale flag" {
    if (port.options.low_power == null) return;
    boot(1 << 3);
    hw.start_sleep_clock();
    hw.before_access = struct {
        fn boundary(address: usize, write: bool) void {
            if (!write or address != @intFromPtr(&timer.CNT) or hw.deep_waits == 0) return;
            hw.before_access = null;
            hw.seed(&timer.IF, bit(&timer.IF, &.{"CC0"}));
        }
    }.boundary;
    const until = port.time.get_time_since_boot() + 8000;
    const slept = try port.power.sleep(.em2, until, Guard{});
    try std.testing.expectEqual(.deadline, slept.reason);
    try std.testing.expectEqual(.em2, slept.depth);
    try std.testing.expectEqual(@as(u32, 0), port.time.boundary_sample_for_selftest().epoch);
    try std.testing.expectEqual(@as(u32, 0), hw.get(&timer.IF));
}

test "a restore beside a half period or a wrap counts it once" {
    if (port.options.low_power == null) return;
    const half: u64 = 1 << 31;
    for ([_]u64{ half, 2 * half, 3 * half }) |boundary| {
        for ([_]u64{ boundary - 1, boundary, boundary + 1 }) |stamp| {
            boot(1 << 3);
            hw.start_sleep_clock();
            port.power.selftest.set_restore_trial(stamp);
            const slept = try port.power.sleep(.em2, port.time.get_time_since_boot() + 8000, Guard{});
            try std.testing.expectEqual(.em2, slept.depth);
            const now = port.time.get_time_since_boot();
            try std.testing.expect(now >= stamp and now - stamp < 1000);
        }
    }
}

test "a pin pulse between two parts is reported with any other end" {
    if (port.options.low_power == null or mz.even_only) return;
    const Ready = struct {
        var parts: u32 = 0;
        with_guard: bool,

        /// The second question comes after the first part.
        pub fn ready(self: @This()) bool {
            parts += 1;
            if (parts != 2) return false;
            hw.drive_pin(0, 5, false);
            hw.drive_pin(0, 5, true);
            if (!self.with_guard) hw.drive_pin(0, 2, true);
            return self.with_guard;
        }
    };
    for ([_]bool{ false, true }) |with_guard| {
        boot(1 << 3);
        hw.start_sleep_clock();
        hw.enable_irq(.GPIO_EVEN);
        hw.seed(&gpio.EXTIRISE, 1 << 2);
        hw.seed(&gpio.EXTIPINSELL, 2 << 8);
        hw.seed(&gpio.IEN, 1 << 2);
        Ready.parts = 0;
        const slept = try port.power.sleep(.em2, port.time.get_time_since_boot() + 8000, Ready{ .with_guard = with_guard });
        try std.testing.expectEqual(@as(u32, 2), Ready.parts);
        try std.testing.expectEqual(.pin, slept.reason);
        try std.testing.expectEqual(@as(usize, @intFromBool(!with_guard)), hw.gpio_handlers[0]);
    }
}

test "a held pin is reported by a call that does not sleep" {
    if (port.options.low_power == null) return;
    const Ready = struct {
        is_ready: bool,
        pub fn ready(self: @This()) bool {
            return self.is_ready;
        }
    };
    for ([_]bool{ true, false }) |is_ready| {
        for ([_]bool{ true, false }) |held| {
            boot(1 << 3);
            hw.drive_pin(0, 5, !held);
            const slept = try port.power.sleep(.em1, 0, Ready{ .is_ready = is_ready });
            const other: port.power.Reason = if (is_ready) .ready else .deadline;
            try std.testing.expectEqual(if (held) .pin else other, slept.reason);
            try std.testing.expectEqual(.awake, slept.depth);
        }
    }
}

test "the waits of a restore fit the overrun bound" {
    if (port.options.low_power == null) return;
    boot(1 << 3);
    // The budgets count cycles for 22 MHz. FSRCO is at least 17.2 MHz (DS Table 4.28).
    const waits: u64 = 2 * port.clocks.dpll_limit_us + port.clocks.hfxo_wake_limit_us + 2 * 1000;
    try std.testing.expect(waits * 220 / 172 < port.power.max_overrun_us);
}

test "a crystal that does not start after a sleep panics within its limit" {
    if (port.options.low_power == null or mz.even_only) return;
    if (@import("builtin").os.tag != .linux) return;
    const linux = std.os.linux;
    const pid = linux.fork();
    if (pid == 0) {
        boot(1 << 3);
        hw.start_sleep_clock();
        hw.hfxo_start_us = 1_000_000;
        const OnAbort = struct {
            var started: u64 = 0;
            fn wake(address: usize, write: bool) void {
                if (!write or hw.deep_waits == 0 or address & ~@as(usize, 0x3000) != @intFromPtr(&p.HFXO0.CTRL)) return;
                hw.before_access = null;
                started = hw.micros;
            }
            fn check(_: linux.SIG) callconv(.c) void {
                if (started == 0) linux.exit(3);
                linux.exit(if (hw.micros - started > 4_175 and hw.micros - started < 5_500) 0 else 5);
            }
        };
        hw.before_access = OnAbort.wake;
        if (linux.sigaction(.ABRT, &.{
            .handler = .{ .handler = OnAbort.check },
            .mask = std.mem.zeroes(linux.sigset_t),
            .flags = 0,
        }, null) != 0) linux.exit(2);
        _ = linux.close(2);
        _ = port.power.sleep(.em2, 8000, Guard{}) catch linux.exit(4);
        linux.exit(1);
    }
    var status: i32 = 0;
    try std.testing.expectEqual(pid, linux.waitpid(@intCast(pid), &status, 0));
    try std.testing.expectEqual(@as(i32, 0), status);
}

test "a stalled SYSRTC restore panics on safe clocks" {
    if (port.options.low_power == null or mz.even_only) return;
    if (@import("builtin").os.tag != .linux) return;
    const linux = std.os.linux;
    const pid = linux.fork();
    if (pid == 0) {
        boot(1 << 3);
        hw.start_sleep_clock();
        hw.seed(&p.MSC.READCTRL, 0);
        hw.before_access = struct {
            fn stop_slow_clock(address: usize, write: bool) void {
                if (!write or hw.deep_waits == 0 or address != @intFromPtr(&p.CMU.DPLLREFCLKCTRL)) return;
                hw.before_access = null;
                hw.slow_stopped = true;
            }
        }.stop_slow_clock;
        const OnAbort = struct {
            fn check(_: linux.SIG) callconv(.c) void {
                const cpu: @TypeOf(p.CMU.SYSCLKCTRL.read()) = @bitCast(hw.get(&p.CMU.SYSCLKCTRL));
                const flash: @TypeOf(p.MSC.READCTRL.read()) = @bitCast(hw.get(&p.MSC.READCTRL));
                if (cpu.CLKSEL != .FSRCO or flash.MODE != .WS1 or !hw.masked or !hw.barrier) linux.exit(3);
                linux.exit(0);
            }
        };
        if (linux.sigaction(.ABRT, &.{
            .handler = .{ .handler = OnAbort.check },
            .mask = std.mem.zeroes(linux.sigset_t),
            .flags = 0,
        }, null) != 0) linux.exit(2);
        _ = linux.close(2);
        _ = port.power.sleep(.em2, 8000, Guard{}) catch linux.exit(4);
        linux.exit(1);
    }
    var status: i32 = 0;
    try std.testing.expectEqual(pid, linux.waitpid(@intCast(pid), &status, 0));
    try std.testing.expectEqual(@as(i32, 0), status);
}

test "SYSRTC starts an already enabled counter without changing CFG" {
    if (port.options.low_power == null or mz.even_only) return;
    boot(1 << 3);
    hw.start_sleep_clock();
    hw.seed(&rtc.EN, bit(&rtc.EN, &.{"EN"}));
    const slept = try port.power.sleep(.em2, 8000, Guard{});
    try std.testing.expectEqual(.em2, slept.depth);
    try std.testing.expectEqual(@as(usize, 1), hw.deep_waits);
}

test "starting SYSRTC clears stale configuration" {
    if (port.options.low_power == null or mz.even_only) return;
    boot(1 << 3);
    hw.start_sleep_clock();
    hw.seed(&rtc.CFG, bit(&rtc.CFG, &.{"DEBUGRUN"}));
    _ = try port.power.sleep(.em2, 8000, Guard{});
    try std.testing.expectEqual(@as(u32, 0), hw.get(&rtc.CFG));
}

test "the reset recovery window keeps the initial deadline in EM1" {
    if (port.options.low_power == null) return;
    boot(bit(&p.EMU.RSTCAUSE, &.{"POR"}));
    hw.start_sleep_clock();
    const slept = try port.power.sleep(.em2, 500, Guard{});
    try std.testing.expectEqual(.em1, slept.depth);
    try std.testing.expectEqual(.debug_window, slept.held_by);
    try std.testing.expectEqual(@as(usize, 0), hw.deep_waits);
}

test "EM4 requires a timed alarm when no wake pin supports it" {
    if (!mz.even_only) return;
    boot(1 << 3);
    try std.testing.expectError(error.NoWakeSource, try_em4(null));
    try std.testing.expectEqual(@as(usize, 0), hw.em4_entries);
}

test "EM4 waits for a timed alarm clock and rejects a passed compare" {
    if (port.options.low_power == null or mz.even_only) return;
    boot(1 << 3);
    hw.lfxo_at = hw.micros + 100;
    hw.before_access = struct {
        fn match(address: usize, write: bool) void {
            if (write or address != @intFromPtr(&burtc.IF)) return;
            hw.before_access = null;
            hw.seed(&burtc.IF, bit(&burtc.IF, &.{"COMP"}));
        }
    }.match;
    try std.testing.expectError(error.TooShort, try_em4(12_000));
    try std.testing.expect(hw.light_waits != 0);
    try std.testing.expectEqual(@as(usize, 0), hw.em4_entries);
    try std.testing.expect(!hw.irq_enabled(.LFXO));
    try assert_em4_disarmed();
}

test "a second sleep leaves the pending SYSRTC compare transfer alone" {
    if (port.options.low_power == null or mz.even_only) return;
    boot(1 << 3);
    hw.start_sleep_clock();
    hw.stuck_register = @intFromPtr(&rtc.GRP0_SYNCBUSY);
    hw.stuck_bits = bit(&rtc.GRP0_SYNCBUSY, &.{"CMP0VALUE"});
    for (0..2) |_| {
        const until = port.time.get_time_since_boot() + 9000;
        const slept = try port.power.sleep(.em2, until, Guard{});
        try std.testing.expectEqual(.em1, slept.depth);
        try std.testing.expectEqual(.low_frequency_clock, slept.held_by);
        try std.testing.expect(!hw.pending(.SYSRTC_APP));
    }
    hw.stuck_register = null;
    const until = port.time.get_time_since_boot() + 9000;
    const slept = try port.power.sleep(.em2, until, Guard{});
    try std.testing.expectEqual(.em2, slept.depth);
}

test "TIMER1 restore retries when the prepared slow clock edge has passed" {
    if (port.options.low_power == null or mz.even_only) return;
    boot(1 << 3);
    hw.start_sleep_clock();
    const Trial = struct {
        var restores: u8 = 0;

        fn advance(address: usize, write: bool) void {
            if (!write or address != @intFromPtr(&timer.CNT) or hw.deep_waits == 0) return;
            restores += 1;
            if (restores == 1) hw.seed(&rtc.CNT, hw.get(&rtc.CNT) +% 2);
        }
    };
    Trial.restores = 0;
    hw.before_access = Trial.advance;
    const slept = try port.power.sleep(.em2, 8500, Guard{});
    try std.testing.expectEqual(.deadline, slept.reason);
    try std.testing.expectEqual(.em2, slept.depth);
    try std.testing.expectEqual(@as(u8, 2), Trial.restores);
}

// The MG24 RAIL archive is Cortex-M33 code. Fake its status result at
// the vendor ABI while exercising the production HAL query and handle.
export fn sl_rail_is_initialized(handle: *anyopaque) bool {
    std.debug.assert(@intFromPtr(handle) == 0xffff_ffff);
    return hw.radio_active;
}

test "initialized RAIL holds EM1 and refuses EM4 before any admission writes" {
    if (!mz.services) return;
    boot(1 << 3);
    hw.start_sleep_clock();
    hw.radio_active = true;
    const until = port.time.get_time_since_boot() + 8000;
    const active = try port.power.sleep(.em2, until, Guard{});
    try std.testing.expectEqual(.em1, active.depth);
    try std.testing.expectEqual(.radio, active.held_by);
    try std.testing.expectEqual(@as(usize, 0), hw.deep_waits);
    const gates = hw.get(&p.CMU.CLKEN0);
    try std.testing.expectError(error.RadioOn, try_em4(12_000));
    try std.testing.expectEqual(gates, hw.get(&p.CMU.CLKEN0));
    try std.testing.expect(!hw.masked);

    hw.radio_active = false;
    const quiet = try port.power.sleep(.em2, until + 8000, Guard{});
    try std.testing.expectEqual(.em2, quiet.depth);
}

test "the Secure Engine preflight takes one unmasked look per EM2 attempt" {
    if (!mz.services) return;
    for ([_]enum { running, late }{ .running, .late }) |state| {
        boot(1 << 3);
        hw.start_sleep_clock();
        switch (state) {
            .running => port.se.selftest.set_mailbox_state(.running),
            .late => port.se.selftest.set_mailbox_state(.late),
        }
        const light = try port.power.sleep(.em1, 500, Guard{});
        try std.testing.expectEqual(.em1, light.depth);
        try std.testing.expectEqual(@as(usize, 0), hw.mailbox_looks);

        hw.looks_at_wait = null;
        const busy = try port.power.sleep(.em2, 1300, Guard{});
        try std.testing.expectEqual(.em1, busy.depth);
        try std.testing.expectEqual(.SEMAILBOX, busy.held_by.peripheral);
        try std.testing.expectEqual(@as(usize, 1), hw.looks_at_wait.?);
        try std.testing.expectEqual(@as(usize, 0), hw.mailbox_answers);
        try std.testing.expect(!port.se.selftest.job_answered());
        const looks = hw.mailbox_looks;
        try std.testing.expectError(error.Busy, try_em4(12_000));
        try std.testing.expectEqual(looks + 1, hw.mailbox_looks);

        hw.mailbox_answer_at = hw.micros + 500;
        const until = port.time.get_time_since_boot() + 8000;
        const answered = try port.power.sleep(.em2, until, Guard{});
        try std.testing.expectEqual(.em2, answered.depth);
        try std.testing.expectEqual(.none, answered.held_by);
        try std.testing.expectEqual(@as(usize, 1), hw.mailbox_answers);
        try std.testing.expectEqual(state == .running, port.se.selftest.job_answered());
    }
}

test "a ready Secure Engine response wins the zero-budget look" {
    if (!mz.services) return;
    const mailbox = p.SEMAILBOX_HOST;
    boot(1 << 3);
    hw.start_sleep_clock();
    port.se.selftest.set_mailbox_state(.running);
    hw.seed(&mailbox.RX_STATUS, bit(&mailbox.RX_STATUS, &.{"RXINT"}));
    const asleep = try port.power.sleep(.em2, 8000, Guard{});
    try std.testing.expectEqual(.em2, asleep.depth);
    try std.testing.expectEqual(@as(?usize, 1), hw.looks_at_wait);
    try std.testing.expectEqual(@as(usize, 1), hw.mailbox_answers);
    try std.testing.expect(port.se.selftest.job_answered());
}

test "running and late RADIOAES blocks hold EM1 and refuse EM4" {
    if (!mz.services) return;
    const aes = p.RADIOAES;
    for ([_]enum { running, late, hidden }{ .running, .late, .hidden }) |state| {
        boot(1 << 3);
        hw.start_sleep_clock();
        const late = state != .running;
        port.radioaes.selftest.set_block_state(if (late) .late else .running);
        port.radioaes.selftest.hide_idle = state == .hidden;
        defer port.radioaes.selftest.hide_idle = false;
        if (state != .hidden) hw.seed(&aes.STATUS, bit(&aes.STATUS, &.{"FETCHERBSY"}));

        const busy = try port.power.sleep(.em2, 3400, Guard{});
        try std.testing.expectEqual(.em1, busy.depth);
        try std.testing.expectEqual(.RADIOAES, busy.held_by.peripheral);
        try std.testing.expectEqual(@as(usize, 0), hw.deep_waits);
        const looks = hw.aes_looks;
        if (late) {
            try std.testing.expect(looks > 0);
        } else {
            try std.testing.expectEqual(@as(usize, 0), looks);
        }

        try std.testing.expectError(error.Busy, try_em4(12_000));
        try std.testing.expectEqual(looks + @intFromBool(late), hw.aes_looks);
        try std.testing.expectEqual(@as(usize, 0), hw.aes_barriers);
        try std.testing.expectEqual(@as(usize, 0), hw.em4_entries);
        try std.testing.expect(!hw.masked);

        hw.seed(&aes.STATUS, 0);
        port.radioaes.selftest.hide_idle = false;
        if (state == .running) port.radioaes.selftest.set_block_state(.idle);
        const quiet = try port.power.sleep(.em2, port.time.get_time_since_boot() + 8000, Guard{});
        try std.testing.expectEqual(.em2, quiet.depth);
        try std.testing.expectEqual(.none, quiet.held_by);
        try std.testing.expectEqual(@as(usize, @intFromBool(late)), hw.aes_barriers);
        try std.testing.expectEqual(looks + 2 * @as(usize, @intFromBool(late)), hw.aes_looks);
        try std.testing.expectError(error.EntryBlocked, try_em4(12_000));
        try std.testing.expectEqual(@as(usize, 1), hw.em4_entries);
    }
}

test "application EM2 wake interrupts reach their handlers after restore" {
    if (port.options.low_power == null or mz.even_only) return;
    // RM Table 12.3. SYSRTC_APP belongs to the sleep driver and its compare
    // is consumed before unmasking. SYSRTC_SEQ is the other SYSRTC vector.
    inline for ([_]mz.cpu.Interrupt{
        .LETIMER0,   .LFXO,       .LFRCO, .WDOG0, .WDOG1,     .I2C0,
        .EUSART0_RX, .EUSART0_TX, .IADC,  .ACMP0, .ACMP1,     .VDAC0,
        .VDAC1,      .SYSRTC_SEQ, .BURTC, .EMU,   .GPIO_EVEN, .GPIO_ODD,
    }) |line| {
        boot(1 << 3);
        hw.start_sleep_clock();
        const Trial = struct {
            var calls: usize = 0;

            fn pend() void {
                if (!hw.sleeping_deep) return;
                hw.on_step = null;
                if (line == .BURTC) {
                    hw.seed(&burtc.IF, bit(&burtc.IF, &.{"COMP"}));
                } else if (line == .GPIO_EVEN or line == .GPIO_ODD) {
                    hw.seed(&gpio.IF, @as(u32, 1) << (if (line == .GPIO_EVEN) 2 else 3));
                } else {
                    hw.pend(line);
                }
            }

            fn handle(delivered: mz.cpu.Interrupt) void {
                std.debug.assert(delivered == line and hw.in_handler and !hw.masked);
                std.debug.assert(hw.dpll_locked);
                calls += 1;
                if (line == .BURTC)
                    @import("hal/power_bus.zig").Bus.alias_bits(&burtc.IF, .clear, &.{"COMP"});
            }
        };
        Trial.calls = 0;
        hw.application_handler = Trial.handle;
        hw.enable_irq(line);
        if (line == .BURTC) {
            port.clocks.enable(.burtc);
            port.clocks.gate_barrier();
            hw.seed(&burtc.IEN, bit(&burtc.IEN, &.{"COMP"}));
        } else if (line == .GPIO_EVEN or line == .GPIO_ODD) {
            hw.seed(&gpio.IEN, @as(u32, 1) << (if (line == .GPIO_EVEN) 2 else 3));
        }
        hw.on_step = Trial.pend;

        const until = port.time.get_time_since_boot() + 8500;
        const slept = try port.power.sleep(.em2, until, Guard{});
        try std.testing.expectEqual(.em2, slept.depth);
        try std.testing.expectEqual(.interrupt, slept.reason);
        try std.testing.expectEqual(@as(usize, 1), hw.deep_waits);
        try std.testing.expect(port.time.get_time_since_boot() < until);
        if (line == .GPIO_EVEN or line == .GPIO_ODD) {
            try std.testing.expectEqual(@as(usize, 1), hw.gpio_handlers[@intFromBool(line == .GPIO_ODD)]);
        } else {
            try std.testing.expectEqual(@as(usize, 1), Trial.calls);
        }
        try std.testing.expect(!hw.pending(line));
        try std.testing.expect(hw.irq_enabled(line));
    }
}

test "a hidden Secure Engine response keeps EM4 busy" {
    if (!mz.services) return;
    const mailbox = p.SEMAILBOX_HOST;
    boot(1 << 3);
    hw.start_sleep_clock();
    port.se.selftest.set_mailbox_state(.late);
    hw.seed(&mailbox.RX_STATUS, bit(&mailbox.RX_STATUS, &.{"RXINT"}));
    port.se.selftest.hide_responses = true;
    defer port.se.selftest.hide_responses = false;
    try std.testing.expectError(error.Busy, try_em4(12_000));
    try std.testing.expectEqual(@as(usize, 0), hw.mailbox_looks);
    try std.testing.expectEqual(@as(usize, 0), hw.mailbox_answers);
    port.se.selftest.hide_responses = false;
    try std.testing.expectError(error.EntryBlocked, try_em4(12_000));
    try std.testing.expectEqual(@as(usize, 1), hw.mailbox_answers);
}
