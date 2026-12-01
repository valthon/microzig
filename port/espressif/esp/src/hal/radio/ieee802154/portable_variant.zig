//! Silicon-specific dependencies of the portable ESP MAC executor.
const microzig = @import("microzig");
const frames = @import("../ieee802154_frame.zig");
const h2 = @import("../esp32_h2.zig");
const h2_phy = h2.blobs;
const c6_clocks = @import("../../analog/esp32_c6.zig");
const c6_phy = @import("../osi.zig");
const rf_binding = @import("portable_rf_binding.zig");

pub const is_h2 = @import("../../compatibility.zig").chip == .esp32_h2;
pub const registers = if (is_h2) microzig.chip.peripherals.IEEE802154_MAC else microzig.chip.peripherals.IEEE802154;
pub const Opcode = @TypeOf(registers.COMMAND.read().OPCODE);
pub const has_crc_injection = !is_h2; // No TEST_CONTROL definition in the H2 IDF MAC header.
pub const sensitivity_dbm: i8 = if (is_h2) -102 else -104; // H2 datasheet §6.2.2 and C6 §6.3.2.

pub const NativeRf = rf_binding.Binding(is_h2, H2_Hardware, C6_Rf);

extern fn bt_bb_v2_init_cmplx(print_version: c_int) void;
extern fn bt_bb_get_rssi_comp() u32;
extern fn phy_wakeup_init() void;
extern fn phy_close_rf() void;
extern fn phy_xpd_tsens() void;

// ESP-IDF v6.1.1 esp_hw_support/modem/port/esp32h2/modem_clock_impl.c,
// IEEE802154_CLOCK_DEPS and PHY_CLOCK_DEPS. Both leases are exclusive here.
fn h2_clocks(enabled: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    var users: h2.ClockUsers = .{};
    users.update(.ieee802154, enabled);
    h2.apply_shared_clocks(users, enabled);
    const gate: u1 = @intFromBool(enabled);
    microzig.chip.peripherals.MODEM_SYSCON.CLK_CONF.modify(.{
        .CLK_ZB_APB_EN = gate,
        .CLK_ZB_MAC_EN = gate,
    });
}

const C6_Rf = struct {
    pub fn start(_: *C6_Rf, _: rf_binding.NoHardware) error{HardwareFault}!i8 {
        c6_clocks.ieee802154_clocks_set_enabled(true);
        c6_phy.phy_enable();
        bt_bb_v2_init_cmplx(0);
        c6_clocks.ieee802154_mac_reset();
        return 0;
    }

    pub fn stop(_: *const C6_Rf, _: rf_binding.NoHardware) void {
        c6_phy.phy_disable();
        c6_clocks.ieee802154_clocks_set_enabled(false);
    }
};

const H2_Hardware = struct {
    pub fn peripherals(_: H2_Hardware) @TypeOf(microzig.chip.peripherals) {
        return microzig.chip.peripherals;
    }

    pub fn set_clocks(_: H2_Hardware, enabled: bool) void {
        h2_clocks(enabled);
    }

    // ESP-IDF v6.1.1 esp_phy/src/phy_init_esp32hxx.c:esp_phy_enable.
    // The MAC lease holds the BT BB/APB gates required during calibration.
    pub fn calibrate(_: H2_Hardware) error{HardwareFault}!void {
        if (h2_phy.register_chipv7_phy(null, null, .full) != 0)
            return error.HardwareFault;
    }

    pub fn print_version(_: H2_Hardware) void {
        h2_phy.phy_version_print();
    }

    pub fn wake(_: H2_Hardware) void {
        phy_wakeup_init();
    }

    pub fn init_baseband(_: H2_Hardware) void {
        bt_bb_v2_init_cmplx(0);
    }

    pub fn reset_mac(_: H2_Hardware) void {
        // modem_clock_module_mac_reset(PERIPH_IEEE802154_MODULE).
        const reset = &microzig.chip.peripherals.MODEM_SYSCON.MODEM_RST_CONF;
        reset.modify(.{ .RST_ZBMAC = 1 });
        reset.modify(.{ .RST_ZBMAC = 0 });
    }

    pub fn rssi_compensation(_: H2_Hardware) i8 {
        return @bitCast(@as(u8, @truncate(bt_bb_get_rssi_comp())));
    }

    pub fn close_rf(_: H2_Hardware) void {
        // esp_phy/src/phy_init_esp32hxx.c:esp_phy_disable for the linked v5.5.1 PHY.
        phy_close_rf();
        phy_xpd_tsens();
    }
};

const h2_min_power = -24;
const max_power = 20;
const highest_index = 15;
const power_step_db = 3;

// v6.1.1 esp_ieee802154_pib.c:ieee802154_txpower_convert and H2 libbtbb.a
// bt_bb_get_tx_pwr_table agree with the pinned v5.5.1 esp32h2 ieee802154_ll.h:
// floor to a 3 dB step from -24 dBm (index 0), with index 15 capped at 20 dBm.
pub inline fn power_index(dbm: i8) u5 {
    if (!is_h2) return frames.power_index(dbm);
    if (dbm >= max_power) return highest_index;
    return @intCast(@divTrunc(@max(dbm, h2_min_power) - h2_min_power, power_step_db));
}

pub fn effective_power(dbm: i8) i8 {
    const index: i8 = @intCast(power_index(dbm));
    if (index == highest_index) return max_power;
    return if (is_h2) h2_min_power + index * power_step_db else (index - 3) * 3 - 15;
}

pub fn entropy() u32 {
    if (!is_h2) return microzig.hal.rng.random_u32();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // ESP-IDF v6.1.1 soc/esp32h2/register/soc/lp_clkrst_reg.h:
    // enable the RC_FAST and RNG outputs. RF is already active.
    const p = microzig.chip.peripherals;
    p.LP_CLKRST.LP_CLK_PO_EN.modify(.{ .FOSC_OEN = 1, .RNG_OEN = 1 });
    microzig.hal.time.sleep_us(2); // Match the C6 RNG read interval and clock quantization.
    return p.RNG.DATA;
}
