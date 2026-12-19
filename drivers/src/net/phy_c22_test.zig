const std = @import("std");
const phy = @import("phy_c22.zig");
const ip101 = @import("phy_ip101.zig");
const expect_equal = std.testing.expectEqual;

const Mdio = struct {
    const Transfer = union(enum) {
        read: u5,
        write: struct { reg: u5, value: u16 },
    };

    registers: [32]u16 = init: {
        var regs: [32]u16 = @splat(0);
        regs[2] = 0x0243;
        regs[3] = 0x0c54;
        regs[6] = 1;
        break :init regs;
    },
    latch_low: bool = false,
    fail_on: ?usize = null,
    transfers: [3]Transfer = undefined,
    count: usize = 0,

    fn record(self: *Mdio, addr: u5, transfer: Transfer) error{Timeout}!void {
        std.debug.assert(addr == 1);
        // A fourth transfer in one step fails the test.
        self.transfers[self.count] = transfer;
        self.count += 1;
        if (self.fail_on == self.count) return error.Timeout;
    }

    pub fn read(self: *Mdio, addr: u5, reg: u5) error{Timeout}!u16 {
        try self.record(addr, .{ .read = reg });
        if (reg == 1 and self.latch_low) {
            self.latch_low = false;
            return self.registers[1] & ~@as(u16, 1 << 2);
        }
        return self.registers[reg];
    }

    pub fn write(self: *Mdio, addr: u5, reg: u5, value: u16) error{Timeout}!void {
        try self.record(addr, .{ .write = .{ .reg = reg, .value = value } });
        self.registers[reg] = value;
    }

    fn expect_transfers(self: *const Mdio, expected: []const Transfer) !void {
        try std.testing.expectEqualSlices(Transfer, expected, self.transfers[0..self.count]);
    }
};

const Sim = phy.Phy(Mdio, void);
const IpSim = phy.Phy(Mdio, ip101);
const up_and_complete = (1 << 2) | (1 << 5);
const full_100 = 1 << 8;
const half_100 = 1 << 7;
const full_10 = 1 << 6;
const half_10 = 1 << 5;
const symmetric_pause = 1 << 10;

fn step(sim: anytype, now_ms: u64) ?phy.Mode {
    sim.mdio.count = 0;
    return sim.step(now_ms);
}

fn negotiate(sim: anytype) !void {
    try expect_equal(null, step(sim, 0));
    try expect_equal(.advertising, sim.state);
    try sim.mdio.expect_transfers(&.{ .{ .read = 0 }, .{ .read = 2 }, .{ .read = 3 } });
    try expect_equal(null, step(sim, 50));
    try expect_equal(.negotiating, sim.state);
    try sim.mdio.expect_transfers(&.{
        .{ .write = .{ .reg = 4, .value = 0x05e1 } },
        .{ .write = .{ .reg = 0, .value = 0x1200 } },
    });
}

test "phy link status latch" {
    var bus: Mdio = .{};
    var sim = Sim.init(&bus, 1, 0);
    try negotiate(&sim);
    bus.registers[1] = up_and_complete;
    bus.registers[5] = full_100;
    bus.latch_low = true;
    try expect_equal(null, step(&sim, 100));
    try expect_equal(.resolving, sim.state);
    try bus.expect_transfers(&.{ .{ .read = 1 }, .{ .read = 1 }, .{ .read = 5 } });
    const resolved: ?phy.Mode = .{ .speed = .mbps_100, .full_duplex = true };
    try expect_equal(null, step(&sim, 150));
    try expect_equal(resolved, step(&sim, 200));
    try expect_equal(resolved, step(&sim, 300));
    try bus.expect_transfers(&.{ .{ .read = 1 }, .{ .read = 1 } });
    bus.registers[1] = 0;
    try expect_equal(null, step(&sim, 400));
    try expect_equal(.negotiating, sim.state);
}

