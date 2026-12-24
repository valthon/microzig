//! Sleep detachment requires a quiescent USB transaction. With enabled pads,
//! a busy logger returns UsbSerialJtagActive for either detach policy.
/// USB Serial/JTAG admission and recovery for ESP light and deep sleep.
pub const Policy = enum {
    /// Refuse sleep while the USB pads are enabled.
    refuse,
    /// Detach while asleep and reattach on return with a restored PHY clock.
    detach,
    /// Sample host presence before arming sleep and wait for a fresh bus reset after reattach.
    detach_and_wait_for_host,
};
