//! Ownership of the ECC accelerator. The H2 clock code reads it too, so this
//! file imports neither the driver nor the clocks.
const microzig = @import("microzig");

var owned: bool = false;

pub fn acquire() error{Busy}!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (owned) return error.Busy;
    owned = true;
}

pub fn release() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    owned = false;
}

/// Holds only while the caller's critical section does.
pub fn is_owned() bool {
    return owned;
}