test "phy resolution priority" {
    const modes = [_]u16{ full_100, half_100, full_10, half_10 };
    const expected = [_]phy.Mode{
        .{ .speed = .mbps_100, .full_duplex = true },
        .{ .speed = .mbps_100 },
        .{ .speed = .mbps_10, .full_duplex = true },
        .{ .speed = .mbps_10 },
    };
    var local: u16 = full_100 | half_100 | full_10 | half_10;
    for (modes, expected) |bit, mode| {
        var bus: Mdio = .{};
        var sim = Sim.init(&bus, 1, 0);
        try negotiate(&sim);
        bus.registers[4] = local;
        bus.registers[1] = up_and_complete;
        bus.registers[5] = full_100 | half_100 | full_10 | half_10;
        try expect_equal(null, step(&sim, 100));
        try expect_equal(null, step(&sim, 150));
        try expect_equal(@as(?phy.Mode, mode), step(&sim, 200));
        local &= ~bit;
    }
}

test "phy pause resolution" {
    for ([_]bool{ false, true }) |full| {
        for ([_]bool{ false, true }) |local_pause| {
            for ([_]bool{ false, true }) |partner_pause| {
                var bus: Mdio = .{};
                var sim = Sim.init(&bus, 1, 0);
                try negotiate(&sim);
                const ability: u16 = if (full) full_100 else half_100;
                bus.registers[4] = ability | if (local_pause) symmetric_pause else @as(u16, 0);
                bus.registers[5] = ability | if (partner_pause) symmetric_pause else @as(u16, 0);
                bus.registers[1] = up_and_complete;
                try expect_equal(null, step(&sim, 100));
                try expect_equal(null, step(&sim, 150));
                try expect_equal(@as(?phy.Mode, .{
                    .speed = .mbps_100,
                    .full_duplex = full,
                    .pause = full and local_pause and partner_pause,
                }), step(&sim, 200));
            }
        }
    }
}

test "phy parallel detection" {
    inline for (.{ Sim, IpSim }) |Driver| {
        var bus: Mdio = .{};
        var sim = Driver.init(&bus, 1, 0);
        try negotiate(&sim);
        bus.registers[1] = up_and_complete;
        bus.registers[5] = full_10 | symmetric_pause; // ANLPAR cannot resolve this link.
        bus.registers[6] = 0;
        bus.registers[30] = 6; // IP101 says 100 full. Use only speed.
        try expect_equal(null, step(&sim, 100));
        try expect_equal(null, step(&sim, 150));
        try expect_equal(.confirming, sim.state);
        if (Driver == IpSim) {
            try bus.expect_transfers(&.{ .{ .read = 6 }, .{ .write = .{ .reg = 20, .value = 16 } }, .{ .read = 30 } });
            try expect_equal(@as(?phy.Mode, .{ .speed = .mbps_100 }), step(&sim, 200));
        } else {
            try bus.expect_transfers(&.{.{ .read = 6 }});
            try expect_equal(null, step(&sim, 200));
            try expect_equal(.unresolved, sim.state);
            try expect_equal(@as(u32, 1), sim.unresolved_links);
        }
    }
}

test "phy_ip101 decodes page 16 status after selecting the page" {
    var bus: Mdio = .{};
    const expected = [_]?phy.Speed{ null, .mbps_10, .mbps_100, null, null, .mbps_10, .mbps_100, null };
    for (expected, 0..) |speed, op_mode| {
        bus.count = 0;
        bus.registers[30] = 0xfff8 | @as(u16, @intCast(op_mode));
        try expect_equal(speed, try ip101.resolved_speed(&bus, 1));
        try bus.expect_transfers(&.{ .{ .write = .{ .reg = 20, .value = 16 } }, .{ .read = 30 } });
    }
}

