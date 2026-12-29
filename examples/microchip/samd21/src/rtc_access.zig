//! What a self-test does to the RTC behind the back of its driver, and how it compares the RTC with other clocks.
const microzig = @import("microzig");
const hal = microzig.hal;
const rtc = hal.rtc;

pub const regs = &microzig.chip.peripherals.RTC.MODE0;

const retained: *volatile rtc.Record.Words = @ptrFromInt(rtc.record_address);

/// The lower half of a field that has two words.
pub fn retained_word(comptime field: []const u8) *volatile u32 {
    return &retained[@offsetOf(rtc.Record, field) / 4];
}

/// The count at which the date gets there, by the record of the driver.
pub fn alarm_count(date: u64) u64 {
    const record: *volatile rtc.Record = @ptrFromInt(rtc.record_address);
    const clock: rtc.Clock = .{ .base_ms = record.base_ms, .base_count = record.base_count, .rate = record.rate };
    return clock.count_at(date);
}

/// Waits until `COUNT` has the value. The driver takes it for a jump of the clock.
pub fn set_count(value: u32) void {
    wait_until_idle();
    regs.COUNT.write_raw(value);
    wait_until_idle();
}

/// Past the driver, which is off.
pub fn read_count() u32 {
    wait_until_idle();
    regs.READREQ.write(.{ .ADDR = 0x10, .RCONT = 0, .RREQ = 1 });
    wait_until_idle();
    return regs.COUNT.raw;
}

pub fn wait_until_idle() void {
    var timeout: hal.time.Timeout = .init(10_000);
    while (regs.STATUS.read().SYNCBUSY != 0 and !timeout.expired()) {}
}

/// What two clocks counted between two stamps. One second is enough.
pub const Ruler = struct {
    ticks: u64,
    cycles: u64,

    /// Whether `cycles` CPU cycles are `ticks` ticks, two more or less. Neither clock keeps its rate since the
    /// measurement: allow 0.2 % for them.
    pub fn is_time(ruler: Ruler, cycles: u64, ticks: u64) bool {
        const measured = cycles * ruler.ticks;
        const tolerance = 2 + ticks / 500;
        return measured >= (ticks -| tolerance) * ruler.cycles and measured <= (ticks + tolerance) * ruler.cycles;
    }
};

/// Foretells when a compare comes.
///
/// A count is some ticks old when its synchronization ends, so a compare comes before the moment that a stamp and the rate
/// alone give for it. The data sheet does not say by how much, so this measures it.
pub const Forecast = struct {
    ruler: Ruler,
    /// CPU cycles from that moment to the compare.
    offset: i64 = 0,

    /// `hal.time.get_ticks` when the compare for `count` comes.
    pub fn of(forecast: Forecast, now: rtc.Stamp, count: u64) u64 {
        const at = now.cycles + (count -| now.count) * forecast.ruler.cycles / forecast.ruler.ticks;
        return @intCast(@as(i64, @intCast(at)) + forecast.offset);
    }

    /// Awake, with alarms of its own, of which it leaves none. The date has to be set. `NoCompare` if one has not come, or
    /// not while the measurement could see it.
    pub fn measure(ruler: Ruler) !Forecast {
        const uncorrected: Forecast = .{ .ruler = ruler };
        const rounds = 16;
        // Longer than the RTC can take for the ticks that a count is old.
        const limit_us = 1_000;
        var sum: i64 = 0;
        for (0..rounds) |_| {
            errdefer rtc.clear_alarm();
            const now = try rtc.stamp();
            const date = 4 + try rtc.get_time();
            try rtc.set_alarm(date, ignore_alarm);
            const at = uncorrected.of(now, alarm_count(date));
            // The handler would take the flag away. It runs after each round.
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (has_compare_come()) return error.NoCompare;
            while (!has_compare_come()) {
                if (hal.time.get_ticks() > at + limit_us * (hal.clocks.main_hz / 1_000_000)) return error.NoCompare;
            }
            sum += @as(i64, @intCast(hal.time.get_ticks())) - @as(i64, @intCast(at));
        }
        return .{ .ruler = ruler, .offset = @divFloor(sum, rounds) };
    }

    fn ignore_alarm() void {}
};

/// Whether the RTC has reached `COMP0`. The handler clears it.
pub fn has_compare_come() bool {
    return regs.INTFLAG.read().CMP0 != 0;
}

pub fn frame() u11 {
    return microzig.chip.peripherals.USB.DEVICE.FNUM.read().FNUM;
}

/// Waits for the next frame. False if the host sends none.
pub fn has_frames() bool {
    const start = frame();
    var timeout: hal.time.Timeout = .init(10_000);
    while (frame() == start) if (timeout.expired()) return false;
    return true;
}
