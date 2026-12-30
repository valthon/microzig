const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const ticks = @import("ticks.zig");
const Counter = ticks.Counter(clocks.main_hz / 1_000_000);
const peripherals = microzig.cpu.peripherals;
const systick = peripherals.systick;

var epoch: u32 = 0;
/// Microseconds that passed while SysTick stood still.
var offset: u64 = 0;

/// Called with interrupts masked and the inherited counter stopped.
pub fn reset_epoch() void {
    epoch = 0;
    offset = 0;
}

/// Called with interrupts masked by startup.
pub fn init() void {
    require_systick();
    // ARM B3.2.12. SysTick has the highest configurable priority.
    peripherals.scb.SHPR[2] &= 0x00ff_ffff;
    systick.LOAD.write(.{ .RELOAD = Counter.period - 1 });
    systick.CTRL.write_raw(0b111);
}

pub fn interrupt() callconv(.c) void {
    count_wrap();
}

/// For a wrap that came while the interrupt was off, with interrupts masked.
pub fn count_wrap() void {
    epoch +%= 1;
}

/// Moves the time forward, with interrupts masked. For a caller that knows how long SysTick stood still at least.
pub fn advance(us: u64) void {
    offset += us;
}

/// How far the wraps of SysTick are from the multiples of its period, in microseconds of `get_time_since_boot`. It only
/// grows.
pub fn get_offset() u64 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return offset;
}

fn require_systick() void {
    if (microzig.options.hal.time_base == .none)
        @compileError("SAMD21 hal.time requires microzig_options.hal.time_base = .systick");
}

fn sample() Counter {
    require_systick();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const current = systick.VAL.read().CURRENT;
    const pending = peripherals.scb.ICSR.read().PENDSTSET != 0;
    var counter: Counter = .sample(epoch, if (pending) systick.VAL.read().CURRENT else current, pending);
    counter.offset = offset;
    return counter;
}

pub fn get_ticks() u64 {
    return sample().cycles();
}

pub fn get_time_since_boot() microzig.drivers.time.Absolute {
    return @fromBackingInt(sample().us());
}

/// The time-out of a driver's wait. Unlike a comparison with a deadline it also ends while
/// interrupts are masked, if the wait checks it more than once in each SysTick period of 262 ms.
/// A wait looks for its event once more after the time-out has expired, since a preemption can last
/// longer than the time-out.
pub const Timeout = struct {
    elapsed: ticks.Elapsed,
    limit: u64,

    /// Never expires early: it counts for the fastest clock.
    pub fn init(us: u32) Timeout {
        return .since(get_ticks(), us);
    }

    /// For a time that began earlier, at this value of `get_ticks`.
    pub fn since(start: u64, us: u32) Timeout {
        return .{ .elapsed = .{ .last = start }, .limit = ticks.delay_cycles(us, clocks.max_hz) };
    }

    pub fn expired(timeout: *Timeout) bool {
        return timeout.elapsed.update(get_ticks(), Counter.period) >= timeout.limit;
    }
};

pub fn sleep_us(us: u64) void {
    require_systick();
    if (systick.CTRL.read().ENABLE == 0) @panic("SAMD21 time base has not started");
    var remaining = us;
    while (remaining != 0) {
        const chunk: u32 = @intCast(@min(remaining, 0xffff_ffff));
        const duration = ticks.delay_cycles(chunk, clocks.max_hz);
        const start = get_ticks();
        while (true) {
            const now = get_ticks();
            const elapsed = if (now >= start) now - start else Counter.span - start + now;
            if (elapsed >= duration) break;
        }
        remaining -= chunk;
    }
}

pub fn sleep_ms(ms: u32) void {
    sleep_us(@as(u64, ms) * 1000);
}
