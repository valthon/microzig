//! ESP32-H2 LP timer. Target 0 is shared with sleep. Both alarm owners
//! use polling, and own UPDATE and the hardware capture enables exclusively.
const microzig = @import("microzig");
const p = microzig.chip.peripherals;
const timer = p.LP_TIMER;

/// Keep one mutable token per foreground client at a stable address until
/// disable succeeds. An arm that returns AlarmQuiescenceUnknown also retains
/// the candidate token. The current token may be used to poll from an ISR.
pub const Token = struct { reserved: u8 = 0 };

pub const SleepError = error{ AlarmQuiescenceUnknown, BootDrainFailed, Busy };

pub const Error = SleepError || error{
    NotOwner,
    AlreadyArmed,
    AlarmPending,
    NoPending,
    InvalidInterval,
    TimerExpired,
};

const Phase = enum { boot, boot_failed, free, idle, armed, uncertain, sleep, sleep_uncertain };
var phase: Phase = .boot;
var owner: ?*const Token = null;

pub const half_range: u48 = 1 << 47;
// ESP-IDF v6.1.1 sleep_modes.c:timer_wakeup_prepare uses a 16-tick lead.
pub const alarm_lead = 16;
// Includes a tick of phase margin. See docs/design/esp32h2-sleep.md.
pub const drain_ticks = 4;

pub fn now() u48 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return snapshot();
}

/// The caller holds the critical section, including in cache-off sleep code.
pub inline fn snapshot() u48 {
    // H2 TRM v1.2 §11.4.3: XTAL, stall and reset captures share BUF0.
    // Reserve their enables at startup. Every UPDATE also writes them off.
    timer.UPDATE.write(.{ .MAIN_TIMER_UPDATE = 1 });
    const lo = timer.MAIN_BUF0_LOW.read().MAIN_TIMER_BUF0_LOW;
    const hi = timer.MAIN_BUF0_HIGH.read().MAIN_TIMER_BUF0_HIGH;
    return (@as(u48, hi) << 32) | lo;
}

/// Called once, before timer users, by normal HAL startup.
pub fn startup() void {
    init_target(default_drain_polls);
}

const default_drain_polls = 32_768;

fn init_target(poll_limit: usize) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (phase != .boot) return;
    timer.UPDATE.write(.{});
    timer.INT_ENA.modify(.{ .SOC_WAKEUP_INT_ENA = 0 });
    phase = .boot_failed;
    drain_with_limit(poll_limit) catch return;
    clear();
    phase = .free;
}

pub fn arm_after(token: *Token, ticks: u48) Error!void {
    return arm(token, ticks, null);
}

/// Bench-only seams. Normal startup and arm use the same paths without fault injection.
pub const bench = struct {
    pub const arm_with_checkpoint = arm;
    pub const startup_with_poll_limit = init_target;
};

fn arm(token: *Token, ticks: u48, comptime checkpoint: ?*const fn (u48) void) Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const state = try acquisition_state(token);
    const start = snapshot();
    if (ticks < alarm_lead or ticks >= half_range) return error.InvalidInterval;
    if (state == .free) try clean_unowned();

    const target = start +% ticks;
    if (!has_lead(target)) return error.TimerExpired;
    owner = token;
    phase = .armed;
    program(target);
    if (checkpoint) |hook| hook(target);
    if (has_lead(target)) return;

    // Resolve a match racing the enable before giving up the claim.
    drain() catch |err| {
        phase = .uncertain;
        return err;
    };
    if (raw_pending()) return;
    phase = state;
    if (state == .free) owner = null;
    return error.TimerExpired;
}

fn acquisition_state(token: *const Token) Error!Phase {
    switch (phase) {
        .boot, .boot_failed => return error.BootDrainFailed,
        .free => return .free,
        .sleep, .sleep_uncertain => return error.Busy,
        .idle, .armed, .uncertain => {
            if (owner != token) return error.Busy;
            return switch (phase) {
                .idle => .idle,
                .armed => if (raw_pending()) error.AlarmPending else error.AlreadyArmed,
                .uncertain => error.AlarmQuiescenceUnknown,
                else => unreachable,
            };
        },
    }
}

pub fn pending(token: *const Token) Error!bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try check_owner(token);
    return phase != .idle and raw_pending();
}

pub fn acknowledge(token: *const Token) Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try check_owner(token);
    if (phase == .idle or !raw_pending()) return error.NoPending;
    try stop_owned();
    phase = .idle;
}

pub fn disable(token: *const Token) Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try check_owner(token);
    if (phase != .idle) try stop_owned();
    owner = null;
    phase = .free;
}

