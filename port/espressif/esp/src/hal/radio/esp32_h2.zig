const compatibility = @import("../compatibility.zig");
const microzig = @import("microzig");
const selection = @import("radios.zig");

pub const blobs = @import("esp32_h2_blobs.zig");
pub const PhyState = @import("phy_modems.zig").State;
pub const ClockUsers = @import("shared_clocks.zig").Users;

pub const Options = struct {
    radios: selection.Radios = .{ .wifi = false },
};

pub const wifi = unsupported("wifi");
pub const espnow = unsupported("espnow");
pub const bluetooth = unsupported("bluetooth");
pub const ieee802154 = unsupported("ieee802154");

pub const Radios = unsupported("Radios");
pub const coex_enabled = unsupported("coex_enabled");
pub const InitError = unsupported("InitError");
pub const SharedHeap = unsupported("SharedHeap");
pub const AttachError = unsupported("AttachError");
pub const attach_shared_heap = unsupported("attach_shared_heap");
pub const init = unsupported("init");
pub const deinit = unsupported("deinit");
pub const coex_semaphore_stats = unsupported("coex_semaphore_stats");
pub const read_mac = unsupported("read_mac");
pub const interrupt_handler = unsupported("interrupt_handler");

fn unsupported(comptime name: []const u8) type {
    compatibility.require_not_esp32_h2("hal.radio." ++ name);
    return void;
}

/// Apply H2's common PHY, baseband and coexistence gates. The caller owns
/// the reference counts and serializes their updates with these writes.
/// Gates specific to one MAC belong to the respective radio driver.
///
/// ESP-IDF v6.1.1 esp_hw_support/modem/port/esp32h2/modem_clock_impl.c,
/// hal/esp32h2/modem_clock_hal.c and esp_hal_regi2c/esp32h2/include/hal/regi2c_ctrl_ll.h.
pub fn apply_shared_clocks(users: ClockUsers, phy_active: bool) void {
    const p = microzig.chip.peripherals;
    const fe: u1 = @intFromBool(phy_active);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    p.MODEM_SYSCON.CLK_CONF1.modify(.{
        .CLK_BT_APB_EN = users.bt(),
        .CLK_BT_EN = users.bt(),
        .CLK_FE_APB_EN = fe,
        .CLK_FE_32M_EN = fe,
        .CLK_FE_SDM_EN = fe,
        .CLK_FE_ADC_EN = fe,
        .CLK_FE_16M_EN = fe,
    });
    p.MODEM_LPCON.CLK_CONF.modify(.{
        .CLK_COEX_EN = users.coex(),
        .CLK_FE_MEM_EN = fe,
        .CLK_I2C_MST_EN = fe,
    });
    p.MODEM_SYSCON.CLK_CONF.modify(.{
        .CLK_ETM_EN = users.etm(),
        // modem_clock_bt_apb_configure pairs the security engine APB
        // gate with the BT APB gate on H2.
        .CLK_MODEM_SEC_APB_EN = users.bt(),
    });
}
