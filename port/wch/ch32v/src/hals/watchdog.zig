const std = @import("std");
const microzig = @import("microzig");
const peripherals = microzig.chip.peripherals;
const RCC = peripherals.RCC;
const IWDG = peripherals.IWDG;
const WWDG = peripherals.WWDG;
const EXTEND = peripherals.EXTEND;
const Claim = @import("claim.zig").Claim;
const lsi = @import("lsi.zig");
const clock = @import("time.zig");
const wait_until_ready = @import("time.zig").wait_until_ready;
const flag_clear = @import("flag_clear.zig");

pub const iwdg = struct {
    pub const Bound = enum { at_least, at_most };
    pub const Config = struct { timeout_us: u32, bound: Bound };
    pub const Error = error{ OutOfRange, Timeout, Busy, VerifyFailed, ClockUnconfigured };

    const Settings = struct { prescaler: u3, reload: u12 };
    const us_per_second = 1_000_000;
    var claim: Claim = .{};

    fn select(cfg: Config, min_hz: u32, max_hz: u32) error{OutOfRange}!Settings {
        const scaled = @as(u64, cfg.timeout_us) * (if (cfg.bound == .at_least) max_hz else min_hz);
        if (scaled == 0) return error.OutOfRange;
        const minimum_ticks = (scaled + us_per_second - 1) / us_per_second;
        const maximum_ticks = scaled / us_per_second;

        var best: ?Settings = null;
        var best_ticks: u64 = 0;
        for (0..7) |index| {
            const divisor = @as(u64, 4) << @as(u3, @intCast(index));
            const counts = switch (cfg.bound) {
                .at_least => (minimum_ticks + divisor - 1) / divisor,
                .at_most => @min(maximum_ticks / divisor, 4096),
            };
            if (counts == 0 or counts > 4096) continue;
            const ticks = counts * divisor;
            if (best == null or (if (cfg.bound == .at_least) ticks < best_ticks else ticks > best_ticks)) {
                best = .{ .prescaler = @intCast(index), .reload = @intCast(counts - 1) };
                best_ticks = ticks;
            }
        }
        return best orelse error.OutOfRange;
    }

    // RM §7.3 Table 7-1 and the EVT SDK both use halfword accesses.
    // Keep the generated addresses, overriding the SVD's 32-bit accesses.
    const Word = microzig.mmio.Mmio(u16);
    const key: *volatile Word = @ptrCast(&IWDG.CTLR);
    const prescale: *volatile Word = @ptrCast(&IWDG.PSCR);
    const reload: *volatile Word = @ptrCast(&IWDG.RLDR);
    const status_reg: *volatile microzig.mmio.Mmio(packed struct(u16) {
        pvu: bool,
        rvu: bool,
        reserved: u14,
    }) = @ptrCast(&IWDG.STATR);

    const update_us = 5 * us_per_second / lsi.minimum_hz; // RM §7.3.4.
    // DS V2.7 Table 4-14 specifies 100 us typical and no maximum. Use a
    // 10 ms failure threshold (100× typical), above the bench's observed
    // >835 us start-up, plus two RM-bounded register update intervals.
    const startup_us = 100 * 100 + 2 * update_us;

    pub fn start(cfg: Config) Error!void {
        if (!microzig.hal.clocks.is_configured() or !clock.is_usable()) return error.ClockUnconfigured;
        try claim.acquire();
        errdefer claim.release();
        const settings = try select(cfg, lsi.minimum_hz, lsi.maximum_hz);
        const deadline = clock.deadline_after_admitted(.from_us(startup_us));

        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();

            try deadline.check(clock.get_time_since_boot());
            RCC.RSTSCKR.write(.{ .LSION = 1, .RMVF = 0 });
        }
        try wait_until_ready({}, lsi_ready, deadline, clock.get_time_since_boot, null);
        try wait_until_ready({}, registers_ready, deadline, clock.get_time_since_boot, null);

        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();

            try deadline.check(clock.get_time_since_boot());
            key.write_raw(0x5555);
            try deadline.check(clock.get_time_since_boot());
            prescale.write_raw(settings.prescaler);
            try deadline.check(clock.get_time_since_boot());
            reload.write_raw(settings.reload);
        }

        // RM §7.2.1/§7.3.4: configure and verify before enable. A
        // four-LSI-cycle reload can expire sooner than PVU/RVU can clear.
        try wait_until_ready({}, registers_ready, deadline, clock.get_time_since_boot, null);
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        const matches = @as(u3, @truncate(prescale.raw)) == settings.prescaler and
            @as(u12, @truncate(reload.raw)) == settings.reload;
        try deadline.check(clock.get_time_since_boot());
        if (!matches) return error.VerifyFailed;
        // Seed the counter as in EVT IWDG_Feed_Init. There is no wait or
        // verification after the start key, even for the shortest reload.
        try deadline.check(clock.get_time_since_boot());
        feed();
        try deadline.check(clock.get_time_since_boot());
        key.write_raw(0xcccc);
    }

    fn lsi_ready(_: void) error{}!bool {
        return RCC.RSTSCKR.read().LSIRDY != 0;
    }

    fn registers_ready(_: void) error{}!bool {
        const status = status_reg.read();
        return !status.pvu and !status.rvu;
    }

    pub fn feed() void {
        key.write_raw(0xaaaa);
    }
};

