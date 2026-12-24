//! Stacks that run the portable 802.15.4 driver, in bytes. `enhanced` is the
//! image's `ieee802154_enhanced`, with which the driver's frames are much
//! larger. Inlining and safety checks change the frames too, so each size
//! belongs to an optimize mode of the HAL. The build reads this file:
//! `tools/check_stack_depth.zig` checks the sizes against linked images.
const std = @import("std");
const Mode = std.lang.OptimizeMode;

/// The coexistence admission task (`ieee802154_pause.zig`), which runs the
/// driver's Sleep and resume. It has no size for Debug: no image with Wi-Fi
/// and this driver fits the ESP32-C6 there, and the task is a compile error.
pub fn admission_task(enhanced: bool, mode: Mode) usize {
    if (!enhanced) return 4608;
    return switch (mode) {
        .small => 7168,
        .safe, .fast => 7680,
        .debug => unreachable,
    };
}

/// The least `cpu.interrupt_stack.size` for the driver's interrupt handler.
pub fn interrupt(enhanced: bool, mode: Mode) usize {
    if (mode == .debug) return if (enhanced) 20480 else 11264;
    return if (enhanced) 6144 else 4096;
}
