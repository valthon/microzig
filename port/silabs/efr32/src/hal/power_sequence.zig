const std = @import("std");
const rules = @import("power_rules.zig");

pub fn light(io: anytype, until: u64, wait_lfxo: bool) bool {
    if (!io.arm_light(until)) return false;
    defer io.disarm_light();
    if (wait_lfxo) io.arm_lfxo();
    defer if (wait_lfxo) io.disarm_lfxo();
    if (!rules.light_can_wait(io.now(), until)) return false;
    if (wait_lfxo and io.lfxo_ready()) return false;
    wait_for_interrupt(io, false);
    return true;
}

/// RM §4.2.4.4.4 and §15.3.3. The old compare can still match while
/// the new value crosses to the low frequency domain.
pub fn arm_sysrtc(io: anytype, target: u32, limit: anytype) error{ClockStopped}!bool {
    if (!io.wait_compare(limit)) return error.ClockStopped;
    io.write_compare(rules.compare_value(target));
    if (!io.wait_compare(limit)) return error.ClockStopped;
    io.clear_compare();
    io.enable_compare();
    if (rules.target_live(io.counter(), target)) return true;
    io.disable_compare();
    return false;
}

pub fn deep(io: anytype, target: u32) error{ClockStopped}!bool {
    const edge = io.await_tick() orelse return error.ClockStopped;
    const stamp = io.stop_time();
    io.suspend_clocks();
    const do_sleep = rules.target_live(io.counter(), target);
    if (do_sleep) {
        io.clear_em2_wake();
        wait_for_interrupt(io, true);
    }
    io.resume_clocks();
    io.restore_time(stamp, edge);
    return do_sleep;
}

/// RM §9.4.3.1 and §8.3.8: a running DPLL owns its reference mux.
pub inline fn suspend_high_frequency(io: anytype, comptime uses_dpll: bool) void {
    io.switch_to_fsrco();
    if (uses_dpll) {
        io.disable_dpll();
        io.wait_dpll_disabled();
        io.disconnect_reference();
    }
}

pub inline fn resume_high_frequency(io: anytype, comptime needs_hfxo: bool, comptime uses_dpll: bool) void {
    if (needs_hfxo) io.wake_hfxo();
    if (uses_dpll) {
        io.connect_reference();
        io.wake_dpll();
    }
    io.restore_selected_muxes();
}

/// RM §16.3.1–2 and §4.2.4.4.4–5. A timeout leaves pending writes
/// alone, including on the next attempt if the clock is still stopped.
pub fn prepare_burtc(io: anytype, counts: ?u32, limit: anytype) error{ClockStopped}!void {
    io.clear_wake();
    io.unlock();
    io.disable_interrupts();
    if (io.enabled()) {
        if (!io.wait_sync(limit)) return error.ClockStopped;
        io.stop();
        if (!io.wait_sync(limit)) return error.ClockStopped;
        io.disable();
    }
    if (!io.wait_disabled(limit)) return error.ClockStopped;
    const target = counts orelse return;

    io.select_lfxo();
    io.configure();
    io.enable();
    io.write_counters(target);
    if (!io.wait_sync(limit)) return error.ClockStopped;
    io.clear_flags();
    io.enable_wake();
    io.start();
    if (!io.wait_sync(limit) or !io.wait_running(limit)) return error.ClockStopped;
}

/// RM §12.3.2.3. The write that commits entry can reset the device.
pub const PadMode = enum { disable, em4_exit, software_unlatch };

pub fn em4_entry(io: anytype) void {
    io.write_entry(.em4_exit, 0);
    for (0..4) |_| {
        io.write_entry(.em4_exit, 2);
        io.write_entry(.em4_exit, 3);
    }
    io.write_entry(.em4_exit, 2);
}

/// The second flag read catches an edge during the pad level reads.
pub fn wake_pin_active(io: anytype) bool {
    return io.flags() or io.levels() or io.flags();
}

pub fn timer_interrupt(other_pending: bool, boundary_pending: bool) bool {
    return other_pending or boundary_pending;
}

