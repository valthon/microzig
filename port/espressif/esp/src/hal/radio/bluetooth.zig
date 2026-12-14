//! ESP32-C6 chip adapters for the BLE controller and HCI transport.
const shared = @import("shared-registers");
const std = @import("std");
const microzig = @import("microzig");
const c = @import("esp-wifi-driver");
const abi = @import("ble/abi.zig");
const controller = @import("ble/controller.zig");
const modem_reset = @import("ble/modem_reset.zig");
const radio = @import("../radio.zig");
const rtos = @import("../rtos.zig");
const osi = @import("osi.zig");
const analog = @import("../analog/esp32_c6.zig");
const p = microzig.chip.peripherals;
const cs_enter = microzig.interrupt.enter_critical_section;
const rng = @import("../rng.zig");
const Core = controller.Core(Chip);
pub const Controller = Core.Controller;
pub const Error = Core.Error;
pub const interrupt_handler = Core.interrupt_handler;
pub const Packet = controller.Packet;
pub const PacketKind = controller.PacketKind;
pub const host = controller.host;
pub const SecurityProvider = controller.SecurityProvider;

const Chip = struct {
    pub const InitError = radio.InitError || error{ InvalidCpuClock, ControllerFailed };
    pub const Admission = void;
    pub const RadioInitError = radio.InitError;
    pub const init_radio = radio.init_ble;
    pub const Config = c.esp_bt_controller_config_t;
    extern fn r_ble_controller_init(*Config) c_int;
    pub const controller_init = r_ble_controller_init;

    // IDF v6.1.1 soc/esp32c6/include/soc/interrupts.h: BT MAC, BT BB,
    // LP timer, BLE timer and BLE security.
    pub const interrupt_sources: []const c_int = &.{ 4, 5, 7, 9, 10 };
    pub const callout_priority: rtos.Priority = if (radio.coex_enabled) @import("timer.zig").coex_task_priority() else .lowest;

    pub fn export_symbols() void {
        if (@import("../compatibility.zig").chip != .esp32_c6)
            @compileError("BLE controller is supported only on ESP32-C6");
    }

    pub fn admit() InitError!Admission {
        // C6 TRM §8.2.4.1: PLL root / 3, no extra HS divider or
        // 120 MHz force. This must match cfg.cpu_freq_mhz.
        const cpu = p.PCR.CPU_FREQ_CONF.read();
        if (p.PCR.SYSCLK_CONF.read().SOC_CLK_SEL != 1 or cpu.CPU_HS_DIV_NUM != 0 or cpu.CPU_HS_120M_FORCE != 0)
            return error.InvalidCpuClock;
    }

    pub fn pin_admission(_: Admission) void {}

    pub fn configure(cfg: *Config, _: void) void {
        cfg.rtc_freq = lp_timer_hz;
        cfg.main_xtal_freq = 40;
        cfg.version_num = chip_revision();
        cfg.cpu_freq_mhz = 160;
    }

    pub fn coex_init() InitError!void {
        if (radio.coex_enabled and c.coex_init() != 0) return error.ControllerFailed;
    }

    pub fn public_address() [6]u8 {
        // IDF v6.1.1 esp_hw_support/mac_addr.c and port/esp32c6/Kconfig.mac:
        // with four universal addresses, BT uses the base address plus two.
        var mac = radio.read_mac(.sta);
        mac[5] +%= 2;
        return mac;
    }

    pub fn phy_on() InitError!void {
        if (radio.coex_enabled) {
            osi.phy_modem_enable(.bt);
            @import("coex.zig").btbb_enable(1);
            if (c.coex_enable() != 0) return error.ControllerFailed;
        } else {
            phy_enable();
            abi.bt_bb_v2_init_cmplx(1);
        }
    }

    pub const coex_funcs: abi.CoexFuncs = if (radio.coex_enabled)
        @import("coex.zig").ble_status_funcs
    else
        .{ .set = no_coex, .clear = no_coex };
    fn no_coex(_: u32, _: u32) callconv(.c) void {}
    // C6 TRM v1.2 §8.2.4.4, §8.5 MODEM_SYSCON/LPCON clock/reset
    // registers; sequence and crystal divider from IDF v6.1.1 modem_clock.c,
    // modem_syscon_ll.h and bt.c esp_bt_rtc_slow_clk_select.
    pub fn clocks_on() error{}!void {
        const cs = cs_enter();
        defer cs.leave();
        if (comptime @import("../lp_companion_config.zig").enabled)
            @import("../lp_companion_hp.zig").require_hp_owned_lp_access();
        shared.modify(&p.MODEM_SYSCON.CLK_CONF, .{
            .CLK_MODEM_SEC_EN = 1,
            .CLK_MODEM_SEC_ECB_EN = 1,
            .CLK_MODEM_SEC_CCM_EN = 1,
            .CLK_MODEM_SEC_BAH_EN = 1,
            .CLK_MODEM_SEC_APB_EN = 1,
            .CLK_BLE_TIMER_EN = 1,
            .CLK_ETM_EN = 1,
        });
        if (radio.coex_enabled) {
            analog.shared_clocks_set_enabled(.ble, true);
            shared.modify(&p.MODEM_LPCON.CLK_CONF, .{ .CLK_LP_TIMER_EN = 1 });
        } else {
            shared.modify(&p.MODEM_SYSCON.CLK_CONF1, .{ .CLK_BT_APB_EN = 1, .CLK_BT_EN = 1 });
            shared.modify(&p.MODEM_LPCON.CLK_CONF, .{ .CLK_COEX_EN = 1, .CLK_LP_TIMER_EN = 1 });
        }
        shared.modify(&p.MODEM_LPCON.LP_TIMER_CONF, .{
            .CLK_LP_TIMER_SEL_OSC_SLOW = 0,
            .CLK_LP_TIMER_SEL_OSC_FAST = 0,
            .CLK_LP_TIMER_SEL_XTAL = 1,
            .CLK_LP_TIMER_SEL_XTAL32K = 0,
            .CLK_LP_TIMER_DIV_NUM = lp_timer_divider(chip_revision()),
        });
        shared.modify(&p.MODEM_SYSCON.MODEM_RST_CONF, .{ .RST_BTMAC = 1, .RST_BTMAC_APB = 1, .RST_BLE_TIMER = 1, .RST_MODEM_SEC = 1 });
        shared.modify(&p.MODEM_SYSCON.MODEM_RST_CONF, .{ .RST_BTMAC = 0, .RST_BTMAC_APB = 0, .RST_BLE_TIMER = 0, .RST_MODEM_SEC = 0 });
    }

    pub fn reset_modem(opts: u8, start: u8) linksection(".ram_text") callconv(.c) void {
        if (radio.coex_enabled) {
            const cs = cs_enter();
            defer cs.leave();
            return reset_modem_sequence(CoexModemHw{}, opts, start);
        }
        if (opts != 5 or start == 0) return;
        const cs = cs_enter();
        defer cs.leave();
        modem_reset.pulse(&p.MODEM_SYSCON.MODEM_RST_CONF);
    }
};

