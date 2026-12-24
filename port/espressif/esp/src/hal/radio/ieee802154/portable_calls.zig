//! The driver's call table and the translation of a `TxRequest` into the
//! reducer's call, generic over the handle. `portable.zig` instantiates them
//! with the radio and the host tests with the matrix's executor, so a request
//! or a slot that the driver drops fails on the host
//! (docs/design/esp-openthread.md proposal 16).
const std = @import("std");
const Interface = if (@import("builtin").is_test)
    @import("drivers").base.IEEE802154_Radio
else
    @import("microzig").drivers.base.IEEE802154_Radio;
const core = @import("portable_core.zig");
const enhanced_mac = @import("portable_enhanced.zig");
const qualification = @import("portable_qualification.zig");
const as_void = @import("portable_lifecycle.zig").as_void;
const ack_first = @import("portable_ack_first.zig");
const keys = enhanced_mac.codec.keys;

pub fn as_sample(reply: core.Reply) Interface.Error!i8 {
    return switch (reply) {
        .failure => |err| err,
        .sample => |n| n,
        else => unreachable,
    };
}

/// `Handle` runs a reducer call: `dispatch`, `observe`, `transmit`, `poll` and
/// `rssi`. `Platform` supplies what the chip and the image choose: the
/// lifecycle slots `enable` and `disable`, `mask`, `owns`, `state`,
/// `sensitivity_dbm`, `clock_accuracy`, `tx_at_lead_us`, `effective_power`,
/// `entropy` and, for the enhanced option, `sha256`.
pub fn Table(comptime Handle: type, comptime Platform: type) type {
    return struct {
        /// Stage the frame and translate the request into `call`. The caller has found the
        /// staging slot free. Its only writer is the calling task, and with no
        /// admitted TX the ISR can't hand it to DMA before the reducer commits.
        /// An oversized frame is not copied; dispatch reports it after its
        /// phase checks.
        pub inline fn stage_tx(self: *Handle, request: *const Interface.TxRequest, call: *core.Call) Interface.Error!void {
            const copied: ?u8 = Platform.state(self).copy_tx(request.bytes) catch null;
            const len = copied orelse 255;
            const security = if (comptime core.enhanced) try keys.TxPlan.prepare_hashed(request.bytes, request.security, payload_digest) else {};
            const csma_entropy = if (copied != null and request.csma_ca and request.max_csma_backoffs != 0)
                Platform.entropy(self)
            else
                1;
            call.* = .{ .tx = .{
                .len = len,
                .channel = request.channel,
                .cca = request.csma_ca,
                .max_backoffs = request.max_csma_backoffs,
                .retries = request.max_frame_retries,
                .timed = if (core.enhanced) request.tx_at_us else request.tx_at_us != null,
                .power = if (request.tx_power) |dbm| Platform.effective_power(dbm) else null,
                .entropy = csma_entropy,
                .security = security,
                .resend = if (core.enhanced) security.hash_header(&Platform.state(self).extension().security, request.bytes) else {},
                .receive_after = if (core.enhanced) request.receive_after else {},
            } };
        }

        /// The digest that the seal history keeps of a secured payload. The software
        /// hash runs from flash, and a cold cache makes it by far the longest
        /// step of `stage_tx`.
        fn payload_digest(payload: []const u8, digest: *keys.PayloadDigest) void {
            Platform.sha256(payload, digest) catch std.crypto.hash.sha2.Sha256.hash(payload, digest, .{});
        }

        fn from(ptr: *anyopaque) *Handle {
            return @ptrCast(@alignCast(ptr));
        }

        fn typed_setting(self: *Handle, setting: core.Setting) Interface.Error!void {
            return as_void(self.dispatch(.{ .setting = setting }));
        }

        fn effect(comptime call: core.Call) *const fn (*anyopaque) Interface.Error!void {
            return &struct {
                fn run(ptr: *anyopaque) Interface.Error!void {
                    return as_void(from(ptr).dispatch(call));
                }
            }.run;
        }

        fn setter(comptime tag: std.meta.Tag(core.Setting)) *const fn (*anyopaque, @FieldType(core.Setting, @tagName(tag))) void {
            return &struct {
                fn run(ptr: *anyopaque, value: @FieldType(core.Setting, @tagName(tag))) void {
                    _ = from(ptr).dispatch(.{ .setting = @unionInit(core.Setting, @tagName(tag), value) });
                }
            }.run;
        }

        fn typed_setter(comptime tag: std.meta.Tag(core.Setting)) *const fn (*anyopaque, @FieldType(core.Setting, @tagName(tag))) Interface.Error!void {
            return &struct {
                fn run(ptr: *anyopaque, value: @FieldType(core.Setting, @tagName(tag))) Interface.Error!void {
                    return typed_setting(from(ptr), @unionInit(core.Setting, @tagName(tag), value));
                }
            }.run;
        }

        /// The handle's file stores a copy of this table and of the untimed one
        /// and picks between them when it hands out the interface.
        pub const vtable: Interface.VTable = .{
            .capabilities = Slots.capabilities,
            .now_us = Slots.now_us,
            .state = Slots.state,
            .receive_sensitivity = Slots.sensitivity,
            .enable = Platform.enable,
            .disable = Platform.disable,
            .sleep = effect(.sleep),
            .receive = Slots.receive,
            .transmit = Slots.transmit,
            .energy_scan = Slots.scan,
            .cca = effect(.cca),
            .rssi = Slots.rssi,
            .poll = Slots.poll,
            .fault_pending = Slots.fault_pending,
            .set_notify = Slots.notify,
            .set_pan_id = setter(.pan),
            .set_short_address = setter(.short),
            .set_extended_address = setter(.extended),
            .set_pan_coordinator = if (core.enhanced) Slots.set_coordinator else setter(.coordinator),
            .set_promiscuous = setter(.promiscuous),
            .get_promiscuous = Slots.promiscuous,
            .set_rx_on_when_idle = typed_setter(.idle),
            .set_tx_power = Slots.set_power,
            .get_tx_power = Slots.power,
            .set_cca_threshold = typed_setter(.threshold),
            .get_cca_threshold = Slots.threshold,
            .set_src_match_enabled = setter(.match_enabled),
            .add_src_match = typed_setter(.match_add),
            .remove_src_match = typed_setter(.match_remove),
            .clear_src_match = setter(.match_clear),
            .set_mac_keys = if (core.enhanced) Slots.set_mac_keys else null,
            .raise_frame_counter = if (core.enhanced) Slots.raise_frame_counter else null,
            .set_csl = if (core.enhanced) Slots.set_csl else null,
            .set_csl_sample_time = if (core.enhanced) Slots.set_csl_sample_time else null,
            .clock_accuracy = if (core.enhanced) Slots.clock_accuracy else null,
            .tx_at_lateness_us = if (enhanced_mac.tx_at_lateness_us != null) Slots.tx_at_lateness_us else null,
            .tx_at_lead_us = if (Platform.tx_at_lead_us != null) Slots.tx_at_lead_us else null,
            .set_ack_probing = if (core.enhanced) Slots.set_ack_probing else null,
            .set_accept_unaddressed = if (core.enhanced) Slots.set_accept_unaddressed else null,
            .receive_at = if (core.enhanced) Slots.receive_at else null,
        };

        pub const untimed_vtable: Interface.VTable = qualification.untimed(vtable);

        const Slots = struct {
            fn receive_at(ptr: *anyopaque, channel: u8, start_us: u64, duration_us: u32) Interface.Error!void {
                return as_void(from(ptr).dispatch(.{ .receive_at = .{ .channel = channel, .start = start_us, .duration = duration_us } }));
            }

            fn set_coordinator(ptr: *anyopaque, enabled: bool) void {
                _ = from(ptr).dispatch(.{ .setting = .{ .coordinator = .{ .enabled = enabled } } });
            }

            fn set_accept_unaddressed(ptr: *anyopaque, enabled: bool) void {
                _ = from(ptr).dispatch(.{ .setting = .{ .coordinator = .{ .enabled = enabled, .accept_unaddressed = true } } });
            }

            fn set_mac_keys(ptr: *anyopaque, incoming: *const Interface.MacKeys) Interface.Error!void {
                const self = from(ptr);
                if (!Platform.owns(self)) return error.InvalidState;
                var next = Platform.state(self).extension().security.keys;
                defer next.wipe();
                try next.install(incoming);
                @call(core.masked_call, publish_keys, .{ self, &next });
            }

            fn publish_keys(self: *Handle, next: *keys.Keys) linksection(core.masked_text("portable_calls.publish_keys")) void {
                const cs = Platform.mask();
                defer cs.leave();
                Platform.state(self).extension().publish_keys(next);
            }

            fn raise_frame_counter(ptr: *anyopaque, counter: u32) void {
                const self = from(ptr);
                if (Platform.owns(self)) @call(core.masked_call, raise_masked, .{ self, counter });
            }

            fn raise_masked(self: *Handle, counter: u32) linksection(core.masked_text("portable_calls.raise_masked")) void {
                const cs = Platform.mask();
                defer cs.leave();
                Platform.state(self).extension().security.keys.raise(counter);
            }

            fn set_csl(ptr: *anyopaque, csl: ?Interface.Csl) Interface.Error!void {
                const self = from(ptr);
                if (!Platform.owns(self)) return error.InvalidState;
                var next: keys.State = .{ .probes = Platform.state(self).extension().security.probes };
                next.csl = if (csl != null and csl.?.period != 0) csl else null;
                set_peers(self, &next);
            }

            fn set_peers(self: *Handle, next: *const keys.State) void {
                var peers: ack_first.Peers = .{};
                peers.rebuild(next);
                @call(core.masked_call, publish_peers, .{ self, next, &peers });
            }

            fn publish_peers(self: *Handle, next: *const keys.State, peers: *const ack_first.Peers) linksection(core.masked_text("portable_calls.publish_peers")) void {
                const cs = Platform.mask();
                defer cs.leave();
                Platform.state(self).extension().publish_peers(next, peers);
            }

            fn set_csl_sample_time(ptr: *anyopaque, sample: u64) void {
                const self = from(ptr);
                if (Platform.owns(self)) @call(core.masked_call, set_sample_masked, .{ self, sample });
            }

            fn set_sample_masked(self: *Handle, sample: u64) linksection(core.masked_text("portable_calls.set_sample_masked")) void {
                const cs = Platform.mask();
                defer cs.leave();
                Platform.state(self).extension().security.sample_us = sample;
            }

            fn clock_accuracy(_: *anyopaque) Interface.ClockAccuracy {
                return Platform.clock_accuracy;
            }

            fn tx_at_lateness_us(_: *anyopaque) u16 {
                return enhanced_mac.tx_at_lateness_us.?;
            }

            fn tx_at_lead_us(_: *anyopaque) u16 {
                return Platform.tx_at_lead_us.?;
            }

            fn set_ack_probing(ptr: *anyopaque, peer: Interface.Peer, metrics: Interface.LinkMetrics) Interface.Error!void {
                const self = from(ptr);
                if (!Platform.owns(self)) return error.InvalidState;
                const installed = &Platform.state(self).extension().security;
                var next: keys.State = .{ .csl = installed.csl, .probes = installed.probes };
                try next.set_probe(peer, metrics);
                set_peers(self, &next);
            }

            fn capabilities(ptr: *anyopaque) Interface.Capabilities {
                return if (core.enhanced) Platform.state(from(ptr)).reported_capabilities() else core.State.capabilities;
            }
            fn now_us(ptr: *anyopaque) u64 {
                return from(ptr).observe(.now_us).time;
            }
            fn state(ptr: *anyopaque) Interface.State {
                return from(ptr).observe(.state).state;
            }
            fn sensitivity(_: *anyopaque) i8 {
                return Platform.sensitivity_dbm;
            }
            fn receive(ptr: *anyopaque, channel: u8) Interface.Error!void {
                return as_void(from(ptr).dispatch(.{ .receive = channel }));
            }
            fn transmit(ptr: *anyopaque, request: *const Interface.TxRequest) Interface.Error!void {
                return from(ptr).transmit(request);
            }
            fn scan(ptr: *anyopaque, channel: u8, duration: u32) Interface.Error!void {
                return as_void(from(ptr).dispatch(.{ .scan = .{ .channel = channel, .duration = duration } }));
            }
            fn rssi(ptr: *anyopaque) Interface.Error!i8 {
                return from(ptr).rssi();
            }
            fn poll(ptr: *anyopaque, mode: Interface.PollMode) ?Interface.Event {
                return from(ptr).poll(mode);
            }
            fn fault_pending(ptr: *anyopaque) Interface.FaultPending {
                return from(ptr).observe(.fault_pending).fault;
            }
            fn notify(ptr: *anyopaque, hook: ?Interface.Notify) void {
                if (comptime core.enhanced) enhanced_mac.check_notify(hook);
                _ = from(ptr).dispatch(.{ .notify = hook });
            }
            fn promiscuous(ptr: *anyopaque) bool {
                return from(ptr).observe(.get_promiscuous).value;
            }
            fn set_power(ptr: *anyopaque, dbm: i8) Interface.Error!void {
                return typed_setting(from(ptr), .{ .power = Platform.effective_power(dbm) });
            }
            fn power(ptr: *anyopaque) i8 {
                return from(ptr).observe(.get_tx_power).sample;
            }
            fn threshold(ptr: *anyopaque) Interface.Error!i8 {
                return as_sample(from(ptr).observe(.get_cca_threshold));
            }
        };
    };
}
