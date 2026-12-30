//! A clock with the date and an alarm, which outlives resets. See docs/design/samd21-low-power.md. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const reset_controller = @import("reset.zig");
const time = @import("time.zig");

pub const InitError = clocks.Error || error{
    /// Called from a handler or with interrupts masked.
    NotForeground,
};

/// Every call that waits for the RTC can return it. The RTC has lost its clock.
pub const Timeout = error{Timeout};

/// Turns the RTC on, with the date if it has kept running since the date was set. Otherwise it starts again
/// from zero without a date.
/// The channel `.RTC` and generator 2 are the driver's.
pub fn init() InitError!void {
    comptime {
        if (!handler_installed())
            @compileError("hal.rtc needs `.RTC = .{ .c = hal.rtc.interrupt }` in microzig_options.interrupts");
        for (microzig.config.memory_regions) |region| if (region.tag == .ram and region.offset + region.length > record_address)
            @compileError("the RTC's record needs the RAM from 0x20007fb8, which the targets of this port leave out");
    }
    try state.init();
}

/// Unix time in milliseconds. `microzig.drivers.base.DateTime` turns it into a date.
/// Takes up to a quarter of a millisecond. This and the calls below, but for `calibrate`, run in any context.
pub fn get_time() (Timeout || error{ NotRunning, NotSet })!u64 {
    return state.get_time();
}

/// Also makes an alarm come at its new moment, at once if the date has passed it.
/// After `Timeout` there is no alarm, and the date is the old or the new one.
pub fn set_time(unix_ms: u64) (Timeout || error{NotRunning})!void {
    try state.set_time(unix_ms);
}

pub fn is_set() bool {
    return state.is_set();
}

/// Calls `callback` in the RTC's handler once the date has reached `unix_ms`, at once if it has already. Replaces an
/// earlier alarm. A reset ends it. The callback may call everything here but `init` and `calibrate`.
/// After `Timeout` there is no alarm.
pub fn set_alarm(unix_ms: u64, callback: *const fn () void) (Timeout || error{ NotRunning, NotSet })!void {
    try state.set_alarm(unix_ms, callback);
}

/// A callback that is already due may still come if a handler calls this from a higher priority than the RTC's.
pub fn clear_alarm() void {
    state.clear_alarm();
}

/// Measures the RTC's clock for one second against the frames of a USB host. The oscillator is off by several percent
/// without it. The date does not jump. `NoReference` if no host sends frames, or the CPU clock does not follow them.
/// `max_drift_ppm` is how far the rate can move until the next calibration, by temperature and supply.
/// After `Timeout` there is no alarm, and the rate is the old or the new one. The other errors change nothing.
pub fn calibrate(max_drift_ppm: u32) (Timeout || error{ NotForeground, NotRunning, NoReference })!void {
    try state.calibrate(max_drift_ppm);
}

/// The count of the RTC and `hal.time`, to compare the two clocks.
pub fn stamp() (Timeout || error{NotRunning})!Stamp {
    return state.stamp();
}

/// For `hal.power`, as all below. False until `init` has succeeded.
pub fn is_running() bool {
    return state.phase != .off;
}

/// Lets the compare come once the count of `stamp` has reached `count`, and ends a sleep that way. The alarm stays.
/// After `Timeout` there is no end.
pub fn set_sleep_end(count: u64) (Timeout || error{NotRunning})!void {
    try state.set_sleep_end(count);
}

pub fn clear_sleep_end() void {
    state.clear_sleep_end();
}

/// Whether the handler has not seen the end pass yet.
pub fn has_sleep_end() bool {
    return state.sleep_end != null;
}

/// The lowest rate that the RTC's clock can have now, in millihertz.
pub fn slowest_rate() u32 {
    return state.clock.slowest;
}

/// The highest one.
pub fn fastest_rate() u32 {
    return state.clock.fastest;
}

