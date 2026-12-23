//! The energy detection's configuration, apart from its registers for the
//! host tests.
const core = @import("portable_core.zig");

/// Every energy detection, CCA and CCA before a TX writes this first.
pub inline fn configure(register: anytype, threshold: i8, mode: core.CcaMode) void {
    register.modify(.{
        .CCA_ED_THRESHOLD = @as(u8, @bitCast(threshold)),
        .CCA_MODE = switch (mode) {
            .energy => 1, // common_ll.h:IEEE802154_CCA_MODE_ED
        },
        // ieee802154_common_ll.h:IEEE802154_ED_SAMPLE_MAX. An average over
        // the detection is not a peak.
        .ED_SAMPLE_MODE = 0,
        .DIS_ED_POWER_SEL = 0,
    });
}
