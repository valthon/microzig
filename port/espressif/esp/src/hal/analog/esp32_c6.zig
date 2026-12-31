//! C6/H2 SAR analog register access. C6 TRM v1.2 §§39.2–39.3 covers the
//! sensors; the internal I2C protocol is specified by ESP-IDF v5.4
//! esp_rom/patches/esp_rom_hp_regi2c_esp32c6.c (Apache-2.0), not the TRM.
//! Accesses share the PHY's interrupt mask, so they are safe beside a running radio;
//! do not change a register that the PHY owns. Do not use concurrently with LP firmware.
const shared = @import("shared-registers");
const microzig = @import("microzig");
const peripherals = microzig.chip.peripherals;
const is_h2 = @import("../compatibility.zig").chip == .esp32_h2;
const master = peripherals.I2C_ANA_MST;
const companion = @import("../lp_companion_config.zig");

inline fn guard_lp_clocks() void {
    if (comptime companion.enabled) @import("../lp_companion_hp.zig").require_hp_owned_lp_access();
}

pub const Error = error{ Timeout, VerificationFailed };

pub fn enable() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    guard_lp_clocks();
    if (is_h2) {
        // ESP-IDF v6.1.1 soc/esp32h2/register/soc/pcr_reg.h,
        // esp_hal_regi2c/esp32h2/include/hal/regi2c_ctrl_ll.h and
        // hal/esp32h2/modem_clock_hal.c (ADC common front end).
        peripherals.PCR.MODEM_CONF.modify(.{ .MODEM_CLK_EN = 1 });
        analog_clock_owned = true;
        apply_h2_phy_clocks(false);
        peripherals.PMU.RF_PWC.modify(.{ .XPD_PERIF_I2C = 1 });
        return;
    }
    // system.init resets MODEM_APB and leaves it on. Make sure of access before
    // touching MODEM_LPCON, MODEM_SYSCON or the HP analog master.
    // C6 TRM v1.2 §8.5, register 8.61 (PCR_MODEM_APB_CONF).
    shared.modify(&peripherals.PCR.MODEM_APB_CONF, .{ .MODEM_APB_CLK_EN = 1, .MODEM_RST_EN = 0 });
    // IDF modem_clock.c initial_gating_mode opens these domains as well as
    // FE. Use the actual PMU code for RAM boot; this HAL does not sleep.
    const state = peripherals.PMU.CLK_STATE0.read().ICG_MODEM_CODE_STATE;
    const state_mask = @as(u4, 1) << state;
    const syscon = peripherals.MODEM_SYSCON;
    shared.modify(&syscon.CLK_CONF_POWER_ST, .{
        .CLK_MODEM_APB_ST_MAP = syscon.CLK_CONF_POWER_ST.read().CLK_MODEM_APB_ST_MAP | state_mask,
    });
    const lpcon = peripherals.MODEM_LPCON;
    const maps = lpcon.CLK_CONF_POWER_ST.read();
    shared.modify(&lpcon.CLK_CONF_POWER_ST, .{
        .CLK_LP_APB_ST_MAP = maps.CLK_LP_APB_ST_MAP | state_mask,
        .CLK_I2C_MST_ST_MAP = maps.CLK_I2C_MST_ST_MAP | state_mask,
    });
    // Analog helpers have no disable operation: retain their root-clock ownership
    // for the rest of this boot, independently of PHY references.
    analog_clock_owned = true;
    shared.modify(&peripherals.MODEM_LPCON.CLK_CONF, .{ .CLK_I2C_MST_EN = 1 });
    // C6 TRM v1.2 §12.4.2.3 covers PMU analog power control, but not
    // this internal bus sequence. Local ESP-IDF
    // components/hal/esp32c6/include/hal/regi2c_ctrl_ll.h,
    // regi2c_ctrl_ll_i2c_sar_periph_enable: reset, power up, release reset.
    // RF_PWC.PERIF_I2C_RSTB defaults to zero; bootloader setup is not enough.
    peripherals.PMU.RF_PWC.modify(.{ .PERIF_I2C_RSTB = 0 });
    peripherals.PMU.RF_PWC.modify(.{ .XPD_PERIF_I2C = 1 });
    peripherals.PMU.RF_PWC.modify(.{ .PERIF_I2C_RSTB = 1 });
}