pub fn check_em4(busy: bool, debug: bool, active: bool) error{ Busy, DebuggerAttached, WakeActive }!void {
    if (busy) return error.Busy;
    if (debug) return error.DebuggerAttached;
    if (active) return error.WakeActive;
}

pub fn commit_em4(io: anytype, target: ?u32) error{ ClockStopped, WakeActive, TooShort, EntryBlocked }!noreturn {
    errdefer io.withdraw();
    try io.prepare_timer(target);
    if (!io.arm_pins()) return error.WakeActive;
    io.select_safe_clock(target != null);
    if (target) |counts| {
        if (!io.timer_live(counts)) return error.TooShort;
    }
    io.enter();
    return error.EntryBlocked;
}

pub fn borrowed_sources(requested: u32, enabled: u32) u32 {
    return requested & ~enabled;
}

pub fn arm_owned(io: anytype) void {
    io.clear_flag();
    io.dsb();
    io.clear_pending_line();
    io.set_source();
    io.set_line();
}

pub fn disarm_owned(io: anytype) void {
    io.clear_source();
    io.clear_flag();
    io.dsb();
    io.clear_pending_line();
    io.clear_line();
}

pub const Parity = enum {
    even,
    odd,

    fn mask(self: Parity) u32 {
        return switch (self) {
            .even => 0x5555_5555,
            .odd => 0xaaaa_aaaa,
        };
    }
};

pub const PinInterruptLines = struct {
    even: bool = false,
    odd: bool = false,
};

pub fn arm_gpio(io: anytype, pins: u32) PinInterruptLines {
    const saved: PinInterruptLines = .{ .even = io.enabled(.even), .odd = io.enabled(.odd) };
    io.enable_sources(pins);
    inline for (.{ Parity.even, Parity.odd }) |line| {
        if (pins & line.mask() != 0) io.enable(line);
    }
    return saved;
}

pub fn disarm_gpio(io: anytype, pins: u32, saved: PinInterruptLines) bool {
    io.disable_sources(pins);
    io.dsb();
    const flags = io.source_flags();
    const wake = flags & pins;
    // Detection stays armed between parts. Leave any edge that
    // arrives after this snapshot latched for the next check.
    io.clear_flags(wake);
    const application = flags & io.source_enables();
    inline for (.{ Parity.even, Parity.odd }) |line| {
        if (pins & line.mask() != 0) {
            if (application & line.mask() == 0) io.clear_pending(line);
            if (!@field(saved, @tagName(line))) io.disable(line);
        }
    }
    return wake != 0;
}

pub inline fn wait_for_interrupt(io: anytype, comptime deep_sleep: bool) void {
    io.set_deep(deep_sleep);
    io.before_wait();
    io.wfi();
    io.after_wait();
    if (deep_sleep) io.set_deep(false);
}

pub inline fn masked(io: anytype, comptime operation: anytype, args: anytype) @TypeOf(@call(.auto, operation, .{io} ++ args)) {
    const section = io.mask();
    defer section.leave();
    return @call(.auto, operation, .{io} ++ args);
}

pub const Transmitter = struct { enabled: bool, idle: bool, queued: u32 };
const Peripheral = @import("ownership_peripheral.zig").Peripheral;

pub fn peripheral_busy(io: anytype, comptime instance: Peripheral, se_quiet: bool) bool {
    return switch (comptime rules.rule(instance)) {
        .synchronous, .continues, .power => false,
        .engine => if (instance == .SEMAILBOX) !se_quiet else !io.aes_quiet(),
        .runs => io.clocked(instance) and io.timer_running(instance),
        .transmits => blk: {
            if (!io.clocked(instance)) break :blk false;
            if (io.ring_queued(instance)) break :blk true;
            const status = io.serial_status(instance);
            break :blk rules.transmitter_busy(status.enabled, status.idle, status.queued);
        },
    };
}

