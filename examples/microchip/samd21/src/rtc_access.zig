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
