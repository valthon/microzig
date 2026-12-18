const std = @import("std");

pub const recovery_format = "INFO recovery reset={x} pwrup={x} scratch7={x}";

test "recovery record fits one CDC packet including CRLF" {
    var buffer: [64]u8 = undefined;
    const record = try std.mem.print(&buffer, recovery_format ++ "\r\n", .{
        @as(u32, 0xffff_ffff), @as(u32, 0xffff_ffff), @as(u32, 0xffff_ffff),
    });
    try std.testing.expect(std.mem.endsWith(u8, record, "\r\n"));
}

pub fn watchdog_bootsel(arm_sleep_diagnostics: bool) bool {
    return !arm_sleep_diagnostics;
}

test "Arm sleep watchdog returns to the diagnostic firmware" {
    try std.testing.expect(!watchdog_bootsel(true));
    try std.testing.expect(watchdog_bootsel(false));
}

pub fn unowned_powman_slot(pin: u6, pin_high: bool) u32 {
    return @as(u32, pin) | (1 << 6) | (@as(u32, @intFromBool(!pin_high)) << 7);
}

test "P1 ownership probe selects a valid pin even from reset" {
    const config = unowned_powman_slot(20, false);
    // Table 548. The default SOURCE=63 is invalid and ignored by POWMAN.
    try std.testing.expectEqual(20, config & 0x3f);
    try std.testing.expectEqual(1 << 6, config & (1 << 6));
    // An inactive high-level source cannot itself abort a P1 request.
    try std.testing.expectEqual(1 << 7, config & ((1 << 8) | (1 << 7)));
    try std.testing.expectEqual(0, unowned_powman_slot(20, true) & (1 << 7));
}

pub fn guarded_dormant_wake(comptime Events: type) Events {
    return .{ .rise = 1 };
}

pub fn release_forced_irq(io: anytype) void {
    io.clear_force();
    io.clear_pending();
}

test "forced interrupt cleanup drops the source before clearing sticky pending" {
    const Model = struct {
        forced: bool = true,
        pending: bool = true,

        fn clear_force(self: *@This()) void {
            self.forced = false;
        }

        fn clear_pending(self: *@This()) void {
            self.pending = self.forced;
        }
    };
    var model: Model = .{};
    release_forced_irq(&model);
    try std.testing.expect(!model.forced and !model.pending);
}

test "guarded dormant ignores a falling transition as XOSC stops" {
    const Events = packed struct { low: u1 = 0, high: u1 = 0, fall: u1 = 0, rise: u1 = 0 };
    try std.testing.expectEqual(Events{ .rise = 1 }, guarded_dormant_wake(Events));
}

pub fn p1_probe_can_request(held: bool, acknowledged: bool, sleep_armed: bool) bool {
    return held and acknowledged and !sleep_armed;
}

test "the P1 waiting probe refuses to request power-down with core sleep armed" {
    try std.testing.expect(p1_probe_can_request(true, true, false));
    try std.testing.expect(!p1_probe_can_request(true, true, true));
    try std.testing.expect(!p1_probe_can_request(true, false, false));
}

pub fn p1_both_cores_awake(core0_sleep: u32, core1_sleep: u32) bool {
    // RP2350 Table 433. POWERDOWN and DEEPSLEEP are local to each hart.
    return (core0_sleep | core1_sleep) & 3 == 0;
}

test "Hazard3 P1 probe verifies MSLEEP on both harts" {
    try std.testing.expect(p1_both_cores_awake(0, 0));
    try std.testing.expect(!p1_both_cores_awake(2, 0));
    try std.testing.expect(!p1_both_cores_awake(0, 2));
    try std.testing.expect(!p1_both_cores_awake(0, 1));
}

pub fn p1_characterization(evidence: u32, alarm: bool, state: ?u4, elapsed: ?u32, delay: u32) bool {
    return evidence >> 24 == 0x51 and evidence & 0x80 == 0 and
        (evidence >> 8) & 0x3ff0 == 0x20f0 and alarm and state == 0xf and
        (elapsed orelse 0) >= delay;
}

