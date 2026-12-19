//! Foreground transitions from docs/design/esp32-p4-ethernet.md.
//! Io operates on the MAC/DMA registers; reset completion is sampled, never spun.
pub const Phase = enum { off, link_down, up, recovering };
pub const Controller = struct {
    phase: Phase = .off,
    deadline: u64 = 0,
    starting: bool = false,
    faults: u32 = 0,
    reset_timeouts: u32 = 0,

    pub fn step(self: *Controller, io: anytype, mode: anytype, fault: bool, now: u64) void {
        switch (self.phase) {
            .off => {},
            .up => {
                if (mode == null) {
                    io.stop();
                    self.phase = .link_down;
                } else if (fault) {
                    self.faults +%= 1;
                    io.stop();
                    self.deadline = io.begin_reset(now) + 100;
                    self.phase = .recovering;
                }
            },
            .link_down => {
                if (self.starting) {
                    if (io.reset_done()) {
                        self.starting = false;
                        if (mode) |resolved| {
                            io.start(resolved) catch {
                                self.faults +%= 1;
                                self.phase = .link_down;
                                return;
                            };
                            self.phase = .up;
                        }
                    } else if (now >= self.deadline) {
                        self.starting = false;
                        self.reset_timeouts +%= 1;
                    }
                } else if (mode != null) {
                    self.deadline = io.begin_reset(now) + 100;
                    self.starting = true;
                }
            },
            .recovering => {
                if (io.reset_done()) {
                    if (mode) |resolved| {
                        io.start(resolved) catch {
                            self.faults +%= 1;
                            self.phase = .link_down;
                            return;
                        };
                        self.phase = .up;
                    } else self.phase = .link_down;
                } else if (now >= self.deadline) {
                    self.reset_timeouts +%= 1;
                    self.phase = .link_down;
                }
            },
        }
    }
};

const std = @import("std");
const Sim = struct {
    // Simulated reset, MAC enables, DMA start bits and sideband pause.
    reset: bool = false,
    tx: bool = false,
    rx: bool = false,
    pause: bool = false,
    starts: usize = 0,
    rebuilds: usize = 0,
    fn stop(self: *Sim) void {
        self.tx = false;
        self.rx = false;
        self.pause = false;
    }
    fn begin_reset(self: *Sim, now: u64) u64 {
        self.reset = true;
        return now;
    }
    fn reset_done(self: *Sim) bool {
        return !self.reset;
    }
    fn start(self: *Sim, _: u8) error{}!void {
        self.rebuilds += 1;
        self.starts += 1;
        self.tx = true;
        self.rx = true;
    }
};
test "link transitions include PHY failed during up and recovery and reset deadline" {
    var io: Sim = .{};
    var machine: Controller = .{};
    machine.step(&io, @as(?u8, 1), true, 0);
    try std.testing.expectEqual(Phase.off, machine.phase);
    machine.phase = .link_down;
    machine.step(&io, @as(?u8, null), false, 0);
    try std.testing.expectEqual(Phase.link_down, machine.phase);
    machine.step(&io, @as(?u8, 1), false, 0);
    try std.testing.expectEqual(Phase.link_down, machine.phase);
    io.reset = false;
    machine.step(&io, @as(?u8, 1), false, 1);
    try std.testing.expectEqual(Phase.up, machine.phase);
    io.pause = true;
    machine.step(&io, @as(?u8, null), false, 2); // PHY failed or link down
    try std.testing.expectEqual(Phase.link_down, machine.phase);
    try std.testing.expect(!io.tx and !io.rx and !io.pause);
    machine.step(&io, @as(?u8, 1), false, 3);
    io.reset = false;
    machine.step(&io, @as(?u8, 1), false, 4);
    machine.step(&io, @as(?u8, 1), true, 5);
    machine.step(&io, @as(?u8, 1), true, 6);
    try std.testing.expectEqual(1, machine.faults);
    io.reset = false;
    machine.step(&io, @as(?u8, null), false, 7);
    try std.testing.expectEqual(Phase.link_down, machine.phase);
    machine.step(&io, @as(?u8, 1), false, 8);
    machine.step(&io, @as(?u8, 1), false, 107);
    try std.testing.expectEqual(Phase.link_down, machine.phase);
    machine.step(&io, @as(?u8, 1), false, 108);
    try std.testing.expectEqual(Phase.link_down, machine.phase);
    try std.testing.expectEqual(1, machine.reset_timeouts);
    machine.step(&io, @as(?u8, 1), false, 109);
    io.reset = false;
    machine.step(&io, @as(?u8, 1), false, 110);
    try std.testing.expectEqual(Phase.up, machine.phase);
    try std.testing.expectEqual(3, io.rebuilds);
}