/// Open the H2 modem's register clock for a caller that holds no modem
/// reference. True if the caller must release it.
pub fn borrow_h2_modem_clock() bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (peripherals.PCR.MODEM_CONF.read().MODEM_CLK_EN != 0) return false;
    peripherals.PCR.MODEM_CONF.modify(.{ .MODEM_CLK_EN = 1 });
    return true;
}

pub fn return_h2_modem_clock() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // `enable` took the clock for the rest of the boot in the meantime.
    if (analog_clock_owned) return;
    peripherals.PCR.MODEM_CONF.modify(.{ .MODEM_CLK_EN = 0 });
}

/// Caller holds the interrupt guard used for modem gate updates.
pub fn apply_h2_phy_clocks(phy_active: bool) void {
    if (comptime companion.enabled) @compileError("H2 PHY clocks are unavailable in C6 LP companion builds");
    const enabled: u1 = @intFromBool(phy_active or analog_clock_owned);
    shared.modify(&peripherals.MODEM_SYSCON.CLK_CONF1, .{ .CLK_FE_APB_EN = enabled, .CLK_FE_32M_EN = enabled });
    shared.modify(&peripherals.MODEM_LPCON.CLK_CONF, .{ .CLK_I2C_MST_EN = enabled });
}

pub fn write_mask(reg: u8, comptime msb: u3, comptime lsb: u3, value: u8) Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    guard_lp_clocks();
    // Select SAR for readback while masking other analog slaves, as in IDF.
    // Restore the mask so unrelated analog clients keep their configuration.
    if (is_h2) try wait_h2_idle();
    const saved = master.ANA_CONF1.read();
    defer master.ANA_CONF1.write(saved);
    // H2 uses the same SAR read mask and master-select polarity.
    // ESP-IDF v6.1.1 esp_hal_regi2c/esp32h2/regi2c_impl.c.
    shared.modify(&master.ANA_CONF1, .{ .READ_MASK = 0xfffdff });
    if (master.ANA_CONF2.read().SAR_MST_SEL != 0) {
        try update("I2C0_CTRL", reg, msb, lsb, value);
    } else {
        try update("I2C1_CTRL", reg, msb, lsb, value);
    }
}

/// One SAR analog register.
pub fn read(reg: u8) error{ Timeout, LpResourceOwned }!u8 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (comptime companion.enabled)
        if (!@import("../lp_companion_hp.zig").hp_owns_lp_access()) return error.LpResourceOwned;
    if (is_h2) try wait_h2_idle();
    // Same routing as `write_mask`.
    const saved = master.ANA_CONF1.read();
    defer master.ANA_CONF1.write(saved);
    shared.modify(&master.ANA_CONF1, .{ .READ_MASK = 0xfffdff });
    errdefer if (is_h2) drain_h2();
    return if (master.ANA_CONF2.read().SAR_MST_SEL != 0)
        read_register("I2C0_CTRL", reg)
    else
        read_register("I2C1_CTRL", reg);
}

fn read_register(comptime name: []const u8, reg: u8) error{Timeout}!u8 {
    const ctrl = &@field(master, name);
    try wait_idle(name);
    ctrl.write(.{ .SLAVE_ID = 0x69, .REGISTER = reg, .DATA = 0, .WRITE = 0, .BUSY = 0 });
    try wait_idle(name);
    return ctrl.read().DATA;
}

fn update(comptime name: []const u8, reg: u8, comptime msb: u3, comptime lsb: u3, value: u8) Error!void {
    const old = read_register(name, reg) catch |err| {
        if (is_h2) drain_h2();
        return err;
    };
    const mask: u8 = @intCast(((@as(u16, 1) << (@as(u4, msb) - lsb + 1)) - 1) << lsb);
    const data = (old & ~mask) | ((value << lsb) & mask);
    write_verified(name, reg, data, mask) catch |err| {
        if (is_h2) {
            // The write may have completed even if a poll timed out.
            // Drain with the SAR mask still selected, then restore and
            // verify the previous byte before releasing bus ownership.
            drain_h2();
            write_verified(name, reg, old, mask) catch {
                drain_h2();
                if ((read_register(name, reg) catch restart()) & mask != old & mask) restart();
            };
        }
        return err;
    };
}

