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
//! The peer responds to automatic probes. After the nonce, enter the
//! peer request FCS-end and matching ACK preamble for each prompted DSN
//! in order. Use the `src=3` MAC command or data frame. Legacy Pending
//! uses 0xc0–0xc9 and enhanced Notify uses 0xd0–0xd9. Use nRF times and
//! enter the matching good-FCS ACK preamble even if it was late.
//! Enter zero for missing or ambiguous evidence.
//! For each legacy ACK also enter Frame Pending (FCF bit 4) as 0 or 1.
//! Enter 2 if the bit cannot be attributed to the matching good-FCS ACK.
//! FCS end = SFD + (MAC bytes + 3) × 32 µs.
//! ACK preamble = SFD − 160 µs. Save the SETUP_SAMPLE and deadline traces,
//! then answer the peer RX prompts for DSNs 0x41 and 0x45 with the request
//! SFD, matching ACK SFD and ACK MAC length from the synchronized capture.
//!
//! At the TURNAROUND prompt, load the passive nRF observer and wait for
//! `PASSIVE READY`. Send `b` to the peer, wait for `PEER boundary mode ready`
//! and send `c` to the test console within two minutes of the prompt.
//! The test board varies its MAC wait while the peer auto-ACKs. At each
//! `ack_cutoff_sample` prompt, use the passive capture to enter the SFD of
//! the good-FCS 11-byte request from short 1 to short 3 with the printed DSN,
//! the SFD of its good-FCS ACK of the same DSN and frame version, and the
//! ACK's MAC length (3 for legacy, 125 for enhanced). Enter zero for missing
//! or ambiguous records. Keep the passive frames and both ESP traces.
//!
//! Keep both ESP logs and the observer log through the test console's
//! `SELFTEST bench_turnaround DONE` line. Check all verdicts in that run.
const bench = @import("ieee802154_bench.zig");

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.options();
pub const esp_ieee802154_portable = bench.portable_options;

comptime {
    bench.export_startup();
}

pub fn main() void {
    bench.main(.turnaround);
}