/// Controller LP timer rate; config() reports it as rtc_freq (IDF v6.1.1
/// components/bt/controller/esp32c6/bt.c s_bt_lpclk_freq).
const lp_timer_hz = 100_000;
/// BLE LP timer XTAL input: the 40 MHz crystal on revision 0, 500 kHz on
/// later revisions (IDF v6.1.1 bt.c:466-467 MAIN_XTAL_FREQ_HZ{,_WORKROUND}).
const lp_timer_xtal_hz_rev0 = 40_000_000;
const lp_timer_xtal_hz_workaround = 500_000;
comptime {
    // IDF refuses an LP clock rate that does not divide the input
    // (bt.c:693-695); a truncated divider would misreport rtc_freq.
    if (lp_timer_xtal_hz_rev0 % lp_timer_hz != 0 or lp_timer_xtal_hz_workaround % lp_timer_hz != 0)
        @compileError("lp_timer_hz must divide both BLE LP timer XTAL inputs");
}
/// IDF v6.1.1 bt.c esp_bt_rtc_slow_clk_select, main XTAL source:
/// revision 0 divides the 40 MHz crystal; later revisions feed the BLE LP
/// timer's XTAL input at 500 kHz (the Wi-Fi power clock workaround,
/// components/soc/esp32c6/include/soc/soc_caps.h:640). The Wi-Fi power clock
/// that workaround needs on those revisions
/// (components/esp_hw_support/modem_clock.c:451-458) is enabled by
/// analog.radio_init.
fn lp_timer_divider(revision: u32) u12 {
    return if (revision == 0)
        lp_timer_xtal_hz_rev0 / lp_timer_hz - 1
    else
        lp_timer_xtal_hz_workaround / lp_timer_hz - 1;
}
/// IDF efuse_hal_chip_revision = major * 100 + minor. Field positions from
/// IDF v6.1.1 components/efuse/esp32c6/esp_efuse_table.csv:167-168:
/// WAFER_VERSION_MINOR is EFUSE_BLK1 bit 114, 4 bits; WAFER_VERSION_MAJOR is
/// EFUSE_BLK1 bit 118, 2 bits.
fn chip_revision() u32 {
    const efuse = @import("../efuse.zig");
    return @as(u32, efuse.read(.{ .block = 1, .bit_offset = 118, .bit_length = 2 })) * 100 +
        efuse.read(.{ .block = 1, .bit_offset = 114, .bit_length = 4 });
}