/// Whether the RTC's interrupt is pending for nothing but the end of a sleep or the driver's own upkeep. Only with
/// interrupts masked.
pub fn is_early_compare() bool {
    return state.is_early_compare();
}

/// Install it as `microzig_options.interrupts.RTC`. It can take 0.7 ms, for each alarm and the end of a sleep. Other handlers
/// wait for it unless `cpu.interrupt.set_priority` gives it a lower priority than theirs. A UART that receives needs that.
pub fn interrupt() callconv(.c) void {
    state.interrupt();
}

pub const Stamp = struct {
    /// Ticks since the RTC started, some ticks before `cycles`. This age is the same for all stamps to within a tick, so
    /// the difference of two stamps does not have it.
    count: u64,
    /// `hal.time.get_ticks`, at most 20 µs after the synchronization of the count in the first two rounds. The later ones
    /// take as long as the CPU needs, which at 8 MHz is more.
    cycles: u64,
    /// By how many cycles that can be after the end of the count's synchronization at most.
    delay: u64,
    /// How often the stamp began.
    rounds: u8,
};

/// OSCULP32K, nominally and from -40 to 85 °C over the supply (DS Table 37-56), in millihertz.
pub const nominal_rate = 32_768_000;
pub const max_rate = 38_011_000;
pub const min_rate = 25_559_000;

/// What the measurement of `calibrate` can be off by. The design has the parts.
const measurement_ppm = 4_000;

/// Reads of STATUS. The longest synchronization takes 235 µs, and the reads more than 1 ms at 48 MHz.
pub const wait_limit = 10_000;

/// How long after the end of the synchronization a stamp reads `hal.time`. More than a tick, of which the shortest has
/// 26.3 µs, would change the age of the count.
const stamp_limit_us = 20;

/// What turns a count into a date.
pub const Clock = struct {
    /// The date at `base_count`.
    base_ms: u64 = 0,
    base_count: u64 = 0,
    /// Of the RTC's clock, in millihertz.
    rate: u32 = nominal_rate,
    /// Between which it stays until the next calibration.
    fastest: u32 = max_rate,
    slowest: u32 = min_rate,

    /// `count` is not before the base. The product lasts for 15 years.
    pub fn date_at(clock: Clock, count: u64) u64 {
        return clock.base_ms +| (count - clock.base_count) *| 1_000_000 / clock.rate;
    }

    /// The first count at which `date_at` has reached `unix_ms`.
    pub fn count_at(clock: Clock, unix_ms: u64) u64 {
        const scaled = std.math.mul(u64, unix_ms -| clock.base_ms, clock.rate) catch return std.math.maxInt(u64);
        return clock.base_count +| (std.math.divCeil(u64, scaled, 1_000_000) catch unreachable);
    }
};

/// Of the last start of the RTC and whatever has used it since.
pub const Settings = struct {
    control: u16,
    events: u16,
    correction: u8,
    debug: u8,

    /// Enabled, mode 0, no prescaler, no clear on a match.
    pub const running: Settings = .{ .control = 0x0002, .events = 0, .correction = 0, .debug = 0 };
};

/// In RAM that no image uses. It says what the count of the RTC means after a reset, and exists only while a date is set.
pub const Record = extern struct {
    /// Zero marks an erased record.
    checksum: u32 = 0,
    magic: u32 = valid_magic,
    high: u32,
    /// The counter is not lower until its next overflow. Since `mark` stays within a quarter of a wrap behind it, a lower
    /// count is one overflow.
    mark: u32,
    base_ms: u64,
    base_count: u64,
    rate: u32,
    fastest: u32,
    slowest: u32,
    padding: u32 = 0,

    pub const words = @sizeOf(Record) / 4;
    pub const Words = [words]u32;

    /// The last byte is the version.
    const valid_magic = 0x5254_4301;

    fn checksum_of(content: *const Words) u32 {
        return @max(1, std.hash.Fnv1a_32.hash(std.mem.sliceAsBytes(content[1..])));
    }

    comptime {
        std.debug.assert(@offsetOf(Record, "checksum") == 0);
        std.debug.assert(@sizeOf(Record) <= 64);
    }
};

