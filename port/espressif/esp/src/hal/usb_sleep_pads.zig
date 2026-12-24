//! Prepare the USB pad write while the peripheral is still attached.

pub fn prepare(conf0: anytype) @TypeOf(conf0) {
    var detached = conf0;
    // C3 TRM v1.4 Table 5.12-1 and §30.6 register 30.2.
    detached.USB_PAD_ENABLE = 0;
    detached.PAD_PULL_OVERRIDE = 1;
    detached.DP_PULLUP = 0;
    detached.DM_PULLUP = 0;
    detached.DP_PULLDOWN = 1;
    detached.DM_PULLDOWN = 0;
    return detached;
}
