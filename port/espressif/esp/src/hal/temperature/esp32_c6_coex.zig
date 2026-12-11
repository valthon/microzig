//! Public TSENS ownership when the C6 PHY can also program the sensor.
const microzig = @import("microzig");
const native = @import("esp32_c6.zig");
const analog = @import("../analog/esp32_c6.zig");
const osi = @import("../radio/osi.zig");
const p = microzig.chip.peripherals;
const adc = p.APB_SARADC;

var public_power = false;
var range_dirty = false;
var settle = false;

pub fn init() analog.Error!void {
    osi.phy_temperature_lock();
    defer osi.phy_temperature_unlock();
    if (public_power) {
        try configure();
        native.settle();
        settle = false;
    } else {
        try native.init();
        public_power = true;
    }
}

pub fn read_celsius() f32 {
    osi.phy_temperature_lock();
    defer osi.phy_temperature_unlock();
    if (range_dirty) configure() catch @panic("C6 temperature range restore failed");
    if (settle) {
        native.settle();
        settle = false;
    }
    return native.read_celsius();
}

/// The pinned PHY calls the weak hook while the PHY mutex is held.
pub fn phy_set_tsens_power(enabled: bool) callconv(.c) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    adc.APB_TSENS_CTRL.modify(.{ .TSENS_PU = @intFromBool(public_power or enabled) });
}

pub fn restore_after_phy() void {
    if (!public_power) return;
    configure() catch {
        range_dirty = true;
        return;
    };
}

fn configure() analog.Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try native.configure_locked(false);
    range_dirty = false;
    settle = true;
}