fn check_owner(token: *const Token) Error!void {
    switch (phase) {
        .boot, .boot_failed => return error.BootDrainFailed,
        .sleep, .sleep_uncertain => return error.Busy,
        else => if (owner != token) return error.NotOwner,
    }
}

fn stop_owned() error{AlarmQuiescenceUnknown}!void {
    drain() catch |err| {
        phase = .uncertain;
        return err;
    };
    clear();
}

/// Internal sleep entry points run under the sleep transaction's critical section.
pub fn test_reset_boot() void {
    if (!@hasDecl(microzig, "usb_sleep_trace")) @compileError("sleep recording backend required");
    phase = .boot;
    owner = null;
}

pub fn check_boot() error{BootDrainFailed}!void {
    if (phase == .boot or phase == .boot_failed) return error.BootDrainFailed;
}

pub fn acquire_sleep() SleepError!void {
    switch (phase) {
        .boot, .boot_failed => return error.BootDrainFailed,
        .sleep_uncertain => try release_sleep(true),
        .free => {},
        else => return error.Busy,
    }
    try clean_unowned();
    phase = .sleep;
}

pub fn release_sleep(armed: bool) error{AlarmQuiescenceUnknown}!void {
    if (armed) {
        drain() catch |err| {
            phase = .sleep_uncertain;
            return err;
        };
        clear();
    }
    phase = .free;
}

fn clean_unowned() SleepError!void {
    const route = p.INTERRUPT_CORE0.LP_RTC_TIMER_INTR_MAP.read().LP_RTC_TIMER_INTR_MAP;
    // ESP-IDF v6.1.1 H2 interrupt matrix uses 6 as its invalid CPU interrupt;
    // MicroZig also recognizes its own disabled route, zero.
    if ((route != 0 and route != 6) or timer.INT_ENA.read().SOC_WAKEUP_INT_ENA != 0)
        return error.Busy;
    if (!raw_pending()) return;
    drain() catch |err| {
        phase = .boot_failed;
        return err;
    };
    clear();
}

pub inline fn has_lead(target: u48) bool {
    const remaining = target -% snapshot();
    return remaining >= alarm_lead and remaining < half_range;
}

pub inline fn program(target: u48) void {
    timer.TAR0_LOW.write(.{ .MAIN_TIMER_TAR_LOW0 = @truncate(target) });
    timer.TAR0_HIGH.write(.{ .MAIN_TIMER_TAR_HIGH0 = @truncate(target >> 32), .MAIN_TIMER_TAR_EN0 = 1 });
    if (!@hasDecl(microzig, "usb_sleep_trace")) asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

/// H2's write-only enable does not cancel a loaded alarm (bench h2/req-017).
/// Move the comparator out of range instead. Update high first so that neither
/// half of the replacement can alias the live count around a low-word wrap.
pub inline fn park() void {
    const target = snapshot() -% (@as(u48, 1) << 32);
    timer.TAR0_HIGH.write(.{ .MAIN_TIMER_TAR_HIGH0 = @truncate(target >> 32), .MAIN_TIMER_TAR_EN0 = 0 });
    if (!@hasDecl(microzig, "usb_sleep_trace")) asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    timer.TAR0_LOW.write(.{ .MAIN_TIMER_TAR_LOW0 = @truncate(target) });
    if (!@hasDecl(microzig, "usb_sleep_trace")) asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

fn drain() error{AlarmQuiescenceUnknown}!void {
    return drain_with_limit(default_drain_polls);
}

fn drain_with_limit(poll_limit: usize) error{AlarmQuiescenceUnknown}!void {
    park();
    const start = snapshot();
    for (0..poll_limit) |_| {
        if (snapshot() -% start >= drain_ticks) return;
    }
    return error.AlarmQuiescenceUnknown;
}

fn raw_pending() bool {
    return alarm_latched(timer.INT_RAW.read());
}

fn alarm_latched(raw: @TypeOf(timer.INT_RAW.read())) bool {
    return raw.SOC_WAKEUP_INT_RAW != 0;
}

fn clear() void {
    timer.INT_CLR.write(alarm_clear);
}

const alarm_clear: @TypeOf(timer.INT_CLR.read()) = .{ .SOC_WAKEUP_INT_CLR = 1 };

test "overflow alone is not an alarm and alarm W1C preserves overflow" {
    const expect = @import("std").testing.expect;
    try expect(!alarm_latched(@bitCast(@as(u32, 1) << 30)));
    try expect(alarm_latched(@bitCast(@as(u32, 1) << 31)));
    try expect(@as(u32, @bitCast(alarm_clear)) == @as(u32, 1) << 31);
}