test "peripheral wake holds use enabled registers only" {
    const Registers = struct {
        gate: bool = false,
        ring: bool = false,
        tx: Transmitter = .{ .enabled = true, .idle = true, .queued = 0 },
        running: bool = false,
        aes: bool = true,

        fn clocked(self: @This(), comptime _: Peripheral) bool {
            return self.gate;
        }
        fn ring_queued(self: @This(), comptime _: Peripheral) bool {
            std.debug.assert(self.gate);
            return self.ring;
        }
        fn serial_status(self: @This(), comptime _: Peripheral) Transmitter {
            std.debug.assert(self.gate);
            return self.tx;
        }
        fn timer_running(self: @This(), comptime _: Peripheral) bool {
            std.debug.assert(self.gate);
            return self.running;
        }
        fn aes_quiet(self: @This()) bool {
            return self.aes;
        }
    };
    inline for (.{ Peripheral.USART0, .EUSART0, .EUSART1 }) |instance| {
        var io: Registers = .{};
        try std.testing.expect(!peripheral_busy(io, instance, true));
        io.gate = true;
        try std.testing.expect(!peripheral_busy(io, instance, true));
        io.ring = true;
        try std.testing.expect(peripheral_busy(io, instance, true));
        io.ring = false;
        io.tx.queued = 1;
        try std.testing.expect(peripheral_busy(io, instance, true));
        io.tx.queued = 0;
        io.tx.idle = false;
        try std.testing.expect(peripheral_busy(io, instance, true));
        io.tx.idle = true;
        try std.testing.expect(!peripheral_busy(io, instance, true));
    }
    inline for (.{ Peripheral.TIMER0, .TIMER2, .TIMER3, .TIMER4 }) |instance| {
        try std.testing.expect(!peripheral_busy(Registers{ .running = true }, instance, true));
        try std.testing.expect(!peripheral_busy(Registers{ .gate = true }, instance, true));
        try std.testing.expect(peripheral_busy(Registers{ .gate = true, .running = true }, instance, true));
    }
    try std.testing.expect(peripheral_busy(Registers{ .aes = false }, .RADIOAES, true));
    try std.testing.expect(!peripheral_busy(Registers{}, .RADIOAES, true));
    try std.testing.expect(peripheral_busy(Registers{}, .SEMAILBOX, false));
    try std.testing.expect(!peripheral_busy(Registers{}, .SEMAILBOX, true));
}

pub fn check_sleep_entry(io: anytype) error{NotForeground}!void {
    if (!io.foreground()) return error.NotForeground;
}

pub fn check_em4_entry(io: anytype) error{ NotForeground, RadioOn }!void {
    try check_sleep_entry(io);
    if (io.radio_initialized()) return error.RadioOn;
}

test "shared entry check rejects handler, masks and radio for EM4" {
    const Context = struct {
        ipsr: u32 = 0,
        primask: u32 = 0,
        faultmask: u32 = 0,
        basepri: u32 = 0,
        radio: bool = false,

        fn foreground(self: @This()) bool {
            return rules.foreground(self.ipsr, self.primask, self.faultmask, self.basepri);
        }

        fn radio_initialized(self: @This()) bool {
            return self.radio;
        }
    };
    for ([_]Context{ .{ .ipsr = 17 }, .{ .primask = 1 }, .{ .faultmask = 1 }, .{ .basepri = 32 } }) |ctx| {
        try std.testing.expectError(error.NotForeground, check_sleep_entry(ctx));
        try std.testing.expectError(error.NotForeground, check_em4_entry(ctx));
    }
    try check_sleep_entry(Context{ .radio = true });
    try std.testing.expectError(error.RadioOn, check_em4_entry(Context{ .radio = true }));
    try check_em4_entry(Context{});
}

pub fn poll(comptime read: anytype, register: anytype, mask: u32, wanted: u32, limit: anytype) bool {
    // A ready event wins if it is already visible when the deadline is checked.
    // The poll count bounds the wait independently of the cycle counter.
    for (0..@max(limit.budget, 1)) |_| {
        if (read(register) & mask == wanted) return true;
        if (limit.expired()) return false;
    }
    return false;
}

