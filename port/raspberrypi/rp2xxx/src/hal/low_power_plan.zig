const std = @import("std");

pub const Phase = enum(u32) { boot, active, check, prepare, asleep, power_down_wait, power_down_committed, restore, restore_failed };

pub fn check_wake_configuration(phase: Phase, tick_source: bool) error{Busy}!void {
    switch (phase) {
        .boot, .active => {},
        .restore_failed => if (tick_source) return error.Busy,
        else => return error.Busy,
    }
}

test "only tick-source setters stay busy until recovery completes" {
    try check_wake_configuration(.boot, true);
    try std.testing.expectError(error.Busy, check_wake_configuration(.restore_failed, true));
    try check_wake_configuration(.restore_failed, false);
    try std.testing.expectError(error.Busy, check_wake_configuration(.restore, false));
    try check_wake_configuration(.active, true);
}

pub fn system_lead(now: u64, target: u64) error{ DeadlineTooClose, DeadlineTooFar }!u31 {
    if (target <= now) return error.DeadlineTooClose;
    const lead = target - now;
    if (lead >= 1 << 31) return error.DeadlineTooFar;
    return @intCast(lead);
}

pub fn system_missed(now: u32, target: u32, fired: bool) bool {
    return !fired and @as(i32, @bitCast(target -% now)) <= 0;
}

pub fn check_lead(now: u64, target: u64, lead: u64) error{DeadlineTooClose}!void {
    if (target < now or target - now < lead) return error.DeadlineTooClose;
}

pub fn absolute_missed(now: u64, target: u64, fired: bool) bool {
    return now >= target and !fired;
}

