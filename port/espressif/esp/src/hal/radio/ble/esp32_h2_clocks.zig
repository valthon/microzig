//! ESP32-H2 clock rules, modem bus access and BLE timer source selection for
//! the BLE controller, alone or beside 802.15.4.
const std = @import("std");
const microzig = @import("microzig");
const shared = @import("shared-registers");
const clock_gates = @import("../esp32_h2_clock_gates.zig");
const clocks = @import("../../clocks/esp32_h2.zig");
const rng = @import("../../rng.zig");
const systimer = @import("../../systimer.zig");
const cs_enter = microzig.interrupt.enter_critical_section;
const p = microzig.chip.peripherals;

pub fn check_frequencies(freq: clocks.Frequencies) error{InvalidCpuClock}!void {
    // IDF v6.1.1 esp_system/port/soc/esp32h2/Kconfig.cpu lists 48/64/96 MHz
    // for silicon. The RNG's 16 MHz APB floor bounds the wait to 96 us:
    // 1536 APB cycles (IDF esp_hw_support/hw_random.c), within one tenth
    // of the default 1 ms tick in rtos.Options.
    switch (freq.cpu_clk_freq) {
        48_000_000, 64_000_000, 96_000_000 => {},
        else => return error.InvalidCpuClock,
    }
    if (freq.apb_clk_freq < rng.h2_ble_min_apb_hz) return error.InvalidCpuClock;
}

// Like the portable 802.15.4 RF lease, put only the modem bus master in TEE
// mode so the MAC can access SRAM. A BLE-only image holds the lease for the boot.
// IDF v6.1.1: hal/apm_types.h APM_MASTER_MODEM and APM_SEC_MODE_TEE,
// soc/esp32h2/register/soc/tee_reg.h TEE_M4_MODE, and bootloader_init_mem.
pub fn allow_modem_sram_access(register: anytype) error{ModemAccessDenied}!void {
    const tee_mode = 0;
    shared.modify(register, .{ .M4_MODE = tee_mode });
    if (register.read().M4_MODE != tee_mode) return error.ModemAccessDenied;
}

/// Move the BLE timer to the main crystal by way of RC32K, with the timer's
/// gates open.
pub inline fn select_timer_source(hw: anytype) error{ClockTimeout}!void {
    const rc32k_was_off = !hw.rc32k_enabled();
    if (rc32k_was_off) hw.power_rc32k(true);
    // Restore the original RC32K power state on success or timeout.
    defer if (rc32k_was_off) hw.power_rc32k(false);
    if (rc32k_was_off) try hw.settle_rc32k();
    hw.select_rc32k();
    hw.select_xtal();
    if (rc32k_was_off) {
        // The BLE timer has been ungated and is running from XTAL.
        try hw.wait_ble_ticks();
    }
}

pub const lp_timer_hz = 100_000;
pub const lp_timer_divider = clocks.xtal_clk_freq / lp_timer_hz - 1;

