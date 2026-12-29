//! Silicon-specific dependencies of the portable ESP MAC executor.
const microzig = @import("microzig");
const frames = @import("../ieee802154_frame.zig");
const h2 = @import("../esp32_h2.zig");
const h2_phy = h2.blobs;
const c6_clocks = @import("../../analog/esp32_c6.zig");
const c6_phy = @import("../osi.zig");
const rf_binding = @import("portable_rf_binding.zig");
const coex = @import("../coex.zig");

pub const is_h2 = @import("../../compatibility.zig").chip == .esp32_h2;
pub const pair = @import("../ieee802154_admission.zig").selected;
/// The H2 image whose 802.15.4 driver owns the modem alone.
pub const exclusive_h2 = is_h2 and !pair;
pub const registers = if (is_h2) microzig.chip.peripherals.IEEE802154_MAC else microzig.chip.peripherals.IEEE802154;
pub const Opcode = @TypeOf(registers.COMMAND.read().OPCODE);
pub const has_crc_injection = !is_h2; // No TEST_CONTROL definition in the H2 IDF MAC header.

/// The MAC's private event-task matrix, which routes a TIMER0 overflow to a
/// MAC task. ESP-IDF v6.1.1 soc/esp32{c6,h2}/register/soc/ieee802154_reg.h
/// (`ETM_REG_BASE`, `ETM_CHEN{SET,CLR}_AD0_REG`, `ETM_CH0_{EVT,TASK}_ID_REG`,
/// event and task numbers) and esp_ieee802154_util.c:ieee802154_etm_set_event_task.
/// Neither SVD describes this block (their SOC_ETM is the system ETM at
/// 0x60013000). Only the timed launch uses it, so it is addressed here rather
/// than added to the chip patches, which every image's generated chip file reads.
pub const Etm = struct {
    const base: usize = if (is_h2) 0x600A4000 else 0x600A8800;
    pub const event_timer0_overflow = 59;
    pub const task_ed_trig_tx = 64;
    pub const task_tx_start = 68;

    inline fn register(comptime offset: usize) *volatile microzig.mmio.Mmio(u32) {
        return @ptrFromInt(base + offset);
    }

    /// Route channel 0 from `event` to `task` and enable it.
    pub inline fn route(event: u32, task: u32) void {
        register(0x8).write(1);
        register(0x18).write(event);
        register(0x1c).write(task);
        register(0x4).write(1);
    }

    /// Disable channel 0.
    pub inline fn clear() void {
        register(0x8).write(1);
    }
};

/// TIMER0's running count. ESP-IDF v6.1.1 soc/esp32{c6,h2}/register/soc/ieee802154_struct.h
/// places `timer0_value` in the word after `timer0_threshold`. The H2 chip patch does not
/// describe it, and only the timed-launch bench reads it, so it is addressed from here.
pub inline fn timer0_count() u32 {
    const count: *volatile u32 = @ptrFromInt(@intFromPtr(&registers.TIME0_THRESHOLD) + 4);
    return count.*;
}

pub const sensitivity_dbm: i8 = @import("portable_rx_metrics.zig").sensitivity(is_h2);

pub const NativeRf = rf_binding.Binding(exclusive_h2, H2_Hardware, SharedRf);

extern fn bt_bb_v2_init_cmplx(print_version: c_int) void;
extern fn bt_bb_get_rssi_comp() u32;
extern fn phy_wakeup_init() void;
extern fn phy_close_rf() void;
extern fn phy_xpd_tsens() void;

// ESP-IDF v6.1.1 esp_hw_support/modem/port/esp32h2/modem_clock_impl.c,
// IEEE802154_CLOCK_DEPS and PHY_CLOCK_DEPS, for the image without a BLE controller.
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

/// The C6 PHY, or the PHY that a C6 or H2 pair image counts references to.
const SharedRf = struct {
    pub fn start(_: *SharedRf, _: rf_binding.NoHardware) error{HardwareFault}!i8 {
        c6_clocks.ieee802154_clocks_set_enabled(true);
        if (pair) {
            c6_phy.phy_modem_enable(.ieee802154);
            coex.btbb_enable(0);
        } else {
            c6_phy.phy_enable();
            bt_bb_v2_init_cmplx(0);
        }
        if (!pair) c6_clocks.ieee802154_mac_reset();
        return if (is_h2) baseband_rssi_compensation() else 0;
    }

    pub fn stop(_: *const SharedRf, _: rf_binding.NoHardware) void {
        if (pair) {
            c6_phy.phy_modem_disable(.ieee802154);
            coex.btbb_disable();
        } else c6_phy.phy_disable();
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

    /// Clear receiver state left by a USB Serial/JTAG reset during reception. It
    /// would spoil the DC offsets that `calibrate` measures; the reason is in
    /// docs/design/esp-ieee802154.md, "PHY tracking and teardown".
    pub fn reset_modem(_: H2_Hardware) void {
        // ESP-IDF v6.1.1 hal/esp32h2/include/hal/modem_syscon_ll.h:modem_syscon_ll_reset_all.
        // The lease owns the modem: this image has no BLE controller.
        const reset = &microzig.chip.peripherals.MODEM_SYSCON.MODEM_RST_CONF;
        reset.write_raw(0xffff_ffff);
        reset.write_raw(0);
    }

    // ESP-IDF v6.1.1 esp_phy/src/phy_init_esp32hxx.c:esp_phy_enable.
    // The MAC lease holds the BT BB/APB gates required during calibration.
    pub fn calibrate(_: H2_Hardware) error{HardwareFault}!void {
        if (comptime rng.sar_option_enabled()) rng.hold_rf(.h2_ieee802154);
        errdefer if (comptime rng.sar_option_enabled()) rng.release_rf(.h2_ieee802154);
        if (h2_phy.register_chipv7_phy(null, null, .full) != 0)
            return error.HardwareFault;
    }

    pub fn print_version(_: H2_Hardware) void {
        h2_phy.phy_version_print();
    }

    pub fn wake(_: H2_Hardware) void {
        if (comptime rng.sar_option_enabled()) rng.hold_rf(.h2_ieee802154);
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
        return baseband_rssi_compensation();
    }

    pub fn close_rf(_: H2_Hardware) void {
        // esp_phy/src/phy_init_esp32hxx.c:esp_phy_disable for the linked v5.5.1 PHY.
        phy_close_rf();
        phy_xpd_tsens();
        if (comptime rng.sar_option_enabled()) rng.release_rf(.h2_ieee802154);
    }
};

fn baseband_rssi_compensation() i8 {
    return @bitCast(@as(u8, @truncate(bt_bb_get_rssi_comp())));
}

const rng = @import("../../rng.zig");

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

/// CSMA-CA backoff seed. Called by the foreground `transmit` with interrupts
/// enabled, as `rng.random_u32` requires on H2. On H2 the RNG data register
/// moves with the LP_PERI revision (ESP-IDF v6.1.1
/// soc/esp32h2/register/soc/lpperi_reg.h, LPPERI_RNG_DATA_REG); the SVD's
/// `RNG.DATA` is LPPERI_CLK_EN_REG, so read through the HAL sampler.
pub fn entropy() u32 {
    return microzig.hal.rng.random_u32();
}