pub const record_address = 0x2000_7fb8;

fn handler_installed() bool {
    const handler = microzig.options.interrupts.RTC orelse return false;
    return handler.c == &interrupt;
}

var state: State(Registers) = .{ .io = .{} };

/// The state machine. `Io` makes the register accesses, one for each call, so that host tests can run it on
/// a model of the RTC.
pub fn State(comptime Io: type) type {
    return struct {
        const Self = @This();

        const Alarm = struct {
            unix_ms: u64,
            callback: *const fn () void,
            /// The count at which the date reaches `unix_ms`.
            target: u64,
        };

        const Moment = struct {
            count: u64,
            /// These two are from the end of the count's synchronization, some ticks after the count.
            overflowed: bool,
            clock: Clock,
            cycles: u64,
            delay: u64,
            rounds: u8,

            fn is_past(moment: Moment, mark: u32) bool {
                return @as(u32, @truncate(moment.count)) >= mark;
            }
        };

        io: Io,
        /// Only `init` leaves `off`, and nothing goes back. Until then startup keeps the handler off.
        phase: enum(u8) { off, unset, set } = .off,
        /// Of the 64-bit count. The lower half is the counter.
        high: u32 = 0,
        clock: Clock = .{},
        alarm: ?Alarm = null,
        /// The count at which `power` wants the chip awake.
        sleep_end: ?u64 = null,
        /// Counts what makes a read of the counter invalid that is under way.
        turn: u32 = 0,
        /// When the handler has to bring the mark of the record forward. There is one without a date too, so that the
        /// compare always has a target less than a wrap away.
        refresh: u64 = 0,
        /// The target that the compare register has.
        armed: u64 = 0,

        pub fn init(self: *Self) InitError!void {
            if (!self.io.is_foreground()) return error.NotForeground;
            if (self.phase != .off) return;
            // A clock that failed can have stood still.
            errdefer self.turn_off();
            self.io.open_bus();
            try self.io.connect_clock();
            try self.wait();
            self.io.disable_interrupts();
            self.io.stop_continuous_reads();
            if (!try self.adopt()) try self.restart();
            try self.choose();
            self.io.enable_interrupts();
            self.io.enable_line();
        }

        fn turn_off(self: *Self) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            self.phase = .off;
            self.alarm = null;
            self.erase();
        }

        /// Whether the RTC has counted without a break since the record was written, and with at most one wrap. Takes
        /// what the record says.
        fn adopt(self: *Self) Timeout!bool {
            var words: Record.Words align(@alignOf(Record)) = undefined;
            for (&words, 0..) |*word, index| word.* = self.io.read_record(index);
            if (words[0] != Record.checksum_of(&words)) return false;
            const record: *const Record = @ptrCast(&words);
            if (record.magic != Record.valid_magic) return false;
            // Other resets have reset the counter or shown that the supply failed (DS Table 16-2).
            switch (self.io.reset_cause() orelse return false) {
                .external, .watchdog, .system_request => {},
                .power_on, .brown_out_core, .brown_out_supply => return false,
            }
            if (!self.io.kept_its_clock() or !std.meta.eql(self.io.settings(), Settings.running)) return false;
            // A reset can clear the flag. Without it a lower count shows an overflow that nobody has counted.
            var moment = try self.read(.count);
            // The flag of an overflow can be there when the count is still from before it. The next count is from after it.
            if (moment.overflowed and moment.is_past(record.mark)) moment = try self.read(.count);
            if (moment.overflowed == moment.is_past(record.mark)) return false;

            const cs = self.io.enter_critical_section();
            defer cs.leave();
            self.phase = .set;
            self.high = record.high;
            self.clock = .{
                .base_ms = record.base_ms,
                .base_count = record.base_count,
                .rate = record.rate,
                .fastest = record.fastest,
                .slowest = record.slowest,
            };
            self.refresh = refresh_after(joined(record.high, record.mark));
            self.take_overflow();
            return true;
        }

        fn restart(self: *Self) Timeout!void {
            self.erase();
            if (self.io.settings().control & Settings.running.control != 0) {
                self.io.set_enabled(false);
                try self.wait();
            }
            // DS 19.6.2.2. This leaves DBGCTRL as it is, and gives every other register the value that it has in `running`.
            self.io.reset();
            try self.wait();
            self.io.clear_debug_control();
            self.io.set_enabled(true);
            try self.wait();
            self.high = 0;
            self.clock = .{};
            self.refresh = refresh_after(0);
            self.phase = .unset;
        }

        pub fn is_set(self: *const Self) bool {
            return self.phase == .set;
        }

        pub fn get_time(self: *Self) (Timeout || error{ NotRunning, NotSet })!u64 {
            switch (self.phase) {
                .off => return error.NotRunning,
                .unset => return error.NotSet,
                .set => {},
            }
            const moment = try self.read(.count);
            return moment.clock.date_at(moment.count);
        }

        pub fn set_time(self: *Self, unix_ms: u64) (Timeout || error{NotRunning})!void {
            if (self.phase == .off) return error.NotRunning;
            errdefer self.clear_alarm();
            const count = (try self.read(.count)).count;
            {
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                self.take_overflow();
                self.clock.base_ms = unix_ms;
                self.clock.base_count = count;
                self.phase = .set;
                self.store(count);
                self.retarget();
            }
            try self.choose();
        }

        pub fn set_alarm(self: *Self, unix_ms: u64, callback: *const fn () void) (Timeout || error{ NotRunning, NotSet })!void {
            switch (self.phase) {
                .off => return error.NotRunning,
                .unset => return error.NotSet,
                .set => {},
            }
            errdefer self.clear_alarm();
            {
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                self.alarm = .{ .unix_ms = unix_ms, .callback = callback, .target = self.clock.count_at(unix_ms) };
            }
            try self.choose();
        }

        /// The compare may still come for the alarm. The handler then finds nothing due, and puts the refresh in again.
        pub fn clear_alarm(self: *Self) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            self.alarm = null;
        }

        pub fn set_sleep_end(self: *Self, count: u64) (Timeout || error{NotRunning})!void {
            if (self.phase == .off) return error.NotRunning;
            errdefer self.clear_sleep_end();
            {
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                self.sleep_end = count;
            }
            try self.choose();
        }

        /// The compare may still come for it, as for a cleared alarm.
        pub fn clear_sleep_end(self: *Self) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            self.sleep_end = null;
        }

        pub fn is_early_compare(self: *Self) bool {
            // The interrupt is one of the application.
            if (self.phase == .off) return false;
            if (!self.io.has_matched() or self.io.has_overflowed()) return false;
            if (self.armed != self.refresh and self.armed != self.sleep_end) return false;
            return if (self.alarm) |alarm| alarm.target > self.armed else true;
        }

        pub fn calibrate(self: *Self, max_drift_ppm: u32) (Timeout || error{ NotForeground, NotRunning, NoReference })!void {
            if (!self.io.is_foreground()) return error.NotForeground;
            if (self.phase == .off) return error.NotRunning;
            if (!self.io.follows_frames()) return error.NoReference;
            self.measure(max_drift_ppm) catch |err| {
                if (err == error.Timeout) self.clear_alarm();
                return err;
            };
        }

        fn measure(self: *Self, max_drift_ppm: u32) (Timeout || error{ NotRunning, NoReference })!void {
            const main_hz: u64 = self.io.main_hz();
            const first = try self.stamp();
            const first_frame = self.frame();
            while (self.io.cycles() - first.cycles < main_hz) {}
            const last = try self.stamp();
            const last_frame = self.frame();

            const elapsed_ms = (last_frame.cycles - first_frame.cycles) / (main_hz / 1_000);
            const frames = last_frame.number -% first_frame.number;
            const difference: i11 = @bitCast(frames -% @as(u11, @truncate(elapsed_ms)));
            // The number wraps after 2048 frames, so a longer time could look right without any.
            if (@abs(difference) > 2 or elapsed_ms > 1_500) return error.NoReference;

            const rate = (last.count - first.count) * 1_000 * main_hz / (last.cycles - first.cycles);
            const tolerance_ppm = @as(u64, max_drift_ppm) + measurement_ppm;
            {
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                self.take_overflow();
                // A handler can have set the date since.
                const count = @max(last.count, self.clock.base_count);
                self.clock = .{
                    .base_ms = self.clock.date_at(count),
                    .base_count = count,
                    .rate = @intCast(rate),
                    .fastest = @intCast(@min(rate + (rate * tolerance_ppm + 999_999) / 1_000_000, max_rate)),
                    .slowest = @intCast(@max(rate * (1_000_000 -| tolerance_ppm) / 1_000_000, min_rate)),
                };
                self.store(count);
                self.retarget();
            }
            try self.choose();
        }

        fn frame(self: *Self) struct { number: u11, cycles: u64 } {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            return .{ .number = self.io.frame_number(), .cycles = self.io.cycles() };
        }

        pub fn stamp(self: *Self) (Timeout || error{NotRunning})!Stamp {
            if (self.phase == .off) return error.NotRunning;
            const moment = try self.read(.stamp);
            return .{ .count = moment.count, .cycles = moment.cycles, .delay = moment.delay, .rounds = moment.rounds };
        }

        /// Runs for the compare, for an overflow, and when `choose` was too late. It does whatever is due.
        pub fn interrupt(self: *Self) void {
            {
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                self.io.clear_match();
                self.take_overflow();
            }
            // Without a clock nothing is due.
            const count = (self.read(.count) catch return).count;
            self.take_refresh(count);
            if (self.take_alarm(count)) |callback| callback();
            self.take_sleep_end(count);
            {
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                if (self.armed == self.target()) return;
            }
            // This fails only without a clock, and then nothing is due either.
            self.choose() catch {};
        }

        fn take_refresh(self: *Self, count: u64) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            self.take_overflow();
            if (count >= self.refresh) self.store(count);
        }

        fn take_alarm(self: *Self, count: u64) ?*const fn () void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            const alarm = self.alarm orelse return null;
            if (count < alarm.target) return null;
            self.alarm = null;
            return alarm.callback;
        }

        fn take_sleep_end(self: *Self, count: u64) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.sleep_end) |end| {
                if (count >= end) self.sleep_end = null;
            }
        }

        /// For a new clock.
        fn retarget(self: *Self) void {
            if (self.alarm) |*alarm| alarm.target = self.clock.count_at(alarm.unix_ms);
        }

        /// The count at which the compare has to come.
        fn target(self: *const Self) u64 {
            const wanted = if (self.alarm) |alarm| @min(alarm.target, self.refresh) else self.refresh;
            return if (self.sleep_end) |end| @min(end, wanted) else wanted;
        }

        /// Puts the target into the compare register. Whoever brings the target forward calls this afterwards, in any
        /// context. An old value that still matches only runs the handler.
        fn choose(self: *Self) Timeout!void {
            const chosen = begin: {
                const cs = try self.synchronized();
                defer cs.leave();
                self.armed = self.target();
                self.io.set_compare(@truncate(self.armed));
                self.turn +%= 1;
                break :begin self.armed;
            };
            // A count that has passed the target before the value arrived does not match any more.
            if ((try self.read(.count)).count >= chosen) self.io.set_pending();
        }

        const What = enum { count, stamp };

        fn read(self: *Self, comptime what: What) Timeout!Moment {
            for (1..3) |round| {
                if (try self.try_read(what, round)) |moment| return moment;
            }
            // Nothing else can begin a read now, so another round is only for the moment after an overflow.
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            for (3..5) |round| {
                if (try self.try_read(what, round)) |moment| return moment;
            }
            return error.Timeout;
        }

        /// Null if something else has come between, or the moment has passed.
        fn try_read(self: *Self, comptime what: What, round: usize) Timeout!?Moment {
            const turn = begin: {
                const cs = try self.synchronized();
                defer cs.leave();
                self.io.request_count();
                self.turn +%= 1;
                break :begin self.turn;
            };
            var busy_at: u64 = 0;
            for (0..wait_limit) |_| {
                const now = if (what == .stamp) self.io.cycles() else 0;
                if (!self.io.is_busy()) break;
                busy_at = now;
            } else return error.Timeout;

            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.turn != turn or self.io.is_busy()) return null;
            const low = self.io.count();
            const overflowed = self.io.has_overflowed();
            const cycles = if (what == .stamp) self.io.cycles() else 0;
            // DS 19.6.3.1. The flag comes a tick after the overflow. A new count is later than that.
            if (low < 2 and !overflowed) return null;
            const delay = cycles -% busy_at;
            if (what == .stamp and round < 3 and
                delay > stamp_limit_us * @as(u64, self.io.main_hz()) / 1_000_000) return null;
            return .{
                .count = joined(self.high + @intFromBool(overflowed and low < 1 << 31), low),
                .overflowed = overflowed,
                .clock = self.clock,
                .cycles = cycles,
                .delay = delay,
                .rounds = @intCast(round),
            };
        }

        /// In a critical section, before every other `store`: the record says nothing about a count from after an overflow
        /// that still waits.
        fn take_overflow(self: *Self) void {
            if (!self.io.has_overflowed()) return;
            self.erase();
            self.io.clear_overflow();
            self.high += 1;
            self.turn +%= 1;
            self.store(joined(self.high, 0));
        }

        /// A reset at any moment must find no whole record that is not true.
        fn erase(self: *Self) void {
            self.io.write_record(0, 0);
        }

        /// In the critical section of the change that it records. `count` has passed.
        fn store(self: *Self, count: u64) void {
            const mark = @max(count, joined(self.high, 0));
            self.refresh = refresh_after(mark);
            if (self.phase != .set) return;
            self.erase();
            var record: Record = .{
                .high = self.high,
                .mark = @truncate(mark),
                .base_ms = self.clock.base_ms,
                .base_count = self.clock.base_count,
                .rate = self.clock.rate,
                .fastest = self.clock.fastest,
                .slowest = self.clock.slowest,
            };
            const words: *const Record.Words = @ptrCast(&record);
            record.checksum = Record.checksum_of(words);
            for (words[1..], 1..) |word, index| self.io.write_record(index, word);
            self.io.write_record(0, words[0]);
        }

        fn wait(self: *Self) Timeout!void {
            (try self.synchronized()).leave();
        }

        /// Returns inside a critical section in which the synchronized registers do not hold the bus (DS 19.6.8).
        fn synchronized(self: *Self) Timeout!@TypeOf(@as(Io, undefined).enter_critical_section()) {
            for (0..wait_limit) |_| {
                const cs = self.io.enter_critical_section();
                if (!self.io.is_busy()) return cs;
                cs.leave();
            }
            return error.Timeout;
        }
    };
}

