//! The bus hold of a controlled detach, shared by the USBD, USBFS and USBHS HALs.
//!
//! None of these controllers can withdraw an armed bulk IN packet in place. `ep_retire`
//! stops the whole function, removes the pull-up and returns `error.Detached` at a DTR
//! fall with the CDC function's bulk IN in flight, at the USBHS OUT tripwire at either
//! edge, and at every fall while the controller's in-place path is not selected; every
//! other edge retires in place ("WCH retirement without a fence" in
//! docs/design/usb-device.md). After a stop the pull-up stays off for at least the
//! host-visible disconnect interval (USB 2.0 §7.1.7.3, Table 7-13, TDDIS) before
//! foreground poll runs a fresh init.
//!
//! The hold is measured on HAL time (`hal.time.get_time_since_boot`), the SysTick or
//! TIM2 time base that startup selects and starts (docs/design/ch32v-startup.md). Startup
//! must establish usable HAL time before USB init, as `time.delay_us` already requires;
//! this reads the time base and never starts or resets it.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");
const microzig = @import("microzig");

/// The minimum hold on USBFS and USBHS: 2 ms, counted on HAL time. Both time bases count a
/// clock derived from HCLK (SysTick HCLK itself, TIM2 the APB1 timer clock), and HCLK can
/// come from the HSI RC oscillator, so the count is sized for a clock up to 5 % fast:
/// 2100 us of such a clock are 2000 us.
pub const min_hold_us = 2_100;
/// The minimum hold on USBD, which keeps the PMA port's existing disconnect interval.
pub const pma_hold_us = 20_000;

/// Time of the host test clock, in microseconds.
pub var test_now_us: u64 = 0;

/// A monotonic time in whole microseconds, rounded down.
fn now_us() u64 {
    if (comptime builtin.is_test) return test_now_us;
    return microzig.hal.time.get_time_since_boot().to_us();
}

pub const Hold = struct {
    /// Word-aligned so that a HAL holding one keeps the alignment of its
    /// `DeviceInterface`, which the vtable functions recover with `@fieldParentPtr`.
    since_us: u64 align(4),
    min_us: u32,

    /// Starts the hold. Call it after the pull-up is removed.
    pub fn begin(min_us: u32) Hold {
        return .{ .since_us = now_us(), .min_us = min_us };
    }

    /// Whether the pull-up has been off for at least `min_us`. Both readings are
    /// rounded down, so the hold ends only once they differ by more than `min_us`:
    /// the elapsed time is then more than `min_us`, never less.
    pub fn expired(self: Hold) bool {
        return now_us() - self.since_us > self.min_us;
    }
};

test "a hold ends only after more than its minimum has elapsed" {
    test_now_us = 41;
    const hold: Hold = .begin(min_hold_us);
    test_now_us = 41 + min_hold_us;
    try std.testing.expect(!hold.expired());
    test_now_us += 1;
    try std.testing.expect(hold.expired());
}

