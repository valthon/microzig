//! What the Bluetooth controller driver asks of the library and of the chip.
//! See docs/design/efr32-ble.md.
pub const Mask = struct {
    /// Save the previous interrupt mask and restore it on leave.
    enter: *const fn () bool,
    leave: *const fn (bool) void,
};

pub const Calls = struct {
    mask: Mask,
    /// Library initialization and priority restoration, including on error.
    start: *const fn () u32,
    process_events: *const fn (u32) void,
    /// One complete H4 packet, last fragment set.
    hci_receive: *const fn ([]u8) i16,
    transmit_complete: *const fn () void,

    enable_sw0: *const fn () void,
    pend_sw0: *const fn () void,
    /// All radio lines and SW0. Safe to repeat from a latched handler.
    disable_lines: *const fn () void,
    now_us: *const fn () u64,
    /// Called masked. Arrange a wake within the remaining time and return
    /// on any pending interrupt, leaving the mask for the caller to restore.
    wait: *const fn (remaining_us: u64) void,
};
