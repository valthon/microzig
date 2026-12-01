//! Checked task-context Enable and Disable adapter for the portable MAC.
const core = @import("portable_core.zig");
const Interface = if (@import("builtin").is_test)
    @import("drivers").base.IEEE802154_Radio
else
    @import("microzig").drivers.base.IEEE802154_Radio;

/// The vtable's actual Enable and Disable entry points. Platform supplies
/// only target observations and side effects, so the host can exercise the
/// same admission, reducer dispatch and RF release with register fixtures.
pub fn Adapter(comptime Device: type, comptime Platform: type) type {
    return struct {
        pub const Rf = struct {
            lease: Platform.RfBinding.Lease = .{},
            enabled: bool = false,
        };

        pub fn enable(ptr: *anyopaque) Interface.Error!void {
            const self: *Device = @ptrCast(@alignCast(ptr));
            {
                const cs = Platform.mask();
                defer cs.leave();
                if (!self.state.installed) return error.InvalidState;
                if (self.state.phase != .D) return dispatch_locked(self, .{ .enable = true });
                if (self.state.quarantined) return error.HardwareFault;
                if (Platform.route_busy(self)) return error.Busy;
            }

            defer release_idle_rf(self);
            if (!self.rf.enabled) {
                const offset = try self.rf.lease.start(Platform.rf_hardware(self));
                self.rf.enabled = true;
                Platform.rf_started(self, offset);
            }
            // RF preparation can yield to the PHY worker. Recheck ownership
            // while masked, immediately before touching MAC registers or IRQs.
            const cs = Platform.mask();
            defer cs.leave();
            if (Platform.route_busy(self)) return error.Busy;
            Platform.configure_mac(self);
            return dispatch_locked(self, .{ .enable = true });
        }

        pub fn disable(ptr: *anyopaque) Interface.Error!void {
            const self: *Device = @ptrCast(@alignCast(ptr));
            defer release_idle_rf(self);
            const cs = Platform.mask();
            defer cs.leave();
            return dispatch_locked(self, .disable);
        }

        fn dispatch_locked(self: *Device, call: core.Call) Interface.Error!void {
            var unused: ?Interface.Event = null;
            return as_void(self.state.dispatch(&self.executor, &call, &unused));
        }

        pub fn release_idle_rf(self: *Device) void {
            const isolated = blk: {
                const cs = Platform.mask();
                defer cs.leave();
                break :blk !Platform.routed(self) and !self.state.quarantined;
            };
            if (!isolated or !self.rf.enabled) return;
            Platform.rf_stopping(self);
            self.rf.lease.stop(Platform.rf_hardware(self));
            self.rf.enabled = false;
        }
    };
}

pub fn as_void(reply: core.Reply) Interface.Error!void {
    return switch (reply) {
        .ok => {},
        .failure => |err| err,
        else => unreachable,
    };
}