fn write_verified(comptime name: []const u8, reg: u8, data: u8, mask: u8) Error!void {
    const ctrl = &@field(master, name);
    ctrl.write(.{ .SLAVE_ID = 0x69, .REGISTER = reg, .DATA = data, .WRITE = 1, .BUSY = 0 });
    try wait_idle(name);
    // BUSY=0 also occurs for an inaccessible master. Check the write.
    if ((try read_register(name, reg)) & mask != data & mask)
        return error.VerificationFailed;
}

fn wait_h2_idle() error{Timeout}!void {
    try wait_idle("I2C0_CTRL");
    try wait_idle("I2C1_CTRL");
}

fn drain_h2() void {
    // ESP-IDF v6.1.1 i2c_ana_mst_reg.h: a master reset would also lose
    // the other analog clients' routing, timing and arbitration state.
    wait_h2_idle() catch restart();
}

fn restart() noreturn {
    @import("../rom.zig").functions.esp_rom_software_reset_system();
}

fn wait_idle(comptime name: []const u8) error{Timeout}!void {
    // A bounded register poll also works before systimer initialization.
    var remaining: u32 = 100_000;
    while (@field(master, name).read().BUSY != 0) {
        remaining -= 1;
        if (remaining == 0) return error.Timeout;
    }
}

// Radio clock maps: C6 TRM v1.2 §8.2.4.4 and §12.4.2.5 (PMU clocks).
// Sequence follows ESP-IDF modem_clock.c and totorototo's radio clocks.
const PMU = peripherals.PMU;
const MODEM_SYSCON = peripherals.MODEM_SYSCON;
const MODEM_LPCON = peripherals.MODEM_LPCON;
const LP_AON = peripherals.LP_AON;

const icg_modem_code_active = 2;
const icg_nogating_modem: u4 = 1 << 1;
const icg_nogating_active: u4 = 1 << 2;
const icg_nogating_active_modem: u4 = icg_nogating_active | icg_nogating_modem;

/// Powers the Wi-Fi domain and sets up modem clock gating and the Wi-Fi low-power clock.
/// Call once before any radio driver starts.
pub fn radio_init() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    guard_lp_clocks();
    // C6 TRM v1.2 §8.5, PCR_MODEM_APB_CONF: system.init reset this domain.
    shared.modify(&peripherals.PCR.MODEM_APB_CONF, .{ .MODEM_APB_CLK_EN = 1, .MODEM_RST_EN = 0 });
    // Let the PMU state machine control the Wi-Fi power domain (no forced power down / isolation).
    PMU.POWER_PD_HPWIFI_CNTL.modify(.{
        .FORCE_HP_WIFI_RESET = 0,
        .FORCE_HP_WIFI_ISO = 0,
        .FORCE_HP_WIFI_PU = 0,
        .FORCE_HP_WIFI_NO_RESET = 0,
        .FORCE_HP_WIFI_NO_ISO = 0,
        .FORCE_HP_WIFI_PD = 0,
    });

    // ESP-IDF v6.0.2 modem_clock.c initial_gating_mode:
    // modem_clock_domain_power_state_icg_map_init: bit 0/1/2 of each map = SLEEP/MODEM/ACTIVE
    // states in which the clock domain is not gated.
    shared.modify(&MODEM_SYSCON.CLK_CONF_POWER_ST, .{
        .CLK_MODEM_APB_ST_MAP = icg_nogating_active_modem,
        .CLK_MODEM_PERI_ST_MAP = icg_nogating_active,
        .CLK_WIFI_ST_MAP = icg_nogating_active_modem,
        .CLK_BT_ST_MAP = icg_nogating_active,
        .CLK_FE_ST_MAP = icg_nogating_active_modem,
        .CLK_ZB_ST_MAP = icg_nogating_active,
    });
    shared.modify(&MODEM_LPCON.CLK_CONF_POWER_ST, .{
        .CLK_LP_APB_ST_MAP = icg_nogating_active_modem,
        .CLK_I2C_MST_ST_MAP = icg_nogating_active_modem,
        .CLK_COEX_ST_MAP = icg_nogating_active_modem,
        .CLK_WIFIPWR_ST_MAP = icg_nogating_active_modem,
    });

    // Wi-Fi low-power clock follows the system slow clock: RC_SLOW, no divider.
    shared.modify(&MODEM_LPCON.WIFI_LP_CLK_CONF, .{
        .CLK_WIFIPWR_LP_SEL_OSC_SLOW = 1,
        .CLK_WIFIPWR_LP_SEL_OSC_FAST = 0,
        .CLK_WIFIPWR_LP_SEL_XTAL = 0,
        .CLK_WIFIPWR_LP_SEL_XTAL32K = 0,
        .CLK_WIFIPWR_LP_DIV_NUM = 0,
    });
    shared.modify(&MODEM_LPCON.CLK_CONF, .{ .CLK_WIFIPWR_EN = 1 });

    // modem_clk_domain_active_state_icg_map_preinit
    PMU.HP_ACTIVE_ICG_MODEM.modify(.{ .HP_ACTIVE_DIG_ICG_MODEM_CODE = icg_modem_code_active });
    PMU.HP_MODEM_ICG_MODEM.modify(.{ .HP_MODEM_DIG_ICG_MODEM_CODE = 1 });
    PMU.HP_SLEEP_ICG_MODEM.modify(.{ .HP_SLEEP_DIG_ICG_MODEM_CODE = 0 });
    PMU.IMM_MODEM_ICG.write(.{ .UPDATE_DIG_ICG_MODEM_EN = 1 });
    PMU.IMM_SLEEP_SYSCLK.write(.{ .UPDATE_DIG_ICG_SWITCH = 1 });
}