// RP2040 §4.8.2: the RTC treats every fourth year as a leap year, including
// century years. C2 excludes FORCE_NOTLEAPYEAR.
pub fn rtc_seconds(date: anytype) u64 {
    const year: u32 = date.year;
    const month = date.month;
    const month_start = [_]u16{ 0, 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
    const leap_day: u32 = @intFromBool(year % 4 == 0 and month > 2);
    const earlier_leap_days = (year + 3) / 4;
    const days = year * 365 + earlier_leap_days + month_start[month] + leap_day + (date.day -| 1);
    return @as(u64, days) * 86400 + @as(u32, date.hour) * 3600 + @as(u32, date.minute) * 60 + date.second;
}

test "rtc seconds across year end" {
    const Date = struct { year: u12, month: u4, day: u5, hour: u5, minute: u6, second: u6 };
    for ([_]u12{ 2024, 2025 }) |year| {
        const before: Date = .{ .year = year, .month = 12, .day = 31, .hour = 23, .minute = 59, .second = 59 };
        const midnight: Date = .{ .year = year + 1, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0 };
        var after = midnight;
        after.second = 1;
        const start = rtc_seconds(before);
        try std.testing.expectError(error.DeadlineTooClose, check_lead(start, rtc_seconds(midnight), 2));
        try check_lead(start, rtc_seconds(after), 2);
        try std.testing.expectEqual(1000, (rtc_seconds(midnight) - start) * 1000);
        try std.testing.expectEqual(2000, (rtc_seconds(after) - start) * 1000);
    }
}

pub fn rtc_running(active: bool, dormant_clock_running: bool) bool {
    return active and dormant_clock_running;
}

test "timer deadline boundaries" {
    try std.testing.expectError(error.DeadlineTooClose, system_lead(12, 11));
    try std.testing.expectError(error.DeadlineTooClose, system_lead(12, 12));
    try std.testing.expectEqual((1 << 31) - 1, try system_lead(12, 12 + (1 << 31) - 1));
    try std.testing.expectError(error.DeadlineTooFar, system_lead(12, 12 + (1 << 31)));
    try std.testing.expect(!system_missed(0xffff_ffff, 0, false));
    try std.testing.expect(system_missed(0, 0, false));
    try std.testing.expect(!system_missed(1, 0, true));
}

test "aon lead rejects now + lead - 1" {
    try std.testing.expectError(error.DeadlineTooClose, check_lead(100, 109, 10));
    try check_lead(100, 110, 10);
    try std.testing.expect(absolute_missed(110, 110, false));
    try std.testing.expect(!absolute_missed(110, 110, true));
}

test "rtc dormant needs running clk_rtc" {
    try std.testing.expect(!rtc_running(true, false));
    try std.testing.expect(!rtc_running(false, true));
    try std.testing.expect(rtc_running(true, true));
    try std.testing.expectError(error.DeadlineTooClose, check_lead(12, 13, 2));
    try check_lead(12, 14, 2);
}

pub const Core1State = enum(u8) { bootrom_wait, running, parked, unparking, parking, fifo_push };

pub fn core1_busy(state: Core1State) bool {
    return state != .bootrom_wait and state != .parked;
}

pub const OwnershipError = error{ WakeSourceOwned, WakeIrqForced, WakeIrqPending, WakePinUnusable };

pub fn check_owned(owned: bool) error{WakeSourceOwned}!void {
    if (owned) return error.WakeSourceOwned;
}

pub fn check_alarm_ownership(rtc: bool, aon: bool, timer: bool, powman: bool) error{WakeSourceOwned}!void {
    try check_owned(rtc or aon or timer or powman);
}

pub fn check_gpio_route(bank0: bool, qspi: bool, requested_pin: bool, forced: bool) OwnershipError!void {
    if (forced) return error.WakeIrqForced;
    try check_owned(bank0 or qspi or requested_pin);
}

pub fn check_pad(input: bool, isolated: bool) error{WakePinUnusable}!void {
    if (!input or isolated) return error.WakePinUnusable;
}

pub fn check_line(enabled: bool, forced: bool, pending: bool) OwnershipError!void {
    if (forced) return error.WakeIrqForced;
    if (pending) return error.WakeIrqPending;
    try check_owned(enabled);
}

pub fn check_rtc_date(date: anytype) error{InvalidDeadline}!void {
    const days = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (date.year > 4095 or date.month < 1 or date.month > 12 or date.day < 1 or
        date.hour > 23 or date.minute > 59 or date.second > 59) return error.InvalidDeadline;
    const leap: u8 = @intFromBool(date.month == 2 and date.year % 4 == 0);
    if (date.day > days[date.month - 1] + leap) return error.InvalidDeadline;
}

pub fn capture_systick(ctrl: anytype) @TypeOf(ctrl.read()) {
    return ctrl.read();
}

pub fn mask_systick(saved: anytype) @TypeOf(saved) {
    var masked = saved;
    masked.TICKINT = 0;
    return masked;
}

pub fn application_pending(enabled_pending: u64, exclude: u64, external_enabled: bool) bool {
    return external_enabled and enabled_pending & ~exclude != 0;
}

test "any_irq with meie clear at entry disables application lines" {
    try std.testing.expect(!application_pending(3, 1, false));
    try std.testing.expect(!application_pending(1, 1, true));
    try std.testing.expect(application_pending(3, 1, true));
}

pub fn release_rtc(device: anytype) void {
    device.disable_irq();
    device.clear_pending();
    device.disable_match();
}

pub const Watchdog = struct {
    enabled: bool,
    mode: enum { sleep, dormant, power_down },
    timer_lead_us: ?u64 = null,
    prepare_us: u32 = 0,
    same_tick: bool = true,
    debug_agrees: bool = true,
    tracked: bool = true,
    dormant_freezes: bool = true,
    restore_us: u32 = 0,
    remaining_us: u24 = 0,

    pub fn check(state: Watchdog) error{WatchdogConflict}!void {
        if (!state.enabled) return;
        if (!state.same_tick or !state.debug_agrees or !state.tracked) return error.WatchdogConflict;
        const spending: u64 = switch (state.mode) {
            .power_down => return error.WatchdogConflict,
            .sleep => state.timer_lead_us orelse return error.WatchdogConflict,
            .dormant => if (state.dormant_freezes) state.restore_us else return error.WatchdogConflict,
        };
        if (spending +| state.prepare_us +| 1000 > state.remaining_us) return error.WatchdogConflict;
    }
};

/// A failed entry remains in place. The next attempt walks only that entry
/// and other entries that have not yet completed.
pub const Restore = struct {
    wake: bool = false,
    cancel: bool = false,
    clocks: bool = false,
    tick: bool = false,
    enables: bool = false,

    pub const Step = enum { wake, cancel, clocks, tick, enables };

    pub fn has(self: Restore, step: Step) bool {
        return switch (step) {
            inline else => |s| @field(self, @tagName(s)),
        };
    }

    pub fn finish(self: *Restore, step: Step) void {
        switch (step) {
            inline else => |s| @field(self, @tagName(s)) = false,
        }
    }

    pub fn walk(self: *Restore, operations: anytype) error{Timeout}!void {
        var timed_out = false;
        inline for (comptime std.meta.tags(Step)) |step| {
            if (self.has(step)) {
                if (operations.run(step)) |_| self.finish(step) else |_| {
                    timed_out = true;
                }
            }
        }
        if (timed_out) return error.Timeout;
    }
};

test "check refuses armed alarm outside request" {
    try std.testing.expectError(error.WakeSourceOwned, check_alarm_ownership(true, false, false, false));
    try std.testing.expectError(error.WakeSourceOwned, check_alarm_ownership(false, true, false, false));
    try std.testing.expectError(error.WakeSourceOwned, check_alarm_ownership(false, false, true, false));
    try std.testing.expectError(error.WakeSourceOwned, check_alarm_ownership(false, false, false, true));
    try check_alarm_ownership(false, false, false, false);
}

test "check refuses foreign gpio route" {
    try std.testing.expectError(error.WakeSourceOwned, check_gpio_route(true, false, false, false));
    try std.testing.expectError(error.WakeSourceOwned, check_gpio_route(false, false, true, false));
    try std.testing.expectError(error.WakeIrqForced, check_gpio_route(false, false, false, true));
}

test "check refuses qspi dormant enable" {
    try std.testing.expectError(error.WakeSourceOwned, check_gpio_route(false, true, false, false));
}

test "check refuses unusable pad" {
    try std.testing.expectError(error.WakePinUnusable, check_pad(false, false));
    try std.testing.expectError(error.WakePinUnusable, check_pad(true, true));
    try check_pad(true, false);
}

test "check refuses forced or pending line" {
    try std.testing.expectError(error.WakeIrqForced, check_line(false, true, false));
    try std.testing.expectError(error.WakeIrqPending, check_line(false, false, true));
    try std.testing.expectError(error.WakeSourceOwned, check_line(true, false, false));
    try check_line(false, false, false);
}

test "rtc target rejects feb 29 when not leap" {
    const date = .{ .year = 2024, .month = 2, .day = 29, .hour = 0, .minute = 0, .second = 0 };
    try check_rtc_date(date);
    try std.testing.expectError(error.InvalidDeadline, check_rtc_date(.{ .year = 2025, .month = 2, .day = 29, .hour = 0, .minute = 0, .second = 0 }));
}

test "rtc target field ranges" {
    try std.testing.expectError(error.InvalidDeadline, check_rtc_date(.{ .year = 2024, .month = 0, .day = 1, .hour = 0, .minute = 0, .second = 0 }));
    try std.testing.expectError(error.InvalidDeadline, check_rtc_date(.{ .year = 2024, .month = 4, .day = 31, .hour = 0, .minute = 0, .second = 0 }));
    try std.testing.expectError(error.InvalidDeadline, check_rtc_date(.{ .year = 2024, .month = 1, .day = 1, .hour = 24, .minute = 0, .second = 0 }));
    try std.testing.expectError(error.InvalidDeadline, check_rtc_date(.{ .year = 2024, .month = 1, .day = 1, .hour = 0, .minute = 60, .second = 0 }));
    try std.testing.expectError(error.InvalidDeadline, check_rtc_date(.{ .year = 2024, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 60 }));
}

test "systick ctrl read once" {
    const Register = struct {
        const Control = packed struct(u32) { ENABLE: u1, TICKINT: u1, rest: u30 };
        reads: u8 = 0,

        fn read(self: *@This()) Control {
            self.reads += 1;
            return .{ .ENABLE = 1, .TICKINT = 1, .rest = 4 };
        }
    };
    var ctrl: Register = .{};
    const saved = capture_systick(&ctrl);
    const masked = mask_systick(saved);
    try std.testing.expectEqual(1, ctrl.reads);
    try std.testing.expectEqual(@as(u32, 17), @as(u32, @bitCast(masked)));
    try std.testing.expectEqual(@as(u32, 19), @as(u32, @bitCast(saved)));
}

test "check busy after unpark before core 1 runs" {
    try std.testing.expect(core1_busy(.unparking));
    try std.testing.expect(core1_busy(.running));
    try std.testing.expect(core1_busy(.parking));
    try std.testing.expect(core1_busy(.fifo_push));
    try std.testing.expect(!core1_busy(.parked));
}

test "watchdog rules" {
    var state: Watchdog = .{ .enabled = true, .mode = .sleep, .remaining_us = 2000 };
    try std.testing.expectError(error.WatchdogConflict, state.check());
    state.timer_lead_us = 1000;
    try state.check();
    state.timer_lead_us = 1001;
    try std.testing.expectError(error.WatchdogConflict, state.check());
    state.timer_lead_us = 1;
    state.debug_agrees = false;
    try std.testing.expectError(error.WatchdogConflict, state.check());
    state.debug_agrees = true;
    state.same_tick = false;
    try std.testing.expectError(error.WatchdogConflict, state.check());
    state.same_tick = true;
    state.tracked = false;
    try std.testing.expectError(error.WatchdogConflict, state.check());
    state.tracked = true;
    state.mode = .power_down;
    try std.testing.expectError(error.WatchdogConflict, state.check());
    state.mode = .dormant;
    state.dormant_freezes = false;
    try std.testing.expectError(error.WatchdogConflict, state.check());
}

test "watchdog dormant restore budget boundary" {
    var state: Watchdog = .{ .enabled = true, .mode = .dormant, .remaining_us = 63_000, .restore_us = 62_000 };
    try state.check();
    state.remaining_us -= 1;
    try std.testing.expectError(error.WatchdogConflict, state.check());
}

const RestoreTest = struct {
    trace: [5]Restore.Step = undefined,
    len: usize = 0,
    fail_clocks: bool = false,

    fn run(self: *RestoreTest, step: Restore.Step) error{Timeout}!void {
        self.trace[self.len] = step;
        self.len += 1;
        if (step == .clocks and self.fail_clocks) return error.Timeout;
    }
};

test "restore record order" {
    var record: Restore = .{ .wake = true, .cancel = true, .clocks = true, .tick = true, .enables = true };
    var trace: RestoreTest = .{};
    try record.walk(&trace);
    try std.testing.expectEqualSlices(Restore.Step, &.{ .wake, .cancel, .clocks, .tick, .enables }, &trace.trace);
}

test "retry skips released sources" {
    var record: Restore = .{ .wake = true, .clocks = true, .enables = true };
    var first: RestoreTest = .{ .fail_clocks = true };
    try std.testing.expectError(error.Timeout, record.walk(&first));
    try std.testing.expectEqualSlices(Restore.Step, &.{ .wake, .clocks, .enables }, first.trace[0..first.len]);
    var retry: RestoreTest = .{};
    try record.walk(&retry);
    try std.testing.expectEqualSlices(Restore.Step, &.{.clocks}, retry.trace[0..retry.len]);
}

test "rtc release order" {
    const Fake = struct {
        trace: u8 = 0,
        fn disable_irq(self: *@This()) void {
            self.trace = self.trace * 10 + 1;
        }
        fn clear_pending(self: *@This()) void {
            self.trace = self.trace * 10 + 2;
        }
        fn disable_match(self: *@This()) void {
            self.trace = self.trace * 10 + 3;
        }
    };
    var rtc: Fake = .{};
    release_rtc(&rtc);
    try std.testing.expectEqual(123, rtc.trace);
}

/// Keep the restart record intact until both sequencer flags are clear.
pub fn finish_powman_cancel(device: anytype, wait: bool) error{Timeout}!void {
    if (wait) try device.wait_cancel();
    device.clear_evidence();
}

test "power_down abort keeps evidence on timeout" {
    const Device = struct {
        scratch: [2]u32 = .{ 0xaabb, 0xccdd },
        ignore: bool = true,
        waiting: bool = true,
        changing: bool = true,

        fn wait_cancel(self: *@This()) error{Timeout}!void {
            if (self.waiting or self.changing) return error.Timeout;
        }

        fn clear_evidence(self: *@This()) void {
            self.scratch = .{ 0, 0 };
            self.ignore = false;
        }
    };
    var device: Device = .{};
    for ([_][2]bool{ .{ true, true }, .{ true, false }, .{ false, true } }) |flags| {
        device.waiting, device.changing = flags;
        try std.testing.expectError(error.Timeout, finish_powman_cancel(&device, true));
        try std.testing.expectEqual([2]u32{ 0xaabb, 0xccdd }, device.scratch);
        try std.testing.expect(device.ignore);
    }
    device.waiting = false;
    device.changing = false;
    try finish_powman_cancel(&device, true);
    try std.testing.expectEqual([2]u32{ 0, 0 }, device.scratch);
    try std.testing.expect(!device.ignore);
}

pub const RtcState = enum { enabled, disabled, enabling, disabling };
pub const RtcRecord = struct { hz: u32, state: RtcState };

pub fn check_rtc_record(record: ?RtcRecord, hz: ?u32, enable: bool, active: bool, force: bool, divider: u16) error{UnsupportedConfig}!bool {
    const entry = record orelse return error.UnsupportedConfig;
    switch (entry.state) {
        .enabling, .disabling => return error.UnsupportedConfig,
        else => {},
    }
    const enabled = entry.state == .enabled;
    if (entry.hz != hz or force or enable != enabled or active != enabled or divider + @as(u32, 1) != entry.hz)
        return error.UnsupportedConfig;
    return enabled;
}

/// RP2040 §4.8.4 gives two synchronization periods. Add 1 ms for setup and
/// the time between programming the comparator and sampling the bound.
pub fn rtc_arm_budget_us(rtc_hz: u32) u32 {
    return (2_000_000 + rtc_hz - 1) / rtc_hz + 1000;
}

pub fn rtc_wait_bound(sys_hz: u32, rtc_hz: u32) u32 {
    return @intCast((4 * @as(u64, sys_hz) + rtc_hz - 1) / rtc_hz);
}

pub fn rtc_needs_write(enable: bool, active: bool, target: bool) bool {
    return enable != target or active != target;
}

test "check refuses rtc outside the record" {
    const record: RtcRecord = .{ .hz = 4000, .state = .enabled };
    try std.testing.expectError(error.UnsupportedConfig, check_rtc_record(null, 4000, true, true, false, 3999));
    try std.testing.expectError(error.UnsupportedConfig, check_rtc_record(.{ .hz = 4000, .state = .enabling }, 4000, true, false, false, 3999));
    try std.testing.expectError(error.UnsupportedConfig, check_rtc_record(record, 4000, false, true, false, 3999));
    try std.testing.expectError(error.UnsupportedConfig, check_rtc_record(record, 4000, true, false, false, 3999));
    try std.testing.expectError(error.UnsupportedConfig, check_rtc_record(record, 4000, true, true, true, 3999));
    try std.testing.expectError(error.UnsupportedConfig, check_rtc_record(record, 4000, true, true, false, 3998));
    try std.testing.expectError(error.UnsupportedConfig, check_rtc_record(record, 2000, true, true, false, 3999));
}

test "dormant slept time needs admitted rtc" {
    try std.testing.expect(!try check_rtc_record(.{ .hz = 4000, .state = .disabled }, 4000, false, false, false, 3999));
    try std.testing.expect(try check_rtc_record(.{ .hz = 4000, .state = .enabled }, 4000, true, true, false, 3999));
}

test "rtc wait bound from clock record" {
    try std.testing.expectEqual(200_000, rtc_wait_bound(200_000_000, 4000));
}

test "rtc setter in target state does not wait" {
    try std.testing.expect(!rtc_needs_write(true, true, true));
    try std.testing.expect(!rtc_needs_write(false, false, false));
}

test "rtc setter after timeout writes" {
    try std.testing.expect(rtc_needs_write(true, false, false));
    try std.testing.expect(rtc_needs_write(false, true, true));
}

pub fn check_local_pending(any_irq: bool, tickint: bool, pendst: bool, pendsv: bool) error{WakeIrqPending}!void {
    if ((pendst and (!any_irq or !tickint)) or (pendsv and !any_irq)) return error.WakeIrqPending;
}

test "check refuses pending systick without tickint" {
    try std.testing.expectError(error.WakeIrqPending, check_local_pending(true, false, true, false));
    try check_local_pending(true, true, true, false);
    try std.testing.expectError(error.WakeIrqPending, check_local_pending(false, true, true, false));
}

test "watchdog dormant only on xosc" {
    var watchdog: Watchdog = .{ .enabled = true, .mode = .dormant, .remaining_us = 10_000, .restore_us = 1000 };
    try watchdog.check();
    watchdog.dormant_freezes = false;
    try std.testing.expectError(error.WatchdogConflict, watchdog.check());
}

test "rtc setter record per path" {
    const enabled: RtcRecord = .{ .hz = 4000, .state = .enabled };
    try std.testing.expect(try check_rtc_record(enabled, 4000, true, true, false, 3999));
    try std.testing.expectError(error.UnsupportedConfig, check_rtc_record(.{ .hz = 4000, .state = .disabling }, 4000, true, false, false, 3999));
}

pub const DormantFallback = enum { none, gpio_unknown, unknown };

pub fn dormant_fallback(identified: bool, gpio_armed: bool) DormantFallback {
    if (identified) return .none;
    return if (gpio_armed) .gpio_unknown else .unknown;
}

test "dormant wake after a GPIO level pulse ends" {
    try std.testing.expectEqual(.gpio_unknown, dormant_fallback(false, true));
    try std.testing.expectEqual(.none, dormant_fallback(true, true));
    try std.testing.expectEqual(.none, dormant_fallback(true, false));
    try std.testing.expectEqual(.unknown, dormant_fallback(false, false));
}

// RP2350 Table 371: write the two control bits, with ACK and reserved bits zero.
pub fn sleep_control_write(sample: anytype, request: u1) @TypeOf(sample) {
    return .{ .LIGHT_SLEEP = sample.LIGHT_SLEEP, .WICENREQ = request, .WICENACK = 0 };
}

test "SLEEPCTRL writes carry only the writable controls" {
    const Control = packed struct(u32) {
        LIGHT_SLEEP: u1,
        WICENREQ: u1,
        WICENACK: u1,
        reserved: u29 = 0,
    };
    const sample: Control = @bitCast(@as(u32, 0xffff_ffff));
    try std.testing.expectEqual(@as(u32, 1), @as(u32, @bitCast(sleep_control_write(sample, 0))));
    try std.testing.expectEqual(@as(u32, 3), @as(u32, @bitCast(sleep_control_write(sample, sample.WICENREQ))));
}

pub const TimerWait = struct {
    start: u32,
    duration_us: u32,
    reads_left: u32,

    pub const Status = enum { waiting, elapsed, exhausted };

    pub fn poll(self: *TimerWait, timer: anytype) Status {
        if (self.reads_left == 0) return .exhausted;
        self.reads_left -= 1;
        if (timer.read_low() -% self.start >= self.duration_us) return .elapsed;
        return .waiting;
    }
};

test "TIMER wait bounds a stalled counter and recognizes elapsed time across wrap" {
    const Timer = struct {
        value: u32,
        reads: u32 = 0,

        pub fn read_low(self: *@This()) u32 {
            self.reads += 1;
            return self.value;
        }
    };
    var timer: Timer = .{ .value = 0xffff_ffff };
    var wait: TimerWait = .{ .start = timer.value, .duration_us = 2, .reads_left = 2 };
    try std.testing.expectEqual(.waiting, wait.poll(&timer));
    try std.testing.expectEqual(.waiting, wait.poll(&timer));
    try std.testing.expectEqual(.exhausted, wait.poll(&timer));
    try std.testing.expectEqual(@as(u32, 2), timer.reads);

    wait.reads_left = 1;
    timer.value = 1;
    try std.testing.expectEqual(.elapsed, wait.poll(&timer));
}

pub fn poll_until(source: anytype, mask: u32, expected: u32, max_reads: u32, duration_us: u32) error{Timeout}!u32 {
    const start = source.now();
    var reads: u32 = 0;
    while (reads < max_reads and (if (start) |time| source.now().? -% time < duration_us else true)) {
        reads += 1;
        if (source.read() & mask == expected) return reads;
    }
    return error.Timeout;
}

test "a frozen restore timer cannot outlive the read bound" {
    const Source = struct {
        reads: u32 = 0,
        fn now(self: *@This()) ?u32 {
            return if (self.reads < 10) 0 else 100;
        }
        fn read(self: *@This()) u32 {
            self.reads += 1;
            return 0;
        }
    };
    var source: Source = .{};
    try std.testing.expectError(error.Timeout, poll_until(&source, 1, 1, 3, 50));
    try std.testing.expectEqual(@as(u32, 3), source.reads);
}

test "watchdog sleep budgets slow RTC activation" {
    const state: Watchdog = .{
        .enabled = true,
        .mode = .sleep,
        .timer_lead_us = 20_000,
        .prepare_us = rtc_arm_budget_us(1),
        .remaining_us = 100_000,
    };
    try std.testing.expectError(error.WatchdogConflict, state.check());
    var sufficient = state;
    sufficient.remaining_us = 2_022_000;
    try sufficient.check();
}

// The transaction passes its register observations into these decisions.
pub fn timer_available(reset: bool, ready: bool, paused: bool, ticks: bool) bool {
    return !reset and ready and !paused and ticks;
}

pub fn timer_fired_at_backstop(fired: bool) error{DeadlineTooClose}!void {
    if (!fired) return error.DeadlineTooClose;
}

pub fn rp2350_timer_keep(index: u1) u32 {
    return (3 << 17) | (@as(u32, 1) << (19 + @as(u5, index)));
}

test "reset timer cannot supply a wake or time base" {
    try std.testing.expect(!timer_available(true, false, false, true));
    try std.testing.expect(!timer_available(false, false, false, true));
    try std.testing.expect(timer_available(false, true, false, true));
}

test "RTC arm backstop preserves a fired TIMER event" {
    try timer_fired_at_backstop(true);
    try std.testing.expectError(error.DeadlineTooClose, timer_fired_at_backstop(false));
}

test "RP2350 sleep keeps both domains of the TIMER tick generator" {
    const tick_domains = (1 << 17) | (1 << 18);
    try std.testing.expectEqual(tick_domains | (1 << 19), rp2350_timer_keep(0));
    try std.testing.expectEqual(tick_domains | (1 << 20), rp2350_timer_keep(1));
}

pub fn arm_boot_needs_sleep_sync(boot_type: u8) bool {
    // RP2350 §5.2.4.1 and §5.4.8.17. Ignore the chained-image flag.
    return boot_type & 0x7f == 4;
}

test "flash-update boot synchronizes Arm sleep before programming sleep gates" {
    try std.testing.expect(arm_boot_needs_sleep_sync(4));
    try std.testing.expect(arm_boot_needs_sleep_sync(0x84));
    try std.testing.expect(!arm_boot_needs_sleep_sync(0));
}

test "RP2040 bench watchdog budget survives CDC reconnect after RTC sleep" {
    const time = @import("watchdog_time.zig");
    const ctrl: u32 = 0x470f4240;
    const dbg: u32 = 7;
    const reported_load: u24 = @truncate(ctrl);
    const target = .{ .year = 2026, .month = 12, .day = 14, .hour = 0, .minute = 0, .second = 2 };
    try check_rtc_date(target);
    try check_lead(rtc_seconds(.{ .year = 2026, .month = 12, .day = 14, .hour = 0, .minute = 0, .second = 0 }), rtc_seconds(target), 2);
    var admission: Watchdog = .{
        .enabled = ctrl & (1 << 30) != 0,
        .mode = .sleep,
        .timer_lead_us = 30_000,
        .prepare_us = rtc_arm_budget_us(4_000),
        .debug_agrees = (dbg & (1 << 1) == 0 or ctrl & (1 << 25) != 0) and
            (dbg & (1 << 2) == 0 or ctrl & (1 << 26) != 0),
        .tracked = true,
        .remaining_us = 499_997,
    };
    try std.testing.expectEqual(admission.remaining_us, time.remaining_from_load(reported_load / 2, 3));
    try admission.check();

    // Fixture LOAD was 16,000,000 ticks; the captured CTRL.TIME was
    // 1,000,000. The RTC witness and USB reconnect spend at least 530 ms.
    const running: time.RunTime = .{ .loaded_us = 8_000_000, .started_at = 0, .timer_stamp = 0 };
    admission.timer_lead_us = 10_000;
    admission.prepare_us = 0;
    admission.remaining_us = running.remaining_us(530_003);
    try std.testing.expectEqual(7_469_997, admission.remaining_us);
    try admission.check();
}