test "Hazard3 P1 characterization requires first-sample commitment and the alarm reboot" {
    try std.testing.expect(p1_characterization(0x5100_0000 | (0x20f0 << 8), true, 0xf, 200, 200));
    try std.testing.expect(!p1_characterization(0x5100_0080 | (0x20f0 << 8), true, 0xf, 221, 200));
    try std.testing.expect(!p1_characterization(0x5100_0000 | (0x10f0 << 8), true, 0xf, 221, 200));
    try std.testing.expect(!p1_characterization(0x5100_0000 | (0x20e0 << 8), true, 0xf, 221, 200));
    try std.testing.expect(!p1_characterization(0x5100_0000 | (0x20f0 << 8), false, 0xf, 221, 200));
    try std.testing.expect(!p1_characterization(0x5100_0000 | (0x20f0 << 8), true, 0xf, 199, 200));
}

pub fn rtc_fixture_sleep(comptime Guard: type, wake: anytype, comptime opts: anytype) @typeInfo(@TypeOf(Guard.sleep)).@"fn".return_type.? {
    Guard.suspend_guard();
    defer Guard.resume_guard();
    return Guard.sleep(wake, opts);
}

test "fixture RTC witness suspends the watchdog only during the timed sleep" {
    const Fixture = struct {
        var armed = true;
        pub fn suspend_guard() void {
            armed = false;
        }
        pub fn resume_guard() void {
            armed = true;
        }
        pub fn sleep(wake: u64, comptime _: void) error{ WatchdogConflict, DeadlineTooClose }!u64 {
            if (armed) return error.WatchdogConflict;
            if (wake == 0) return error.DeadlineTooClose;
            return wake;
        }
    };
    try std.testing.expectEqual(2500, try rtc_fixture_sleep(Fixture, 2500, {}));
    try std.testing.expect(Fixture.armed);
    try std.testing.expectError(error.DeadlineTooClose, rtc_fixture_sleep(Fixture, 0, {}));
    try std.testing.expect(Fixture.armed);
}

pub fn stopped_timer_probe(comptime Guard: type, comptime probe: fn () anyerror!void) !void {
    defer Guard.resume_guard();
    try probe();
}

test "fixture watchdog reload follows the stopped TIMER probe" {
    const Fixture = struct {
        var timer_us: u64 = 100_000;
        var watchdog_started_at: u64 = 99_000;

        fn resume_guard() void {
            watchdog_started_at = timer_us;
        }

        fn probe() !void {
            timer_us = 0;
        }

        fn guarded_sleep() !void {
            if (timer_us -% watchdog_started_at >= 289_000)
                return error.WatchdogConflict;
        }
    };

    try stopped_timer_probe(Fixture, Fixture.probe);
    try Fixture.guarded_sleep();
}

pub fn wait_for_rtc_load(clock: anytype, requested: @TypeOf(clock.read()), deadline: u64) error{RtcLoadTimeout}!void {
    while (!std.meta.eql(clock.read(), requested)) {
        if (clock.now_us() >= deadline) return error.RtcLoadTimeout;
    }
}

test "RTC fixture waits for the calendar load before taking a deadline" {
    const Clock = struct {
        reads: u64 = 0,

        fn read(self: *@This()) u8 {
            self.reads += 1;
            return if (self.reads < 3) 2 else 0;
        }

        fn now_us(self: *@This()) u64 {
            return self.reads;
        }
    };
    var clock: Clock = .{};
    try wait_for_rtc_load(&clock, 0, 10);
    try std.testing.expectEqual(3, clock.reads);
    clock = .{};
    try std.testing.expectError(error.RtcLoadTimeout, wait_for_rtc_load(&clock, 0, 1));
}

pub fn can_continue_with_core1(state: anytype) bool {
    return state == .bootrom_wait or state == .parked;
}