// ESP-IDF v6.0.2 modem_clock.c WIFI_CLOCK_DEPS and PHY_CALIBRATION_WIFI_CLOCK_DEPS.
// APB/BB/44M always have the same users here, so share a reference count.
// All state and clock RMWs below are protected by short critical sections.
var wifi_inited = false;
var wifi_clock_refs: u32 = 0;
var bb_clock_refs: u32 = 0;
var phy_clock_refs: u32 = 0;
var analog_clock_owned = false;
var radio_calibrating = false;
var slowclk_period: u32 = 0;
var ieee802154_clocks_owned = false;
const coex_enabled = microzig.options.hal.radio.radios.coexistence();
const ClockUsers = @import("../radio/shared_clocks.zig").Users;
var clock_users: ClockUsers = .{};

// Caller holds the same critical section as the private gate updates.
pub fn shared_clocks_set_enabled(comptime owner: ClockUsers.Owner, enabled: bool) void {
    const cs = if (companion.enabled) microzig.interrupt.enter_critical_section() else {};
    defer if (companion.enabled) cs.leave();
    guard_lp_clocks();
    clock_users.update(owner, enabled);
    shared.modify(&MODEM_SYSCON.CLK_CONF1, .{ .CLK_BT_APB_EN = shared_bt_gate(), .CLK_BT_EN = shared_bt_gate() });
    shared.modify(&MODEM_LPCON.CLK_CONF, .{ .CLK_COEX_EN = if (pair_selected) pair_clocks.arbiter_gate(clock_users) else clock_users.coex() });
    shared.modify(&MODEM_SYSCON.CLK_CONF, .{ .CLK_ETM_EN = clock_users.etm() });
    // IDF v6.1.1 hal/esp32h2/modem_clock_hal.c modem_clock_bt_apb_configure
    // gates the security engine's APB clock with the BT APB clock.
    if (is_h2) shared.modify(&MODEM_SYSCON.CLK_CONF, .{ .CLK_MODEM_SEC_APB_EN = shared_bt_gate() });
}

/// ESP-IDF v5.5.1 modem_clock.c IEEE802154_CLOCK_DEPS: MAC/APB, shared
/// BT BB, ETM and coexistence. radio_init already maps ZB to ACTIVE only.
/// BLE and 802.15.4 share BT BB and ETM in coexistence mode.
pub fn ieee802154_clocks_set_enabled(enabled: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    guard_lp_clocks();
    if (coex_enabled) {
        shared_clocks_set_enabled(.ieee802154, enabled);
        const en = if (pair_selected) pair_clocks.zb_gate(clock_users) else @intFromBool(clock_users.ieee802154 != 0);
        shared.modify(&MODEM_SYSCON.CLK_CONF, .{ .CLK_ZB_APB_EN = en, .CLK_ZB_MAC_EN = en });
        return;
    }
    ieee802154_clocks_owned = enabled;
    const en = @intFromBool(enabled);
    shared.modify(&MODEM_SYSCON.CLK_CONF, .{ .CLK_ZB_APB_EN = en, .CLK_ZB_MAC_EN = en, .CLK_ETM_EN = en });
    shared.modify(&MODEM_SYSCON.CLK_CONF1, .{ .CLK_BT_APB_EN = en, .CLK_BT_EN = en });
    shared.modify(&MODEM_LPCON.CLK_CONF, .{ .CLK_COEX_EN = en });
}