/// IDF v6.1.1 bt/controller/esp32c6/bt.c esp_reset_modem with coexistence enabled.
fn reset_modem_sequence(hw: anytype, opts: u8, start: u8) linksection(".ram_text") void {
    if (opts != 5) return;
    if (start == 0) return hw.timer_disable(4);
    hw.timer_set(4, 2, 15, 0, 5000);
    hw.timer_enable(4);
    hw.pulse_reset();
}

const CoexModemHw = struct {
    // bt.c:128-130 declares these libcoexist entry points.
    extern fn coex_hw_timer_set(idx: u8, src: u8, pti: u8, latency: u32, period: u32) void;
    extern fn coex_hw_timer_enable(idx: u8) void;
    extern fn coex_hw_timer_disable(idx: u8) void;

    fn timer_set(_: CoexModemHw, idx: u8, src: u8, pti: u8, latency: u32, period: u32) void {
        coex_hw_timer_set(idx, src, pti, latency, period);
    }
    fn timer_enable(_: CoexModemHw, idx: u8) void {
        coex_hw_timer_enable(idx);
    }
    fn timer_disable(_: CoexModemHw, idx: u8) void {
        coex_hw_timer_disable(idx);
    }
    fn pulse_reset(_: CoexModemHw) void {
        modem_reset.pulse(&p.MODEM_SYSCON.MODEM_RST_CONF);
    }
};
extern fn phy_init_param_set(u8) void;
extern fn phy_bbpll_en_usb(bool) void;
fn phy_enable() void {
    if (comptime rng.sar_option_enabled()) rng.hold_rf(.c6_ble);
    analog.phy_clocks_set_enabled(true);
    analog.calibration_clocks_set_enabled(true);
    defer {
        analog.calibration_clocks_set_enabled(false);
        if (!radio.coex_enabled) {
            const cs = cs_enter();
            defer cs.leave();
            shared.modify(&p.MODEM_SYSCON.CLK_CONF1, .{ .CLK_BT_APB_EN = 1, .CLK_BT_EN = 1 });
        }
    }
    phy_init_param_set(1);
    phy_bbpll_en_usb(true);
    var calibration: c.esp_phy_calibration_data_t = std.mem.zeroes(c.esp_phy_calibration_data_t);
    // IDF v6.1.1 esp_private/phy.h: 1 is ESP_CAL_DATA_CHECK_FAIL, reported
    // whenever the supplied calibration data is invalid, as it always is
    // here (zeroed). Full calibration still runs; phy_init.c only uses the
    // code to decide whether to store new data, and other values are reserved.
    _ = c.register_chipv7_phy(@ptrCast(&phy_data), &calibration, c.PHY_RF_CAL_FULL);
    phy_param_track_tot(false, true);
}
// IDF esp_phy/esp32c6/phy_init_data.h, same limits as the Wi-Fi adapter.
const phy_data: [128]u8 = blk: {
    var data: [128]u8 = @splat(0);
    data[0] = 0x0a;
    data[2..20].* = .{ 0x50, 0x50, 0x50, 0x50, 0x50, 0x4c, 0x4c, 0x4c, 0x4c, 0x48, 0x44, 0x3c, 0x3c, 0x3c, 0x4c, 0x4c, 0x4c, 0x48 };
    data[127] = 0x51;
    break :blk data;
};
extern fn phy_param_track_tot(bool, bool) void;

