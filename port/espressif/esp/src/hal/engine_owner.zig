//! A claim on a hardware engine that calculates with interrupts enabled.
const microzig = @import("microzig");

/// All accesses are volatile, so the compiler keeps them between the instructions that mask and unmask
/// interrupts.
pub const Owner = struct {
    owned: bool = false,

    pub fn acquire(self: *volatile Owner) error{Busy}!void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (self.owned) return error.Busy;
        self.owned = true;
    }

    pub fn release(self: *volatile Owner) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.owned = false;
    }

    /// Holds only while the caller's critical section does.
    pub fn is_owned(self: *const volatile Owner) bool {
        return self.owned;
    }
};
