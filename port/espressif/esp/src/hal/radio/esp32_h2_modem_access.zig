//! The H2 modem bus master's access to SRAM in an image whose radios share the
//! common radio reference. The first reference opens it and the last restores it.
const microzig = @import("microzig");
const shared = @import("shared-registers");
const p = microzig.chip.peripherals;

var previous_mode: ?u2 = null;

/// Open the modem's register clock and put its bus master in TEE mode. On
/// failure the caller retires the common reference, which calls `close`.
pub fn open() error{ModemAccessDenied}!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    p.PCR.MODEM_CONF.modify(.{ .MODEM_CLK_EN = 1 });
    previous_mode = p.TEE.M4_MODE_CTRL.read().M4_MODE;
    try @import("ble/esp32_h2_clocks.zig").allow_modem_sram_access(&p.TEE.M4_MODE_CTRL);
}

pub fn close() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const mode = previous_mode orelse return;
    shared.modify(&p.TEE.M4_MODE_CTRL, .{ .M4_MODE = mode });
    previous_mode = null;
}
