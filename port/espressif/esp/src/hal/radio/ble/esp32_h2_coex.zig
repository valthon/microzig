//! ESP32-H2 clocks, resets, admission and configuration for the BLE controller
//! that shares the radio with 802.15.4. `bluetooth_coex.zig` reads this file in
//! place of `esp32_c6.zig`.
const std = @import("std");
const microzig = @import("microzig");
const shared = @import("shared-registers");
const c = @import("esp-wifi-driver");
const chip_clocks = @import("esp32_h2_clocks.zig");
const controller = @import("controller.zig");
const radio = @import("../../radio.zig");
const rtos = @import("../../rtos.zig");
const analog = @import("../../analog/esp32_c6.zig");
const ble_clocks = @import("../../clocks/esp32_h2_ble.zig");
const clocks = @import("../../clocks/esp32_h2.zig");
const p = microzig.chip.peripherals;
const cs_enter = microzig.interrupt.enter_critical_section;

pub const CoexModemHw = @import("esp32_c6.zig").CoexModemHw;
pub const configure_timer4 = @import("esp32_c6.zig").configure_timer4;

pub const Chip = struct {
    pub const InitError = radio.InitError || error{ InvalidCpuClock, ControllerFailed };
    pub const Config = @import("config_h2.zig").Config;
    extern fn r_ble_controller_init(*Config) c_int;
    pub const controller_init = r_ble_controller_init;

    // IDF v6.1.1 soc/esp32h2/include/soc/interrupts.h: BT MAC, BT BB,
    // LP BLE timer, BLE timer and BLE security.
    pub const interrupt_sources: []const c_int = &.{ 15, 16, 3, 19, 20 };
    pub const callout_priority: rtos.Priority = @import("../timer.zig").coex_task_priority();

    pub fn admit() error{InvalidCpuClock}!void {
        _ = try read_admitted();
    }

    /// `prepare_start` pinned the clocks before the controller is configured.
    pub fn configure(cfg: *Config, _: void) void {
        cfg.rtc_freq = chip_clocks.lp_timer_hz;
        cfg.main_xtal_freq = clocks.xtal_clk_freq / 1_000_000;
        cfg.cpu_freq_mhz = @intCast(ble_clocks.pinned().cpu_clk_freq / 1_000_000);
    }

    pub fn coex_init() InitError!void {
        if (c.coex_init() != 0) return error.ControllerFailed;
    }

    pub fn public_address() [6]u8 {
        // IDF v6.1.1 esp_hw_support/mac_addr.c and port/esp32h2/Kconfig.mac.
        return @import("../../efuse_h2.zig").read_mac();
    }
};

fn read_admitted() error{InvalidCpuClock}!clocks.Frequencies {
    const freq = clocks.read_frequencies() orelse return error.InvalidCpuClock;
    try chip_clocks.check_frequencies(freq);
    return freq;
}

var timer_source: TimerSource = .{};

/// The caller has reserved the peer transition and not parked 802.15.4. The
/// first call of the boot selects the BLE timer's source; each later call
/// verifies it. Then the clocks stay fixed for the boot.
pub fn prepare_start() error{ InvalidCpuClock, ClockTimeout, ControllerFailed }!void {
    try timer_source.prepare(SelectionHw{});
    const cs = cs_enter();
    defer cs.leave();
    const admitted = try read_admitted();
    if (!ble_clocks.is_pinned()) ble_clocks.pin(admitted);
}

const TimerSource = struct {
    selected: bool = false,

    fn prepare(self: *TimerSource, hw: anytype) error{ ClockTimeout, ControllerFailed }!void {
        if (self.selected) return if (hw.source_is_crystal()) {} else error.ControllerFailed;
        const borrowed = hw.borrow_modem_clock();
        defer if (borrowed) hw.return_modem_clock();
        // A failed acquisition also leaves the temporary owner registered.
        const held = hw.hold_shared_clocks(true);
        const result = if (held) select(hw) else error.ControllerFailed;
        const released = hw.hold_shared_clocks(false);
        try result;
        if (!released or !hw.source_is_crystal()) return error.ControllerFailed;
        self.selected = true;
    }

    fn select(hw: anytype) error{ClockTimeout}!void {
        hw.gate_ble_timer(true);
        defer hw.gate_ble_timer(false);
        try chip_clocks.select_timer_source(hw);
    }
};

