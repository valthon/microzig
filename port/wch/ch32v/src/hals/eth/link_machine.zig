const std = @import("std");

pub const Polarity = enum(u2) {
    p = 0,
    n = 1,
    automatic = 2,

    fn other(self: Polarity) Polarity {
        return if (self == .p) .n else .p;
    }
};

pub const Sample = struct {
    link: bool = false,
    complete: bool = false,
    partner_page: u16 = 0,
};

/// 10BASE-T full duplex in the base page (IEEE 802.3 Annex 28B.2). The PHY
/// advertises it after reset, so it is the highest common ability whenever
/// the partner offers it (Annex 28B.3).
const ten_full_duplex: u16 = 1 << 6;

pub const LinkUp = struct {
    full_duplex: bool,
    polarity: ?Polarity = null,
};

pub const Action = union(enum) {
    none,
    swap_pair,
    polarity: Polarity,
    up: LinkUp,
    reset,
    cooldown,
};

pub const Machine = struct {
    state: enum { pair_unknown, pair_check, polarity, settling } = .pair_unknown,
    polarity: Polarity = .automatic,
    remembered: Polarity = .p,
    revision_2x: bool = false,
    parallel_link_at: ?u64 = null,
    began_at: u64 = 0,
    next_step: u64 = 0,
    attempts: u8 = 0,
    misses: u8 = 0,
    partner_seen: bool = false,

    pub fn reset(self: *Machine, now: u64) void {
        self.* = .{
            .remembered = self.remembered,
            .revision_2x = self.revision_2x,
            .began_at = now,
            .next_step = now + 50,
        };
    }

    pub fn negotiate(self: *Machine, now: u64, sample: Sample, pair_jitter: u32) Action {
        // IEEE 802.3 clause 28 and EVT ETH_PHYLink. Use the full ANLPAR
        // value for duplex and the selector for the search steps below.
        // EVT reads the duplex from PHY register 0x10 bit 2, which reads half
        // on some link-ups with a full-duplex partner, so resolve it from the
        // partner's page as clause 28 does.
        if (sample.link) {
            if (!sample.complete) return if (sample.partner_page == 0) .reset else .cooldown;
            if (sample.partner_page == 0) {
                if (self.revision_2x) {
                    return .{ .up = .{ .full_duplex = false, .polarity = self.remembered } };
                }
                return .{ .up = .{ .full_duplex = false } };
            }
            const full_duplex = sample.partner_page & 31 != 1 or sample.partner_page & ten_full_duplex != 0;
            return .{ .up = .{ .full_duplex = full_duplex } };
        }

        const partner = sample.partner_page & 31 != 0;
        const first_page = partner and !self.partner_seen;
        self.partner_seen = partner;
        if (now < self.next_step and !(self.state == .pair_unknown and first_page)) return .none;
        self.next_step = now + 50;

        switch (self.state) {
            .pair_unknown => {
                if (partner) {
                    self.state = .pair_check;
                    self.next_step += pair_jitter % 100;
                    return .swap_pair;
                }
                if (now - self.began_at >= 5000) return .reset;
            },
            .pair_check => {
                if (partner) {
                    self.state = .polarity;
                    return self.set_polarity(.p);
                }
                self.attempts += 1;
                if (self.attempts == 8) return self.automatic(now);
                self.next_step += pair_jitter % 100;
                return .swap_pair;
            },
            .polarity => {
                if (partner) {
                    self.state = .settling;
                    self.attempts = 0;
                    self.misses = 0;
                } else {
                    self.misses += 1;
                    if (self.polarity == .p and self.misses == 5) return self.set_polarity(.n);
                    if (self.polarity == .n and self.misses == 16) return self.automatic(now);
                }
            },
            .settling => {
                if (partner) {
                    self.misses = 0;
                    self.attempts = if (sample.complete) 0 else self.attempts + 1;
                    if (self.attempts == 6) return self.set_polarity(self.polarity.other());
                } else {
                    self.attempts = 0;
                    self.misses += 1;
                    if (self.misses == 16) return self.automatic(now);
                }
            },
        }
        return .none;
    }

    fn automatic(self: *Machine, now: u64) Action {
        self.reset(now);
        return .{ .polarity = .automatic };
    }

    fn set_polarity(self: *Machine, value: Polarity) Action {
        self.polarity = value;
        self.misses = 0;
        self.attempts = 0;
        return .{ .polarity = value };
    }

    /// Commit the link only if the PHY stayed stable from BMSR to MAC start.
    pub fn confirm_link(self: *Machine, now: u64, up: LinkUp, link_changed: bool) bool {
        if (link_changed) return false;
        if (up.polarity) |polarity| {
            self.parallel_link_at = now;
            self.polarity = polarity;
        } else {
            self.parallel_link_at = null;
            self.remembered = .p;
        }
        return true;
    }

    pub fn link_lost(self: *Machine, now: u64) void {
        if (self.parallel_link_at) |start| {
            if (now - start < 100) self.remembered = self.remembered.other();
        }
    }
};

// RM §27.1.8.5.5 and EVT WCHNET_PhyPNProcess. Keep the pair setting
// and select the opposite P/N bit, including after automatic selection.
pub fn flip_live_polarity(mdix: u16) u16 {
    return (mdix & 3) | ((mdix ^ 4) & 4);
}

pub const FilterAction = enum { none, close, flip };

pub fn polarity_check(good_unicast: u32, crc_errors: u32) FilterAction {
    if (good_unicast != 0) return .close;
    return if (crc_errors >= 3) .flip else .none;
}

