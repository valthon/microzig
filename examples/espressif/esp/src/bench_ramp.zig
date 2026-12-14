//! Flash the matching ReleaseSmall bench image on each ESP board at the
//! application partition (0x10000 on the C6 bench). Log both USB Serial/JTAG consoles.
//! On the C6 pair use USB-JTAG reset for the XIAO and
//! ../scripts/esp32c6_watchdog_boot.py for the Super Mini, then reopen the
//! re-enumerated ports. After reset, send `p`
//! to the peer (short 0x0003) within 15 s and wait for `PEER ready`. Send
//! `t` to the test board (short 0x0001) within its own 15 s role window.
//! Both roles use channel 25 and PAN 0x1234.
//! For the quiet control leave the peer off and send `q` to the test board.
//!
//! Flash `xiao_nrf52840_sense_selftest_ieee802154.uf2` on the XIAO nRF52840
//! Sense. Reset it after `PEER ready` and send the test command within six seconds of
//! the nRF reset. The ESP sends the capture start and finish probes.
//! Save the nRF USB CDC report and use the nonce from `air_observer: PASS`.
//! Send decimal answers to the test console, one value per line.
//!
//! The peer sends its data and legacy-ACK pairs automatically. After the
//! nonce, enter the nRF SFD of test TX DSN 0x42, then the nRF SFD of the
//! peer DSN printed for the initial arm, if that arm delivered a frame.
//! The quiet control ends
//! after the TX check. For each printed predecessor and successor DSN, enter
//! the predecessor FCS-end time and the successor preamble time. Use the first data frame as the
//! predecessor in a plain-data pair and its matching ACK as the predecessor
//! in an own-ACK pair. Preamble = SFD − 160 µs. FCS end = SFD + (MAC bytes
//! + 3) × 32 µs. Submit the times from the nRF clock or enter 0 for a missing
//! timestamp. Answer every candidate prompt. Keep the ED STOP and per-arm RX
//! command, SFD and terminal traces. The verdict uses the shortest qualifying
//! air spacing for each pair type.
//!
//! Keep both ESP logs and the observer log through the test console's
//! `SELFTEST bench_ramp DONE` line. Check all verdicts in that run.
const bench = @import("ieee802154_bench.zig");

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.options();
pub const esp_ieee802154_portable = bench.portable_options;

comptime {
    bench.export_startup();
}

pub fn main() void {
    bench.main(.ramp);
}
