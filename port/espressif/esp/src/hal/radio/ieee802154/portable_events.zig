//! C6 producer routes. Timer routes are added independently by the executor.
const std = @import("std");

pub const Bits = packed struct(u16) {
    rx_sfd: bool = false,
    rx_end: bool = false,
    tx_sfd: bool = false,
    tx_end: bool = false,
    our_ack: bool = false,
    peer_ack: bool = false,
    rx_abort: bool = false,
    tx_abort: bool = false,
    ed_end: bool = false,
    deadline: bool = false,
    watchdog: bool = false,
    wake: bool = false,
    reserved: u4 = 0,
};

// common_ll.h:ieee802154_ll_event_t. EVENT_STATUS is write-one-to-clear.
pub const Events = packed struct(u13) {
    tx_end: bool = false,
    rx_end: bool = false,
    own_ack: bool = false,
    peer_ack: bool = false,
    rx_abort: bool = false,
    tx_abort: bool = false,
    ed_end: bool = false,
    reserved: bool = false,
    deadline: bool = false,
    watchdog: bool = false,
    clock_match: bool = false,
    tx_sfd: bool = false,
    rx_sfd: bool = false,

    pub fn has_rx_settlement(self: Events) bool {
        // An abort alone can recur on a listening arm without a frame.
        // Ownership and DMA completion are checked separately.
        return self.rx_sfd or self.rx_end or self.own_ack;
    }

    pub fn encode(bits: Bits) Events {
        return .{
            .tx_end = bits.tx_end,
            .rx_end = bits.rx_end,
            .own_ack = bits.our_ack,
            .peer_ack = bits.peer_ack,
            .rx_abort = bits.rx_abort,
            .tx_abort = bits.tx_abort,
            .ed_end = bits.ed_end,
            .deadline = bits.deadline,
            .watchdog = bits.watchdog,
            .tx_sfd = bits.tx_sfd,
            .rx_sfd = bits.rx_sfd,
        };
    }

    pub fn decode(events: Events) Bits {
        return .{
            .tx_end = events.tx_end,
            .rx_end = events.rx_end,
            .our_ack = events.own_ack,
            .peer_ack = events.peer_ack,
            .rx_abort = events.rx_abort,
            .tx_abort = events.tx_abort,
            .ed_end = events.ed_end,
            .deadline = events.deadline,
            .watchdog = events.watchdog,
            .tx_sfd = events.tx_sfd,
            .rx_sfd = events.rx_sfd,
        };
    }
};

/// RX_ABORT_INTR_CTRL enables abort reason n at bit n - 1. A routed RX abort
/// enables every reason, including coexistence break 7: the C6 RX path stays
/// deaf after a break until software restarts it.
pub inline fn rx_abort_reasons(routed: bool) u31 {
    return if (routed) 0x7fff_ffff else 0;
}

/// An injected ACK latch must stay observable in raw snapshots without
/// asserting the level IRQ or being replayed as a new ACK.
pub inline fn mask_retained_ack(raw: u13, retained: bool) u13 {
    return if (retained) raw & ~@as(u13, @bitCast(Events{ .own_ack = true })) else raw;
}

/// Follow IDF's ieee802154_isr event-to-reason order. The next hardware
/// state can update the reason register while the clock snapshot is taken.
pub inline fn sample_latches(registers: anytype, clock: anytype, comptime fence: anytype) struct {
    raw: u13,
    rx: @TypeOf(registers.RX_STATUS.read()),
    tx: @TypeOf(registers.TX_STATUS.read()),
    now: u64,
} {
    const raw = registers.EVENT_STATUS.read().EVENT_STATUS;
    fence();
    const rx_status = registers.RX_STATUS.read();
    const tx_status = registers.TX_STATUS.read();
    return .{ .raw = raw, .rx = rx_status, .tx = tx_status, .now = clock.clock() };
}

test "an RX filter rejection retains its reason across a later clock sample" {
    const Rx = struct {
        reason: u5,
        fn read(self: *const @This()) struct { RX_ABORT_STATUS: u5 } {
            return .{ .RX_ABORT_STATUS = self.reason };
        }
    };
    const Mac = struct {
        RX_STATUS: Rx = .{ .reason = 5 },
        EVENT_STATUS: struct {
            fn read(_: @This()) struct { EVENT_STATUS: u13 } {
                return .{ .EVENT_STATUS = @bitCast(Events{ .rx_abort = true }) };
            }
        } = .{},
        TX_STATUS: struct {
            fn read(_: @This()) void {}
        } = .{},
        fn clock(self: *@This()) u64 {
            self.RX_STATUS.reason = 0;
            return 123;
        }
        fn fence() void {}
    };
    var mac: Mac = .{};
    const sample = sample_latches(&mac, &mac, Mac.fence);
    const observed: Events = @bitCast(sample.raw);
    try std.testing.expect(observed.rx_abort);
    try std.testing.expectEqual(@as(u5, 5), sample.rx.RX_ABORT_STATUS);
    try std.testing.expectEqual(@as(u5, 0), mac.RX_STATUS.reason);
}

test "retained ACK cannot hold the level interrupt or replay its completion" {
    const raw: u13 = @bitCast(Events{ .own_ack = true, .rx_sfd = true });
    const visible: Events = @bitCast(mask_retained_ack(raw, true));
    try std.testing.expect(!visible.own_ack and visible.rx_sfd);
    try std.testing.expectEqual(raw, mask_retained_ack(raw, false));
}

pub const rx: Bits = .{ .rx_sfd = true, .rx_end = true, .tx_sfd = true, .our_ack = true, .rx_abort = true };
pub const peer: Bits = .{ .rx_sfd = true, .peer_ack = true, .rx_abort = true, .tx_abort = true };
pub const measure: Bits = .{ .ed_end = true, .rx_abort = true };

pub fn sender(with_ack: bool) Bits {
    return .{
        .tx_sfd = true,
        .tx_end = true,
        .rx_abort = true,
        .tx_abort = true,
        .rx_sfd = with_ack,
        .peer_ack = with_ack,
    };
}

test "C6 EVENT_EN matches the phase table and admits autonomous terminals" {
    const cases = .{
        .{ Bits{}, 0 }, // D, I, or starved R/B
        .{ rx, 0x1816 }, // R/B and A, including post-ACK RX evidence
        .{ sender(false), 0x831 }, // C/T without peer wait
        .{ sender(true), 0x1839 }, // C/T, including autonomous peer wait
        .{ peer, 0x1038 }, // W after TX_DONE is observed
        .{ measure, 0x50 }, // M, ED or standalone CCA
    };
    inline for (cases) |case| {
        const raw: u13 = @bitCast(Events.encode(case[0]));
        try std.testing.expectEqual(@as(u13, case[1]), raw);
    }
}

test "cutoff settlement distinguishes a bare reject from a completed rejected frame" {
    try std.testing.expect(!(Events{}).has_rx_settlement());
    try std.testing.expect(!(Events{ .rx_abort = true }).has_rx_settlement());
    try std.testing.expect((Events{ .rx_abort = true, .rx_end = true }).has_rx_settlement());
}
