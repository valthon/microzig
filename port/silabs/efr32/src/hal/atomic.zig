//! Masked section at the fixed BASEPRI level of the Silicon Labs SDK's atomic
//! sections (common/inc/sl_core.h). It holds off every RAIL handler, whatever
//! priority the image gives them, because hal.radio refuses a level above it.
const mz = @import("microzig");
const Priority = mz.cpu.interrupt.Priority;

pub const level = 3;
const priority_bits = mz.chip.properties.interrupt_priority_bits.?;
const threshold: u32 = level << (8 - priority_bits);

/// The highest priority that the section masks.
pub const priority: Priority = @fromBackingInt(level);

pub const Section = struct {
    previous: u32,

    pub fn leave(self: Section) void {
        exit(self.previous);
    }
};

pub fn mask_interrupts() Section {
    return .{ .previous = enter() };
}

pub fn enter() callconv(.c) u32 {
    return asm volatile ("mrs %[previous], basepri\nmsr basepri_max, %[threshold]"
        : [previous] "=&r" (-> u32),
        : [threshold] "r" (threshold),
        : .{ .memory = true });
}

pub fn exit(previous: u32) callconv(.c) void {
    asm volatile ("msr basepri, %[previous]\nisb"
        :
        : [previous] "r" (previous),
        : .{ .memory = true });
}
