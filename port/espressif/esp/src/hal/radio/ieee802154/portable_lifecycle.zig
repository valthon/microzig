//! Checked task-context Enable and Disable adapter for the portable MAC.
const core = @import("portable_core.zig");
const Interface = if (@import("builtin").is_test)
    @import("drivers").base.IEEE802154_Radio
else
    @import("microzig").drivers.base.IEEE802154_Radio;

pub const EnableError = Interface.Error || error{ CallbackBusy, RouteOccupied };

pub fn public_enable(result: EnableError!void) Interface.Error!void {
    result catch |err| switch (err) {
        error.CallbackBusy, error.RouteOccupied => return error.Busy,
        else => |other| return other,
    };
}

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
            return public_enable(enable_checked(self));
        }

        pub fn check_route(self: *Device) linksection(core.masked_text("portable_lifecycle.check_route")) error{ Busy, RouteOccupied }!void {
            if (Platform.route_busy(self))
                return if (Platform.routed(self)) error.Busy else error.RouteOccupied;
        }

        pub fn enable_checked(self: *Device) EnableError!void {
            // The mask below is taken from flash. Only a receiver that is off gets there.
            if (comptime core.enhanced) if (self.state.phase != .D) return @call(core.masked_call, enable_running, .{self});
            {
                const cs = Platform.mask();
                defer cs.leave();
                if (!self.state.installed) return error.InvalidState;
                self.executor.begin_service();
                defer self.executor.end_service(&self.state, .call);
                if (self.state.phase != .D) return dispatch_locked(self, .{ .enable = true });
                if (self.state.quarantined) return error.HardwareFault;
                try check_route(self);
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
            try check_route(self);
            self.executor.begin_service();
            defer self.executor.end_service(&self.state, .call);
            Platform.configure_mac(self);
            return dispatch_locked(self, .{ .enable = true });
        }

        /// An Enable of a MAC that is on already.
        fn enable_running(self: *Device) linksection(core.masked_text("portable_lifecycle.enable_running")) EnableError!void {
            const cs = Platform.mask();
            defer cs.leave();
            self.executor.begin_service();
            defer self.executor.end_service(&self.state, .call);
            return dispatch_locked(self, .{ .enable = true });
        }

        pub fn enable_pair_startup(self: *Device) EnableError!void {
            try Platform.claim_pair(self);
            var acquiring = false;
            defer if (acquiring) Platform.release_pair_idle(self) else Platform.abort_pair_startup(self);
            const offset = try Platform.start_pair_rf(self);
            self.rf.enabled = true;
            Platform.rf_started(self, offset);
            {
                const cs = Platform.mask();
                defer cs.leave();
                try check_route(self);
                try Platform.prepare_pair_mac_locked(self);
            }
            try Platform.enroll_pair(self);
            const cs = Platform.mask();
            defer cs.leave();
            try check_route(self);
            try Platform.verify_pair_retired_locked(self);
            acquiring = true;
            return Platform.enable_pair_mac_locked(self);
        }

        pub fn disable(ptr: *anyopaque) Interface.Error!void {
            const self: *Device = @ptrCast(@alignCast(ptr));
            defer release_idle_rf(self);
            return @call(core.masked_call, disable_masked, .{self});
        }

        fn disable_masked(self: *Device) linksection(core.masked_text("portable_lifecycle.disable_masked")) Interface.Error!void {
            const cs = Platform.mask();
            defer cs.leave();
            self.executor.begin_service();
            defer self.executor.end_service(&self.state, .call);
            return dispatch_locked(self, .disable);
        }

        fn dispatch_locked(self: *Device, call: core.Call) linksection(core.masked_text("portable_lifecycle.dispatch_locked")) Interface.Error!void {
            var unused: ?Interface.Event = null;
            return as_void(self.state.dispatch(&self.executor, &call, &unused));
        }

        fn keeps_rf(self: *Device) linksection(core.masked_text("portable_lifecycle.keeps_rf")) bool {
            const cs = Platform.mask();
            defer cs.leave();
            return Platform.routed(self) or self.state.quarantined;
        }

        pub fn release_idle_rf(self: *Device) void {
            // Every call ends here, and the mask below is taken from flash.
            if (comptime core.enhanced) if (@call(core.masked_call, keeps_rf, .{self})) return;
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

pub fn as_void(reply: core.Reply) linksection(core.masked_text("portable_lifecycle.as_void")) Interface.Error!void {
    return switch (reply) {
        .ok => {},
        .failure => |err| err,
        else => unreachable,
    };
}

test "paired entropy startup releases its lease when either unlocked step loses the route" {
    const std = @import("std");
    const entropy = @import("portable_entropy.zig");
    const Device = struct {
        const Self = @This();
        const Lifecycle = Adapter(Self, struct {
            pub const RfBinding = struct {
                pub const Lease = struct {};
            };
            pub fn mask() struct {
                pub fn leave(_: @This()) void {}
            } {
                return .{};
            }
            pub fn route_busy(self: *Self) bool {
                return self.occupied;
            }
            pub fn routed(_: *Self) bool {
                return false;
            }
            pub fn claim_pair(self: *Self) error{Busy}!void {
                self.claimed = true;
            }
            pub fn finish_pair(self: *Self) void {
                self.claimed = false;
            }
            pub fn start_pair_rf(self: *Self) error{HardwareFault}!i8 {
                self.occupied = self.occupy == .rf;
                return 0;
            }
            pub fn rf_started(_: *Self, _: i8) void {}
            pub fn release_pair_idle(self: *Self) void {
                // The paired retirement proof must never inspect an
                // occupied route during rollback.
                if (self.occupied) {
                    self.foreign_proofs += 1;
                    return;
                }
                abort_pair_startup(self);
            }
            pub fn abort_pair_startup(self: *Self) void {
                if (self.enrolled) self.unenrolls += 1;
                self.enrolled = false;
                self.rf.enabled = false;
                finish_pair(self);
            }
            pub fn prepare_pair_mac_locked(self: *Self) error{HardwareFault}!void {
                if (self.occupied) {
                    self.foreign_proofs += 1;
                    return error.HardwareFault;
                }
            }
            pub fn enroll_pair(self: *Self) error{HardwareFault}!void {
                self.enrolled = true;
                self.occupied = self.occupy == .enroll;
            }
            pub fn verify_pair_retired_locked(self: *Self) error{HardwareFault}!void {
                try prepare_pair_mac_locked(self);
            }
            pub fn enable_pair_mac_locked(self: *Self) Interface.Error!void {
                self.acquisitions += 1;
            }
        });

        occupy: enum { rf, enroll },
        occupied: bool = false,
        claimed: bool = false,
        enrolled: bool = false,
        rf: Lifecycle.Rf = .{},
        foreign_proofs: usize = 0,
        acquisitions: usize = 0,
        unenrolls: usize = 0,
        attempts: usize = 0,
        enable_error: ?entropy.EnableError = null,

        pub fn enable_entropy_rf(self: *Self) entropy.EnableError!void {
            self.attempts += 1;
            if (self.attempts > 1) return error.HardwareFault;
            Lifecycle.enable_pair_startup(self) catch |err| {
                const reason: entropy.EnableError = switch (err) {
                    error.Busy, error.RouteOccupied => |busy| busy,
                    else => error.HardwareFault,
                };
                self.enable_error = reason;
                return reason;
            };
        }
        pub fn disable_entropy_rf(_: *Self) bool {
            unreachable;
        }
        pub fn fill_from_sar(_: *Self, output: []u8) []u8 {
            return output;
        }
        pub fn wait_busy(_: *@This()) bool {
            return true;
        }
        pub fn read_arm_word(_: *Self) ?u32 {
            unreachable;
        }
        pub fn arm_status(_: *Self, _: bool) error{Busy}!?entropy.End {
            unreachable;
        }
    };

    for ([_]@FieldType(Device, "occupy"){ .rf, .enroll }) |step| {
        var device: Device = .{ .occupy = step };
        var output: [4]u8 = @splat(0);
        try std.testing.expect(!entropy.fill(&device, &output, true));
        try std.testing.expectEqual(@as(?entropy.EnableError, error.RouteOccupied), device.enable_error);
        try std.testing.expectEqual(1, device.attempts);
        try std.testing.expectEqual(0, device.foreign_proofs);
        try std.testing.expectEqual(0, device.acquisitions);
        try std.testing.expectEqual(@as(usize, @intFromBool(step == .enroll)), device.unenrolls);
        try std.testing.expect(!device.rf.enabled and !device.claimed and !device.enrolled);
        try std.testing.expect(device.occupied);
    }
}