/// The next quarter of a wrap. The overflow stands for the fourth.
fn refresh_after(mark: u64) u64 {
    const quarter = (mark >> 30) + 1;
    return (if (quarter % 4 == 0) quarter + 1 else quarter) << 30;
}

fn joined(high: u32, low: u32) u64 {
    return @as(u64, high) << 32 | low;
}

const Registers = struct {
    const regs = &microzig.chip.peripherals.RTC.MODE0;
    const record: *volatile Record.Words = @ptrFromInt(record_address);

    fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
        return microzig.interrupt.enter_critical_section();
    }

    fn is_foreground(_: Registers) bool {
        return !microzig.cpu.executing_isr() and microzig.interrupt.globally_enabled();
    }

    fn open_bus(_: Registers) void {
        clocks.open_bus(.rtc);
    }

    fn connect_clock(_: Registers) clocks.Error!void {
        if (!try clocks.generator_has(.GCLK2, .OSCULP32K, 1)) return error.ChannelLocked;
        try clocks.connect(.RTC, .GCLK2);
    }

    fn kept_its_clock(_: Registers) bool {
        return clocks.rtc_kept_its_clock();
    }

    fn reset_cause(_: Registers) ?reset_controller.Cause {
        return reset_controller.cause();
    }

    fn is_busy(_: Registers) bool {
        return regs.STATUS.read().SYNCBUSY != 0;
    }

    fn settings(_: Registers) Settings {
        return .{
            .control = regs.CTRL.raw,
            .events = regs.EVCTRL.raw,
            .correction = regs.FREQCORR.raw,
            .debug = regs.DBGCTRL.raw,
        };
    }

    fn set_enabled(_: Registers, enabled: bool) void {
        regs.CTRL.write(.{ .SWRST = 0, .ENABLE = @intFromBool(enabled), .MODE = .COUNT32, .MATCHCLR = 0, .PRESCALER = .DIV1 });
    }

    fn reset(_: Registers) void {
        regs.CTRL.write(.{ .SWRST = 1, .ENABLE = 0, .MODE = .COUNT32, .MATCHCLR = 0, .PRESCALER = .DIV1 });
    }

    fn clear_debug_control(_: Registers) void {
        regs.DBGCTRL.write_raw(0);
    }

    fn stop_continuous_reads(_: Registers) void {
        regs.READREQ.write_raw(0);
    }

    fn request_count(_: Registers) void {
        regs.READREQ.write(.{ .ADDR = 0x10, .RCONT = 0, .RREQ = 1 });
    }

    fn count(_: Registers) u32 {
        return regs.COUNT.raw;
    }

    fn set_compare(_: Registers, value: u32) void {
        regs.COMP.write_raw(value);
    }

    fn clear_match(_: Registers) void {
        regs.INTFLAG.write_raw(match_bit);
    }

    fn has_matched(_: Registers) bool {
        return regs.INTFLAG.read().CMP0 != 0;
    }

    fn has_overflowed(_: Registers) bool {
        return regs.INTFLAG.read().OVF != 0;
    }

    fn clear_overflow(_: Registers) void {
        regs.INTFLAG.write_raw(overflow_bit);
    }

    fn enable_interrupts(_: Registers) void {
        regs.INTENSET.write_raw(match_bit | overflow_bit);
    }

    fn disable_interrupts(_: Registers) void {
        regs.INTENCLR.write_raw(0xff);
    }

    /// The bits of INTFLAG, INTENSET and INTENCLR (DS 19.8.8, 19.8.11, 19.8.14).
    const match_bit = 1 << 0;
    const overflow_bit = 1 << 7;

    fn enable_line(_: Registers) void {
        microzig.interrupt.enable(.RTC);
    }

    fn set_pending(_: Registers) void {
        microzig.cpu.interrupt.set_pending(.RTC);
    }

    fn read_record(_: Registers, index: usize) u32 {
        return record[index];
    }

    fn write_record(_: Registers, index: usize, word: u32) void {
        record[index] = word;
    }

    fn cycles(_: Registers) u64 {
        return time.get_ticks();
    }

    fn main_hz(_: Registers) u32 {
        return clocks.main_hz;
    }

    /// Open loop the CPU clock is no reference (DS Table 37-52).
    fn follows_frames(_: Registers) bool {
        return clocks.config.source == .dfll48m_usb;
    }

    /// Startup has opened the bus gate of USB.
    fn frame_number(_: Registers) u11 {
        return microzig.chip.peripherals.USB.DEVICE.FNUM.read().FNUM;
    }
};
