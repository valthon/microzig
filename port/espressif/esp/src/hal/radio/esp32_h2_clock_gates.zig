//! Common clock gates shared by the H2 radio implementations.
const microzig = @import("microzig");
const ClockUsers = @import("shared_clocks.zig").Users;

/// ESP-IDF v6.1.1 esp_hw_support/modem/port/esp32h2/modem_clock_impl.c,
/// hal/esp32h2/modem_clock_hal.c and esp_hal_regi2c/esp32h2/include/hal/regi2c_ctrl_ll.h.
pub inline fn apply(users: ClockUsers, phy_active: bool) void {
    const p = microzig.chip.peripherals;
    const fe: u1 = @intFromBool(phy_active);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    @import("../analog/esp32_c6.zig").apply_h2_phy_clocks(phy_active);
    p.MODEM_SYSCON.CLK_CONF1.modify(.{
        .CLK_BT_APB_EN = users.bt(),
        .CLK_BT_EN = users.bt(),
        .CLK_FE_SDM_EN = fe,
        .CLK_FE_ADC_EN = fe,
        .CLK_FE_16M_EN = fe,
    });
    p.MODEM_LPCON.CLK_CONF.modify(.{
        .CLK_COEX_EN = users.coex(),
        .CLK_FE_MEM_EN = fe,
    });
    p.MODEM_SYSCON.CLK_CONF.modify(.{
        .CLK_ETM_EN = users.etm(),
        // modem_clock_bt_apb_configure pairs the security engine APB
        // gate with the BT APB gate on H2.
        .CLK_MODEM_SEC_APB_EN = users.bt(),
    });
}
