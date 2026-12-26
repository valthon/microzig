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
//! Sense. Reset it after `PEER CCA quiet` and send `t` within six seconds of
//! the nRF reset. The ESP sends the capture start and finish probes.
//! Save the nRF USB CDC report and use the nonce from `air_observer: PASS`.
//! Send decimal answers to the test console, one value per line.
//!
//! Keep channel 26 quiet and other transmitters off. The peer starts in
//! receive-only mode. After the first start reference, the test requests a
//! short train of 125-byte MAC bursts on channel 25, with a 12-ms pause
//! after each send. The peer goes quiet before the finish reference.
//! For the first capture, send the nonce, then the number of records
//! with `fcs_ok=false`, then the count of good-FCS `src=3 mac_bytes=125`
//! records and each of their `sfd_us` values in ascending order. These are
//! timestamps from the radio. Serial arrival timestamps cannot be used.
//! For the two `ed_peak` prompts, enter 0 for each burst with the stock
//! fixture. If an independent calibrated measurement at the C6 antenna
//! is available for the named SFD, enter its unsigned dBm magnitude
//! (for example, 15 for −15 dBm). The phase marker RSSI is diagnostic.
//!
//! At the CCA pause prompt save the first report, send `h` to the peer,
//! and wait for `PEER CCA quiet`. Reset the nRF and send `c` to the test
//! console within six seconds. The test starts a 1.2-second peer burst
//! train after the start reference and waits for it to end before the
//! finish reference. Send `x` to retire the peer before other suites share
//! the channel. Enter the second report's nonce, then the count of good-FCS
//! `src=3 mac_bytes=125` records and their `sfd_us` values in ascending order.
//! The observer's filter keeps the opening peer frames. If it misses the
//! chained request, include the later peer frames it retains as well.
//! Answer each chained DSN prompt in order. From the second capture count
//! good-FCS `cca_trial=true` records with that DSN (0x60–0x77).
//! Enter the count, then its nRF `sfd_us` if the count is 1. Use 0 for a
//! DSN with no matching record. At each CRC prompt enter the count of
//! bad-FCS `cca_trial=true` records for that DSN, then the count of corrupt
//! records that could be the trial but whose identity cannot be established.
//! If a corrupt record cannot be excluded from any trial, count it as
//! ambiguous for each possible trial. Clear chains correlate the MAC SFD latch
//! with mapped air SFD. Busy chains require a local MAC abort and no air match.
//! Retain both `AIR_REFERENCE` pairs, all `ED_WINDOW`, `cca_occupied_sample`
//! and `CCA_TRIAL` lines, and the per-arm TRACE.
//! The traces report the ED_PROC edges of a CCA and of the scan in the gap,
//! chained process activity, programmed symbols, slot-to-command time, and the
//! TX SFD or abort latch. The 40 ms scans take many short detections: their
//! `ED_WINDOW` runs from the first one's start to the last one's end.
//!
//! Keep both ESP logs and the observer log through the test console's
//! `SELFTEST bench_cca_ed DONE` line. Check all verdicts in that run.
const bench = @import("ieee802154_bench.zig");

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.options();
pub const esp_ieee802154_portable = bench.portable_options;

comptime {
    bench.export_startup();
}

pub fn main() void {
    bench.main(.cca_ed);
}
