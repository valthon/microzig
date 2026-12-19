//! Foreground Clause 22 PHY state machine for 10/100 Ethernet.
//! Register fields follow IEEE 802.3 clauses 22 and 28.

pub const Speed = enum { mbps_10, mbps_100 };
pub const Mode = struct {
    speed: Speed,
    full_duplex: bool = false,
    pause: bool = false,
};

pub const State = enum { resetting, advertising, negotiating, resolving, confirming, unresolved, up, failed };

const bmcr = 0;
const bmsr = 1;
const phy_id1 = 2;
const phy_id2 = 3;
const anar = 4;
const anlpar = 5;
const aner = 6;

const reset = 1 << 15;
const restart = (1 << 12) | (1 << 9);
const link = 1 << 2;
const an_complete = 1 << 5;
const partner_an = 1 << 0;
const pause = 1 << 10;
const full_100 = 1 << 8;
const half_100 = 1 << 7;
const full_10 = 1 << 6;
const half_10 = 1 << 5;
const advertisement = pause | full_100 | half_100 | full_10 | half_10 | 1; // 802.3 selector

/// Mdio supplies bounded read and write methods. Vendor is void or supplies
/// resolved_speed(*Mdio, addr) !?Speed using at most two transfers.
pub fn Phy(comptime Mdio: type, comptime Vendor: type) type {
    return struct {
        const Self = @This();

        mdio: *Mdio,
        addr: u5,
        state: State = .resetting,
        since_ms: u64,
        partner: u16 = 0,
        candidate: ?Mode = null,
        mode: ?Mode = null,
        link_interrupted: bool = false,
        failed_steps: u8 = 0,
        mdio_errors: u32 = 0,
        unresolved_links: u32 = 0,

        /// Call after releasing the PHY from reset. The caller owns the
        /// polling cadence and supplies monotonic milliseconds to step.
        pub fn init(mdio: *Mdio, addr: u5, now_ms: u64) Self {
            return .{ .mdio = mdio, .addr = addr, .since_ms = now_ms };
        }

        /// Run one state-machine step, making at most three MDIO transfers.
        /// A non-null mode means the MAC can run at the returned settings.
        pub fn step(self: *Self, now_ms: u64) ?Mode {
            const elapsed = now_ms - self.since_ms;
            if (self.state == .failed and elapsed < 1000) return null;
            self.advance(now_ms, elapsed) catch {
                self.mdio_errors +|= 1;
                self.failed_steps = @min(self.failed_steps + 1, 3);
                if (self.failed_steps == 3 and self.state != .failed)
                    self.transition(.failed, now_ms);
                return if (self.link_interrupted) null else self.mode;
            };
            self.failed_steps = 0;
            return self.mode;
        }

        fn transition(self: *Self, state: State, now_ms: u64) void {
            self.state = state;
            self.since_ms = now_ms;
            self.link_interrupted = false;
            if (state != .up) self.mode = null;
        }

        fn current_status(self: *Self) !u16 {
            // BMSR link status latches low (802.3 §22.2.4.2.13).
            _ = try self.mdio.read(self.addr, bmsr);
            return self.mdio.read(self.addr, bmsr);
        }

        fn link_still_negotiated(self: *Self) !bool {
            // The first read exposes a drop since the last sample. Keep that
            // evidence if the second read fails after the latch was cleared.
            const latched = try self.mdio.read(self.addr, bmsr);
            self.link_interrupted = self.link_interrupted or latched & link == 0;
            const current = try self.mdio.read(self.addr, bmsr);
            return !self.link_interrupted and current & (link | an_complete) == (link | an_complete);
        }

        fn advance(self: *Self, now_ms: u64, elapsed: u64) !void {
            switch (self.state) {
                .resetting => {
                    if (try self.mdio.read(self.addr, bmcr) & reset != 0) {
                        if (elapsed >= 100) self.transition(.failed, now_ms);
                        return;
                    }
                    const id1 = try self.mdio.read(self.addr, phy_id1);
                    const id2 = try self.mdio.read(self.addr, phy_id2);
                    self.transition(if (valid_id(id1) and valid_id(id2)) .advertising else .failed, now_ms);
                },
                .advertising => {
                    try self.mdio.write(self.addr, anar, advertisement);
                    try self.mdio.write(self.addr, bmcr, restart);
                    self.transition(.negotiating, now_ms);
                },
                .negotiating => {
                    const status = try self.current_status();
                    if (status & (link | an_complete) == (link | an_complete)) {
                        self.partner = try self.mdio.read(self.addr, anlpar);
                        self.transition(.resolving, now_ms);
                    } else if (elapsed >= 4000) {
                        try self.mdio.write(self.addr, bmcr, restart);
                        self.transition(.negotiating, now_ms);
                    }
                },
                .resolving => {
                    const ability = try self.mdio.read(self.addr, aner);
                    self.candidate = if (ability & partner_an != 0)
                        resolve(try self.mdio.read(self.addr, anar), self.partner)
                    else if (Vendor != void)
                        if (try Vendor.resolved_speed(self.mdio, self.addr)) |speed| Mode{ .speed = speed } else null
                    else
                        null;
                    self.transition(.confirming, now_ms);
                },
                .confirming => {
                    if (!try self.link_still_negotiated()) {
                        self.transition(.negotiating, now_ms);
                    } else if (self.candidate) |resolved| {
                        self.mode = resolved;
                        self.transition(.up, now_ms);
                    } else {
                        self.unresolved_links +|= 1;
                        self.transition(.unresolved, now_ms);
                    }
                },
                .up, .unresolved => {
                    if (!try self.link_still_negotiated())
                        self.transition(.negotiating, now_ms);
                },
                .failed => {
                    try self.mdio.write(self.addr, bmcr, reset);
                    self.transition(.resetting, now_ms);
                },
            }
        }
    };
}

fn valid_id(id: u16) bool {
    return id != 0 and id != 0xffff;
}

fn resolve(local: u16, partner: u16) ?Mode {
    const common = local & partner;
    // IEEE 802.3 Annex 28B.3 priority order and symmetric pause.
    if (common & full_100 != 0) return .{ .speed = .mbps_100, .full_duplex = true, .pause = common & pause != 0 };
    if (common & half_100 != 0) return .{ .speed = .mbps_100 };
    if (common & full_10 != 0) return .{ .speed = .mbps_10, .full_duplex = true, .pause = common & pause != 0 };
    if (common & half_10 != 0) return .{ .speed = .mbps_10 };
    return null;
}

test {
    _ = @import("phy_c22_test.zig");
}
