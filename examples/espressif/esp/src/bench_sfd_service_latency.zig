//! Flash the matching ReleaseSmall bench image on each ESP board at the
//! application partition (0x10000 on the C6 bench). Log both USB Serial/JTAG consoles.
//! On the C6 pair use USB-JTAG reset for the XIAO and
//! ../scripts/esp32c6_watchdog_boot.py for the Super Mini, then reopen the
//! re-enumerated ports. After reset, send `p`
//! to the peer (short 0x0003) within 15 s and wait for `PEER ready`. Send
//! `t` to the test board (short 0x0001) within its own 15 s role window.
//! Both roles use channel 25 and PAN 0x1234.
//!
//! Flash `xiao_nrf52840_sense_selftest_ieee802154.uf2` on the XIAO nRF52840
//! Sense. Reset it after `PEER ready` and send `t` within six seconds of
//! the nRF reset. The ESP sends the capture start and finish probes.
//! Save the nRF USB CDC report and use the nonce from `air_observer: PASS`.
//! Send decimal answers to the test console, one value per line.
//!
//! The peer streams ACK requests automatically. After the nonce, respond
//! to each printed direction and DSN in order with its nRF SFD time,
//! then the number of matching on-air ACKs. For RX use the frame from
//! short 3 to short 1; for TX use the frame from short 1 to short 3.
//! Keep the mask-end, latch, competing interrupt and radio service
//! times. The translated air interval bounds the timestamp comparison.
//!
//! Keep both ESP logs and the observer log through the test console's
//! `SELFTEST bench_sfd_service_latency DONE` line. Check all verdicts in that run.
const bench = @import("ieee802154_bench.zig");

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.sfd_options();
pub const esp_ieee802154_portable = bench.portable_options;

comptime {
    bench.export_startup();
}

pub fn main() void {
    bench.main(.sfd_service_latency);
}
