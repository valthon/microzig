//! Flash the matching ReleaseSmall bench image on each ESP board at the
//! application partition (0x10000 on the C6 bench). Log both USB Serial/JTAG consoles.
//! On the C6 pair use USB-JTAG reset for the XIAO and
//! ../scripts/esp32c6_watchdog_boot.py for the Super Mini, then reopen the
//! re-enumerated ports. After reset, send `p`
//! to the peer (short 0x0003) within 15 s and wait for `PEER ready`. Send
//! `t` to the test board (short 0x0001) within its own 15 s role window.
//! Both roles use channel 25 and PAN 0x1234.
//!
//! Before sending `t`, start a passive capture on channel 25. For the
//! Zephyr sniffer send `wpan chan 25`, `wpan promisc on` and `wpan rx on`.
//! The capture only needs the MAC bytes and DSN.
//!
//! When a COMPARE or WATCHDOG prompt prints a peer command, send that
//! single character to the peer once. `s` sends plain data and `a`
//! requests a legacy ACK. The other trials run automatically. At the
//! final `air_tx_probe` OBSERVE send the decimal count of DSN 0x43 frames
//! from short 1 to short 3 with payload WD. Keep the raw and elapsed
//! watchdog, reset, verified readback and quarantine verdicts.
//!
//! Keep both ESP logs and the observer log through the test console's
//! `SELFTEST bench_watchdog DONE` line. Check all verdicts in that run.
const bench = @import("ieee802154_bench.zig");

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.options();
pub const esp_ieee802154_portable = bench.portable_options;

comptime {
    bench.export_startup();
}

pub fn main() void {
    bench.main(.watchdog);
}