test "phy counts unresolved once per link and resumes after link loss" {
    inline for (.{ Sim, IpSim }) |Driver| {
        var bus: Mdio = .{};
        var sim = Driver.init(&bus, 1, 0);
        try negotiate(&sim);
        bus.registers[1] = up_and_complete;
        bus.registers[6] = if (Driver == Sim) 1 else 0; // No common mode, or vendor status without speed.
        try expect_equal(null, step(&sim, 100));
        try expect_equal(null, step(&sim, 150));
        try expect_equal(null, step(&sim, 200));
        try expect_equal(.unresolved, sim.state);
        try expect_equal(null, step(&sim, 250));
        try expect_equal(@as(u32, 1), sim.unresolved_links);
        bus.registers[1] = 0;
        try expect_equal(null, step(&sim, 300));
        try expect_equal(.negotiating, sim.state);
        bus.registers[1] = up_and_complete;
        bus.registers[5] = half_10;
        bus.registers[6] = 1;
        try expect_equal(null, step(&sim, 350));
        try expect_equal(null, step(&sim, 400));
        try expect_equal(@as(?phy.Mode, .{ .speed = .mbps_10 }), step(&sim, 450));
    }
}

test "phy reset timeout and invalid PHY IDs" {
    var bus: Mdio = .{};
    var sim = Sim.init(&bus, 1, 0);
    bus.registers[0] = 0x8000;
    try expect_equal(null, step(&sim, 99));
    try expect_equal(.resetting, sim.state);
    try expect_equal(null, step(&sim, 100));
    try expect_equal(.failed, sim.state);
    try bus.expect_transfers(&.{.{ .read = 0 }});
    for ([_]u5{ 2, 3 }) |reg| {
        for ([_]u16{ 0, 0xffff }) |id| {
            bus = .{};
            bus.registers[reg] = id;
            sim = Sim.init(&bus, 1, 0);
            try expect_equal(null, step(&sim, 0));
            try expect_equal(.failed, sim.state);
        }
    }
}

test "phy restarts negotiation at four seconds" {
    var bus: Mdio = .{};
    var sim = Sim.init(&bus, 1, 0);
    try negotiate(&sim);
    bus.registers[1] = 1 << 2; // Link without completed negotiation.
    try expect_equal(null, step(&sim, 4049));
    try bus.expect_transfers(&.{ .{ .read = 1 }, .{ .read = 1 } });
    try expect_equal(null, step(&sim, 4050));
    try bus.expect_transfers(&.{ .{ .read = 1 }, .{ .read = 1 }, .{ .write = .{ .reg = 0, .value = 0x1200 } } });
    try expect_equal(.negotiating, sim.state);
    try expect_equal(null, step(&sim, 4100));
    try bus.expect_transfers(&.{ .{ .read = 1 }, .{ .read = 1 } });
}

test "phy retries a transient MDIO or vendor error on the next step" {
    var bus: Mdio = .{};
    var sim = IpSim.init(&bus, 1, 0);
    try negotiate(&sim);
    bus.registers[1] = up_and_complete;
    bus.registers[6] = 0;
    bus.registers[30] = 1;
    bus.fail_on = 3;
    try expect_equal(null, step(&sim, 100));
    try expect_equal(.negotiating, sim.state);
    try expect_equal(@as(u32, 1), sim.mdio_errors);
    bus.fail_on = null;
    try expect_equal(null, step(&sim, 150));
    try expect_equal(.resolving, sim.state);
    try expect_equal(@as(u8, 0), sim.failed_steps);
    bus.fail_on = 3;
    try expect_equal(null, step(&sim, 200));
    try expect_equal(.resolving, sim.state);
    try expect_equal(@as(u32, 2), sim.mdio_errors);
    bus.fail_on = null;
    try expect_equal(null, step(&sim, 250));
    try expect_equal(@as(?phy.Mode, .{ .speed = .mbps_10 }), step(&sim, 300));
}