/// A real CDC controller for the HAL tests, and a probe that forwards the HAL's
/// callbacks to it and can act at the boundaries a test needs.
pub const testing = struct {
    const usb = microzig.core.usb;
    const types = usb.types;

    const options: usb.Options = .{
        .bcd_usb = .v2_00,
        .device_triple = .unspecified,
        .vendor = .{ .id = 0x1209, .str = "MicroZig" },
        .product = .{ .id = 0x0001, .str = "test" },
        .bcd_device = .v1_00,
        .serial = "0",
        .device_capabilities = .{ .max_packet_size0 = 64, .max_packet_size = 64 },
    };
    const config: usb.ConfigurationOptions = .{
        .attributes = .{ .self_powered = false },
        .max_current_ma = 50,
    };

    pub const Controller = usb.DeviceController(options, &.{usb.Configuration(config, .{ .serial = usb.drivers.CDC{} })});
    /// Two CDC functions in one configuration: `serial` first, then `second`.
    pub const TwoController = usb.DeviceController(options, &.{usb.Configuration(config, .{
        .serial = usb.drivers.CDC{},
        .second = usb.drivers.CDC{},
    })});

    pub const Phase = usb.drivers.CDC.Runtime.Phase;

    pub const Probe = ProbeFor(Controller);
    pub const TwoProbe = ProbeFor(TwoController);

    pub fn ProbeFor(comptime C: type) type {
        return struct {
            const Self = @This();

            ctl: C = .init,
            /// Runs before each SETUP is handed to the controller.
            before_setup: ?*const fn () void = null,
            /// Runs after each SETUP callback returns, before the HAL's poll continues.
            after_setup: ?*const fn () void = null,
            /// Runs before each completion is dispatched.
            before_buffer: ?*const fn () void = null,
            setups: usize = 0,
            buffers: usize = 0,
            resets: usize = 0,

            pub fn on_setup_req(self: *Self, itf: *usb.DeviceInterface, setup: *const types.SetupPacket) void {
                self.setups += 1;
                if (self.before_setup) |hook| hook();
                self.ctl.on_setup_req(itf, setup);
                if (self.after_setup) |hook| hook();
            }

            pub fn on_ep0_status_in(self: *Self, itf: *usb.DeviceInterface) void {
                self.ctl.on_ep0_status_in(itf);
            }

            pub fn on_buffer(self: *Self, itf: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
                if (self.before_buffer) |hook| hook();
                self.buffers += 1;
                self.ctl.on_buffer(itf, ep);
            }

            pub fn on_bus_reset(self: *Self, itf: *usb.DeviceInterface) void {
                self.resets += 1;
                self.ctl.on_bus_reset(itf);
            }

            /// The first CDC function's runtime.
            pub fn serial(self: *Self) ?*usb.drivers.CDC.Runtime {
                return self.function("serial");
            }

            pub fn function(self: *Self, comptime name: []const u8) ?*usb.drivers.CDC.Runtime {
                return if (self.ctl.drivers()) |d| &@field(d, name) else null;
            }

            /// The endpoints of the first CDC function, whose communication interface is 0.
            pub fn bulk(self: *Self) Bulk {
                const endpoints = bulk_of(self.serial().?);
                assert(endpoints.interface == 0);
                return endpoints;
            }
        };
    }

    pub const Bulk = struct { out: u4, in: u4, notifi: u4, interface: u8 };

    /// The endpoint numbers and communication interface of one CDC function.
    pub fn bulk_of(cdc: *const usb.drivers.CDC.Runtime) Bulk {
        const descriptor = cdc.descriptor;
        return .{
            .out = @backingInt(descriptor.ep_out.endpoint.num),
            .in = @backingInt(descriptor.ep_in.endpoint.num),
            .notifi = @backingInt(descriptor.ep_notifi.endpoint.num),
            .interface = descriptor.itf_notifi.interface_number,
        };
    }

    /// A controller that serves control writes packet by packet the way core does: it
    /// listens on SETUP, reads each packet once with `ep_readv(.ep0)`, then listens again
    /// or answers. The tests give it listen lengths core would not choose (a second
    /// listen shorter than 64 bytes), and hooks that act at chosen points.
    pub const Writer = struct {
        /// The listen length for each packet, in order.
        listens: []const types.PacketLength = &.{64},
        /// After the last listed packet: accept with `ep_ack`, or refuse.
        accept: bool = true,
        setups: usize = 0,
        requests: [4][8]u8 = undefined,
        /// Each delivered packet's length, and the bytes of all of them in order.
        lengths: [4]types.PacketLength = undefined,
        packets: usize = 0,
        data: [256]u8 = undefined,
        len: usize = 0,
        status_in: usize = 0,
        in_buffers: usize = 0,
        resets: usize = 0,
        /// Runs in the SETUP callback before its answer.
        during_setup: ?*const fn () void = null,
        /// Runs in each EP0 OUT callback after the read, and after its answer.
        after_read: ?*const fn () void = null,
        after_answer: ?*const fn () void = null,
        /// Runs in the reset callback.
        during_reset: ?*const fn () void = null,

        pub fn on_setup_req(self: *Writer, itf: *usb.DeviceInterface, setup: *const types.SetupPacket) void {
            self.requests[self.setups] = @bitCast(setup.*);
            self.setups += 1;
            if (self.during_setup) |hook| hook();
            if (setup.request_type.direction == .out and setup.length.native() != 0) {
                itf.ep_listen(.ep0, self.listens[0]);
            } else if (setup.request_type.direction == .out) {
                itf.ep_ack(.ep0);
            }
        }

        pub fn on_ep0_status_in(self: *Writer, _: *usb.DeviceInterface) void {
            self.status_in += 1;
        }

        pub fn on_buffer(self: *Writer, itf: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
            if (ep.num != .ep0) unreachable;
            if (ep.dir == .in) {
                self.in_buffers += 1;
                return;
            }
            const n = itf.ep_readv(.ep0, &.{self.data[self.len..]});
            self.lengths[self.packets] = n;
            self.packets += 1;
            self.len += n;
            if (self.after_read) |hook| hook();
            if (self.packets < self.listens.len) {
                itf.ep_listen(.ep0, self.listens[self.packets]);
            } else if (self.accept) itf.ep_ack(.ep0);
            if (self.after_answer) |hook| hook();
        }

        pub fn on_bus_reset(self: *Writer, _: *usb.DeviceInterface) void {
            self.resets += 1;
            if (self.during_reset) |hook| hook();
        }

        /// The packets delivered so far.
        pub fn delivered(self: *const Writer) []const types.PacketLength {
            return self.lengths[0..self.packets];
        }
    };

    pub fn set_configuration(value: u16) types.SetupPacket {
        return .{
            .request_type = .{ .recipient = .device, .type = .standard, .direction = .out },
            .request = @backingInt(types.SetupRequest.set_configuration),
            .value = .from(value),
            .index = .from(0),
            .length = .from(0),
        };
    }

    /// SET_CONTROL_LINE_STATE to the CDC function's communication interface, the only
    /// interface of `Controller`'s configuration that is numbered 0.
    pub fn line_state(dtr: bool) types.SetupPacket {
        return line_state_at(0, dtr);
    }

    /// SET_CONTROL_LINE_STATE to the communication interface numbered `interface`.
    pub fn line_state_at(interface: u8, dtr: bool) types.SetupPacket {
        return .{
            .request_type = .{ .recipient = .interface, .type = .class, .direction = .out },
            .request = @backingInt(usb.drivers.CDC.ManagementRequestType.SetControlLineState),
            .index = .from(interface),
            .length = .from(0),
            .value = .from(@intFromBool(dtr)),
        };
    }
};

test "the USBFS and USBHS hold lasts 2 ms on a clock up to 5 % fast" {
    try std.testing.expect(min_hold_us * 100 >= 2_000 * 105);
}