/// IDF modem_clock_module_mac_reset(PERIPH_IEEE802154_MODULE).
pub fn ieee802154_mac_reset() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    shared.modify(&MODEM_SYSCON.MODEM_RST_CONF, .{ .RST_ZBMAC = 1 });
    shared.modify(&MODEM_SYSCON.MODEM_RST_CONF, .{ .RST_ZBMAC = 0 });
}

/// Conservative sleep guard: even a stopped but initialized Wi-Fi stack owns
/// modem state, as does an initialized IEEE 802.15.4 radio. Call with HP interrupts masked through the sleep transaction;
/// LP firmware must not manipulate radio/analog hardware concurrently.
pub fn sleep_blocked() bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (coex_enabled and (if (pair_selected) pair_clocks.arbiter_gate(clock_users) else clock_users.coex()) != 0) return true;
    return radio_calibrating or wifi_inited or ieee802154_clocks_owned or wifi_clock_refs != 0 or bb_clock_refs != 0 or phy_clock_refs != 0;
}

pub fn set_radio_calibrating(calibrating: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    radio_calibrating = calibrating;
}

pub fn wifi_set_inited(inited: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    wifi_inited = inited;
}

/// Wi-Fi MAC/APB/BB/44M stay enabled after Wi-Fi init, including stop and
/// mode changes. Coexistence follows its references, as in IDF modem_clock.c.
pub fn wifi_clocks_set_enabled(enabled: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    guard_lp_clocks();
    if (coex_enabled) shared_clocks_set_enabled(.wifi, enabled);
    if (enabled) {
        wifi_clock_refs += 1;
        if (wifi_clock_refs == 1) {
            shared.modify(&MODEM_SYSCON.CLK_CONF1, .{ .CLK_WIFIMAC_EN = 1 });
            if (!coex_enabled) shared.modify(&MODEM_LPCON.CLK_CONF, .{ .CLK_COEX_EN = 1 });
        }
    } else {
        if (wifi_clock_refs == 0) return;
        wifi_clock_refs -= 1;
        if (wifi_clock_refs == 0) {
            if (!wifi_inited) shared.modify(&MODEM_SYSCON.CLK_CONF1, .{ .CLK_WIFIMAC_EN = 0 });
            if (!coex_enabled) shared.modify(&MODEM_LPCON.CLK_CONF, .{ .CLK_COEX_EN = 0 });
        }
    }
    bb_clocks_set_enabled(enabled);
}

/// Temporary APB/BB/44M ownership during PHY calibration/wakeup, shared
/// with Wi-Fi. Caller holds the PHY lock; register changes are IRQ-safe.
pub fn calibration_clocks_set_enabled(enabled: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    guard_lp_clocks();
    if (coex_enabled and !enabled and clock_users.calibration == 0) return;
    // The H2 has no Wi-Fi baseband clocks.
    if (!is_h2) bb_clocks_set_enabled(enabled);
    if (coex_enabled) return shared_clocks_set_enabled(.calibration, enabled);
    // IDF PHY_CALIBRATION_BT_I154_CLOCK_DEPS also opens the shared BT BB.
    // Retain the shared BB when an 802.15.4 owner survives calibration.
    const en = @intFromBool(enabled or ieee802154_clocks_owned);
    shared.modify(&MODEM_SYSCON.CLK_CONF1, .{ .CLK_BT_APB_EN = en, .CLK_BT_EN = en });
}

fn bb_clocks_set_enabled(enabled: bool) void {
    if (enabled) {
        bb_clock_refs += 1;
        if (bb_clock_refs != 1) return;
    } else {
        if (bb_clock_refs == 0) return;
        bb_clock_refs -= 1;
        if (bb_clock_refs != 0 or wifi_inited) return;
    }
    const en = @intFromBool(enabled);
    // IDF modem_syscon_ll_clk_wifibb_configure mask 0x1ff plus WIFI_APB.
    shared.modify(&MODEM_SYSCON.CLK_CONF1, .{
        .CLK_WIFI_APB_EN = en,
        .CLK_WIFIBB_160X1_EN = en,
        .CLK_WIFIBB_80X1_EN = en,
        .CLK_WIFIBB_40X1_EN = en,
        .CLK_WIFIBB_80X_EN = en,
        .CLK_WIFIBB_40X_EN = en,
        .CLK_WIFIBB_80M_EN = en,
        .CLK_WIFIBB_44M_EN = en,
        .CLK_WIFIBB_40M_EN = en,
        .CLK_WIFIBB_22M_EN = en,
    });
}