pub const wwdg = struct {
    pub const Config = struct { prescaler: u2, window: u7, counter: u7 };
    const early_warning_flag = 1;
    const first_live_count = 0x40;
    const first_window = 0x41;
    var claim: Claim = .{};

    fn validate(cfg: Config) error{OutOfRange}!void {
        if (cfg.window < first_window or cfg.counter < first_live_count) return error.OutOfRange;
    }

    /// RM §8.2.1: peripheral bus cycles per counter decrement.
    pub fn tick_pclk_cycles(prescaler: u2) u32 {
        return @as(u32, 4096) << prescaler;
    }

    inline fn check_window(current: u7, window: u7, reload: u7) error{ TooEarly, OutOfRange }!void {
        if (reload < first_live_count or current < first_live_count) return error.OutOfRange;
        if (current >= window) return error.TooEarly;
    }

    pub fn start(cfg: Config) error{ OutOfRange, Busy, ClockUnconfigured }!void {
        if (!@import("clocks.zig").is_ready() or @import("clocks.zig").try_get_freqs() == null)
            return error.ClockUnconfigured;
        try claim.acquire();
        errdefer claim.release();
        try validate(cfg);

        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        @import("rcc_gate.zig").modify(.APB1PCENR, .{ .WWDGEN = 1 });
        WWDG.STATR.write_raw(flag_clear.rw0(early_warning_flag, early_warning_flag));
        WWDG.CFGR.write(.{ .WDGTB = cfg.prescaler, .W = cfg.window, .EWI = 1 });
        WWDG.CTLR.write(.{ .WDGA = 1, .T = cfg.counter });
        @import("clocks.zig").note_claim();
    }

    /// Reload an active watchdog. Schedule feeds within the window with
    /// enough slack for the free-running WWDG tick. At 0x40 the
    /// hardware's expiry edge may arrive before the reload is accepted.
    pub noinline fn feed(counter: u7) error{ TooEarly, OutOfRange }!void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        if (counter < first_live_count or RCC.APB1PCENR.read().WWDGEN == 0) return error.OutOfRange;
        const window = WWDG.CFGR.read().W;
        const control = WWDG.CTLR.read();
        if (control.WDGA == 0) return error.OutOfRange;
        try check_window(control.T, window, counter);
        WWDG.CTLR.write(.{ .WDGA = 1, .T = counter });
    }

    pub fn take_early_warning() error{ClockUnconfigured}!bool {
        if (!@import("clocks.zig").is_ready()) return error.ClockUnconfigured;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        if (RCC.APB1PCENR.read().WWDGEN == 0 or WWDG.STATR.read().WEIF == 0) return false;
        WWDG.STATR.write_raw(flag_clear.rw0(early_warning_flag, early_warning_flag));
        return true;
    }
};

pub const ResetCause = packed struct(u6) {
    pin: bool,
    por: bool,
    software: bool,
    iwdg: bool,
    wwdg: bool,
    lockup: bool,
};

