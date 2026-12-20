const std = @import("std");
const assert = std.debug.assert;

const microzig = @import("microzig");
const xosc_freq = microzig.board.xosc_freq;
const peripherals = microzig.chip.peripherals;
const RESETS = peripherals.RESETS;
const chip = @import("compatibility.zig").chip;
const common = @import("clocks/common.zig");
const plan = @import("dormant_clock_plan.zig");
const resets = @import("resets.zig");
const max_sys_hz = common.max_sys_hz;

/// RP2040 §2.18.3 and RP2350 §8.6.4 specify the checks, without a latency limit.
/// Budget at least 10 ms per wait at the fastest clk_sys used during it.
pub const wait_budget_ms = 10;

pub const WaitReads = struct {
    reset: u32 = 0,
    lock: u32 = 0,
};

const PllRegs = microzig.chip.types.peripherals.PLL_SYS;

pub const Configuration = struct {
    refdiv: u6,
    fbdiv: u32,
    postdiv1: u3,
    postdiv2: u3,

    pub fn frequency(config: Configuration) u32 {
        return @as(u32, xosc_freq) / config.refdiv * config.fbdiv / config.postdiv1 / config.postdiv2;
    }
};

pub const PLL = enum(u1) {
    sys,
    usb,

    fn get_regs(pll: PLL) *volatile PllRegs {
        return switch (pll) {
            .sys => peripherals.PLL_SYS,
            .usb => peripherals.PLL_USB,
        };
    }

    fn mask(pll: PLL) resets.Mask {
        return switch (pll) {
            .sys => .only(.pll_sys),
            .usb => .only(.pll_usb),
        };
    }

    pub fn reset(pll: PLL) void {
        _ = pll.reset_bounded(max_sys_hz / 100) catch @panic("PLL reset timed out");
    }

    fn reset_bounded(pll: PLL, max_reads: u32) error{Timeout}!u32 {
        const reset_mask = pll.mask();
        resets.reset_block(reset_mask);
        resets.unreset_block(reset_mask);
        return resets.wait_for_reset_done_bounded(reset_mask, max_reads);
    }

    pub fn power_down(pll: PLL) void {
        if (pll.in_reset()) return;
        pll.get_regs().PWR.modify(.{ .PD = 1, .POSTDIVPD = 1, .VCOPD = 1 });
    }

    fn in_reset(pll: PLL) bool {
        return @as(u32, @bitCast(RESETS.RESET.read())) & @as(u32, @bitCast(pll.mask())) != 0;
    }

    pub fn matches(pll: PLL, comptime config: ?Configuration) bool {
        if (pll.in_reset()) return config == null;
        const regs = pll.get_regs();
        const power = regs.PWR.read();
        const cfg = config orelse return power.PD == 1 and power.VCOPD == 1 and power.POSTDIVPD == 1;
        const cs = regs.CS.read();
        const prim = regs.PRIM.read();
        return plan.fields_match(plan.PllReadback{
            .lock = cs.LOCK == 1,
            .bypass = cs.BYPASS == 0,
            .refdiv = cs.REFDIV == cfg.refdiv,
            .fbdiv = regs.FBDIV_INT.read().FBDIV_INT == cfg.fbdiv,
            .powered = power.PD == 0,
            .vco = power.VCOPD == 0,
            .postdivider_enabled = power.POSTDIVPD == 0,
            .integer_mode = power.DSMPD == 1,
            .postdiv1 = prim.POSTDIV1 == cfg.postdiv1,
            .postdiv2 = prim.POSTDIV2 == cfg.postdiv2,
        });
    }

    pub fn is_locked(pll: PLL) bool {
        const pll_regs = pll.get_regs();
        return pll_regs.CS.read().LOCK == 1;
    }

    pub fn apply(pll: PLL, comptime config: Configuration) void {
        _ = pll.apply_bounded(config, max_sys_hz) catch @panic("PLL startup timed out");
    }

    pub fn apply_bounded(pll: PLL, comptime config: Configuration, comptime sys_hz: u32) error{Timeout}!WaitReads {
        comptime assert(config.fbdiv >= 16 and config.fbdiv <= 320);
        comptime assert(config.postdiv1 >= 1 and config.postdiv1 <= 7);
        comptime assert(config.postdiv2 >= 1 and config.postdiv2 <= 7);
        comptime assert(config.postdiv2 <= config.postdiv1);

        const pll_regs = pll.get_regs();
        const ref_freq = xosc_freq / @as(u32, config.refdiv);
        const vco_freq = ref_freq * config.fbdiv;
        comptime assert(ref_freq <= vco_freq / 16);

        // 1. program reference clock divider
        // 2. program feedback divider
        // 3. turn on the main power and vco
        // 4. wait for vco to lock
        // 5. set up post dividers and turn them on

        if (pll.matches(config)) return .{};

        const max_reads = comptime sys_hz / (1000 / wait_budget_ms);
        const reset_reads = try pll.reset_bounded(max_reads);

        // load vco related dividers
        pll_regs.CS.write_raw(config.refdiv);
        pll_regs.FBDIV_INT.modify(.{ .FBDIV_INT = config.fbdiv });

        // turn on PLL
        pll_regs.PWR.modify(.{ .PD = 0, .VCOPD = 0 });

        if (chip == .RP2350) {
            const lock_reads = try qualify_lock(pll_regs, config, sys_hz, max_reads);
            return .{ .reset = reset_reads, .lock = lock_reads };
        }

        const lock_reads = try common.poll_register(&pll_regs.CS.raw, 1 << 31, 1 << 31, max_reads, wait_budget_ms * 1000);
        enable_postdivider(pll_regs, config);
        return .{ .reset = reset_reads, .lock = lock_reads };
    }
};