const SelectionHw = struct {
    const oscillator: chip_clocks.Modem = .{};

    fn borrow_modem_clock(_: SelectionHw) bool {
        return analog.borrow_h2_modem_clock();
    }

    fn return_modem_clock(_: SelectionHw) void {
        analog.return_h2_modem_clock();
    }

    fn hold_shared_clocks(_: SelectionHw, enabled: bool) bool {
        return analog.temporary_reset_clocks(enabled);
    }

    fn gate_ble_timer(_: SelectionHw, enabled: bool) void {
        const on = @intFromBool(enabled);
        shared.guarded_modify(microzig.interrupt, &p.MODEM_SYSCON.CLK_CONF, .{ .CLK_BLE_TIMER_EN = on, .CLK_BLE_TIMER_APB_EN = on });
    }

    fn source_is_crystal(_: SelectionHw) bool {
        const source = p.LP_CLKRST.LPPERI.read();
        return source.LP_SEL_XTAL == 1 and source.LP_SEL_OSC_SLOW == 0 and source.LP_SEL_OSC_FAST == 0 and
            source.LP_SEL_XTAL32K == 0 and source.LP_BLETIMER_DIV_NUM == chip_clocks.lp_timer_divider;
    }

    pub fn rc32k_enabled(_: SelectionHw) bool {
        return oscillator.rc32k_enabled();
    }

    pub fn power_rc32k(_: SelectionHw, enabled: bool) void {
        oscillator.power_rc32k(enabled);
    }

    pub fn settle_rc32k(_: SelectionHw) error{ClockTimeout}!void {
        return oscillator.settle_rc32k();
    }

    pub fn select_rc32k(_: SelectionHw) void {
        oscillator.select_rc32k();
    }

    pub fn select_xtal(_: SelectionHw) void {
        oscillator.select_xtal();
    }

    pub fn wait_ble_ticks(_: SelectionHw) error{ClockTimeout}!void {
        return oscillator.wait_ble_ticks();
    }
};

// IDF v6.1.1 esp_hw_support/modem/port/esp32h2/modem_clock_impl.c
// BLE_CLOCK_DEPS. The clock user count drives the gates that BLE shares: BT,
// ETM, coexistence and the security engine's APB gate.
pub const private_clocks_on = .{
    .CLK_MODEM_SEC_EN = 1,
    .CLK_MODEM_SEC_ECB_EN = 1,
    .CLK_MODEM_SEC_CCM_EN = 1,
    .CLK_MODEM_SEC_BAH_EN = 1,
    .CLK_BLE_TIMER_EN = 1,
    .CLK_BLE_TIMER_APB_EN = 1,
};
pub const private_clocks_off = .{
    .CLK_MODEM_SEC_EN = 0,
    .CLK_MODEM_SEC_ECB_EN = 0,
    .CLK_MODEM_SEC_CCM_EN = 0,
    .CLK_MODEM_SEC_BAH_EN = 0,
    .CLK_BLE_TIMER_EN = 0,
    .CLK_BLE_TIMER_APB_EN = 0,
};
// IDF v6.1.1 hal/esp32h2/include/hal/modem_syscon_ll.h.
pub const local_reset_asserted = .{
    .RST_BTMAC = 1,
    .RST_BTMAC_APB = 1,
    .RST_BLE_TIMER = 1,
    .RST_MODEM_ECB = 1,
    .RST_MODEM_CCM = 1,
    .RST_MODEM_BAH = 1,
    .RST_MODEM_SEC = 1,
};
pub const local_reset_released = .{
    .RST_BTMAC = 0,
    .RST_BTMAC_APB = 0,
    .RST_BLE_TIMER = 0,
    .RST_MODEM_ECB = 0,
    .RST_MODEM_CCM = 0,
    .RST_MODEM_BAH = 0,
    .RST_MODEM_SEC = 0,
};
pub const btbb_reset_asserted = .{ .RST_BTBB = 1, .RST_BTBB_APB = 1 };
pub const btbb_reset_released = .{ .RST_BTBB = 0, .RST_BTBB_APB = 0 };

/// Caller holds the interrupt mask.
pub fn enable_clocks_locked() void {
    shared.modify(&p.MODEM_SYSCON.CLK_CONF, private_clocks_on);
    analog.shared_clocks_set_enabled(.ble, true);
}

test "H2 pair controller interrupt sources and LP divider" {
    for (0..32) |index| {
        const source: c_int = @intCast(index);
        try std.testing.expectEqual(switch (source) {
            3, 15, 16, 19, 20 => true,
            else => false,
        }, controller.supports_source(Chip.interrupt_sources, source));
    }
}