test "link machine duplex" {
    var machine: Machine = .{};
    for ([_]Sample{
        .{ .link = true, .complete = true },
        .{ .link = true, .complete = true, .partner_page = 1 },
        .{ .link = true, .complete = true, .partner_page = 0x21 },
        .{ .link = true, .complete = true, .partner_page = 0x41 },
        .{ .link = true, .complete = true, .partner_page = 0xd741 },
        .{ .link = true, .complete = true, .partner_page = 2 },
    }, [_]bool{ false, false, false, true, true, true }) |sample, full_duplex| {
        try std.testing.expectEqual(full_duplex, machine.negotiate(50, sample, 0).up.full_duplex);
    }
    try std.testing.expectEqual(.cooldown, machine.negotiate(50, .{ .link = true, .partner_page = 1 }, 0));
    try std.testing.expectEqual(.reset, machine.negotiate(50, .{ .link = true }, 0));
}

test "partner page accelerates pairing and only eight misses return to automatic" {
    var machine: Machine = .{};
    machine.reset(0);
    try std.testing.expectEqual(.none, machine.negotiate(1, .{}, 99));
    try std.testing.expectEqual(.swap_pair, machine.negotiate(5, .{ .partner_page = 1 }, 99));
    try std.testing.expectEqual(.none, machine.negotiate(153, .{}, 0));
    for (0..7) |i| try std.testing.expectEqual(.swap_pair, machine.negotiate(154 + i * 50, .{}, 0));
    try std.testing.expectEqual(Action{ .polarity = .automatic }, machine.negotiate(504, .{}, 0));
    try std.testing.expectEqual(.none, machine.negotiate(5503, .{}, 0));
    try std.testing.expectEqual(.reset, machine.negotiate(5553, .{}, 0));
}

test "polarity search tries P then N, then returns to automatic" {
    var machine: Machine = .{};
    const partner: Sample = .{ .partner_page = 1 };
    _ = machine.negotiate(1, partner, 0);
    try std.testing.expectEqual(Action{ .polarity = .p }, machine.negotiate(51, partner, 0));
    for (0..4) |i| try std.testing.expectEqual(.none, machine.negotiate(101 + i * 50, .{}, 0));
    try std.testing.expectEqual(Action{ .polarity = .n }, machine.negotiate(301, .{}, 0));
    for (0..15) |i| try std.testing.expectEqual(.none, machine.negotiate(351 + i * 50, .{}, 0));
    try std.testing.expectEqual(Action{ .polarity = .automatic }, machine.negotiate(1101, .{}, 0));
}

test "settling flips after six incomplete steps or gives up after sixteen missing pages" {
    var machine: Machine = .{};
    const partner: Sample = .{ .partner_page = 1 };
    _ = machine.negotiate(1, partner, 0);
    _ = machine.negotiate(51, partner, 0);
    try std.testing.expectEqual(.none, machine.negotiate(101, partner, 0));
    for (0..5) |i| try std.testing.expectEqual(.none, machine.negotiate(151 + i * 50, partner, 0));
    const complete: Sample = .{ .partner_page = 1, .complete = true };
    try std.testing.expectEqual(.none, machine.negotiate(401, complete, 0));
    for (0..5) |i| try std.testing.expectEqual(.none, machine.negotiate(451 + i * 50, partner, 0));
    try std.testing.expectEqual(Action{ .polarity = .n }, machine.negotiate(701, partner, 0));
    for (0..15) |i| try std.testing.expectEqual(.none, machine.negotiate(751 + i * 50, .{}, 0));
    try std.testing.expectEqual(Action{ .polarity = .automatic }, machine.negotiate(1501, .{}, 0));
}

test "revision 2 remembers the opposite parallel detection polarity on a short link" {
    var machine: Machine = .{ .revision_2x = true };
    const parallel: Sample = .{ .link = true, .complete = true };
    const first = machine.negotiate(990, parallel, 0);
    try std.testing.expect(first == .up);
    try std.testing.expectEqual(Polarity.p, first.up.polarity);
    try std.testing.expect(machine.confirm_link(1000, first.up, false));
    machine.link_lost(1100);
    const second = machine.negotiate(1990, parallel, 0);
    try std.testing.expect(second == .up);
    try std.testing.expectEqual(Polarity.p, second.up.polarity);
    try std.testing.expect(machine.confirm_link(2000, second.up, false));
    machine.link_lost(2099);
    machine.reset(2100);
    const third = machine.negotiate(2101, parallel, 0);
    try std.testing.expect(third == .up);
    try std.testing.expectEqual(Polarity.n, third.up.polarity);
}

test "a latched PHY change cancels either link-up path before publication" {
    for ([_]Sample{
        .{ .link = true, .complete = true, .partner_page = 0x41 },
        .{ .link = true, .complete = true },
    }) |sample| {
        var machine: Machine = .{ .revision_2x = true, .remembered = .n };
        const old = machine.negotiate(100, sample, 0);
        try std.testing.expect(old == .up);
        try std.testing.expect(!machine.confirm_link(101, old.up, true));
        try std.testing.expectEqual(null, machine.parallel_link_at);
        try std.testing.expectEqual(Polarity.n, machine.remembered);
        const fresh = machine.negotiate(102, .{}, 0);
        try std.testing.expect(fresh != .up);
    }
}

test "one good unicast closes the RX filter and three CRC errors flip polarity" {
    try std.testing.expectEqual(.none, polarity_check(0, 2));
    try std.testing.expectEqual(.flip, polarity_check(0, 3));
    try std.testing.expectEqual(.close, polarity_check(1, 3));
    try std.testing.expectEqual(@as(u16, 5), flip_live_polarity(1));
    try std.testing.expectEqual(@as(u16, 2), flip_live_polarity(6));
    try std.testing.expectEqual(@as(u16, 6), flip_live_polarity(10));
}