test "phy drops the resolved link after three failed steps and retries reset after one second" {
    var bus: Mdio = .{};
    var sim = Sim.init(&bus, 1, 0);
    try negotiate(&sim);
    bus.registers[1] = up_and_complete;
    bus.registers[5] = half_10;
    try expect_equal(null, step(&sim, 100));
    const mode: ?phy.Mode = .{ .speed = .mbps_10 };
    try expect_equal(null, step(&sim, 150));
    try expect_equal(mode, step(&sim, 200));
    bus.fail_on = 1;
    try expect_equal(mode, step(&sim, 300));
    try expect_equal(mode, step(&sim, 400));
    try expect_equal(null, step(&sim, 500));
    try expect_equal(.failed, sim.state);
    try expect_equal(@as(u32, 3), sim.mdio_errors);

    try expect_equal(null, step(&sim, 1499));
    try bus.expect_transfers(&.{});
    try expect_equal(null, step(&sim, 1500)); // The first reset write fails too.
    try expect_equal(.failed, sim.state);
    bus.fail_on = null;
    try expect_equal(null, step(&sim, 1550));
    try bus.expect_transfers(&.{.{ .write = .{ .reg = 0, .value = 0x8000 } }});
    try expect_equal(.resetting, sim.state);
    try expect_equal(@as(u8, 0), sim.failed_steps);
    bus.registers[0] = 0;
    try expect_equal(null, step(&sim, 1600));
    try expect_equal(.advertising, sim.state);
}

test "phy rejects a candidate when negotiation becomes invalid before resolution" {
    inline for (.{ Sim, IpSim }) |Driver| {
        for ([_]u16{ 0, 1 << 2 }, [_]u16{ full_100, 0 }) |status, partner| {
            var bus: Mdio = .{};
            var sim = Driver.init(&bus, 1, 0);
            try negotiate(&sim);
            bus.registers[1] = up_and_complete;
            bus.registers[5] = partner;
            bus.registers[6] = if (Driver == Sim) 1 else 0;
            bus.registers[30] = if (partner == 0) 0 else 6;
            try expect_equal(null, step(&sim, 100));
            bus.registers[1] = status;
            try expect_equal(null, step(&sim, 150));
            try expect_equal(null, step(&sim, 200));
            try expect_equal(.negotiating, sim.state);
            try expect_equal(@as(u32, 0), sim.unresolved_links);
        }
    }
}

test "phy resolves a new partner after a latched interruption between polls" {
    for ([_]u16{ full_100, 0 }) |original| {
        var bus: Mdio = .{};
        var sim = Sim.init(&bus, 1, 0);
        try negotiate(&sim);
        bus.registers[1] = up_and_complete;
        bus.registers[5] = original;
        _ = step(&sim, 100);
        _ = step(&sim, 150);
        _ = step(&sim, 200);
        try expect_equal(@as(phy.State, if (original != 0) .up else .unresolved), sim.state);

        bus.latch_low = true;
        bus.registers[5] = half_10;
        try expect_equal(null, step(&sim, 300));
        try expect_equal(.negotiating, sim.state);
        try expect_equal(null, step(&sim, 350));
        try expect_equal(null, step(&sim, 400));
        try expect_equal(@as(?phy.Mode, .{ .speed = .mbps_10 }), step(&sim, 450));
    }
}

test "phy retains a latched drop if the second BMSR read fails" {
    var bus: Mdio = .{};
    var sim = Sim.init(&bus, 1, 0);
    try negotiate(&sim);
    bus.registers[1] = up_and_complete;
    bus.registers[5] = full_100;
    try expect_equal(null, step(&sim, 100));
    try expect_equal(null, step(&sim, 150));

    bus.latch_low = true;
    bus.fail_on = 2;
    try expect_equal(null, step(&sim, 200));
    try expect_equal(.confirming, sim.state);
    try expect_equal(@as(u32, 1), sim.mdio_errors);
    bus.fail_on = null;
    try expect_equal(null, step(&sim, 250));
    try expect_equal(.negotiating, sim.state);
}
