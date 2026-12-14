//! Flash the matching ReleaseSmall bench image on each ESP board at the
//! application partition (0x10000 on the C6 bench). Log both USB Serial/JTAG consoles.
//! On the C6 pair use USB-JTAG reset for the XIAO and
//! ../scripts/esp32c6_watchdog_boot.py for the Super Mini, then reopen the
//! re-enumerated ports. After reset, send `p`
//! to the peer (short 0x0003) within 15 s and wait for `PEER ready`. Send
//! `t` to the test board (short 0x0001) within its own 15 s role window.
//! Both roles use channel 25 and PAN 0x1234.
//! Power off unused transmitters before starting. To retire a running
//! bench_cca_ed peer, send it `x` and wait for its DONE line.
//! rx_storage_isolation FAIL means unexpected traffic occupied the RX queue.
//!
//! Flash `xiao_nrf52840_sense_selftest_ieee802154_passive.uf2` on the XIAO
//! nRF52840 Sense and reset it.
//! Open its USB CDC log and wait for `PASSIVE READY channel=25 bad_fcs=true`
//! before starting the ESP roles. Leave the capture running through the
//! sweep. It reports raw MAC bytes, ACKs and `fcs_ok` for every frame.
//! Repeat the run if the observer reports an overrun, a radio fault or
//! a lost connection. H2 skips bad-CRC injection. Flash the regular nRF self-test
//! image before running any synchronized observer suite.
//!
//! When prompted, send `m` to the peer for filtered DSNs 0xa0–0xa7 and
//! `n` for promiscuous DSNs 0xb0–0xb7. Send each once. The peer pauses
//! its normal stream during these matrices. In increasing DSN order the
//! probes are local, broadcast PAN/local, wrong short, bad CRC, truncated
//! extended addressing, reserved version, destinationless and broadcast
//! short. Identify probes by the FM payload prefix. The first probe adds
//! C for a CRC-capable transmitter or H for an H2 transmitter. At each matrix
//! OBSERVE use that matrix's capture window, anchored to its own prompt.
//! Send two decimal values, one per line. The first is a probe
//! mask with bit 0 for the lowest DSN and bit 3 set only for an observed
//! bad-FCS probe. The second is the mask of captured ACKs in the same
//! order. The complete probe mask is 255 on C6 and 247 on H2. Expected
//! ACK masks are 3 in filtered RX and 0 in promiscuous RX.
//!
//! At the h/c prompt send `h` to the peer, wait for `PEER paused` and send
//! `c` to the test console. For each subsequent CLOSE prompt send only
//! the printed character to the peer. `s` sends plain data, `a` requests
//! a legacy ACK and `e` requests an enhanced ACK. The peer reports each
//! probe DSN and status. Correlate TRACE by arm and close ID and retain
//! guard_begin, STOP, retired, final, stale_clear and stale_cleared, plus
//! the successor DSN and arm. Own-ACK trials also report drain and
//! Pending or Notify writes. For other producers, hardware_close_service
//! requires a terminal consumed before the final read and a separate canceled
//! trial. Hardware_close_sweep accepts earned terminals from service, the
//! pre-command sample or the verified final snapshot and requires cancellation.
//! The sweep reports the final-snapshot coincidence count.
//! The sweep runs the full fixed grid before choosing adaptive delays. Follow
//! prompts through the sweep verdict. A late stale latch is host-injected coverage. Retain
//! the chained launch, SFD and DONE status samples and all
//! CLOSE_TRACE stage dumps. The final trace verdict includes every stage.
//! A matching ACK on the first successor or its fresh-arm retry passes the
//! successor check. CLOSE_SUCCESSOR_RETRY reports the retry after no_ack.
//!
//! At the final OBSERVE send the decimal count of missing owed ACKs
//! and unexpected ACKs in the air log. Use CLOSE_QUEUE's queued DSNs
//! and DSN 0x40 end marker for the full-queue interval, and the peer's
//! close_probe DSNs for the sweeps after `c`. Match ACKs within each probe's
//! own air interval because the 8-bit DSNs can repeat. In the own-ACK sweeps,
//! expect an ACK for `own_ack=acked` or `own_ack=lost`. For `own_ack=stopped_before_ack`
//! or `own_ack=canceled`, count any matching ACK as unexpected. Match the
//! trial to the peer's DSN and check `rx_dsn` when the test reports it. A packet sent
//! while retuned to channel 26, a request beyond available storage, or
//! a plain `s` probe earns no ACK.
//!
//! Keep both ESP logs and the observer log through the test console's
//! `SELFTEST bench_close DONE` line. Check all verdicts in that run.
const bench = @import("ieee802154_bench.zig");

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.options();
pub const esp_ieee802154_portable = bench.portable_options;

comptime {
    bench.export_startup();
}

pub fn main() void {
    bench.main(.close);
}
