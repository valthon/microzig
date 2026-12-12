//! Measure radio IRQ entry with USB Serial/JTAG log replay active.
//! Flash this co-run image on both ESP boards. Follow the stock SFD bench's
//! role selection and observer setup. Keep the USB host reading during the co-run.
//!
//! Co-run peer requests (RX trials) use DSNs 0x00–0x7f, starting at 0x50
//! and wrapping within that range. Test-board requests (TX trials) use
//! 0x80–0x8f. The clock probes use 0xf0 and 0xf1.
//!
//! Each direction alternates bracketed reference trials and logging trials
//! until it has three overlaps or reaches six pairs, then runs a closing
//! reference. Each logging trial needs a valid reference on both sides.
//!
//! After the nonce, each interrupt-serviced trial prints the stock SFD
//! prompt keys in order:
//! `OBSERVE <suite> dir=<rx|tx> dsn=<decimal> mask_start_us=- mask_end_us=- latch_us=- service_us=<decimal> enter_nrf_sfd_us`.
//! Answer with the nRF SFD time, then answer the separate ACK-count prompt.
//! The trial report includes the measured latch interval for reference trials.
const bench = @import("ieee802154_bench.zig");

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.sfd_usj_options();
pub const esp_ieee802154_portable = bench.portable_options;

pub inline fn esp_ieee802154_usj_overlap() bool {
    return bench.hal.usb_serial_jtag.service_body_active();
}

comptime {
    bench.export_startup();
}

pub fn main() void {
    bench.main(.sfd_service_latency_usj);
}