pub const Modem = struct {
    // IDF v6.1.1 modem_clock_impl.c, modem_clock.c, and
    // hal/esp32h2/include/hal/modem_syscon_ll.h.
    pub fn enable_and_reset(_: Modem) void {
        const cs = cs_enter();
        defer cs.leave();
        clock_gates.apply(.{ .ble = 1 }, true);
        shared.modify(&p.MODEM_SYSCON.CLK_CONF, .{
            .CLK_MODEM_SEC_EN = 1,
            .CLK_MODEM_SEC_ECB_EN = 1,
            .CLK_MODEM_SEC_CCM_EN = 1,
            .CLK_MODEM_SEC_BAH_EN = 1,
            .CLK_BLE_TIMER_EN = 1,
            .CLK_BLE_TIMER_APB_EN = 1,
        });
        const reset = &p.MODEM_SYSCON.MODEM_RST_CONF;
        shared.modify(reset, .{ .RST_BTMAC = 1 });
        shared.modify(reset, .{ .RST_BTMAC = 0 });
        shared.modify(reset, .{ .RST_BTMAC_APB = 1 });
        shared.modify(reset, .{ .RST_BTMAC_APB = 0 });
        shared.modify(reset, .{ .RST_BLE_TIMER = 1 });
        shared.modify(reset, .{ .RST_BLE_TIMER = 0 });
        shared.modify(reset, .{ .RST_MODEM_ECB = 1, .RST_MODEM_CCM = 1, .RST_MODEM_BAH = 1, .RST_MODEM_SEC = 1 });
        shared.modify(reset, .{ .RST_MODEM_ECB = 0, .RST_MODEM_CCM = 0, .RST_MODEM_BAH = 0, .RST_MODEM_SEC = 0 });
    }

    // IDF v6.1.1 modem_clock_impl.c and hal/esp32h2/modem_clock_hal.c:
    // select RC32K temporarily before switching to the main XTAL.
    pub fn rc32k_enabled(_: Modem) bool {
        return p.PMU.HP_SLEEP_LP_CK_POWER.read().HP_SLEEP_XPD_RC32K != 0;
    }

    pub fn power_rc32k(_: Modem, enabled: bool) void {
        // The RNG can also update this register from another task.
        shared.guarded_modify(microzig.interrupt, &p.PMU.HP_SLEEP_LP_CK_POWER, .{ .HP_SLEEP_XPD_RC32K = @intFromBool(enabled) });
    }

    pub fn settle_rc32k(_: Modem) error{ClockTimeout}!void {
        // IDF v6.1.1 esp_hw_support/port/esp32h2/include/soc/rtc.h:
        // SOC_DELAY_RC32K_ENABLE. Pad by one tick for quantization.
        const timer = systimer.Unit.unit0;
        timer.delay_ticks(comptime 300 * systimer.ticks_per_us() + 1) catch return error.ClockTimeout;
    }

    pub fn select_rc32k(_: Modem) void {
        shared.guarded_modify(microzig.interrupt, &p.LP_CLKRST.LPPERI, .{ .LP_SEL_XTAL32K = 1, .LP_BLETIMER_32K_SEL = 1 });
    }

    pub fn select_xtal(_: Modem) void {
        const cs = cs_enter();
        defer cs.leave();
        clear_sources();
        shared.modify(&p.LP_CLKRST.LPPERI, .{ .LP_SEL_XTAL = 1, .LP_BLETIMER_DIV_NUM = lp_timer_divider });
    }

    fn clear_sources() void {
        shared.modify(&p.LP_CLKRST.LPPERI, .{
            .LP_SEL_OSC_SLOW = 0,
            .LP_SEL_OSC_FAST = 0,
            .LP_SEL_XTAL = 0,
            .LP_SEL_XTAL32K = 0,
        });
    }

    pub fn wait_ble_ticks(_: Modem) error{ClockTimeout}!void {
        // IDF v6.1.1 modem_clock_impl.c waits two BLE RTC ticks. Its
        // archive routine has an unbounded loop. The BLE-only register patch
        // records the routine's start/read/stop/clear sequence.
        const timer = p.BLE_RTC_TIMER;
        timer.START.write(.{ .TRIGGER = 1 });
        defer {
            timer.STOP.write(.{ .TRIGGER = 1 });
            timer.CLEAR.write(.{ .TRIGGER = 1 });
        }
        const start = timer.COUNT.read().TICKS;
        // Allow an extra RTC tick for the phase of the start snapshot.
        // 4096 CPU polls cover 30 us even at 96 MHz and one cycle per poll.
        for (0..4096) |_| {
            if (timer.COUNT.read().TICKS -% start >= 3) return;
        }
        return error.ClockTimeout;
    }
};

test "H2 BLE verifies the TEE mode write and preserves the other register bits" {
    const Register = struct {
        const Fields = packed struct(u32) { M4_MODE: u2, reserved: u30 };
        value: u32 = 0x1237,
        writable: bool,

        pub fn read(self: *@This()) Fields {
            return @bitCast(self.value);
        }

        pub fn write_raw(self: *@This(), value: u32) void {
            if (self.writable) self.value = value;
        }
    };
    var locked: Register = .{ .writable = false };
    try std.testing.expectError(error.ModemAccessDenied, allow_modem_sram_access(&locked));
    var reg: Register = .{ .writable = true };
    try allow_modem_sram_access(&reg);
    try std.testing.expectEqual(0x1234, reg.value);
}

test "H2 BLE admission rejects a slow APB clock before claiming the controller" {
    for ([_]u32{ 48_000_000, 64_000_000, 96_000_000 }) |cpu| {
        try check_frequencies(.{ .cpu_clk_freq = cpu, .ahb_clk_freq = 24_000_000, .apb_clk_freq = rng.h2_ble_min_apb_hz });
        try std.testing.expectError(error.InvalidCpuClock, check_frequencies(.{
            .cpu_clk_freq = cpu,
            .ahb_clk_freq = 24_000_000,
            .apb_clk_freq = rng.h2_ble_min_apb_hz - 1,
        }));
    }
    try std.testing.expectError(error.InvalidCpuClock, check_frequencies(.{
        .cpu_clk_freq = 32_000_000,
        .ahb_clk_freq = 32_000_000,
        .apb_clk_freq = 32_000_000,
    }));
}
