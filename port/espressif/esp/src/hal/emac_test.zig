const std = @import("std");
const phy = @import("phy_c22");
const Controller = @import("emac/controller.zig").Controller;
const Phase = @import("emac/controller.zig").Phase;

const Registers = struct {
    bmcr: u16 = 0,
    bmsr: u16 = 0x24,
    anar: u16 = 0,
    partner: u16 = 0x501,
    fail: bool = false,
    latch: bool = false,
    transfers: usize = 0,
    reset: bool = false,
    tx: bool = false,
    rx: bool = false,
    pause: bool = false,
    mode: ?phy.Mode = null,
    rebuilds: usize = 0,
    pub fn read(self: *Registers, _: u5, reg: u5) error{Timeout}!u16 {
        self.transfers += 1;
        if (self.fail) return error.Timeout;
        return switch (reg) {
            0 => self.bmcr,
            1 => if (self.latch) result: {
                self.latch = false;
                break :result self.bmsr & ~@as(u16, 4);
            } else self.bmsr,
            2 => 0x0243,
            3 => 0x0c54,
            4 => self.anar,
            5 => self.partner,
            6 => 1,
            else => 0,
        };
    }
    pub fn write(self: *Registers, _: u5, reg: u5, value: u16) error{Timeout}!void {
        self.transfers += 1;
        if (self.fail) return error.Timeout;
        switch (reg) {
            0 => self.bmcr = value,
            4 => self.anar = value,
            else => {},
        }
    }
    pub fn stop(self: *Registers) void {
        self.tx = false;
        self.rx = false;
        self.pause = false;
    }
    pub fn begin_reset(self: *Registers, now: u64) u64 {
        self.reset = true;
        return now;
    }
    pub fn reset_done(self: *Registers) bool {
        return !self.reset;
    }
    pub fn start(self: *Registers, mode: phy.Mode) error{}!void {
        self.rebuilds += 1;
        self.mode = mode;
        self.tx = true;
        self.rx = true;
    }
};
const Phy = phy.Phy(Registers, void);
fn turn(machine: *Controller, physical: *Phy, now: u64, fault: bool) !void {
    physical.mdio.transfers = 0;
    const mode = physical.step(now);
    try std.testing.expect(physical.mdio.transfers <= 3);
    machine.step(physical.mdio, mode, fault, now);
}

test "EMAC follows real clause22 PHY negotiation latch failed reset and fault recovery" {
    var regs: Registers = .{};
    var physical = Phy.init(&regs, 1, 0);
    var machine: Controller = .{ .phase = .link_down };
    for ([_]u64{ 0, 50, 100, 150, 200 }) |now| try turn(&machine, &physical, now, false);
    try std.testing.expectEqual(phy.State.up, physical.state);
    try std.testing.expectEqual(Phase.link_down, machine.phase); // reset before first start
    regs.reset = false;
    try turn(&machine, &physical, 201, false);
    try std.testing.expectEqual(Phase.up, machine.phase);
    try std.testing.expect(regs.mode.?.full_duplex and regs.mode.?.pause);
    regs.pause = true;
    regs.latch = true;
    try turn(&machine, &physical, 300, false);
    try std.testing.expectEqual(Phase.link_down, machine.phase);
    try std.testing.expect(!regs.pause and !regs.tx and !regs.rx);
    for ([_]u64{ 350, 400, 450 }) |now| try turn(&machine, &physical, now, false);
    regs.reset = false;
    try turn(&machine, &physical, 451, false);
    regs.fail = true;
    for ([_]u64{ 550, 650, 750 }) |now| try turn(&machine, &physical, now, false);
    try std.testing.expectEqual(phy.State.failed, physical.state);
    try std.testing.expectEqual(Phase.link_down, machine.phase);
    regs.fail = false;
    try turn(&machine, &physical, 1750, false);
    try std.testing.expectEqual(phy.State.resetting, physical.state);
    regs.bmcr = 0;
    for ([_]u64{ 1800, 1850, 1900, 1950, 2000 }) |now| try turn(&machine, &physical, now, false);
    regs.reset = false;
    try turn(&machine, &physical, 2001, false);
    try turn(&machine, &physical, 2100, true);
    try std.testing.expectEqual(Phase.recovering, machine.phase);
    regs.reset = false;
    try turn(&machine, &physical, 2101, false);
    try std.testing.expectEqual(Phase.up, machine.phase);
    try std.testing.expectEqual(1, machine.faults);
    try turn(&machine, &physical, 2200, true);
    try turn(&machine, &physical, 2300, false);
    try std.testing.expectEqual(Phase.link_down, machine.phase);
    try std.testing.expectEqual(1, machine.reset_timeouts);
}