const FakeSelection = struct {
    const Step = enum { acquire, settle, ticks, release, readback };

    fail_at: ?Step = null,
    modem_clock: bool = false,
    shared_held: bool = false,
    timer_gate: bool = false,
    rc32k: bool = false,
    on_rc32k: bool = false,
    on_crystal: bool = false,
    selections: u32 = 0,
    during: ?*const fn () anyerror!void = null,

    fn borrow_modem_clock(self: *@This()) bool {
        defer self.modem_clock = true;
        return !self.modem_clock;
    }
    fn return_modem_clock(self: *@This()) void {
        self.modem_clock = false;
    }
    fn hold_shared_clocks(self: *@This(), enabled: bool) bool {
        std.debug.assert(self.modem_clock);
        self.shared_held = enabled;
        return self.fail_at != (if (enabled) Step.acquire else Step.release);
    }
    fn gate_ble_timer(self: *@This(), enabled: bool) void {
        std.debug.assert(self.shared_held);
        self.timer_gate = enabled;
    }
    fn source_is_crystal(self: *@This()) bool {
        return self.on_crystal and self.fail_at != .readback;
    }
    pub fn rc32k_enabled(self: *@This()) bool {
        return self.rc32k;
    }
    pub fn power_rc32k(self: *@This(), enabled: bool) void {
        self.rc32k = enabled;
    }
    pub fn settle_rc32k(self: *@This()) error{ClockTimeout}!void {
        if (self.during) |callback| callback() catch return error.ClockTimeout;
        if (self.fail_at == .settle) return error.ClockTimeout;
    }
    pub fn select_rc32k(self: *@This()) void {
        std.debug.assert(self.rc32k and self.timer_gate);
        self.on_rc32k = true;
    }
    pub fn select_xtal(self: *@This()) void {
        std.debug.assert(self.on_rc32k and self.timer_gate);
        self.on_crystal = true;
        self.selections += 1;
    }
    pub fn wait_ble_ticks(self: *@This()) error{ClockTimeout}!void {
        std.debug.assert(self.on_crystal and self.timer_gate and self.shared_held and self.modem_clock);
        if (self.fail_at == .ticks) return error.ClockTimeout;
    }

    fn expect_released(self: @This(), modem_clock: bool, rc32k: bool) !void {
        try std.testing.expect(!self.shared_held and !self.timer_gate);
        try std.testing.expectEqual(modem_clock, self.modem_clock);
        try std.testing.expectEqual(rc32k, self.rc32k);
    }
};

test "a failed H2 timer source selection releases what it took, and the next start retries it" {
    for (std.enums.values(FakeSelection.Step)) |step| {
        for ([_]bool{ false, true }) |live| {
            var source: TimerSource = .{};
            var hw: FakeSelection = .{ .fail_at = step, .modem_clock = live };
            const expected = switch (step) {
                .settle, .ticks => error.ClockTimeout,
                .acquire, .release, .readback => error.ControllerFailed,
            };
            try std.testing.expectError(expected, source.prepare(&hw));
            try hw.expect_released(live, false);
            try std.testing.expect(!source.selected);

            hw.fail_at = null;
            try source.prepare(&hw);
            try hw.expect_released(live, false);
            try std.testing.expect(source.selected and hw.on_crystal);
        }
    }
}

test "the H2 timer source is selected once, and a later start verifies it" {
    var source: TimerSource = .{};
    var hw: FakeSelection = .{ .rc32k = true };
    try source.prepare(&hw);
    try hw.expect_released(false, true);
    try source.prepare(&hw);
    try std.testing.expectEqual(1, hw.selections);
    hw.on_crystal = false;
    try std.testing.expectError(error.ControllerFailed, source.prepare(&hw));
    try std.testing.expectEqual(1, hw.selections);
}

test "a second BLE start cannot enter the H2 timer source selection of the first" {
    const Admission = @import("../ieee802154_admission.zig").Admission;
    const Starts = struct {
        var admission: Admission = .{};
        var source: TimerSource = .{};
        var entered = false;

        fn second() anyerror!void {
            entered = true;
            try std.testing.expectError(error.Busy, admission.begin_transition());
        }
    };
    var hw: FakeSelection = .{ .during = Starts.second };
    try Starts.admission.begin_transition();
    try Starts.source.prepare(&hw);
    Starts.admission.finish_peer(.idle);
    try std.testing.expect(Starts.entered);
    try std.testing.expectEqual(1, hw.selections);
    // The refused start reaches the verification, not a second selection.
    try Starts.admission.begin_transition();
    try Starts.source.prepare(&hw);
    try std.testing.expectEqual(1, hw.selections);
}