inline fn enable_postdivider(regs: *volatile PllRegs, comptime config: Configuration) void {
    regs.PRIM.modify(.{
        .POSTDIV1 = config.postdiv1,
        .POSTDIV2 = config.postdiv2,
    });

    regs.PWR.modify(.{ .POSTDIVPD = 0 });
}

noinline fn qualify_lock(regs: *volatile PllRegs, comptime config: Configuration, comptime sys_hz: u32, max_reads: u32) linksection(".ram_text") error{Timeout}!u32 {
    const Poll = struct {
        registers: *volatile PllRegs,
        timer: ?@import("system_timer.zig").Timer,
        postdivider_started: bool = false,

        pub fn now(self: *@This()) ?u32 {
            return if (self.timer) |timer| timer.read_low() else null;
        }

        pub fn read(self: *@This()) u32 {
            return self.registers.CS.raw;
        }

        pub fn start_qualification(self: *@This()) void {
            // RP2350 §8.6.4: start the postdivider only after seeing live LOCK.
            // Clear CS.LOCK_N and INTR.LOCK_N_STICKY with W1C writes
            // (Tables 669 and 673), leaving the programmed REFDIV in CS.
            self.registers.CS.write_raw((1 << 30) | @as(u32, config.refdiv));
            self.registers.INTR.write_raw(1);
            if (!self.postdivider_started) {
                enable_postdivider(self.registers, config);
                self.postdivider_started = true;
            }
        }
        pub fn stop_qualification(self: *@This()) void {
            if (self.postdivider_started) self.registers.PWR.modify(.{ .POSTDIVPD = 1 });
        }
    };
    var poll: Poll = .{ .registers = regs, .timer = common.poll_timer };
    // The datasheet supplies no settling interval. Observe 100 µs without
    // losing lock before routing consumers to the PLL. Use an extra TIMER
    // tick for quantization, or the minimum three cycles per APB read
    // (RP2350 §2.1.4). Reacquisition uses the original lock wait budget.
    const qualify_us = 100;
    const qualify_reads = (@as(u64, sys_hz) * qualify_us + 2_999_999) / 3_000_000;
    return plan.poll_pll_lock(&poll, max_reads, wait_budget_ms * 1000, @intCast(qualify_reads), qualify_us + 1);
}