/// IDF v6.0.2 modem_clock_hal_enable_modem_{common,private}_fe_clock
/// enables FE clocks but never disables them. The analog master root has
/// independent ownership; do not remove the SAR helpers' clock on PHY stop.
pub fn phy_clocks_set_enabled(enabled: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    guard_lp_clocks();
    if (enabled) {
        phy_clock_refs += 1;
        if (phy_clock_refs != 1) return;
        if (is_h2) return set_h2_front_end_clocks(true);
        shared.modify(&MODEM_SYSCON.CLK_CONF1, .{
            .CLK_FE_APB_EN = 1,
            .CLK_FE_CAL_160M_EN = 1,
            .CLK_FE_160M_EN = 1,
            .CLK_FE_80M_EN = 1,
        });
        shared.modify(&MODEM_LPCON.I2C_MST_CLK_CONF, .{ .CLK_I2C_MST_SEL_160M = 1 });
        shared.modify(&MODEM_LPCON.CLK_CONF, .{ .CLK_I2C_MST_EN = 1 });
    } else {
        if (phy_clock_refs == 0) return;
        phy_clock_refs -= 1;
        if (is_h2) {
            if (phy_clock_refs == 0) set_h2_front_end_clocks(false);
            return;
        }
        if (phy_clock_refs == 0 and !analog_clock_owned)
            shared.modify(&MODEM_LPCON.CLK_CONF, .{ .CLK_I2C_MST_EN = 0 });
    }
}

/// PHY front-end clocks of ESP-IDF v6.1.1 esp_hw_support/modem/port/esp32h2/modem_clock_impl.c.
/// Caller holds the interrupt guard used for modem gate updates.
fn set_h2_front_end_clocks(enabled: bool) void {
    apply_h2_phy_clocks(enabled);
    const fe = @intFromBool(enabled);
    shared.modify(&MODEM_SYSCON.CLK_CONF1, .{ .CLK_FE_SDM_EN = fe, .CLK_FE_ADC_EN = fe, .CLK_FE_16M_EN = fe });
    shared.modify(&MODEM_LPCON.CLK_CONF, .{ .CLK_FE_MEM_EN = fe });
}

/// Measure the RC_SLOW source selected by radio_init against XTAL, once
/// per radio initialization. Never consume an IDF application's retained STORE1.
/// C6 TRM v1.2 §14.3.6 and registers 14.18–14.20 (RTC calibration), §8.3.2.
/// Algorithm/timeout threshold: IDF v6.0.2 esp_hw_support/port/esp32c6/rtc_time.c.
pub fn calibrate_slow_clock() error{SlowClockCalibrationTimeout}!void {
    const cs = if (companion.enabled) microzig.interrupt.enter_critical_section() else {};
    defer if (companion.enabled) cs.leave();
    guard_lp_clocks();
    const timg = peripherals.TIMG0;
    const time = @import("../time.zig");
    const clocks = @import("../clocks.zig");
    // Also stops the MWDT0 flash-boot protection that leaving reset re-arms.
    @import("../timer.zig").Group.timg0.enable_clock();
    const deadline = microzig.drivers.time.Deadline.init_relative(time.get_time_since_boot(), .from_ms(100));
    if (timg.RTCCALICFG.read().RTC_CALI_START_CYCLING != 0) {
        timg.RTCCALICFG2.modify(.{ .RTC_CALI_TIMEOUT_THRES = 1 });
        while (timg.RTCCALICFG.read().RTC_CALI_RDY == 0 and timg.RTCCALICFG2.read().RTC_CALI_TIMEOUT == 0) {
            if (deadline.is_reached_by(time.get_time_since_boot())) return error.SlowClockCalibrationTimeout;
        }
    }
    const cycles = 1024;
    timg.RTCCALICFG.modify(.{
        .RTC_CALI_START_CYCLING = 0,
        .RTC_CALI_START = 0,
        .RTC_CALI_CLK_SEL = 0, // RC_SLOW, which also drives WIFI_LP_CLK.
        .RTC_CALI_MAX = cycles,
    });
    timg.RTCCALICFG2.modify(.{ .RTC_CALI_TIMEOUT_THRES = cycles << 10 });
    timg.RTCCALICFG.modify(.{ .RTC_CALI_START = 1 });
    defer timg.RTCCALICFG.modify(.{ .RTC_CALI_START = 0 });
    while (timg.RTCCALICFG.read().RTC_CALI_RDY == 0) {
        if (timg.RTCCALICFG2.read().RTC_CALI_TIMEOUT != 0 or
            deadline.is_reached_by(time.get_time_since_boot())) return error.SlowClockCalibrationTimeout;
    }
    const xtal_cycles: u64 = timg.RTCCALICFG1.read().RTC_CALI_VALUE;
    if (xtal_cycles == 0) return error.SlowClockCalibrationTimeout;
    const divider: u64 = (clocks.xtal_clk_freq / 1_000_000) * cycles;
    slowclk_period = @intCast(((xtal_cycles << 19) + divider / 2 - 1) / divider);
    LP_AON.STORE1.modify(.{ .LP_AON_STORE1 = slowclk_period });
}

