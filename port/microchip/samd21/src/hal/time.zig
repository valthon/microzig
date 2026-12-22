const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const ticks = @import("ticks.zig");
const Counter = ticks.Counter(clocks.main_hz / 1_000_000);
const peripherals = microzig.cpu.peripherals;
const systick = peripherals.systick;

var epoch: u32 = 0;

/// Called with interrupts masked and the inherited counter stopped.
pub fn reset_epoch() void {
    epoch = 0;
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
    epoch +%= 1;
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
    return Counter.sample(epoch, if (pending) systick.VAL.read().CURRENT else current, pending);
}

pub fn get_ticks() u64 {
    return sample().cycles();
}

pub fn get_time_since_boot() microzig.drivers.time.Absolute {
    return @fromBackingInt(sample().us());
}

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