test "BLE-only task ABI removes a timed waiter and reclaims the task" {
    try Core.test_scheduler();
}

test "BLE-only task publication, external delete and self-delete preserve ownership" {
    try Core.test_task_lifetime();
}

test "BLE-only allocation and interrupt callbacks report ABI failures" {
    try Core.test_callback_errors();
}

test "BLE controller reports HCI loss before the receiver runs and wakes a blocked receiver" {
    try Core.test_hci_loss();
}

test "BLE LP timer divider follows the chip revision workaround" {
    try std.testing.expectEqual(@as(u12, 399), lp_timer_divider(0));
    try std.testing.expectEqual(@as(u12, 4), lp_timer_divider(1));
    try std.testing.expectEqual(@as(u12, 4), lp_timer_divider(2));
}

test "coexistence modem reset arms the coex hardware timer before the MAC and BB reset" {
    const Recorder = struct {
        log: [4][]const u8 = undefined,
        len: usize = 0,
        set_args: [5]u32 = @splat(0),
        fn push(self: *@This(), entry: []const u8) void {
            self.log[self.len] = entry;
            self.len += 1;
        }
        fn timer_set(self: *@This(), idx: u8, src: u8, pti: u8, latency: u32, period: u32) void {
            self.set_args = .{ idx, src, pti, latency, period };
            self.push("set");
        }
        fn timer_enable(self: *@This(), idx: u8) void {
            std.debug.assert(idx == 4);
            self.push("enable");
        }
        fn timer_disable(self: *@This(), idx: u8) void {
            std.debug.assert(idx == 4);
            self.push("disable");
        }
        fn pulse_reset(self: *@This()) void {
            self.push("reset");
        }
    };
    var start: Recorder = .{};
    reset_modem_sequence(&start, 5, 1);
    try std.testing.expectEqual(@as(usize, 3), start.len);
    for ([_][]const u8{ "set", "enable", "reset" }, start.log[0..3]) |want, got| try std.testing.expectEqualStrings(want, got);
    try std.testing.expectEqual([5]u32{ 4, 2, 15, 0, 5000 }, start.set_args);

    var stop: Recorder = .{};
    reset_modem_sequence(&stop, 5, 0);
    try std.testing.expectEqual(@as(usize, 1), stop.len);
    try std.testing.expectEqualStrings("disable", stop.log[0]);

    var other: Recorder = .{};
    reset_modem_sequence(&other, 4, 1);
    try std.testing.expectEqual(@as(usize, 0), other.len);
}

test "C6 controller interrupt sources" {
    for (0..16) |index| {
        const source: c_int = @intCast(index);
        try std.testing.expectEqual(switch (source) {
            4, 5, 7, 9, 10 => true,
            else => false,
        }, controller.supports_source(Chip.interrupt_sources, source));
    }
}

test "BLE controller admission by phase and context" {
    try Core.test_admission({});
}

test "BLE-only residency rejection preserves the existing radio owner and leaves start retryable" {
    try Core.test_effective_allocator(radio);
}