test "clock polling ends with a stalled cycle counter" {
    const Register = struct {
        count: u32 = 0,
        ready_at: u32,

        fn read(self: *@This()) u32 {
            self.count += 1;
            return if (self.count >= self.ready_at) 3 else 0;
        }
    };
    const Deadline = struct {
        budget: u32 = 5,
        fired: bool = false,
        fn expired(self: @This()) bool {
            return self.fired;
        }
    };
    var ready: Register = .{ .ready_at = 5 };
    try std.testing.expect(poll(Register.read, &ready, 1, 1, Deadline{}));
    var stopped: Register = .{ .ready_at = 6 };
    try std.testing.expect(!poll(Register.read, &stopped, 1, 1, Deadline{}));
    try std.testing.expectEqual(@as(u32, 5), stopped.count);
    var expired: Register = .{ .ready_at = 6 };
    try std.testing.expect(!poll(Register.read, &expired, 1, 1, Deadline{ .fired = true }));
    try std.testing.expectEqual(@as(u32, 1), expired.count);
}

pub fn arm_timer_alarm(io: anytype, target: u32) void {
    io.set_compare(target);
    io.clear_alarm();
    io.enable_alarm();
}

pub fn disarm_timer_alarm(io: anytype) void {
    io.disable_alarm();
    io.clear_alarm();
    io.dsb();
    if (!io.other_pending()) io.clear_pending();
}

pub const HeldBy = union(enum) {
    none,
    debug_window,
    low_frequency_clock,
    too_short,
    radio,
    peripheral: Peripheral,
};

pub const Slept = struct {
    reason: rules.Reason,
    depth: rules.Depth,
    held_by: HeldBy,
};

pub fn sleep(hw: anytype, comptime mode: rules.Mode, until: ?u64, guard: anytype) error{NotForeground}!Slept {
    try check_sleep_entry(hw);
    const end = rules.End.from_call(hw.now(), until);
    hw.prepare_alarm();
    var state: SleepState = .{ .result = .{ .reason = end.reason, .depth = .awake, .held_by = .none } };
    defer if ((comptime @TypeOf(hw.*).has_pins()) and state.armed) hw.end_pin_detection();
    while (true) {
        const quiet = if (mode == .em2) hw.secure_quiet() else true;
        if (masked(hw, end_or_part, .{ mode, end, guard, &state, quiet })) return state.result;
    }
}

const SleepState = struct {
    result: Slept,
    armed: bool = false,
    lf_failed: bool = false,
};

fn end_or_part(hw: anytype, comptime mode: rules.Mode, end: rules.End, guard: anytype, state: *SleepState, se_is_quiet: bool) bool {
    if (!sleep_part(hw, mode, end, guard, state, se_is_quiet)) return false;
    // The end of the call clears the flags, so only the result can report a
    // pin. An interrupt still runs its handler, and the caller knows the guard.
    if ((comptime @TypeOf(hw.*).has_pins()) and (if (state.armed) hw.pins_active() else hw.pin_levels())) state.result.reason = .pin;
    return true;
}