pub fn reset_cause() ResetCause {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    const flags = RCC.RSTSCKR.read();
    return .{
        .pin = flags.PINRSTF != 0,
        .por = flags.PORRSTF != 0,
        .software = flags.SFTRSTF != 0,
        .iwdg = flags.IWDGRSTF != 0,
        .wwdg = flags.WWDGRSTF != 0,
        .lockup = EXTEND.EXTEND_CTR.read().LOCKUP_RSTF != 0,
    };
}

pub fn clear_reset_cause() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    // RM §3.4.10 and §33.2.1. Preserve LSION and EXTEN RW controls.
    RCC.RSTSCKR.write(.{ .LSION = RCC.RSTSCKR.read().LSION, .RMVF = 1 });
    @import("extend.zig").modify(.{ .LOCKUP_RSTF = 1 });
}

/// RM §34.2.1: DBGMCU_CR is CSR 0x7c0.
pub fn debug_freeze(independent: bool, window: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    const mask: u32 = (1 << 8) | (1 << 9);
    const old = asm volatile ("csrr %[old], 0x7c0"
        : [old] "=r" (-> u32),
    );
    const bits = (@as(u32, @intFromBool(independent)) << 8) | (@as(u32, @intFromBool(window)) << 9);
    asm volatile ("csrw 0x7c0, %[value]"
        :
        : [value] "r" ((old & ~mask) | bits),
        : .{ .memory = true });
}

test "IWDG rounds against opposite LSI bounds" {
    const testing = std.testing;
    try testing.expectEqual(iwdg.Settings{ .prescaler = 0, .reload = 1499 }, try iwdg.select(.{ .timeout_us = 100_000, .bound = .at_least }, 25_000, 60_000));
    try testing.expectEqual(iwdg.Settings{ .prescaler = 0, .reload = 624 }, try iwdg.select(.{ .timeout_us = 100_000, .bound = .at_most }, 25_000, 60_000));
    try testing.expectEqual(iwdg.Settings{ .prescaler = 0, .reload = 0 }, try iwdg.select(.{ .timeout_us = 160, .bound = .at_most }, 25_000, 60_000));
    try testing.expectEqual(iwdg.Settings{ .prescaler = 0, .reload = 0 }, try iwdg.select(.{ .timeout_us = 66, .bound = .at_least }, 25_000, 60_000));
    try testing.expectError(error.OutOfRange, iwdg.select(.{ .timeout_us = 159, .bound = .at_most }, 25_000, 60_000));
    try testing.expectError(error.OutOfRange, iwdg.select(.{ .timeout_us = 17_476_267, .bound = .at_least }, 25_000, 60_000));
    try testing.expectEqual(iwdg.Settings{ .prescaler = 6, .reload = 4095 }, try iwdg.select(.{ .timeout_us = 17_476_266, .bound = .at_least }, 25_000, 60_000));
}

test "WWDG rejects reloads with T6 clear and uses a strict upper window" {
    const testing = std.testing;
    try testing.expectEqual(4096, wwdg.tick_pclk_cycles(0));
    try testing.expectEqual(32_768, wwdg.tick_pclk_cycles(3));
    try testing.expectError(error.OutOfRange, wwdg.validate(.{ .prescaler = 0, .window = 0x40, .counter = 0x7f }));
    try testing.expectError(error.OutOfRange, wwdg.validate(.{ .prescaler = 0, .window = 0x7f, .counter = 0x3f }));
    try testing.expectError(error.OutOfRange, wwdg.check_window(0x41, 0x42, 0x3f));
    try testing.expectError(error.TooEarly, wwdg.check_window(0x42, 0x42, 0x7f));
    try wwdg.check_window(0x41, 0x42, 0x40);
    try wwdg.check_window(0x40, 0x41, 0x7f);
}

test "reset cause snapshot excludes an interrupt clearing both registers" {
    RCC.RSTSCKR.raw = 1 << 29;
    EXTEND.EXTEND_CTR.latched = true;
    defer {
        RCC.RSTSCKR.raw = 0;
        EXTEND.EXTEND_CTR.latched = false;
    }

    const cause = reset_cause();
    try std.testing.expect(cause.iwdg and cause.lockup);
    try std.testing.expect(microzig.interrupt.enabled);
}