/// RTC slow clock period in microseconds with 12 fractional bits.
pub fn slowclk_cal() u32 {
    return slowclk_period >> (19 - 12);
}

pub const FallibleWriteError = Error || error{DrainTimeout};

/// SAR entropy owns recovery across the sequence of writes. Report an
/// undrained transfer or failed restoration so it can still clean up.
pub fn write_mask_fallible(reg: u8, comptime msb: u3, comptime lsb: u3, value: u8) FallibleWriteError!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    guard_lp_clocks();
    if (is_h2) wait_h2_idle() catch return error.DrainTimeout;
    const saved = master.ANA_CONF1.read();
    defer master.ANA_CONF1.write(saved);
    shared.modify(&master.ANA_CONF1, .{ .READ_MASK = 0xfffdff });
    if (master.ANA_CONF2.read().SAR_MST_SEL != 0) {
        try update_fallible("I2C0_CTRL", reg, msb, lsb, value);
    } else {
        try update_fallible("I2C1_CTRL", reg, msb, lsb, value);
    }
}

fn drain_sar_transfer(comptime name: []const u8) error{DrainTimeout}!void {
    const idle = if (is_h2) wait_h2_idle() else wait_idle(name);
    idle catch return error.DrainTimeout;
}

fn update_fallible(comptime name: []const u8, reg: u8, comptime msb: u3, comptime lsb: u3, value: u8) FallibleWriteError!void {
    const old = read_register(name, reg) catch |err| {
        try drain_sar_transfer(name);
        return err;
    };
    const mask: u8 = @intCast(((@as(u16, 1) << (@as(u4, msb) - lsb + 1)) - 1) << lsb);
    const data = (old & ~mask) | ((value << lsb) & mask);
    write_verified(name, reg, data, mask) catch |err| {
        try drain_sar_transfer(name);
        if (is_h2) {
            write_verified(name, reg, old, mask) catch {
                try drain_sar_transfer(name);
                const restored = read_register(name, reg) catch {
                    try drain_sar_transfer(name);
                    return error.VerificationFailed;
                };
                if (restored & mask != old & mask) return error.VerificationFailed;
            };
        }
        return err;
    };
}

const pair_selected = @hasDecl(microzig, "hal") and @hasDecl(microzig.hal, "ieee802154_coex_layout") and
    microzig.hal.ieee802154_coex_layout and microzig.options.hal.radio.radios.ieee802154_coexistence();
const pair_clocks = @import("../radio/ieee802154_coex_clocks.zig");

pub fn arbiter_clock(enabled: bool) bool {
    return pair_clocks.set_arbiter(&clock_users, enabled);
}

pub fn temporary_zb_clock(enabled: bool) linksection(".iram1.esp154") ?pair_clocks.ZbGateProof {
    return pair_clocks.set_temporary_zb(&clock_users, enabled);
}

pub fn temporary_reset_clocks(enabled: bool) bool {
    return pair_clocks.set_temporary_reset(&clock_users, enabled);
}

inline fn shared_bt_gate() u1 {
    return if (pair_selected) pair_clocks.bt_gate(clock_users) else clock_users.bt();
}