fn sleep_part(hw: anytype, comptime mode: rules.Mode, end: rules.End, guard: anytype, state: *SleepState, se_is_quiet: bool) bool {
    const use_pins = comptime @TypeOf(hw.*).has_pins();
    if (guard.ready()) {
        state.result.reason = .ready;
        return true;
    }
    if (hw.application_pending()) {
        state.result.reason = .interrupt;
        return true;
    }
    const now = hw.now();
    if (now >= end.us) return true;
    if (use_pins and !state.armed) {
        // The flag is cleared only when detection is off.
        hw.begin_pin_detection();
        state.armed = true;
    }
    const irqs = if (use_pins) arm_gpio(hw.gpio_interrupts(), hw.pin_mask()) else PinInterruptLines{};
    var pin_woke = false;
    {
        defer if (use_pins) {
            pin_woke = disarm_gpio(hw.gpio_interrupts(), hw.pin_mask(), irqs) or pin_woke;
        };
        pin_woke = use_pins and hw.pins_active();
        if (!pin_woke) {
            var part: rules.Part = .{ .depth = .em1, .until = end.us, .held_by = .none };
            if (mode == .em2) {
                const radio = hw.radio_initialized();
                const debug_until = hw.debug_until();
                const lf_ready = !state.lf_failed and hw.lfxo_ready();
                const busy = if (!radio and now >= debug_until and lf_ready) hw.busy(se_is_quiet) else null;
                part = rules.choose(now, end, .{ .radio = radio, .debug_until = debug_until, .lf_ready = lf_ready, .busy = busy != null });
                const held: HeldBy = switch (part.held_by) {
                    .none => .none,
                    .debug_window => .debug_window,
                    .low_frequency_clock => .low_frequency_clock,
                    .too_short => .too_short,
                    .radio => .radio,
                    .peripheral => .{ .peripheral = busy.? },
                };
                if (state.result.depth != .em2 and state.result.held_by == .none) state.result.held_by = held;
                if (part.depth == .em2) {
                    const reached = hw.sleep_deep(part.until) catch blk: {
                        state.lf_failed = true;
                        state.result.held_by = .low_frequency_clock;
                        break :blk false;
                    };
                    if (reached) {
                        state.result.depth = .em2;
                        state.result.held_by = .none;
                    } else {
                        part = .{ .depth = .em1, .until = end.us, .held_by = .none };
                    }
                }
            }
            if (part.depth == .em1 and !(use_pins and hw.pins_active()) and light(hw, part.until, part.held_by == .low_frequency_clock and !state.lf_failed)) {
                if (state.result.depth == .awake) state.result.depth = .em1;
            }
            pin_woke = use_pins and hw.pins_active();
        }
    }
    if (pin_woke) {
        state.result.reason = .pin;
        return true;
    }
    if (hw.application_pending()) {
        state.result.reason = .interrupt;
        return true;
    }
    if (hw.now() >= end.us) return true;
    return false;
}

pub const Em4Error = error{
    NotForeground,
    RadioOn,
    NoWakeSource,
    TooShort,
    TooLong,
    ClockStopped,
    Busy,
    DebuggerAttached,
    WakeActive,
    EntryBlocked,
};

fn wait_before_em4(hw: anytype, wait_lfxo: bool) error{ClockStopped}!void {
    const debug_until = hw.debug_until();
    var attempt: u64 = 0;
    while (attempt <= debug_until) : (attempt += 1) {
        const cs = hw.mask();
        defer cs.leave();
        if (hw.now() >= debug_until) break;
        _ = light(hw, debug_until, false);
    } else return error.ClockStopped;
    if (!wait_lfxo) return;
    const lf_until = hw.lfxo_retry_start() + @TypeOf(hw.*).lfxo_limit_us;
    for (0..@TypeOf(hw.*).lfxo_limit_us) |_| {
        const cs = hw.mask();
        defer cs.leave();
        if (hw.lfxo_ready()) return;
        if (hw.now() >= lf_until) return error.ClockStopped;
        _ = light(hw, lf_until, true);
    }
    return error.ClockStopped;
}

pub fn enter_em4(hw: anytype, after_us: ?u64) Em4Error!noreturn {
    try check_em4_entry(hw);
    const target = if (after_us) |us| try rules.burtc_ticks(us) else null;
    if (target == null and !hw.has_em4_pins()) return error.NoWakeSource;
    hw.enable_burtc();
    hw.io_barrier();
    try wait_before_em4(hw, target != null or hw.burtc_enabled());
    const quiet = hw.secure_quiet();
    const section = hw.mask();
    defer section.leave();
    try check_em4(
        hw.busy(quiet) != null or hw.em4_pin_interrupt_enabled(),
        hw.debugger_enabled(),
        hw.em4_pin_active(),
    );
    return commit_em4(hw.em4_transaction(), target);
}
