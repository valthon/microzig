//! Host executor for the pair lifecycle fixture. The reducer is the firmware reducer.
const std = @import("std");
const microzig = @import("microzig");
const core = @import("portable_core.zig");
const clock = @import("../ieee802154_coex.zig");
const admission = @import("../ieee802154_admission.zig");
const Interface = microzig.drivers.base.IEEE802154_Radio;

pub const Radio = struct {
    state: core.State = .{ .installed = true, .phase = .I },
    mac: core.TestMac = .{},

    pub fn arm(self: *Radio) !void {
        try admission.start_portable();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        admission.set_owner_locked(@import("../callback_context.zig").current_task());
        self.state.generations[0] = .{ .idle = false, .filter = .{ .pan = 0x1234, .short = 1 } };
        var event: ?Interface.Event = null;
        try std.testing.expectEqual(core.Reply.ok, self.state.dispatch(&self.mac, &.{ .receive = 11 }, &event));
    }

    pub fn detach() void {
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            admission.set_owner_locked(null);
        }
        admission.finish_portable();
    }

    pub fn rx_end(self: *Radio) ?Interface.Event {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.state.rx_dma[0..10].* = .{ 0x89, 1, 8, 7, 0x34, 0x12, 1, 0, 0xbc, 100 };
        self.mac.now = clock.public_ticks() catch unreachable;
        self.mac.now /= 16;
        self.mac.service.bits.rx_end = true;
        self.state.dispatch_interrupt(&self.mac);
        var event: ?Interface.Event = null;
        _ = self.state.dispatch(&self.mac, &.{ .poll = .drain }, &event);
        return event;
    }
};
