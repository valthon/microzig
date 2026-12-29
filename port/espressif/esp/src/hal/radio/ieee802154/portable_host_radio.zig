//! The driver's call table over the production reducer and the matrix's
//! register fixture, for host tests that go through the radio interface.
const Interface = @import("drivers").base.IEEE802154_Radio;
const as_void = @import("portable_lifecycle.zig").as_void;
const std = @import("std");
const calls = @import("portable_calls.zig");
const core = @import("portable_core.zig");
const enhanced_mac = @import("portable_enhanced.zig");
const fixture = @import("portable_fixture.zig");
const qualification = @import("portable_qualification.zig");
const reference = @import("reference_model.zig");

const is_h2 = @import("portable-host-options").is_h2;
pub const qualified_cpu_hz = if (is_h2) 96_000_000 else 80_000_000;
/// The accelerator of `HostRadio`: how often it ran, and whether it times out.
pub const Accelerator = struct { runs: usize = 0, fails: bool = false };
pub var accelerator: Accelerator = .{};
const image: qualification.Image = .{ .is_h2 = is_h2, .mode = .small, .coexistence = false };

pub const HostRadio = struct {
    mac: fixture.Mac = .{},
    /// Runs before each reducer call that a caller of the interface makes.
    before_call: ?*const fn (*HostRadio, core.Call) void = null,
    notify: ?Interface.Notify = null,

    pub fn init(self: *HostRadio, cpu_hz: ?u32) Interface.Error!void {
        try self.init_image(image, cpu_hz);
    }

    pub fn init_image(self: *HostRadio, configuration: qualification.Image, cpu_hz: ?u32) Interface.Error!void {
        self.* = .{};
        try as_void(self.dispatch(.{ .init = true }));
        // As `Radio.init`.
        if (comptime core.enhanced) self.mac.state.extension().timed.offered = configuration.offered(cpu_hz);
    }

    pub fn interface(self: *HostRadio) Interface {
        // As `Radio.ieee802154_radio`.
        const vtable = if (core.enhanced and !self.mac.state.offers_timing()) &Table.untimed_vtable else &Table.vtable;
        return .{ .ptr = self, .vtable = vtable };
    }

    /// One masked interrupt service with register events from `script`.
    pub fn interrupt(self: *HostRadio, script: []const reference.Injection) void {
        const wakes = self.mac.wake_count;
        self.begin(script);
        self.mac.state.dispatch_interrupt(&self.mac);
        self.mac.end_service(&self.mac.state, .call);
        self.deliver_wake(wakes);
    }

    /// The software source that the masked section pended runs at its end.
    fn deliver_wake(self: *HostRadio, before: usize) void {
        if (self.mac.state.source_pending) {
            self.mac.latched.wake = true;
            self.begin(&.{});
            self.mac.state.dispatch_interrupt(&self.mac);
            self.mac.end_service(&self.mac.state, .call);
        }
        if (self.mac.wake_count != before) if (self.notify) |notify| notify.call(notify.context);
    }

    fn begin(self: *HostRadio, script: []const reference.Injection) void {
        self.mac.trace_len = 0;
        self.mac.cursor = 0;
        self.mac.script = script;
        self.mac.begin_service();
    }

    fn settle(self: *HostRadio, call: *const core.Call, event: *?Interface.Event) core.Reply {
        if (self.before_call) |hook| hook(self, call.*);
        if (call.* == .notify) {
            self.notify = call.notify;
            self.mac.hook_id = if (call.notify != null) 0 else null;
        }
        const wakes = self.mac.wake_count;
        defer self.deliver_wake(wakes);
        self.begin(&.{});
        defer self.mac.end_service(&self.mac.state, .call);
        return self.mac.state.dispatch(&self.mac, call, event);
    }

    pub fn dispatch(self: *HostRadio, call: core.Call) core.Reply {
        var unused: ?Interface.Event = null;
        return self.settle(&call, &unused);
    }

    pub fn observe(self: *HostRadio, call: core.Call) core.Reply {
        if (comptime !core.enhanced) return self.dispatch(call);
        return self.mac.state.observe(&self.mac, call);
    }

    pub fn transmit(self: *HostRadio, request: *const Interface.TxRequest) Interface.Error!void {
        if (self.mac.state.phase == .D) return error.InvalidState;
        try self.mac.state.check_tx_staging(false);
        var call: core.Call = undefined;
        try Table.stage_tx(self, request, &call);
        return as_void(self.dispatch(call));
    }

    pub fn poll(self: *HostRadio, mode: Interface.PollMode) ?Interface.Event {
        var event: ?Interface.Event = null;
        _ = self.settle(&.{ .poll = mode }, &event);
        // As `Radio.poll`.
        if (comptime core.enhanced) core.State.fill_fcs(&event);
        return event;
    }

    pub fn rssi(self: *HostRadio) Interface.Error!i8 {
        return calls.as_sample(self.dispatch(.rssi));
    }

    pub const Table = calls.Table(HostRadio, struct {
        const Unmasked = struct {
            pub fn leave(_: Unmasked) void {}
        };

        pub fn mask() Unmasked {
            return .{};
        }

        pub fn enable(ptr: *anyopaque) Interface.Error!void {
            const self: *HostRadio = @ptrCast(@alignCast(ptr));
            return as_void(self.dispatch(.{ .enable = true }));
        }

        pub fn disable(ptr: *anyopaque) Interface.Error!void {
            const self: *HostRadio = @ptrCast(@alignCast(ptr));
            return as_void(self.dispatch(.disable));
        }

        pub fn owns(_: *const HostRadio) bool {
            return true;
        }

        pub fn state(self: *HostRadio) *core.State {
            return &self.mac.state;
        }

        pub const sensitivity_dbm: i8 = -106;
        pub const clock_accuracy: Interface.ClockAccuracy = .{ .ppm = 50, .uncertainty_10us = 50 };
        pub const tx_at_lead_us = enhanced_mac.tx_at_lead_us(is_h2);

        /// A power step of 1 dB, so that a test sees the translation.
        pub fn effective_power(dbm: i8) i8 {
            return dbm - 1;
        }

        pub fn entropy(_: *HostRadio) u32 {
            return 0x5a5a_a5a5;
        }

        pub fn sha256(input: []const u8, digest: *[32]u8) error{Timeout}!void {
            accelerator.runs += 1;
            if (accelerator.fails) {
                // What a caller must not keep.
                digest.* = @splat(0xa5);
                return error.Timeout;
            }
            std.crypto.hash.sha2.Sha256.hash(input, digest, .{});
        }
    });
};
