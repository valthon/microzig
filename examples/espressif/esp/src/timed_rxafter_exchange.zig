//! One exchange of `selftest_ieee802154_timed_rxafter`: the peer's plan, the
//! DUT's calls and what both report. The image runs it on the radio, and
//! `timed_rxafter_exchange_test.zig` on the host, against the peer's own code.
//!
//! `Bench` has the types `Session` and `Radio` (the 802.15.4 radio interface)
//! and these calls:
//! - `now_us`: the radio's clock, without a call to the radio.
//! - `hold_next_launch`: the driver stops the next launch in its ramp.
//! - `anchor_us`: when this plan's frame arrived. Null if it did not.
const protocol = @import("ieee802154_timed_peer");
const launch = @import("timed_launch_verdict.zig");
const verdict = @import("timed_rxafter_verdict.zig");

/// An address that no frame of the bench has.
const nobody = 9;
/// The peer's frames in one exchange.
const anchor_frame = 0;
const carrier_frame = 1;
const response_frame = 2;
const proof_frame = 3;
/// From an exchange's origin to its last frame, which ordinary RX receives.
const proof_us = 3 * launch.step_us;

pub const Case = struct {
    exchange: verdict.Exchange,
    timed: bool,
    receive_after: bool,

    /// Whether RX follows the terminal.
    pub fn listening(self: Case) bool {
        return self.receive_after and self.exchange != .withdrawn;
    }
};

/// The driver stamps its own SFD when the transmitter's latch sets, and a
/// receiver's latch sets this much later (esp-openthread.md table 5, "Command to
/// end of SFD at the antenna", the later chip).
const tx_latch_us = 38;
/// Longer than one poll, which lasts tens of microseconds.
const last_poll_us = 200;
/// A frame's SFD is served this long after its time, also with the first guess
/// of the lead.
const sfd_served_us = 300;

/// From the call to the SFD of an untimed TX, as the last one took.
pub var untimed_lead_us: u32 = 474;

/// Null if the peer is lost before the DUT sent anything.
pub fn attempt(comptime Bench: type, s: *Bench.Session, case: Case) !?verdict.Seen {
    const exchange = case.exchange;
    const origin_step = launch.first_us + launch.step_us;
    var steps = [_]protocol.Step{
        .{ .sequence = anchor_frame, .delay_us = launch.first_us },
        .{ .sequence = response_frame, .delay_us = origin_step + exchange.response_us(case.timed), .ack = true },
        .{ .sequence = proof_frame, .delay_us = origin_step + proof_us },
        .{ .sequence = carrier_frame, .delay_us = origin_step, .len = verdict.longest_len },
    };
    if (!try s.start_attempt(steps[0..if (exchange == .busy) 4 else 3])) return null;
    // With the policy off the receiver is off too, until a receive.
    try s.radio.set_rx_on_when_idle(false);
    try s.listen();
    const anchor_us = try Bench.anchor_us(s, anchor_frame, s.epoch + launch.first_us) orelse return .unanchored;
    try s.listen_on(protocol.second_channel);
    try s.radio.sleep();

    const origin = anchor_us + launch.step_us;
    const due = origin + exchange.sfd_us();
    const called = try send(Bench, s, case, due);
    // A poll masks the interrupts, and the driver would take the SFD's time
    // only after it.
    if (exchange.status().on_air()) spin_until(Bench, due + sfd_served_us);
    // From here to the end of the peer's answer the DUT only polls: every other
    // call could start or stop its receiver.
    const answered = origin + exchange.response_us(case.timed) + 3_000;
    if (exchange == .withdrawn) {
        try poll_until(Bench, s, due + 1_000);
        try s.radio.set_rx_on_when_idle(false);
    }
    try poll_until(Bench, s, answered);
    // The hold is for this launch only, also if none was made.
    if (exchange == .stopped) Bench.hold_next_launch(null);
    const receiving = s.radio.state() == .receive;
    const tx = s.tx orelse return error.NoTxDone;
    const sfd = if (case.timed or !exchange.status().on_air()) due else tx.at_us + tx_latch_us;
    if (sfd != due and sfd > called) untimed_lead_us = @intCast(@min(sfd - called, 1_000));
    const deliveries = s.deliveries(response_frame);
    const response = s.reference(response_frame);

    try s.listen();
    try s.wait_until(origin + proof_us + 2_000);
    try s.fetch_attempt();

    const status: verdict.Status = switch (tx.status) {
        inline .sent, .acked, .no_ack, .channel_access_failure, .missed => |value| @field(verdict.Status, @tagName(value)),
        else => .other,
    };
    // The peer's clock on this one, from the frame that both have.
    const offset = if (s.find(.sent, anchor_frame)) |sent| @as(i64, @intCast(anchor_us)) - sent.at_us else null;
    const acked = s.find(.acked, response_frame);
    const answer = acked orelse s.find(.no_ack, response_frame);
    return .{
        .carried = exchange != .busy or s.find(.sent, carrier_frame) != null,
        .status = status,
        .response_after_us = if (offset != null and answer != null)
            offset.? + answer.?.at_us - @as(i64, @intCast(sfd))
        else
            null,
        .deliveries = @max(deliveries, s.deliveries(response_frame)),
        .ack_sent = response != null and response.?.ack_sent,
        .peer_acked = acked != null,
        .receiving = receiving,
        .proofs = s.reference(proof_frame) != null and s.find(.sent, proof_frame) != null,
    };
}

/// Submit the DUT's frame so that its SFD is at `due`. Returns the time of the
/// call.
fn send(comptime Bench: type, s: *Bench.Session, case: Case, due: u64) !u64 {
    const exchange = case.exchange;
    var buffer: [protocol.max_frame_len]u8 = undefined;
    const destination: u16 = switch (exchange) {
        .acked => protocol.peer,
        .no_ack => nobody,
        else => 0xffff,
    };
    const lead_us: u64 = if (exchange == .late)
        verdict.late_call_us
    else if (case.timed)
        3_000
    else if (exchange == .busy)
        // Its one CCA falls in the end of the carrier.
        600
    else
        untimed_lead_us;
    const request: Bench.Radio.TxRequest = .{
        .bytes = protocol.encode_probe(&buffer, launch.launch_base, destination, exchange.len(), exchange == .acked or exchange == .no_ack),
        .channel = protocol.channel,
        .csma_ca = exchange == .busy,
        .max_csma_backoffs = 0,
        .max_frame_retries = 0,
        .tx_at_us = if (case.timed) due else null,
        .receive_after = case.receive_after,
    };
    // The call has to come at its time, not at the end of a poll.
    try poll_until(Bench, s, due - lead_us - last_poll_us);
    spin_until(Bench, due - lead_us);
    if (exchange == .stopped) Bench.hold_next_launch(20);
    const called = Bench.now_us();
    try s.submit(&request);
    return called;
}

/// Without a call to the radio.
fn spin_until(comptime Bench: type, at_us: u64) void {
    while (Bench.now_us() < at_us) {}
}

fn poll_until(comptime Bench: type, s: *Bench.Session, at_us: u64) !void {
    while (Bench.now_us() < at_us) try s.poll();
}