test "suite stops before dependent cases if core 1 is still running" {
    const State = enum { bootrom_wait, running, parking, parked, unparking, fifo_push };
    try std.testing.expect(!can_continue_with_core1(State.running));
    try std.testing.expect(!can_continue_with_core1(State.parking));
    try std.testing.expect(!can_continue_with_core1(State.unparking));
    try std.testing.expect(!can_continue_with_core1(State.fifo_push));
    try std.testing.expect(can_continue_with_core1(State.parked));
    try std.testing.expect(can_continue_with_core1(State.bootrom_wait));
}

pub const CommandParser = struct {
    buffer: [48]u8 = undefined,
    len: usize = 0,
    discard: bool = false,

    pub fn push(self: *@This(), byte: u8) ?[]const u8 {
        if (byte == '\n') {
            defer {
                self.len = 0;
                self.discard = false;
            }
            if (self.discard or self.len == 0) return null;
            return std.mem.trimEnd(u8, self.buffer[0..self.len], "\r");
        }
        if (self.discard) return null;
        if (self.len == 0 and std.mem.indexOfScalar(u8, "irbq", byte) != null) {
            self.buffer[0] = byte;
            return self.buffer[0..1];
        }
        if (self.len == self.buffer.len) {
            self.discard = true;
            return null;
        }
        self.buffer[self.len] = byte;
        self.len += 1;
        return null;
    }
};

test "XOSC command parser assembles split lines and discards overlong lines" {
    var parser: CommandParser = .{};
    for ("xosc-strobe-check 42") |byte| try std.testing.expect(parser.push(byte) == null);
    try std.testing.expect(parser.push('\r') == null);
    try std.testing.expectEqualStrings("xosc-strobe-check 42", parser.push('\n') orelse "");
    for (0..100) |_| try std.testing.expect(parser.push('x') == null);
    try std.testing.expect(parser.push('r') == null);
    try std.testing.expect(parser.push('\n') == null);
    try std.testing.expectEqualStrings("i", parser.push('i') orelse "");
}

pub fn with_usb_detached(comptime Fixture: type) anyerror!void {
    Fixture.usb_down();
    const outcome = Fixture.probe();
    try Fixture.usb_up();
    try outcome;
}

test "RTC clock probe restores USB on success and on refusal" {
    const Fixture = struct {
        var attached = true;
        var refuse = false;
        var reconnects: usize = 0;

        fn usb_down() void {
            attached = false;
        }

        fn usb_up() !void {
            attached = true;
            reconnects += 1;
        }

        fn probe() !void {
            if (attached) return error.UsbClockUnsafe;
            if (refuse) return error.ClockRefused;
        }
    };

    try with_usb_detached(Fixture);
    Fixture.refuse = true;
    try std.testing.expectError(error.ClockRefused, with_usb_detached(Fixture));
    try std.testing.expect(Fixture.attached);
    try std.testing.expectEqual(2, Fixture.reconnects);
}

pub fn guarded_rtc_probe(comptime Fixture: type) anyerror!void {
    try Fixture.prepare_calendar();
    Fixture.reload_guard();
    try Fixture.sleep_with_backstop();
}

pub fn ram_watchdog_vector(entry: u32, stack: u32) [4]u32 {
    return .{ 0xb007c0d3, entry ^ 0x4ff83f2d, stack, entry };
}

test "slow RTC probe reloads guard before sampling TIMER deadline" {
    const Fixture = struct {
        var phase: enum { inherited, calendar_ready, guard_reloaded, slept } = .inherited;

        fn prepare_calendar() !void {
            if (phase != .inherited) return error.UnexpectedOrder;
            phase = .calendar_ready;
        }

        fn reload_guard() void {
            std.debug.assert(phase == .calendar_ready);
            phase = .guard_reloaded;
        }

        fn sleep_with_backstop() !void {
            if (phase != .guard_reloaded) return error.WatchdogConflict;
            phase = .slept;
        }
    };
    try guarded_rtc_probe(Fixture);
    try std.testing.expectEqual(.slept, Fixture.phase);
}

test "RP2040 watchdog boot vector loads the RAM image entry" {
    try std.testing.expectEqual([4]u32{ 0xb007c0d3, 0x20000101 ^ 0x4ff83f2d, 0x20042000, 0x20000101 }, ram_watchdog_vector(0x20000101, 0x20042000));
}
