//! The controller pins the admitted H2 clocks for its boot lifetime.
const clocks = @import("esp32_h2.zig");

var frequencies: ?clocks.Frequencies = null;

/// Publish the profile validated under the same interrupt mask as the claim.
pub fn pin(admitted: clocks.Frequencies) void {
    frequencies = admitted;
}

/// The published profile. The controller's configuration reports its rates.
pub fn pinned() clocks.Frequencies {
    return frequencies orelse fail_unpinned();
}

/// Called under the clock configuration critical section.
pub fn is_pinned() bool {
    return frequencies != null;
}

/// The controller hook reads these rates after the pin is published.
/// Inline: the controller's random hook calls this from RAM.
pub inline fn apb_frequency() u32 {
    return (frequencies orelse fail_unpinned()).apb_clk_freq;
}

noinline fn fail_unpinned() noreturn {
    @branchHint(.cold);
    @panic("ESP32-H2 BLE clocks are not pinned");
}
