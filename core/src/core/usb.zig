const std = @import("std");
const configuration = @import("usb/configuration.zig");
const assert = std.debug.assert;
/// The control code's scope and the least verbose level it logs at on the normal path.
const ctrl_log_path: std.log.ScopeLevel = .{ .scope = .usb_ctrl, .level = .debug };
const log = std.log.scoped(ctrl_log_path.scope);

pub const Configuration = configuration.Configuration;
pub const ConfigurationOptions = configuration.Options;
pub const descriptor = @import("usb/descriptor.zig");
pub const drivers = struct {
    pub const CDC = @import("usb/drivers/CDC.zig");
    pub const EchoExample = @import("usb/drivers/EchoExample.zig");
    pub const HID_Interrupt = @import("usb/drivers/HID.zig");
};
pub const HID_Report = @import("usb/HID_report.zig");
pub const types = @import("usb/types.zig");
pub const endpoint_buffer = @import("usb/endpoint_buffer.zig");
pub const ControlRequest = @import("usb/ControlRequest.zig");

test "usb tests" {
    _ = descriptor;
    _ = drivers.CDC;
    _ = types;
    _ = endpoint_buffer;
}

pub const ack: []const u8 = "";
pub const nak: ?[]const u8 = null;

/// Helper struct for endpoint allocation for drivers.
/// Also deduplicates static strings.
pub const DescriptorAllocator = struct {
    next_ep_num: [2]u8,
    next_itf_num: u8,
    unique_endpoints: bool,
    strings: []const []const u8,

    pub fn init(unique_endpoints: bool, strings: []const []const u8) @This() {
        return .{
            .next_ep_num = @splat(1),
            .next_itf_num = 0,
            .unique_endpoints = unique_endpoints,
            .strings = strings,
        };
    }

    pub fn next_ep(self: *@This(), dir: types.Dir) types.Endpoint {
        const idx: u1 = @backingInt(dir);
        const ret = self.next_ep_num[idx];
        self.next_ep_num[idx] += 1;
        if (self.unique_endpoints)
            self.next_ep_num[idx ^ 1] += 1;
        return .{ .dir = dir, .num = @fromBackingInt(ret) };
    }

    pub fn next_itf(self: *@This()) u8 {
        defer self.next_itf_num += 1;
        return self.next_itf_num;
    }

    pub fn string(self: *@This(), str: []const u8) u8 {
        self.strings, const ret = dedup_string(self.strings, str);
        return ret;
    }

    pub fn to_const(self: *DescriptorAllocator) DescriptorAllocator {
        defer self.* = undefined;
        return self.*;
    }
};

/// Device-specific information
pub const DeviceCapabilities = struct {
    max_supported_bcd_usb: types.Version = .v1_00,
    /// Maximum packet size on ep0
    max_packet_size0: types.PacketLength,
    /// Maximum packet size on other endpoints
    max_packet_size: types.PacketLength,
    default_vendor: ?Options.IdStringPair = null,
    default_product: ?Options.IdStringPair = null,
    /// Ports that enable this must supply the signal_resume vtable entry.
    supports_remote_wakeup: bool = false,

    /// Only high speed has bulk packets above 64 bytes (USB 2.0, 5.8.3).
    fn supports_high_speed(self: DeviceCapabilities) bool {
        return self.max_packet_size > 64;
    }
};

/// Wraps a Descriptor type. Returned by the `create` method of the Descriptor.
pub fn DriverInfo(Descriptor: type) type {
    return struct {
        /// For non-void Alloc, Configuration passes a pointer to this storage to
        /// Runtime.init_with_alloc when declared, or to Runtime.init otherwise.
        /// For void Alloc, Configuration calls Runtime.init without that pointer.
        Alloc: type = void,
        /// Field attributes of `Alloc`
        alloc_attrs: std.lang.Type.Struct.FieldAttributes = .{},
        Runtime: type,
        descriptor: Descriptor,
    };
}

pub const RemoteWakeupError = error{
    NotSupported,
    NotConfigured,
    NotEnabledByHost,
    NotSuspended,
    Timeout,
};

/// USB Device interface
/// Any device implementation used with DeviceController must implement these functions
pub const DeviceInterface = struct {
    pub const EndpointSet = struct {
        bits: std.StaticBitSet(32) = .empty,

        fn index(ep: types.Endpoint) usize {
            return @as(usize, @backingInt(ep.dir)) * 16 + @backingInt(ep.num);
        }

        pub fn contains(self: EndpointSet, ep: types.Endpoint) bool {
            return self.bits.isSet(index(ep));
        }

        pub fn set(self: *EndpointSet, ep: types.Endpoint, value: bool) void {
            self.bits.setValue(index(ep), value);
        }
    };

    pub const StallError = error{ NotSupported, Timeout, Unavailable };
    pub const StallAction = enum { set, clear, clear_and_retire_out };

    /// Why `ep_retire` gave up the endpoint instead of retiring it in place.
    /// `Unavailable`: a bus reset has latched and revoked the configuration; the port's
    /// next poll consumes it first. `Detached`: the port stopped the whole USB function,
    /// removed the pull-up and owns its restart. See "CDC ACM terminal sessions" in
    /// docs/design/usb-device.md.
    pub const RetireError = error{ Unavailable, Detached };

    /// Whether the endpoints of the current configuration may still be used. The port's
    /// poll stops dispatching as soon as this leaves `live`, and core or the port moves
    /// it back to `live` only with a fresh configuration lifetime.
    pub const Lifetime = enum {
        live,
        /// A bus reset revoked the configuration while a callback or submission was in
        /// progress. The port consumes the reset at the start of its next poll.
        unavailable,
        /// The port stopped the USB function and schedules a fresh attachment.
        detached,
    };

    pub const VTable = struct {
        ep_writev: *const fn (*DeviceInterface, types.Endpoint.Num, []const []const u8) types.PacketLength,
        ep_readv: *const fn (*DeviceInterface, types.Endpoint.Num, []const []u8) types.PacketLength,
        ep_listen: *const fn (*DeviceInterface, types.Endpoint.Num, types.PacketLength) void,
        ep_open: *const fn (*DeviceInterface, *const descriptor.Endpoint) void,
        /// Disable and disarm all non-control endpoints, discarding old completions.
        /// Called before replacing or deselecting an active configuration.
        ep_close_all: ?*const fn (*DeviceInterface) void = null,
        /// Set and clear preserve armed packets and pending completions. Both clear actions
        /// reset DATA0. clear_and_retire_out discards undelivered completions on the
        /// addressed OUT endpoint and keeps its outstanding listen armed.
        /// On error, leave the endpoint stall state unchanged.
        ep_set_stall: ?*const fn (*DeviceInterface, types.Endpoint, StallAction) StallError!void = null,
        set_address: *const fn (*DeviceInterface, u7) void,
        /// Whether the SETUP that the current EP0 callback serves is still current: the
        /// port still owns that request and sees no replacement SETUP, bus reset or
        /// detach. A read-only veto with the same meaning in SETUP dispatch and in
        /// completion dispatch; the port's poll alone consumes those events. Without it,
        /// every request is current. See "EP0 stale arms" in docs/design/usb-device.md.
        ep0_current: ?*const fn (*DeviceInterface) bool = null,
        /// Retires one open, non-control bulk endpoint of the current configuration
        /// without closing it: payload, readiness and unreported completions of every
        /// packet armed or queued before the call, including a zero-length packet. Halt and
        /// the data sequence are kept: a packet the host already took is accounted for once,
        /// and an arm it never took uses no PID. An OUT endpoint is given
        /// `replacement_out_len` and returns with one empty listen of that length armed; an
        /// IN endpoint is given null and returns idle. No callback is made for a retired
        /// packet. Called only from SETUP dispatch in the port's poll.
        ///
        /// A port that cannot retire the endpoint in place stops the whole function and
        /// returns `Detached` (see `retire_by_detach`). Required by CDC.
        ep_retire: ?*const fn (*DeviceInterface, types.Endpoint, ?types.PacketLength) RetireError!void = null,
        signal_resume: ?*const fn (*DeviceInterface) RemoteWakeupError!void = null,
        /// The device hands the data stage of a control write to the controller, packet by
        /// packet, and leaves the answer to the request until the controller has seen the
        /// data. A device that sets this keeps to the following on endpoint 0:
        ///
        /// * `ep_listen(.ep0, len)`, called while the controller handles a host-to-device
        ///   request with wLength > 0 or one of its packets, lets the next packet of the
        ///   data stage in. Until then the host's packets are not acknowledged.
        /// * When that packet has arrived, the device calls the controller's
        ///   `on_buffer(.out(.ep0))`, and `ep_readv(.ep0, ...)` then returns the packet.
        /// * `ep_ack(.ep0)` accepts the request: the status stage follows.
        /// * If the controller returns from `on_setup_req` or from `on_buffer(.out(.ep0))`
        ///   having called neither, it has refused the request, and the device answers
        ///   the host with STALL.
        /// * A capture that fails the device's own check that it belongs to the current
        ///   request is retired: it is not delivered, and no listen, status or STALL is
        ///   written for it. STALL answers only a failure of the current request, such as
        ///   a packet longer than the listen ("EP0 stale arms" and "WCH control-write
        ///   guard" in docs/design/usb-device.md).
        ///
        /// Without it the controller accepts such a request when the SETUP packet arrives,
        /// as it always has, and never sees the data: whether the host's packets are
        /// acknowledged then is up to the device.
        control_out_data: bool = false,
    };

    /// Called only through the methods below, each `noinline`, so that a call into the
    /// port stays in a function a post-link check can name ("Merged-stage code placement"
    /// in docs/design/usb-device.md).
    vtable: *const VTable,
    halted: EndpointSet = .{},
    opened: EndpointSet = .{},
    /// Open isochronous endpoints. They have no handshake and so no Halt feature
    /// (USB 2.0 §5.6.5), and halt requests for them are refused.
    isochronous: EndpointSet = .{},
    configuring: bool = false,
    /// Set by the port before attachment: `ep_retire` can end a session by controlled
    /// detach. On RP2040 B0/B1 it always does, at the first call. On WCH it does at a
    /// fall with output in flight, at the USBHS OUT tripwire at either edge, and at every
    /// fall while the controller's in-place path is not selected ("WCH retirement without
    /// a fence" in docs/design/usb-device.md). On such a controller CDC keeps the pre-DTR
    /// stream at the first rise from Initial and calls no hook there.
    retire_by_detach: bool = false,
    /// Whether this configuration's endpoints are still usable (`Lifetime`).
    lifetime: Lifetime = .live,

    /// Whether the endpoints of the current configuration may be used. False once a
    /// port or core has revoked them, until a fresh configuration lifetime begins.
    pub fn live(self: *const DeviceInterface) bool {
        return self.lifetime == .live;
    }

    /// Retire an open bulk endpoint in place (`VTable.ep_retire`).
    pub noinline fn ep_retire(self: *DeviceInterface, ep: types.Endpoint, replacement_out_len: ?types.PacketLength) RetireError!void {
        assert(ep.num != .ep0 and self.opened.contains(ep));
        assert((ep.dir == .out) == (replacement_out_len != null));
        const retire = self.vtable.ep_retire.?;
        retire(self, ep, replacement_out_len) catch |err| {
            self.revoke(switch (err) {
                error.Unavailable => .unavailable,
                error.Detached => .detached,
            });
            return err;
        };
    }

    /// Record that the current configuration's endpoints are no longer usable. A port
    /// calls this when a submission finds a bus reset already latched, or when it stops
    /// the function; its poll then returns without further dispatch. Detach outranks
    /// unavailability. Only the lifetime changes here: core's `drivers()` still returns
    /// the runtime, and its configuration generation changes at the port's next reset
    /// branch (`on_bus_reset`).
    pub fn revoke(self: *DeviceInterface, lifetime: Lifetime) void {
        assert(lifetime != .live);
        if (self.lifetime != .detached) self.lifetime = lifetime;
    }

    /// Whether the EP0 request being served is still the current one (`VTable.ep0_current`).
    pub noinline fn ep0_current(self: *DeviceInterface) bool {
        return if (self.vtable.ep0_current) |query| query(self) else true;
    }

    /// Called by drivers to send a packet.
    pub noinline fn ep_writev(self: *@This(), ep_num: types.Endpoint.Num, data: []const []const u8) types.PacketLength {
        return self.vtable.ep_writev(self, ep_num, data);
    }

    /// Send ack on given IN endpoint.
    pub fn ep_ack(self: *@This(), ep_num: types.Endpoint.Num) void {
        assert(0 == self.ep_writev(ep_num, &.{ack}));
    }

    /// Called by drivers to retrieve a received packet.
    /// Must be called exactly once for each packet.
    /// Buffers in `data` must collectively be long enough to fit the whole packet.
    pub noinline fn ep_readv(self: *@This(), ep_num: types.Endpoint.Num, data: []const []u8) types.PacketLength {
        return self.vtable.ep_readv(self, ep_num, data);
    }

    /// Called by drivers to report readiness to receive up to `len` bytes.
    /// After being called it may not be called again until a packet is received.
    pub noinline fn ep_listen(self: *@This(), ep_num: types.Endpoint.Num, len: types.PacketLength) void {
        return self.vtable.ep_listen(self, ep_num, len);
    }

    /// Disable and disarm all non-control endpoints (`VTable.ep_close_all`), where the
    /// port has the entry.
    noinline fn ep_close_all(self: *@This()) void {
        if (self.vtable.ep_close_all) |close| close(self);
    }

    /// Opens an endpoint according to the descriptor. Note that if the endpoint
    /// direction is IN this may call the controller's `on_buffer` function,
    /// so driver initialization must be done before this function is called
    /// on IN endpoint descriptors.
    ///
    /// The endpoint may have been open before: the host can select a configuration
    /// again without a bus reset. `ep_close_all` closes the old configuration;
    /// `ep_open` must leave the endpoint idle, with no packet armed or
    /// pending from before, so that the next `ep_writev` of up to one packet is
    /// taken whole and the next `ep_listen` is accepted, and with its data toggle
    /// at DATA0, which is where the host puts its own toggle when it selects a
    /// configuration (USB 2.0, 9.1.1.5). Drivers rely on this.
    ///
    /// That includes a packet from before that has completed but has not been
    /// reported yet: after `ep_open` returns, the controller's `on_buffer` must
    /// not be called for it. A completion reported while no configuration is
    /// selected is harmless (the controller drops it); one reported after the
    /// endpoint was opened again would reach the new configuration's driver as
    /// if its own packet had completed.
    pub noinline fn ep_open(self: *@This(), desc: *const descriptor.Endpoint) void {
        if (desc.endpoint.num != .ep0) {
            self.halted.set(desc.endpoint, false);
            self.opened.set(desc.endpoint, true);
            self.isochronous.set(desc.endpoint, desc.attributes.transfer_type == .Isochronous);
        }
        self.vtable.ep_open(self, desc);
    }

    /// Halt an open data endpoint owned by the calling class, after configuration init.
    /// The host clears the halt. Serialize this call with the port's poll.
    /// Returns NotOpen during configuration init, for EP0, or for a closed endpoint, and
    /// NotSupported for an isochronous endpoint or a port without `ep_set_stall`.
    pub fn ep_halt(self: *@This(), ep: types.Endpoint) (StallError || error{NotOpen})!void {
        if (self.configuring or ep.num == .ep0 or !self.opened.contains(ep))
            return error.NotOpen;
        return self.set_halt(ep, .set);
    }

    noinline fn set_halt(self: *@This(), ep: types.Endpoint, action: StallAction) StallError!void {
        if (self.isochronous.contains(ep)) return error.NotSupported;
        const set_stall = self.vtable.ep_set_stall orelse return error.NotSupported;
        const stalled = action == .set;
        if (stalled and self.halted.contains(ep)) return;
        try set_stall(self, ep, action);
        self.halted.set(ep, stalled);
    }

    /// Immediately sets the device address.
    pub noinline fn set_address(self: *@This(), addr: u7) void {
        return self.vtable.set_address(self, addr);
    }

    /// Ask the port to drive resume signalling to wake the host.
    pub noinline fn signal_resume(self: *@This()) RemoteWakeupError!void {
        const signal = self.vtable.signal_resume orelse return error.NotSupported;
        return signal(self);
    }
};

pub fn EndpointHandler(Driver: type) type {
    return fn (*Driver, types.Endpoint.Num) void;
}

pub fn DriverHandlers(Descriptor: type, Runtime: type) type {
    var field_names: []const [:0]const u8 = &.{};

    const info = @typeInfo(Descriptor).@"struct";
    for (info.field_names, info.field_types) |field_name, field_type| switch (field_type) {
        descriptor.Endpoint => field_names = field_names ++ .{field_name},
        else => {},
    };

    return @Struct(.auto, null, field_names, &@splat(EndpointHandler(Runtime)), &@splat(.{}));
}

pub const Options = struct {
    pub const IdStringPair = struct {
        id: u16,
        str: []const u8,
    };

    /// Usb specification version. `null` means highest supported by device.
    bcd_usb: ?types.Version = null,
    /// Class, subclass and protocol of this device.
    device_triple: types.ClassSubclassProtocol,
    /// Vendor id and string. `null` means default provided by device
    vendor: ?IdStringPair = null,
    /// Product id and string. `null` means default provided by device
    product: ?IdStringPair = null,
    /// Device version.
    bcd_device: types.Version,
    /// String descriptor 0.
    language: descriptor.String.Language = .English,
    /// Serial number string. Leave it empty for none, or with `runtime_serial`.
    serial: []const u8 = "",
    /// Returns the serial number's descriptor, for one known only at run time, such as a chip ID.
    /// Called from the port's poll. The data must never change once returned.
    runtime_serial: ?*const fn () descriptor.String = null,
    /// Largest packet length the hardware supports. Must be a power of 2 and at least 8.
    device_capabilities: DeviceCapabilities,
    /// Called from the port's poll, which may run in an interrupt handler, when the bus enters suspend. Do not
    /// reenter the controller.
    on_suspend: ?*const fn () void = null,
    /// Called from the port's poll, as `on_suspend`, when the bus resumes. Do not reenter the controller.
    on_resume: ?*const fn () void = null,
};

pub fn validate_controller(T: type) void {
    comptime {
        const info = @typeInfo(T);
        if (info != .pointer or info.pointer.attrs.@"const" or info.pointer.size != .one)
            @compileError("Expected a mutable pointer to the usb controller, got: " ++ @typeName(T));
        const Controller = info.pointer.child;
        _ = Controller;
        // More checks
    }
}

pub fn validate_device(Device: type) void {
    if (!@hasDecl(Device, "device_capabilities"))
        @compileError("USB device " ++ @typeName(Device) ++ " is missing a device_capabilities declaration.");
    if (@TypeOf(Device.device_capabilities) != DeviceCapabilities)
        @compileError("USB device " ++ @typeName(Device) ++ ".device_capabilities has incorrect type.\n" ++
            "Got: " ++ @typeName(@TypeOf(DeviceCapabilities)) ++ ", expected usb.DeviceCapabilities");
}

/// USB device controller
///
/// Responds to host requests and dispatches to the appropriate drivers.
/// When this type is build (at comptime), it builds descriptor and handler tables based on the
/// provided options.
///
/// A driver may take the data stage of a control write, a host-to-device request with
/// wLength > 0 that its `class_request` accepts. Such a driver declares both of:
///
/// * `pub fn class_data(self: *Driver, setup: *const types.SetupPacket, data: []const u8) bool`.
///   It is given the data when the last packet has arrived, and returns whether the request
///   is still accepted.
/// * `pub const class_data_len`, the longest data stage it takes, in bytes. The controller
///   keeps a buffer of the largest one among its drivers, and a request that announces
///   more than its driver's is refused without a call to `class_data`.
///
/// One without the other is a compile error. `class_data` is called only on a device that
/// hands the data stage over (`DeviceInterface.VTable.control_out_data`). On any other the
/// request has its answer when `class_request` returns, and the driver never sees the data.
/// On a device that hands it over, accepted writes to drivers without `class_data` have
/// their data discarded before the status stage (USB 2.0, 8.5.3).
pub fn DeviceController(options: Options, Configurations: []const type) type {
    // Currently only a single configuration is supported.
    std.debug.assert(Configurations.len == 1);

    const Controller = struct {
        /// This parses the drivers' descriptors and creates:
        /// * the configuration descriptor
        /// * table of handlers for endpoints
        /// * table of handlers for interfaces
        const descriptor_parse_result = blk: {
            const max_psize0 = options.device_capabilities.max_packet_size0;
            const max_psize = options.device_capabilities.max_packet_size;
            if (max_psize0 < 8 or !std.math.isPowerOfTwo(max_psize0) or max_psize < 8 or !std.math.isPowerOfTwo(max_psize))
                @compileError("Maximum packet size must be a power of two and at least 8");

            const vendor = options.vendor orelse
                (options.device_capabilities.default_vendor orelse
                    @compileError("Vendor ID not provided and device does not specify a default."));

            const product = options.product orelse
                (options.device_capabilities.default_product orelse
                    @compileError("Product ID not provided and device does not specify a default."));

            var strings: []const []const u8 = &.{};
            strings, const manufacturer_s = dedup_string(strings, vendor.str);
            strings, const product_s = dedup_string(strings, product.str);
            if (options.runtime_serial != null and options.serial.len != 0)
                @compileError("Set either `serial` or `runtime_serial`");
            // `dedup_string` never returns the index of the empty string.
            if (options.runtime_serial != null) strings = strings ++ .{""};
            strings, const serial_s = if (options.runtime_serial != null)
                .{ strings, strings.len }
            else
                dedup_string(strings, options.serial);

            const desc_device: descriptor.Device = .{
                .bcd_usb = options.bcd_usb orelse options.device_capabilities.max_supported_bcd_usb,
                .device_triple = options.device_triple,
                .max_packet_size0 = max_psize0,
                .vendor = .from(vendor.id),
                .product = .from(product.id),
                .bcd_device = options.bcd_device,
                .manufacturer_s = manufacturer_s,
                .product_s = product_s,
                .serial_s = serial_s,
                .num_configurations = Configurations.len,
            };

            var configs: @Tuple(Configurations) = undefined;
            for (0..Configurations.len) |i|
                configs[i], strings = Configurations[i].create(options.device_capabilities, strings);

            var desc_string: []const descriptor.String = &.{.from_lang(options.language)};
            for (strings) |s|
                desc_string = desc_string ++ [1]descriptor.String{.from_str(s)};

            break :blk .{
                .device_descriptor = desc_device,
                .string_descriptors = desc_string,
                .configurations = configs,
            };
        };

        const device_descriptor = descriptor_parse_result.device_descriptor;
        const string_descriptors = descriptor_parse_result.string_descriptors;
        const configurations = descriptor_parse_result.configurations;

        const config_descriptor = configurations[0].Descriptor{};
        const endpoint2handler = configurations[0].EndpointHandlers{};

        const SuspendPhase = enum { awake, suspended, waking };

        /// The longest data stage of a control write that any driver takes: the largest
        /// `class_data_len` among the drivers that declare `class_data`, 0 without one.
        const control_out_max = blk: {
            var max: usize = 0;
            for (@typeInfo(configurations[0].RuntimeData).@"struct".field_types) |Driver| {
                const takes_data = @hasDecl(Driver, "class_data");
                if (takes_data != @hasDecl(Driver, "class_data_len")) @compileError(
                    "USB driver " ++ @typeName(Driver) ++
                        " must declare `class_data` and `class_data_len` together (see `DeviceController`)",
                );
                if (takes_data) max = @max(max, Driver.class_data_len);
            }
            break :blk max;
        };

        /// The scopes the control path logs in, each with the least verbose level it logs
        /// at on the normal path: this controller's own, then the `log_path` of each bound
        /// driver that declares one. A port whose control path must not log (the WCH USBD
        /// placement rule) checks that every level here is compiled out.
        pub const log_paths: []const std.log.ScopeLevel = blk: {
            var paths: []const std.log.ScopeLevel = &.{ctrl_log_path};
            for (@typeInfo(configurations[0].RuntimeData).@"struct".field_types) |Driver| {
                if (@hasDecl(Driver, "log_path")) paths = paths ++ .{@as(std.log.ScopeLevel, Driver.log_path)};
            }
            break :blk paths;
        };

        /// A pending SET_ADDRESS takes effect after status completes at the old address.
        new_address: ?u7,
        /// 0 - no config set
        cfg_num: u16,
        /// Advances at every accepted configuration selection or retirement
        /// (`get_configuration_generation`).
        configuration_generation: u32 = 0,
        /// A bus reset revoked the configuration during SETUP dispatch. Drivers are hidden
        /// until the port's reset branch retires them through `on_bus_reset`.
        revoked: bool = false,
        remote_wakeup_enabled: bool = false,
        suspend_phase: SuspendPhase = .awake,
        in_suspend_callback: bool = false,
        /// Ep0 data waiting to be sent
        tx_slice: ?[]const u8,
        /// A full final packet short of wLength needs a terminating zero-length packet.
        tx_zlp: bool,
        /// Driver state
        driver_data: ?configurations[0].RuntimeData,
        /// Additional driver allocations (size is comptime-known)
        driver_alloc: configurations[0].DriverAlloc,

        /// Pending control write, its received length, and its bounded data buffer.
        rx_setup: ?types.SetupPacket,
        rx_len: usize,
        /// The accepting driver has no `class_data`; receive without storing the data.
        rx_discard: bool,
        rx_data: [control_out_max]u8,

        /// Initial values
        pub const init: @This() = .{
            .new_address = null,
            .cfg_num = 0,
            .tx_slice = null,
            .tx_zlp = false,
            .rx_setup = null,
            .rx_len = 0,
            .rx_discard = false,
            .rx_data = undefined,
            .driver_data = null,
            .driver_alloc = configurations[0].initial_driver_alloc(),
        };

        /// Returns a pointer to the drivers
        /// or null in case host has not yet configured the device.
        pub fn drivers(self: *@This()) ?*configurations[0].RuntimeData {
            assert(!self.in_suspend_callback);
            if (self.revoked) return null;
            return if (self.driver_data) |*ret| ret else null;
        }

        /// Identity of the current configuration lifetime. It changes at every accepted
        /// SET_CONFIGURATION (the same value included), bus reset and detach. A revocation
        /// returned from a class request (`revoke_configuration`) acts at once: `Detached`
        /// changes it there, and `Unavailable` hides the drivers there but changes it only
        /// at the port's next reset branch (`on_bus_reset`). A revocation recorded only
        /// through `DeviceInterface.revoke` (from a submission, or when a port stops the
        /// function) neither hides the drivers nor changes it: both happen at that next
        /// reset branch. It stays the same across a refused SET_CONFIGURATION. Foreground callers that
        /// keep state across polls compare it, with any class session identity, after each
        /// poll and discard that state when it changed.
        pub fn get_configuration_generation(self: *const @This()) u32 {
            return self.configuration_generation;
        }

        /// Called by the device implementation when a setup request has been received.
        pub fn on_setup_req(self: *@This(), device_itf: *DeviceInterface, setup: *const types.SetupPacket) void {
            assert(!self.in_suspend_callback);
            self.on_resume(device_itf);
            log.debug("on_setup_req", .{});

            // A setup request starts a new control transfer and ends the one before it,
            // finished or not (USB 2.0, 5.5.5). What that one still had to send is dropped:
            // the host may have given up on a control read after its first packets. An address
            // that waits for its status packet is dropped with it: the host did not take that
            // packet and still talks to the address the device has.
            // And so is a control write whose data had not all arrived.
            self.cancel_control_transfer();

            // A SETUP superseded before dispatch is not handled, and the answer of a
            // handler is used only while its SETUP is still current (USB 2.0, 8.5.3).
            if (!device_itf.ep0_current()) return;
            const ret = switch (setup.request_type.recipient) {
                .device => self.process_device_setup(device_itf, setup),
                .interface => self.process_interface_setup(device_itf, setup) catch |err| {
                    // The port stopped the function or a reset revoked the configuration
                    // inside the request. No reply, STALL or further EP0 access: the
                    // port's poll returns as soon as it sees the revoked lifetime.
                    self.revoke_configuration(device_itf, err);
                    return;
                },
                .endpoint => self.process_endpoint_setup(device_itf, setup),
                else => nak,
            };
            // The port's `ep0_current` also reports a reset latched since dispatch. A
            // request that already retired class state then gets no reply; the reset
            // branch retires that state as ordinary configuration loss.
            if (!self.control_current(device_itf)) return;
            if (ret) |data| {
                if (data.len == 0) {
                    // Receive the data before status, even if the driver leaves it unseen
                    // (USB 2.0, 8.5.3). `on_buffer` handles the following packets.
                    if (self.rx_setup != null)
                        device_itf.ep_listen(.ep0, device_descriptor.max_packet_size0)
                    else
                        device_itf.ep_ack(.ep0);
                } else {
                    const limited = data[0..@min(data.len, setup.length.native())];
                    const len = device_itf.ep_writev(.ep0, &.{limited});
                    // A zero return is ambiguous: the port may have refused the arm.
                    if (!self.control_current(device_itf)) return;
                    assert(len <= device_descriptor.max_packet_size0);
                    self.tx_slice = limited[len..];
                    // The host takes a packet shorter than the endpoint's maximum, or the
                    // last byte it asked for, as the end of the data stage (USB 2.0, 5.5.3).
                    // A reply shorter than wLength whose last packet is full gives it
                    // neither, so it is followed by a zero-length packet.
                    self.tx_zlp = limited.len < setup.length.native() and
                        limited.len % device_descriptor.max_packet_size0 == 0;
                }
            }
        }

        /// Called by the port's poll, once, for a status IN completion whose owner and
        /// handshake it can prove, with that request's state still installed: commits the
        /// address of an accepted SET_ADDRESS, zero included. It invokes no class handler
        /// and publishes no EP0 response, so the port may call it while a replacement
        /// SETUP is pending if it can prove the status completed first. Ambiguous status
        /// and status overtaken by reset or detach are retired without this call.
        pub fn on_ep0_status_in(self: *@This(), device_itf: *DeviceInterface) void {
            assert(!self.in_suspend_callback);
            if (self.new_address) |address| {
                self.new_address = null;
                device_itf.set_address(address);
            }
        }

        /// Whether the current EP0 request still owns the control pipe. An obsolete one
        /// is dropped here: the replacement SETUP, or reset, is the port's to report.
        fn control_current(self: *@This(), device_itf: *DeviceInterface) bool {
            if (device_itf.ep0_current()) return true;
            self.cancel_control_transfer();
            return false;
        }

        /// Called by the device implementation when a packet has been sent or received.
        /// A completion that arrives while no configuration is selected is dropped.
        pub fn on_buffer(self: *@This(), device_itf: *DeviceInterface, comptime ep: types.Endpoint) void {
            assert(!self.in_suspend_callback);
            log.debug("on_buffer {t} {t}", .{ ep.num, ep.dir });

            const driver = comptime configurations[0].endpoint2driver[@backingInt(ep.dir)][@backingInt(ep.num)];
            const handler = comptime @field(endpoint2handler, @tagName(ep.dir))[@backingInt(ep.num)];

            // A completion of an obsolete request advances nothing. The pending address
            // is committed only through `on_ep0_status_in`, never by a data IN
            // completion, a terminating zero-length packet included.
            if (comptime ep.num == .ep0) {
                if (!self.control_current(device_itf)) return;
            }
            // Nothing completes for a revoked configuration (`DeviceInterface.Lifetime`).
            if (!device_itf.live()) return;

            if (comptime ep == types.Endpoint.in(.ep0)) {
                if (self.tx_slice) |slice| {
                    if (slice.len > 0) {
                        const len = device_itf.ep_writev(.ep0, &.{slice});
                        if (!self.control_current(device_itf)) return;
                        self.tx_slice = slice[len..];
                    } else if (self.tx_zlp) {
                        // The last packet was full and the host expects more.
                        self.tx_zlp = false;
                        device_itf.ep_ack(.ep0);
                        if (!self.control_current(device_itf)) return;
                    } else {
                        // Otherwise, we've just finished sending tx_slice.
                        // We expect an ensuing status phase where the host
                        // sends us a zero-byte DATA packet via EP0 OUT.
                        // device_itf.ep_listen(.ep0, 0);
                        self.tx_slice = null;

                        // W could call an ACK phase callback here,
                        // but none of the drivers so far need it.
                    }
                }
            } else if (comptime ep == types.Endpoint.out(.ep0)) {
                if (self.rx_setup != null)
                    self.control_out_packet(device_itf)
                else
                    log.warn("Unhandled packet on ep0 Out", .{});
            }

            if (comptime driver.len != 0) {
                // No configuration is selected (the host deselected it, or the bus was reset)
                // but a packet armed while one was has completed. The drivers that owned it
                // are gone, so there is nobody to tell.
                if (self.driver_data) |*data|
                    handler(&@field(data, driver), ep.num)
                else
                    log.debug("{t} {t}: completion without a configuration, dropped", .{ ep.num, ep.dir });
            }
        }

        /// A class request ended with its endpoints revoked (`DeviceInterface.RetireError`).
        /// Both outcomes hide the drivers from foreground at once. `Unavailable` leaves the
        /// runtime for the port's next reset branch, which retires it and changes the
        /// configuration identity through `on_bus_reset`. `Detached` retires it here in
        /// software only, with no `ep_close_all` or class callback, and changes the
        /// identity now: the port has stopped the hardware and owns its restart.
        fn revoke_configuration(self: *@This(), device_itf: *DeviceInterface, err: DeviceInterface.RetireError) void {
            self.cancel_control_transfer();
            switch (err) {
                error.Unavailable => self.revoked = true,
                error.Detached => {
                    self.configuration_generation +%= 1;
                    self.revoked = false;
                    self.driver_data = null;
                    self.cfg_num = 0;
                    self.remote_wakeup_enabled = false;
                    device_itf.halted = .{};
                    device_itf.opened = .{};
                    device_itf.isochronous = .{};
                },
            }
        }

        fn cancel_control_transfer(self: *@This()) void {
            self.new_address = null;
            self.tx_slice = null;
            self.tx_zlp = false;
            self.rx_setup = null;
            self.rx_len = 0;
            self.rx_discard = false;
        }

        /// Called by the device implementation on bus reset.
        pub fn on_bus_reset(self: *@This(), device_itf: *DeviceInterface) void {
            assert(!self.in_suspend_callback);
            self.on_resume(device_itf);
            log.debug("on_bus_reset", .{});

            self.revoked = false;
            self.process_set_config(device_itf, 0);
            // The reset ends the revoked lifetime, and a fresh one starts with it.
            device_itf.lifetime = .live;

            // Driver allocations outlive each configuration, including across detach.
            self.cancel_control_transfer();
            self.remote_wakeup_enabled = false;
        }

        /// Called by the port when the bus enters suspend.
        pub fn on_suspend(self: *@This(), _: *DeviceInterface) void {
            assert(!self.in_suspend_callback);
            if (self.suspend_phase != .awake) return;
            self.suspend_phase = .suspended;
            if (options.on_suspend) |callback| self.run_suspend_callback(callback);
        }

        /// Called by the port when the bus resumes.
        pub fn on_resume(self: *@This(), _: *DeviceInterface) void {
            assert(!self.in_suspend_callback);
            if (self.suspend_phase == .awake) return;
            self.suspend_phase = .awake;
            if (options.on_resume) |callback| self.run_suspend_callback(callback);
        }

        fn run_suspend_callback(self: *@This(), callback: *const fn () void) void {
            self.in_suspend_callback = true;
            defer self.in_suspend_callback = false;
            callback();
        }

        /// True until the bus resumes, including while a remote wakeup is in progress.
        pub fn suspended(self: *const @This()) bool {
            assert(!self.in_suspend_callback);
            return self.suspend_phase != .awake;
        }

        /// Start a device-initiated remote wakeup. Serialize this call with the port's poll.
        pub fn remote_wakeup(self: *@This(), device_itf: *DeviceInterface) RemoteWakeupError!void {
            assert(!self.in_suspend_callback);
            if (self.suspend_phase == .awake) return error.NotSuspended;
            if (device_itf.vtable.signal_resume == null) return error.NotSupported;
            if (self.cfg_num == 0) return error.NotConfigured;
            if (!self.remote_wakeup_enabled) return error.NotEnabledByHost;
            try device_itf.signal_resume();
            self.suspend_phase = .waking;
        }

        // Utility functions

        fn process_device_setup(self: *@This(), device_itf: *DeviceInterface, setup: *const types.SetupPacket) ?[]const u8 {
            switch (setup.request_type.type) {
                .standard => {
                    const request: types.SetupRequest = @fromBackingInt(setup.request);
                    log.debug("Device setup: {any}", .{request});
                    switch (request) {
                        .get_status => {
                            const attr = config_descriptor.first.attributes;
                            const disabled: types.DeviceStatus = comptime .create(attr.self_powered, false);
                            const enabled: types.DeviceStatus = comptime .create(attr.self_powered, true);
                            return if (self.remote_wakeup_enabled) std.mem.asBytes(&enabled) else std.mem.asBytes(&disabled);
                        },
                        .set_address => {
                            // USB 2.0 §9.4.6: SET_ADDRESS is an OUT request with no data stage.
                            if (setup.request_type.direction != .out or setup.index.native() != 0 or
                                setup.length.native() != 0) return nak;
                            self.new_address = std.math.cast(u7, setup.value.native()) orelse return nak;
                        },
                        .set_configuration => {
                            const value = setup.value.native();
                            if (value != 0 and value != config_descriptor.first.configuration_value) return nak;
                            self.process_set_config(device_itf, value);
                        },
                        // One byte: bConfigurationValue of the selected configuration, or 0
                        // while there is none (USB 2.0, 9.4.2).
                        .get_configuration => return if (self.cfg_num == 0)
                            &.{0}
                        else
                            std.mem.asBytes(&config_descriptor.first.configuration_value),
                        .get_descriptor => return get_descriptor(setup.value.native()),
                        .set_feature, .clear_feature => {
                            if (setup.value.native() != @backingInt(types.FeatureSelector.DeviceRemoteWakeup) or
                                !config_descriptor.first.attributes.can_remote_wakeup or
                                setup.request_type.direction != .out or setup.index.native() != 0 or
                                setup.length.native() != 0) return nak;
                            self.remote_wakeup_enabled = request == .set_feature;
                        },
                        else => {
                            log.warn("Unsupported standard request: {}", .{setup.request});
                            return nak;
                        },
                    }
                    return ack;
                },
                else => |t| {
                    log.warn("Unhandled device setup request: {any}", .{t});
                    return nak;
                },
            }
        }

        fn process_endpoint_setup(self: *@This(), device_itf: *DeviceInterface, setup: *const types.SetupPacket) ?[]const u8 {
            const index = setup.index.native();
            if (setup.request_type.type != .standard or index & ~@as(u16, 0x8f) != 0) return nak;
            const ep: types.Endpoint = @bitCast(@as(u8, @truncate(index)));
            if (ep.num != .ep0 and (self.cfg_num == 0 or !device_itf.opened.contains(ep))) return nak;

            const request: types.SetupRequest = @fromBackingInt(setup.request);
            switch (request) {
                .get_status => {
                    if (setup.request_type.direction != .in or setup.value.native() != 0 or
                        setup.length.native() != 2) return nak;
                    return if (ep.num != .ep0 and device_itf.halted.contains(ep)) &.{ 1, 0 } else &.{ 0, 0 };
                },
                .set_feature, .clear_feature => {
                    if (setup.request_type.direction != .out or setup.length.native() != 0 or
                        setup.value.native() != @backingInt(types.FeatureSelector.EndpointHalt)) return nak;
                    const stalled = request == .set_feature;
                    if (ep.num == .ep0) return if (stalled) nak else ack;
                    if (!stalled and ep.dir == .out) {
                        self.clear_out_halt(device_itf, ep) catch return nak;
                    } else {
                        device_itf.set_halt(ep, if (stalled) .set else .clear) catch return nak;
                    }
                    return ack;
                },
                else => return nak,
            }
        }

        fn clear_out_halt(self: *@This(), device_itf: *DeviceInterface, ep: types.Endpoint) DeviceInterface.StallError!void {
            if (self.driver_data) |*data| {
                switch (ep.num) {
                    inline else => |num| {
                        const drv = comptime configurations[0].endpoint2driver[@backingInt(types.Dir.out)][@backingInt(num)];
                        if (comptime drv.len != 0) {
                            const Driver = @FieldType(configurations[0].RuntimeData, drv);
                            if (comptime @hasDecl(Driver, "on_out_endpoint_reset")) {
                                try device_itf.set_halt(ep, .clear_and_retire_out);
                                @field(data, drv).on_out_endpoint_reset(num);
                                return;
                            }
                        }
                    },
                }
            }
            try device_itf.set_halt(ep, .clear);
        }

        fn process_interface_setup(self: *@This(), device_itf: *DeviceInterface, setup: *const types.SetupPacket) DeviceInterface.RetireError!?[]const u8 {
            const itf_num: u8 = @truncate(setup.index.native());
            switch (itf_num) {
                inline else => |itf| if (comptime itf < configurations[0].interface2driver.len) {
                    const drv = configurations[0].interface2driver[itf];
                    if (self.driver_data) |*data| {
                        const Driver = @FieldType(configurations[0].RuntimeData, drv);
                        // A driver whose request can retire endpoints returns an error
                        // union (`DeviceInterface.RetireError`).
                        const raw = @field(data, drv).class_request(setup);
                        const ret = if (comptime @typeInfo(@TypeOf(raw)) == .error_union) try raw else raw;
                        // Accepted control writes need a data stage before status, whether
                        // the driver takes the data or leaves it to be discarded.
                        const accepted = if (ret) |reply| reply.len == 0 else false;
                        if (accepted and device_itf.vtable.control_out_data and
                            setup.request_type.direction == .out and setup.length.native() != 0)
                        {
                            if (comptime @hasDecl(Driver, "class_data")) {
                                // More than the driver has room for is refused.
                                if (setup.length.native() > Driver.class_data_len) return nak;
                            }
                            self.rx_setup = setup.*;
                            self.rx_len = 0;
                            self.rx_discard = !@hasDecl(Driver, "class_data");
                        }
                        return ret;
                    }
                    // A host may address an interface before it selects a configuration, or
                    // after it deselected it. There is no interface then.
                    log.debug("Request for interface {} without a configuration", .{itf_num});
                    return nak;
                } else {
                    log.warn("Interface index ({}) out of range ({})", .{ itf_num, configurations[0].interface2driver.len });
                    return nak;
                },
            }
        }

        /// A packet of the data stage of the control write in `rx_setup` has arrived. With
        /// the last one the driver is given the data and decides the answer, or the data
        /// is discarded for a driver without `class_data`. Accepted, the request gets its
        /// status stage, and refused it is left for the device to stall.
        ///
        /// The data stage ends with the last byte of wLength or with a packet shorter than
        /// the endpoint's maximum (USB 2.0, 5.5.3). A host that sends more than wLength
        /// announced is refused without a word to the driver.
        fn control_out_packet(self: *@This(), device_itf: *DeviceInterface) void {
            const setup = self.rx_setup.?;
            const wanted: usize = setup.length.native();
            var packet: [device_descriptor.max_packet_size0]u8 = undefined;
            const len = device_itf.ep_readv(.ep0, &.{&packet});
            // A read cancelled by a replacement is not a zero-length packet.
            if (!self.control_current(device_itf)) return;
            if (len > wanted - self.rx_len) {
                log.warn("Control write: more data than wLength ({})", .{wanted});
                self.rx_setup = null;
                return;
            }
            if (!self.rx_discard)
                @memcpy(self.rx_data[self.rx_len..][0..len], packet[0..len]);
            self.rx_len += len;
            if (self.rx_len < wanted and len == packet.len) {
                device_itf.ep_listen(.ep0, device_descriptor.max_packet_size0);
                return;
            }
            self.rx_setup = null;
            const accepted = self.rx_discard or
                self.control_out_deliver(&setup, self.rx_data[0..self.rx_len]);
            if (!self.control_current(device_itf)) return;
            if (accepted) device_itf.ep_ack(.ep0);
        }

        /// Hands the data stage of a control write to the driver of the interface the
        /// request names. Returns whether the driver accepted it.
        fn control_out_deliver(self: *@This(), setup: *const types.SetupPacket, data: []const u8) bool {
            const itf_num: u8 = @truncate(setup.index.native());
            switch (itf_num) {
                inline else => |itf| if (comptime itf < configurations[0].interface2driver.len) {
                    const drv = configurations[0].interface2driver[itf];
                    const Driver = @FieldType(configurations[0].RuntimeData, drv);
                    if (comptime @hasDecl(Driver, "class_data")) {
                        if (self.driver_data) |*drivers_now|
                            return @field(drivers_now, drv).class_data(setup, data);
                    }
                    return false;
                } else return false,
            }
        }

        // Return the appropriate descriptor type as determined by the top 8 bits of the value.
        fn get_descriptor(value: u16) ?[]const u8 {
            const asBytes = std.mem.asBytes;
            const desc_type: descriptor.Type = @fromBackingInt(@intCast(value >> 8));
            const desc_idx: u8 = @truncate(value);
            log.debug("Request for {any} descriptor {}", .{ desc_type, desc_idx });
            return switch (desc_type) {
                .device => asBytes(&device_descriptor),
                // It describes the other speed. A device that has only full speed refuses the request
                // (USB 2.0, 9.6.2).
                .device_qualifier => if (comptime options.device_capabilities.supports_high_speed())
                    asBytes(comptime &device_descriptor.qualifier())
                else
                    nak,
                .configuration => asBytes(&config_descriptor),
                .string => if (options.runtime_serial != null and desc_idx == device_descriptor.serial_s)
                    options.runtime_serial.?().data
                else if (desc_idx < string_descriptors.len)
                    string_descriptors[desc_idx].data
                else {
                    log.warn(
                        "Descriptor index ({}) out of range ({})",
                        .{ desc_idx, string_descriptors.len },
                    );
                    return nak;
                },
                else => nak,
            };
        }

        fn process_set_config(self: *@This(), device_itf: *DeviceInterface, cfg_num: u16) void {
            // A request for the configuration that is already selected is carried out like any
            // other. The host puts its data toggles back at DATA0 whenever it sends
            // SET_CONFIGURATION (USB 2.0, 9.1.1.5 and 9.4.7), same value or not, and on the
            // device's side that happens in `ep_open`. The drivers start over with their
            // endpoints, as they do after any other SET_CONFIGURATION.

            if (self.driver_data) |*data_old| {
                device_itf.ep_close_all();
                configurations[0].deinit(device_itf, data_old);
            }

            device_itf.halted = .{};
            device_itf.opened = .{};
            device_itf.isochronous = .{};
            self.cfg_num = cfg_num;
            self.configuration_generation +%= 1;
            if (cfg_num == 0)
                self.driver_data = null
            else {
                // We support just one config for now so ignore config index
                self.driver_data = @as(configurations[0].RuntimeData, undefined);
                device_itf.configuring = true;
                defer device_itf.configuring = false;
                configurations[0].init(device_itf, &self.driver_data.?, &self.driver_alloc, config_descriptor);
            }
        }
    };

    if (Controller.config_descriptor.first.attributes.can_remote_wakeup and
        !options.device_capabilities.supports_remote_wakeup)
        @compileError("USB configuration advertises remote wakeup on an unsupported device");

    return Controller;
}

fn dedup_string(
    comptime strings: []const []const u8,
    comptime new: []const u8,
) struct { []const []const u8, u8 } {
    if (new.len == 0)
        return .{ strings, 0 };
    // deduplicate
    for (strings, 1..) |s, i| {
        if (std.mem.eql(u8, s, new))
            return .{ strings, i };
    }
    const new_strings = strings ++ .{new};
    return .{ new_strings, @intCast(new_strings.len) };
}

/// A device for the tests below: it counts what the controller and the drivers ask of it and
/// takes up to `packet_size` bytes of each write.
const TestDevice = struct {
    interface: DeviceInterface = .{ .vtable = &vtable },
    opened: usize = 0,
    closed: usize = 0,
    data_armed: bool = false,
    stalled: DeviceInterface.EndpointSet = .{},
    stall_calls: usize = 0,
    resume_calls: usize = 0,
    signal_error: ?RemoteWakeupError = null,
    stall_error: ?DeviceInterface.StallError = null,
    last_stall_ep: ?types.Endpoint = null,
    record_endpoint_calls: bool = false,
    endpoint_calls: [32]u8 = undefined,
    endpoint_calls_len: usize = 0,

    control: ControlRequest = .{},
    listened: usize = 0,
    read_calls: usize = 0,
    last_listened_len: types.PacketLength = 0,
    now_us: u64 = 0,
    written: usize = 0,
    /// The most an endpoint takes in one write, and what the last write was given credit for.
    packet_size: types.PacketLength = 64,
    last_written_len: types.PacketLength = 0,
    /// The bytes of the last write, as far as it was given credit for them.
    last_written_data: [512]u8 = @splat(0),
    /// The address of the last `set_address`, if there was one.
    address: ?u7 = null,
    /// What the next `ep_readv` returns: the packet the host sent.
    rx_packet: []const u8 = "",
    pending_out: ?types.Endpoint = null,
    /// What `ep0_current` answers, and the calls that make the request obsolete.
    current: bool = true,
    cancel_on_read: bool = false,
    cancel_on_open: bool = false,
    /// `ep_retire` calls, the call that fails with `retire_error`, and whether a retirement
    /// leaves the request superseded by a reset latched after it.
    retire_calls: usize = 0,
    retire_fail_call: usize = 0,
    retire_error: ?DeviceInterface.RetireError = null,
    reset_after_retire: bool = false,

    fn record(dev: *TestDevice, event: u8) void {
        if (!dev.record_endpoint_calls) return;
        dev.endpoint_calls[dev.endpoint_calls_len] = event;
        dev.endpoint_calls_len += 1;
    }

    const vtable: DeviceInterface.VTable = .{
        .ep_writev = ep_writev,
        .ep_readv = ep_readv,
        .ep_listen = ep_listen,
        .ep_open = ep_open,
        .ep_close_all = ep_close_all,
        .ep_retire = ep_retire,
        .set_address = set_address,
        .ep0_current = ep0_current,
    };

    /// The same device, handing the data stage of a control write to the controller.
    const vtable_control_out: DeviceInterface.VTable = .{
        .ep_writev = ep_writev,
        .ep_readv = ep_readv,
        .ep_listen = ep_listen,
        .ep_open = ep_open,
        .ep_close_all = ep_close_all,
        .ep_retire = ep_retire,
        .set_address = set_address,
        .control_out_data = true,
        .ep0_current = ep0_current,
    };

    const vtable_halt: DeviceInterface.VTable = blk: {
        var table = vtable_control_out;
        table.ep_set_stall = ep_set_stall;
        break :blk table;
    };

    fn read_time_us(itf: *const DeviceInterface) u64 {
        const dev: *const TestDevice = @fieldParentPtr("interface", itf);
        return dev.now_us;
    }

    const vtable_wakeup: DeviceInterface.VTable = blk: {
        var table = vtable_control_out;
        table.signal_resume = signal_resume;
        break :blk table;
    };

    fn signal_resume(itf: *DeviceInterface) RemoteWakeupError!void {
        const dev = from(itf);
        dev.resume_calls += 1;
        if (dev.signal_error) |err| return err;
    }

    fn from(itf: *DeviceInterface) *TestDevice {
        return @fieldParentPtr("interface", itf);
    }

    fn ep0_current(itf: *DeviceInterface) bool {
        return from(itf).current;
    }

    fn ep_writev(itf: *DeviceInterface, ep_num: types.Endpoint.Num, data: []const []const u8) types.PacketLength {
        const dev = from(itf);
        if (ep_num == .ep0) dev.control.reply();
        dev.written += 1;
        var len: usize = 0;
        for (data) |chunk| {
            for (chunk) |byte| {
                if (len < dev.packet_size and len < dev.last_written_data.len)
                    dev.last_written_data[len] = byte;
                len += 1;
            }
        }
        dev.last_written_len = @intCast(@min(len, dev.packet_size));
        return dev.last_written_len;
    }

    fn ep_readv(itf: *DeviceInterface, _: types.Endpoint.Num, data: []const []u8) types.PacketLength {
        const dev = from(itf);
        dev.read_calls += 1;
        if (dev.cancel_on_read) {
            dev.current = false;
            return 0;
        }
        var rest = dev.rx_packet;
        for (data) |dst| {
            const len = @min(dst.len, rest.len);
            @memcpy(dst[0..len], rest[0..len]);
            rest = rest[len..];
        }
        return @intCast(dev.rx_packet.len - rest.len);
    }

    fn ep_listen(itf: *DeviceInterface, ep_num: types.Endpoint.Num, len: types.PacketLength) void {
        if (ep_num == .ep0) from(itf).control.listen();
        if (ep_num != .ep0) {
            from(itf).record('l');
            from(itf).data_armed = true;
        }
        from(itf).listened += 1;
        from(itf).last_listened_len = len;
    }

    fn ep_open(itf: *DeviceInterface, desc: *const descriptor.Endpoint) void {
        const dev = from(itf);
        dev.record('o');
        dev.opened += 1;
        if (dev.cancel_on_open) dev.current = false;
        dev.stalled.set(desc.endpoint, false);
    }

    fn ep_close_all(itf: *DeviceInterface) void {
        from(itf).record('c');
        from(itf).closed += 1;
        from(itf).data_armed = false;
        from(itf).stalled = .{};
    }

    fn ep_set_stall(itf: *DeviceInterface, ep: types.Endpoint, action: DeviceInterface.StallAction) DeviceInterface.StallError!void {
        const dev = from(itf);
        dev.record('s');
        dev.stall_calls += 1;
        dev.last_stall_ep = ep;
        if (dev.stall_error) |err| return err;
        if (action == .clear_and_retire_out and dev.pending_out == ep) dev.pending_out = null;
        dev.stalled.set(ep, action == .set);
    }

    fn set_address(itf: *DeviceInterface, address: u7) void {
        from(itf).address = address;
    }

    fn ep_retire(itf: *DeviceInterface, ep: types.Endpoint, _: ?types.PacketLength) DeviceInterface.RetireError!void {
        const dev = from(itf);
        dev.record('r');
        dev.retire_calls += 1;
        if (dev.retire_calls == dev.retire_fail_call) return dev.retire_error.?;
        if (ep.dir == .out) dev.data_armed = true;
        if (dev.reset_after_retire) dev.current = false;
    }
};

fn test_options() Options {
    return .{
        .bcd_usb = .v2_00,
        .device_triple = .unspecified,
        .vendor = .{ .id = 0x1209, .str = "MicroZig" },
        .product = .{ .id = 0x0001, .str = "test" },
        .bcd_device = .v1_00,
        .serial = "0",
        .device_capabilities = .{ .max_packet_size0 = 64, .max_packet_size = 64 },
    };
}

fn test_configuration(driver_config: anytype) type {
    return Configuration(.{
        .attributes = .{ .self_powered = false },
        .max_current_ma = 50,
    }, driver_config);
}

fn test_set_configuration(value: u16) types.SetupPacket {
    return .{
        .request_type = .{ .recipient = .device, .type = .standard, .direction = .out },
        .request = @backingInt(types.SetupRequest.set_configuration),
        .value = .from(value),
        .index = .from(0),
        .length = .from(0),
    };
}

test "the controller configures the echo example driver" {
    inline for (.{ 64, 512 }) |max_packet_size| {
        const options = comptime blk: {
            var opts = test_options();
            opts.device_capabilities.max_packet_size = max_packet_size;
            break :blk opts;
        };
        const Controller = DeviceController(options, &.{test_configuration(.{ .echo = drivers.EchoExample{} })});
        var dev: TestDevice = .{ .packet_size = max_packet_size };
        var ctl: Controller = .init;

        ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
        try std.testing.expect(ctl.drivers() != null);
        try std.testing.expectEqual(2, dev.opened);
        try std.testing.expectEqual(1, dev.listened);
        try std.testing.expectEqual(max_packet_size, dev.last_listened_len);

        // Echo the entire first packet, before any IN completion has happened.
        var packet: [max_packet_size]u8 = undefined;
        for (&packet, 0..) |*byte, i| byte.* = @truncate(i);
        dev.rx_packet = &packet;
        const echo = Controller.config_descriptor.drv.echo;
        const before_echo = dev.written;
        ctl.on_buffer(&dev.interface, comptime echo.ep_out.endpoint);
        try std.testing.expectEqual(before_echo + 1, dev.written);
        try std.testing.expectEqualSlices(u8, &packet, dev.last_written_data[0..dev.last_written_len]);
        try std.testing.expectEqual(2, dev.listened);
        try std.testing.expectEqual(max_packet_size, dev.last_listened_len);
    }
}

test "only a high-speed device has a device qualifier descriptor" {
    inline for (.{ .{ 64, null }, .{ 512, &[_]u8{ 10, 6, 0x00, 0x02, 0, 0, 0, 64, 1, 0 } } }) |case| {
        const max_packet_size, const reply: ?[]const u8 = case;
        const options = comptime blk: {
            var opts = test_options();
            opts.device_capabilities.max_packet_size = max_packet_size;
            break :blk opts;
        };
        const Controller = DeviceController(options, &.{test_configuration(.{ .echo = drivers.EchoExample{} })});
        var dev: TestDevice = .{ .packet_size = max_packet_size };
        var ctl: Controller = .init;
        try expect_setup_reply(&ctl, &dev, test_get_descriptor(0x0600, 10), reply);
    }
}

test "completions and interface requests without a configuration reach no driver" {
    const Controller = DeviceController(
        test_options(),
        &.{test_configuration(.{ .serial = drivers.CDC{} })},
    );
    var dev: TestDevice = .{};
    var ctl: Controller = .init;
    const cdc = Controller.config_descriptor.drv.serial;
    const get_line_coding: types.SetupPacket = .{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .in },
        .request = @backingInt(drivers.CDC.ManagementRequestType.GetLineCoding),
        .value = .from(0),
        .index = .from(cdc.itf_notifi.interface_number),
        .length = .from(7),
    };

    // Before the host selects a configuration.
    ctl.on_setup_req(&dev.interface, &get_line_coding);
    try std.testing.expectEqual(0, dev.written);

    // Configured: the request is answered. (Each SET_CONFIGURATION status is one write too.)
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    try std.testing.expectEqual(1, dev.written);
    ctl.on_setup_req(&dev.interface, &get_line_coding);
    try std.testing.expectEqual(2, dev.written);

    // The host deselects the configuration while packets are still armed on the driver's
    // endpoints. They complete afterwards.
    ctl.on_setup_req(&dev.interface, &test_set_configuration(0));
    try std.testing.expect(ctl.drivers() == null);
    try std.testing.expectEqual(3, dev.written);
    const listened = dev.listened;
    ctl.on_buffer(&dev.interface, comptime cdc.ep_out.endpoint);
    ctl.on_buffer(&dev.interface, comptime cdc.ep_in.endpoint);
    ctl.on_buffer(&dev.interface, comptime cdc.ep_notifi.endpoint);
    ctl.on_setup_req(&dev.interface, &get_line_coding);
    try std.testing.expectEqual(3, dev.written);
    try std.testing.expectEqual(listened, dev.listened);

    // And the same after a bus reset.
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    ctl.on_bus_reset(&dev.interface);
    ctl.on_buffer(&dev.interface, comptime cdc.ep_in.endpoint);
    try std.testing.expect(ctl.drivers() == null);
}

test "the serial number can come from a function" {
    const Serial = struct {
        var data = descriptor.String.encode_ascii(4, "0000");
        fn get() descriptor.String {
            return .{ .data = &data };
        }
    };
    const options = comptime blk: {
        var options = test_options();
        options.serial = "";
        options.runtime_serial = &Serial.get;
        break :blk options;
    };
    // An unnamed interface after it still has no string.
    const Controller = DeviceController(options, &.{test_configuration(.{ .echo = drivers.EchoExample{ .itf_string = "" } })});
    const serial_s = Controller.device_descriptor.serial_s;
    try std.testing.expect(serial_s != 0);
    try std.testing.expect(serial_s != Controller.device_descriptor.manufacturer_s);
    try std.testing.expect(serial_s != Controller.device_descriptor.product_s);
    try std.testing.expectEqual(0, Controller.config_descriptor.drv.echo.itf.interface_s);

    var dev: TestDevice = .{};
    var ctl: Controller = .init;
    Serial.data = descriptor.String.encode_ascii(4, "1A2B");
    ctl.on_setup_req(&dev.interface, &test_get_descriptor(0x0300 | @as(u16, serial_s), 255));
    try std.testing.expectEqualSlices(u8, "\x0a\x031\x00A\x002\x00B\x00", dev.last_written_data[0..dev.last_written_len]);
    ctl.on_setup_req(&dev.interface, &test_get_descriptor(0x0300 | @as(u16, Controller.device_descriptor.product_s), 255));
    try std.testing.expectEqualSlices(u8, "\x0a\x03t\x00e\x00s\x00t\x00", dev.last_written_data[0..dev.last_written_len]);
}

fn test_get_descriptor(value: u16, length: u16) types.SetupPacket {
    return .{
        .request_type = .{ .recipient = .device, .type = .standard, .direction = .in },
        .request = @backingInt(types.SetupRequest.get_descriptor),
        .value = .from(value),
        .index = .from(0),
        .length = .from(length),
    };
}

test "a new setup request drops the rest of an abandoned control read" {
    const Controller = DeviceController(
        test_options(),
        &.{test_configuration(.{ .serial = drivers.CDC{} })},
    );
    var dev: TestDevice = .{};
    var ctl: Controller = .init;

    // The first packet of the configuration descriptor, which is longer than one packet.
    // The rest waits for the packet to complete.
    try std.testing.expect(@sizeOf(@TypeOf(Controller.config_descriptor)) > 64);
    ctl.on_setup_req(&dev.interface, &test_get_descriptor(0x0200, 255));
    try std.testing.expectEqual(1, dev.written);

    // The host gives up on the transfer and sends a request without a data stage.
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    try std.testing.expectEqual(2, dev.written);

    // Its status packet completes. Nothing more may be written to EP0.
    ctl.on_buffer(&dev.interface, comptime types.Endpoint.in(.ep0));
    try std.testing.expectEqual(2, dev.written);
}

test "a new setup request drops an address whose status packet the host never took" {
    const Controller = DeviceController(
        test_options(),
        &.{test_configuration(.{ .echo = drivers.EchoExample{ .itf_string = "echo" } })},
    );
    const ep0_in = comptime types.Endpoint.in(.ep0);
    const set_address: types.SetupPacket = .{
        .request_type = .{ .recipient = .device, .type = .standard, .direction = .out },
        .request = @backingInt(types.SetupRequest.set_address),
        .value = .from(5),
        .index = .from(0),
        .length = .from(0),
    };

    // The address takes effect when the status packet completes, not before.
    {
        var dev: TestDevice = .{};
        var ctl: Controller = .init;
        ctl.on_setup_req(&dev.interface, &set_address);
        try std.testing.expectEqual(1, dev.written);
        try std.testing.expectEqual(null, dev.address);
        ctl.on_ep0_status_in(&dev.interface);
        try std.testing.expectEqual(5, dev.address);
    }

    // The host never takes the status packet and sends its next request to the address the
    // device still has. When a packet of that request completes, the address must not change.
    {
        var dev: TestDevice = .{};
        var ctl: Controller = .init;
        ctl.on_setup_req(&dev.interface, &set_address);
        ctl.on_setup_req(&dev.interface, &test_get_descriptor(0x0100, 18));
        try std.testing.expectEqual(2, dev.written);
        ctl.on_buffer(&dev.interface, ep0_in);
        ctl.on_ep0_status_in(&dev.interface);
        try std.testing.expectEqual(null, dev.address);
    }
}

test "SET_ADDRESS zero takes effect after its status packet" {
    const Controller = DeviceController(test_options(), &.{test_configuration(.{ .serial = drivers.CDC{} })});
    var dev: TestDevice = .{ .address = 5 };
    var ctl: Controller = .init;
    const setup: types.SetupPacket = .{
        .request_type = .{ .recipient = .device, .type = .standard, .direction = .out },
        .request = @backingInt(types.SetupRequest.set_address),
        .value = .from(0),
        .index = .from(0),
        .length = .from(0),
    };
    dev.control.setup(&setup);
    ctl.on_setup_req(&dev.interface, &setup);
    try std.testing.expectEqual(1, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);
    try std.testing.expectEqual(5, dev.address);
    ctl.on_ep0_status_in(&dev.interface);
    try std.testing.expectEqual(0, dev.address);
}

test "malformed SET_ADDRESS stalls without changing a nonzero address" {
    const Controller = DeviceController(test_options(), &.{test_configuration(.{ .serial = drivers.CDC{} })});
    var dev: TestDevice = .{ .address = 5 };
    var ctl: Controller = .init;
    const cases: []const struct { direction: types.Dir = .out, value: u16 = 0, index: u16 = 0, length: u16 = 0 } = &.{
        .{ .direction = .in, .length = 1 },
        .{ .direction = .in },
        .{ .index = 1 },
        .{ .length = 1 },
        .{ .value = 128 },
    };
    for (cases) |case| {
        const setup: types.SetupPacket = .{
            .request_type = .{ .recipient = .device, .type = .standard, .direction = case.direction },
            .request = @backingInt(types.SetupRequest.set_address),
            .value = .from(case.value),
            .index = .from(case.index),
            .length = .from(case.length),
        };
        dev.control.setup(&setup);
        ctl.on_setup_req(&dev.interface, &setup);
        try std.testing.expect(dev.control.needs_stall());
        // A stray EP0 IN completion must have no pending address to apply.
        ctl.on_buffer(&dev.interface, .in(.ep0));
        try std.testing.expectEqual(5, dev.address);
    }
}

test "a control read that ends on a packet boundary short of wLength ends with a zero-length packet" {
    // EP0 packets of 8 bytes, and a product string of three characters: its descriptor is
    // exactly 8 bytes (2 of header, 2 per UTF-16 code unit).
    const cfg = comptime blk: {
        var c = test_options();
        c.device_capabilities.max_packet_size0 = 8;
        c.device_capabilities.max_packet_size = 8;
        c.product.?.str = "abc";
        break :blk c;
    };
    const Controller = DeviceController(cfg, &.{test_configuration(.{ .echo = drivers.EchoExample{ .itf_string = "echo" } })});
    const product_string = 0x0300 | @as(u16, Controller.device_descriptor.product_s);
    const ep0_in = comptime types.Endpoint.in(.ep0);
    try std.testing.expectEqual(8, Controller.device_descriptor.max_packet_size0);
    try std.testing.expectEqual(8, Controller.string_descriptors[Controller.device_descriptor.product_s].data.len);

    // The host asks for up to 255 bytes. One full packet carries the whole descriptor, and
    // only a packet shorter than that tells the host that there is no more (USB 2.0, 5.5.3).
    {
        var dev: TestDevice = .{ .packet_size = 8 };
        var ctl: Controller = .init;
        ctl.on_setup_req(&dev.interface, &test_get_descriptor(product_string, 255));
        try std.testing.expectEqual(1, dev.written);
        try std.testing.expectEqual(8, dev.last_written_len);
        ctl.on_buffer(&dev.interface, ep0_in);
        try std.testing.expectEqual(2, dev.written);
        try std.testing.expectEqual(0, dev.last_written_len);
        // The zero-length packet completes: the data stage is over.
        ctl.on_buffer(&dev.interface, ep0_in);
        try std.testing.expectEqual(2, dev.written);
    }

    // The host asks for exactly the 8 bytes: it knows the data stage ends there.
    {
        var dev: TestDevice = .{ .packet_size = 8 };
        var ctl: Controller = .init;
        ctl.on_setup_req(&dev.interface, &test_get_descriptor(product_string, 8));
        try std.testing.expectEqual(1, dev.written);
        ctl.on_buffer(&dev.interface, ep0_in);
        try std.testing.expectEqual(1, dev.written);
    }

    // The 18-byte device descriptor, cut to 16 by wLength: the host got all it asked for.
    {
        var dev: TestDevice = .{ .packet_size = 8 };
        var ctl: Controller = .init;
        ctl.on_setup_req(&dev.interface, &test_get_descriptor(0x0100, 16));
        ctl.on_buffer(&dev.interface, ep0_in);
        try std.testing.expectEqual(2, dev.written);
        try std.testing.expectEqual(8, dev.last_written_len);
        ctl.on_buffer(&dev.interface, ep0_in);
        try std.testing.expectEqual(2, dev.written);
    }

    // A reply that ends on a short packet needs nothing after it: 18 bytes are 8, 8 and 2.
    {
        var dev: TestDevice = .{ .packet_size = 8 };
        var ctl: Controller = .init;
        ctl.on_setup_req(&dev.interface, &test_get_descriptor(0x0100, 255));
        ctl.on_buffer(&dev.interface, ep0_in);
        ctl.on_buffer(&dev.interface, ep0_in);
        try std.testing.expectEqual(3, dev.written);
        try std.testing.expectEqual(2, dev.last_written_len);
        ctl.on_buffer(&dev.interface, ep0_in);
        try std.testing.expectEqual(3, dev.written);
    }
}

test "GET_CONFIGURATION returns the selected configuration, or 0 without one" {
    const Controller = DeviceController(
        test_options(),
        &.{test_configuration(.{ .echo = drivers.EchoExample{ .itf_string = "echo" } })},
    );
    const ep0_in = comptime types.Endpoint.in(.ep0);
    const get_configuration: types.SetupPacket = .{
        .request_type = .{ .recipient = .device, .type = .standard, .direction = .in },
        .request = @backingInt(types.SetupRequest.get_configuration),
        .value = .from(0),
        .index = .from(0),
        .length = .from(1),
    };
    var dev: TestDevice = .{};
    var ctl: Controller = .init;

    // What the host does to the device, and the one byte it then reads back. A request the
    // controller does not answer is stalled by the HAL, and nothing is written for it.
    const steps = [_]struct { set: ?u16, expected: u8 }{
        // Address state: no SET_CONFIGURATION yet.
        .{ .set = null, .expected = 0 },
        .{ .set = 1, .expected = 1 },
        // Back in the Address state.
        .{ .set = 0, .expected = 0 },
    };
    for (steps) |step| {
        if (step.set) |value| ctl.on_setup_req(&dev.interface, &test_set_configuration(value));
        const written = dev.written;
        ctl.on_setup_req(&dev.interface, &get_configuration);
        try std.testing.expectEqual(written + 1, dev.written);
        try std.testing.expectEqualSlices(u8, &.{step.expected}, dev.last_written_data[0..dev.last_written_len]);
        // The byte is all the host asked for: no zero-length packet follows it.
        ctl.on_buffer(&dev.interface, ep0_in);
        try std.testing.expectEqual(written + 1, dev.written);
    }
}

/// A driver for the tests below: one interface without endpoints, which takes up to 20 bytes
/// of data with request 1 and refuses data that starts with 0xFF.
const TestDataDriver = struct {
    pub const Descriptor = extern struct {
        itf: descriptor.Interface,
    };

    pub fn driver_info(_: @This(), comptime _: DeviceCapabilities, alloc: *DescriptorAllocator) DriverInfo(Descriptor) {
        return .{ .Runtime = Runtime, .descriptor = .{ .itf = .{
            .interface_number = alloc.next_itf(),
            .alternate_setting = 0,
            .num_endpoints = 0,
            .interface_triple = .vendor_specific,
            .interface_s = 0,
        } } };
    }
    pub const Runtime = struct {
        pub const handlers: DriverHandlers(Descriptor, @This()) = .{};
        pub const class_data_len = 20;

        data: [class_data_len]u8,
        data_len: ?usize,

        pub fn init(self: *@This(), _: TestDataDriver, _: *const Descriptor, _: *DeviceInterface) void {
            self.* = .{ .data = undefined, .data_len = null };
        }

        pub fn class_request(_: *@This(), setup: *const types.SetupPacket) ?[]const u8 {
            return if (setup.request == 1) ack else nak;
        }

        pub fn class_data(self: *@This(), _: *const types.SetupPacket, data: []const u8) bool {
            if (data.len != 0 and data[0] == 0xFF) return false;
            @memcpy(self.data[0..data.len], data);
            self.data_len = data.len;
            return true;
        }
    };
};

fn test_data_request(request: u8, length: u16) types.SetupPacket {
    return .{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .out },
        .request = request,
        .value = .from(0),
        .index = .from(0),
        .length = .from(length),
    };
}

const Test_HID_Controller = DeviceController(test_options(), &.{test_configuration(.{
    .hid = drivers.HID_Interrupt{
        .subclass = .Boot,
        .protocol = .Boot,
        .poll_interval = 1,
        .report = HID_Report.Finalized.boot_keyboard,
        .clock_us = TestDevice.read_time_us,
    },
})});

fn test_lists_path(comptime paths: []const std.log.ScopeLevel, comptime i: usize, comptime scope: @EnumLiteral(), comptime level: std.log.Level) bool {
    return comptime i < paths.len and paths[i].scope == scope and paths[i].level == level;
}

test "USB DeviceController lists the log path of each bound driver" {
    const Keyboard = drivers.HID_Interrupt.Runtime(HID_Report.Finalized.boot_keyboard);
    inline for (.{ drivers.CDC.Runtime, Keyboard, drivers.EchoExample.Runtime }) |Runtime| {
        try std.testing.expect(@hasDecl(Runtime, "log_path"));
    }
    const cdc = DeviceController(test_options(), &.{test_configuration(.{ .serial = drivers.CDC{} })});
    try std.testing.expectEqual(2, cdc.log_paths.len);
    try std.testing.expect(test_lists_path(cdc.log_paths, 0, .usb_ctrl, .debug));
    try std.testing.expect(test_lists_path(cdc.log_paths, 1, .usb_cdc, .debug));
    try std.testing.expect(test_lists_path(Test_HID_Controller.log_paths, 1, .usb_hid_int_driver, .debug));
    const echo = DeviceController(test_options(), &.{test_configuration(.{ .echo = drivers.EchoExample{} })});
    try std.testing.expect(test_lists_path(echo.log_paths, 1, .usb_echo, .info));
}

test "the controller's HID runtime can be passed to a helper using the public type" {
    const Keyboard = drivers.HID_Interrupt.Runtime(HID_Report.Finalized.boot_keyboard);
    const helpers = struct {
        fn send_key(hid: *Keyboard) bool {
            var input = std.mem.zeroes(Keyboard.ReportIn);
            input.keys[0] = .a;
            return hid.send_report(&input);
        }
    };

    var dev: TestDevice = .{};
    var ctl: Test_HID_Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    try std.testing.expect(helpers.send_key(&ctl.drivers().?.hid));
}

fn test_hid_request(
    dev: *TestDevice,
    ctl: *Test_HID_Controller,
    request: u8,
    direction: types.Dir,
    value: u16,
    length: u16,
) void {
    var setup = test_data_request(request, length);
    setup.request_type.direction = direction;
    setup.value = .from(value);
    dev.control.setup(&setup);
    ctl.on_setup_req(&dev.interface, &setup);
}

test "boot keyboard selects and reports the protocol and accepts a control LED report" {
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
    var ctl: Test_HID_Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const hid = &ctl.drivers().?.hid;

    test_hid_request(&dev, &ctl, 0x03, .in, 0, 1); // GET_PROTOCOL
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expectEqualSlices(u8, &.{1}, dev.last_written_data[0..dev.last_written_len]);
    test_hid_request(&dev, &ctl, 0x0b, .out, 0, 0); // SET_PROTOCOL boot
    try std.testing.expect(!dev.control.needs_stall());
    test_hid_request(&dev, &ctl, 0x03, .in, 0, 1);
    try std.testing.expectEqualSlices(u8, &.{0}, dev.last_written_data[0..dev.last_written_len]);
    var input = std.mem.zeroes(@TypeOf(hid.*).ReportIn);
    input.keys[0] = .a;
    try std.testing.expect(hid.send_report(&input));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 4, 0, 0, 0, 0, 0 }, dev.last_written_data[0..dev.last_written_len]);
    ctl.on_buffer(&dev.interface, comptime Test_HID_Controller.config_descriptor.drv.hid.ep_in.endpoint);

    const before_report = dev.written;
    test_hid_request(&dev, &ctl, 0x09, .out, 0x0200, 1); // SET_REPORT(Output)
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expectEqual(before_report, dev.written);
    try std.testing.expect(hid.receive_report() == null);
    try std.testing.expect(dev.control.out_packet());
    dev.rx_packet = "";
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expect(dev.control.needs_stall());
    try std.testing.expect(hid.receive_report() == null);

    test_hid_request(&dev, &ctl, 0x09, .out, 0x0200, 1);
    try std.testing.expect(dev.control.out_packet());
    try std.testing.expectEqual(before_report, dev.written);
    dev.rx_packet = &.{0x02}; // Caps Lock
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expectEqual(before_report + 1, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);
    const output = hid.receive_report() orelse return error.MissingReport;
    try std.testing.expect(output.led.caps_lock);
    try std.testing.expect(!output.led.num_lock);
    try std.testing.expect(hid.receive_report() == null);
    test_hid_request(&dev, &ctl, 0x01, .in, 0x0200, 1); // GET_REPORT(Output)
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expectEqualSlices(u8, &.{0x02}, dev.last_written_data[0..dev.last_written_len]);

    dev.rx_packet = &.{0x01}; // Num Lock through interrupt OUT
    ctl.on_buffer(&dev.interface, comptime Test_HID_Controller.config_descriptor.drv.hid.ep_out.endpoint);
    const interrupt_output = hid.receive_report() orelse return error.MissingReport;
    try std.testing.expect(interrupt_output.led.num_lock);
    try std.testing.expect(!interrupt_output.led.caps_lock);

    test_hid_request(&dev, &ctl, 0x0b, .out, 1, 0);
    try std.testing.expect(!dev.control.needs_stall());
    test_hid_request(&dev, &ctl, 0x03, .in, 0, 1);
    try std.testing.expectEqualSlices(u8, &.{1}, dev.last_written_data[0..dev.last_written_len]);

    test_hid_request(&dev, &ctl, 0x09, .out, 0x0200, 1); // SET_REPORT in report protocol
    try std.testing.expect(dev.control.out_packet());
    dev.rx_packet = &.{0x02};
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expect(!dev.control.needs_stall());
    const report_output = hid.receive_report() orelse return error.MissingReport;
    try std.testing.expect(report_output.led.caps_lock);

    test_hid_request(&dev, &ctl, 0x0b, .out, 0, 0);
    ctl.on_bus_reset(&dev.interface);
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    test_hid_request(&dev, &ctl, 0x03, .in, 0, 1);
    try std.testing.expectEqualSlices(u8, &.{1}, dev.last_written_data[0..dev.last_written_len]);
    try std.testing.expect(ctl.drivers().?.hid.receive_report() == null);
}

test "boot keyboard preserves its LED report after malformed interrupt OUT packets" {
    var dev: TestDevice = .{};
    var ctl: Test_HID_Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const hid = &ctl.drivers().?.hid;
    const out_ep = comptime Test_HID_Controller.config_descriptor.drv.hid.ep_out.endpoint;

    dev.rx_packet = &.{0x02}; // A valid Caps Lock report is waiting for the application.
    ctl.on_buffer(&dev.interface, out_ep);
    const listened = dev.listened;
    for ([_][]const u8{ &.{ 0x01, 0x00 }, "" }, 1..) |packet, i| {
        dev.rx_packet = packet;
        ctl.on_buffer(&dev.interface, out_ep);
        try std.testing.expectEqual(listened + i, dev.listened);
        test_hid_request(&dev, &ctl, 0x01, .in, 0x0200, 1); // GET_REPORT(Output)
        try std.testing.expect(!dev.control.needs_stall());
        try std.testing.expectEqualSlices(u8, &.{0x02}, dev.last_written_data[0..dev.last_written_len]);
    }
    const output = hid.receive_report() orelse return error.MissingReport;
    try std.testing.expect(output.led.caps_lock);
    try std.testing.expect(!output.led.num_lock);
    try std.testing.expect(hid.receive_report() == null);
}

test "boot keyboard applies the requested idle duration to unchanged input" {
    var dev: TestDevice = .{};
    var ctl: Test_HID_Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const hid = &ctl.drivers().?.hid;
    const in_ep = comptime Test_HID_Controller.config_descriptor.drv.hid.ep_in.endpoint;
    var input = std.mem.zeroes(@TypeOf(hid.*).ReportIn);

    test_hid_request(&dev, &ctl, 0x02, .in, 0, 1); // GET_IDLE
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expectEqualSlices(u8, &.{125}, dev.last_written_data[0..dev.last_written_len]);
    test_hid_request(&dev, &ctl, 0x0a, .out, 0x0200, 0); // SET_IDLE(8 ms)
    try std.testing.expect(!dev.control.needs_stall());
    test_hid_request(&dev, &ctl, 0x02, .in, 0, 1);
    try std.testing.expectEqualSlices(u8, &.{2}, dev.last_written_data[0..dev.last_written_len]);

    try std.testing.expect(hid.send_report(&input));
    dev.now_us = 1_000;
    ctl.on_buffer(&dev.interface, in_ep);
    const writes = dev.written;
    dev.now_us = 8_999;
    try std.testing.expect(!hid.send_report(&input));
    try std.testing.expectEqual(writes, dev.written);
    test_hid_request(&dev, &ctl, 0x0a, .out, 0, 0); // Late SET_IDLE(0) takes effect after the repeat.
    try std.testing.expect(!dev.control.needs_stall());
    dev.now_us = 9_000;
    try std.testing.expect(hid.send_report(&input));
    ctl.on_buffer(&dev.interface, in_ep);
    test_hid_request(&dev, &ctl, 0x02, .in, 0, 1);
    try std.testing.expectEqualSlices(u8, &.{0}, dev.last_written_data[0..dev.last_written_len]);
    dev.now_us += 1_000_000;
    try std.testing.expect(!hid.send_report(&input));
    input.keys[0] = .a;
    try std.testing.expect(hid.send_report(&input));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 4, 0, 0, 0, 0, 0 }, dev.last_written_data[0..dev.last_written_len]);
    test_hid_request(&dev, &ctl, 0x01, .in, 0x0100, 8); // GET_REPORT(Input)
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 4, 0, 0, 0, 0, 0 }, dev.last_written_data[0..dev.last_written_len]);
}

test "boot keyboard GET_REPORT sees a key release while interrupt IN is busy" {
    var dev: TestDevice = .{};
    var ctl: Test_HID_Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const hid = &ctl.drivers().?.hid;
    const in_ep = comptime Test_HID_Controller.config_descriptor.drv.hid.ep_in.endpoint;
    var input = std.mem.zeroes(@TypeOf(hid.*).ReportIn);
    input.keys[0] = .a;
    try std.testing.expect(hid.send_report(&input));
    const writes = dev.written;

    input.keys[0] = .reserved;
    try std.testing.expect(!hid.send_report(&input));
    try std.testing.expectEqual(writes, dev.written);
    test_hid_request(&dev, &ctl, 0x01, .in, 0x0100, 8); // GET_REPORT(Input)
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&input), dev.last_written_data[0..dev.last_written_len]);

    // The release still counts as a change against the key-down packet on interrupt IN.
    ctl.on_buffer(&dev.interface, in_ep);
    try std.testing.expect(hid.send_report(&input));
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&input), dev.last_written_data[0..dev.last_written_len]);
    ctl.on_buffer(&dev.interface, in_ep);
    try std.testing.expect(!hid.send_report(&input));
}

test "boot keyboard stalls invalid class requests at SETUP" {
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
    var ctl: Test_HID_Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const cases: []const struct { request: u8, direction: types.Dir, value: u16, length: u16 } = &.{
        .{ .request = 0x0b, .direction = .out, .value = 2, .length = 0 },
        .{ .request = 0x03, .direction = .out, .value = 0, .length = 1 },
        .{ .request = 0x0a, .direction = .out, .value = 0x0401, .length = 0 },
        .{ .request = 0x02, .direction = .in, .value = 1, .length = 1 },
        .{ .request = 0x09, .direction = .out, .value = 0x0300, .length = 1 },
        .{ .request = 0x09, .direction = .out, .value = 0x0200, .length = 0 },
    };
    for (cases) |case| {
        test_hid_request(&dev, &ctl, case.request, case.direction, case.value, case.length);
        try std.testing.expect(dev.control.needs_stall());
    }
}

test "boot keyboard on a legacy HAL acknowledges SET_REPORT and accepts LEDs on interrupt OUT" {
    var dev: TestDevice = .{};
    var ctl: Test_HID_Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const hid = &ctl.drivers().?.hid;
    const written = dev.written;
    const listened = dev.listened;

    test_hid_request(&dev, &ctl, 0x09, .out, 0x0200, 1);
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);
    try std.testing.expectEqual(listened, dev.listened);
    try std.testing.expect(!dev.control.out_packet());
    try std.testing.expect(hid.receive_report() == null);

    dev.rx_packet = &.{0x02}; // Caps Lock
    ctl.on_buffer(&dev.interface, comptime Test_HID_Controller.config_descriptor.drv.hid.ep_out.endpoint);
    try std.testing.expectEqual(listened + 1, dev.listened);
    const output = hid.receive_report() orelse return error.MissingReport;
    try std.testing.expect(output.led.caps_lock);
    try std.testing.expect(hid.receive_report() == null);

    test_hid_request(&dev, &ctl, 0x01, .in, 0x0200, 1); // GET_REPORT(Output)
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expectEqualSlices(u8, &.{0x02}, dev.last_written_data[0..dev.last_written_len]);
}

test "HID send reports a refused or partial write and waits only for queued bytes" {
    var dev: TestDevice = .{};
    var ctl: Test_HID_Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const hid = &ctl.drivers().?.hid;
    const HID = @TypeOf(hid.*);
    var report: HID.ReportIn = undefined;
    @memset(std.mem.asBytes(&report), 0x42);

    // A refusal queues nothing and has no completion to wait for.
    dev.packet_size = 0;
    try std.testing.expect(!hid.send_report(&report));
    try std.testing.expectEqual(0, dev.last_written_len);

    // A HAL that took part of the packet still owns it until completion.
    dev.packet_size = 1;
    try std.testing.expect(!hid.send_report(&report));
    try std.testing.expectEqual(1, dev.last_written_len);
    const written = dev.written;
    dev.packet_size = @sizeOf(HID.ReportIn);
    try std.testing.expect(!hid.send_report(&report));
    try std.testing.expectEqual(written, dev.written);

    ctl.on_buffer(&dev.interface, comptime Test_HID_Controller.config_descriptor.drv.hid.ep_in.endpoint);
    try std.testing.expect(hid.send_report(&report));
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&report), dev.last_written_data[0..dev.last_written_len]);
}

const TestReport_HID_Controller = blk: {
    var builder: HID_Report = .generic_desktop;
    builder.add_raw(.local_usage_enum(.{ .generic_desktop = .keyboard }));
    builder.add_raw(.{ .main_collection = .Application });
    builder.add_data_dynamic("modifiers", u8, .keyboard, .lctrl, 8, .in);
    builder.add_data_dynamic("led", u8, .led, .num_lock, 5, .out);
    builder.add_data_static(8, .out);
    break :blk DeviceController(test_options(), &.{test_configuration(.{
        .hid = drivers.HID_Interrupt{
            .subclass = .Unspecified,
            .protocol = .NoneRequired,
            .poll_interval = 10,
            .report = builder.finalize(),
        },
    })});
};

fn test_hid_control_output(dev: *TestDevice, ctl: *TestReport_HID_Controller, packet: []const u8) !void {
    const written = dev.written;
    var setup = test_data_request(0x09, 2); // SET_REPORT(Output)
    setup.value = .from(0x0200);
    dev.control.setup(&setup);
    ctl.on_setup_req(&dev.interface, &setup);
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expectEqual(written, dev.written);

    try std.testing.expect(dev.control.out_packet());
    dev.rx_packet = packet;
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);
}

test "HID output keeps only the latest valid report in either callback order" {
    const ep_out = comptime TestReport_HID_Controller.config_descriptor.drv.hid.ep_out.endpoint;
    const interrupt: []const u8 = &.{ 0x01, 0x00 };
    const control: []const u8 = &.{ 0x02, 0x00 };
    for ([_]bool{ true, false }) |interrupt_first| {
        var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
        var ctl: TestReport_HID_Controller = .init;
        ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
        const hid = &ctl.drivers().?.hid;
        if (!interrupt_first) try test_hid_control_output(&dev, &ctl, control);
        dev.rx_packet = interrupt;
        ctl.on_buffer(&dev.interface, ep_out);
        if (interrupt_first) try test_hid_control_output(&dev, &ctl, control);

        const output = hid.receive_report() orelse return error.MissingReport;
        try std.testing.expectEqualSlices(u8, if (interrupt_first) control else interrupt, std.mem.asBytes(&output));
        try std.testing.expect(hid.receive_report() == null);
    }
}

test "HID accepts numbered SET_REPORT on both HAL paths" {
    const WireReport = extern struct { id: u8, payload: [3]u8 };
    const Controller = comptime blk: {
        var builder: HID_Report = .generic_desktop;
        builder.add_raw(.local_usage_enum(.{ .generic_desktop = .keyboard }));
        builder.add_raw(.{ .main_collection = .Application });
        builder.add_raw(.{ .global_report_id = 1 });
        builder.add_data_dynamic("modifiers", u8, .keyboard, .lctrl, 8, .in);
        builder.add_data_static(8, .out);
        builder.add_raw(.{ .global_push = null });
        builder.add_raw(.{ .global_report_id = 200 });
        builder.add_data_static(16, .out);
        builder.add_data_static(8, .out);
        builder.add_raw(.{ .global_pop = null });
        builder.add_data_static(8, .out);
        var report = builder.finalize();
        report.out = WireReport;
        break :blk DeviceController(test_options(), &.{test_configuration(.{
            .hid = drivers.HID_Interrupt{
                .subclass = .Unspecified,
                .protocol = .NoneRequired,
                .poll_interval = 10,
                .report = report,
            },
        })});
    };

    for ([_]*const DeviceInterface.VTable{ &TestDevice.vtable_control_out, &TestDevice.vtable }) |vtable| {
        var dev: TestDevice = .{ .interface = .{ .vtable = vtable } };
        var ctl: Controller = .init;
        ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
        const hid = &ctl.drivers().?.hid;
        try std.testing.expectEqual(4, dev.last_listened_len);
        for ([_]u16{ 0x0201, 0x0202 }) |value| {
            // ID 1 needs three bytes, and ID 2 is not advertised.
            var invalid = test_data_request(0x09, 4);
            invalid.value = .from(value);
            const listened = dev.listened;
            const written = dev.written;
            dev.control.setup(&invalid);
            ctl.on_setup_req(&dev.interface, &invalid);
            try std.testing.expect(dev.control.needs_stall());
            try std.testing.expectEqual(listened, dev.listened);
            try std.testing.expectEqual(written, dev.written);
        }
        for ([_][]const u8{ &.{ 1, 0x12, 0x34 }, &.{ 200, 0x56, 0x78, 0x9a } }) |packet| {
            var setup = test_data_request(0x09, @intCast(packet.len));
            setup.value = .from(0x0200 | @as(u16, packet[0]));
            const listened = dev.listened;
            const written = dev.written;
            dev.control.setup(&setup);
            ctl.on_setup_req(&dev.interface, &setup);
            try std.testing.expect(!dev.control.needs_stall());
            try std.testing.expect(hid.receive_report() == null);
            if (vtable.control_out_data) {
                try std.testing.expectEqual(listened + 1, dev.listened);
                try std.testing.expectEqual(written, dev.written);
                try std.testing.expect(dev.control.out_packet());
                dev.rx_packet = packet;
                ctl.on_buffer(&dev.interface, .out(.ep0));
                if (packet.len == @sizeOf(WireReport)) {
                    const output: WireReport = hid.receive_report() orelse return error.MissingReport;
                    try std.testing.expectEqual(packet[0], output.id);
                    try std.testing.expectEqualSlices(u8, packet[1..], &output.payload);
                } else {
                    try std.testing.expect(hid.receive_report() == null);
                    const output = hid.receive_report_bytes() orelse return error.MissingReport;
                    try std.testing.expectEqualSlices(u8, packet, output);
                }
                try std.testing.expect(hid.receive_report_bytes() == null);
            } else {
                try std.testing.expectEqual(listened, dev.listened);
                try std.testing.expect(!dev.control.out_packet());
                try std.testing.expect(hid.receive_report() == null);
            }
            try std.testing.expect(!dev.control.needs_stall());
            try std.testing.expectEqual(written + 1, dev.written);
            try std.testing.expectEqual(0, dev.last_written_len);
        }

        const ep_out = comptime Controller.config_descriptor.drv.hid.ep_out.endpoint;
        const interrupt: []const u8 = &.{ 1, 0x33, 0x44 };
        dev.rx_packet = interrupt;
        ctl.on_buffer(&dev.interface, ep_out);
        if (vtable.control_out_data) {
            var mismatched = test_data_request(0x09, 4);
            mismatched.value = .from(0x02c8);
            dev.control.setup(&mismatched);
            ctl.on_setup_req(&dev.interface, &mismatched);
            try std.testing.expect(dev.control.out_packet());
            dev.rx_packet = &.{ 1, 0x55, 0x66 }; // A complete ID 1 report, delivered in place of ID 200.
            ctl.on_buffer(&dev.interface, .out(.ep0));
            try std.testing.expect(dev.control.needs_stall());
        }
        const output = hid.receive_report_bytes() orelse return error.MissingReport;
        try std.testing.expectEqualSlices(u8, interrupt, output);
        try std.testing.expect(hid.receive_report_bytes() == null);
    }
}

test "HID receive drops a short report and rearms for the next one" {
    const ep_out = comptime TestReport_HID_Controller.config_descriptor.drv.hid.ep_out.endpoint;
    var dev: TestDevice = .{};
    var ctl: TestReport_HID_Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const hid = &ctl.drivers().?.hid;

    const unsupported = test_data_request(0x0b, 0);
    dev.control.setup(&unsupported);
    ctl.on_setup_req(&dev.interface, &unsupported);
    try std.testing.expect(dev.control.needs_stall());

    dev.rx_packet = &.{1};
    ctl.on_buffer(&dev.interface, ep_out);
    try std.testing.expect(hid.receive_report() == null);
    try std.testing.expectEqual(2, dev.listened);

    dev.rx_packet = &.{ 2, 0 };
    ctl.on_buffer(&dev.interface, ep_out);
    const received = hid.receive_report() orelse return error.MissingReport;
    try std.testing.expectEqualSlices(u8, dev.rx_packet, std.mem.asBytes(&received));
    try std.testing.expectEqual(3, dev.listened);
    try std.testing.expect(hid.receive_report() == null);
}

test "numbered HID interrupt OUT fits the wire report at open and rearm" {
    const options: drivers.HID_Interrupt = comptime blk: {
        var builder: HID_Report = .generic_desktop;
        builder.add_raw(.local_usage_enum(.{ .generic_desktop = .keyboard }));
        builder.add_raw(.{ .main_collection = .Application });
        builder.add_raw(.{ .global_report_id = 1 });
        builder.add_data_dynamic("modifiers", u8, .keyboard, .lctrl, 8, .in);
        builder.add_data_static(8, .out);
        break :blk .{
            .subclass = .Unspecified,
            .protocol = .NoneRequired,
            .poll_interval = 1,
            .report = builder.finalize(),
        };
    };
    const Controller = DeviceController(test_options(), &.{test_configuration(.{ .hid = options })});
    const ep_out = comptime Controller.config_descriptor.drv.hid.ep_out;
    var dev: TestDevice = .{};
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const hid = &ctl.drivers().?.hid;
    try std.testing.expectEqual(2, ep_out.max_packet_size.native());
    for ([_][2]u8{ .{ 1, 0x12 }, .{ 1, 0x34 } }) |packet| {
        // Model a HAL that can only hand over the bytes opened and armed for OUT.
        dev.rx_packet = packet[0..@min(packet.len, ep_out.max_packet_size.native(), dev.last_listened_len)];
        ctl.on_buffer(&dev.interface, ep_out.endpoint);
        const output = hid.receive_report_bytes() orelse return error.MissingReport;
        try std.testing.expectEqualSlices(u8, &packet, output);
        try std.testing.expectEqual(2, dev.last_listened_len);
    }
}

test "HID controller accepts a descriptor with all 255 report IDs" {
    const WireReport = extern struct { id: u8, value: u8 };
    const options: drivers.HID_Interrupt = comptime blk: {
        const header = [_]u8{
            0x06, 0x00, 0xff, // Vendor usage page
            0x09, 0x01, 0xa1, 0x01, // Application collection
            0x15, 0x00, 0x26, 0xff, 0x00, // Logical range 0 to 255
            0x75, 0x08, 0x95, 0x01, // One eight-bit field per main item
        };
        var outputs: [255 * 6]u8 = undefined;
        for (1..256) |id| {
            const offset = (id - 1) * 6;
            outputs[offset..][0..6].* = .{ 0x85, @intCast(id), 0x09, 0x01, 0x91, 0x02 };
        }
        const input_and_end = [_]u8{ 0x09, 0x02, 0x81, 0x02, 0xc0 };
        break :blk .{
            .subclass = .Unspecified,
            .protocol = .NoneRequired,
            .poll_interval = 1,
            .report = .{ .descriptor = &(header ++ outputs ++ input_and_end), .in = WireReport, .out = WireReport },
        };
    };
    const Controller = DeviceController(test_options(), &.{test_configuration(.{ .hid = options })});
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    var setup = test_data_request(0x09, 2);
    setup.value = .from(0x02ff);
    dev.control.setup(&setup);
    ctl.on_setup_req(&dev.interface, &setup);
    try std.testing.expect(dev.control.out_packet());
    dev.rx_packet = &.{ 255, 42 };
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expect(!dev.control.needs_stall());
    const output: WireReport = ctl.drivers().?.hid.receive_report() orelse return error.MissingReport;
    try std.testing.expectEqual(WireReport{ .id = 255, .value = 42 }, output);

    // Direct users can still initialize the public type and reject overlength packets
    // even when the HAL reports the number of bytes copied.
    const ep_out = comptime Controller.config_descriptor.drv.hid.ep_out.endpoint;
    const desc = comptime Controller.config_descriptor.drv.hid;
    var direct: drivers.HID_Interrupt.Runtime(options.report) = undefined;
    direct.init(options, &desc, &dev.interface);
    dev.rx_packet = &.{ 255, 43, 0 };
    direct.on_rx(ep_out.num);
    try std.testing.expect(direct.receive_report() == null);
    dev.rx_packet = &.{ 255, 44 };
    direct.on_rx(ep_out.num);
    const interrupt: WireReport = direct.receive_report() orelse return error.MissingReport;
    try std.testing.expectEqual(WireReport{ .id = 255, .value = 44 }, interrupt);
}

test "boot keyboard accepts byte arrays with the built-in descriptor" {
    const options: drivers.HID_Interrupt = .{
        .subclass = .Boot,
        .protocol = .Boot,
        .poll_interval = 1,
        .report = .{
            .descriptor = HID_Report.Finalized.boot_keyboard.descriptor,
            .in = [8]u8,
            .out = [1]u8,
        },
        .clock_us = TestDevice.read_time_us,
    };
    const Controller = DeviceController(test_options(), &.{test_configuration(.{ .hid = options })});
    const ep_out = comptime Controller.config_descriptor.drv.hid.ep_out.endpoint;
    var dev: TestDevice = .{};
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const hid = &ctl.drivers().?.hid;

    const input = [8]u8{ 0, 0, 4, 0, 0, 0, 0, 0 };
    try std.testing.expect(hid.send_report(&input));
    try std.testing.expectEqualSlices(u8, &input, dev.last_written_data[0..dev.last_written_len]);

    const leds = [1]u8{2};
    dev.rx_packet = &leds;
    ctl.on_buffer(&dev.interface, ep_out);
    try std.testing.expectEqual(leds, hid.receive_report() orelse return error.MissingReport);
}

const test_large_hid_options: drivers.HID_Interrupt = blk: {
    var builder: HID_Report = .generic_desktop;
    builder.add_raw(.local_usage_enum(.{ .generic_desktop = .keyboard }));
    builder.add_raw(.{ .main_collection = .Application });
    builder.add_raw(.{ .global_report_id = 1 });
    builder.add_data_dynamic("modifiers", u8, .keyboard, .lctrl, 8, .in);
    builder.add_data_static(8, .out);
    builder.add_raw(.{ .global_report_id = 2 });
    builder.add_data_selector("keys", .keyboard, 65, .out);
    var report = builder.finalize();
    report.out = [64]u8;
    break :blk .{
        .subclass = .Unspecified,
        .protocol = .NoneRequired,
        .poll_interval = 1,
        .report = report,
    };
};

test "HID reassembles a 66-byte interrupt OUT report on a 64-byte endpoint" {
    const Controller = DeviceController(test_options(), &.{test_configuration(.{ .hid = test_large_hid_options })});
    const ep_out = comptime Controller.config_descriptor.drv.hid.ep_out;
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const hid = &ctl.drivers().?.hid;
    try std.testing.expectEqual(64, ep_out.max_packet_size.native());
    try std.testing.expectEqual(64, dev.last_listened_len);

    const short_report: []const u8 = &.{ 1, 0x12 };
    // The two-byte tail would look like another ID 1 report if parsed on its own.
    const long_report = [_]u8{2} ++ @as([63]u8, @splat(0x5a)) ++ [_]u8{ 1, 0x34 };
    dev.rx_packet = short_report;
    ctl.on_buffer(&dev.interface, ep_out.endpoint);
    dev.rx_packet = long_report[0..64];
    ctl.on_buffer(&dev.interface, ep_out.endpoint);
    try std.testing.expectEqual(64, dev.last_listened_len);
    const previous = hid.receive_report_bytes() orelse return error.MissingReport;
    try std.testing.expectEqualSlices(u8, short_report, previous);
    try std.testing.expect(hid.receive_report_bytes() == null);

    dev.rx_packet = long_report[64..];
    ctl.on_buffer(&dev.interface, ep_out.endpoint);
    try std.testing.expectEqual(64, dev.last_listened_len);
    const interrupt = hid.receive_report_bytes() orelse return error.MissingReport;
    try std.testing.expectEqualSlices(u8, &long_report, interrupt);
    try std.testing.expect(hid.receive_report_bytes() == null);

    // A short continuation ends an incomplete report without publishing it.
    dev.rx_packet = long_report[0..64];
    ctl.on_buffer(&dev.interface, ep_out.endpoint);
    dev.rx_packet = long_report[64..65];
    ctl.on_buffer(&dev.interface, ep_out.endpoint);
    try std.testing.expect(hid.receive_report_bytes() == null);
    dev.rx_packet = short_report;
    ctl.on_buffer(&dev.interface, ep_out.endpoint);
    const next_interrupt = hid.receive_report_bytes() orelse return error.MissingReport;
    try std.testing.expectEqualSlices(u8, short_report, next_interrupt);

    const written = dev.written;
    var setup = test_data_request(0x09, long_report.len);
    setup.value = .from(0x0202);
    dev.control.setup(&setup);
    ctl.on_setup_req(&dev.interface, &setup);
    try std.testing.expect(dev.control.out_packet());
    dev.rx_packet = long_report[0..64];
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expect(hid.receive_report_bytes() == null);
    try std.testing.expect(dev.control.out_packet());
    dev.rx_packet = long_report[64..];
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);
    const control = hid.receive_report_bytes() orelse return error.MissingReport;
    try std.testing.expectEqualSlices(u8, &long_report, control);
}

test "HID starts a fresh OUT report after endpoint clear and reconfiguration" {
    const Controller = DeviceController(test_options(), &.{test_configuration(.{ .hid = test_large_hid_options })});
    const endpoints = Controller.config_descriptor.drv.hid;
    const out = comptime endpoints.ep_out.endpoint;
    const in = comptime endpoints.ep_in.endpoint;
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    var ctl: Controller = .init;
    try expect_setup_reply(&ctl, &dev, test_set_configuration(1), ack);

    const first_packet = [_]u8{2} ++ @as([63]u8, @splat(0x5a));
    const short_report = &[_]u8{ 1, 0x12 };
    for ([_]enum { in_clear, failed_out_clear, out_clear, reconfigure }{ .in_clear, .failed_out_clear, .out_clear, .reconfigure }) |recovery| {
        dev.rx_packet = &first_packet;
        ctl.on_buffer(&dev.interface, out);
        try std.testing.expect(ctl.drivers().?.hid.receive_report_bytes() == null);

        switch (recovery) {
            .in_clear => try expect_setup_reply(&ctl, &dev, test_endpoint_request(.clear_feature, in), ack),
            .failed_out_clear => {
                dev.stall_error = error.Unavailable;
                try expect_setup_reply(&ctl, &dev, test_endpoint_request(.clear_feature, out), nak);
                dev.stall_error = null;
            },
            .out_clear => {
                try expect_setup_reply(&ctl, &dev, test_endpoint_request(.set_feature, out), ack);
                try expect_setup_reply(&ctl, &dev, test_endpoint_request(.clear_feature, out), ack);
            },
            .reconfigure => try expect_setup_reply(&ctl, &dev, test_set_configuration(1), ack),
        }

        dev.rx_packet = short_report;
        ctl.on_buffer(&dev.interface, out);
        const report = ctl.drivers().?.hid.receive_report_bytes();
        switch (recovery) {
            .in_clear, .failed_out_clear => try std.testing.expectEqualSlices(u8, &(first_packet ++ short_report.*), report orelse return error.MissingReport),
            .out_clear, .reconfigure => try std.testing.expectEqualSlices(u8, short_report, report orelse return error.MissingReport),
        }
    }
}

test "HID OUT halt clear does not splice a latched packet into the next report" {
    const Controller = DeviceController(test_options(), &.{test_configuration(.{ .hid = test_large_hid_options })});
    const out = comptime Controller.config_descriptor.drv.hid.ep_out.endpoint;
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    var ctl: Controller = .init;
    try expect_setup_reply(&ctl, &dev, test_set_configuration(1), ack);

    const stale = [_]u8{2} ++ @as([63]u8, @splat(0x5a));
    dev.rx_packet = &stale;
    dev.pending_out = out;
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.set_feature, out), ack);
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.clear_feature, out), ack);
    // HALs that service SETUP first dispatch any completion still pending here.
    if (dev.pending_out != null) ctl.on_buffer(&dev.interface, out);

    const fresh = [_]u8{ 1, 0x12 };
    dev.rx_packet = &fresh;
    ctl.on_buffer(&dev.interface, out);
    const hid = &ctl.drivers().?.hid;
    try std.testing.expectEqualSlices(u8, &fresh, hid.receive_report_bytes() orelse return error.MissingReport);
    try std.testing.expect(hid.receive_report_bytes() == null);
}

test "HID sizes interrupt OUT descriptors and arms from HAL packet capabilities" {
    inline for ([_]types.PacketLength{ 64, 512 }, [_]u16{ 64, 66 }) |capacity, out_size| {
        const options = comptime blk: {
            var opts = test_options();
            opts.device_capabilities.max_packet_size = capacity;
            break :blk opts;
        };
        const Controller = DeviceController(options, &.{test_configuration(.{ .hid = test_large_hid_options })});
        const ep_out = comptime Controller.config_descriptor.drv.hid.ep_out;
        try std.testing.expectEqual(out_size, ep_out.max_packet_size.native());

        var dev: TestDevice = .{};
        var ctl: Controller = .init;
        ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
        try std.testing.expectEqual(out_size, dev.last_listened_len);
        dev.rx_packet = if (capacity == 512) &([_]u8{2} ++ @as([65]u8, @splat(0x5a))) else &.{ 1, 0x12 };
        ctl.on_buffer(&dev.interface, ep_out.endpoint);
        try std.testing.expectEqual(out_size, dev.last_listened_len);
        const report = ctl.drivers().?.hid.receive_report_bytes() orelse return error.MissingReport;
        try std.testing.expectEqualSlices(u8, dev.rx_packet, report);
    }
}

test "HID advertises and sends a 65-byte input report on a 512-byte HAL" {
    const WireInput = extern struct { id: u8, keys: [64]u8 };
    const hid_options: drivers.HID_Interrupt = comptime blk: {
        var builder: HID_Report = .generic_desktop;
        builder.add_raw(.local_usage_enum(.{ .generic_desktop = .keyboard }));
        builder.add_raw(.{ .main_collection = .Application });
        builder.add_raw(.{ .global_report_id = 1 });
        builder.add_data_selector("keys", .keyboard, 64, .in);
        var report = builder.finalize();
        report.in = WireInput;
        report.out = [1]u8;
        break :blk .{
            .subclass = .Unspecified,
            .protocol = .NoneRequired,
            .poll_interval = 1,
            .report = report,
        };
    };
    const options = comptime blk: {
        var opts = test_options();
        opts.device_capabilities.max_packet_size = 512;
        break :blk opts;
    };
    const Controller = DeviceController(options, &.{test_configuration(.{ .hid = hid_options })});
    const desc = comptime Controller.config_descriptor.drv.hid;
    try std.testing.expectEqual(65, desc.ep_in.max_packet_size.native());

    var dev: TestDevice = .{ .packet_size = 512 };
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const report: WireInput = .{ .id = 1, .keys = @splat(4) };
    const written = dev.written;
    try std.testing.expect(ctl.drivers().?.hid.send_report(&report));
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&report), dev.last_written_data[0..dev.last_written_len]);

    var direct: drivers.HID_Interrupt.Runtime(hid_options.report) = undefined;
    direct.init(hid_options, &desc, &dev.interface);
    try std.testing.expect(direct.send_report(&report));
    try std.testing.expectEqual(written + 2, dev.written);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&report), dev.last_written_data[0..dev.last_written_len]);
}

test "input-only HID keeps the reserved OUT endpoint size from its supplied type" {
    const options: drivers.HID_Interrupt = comptime blk: {
        var builder: HID_Report = .generic_desktop;
        builder.add_raw(.local_usage_enum(.{ .generic_desktop = .keyboard }));
        builder.add_raw(.{ .main_collection = .Application });
        builder.add_data_dynamic("modifiers", u8, .keyboard, .lctrl, 8, .in);
        var report = builder.finalize();
        report.out = [2]u8;
        break :blk .{
            .subclass = .Unspecified,
            .protocol = .NoneRequired,
            .poll_interval = 1,
            .report = report,
        };
    };
    const Controller = DeviceController(test_options(), &.{test_configuration(.{ .hid = options })});
    var dev: TestDevice = .{};
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    try std.testing.expectEqual(2, dev.last_listened_len);
}

const TestDiscardController = DeviceController(test_options(), &.{test_configuration(.{
    .echo = drivers.EchoExample{},
})});

fn test_set_address(address: u16) types.SetupPacket {
    return .{
        .request_type = .{ .recipient = .device, .type = .standard, .direction = .out },
        .request = @backingInt(types.SetupRequest.set_address),
        .value = .from(address),
        .index = .from(0),
        .length = .from(0),
    };
}

test "EP0 vetoes a SETUP superseded before dispatch" {
    var dev: TestDevice = .{ .current = false };
    var ctl: TestDiscardController = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    try std.testing.expectEqual(0, dev.opened);
    try std.testing.expectEqual(0, dev.written);
    try std.testing.expectEqual(0, dev.listened);
    try std.testing.expect(ctl.drivers() == null);
}

test "EP0 replacement during a handler withholds its answer" {
    var dev: TestDevice = .{ .cancel_on_open = true };
    var ctl: TestDiscardController = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    // The handler already ran: class state is not rolled back, but no status follows.
    try std.testing.expect(dev.opened != 0);
    try std.testing.expectEqual(0, dev.written);
}

test "EP0 discards a superseded continuation, ZLP, listen and status" {
    const opts = comptime blk: {
        var o = test_options();
        o.device_capabilities.max_packet_size0 = 8;
        break :blk o;
    };
    const Controller = DeviceController(opts, &.{test_configuration(.{ .echo = drivers.EchoExample{} })});
    // 16 bytes of an 18-byte descriptor: the second packet is a continuation.
    // 255 of 18: after three packets (8, 8, 2) nothing; with wLength 16 the reply is
    // exact. A reply of 16 short of wLength 32 ends with a terminating ZLP.
    for ([_]u16{ 16, 32 }) |length| {
        var ctl: Controller = .init;
        var dev: TestDevice = .{ .packet_size = 8 };
        ctl.on_setup_req(&dev.interface, &test_get_descriptor(0x0300, length));
        while (ctl.tx_slice) |slice| {
            if (slice.len == 0) break;
            ctl.on_buffer(&dev.interface, .in(.ep0));
        }
        if (length == 16) {
            // Rewind: replace before the second packet instead.
            ctl = .init;
            dev = .{ .packet_size = 8 };
            ctl.on_setup_req(&dev.interface, &test_get_descriptor(0x0300, length));
        }
        const written = dev.written;
        dev.current = false;
        ctl.on_buffer(&dev.interface, .in(.ep0));
        try std.testing.expectEqual(written, dev.written);
        try std.testing.expectEqual(null, ctl.tx_slice);
        try std.testing.expect(!ctl.tx_zlp);
    }

    // A superseded OUT completion is neither read, rearmed nor answered.
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
    var ctl: TestDiscardController = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    ctl.on_setup_req(&dev.interface, &test_data_request(0x30, 16));
    const written = dev.written;
    const listened = dev.listened;
    dev.rx_packet = &@as([8]u8, @splat(0x42));
    dev.current = false;
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expectEqual(0, dev.read_calls);
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqual(listened, dev.listened);
    try std.testing.expectEqual(null, ctl.rx_setup);
}

test "EP0 cancelled OUT read is not a zero-length success" {
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
    var ctl: TestDiscardController = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    ctl.on_setup_req(&dev.interface, &test_data_request(0x30, 8));
    const written = dev.written;
    const listened = dev.listened;
    dev.cancel_on_read = true;
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expectEqual(1, dev.read_calls);
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqual(listened, dev.listened);
    try std.testing.expectEqual(null, ctl.rx_setup);
}

test "EP0 ambiguous status cannot set address" {
    // An ordinary IN completion, a terminating data ZLP included, never commits.
    var dev: TestDevice = .{};
    var ctl: TestDiscardController = .init;
    ctl.on_setup_req(&dev.interface, &test_set_address(5));
    ctl.on_buffer(&dev.interface, .in(.ep0));
    try std.testing.expectEqual(null, dev.address);
    // Neither does status IN once reset has retired the request.
    ctl.on_bus_reset(&dev.interface);
    ctl.on_ep0_status_in(&dev.interface);
    try std.testing.expectEqual(null, dev.address);
}

test "EP0 proven earlier status commits address without arming" {
    for ([_]u7{ 5, 0 }) |address| {
        var dev: TestDevice = .{ .address = 9 };
        var ctl: TestDiscardController = .init;
        ctl.on_setup_req(&dev.interface, &test_set_address(address));
        const written = dev.written;
        // B is pending: A's status completed before it, and the port proved it.
        dev.current = false;
        ctl.on_ep0_status_in(&dev.interface);
        try std.testing.expectEqual(address, dev.address);
        try std.testing.expectEqual(written, dev.written);
        try std.testing.expectEqual(0, dev.listened);
        try std.testing.expectEqual(0, dev.opened);
        // Once only.
        dev.address = 9;
        ctl.on_ep0_status_in(&dev.interface);
        try std.testing.expectEqual(9, dev.address);
    }
}

test "control write without class_data drains one packet before status" {
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
    var ctl: TestDiscardController = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const written = dev.written;
    const listened = dev.listened;

    ctl.on_setup_req(&dev.interface, &test_data_request(0x30, 8));
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqual(listened + 1, dev.listened);
    dev.rx_packet = &@as([8]u8, @splat(0x42));
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);
    try std.testing.expectEqual(listened + 1, dev.listened);
}

test "discarding a control write does not discard another interface's class_data" {
    const Controller = DeviceController(test_options(), &.{test_configuration(.{
        .echo = drivers.EchoExample{},
        .data = TestDataDriver{},
    })});
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const driver = &ctl.drivers().?.data;
    const written = dev.written;
    const listened = dev.listened;

    var ignored = test_data_request(0x30, 8);
    ignored.index = .from(Controller.config_descriptor.drv.echo.itf.interface_number);
    ctl.on_setup_req(&dev.interface, &ignored);
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqual(listened + 1, dev.listened);
    dev.rx_packet = &@as([8]u8, @splat(0x42));
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);
    ctl.on_buffer(&dev.interface, .in(.ep0));

    const bytes = [_]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD };
    var request = test_data_request(1, bytes.len);
    request.index = .from(Controller.config_descriptor.drv.data.itf.interface_number);
    ctl.on_setup_req(&dev.interface, &request);
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqual(listened + 2, dev.listened);
    try std.testing.expectEqual(null, driver.data_len);
    dev.rx_packet = &bytes;
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expectEqual(written + 2, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);
    try std.testing.expectEqual(bytes.len, driver.data_len);
    try std.testing.expectEqualSlices(u8, &bytes, driver.data[0..driver.data_len.?]);
}

test "control write without class_data drains multiple packets before status" {
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
    var ctl: TestDiscardController = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const written = dev.written;
    const listened = dev.listened;

    ctl.on_setup_req(&dev.interface, &test_data_request(0x30, 130));
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqual(listened + 1, dev.listened);
    for (0..2) |i| {
        dev.rx_packet = &@as([64]u8, @splat(0x42));
        ctl.on_buffer(&dev.interface, .out(.ep0));
        try std.testing.expectEqual(written, dev.written);
        try std.testing.expectEqual(listened + i + 2, dev.listened);
    }
    dev.rx_packet = &.{ 0x42, 0x42 };
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);
    try std.testing.expectEqual(listened + 3, dev.listened);
}

test "a new SETUP abandons a partially discarded control write" {
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
    var ctl: TestDiscardController = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const before = dev.written;
    ctl.on_setup_req(&dev.interface, &test_data_request(0x30, 130));
    dev.rx_packet = &@as([64]u8, @splat(0x42));
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expectEqual(before, dev.written);

    ctl.on_setup_req(&dev.interface, &test_get_descriptor(0x0100, 18));
    const written = dev.written;
    const listened = dev.listened;
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqual(listened, dev.listened);

    // A subsequent write counts from zero, rather than resuming the abandoned one.
    ctl.on_setup_req(&dev.interface, &test_data_request(0x30, 8));
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqual(listened + 1, dev.listened);
    dev.rx_packet = &@as([8]u8, @splat(0x24));
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);
}

test "control write without class_data keeps immediate status on a legacy HAL" {
    var dev: TestDevice = .{};
    var ctl: TestDiscardController = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const written = dev.written;
    const listened = dev.listened;
    ctl.on_setup_req(&dev.interface, &test_data_request(0x30, 130));
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);
    try std.testing.expectEqual(listened, dev.listened);
}

test "SET_LINE_CODING stalls an invalid declared length at SETUP" {
    const Controller = DeviceController(test_options(), &.{test_configuration(.{ .serial = drivers.CDC{} })});
    for ([_]*const DeviceInterface.VTable{ &TestDevice.vtable, &TestDevice.vtable_control_out }) |vtable| {
        var dev: TestDevice = .{ .interface = .{ .vtable = vtable } };
        var ctl: Controller = .init;
        ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
        for ([_]u16{ 0, 6, 8 }) |length| {
            const setup = test_data_request(@backingInt(drivers.CDC.ManagementRequestType.SetLineCoding), length);
            dev.control.setup(&setup);
            ctl.on_setup_req(&dev.interface, &setup);
            try std.testing.expect(dev.control.needs_stall());
        }
    }
}

test "SET_LINE_CODING reaches the CDC driver on a device that hands over the data stage" {
    const Controller = DeviceController(
        test_options(),
        &.{test_configuration(.{ .serial = drivers.CDC{} })},
    );
    const cdc = Controller.config_descriptor.drv.serial;
    const ep0_out = comptime types.Endpoint.out(.ep0);
    const set_line_coding: types.SetupPacket = .{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .out },
        .request = @backingInt(drivers.CDC.ManagementRequestType.SetLineCoding),
        .value = .from(0),
        .index = .from(cdc.itf_notifi.interface_number),
        .length = .from(7),
    };
    const get_line_coding: types.SetupPacket = .{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .in },
        .request = @backingInt(drivers.CDC.ManagementRequestType.GetLineCoding),
        .value = .from(0),
        .index = .from(cdc.itf_notifi.interface_number),
        .length = .from(7),
    };
    // 9600 baud little-endian, 2 stop bits, even parity, 7 data bits.
    const coding = [_]u8{ 0x80, 0x25, 0x00, 0x00, 2, 2, 7 };

    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    var written = dev.written;
    var listened = dev.listened;

    // The request is not answered when it arrives: the controller listens for the data.
    ctl.on_setup_req(&dev.interface, &set_line_coding);
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqual(listened + 1, dev.listened);

    // The 7 bytes arrive: the driver has them, and the request gets its status stage.
    dev.rx_packet = &coding;
    ctl.on_buffer(&dev.interface, ep0_out);
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);
    try std.testing.expectEqual(listened + 1, dev.listened);
    try std.testing.expectEqualSlices(u8, &coding, std.mem.asBytes(&ctl.drivers().?.serial.line_coding));

    // The host reads back what it set.
    ctl.on_setup_req(&dev.interface, &get_line_coding);
    try std.testing.expectEqualSlices(u8, &coding, dev.last_written_data[0..dev.last_written_len]);

    // A data stage of the wrong length is refused: no status stage, and nothing changes.
    written = dev.written;
    listened = dev.listened;
    ctl.on_setup_req(&dev.interface, &set_line_coding);
    dev.rx_packet = &.{ 1, 2, 3 };
    ctl.on_buffer(&dev.interface, ep0_out);
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqualSlices(u8, &coding, std.mem.asBytes(&ctl.drivers().?.serial.line_coding));

    // So is a request that announces more than the structure holds, when it arrives.
    var too_long = set_line_coding;
    too_long.length = .from(8);
    ctl.on_setup_req(&dev.interface, &too_long);
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqual(listened + 1, dev.listened);

    // A packet on EP0 OUT that belongs to no such request is not read.
    dev.rx_packet = &.{ 9, 9, 9, 9, 9, 9, 9 };
    ctl.on_buffer(&dev.interface, ep0_out);
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqualSlices(u8, &coding, std.mem.asBytes(&ctl.drivers().?.serial.line_coding));
}

test "a device that keeps the data stage to itself has SET_LINE_CODING accepted at once" {
    const Controller = DeviceController(
        test_options(),
        &.{test_configuration(.{ .serial = drivers.CDC{} })},
    );
    const cdc = Controller.config_descriptor.drv.serial;
    const set_line_coding: types.SetupPacket = .{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .out },
        .request = @backingInt(drivers.CDC.ManagementRequestType.SetLineCoding),
        .value = .from(0),
        .index = .from(cdc.itf_notifi.interface_number),
        .length = .from(7),
    };

    var dev: TestDevice = .{};
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const written = dev.written;
    const listened = dev.listened;

    // As before: accepted when the SETUP packet arrives, and nobody listens on EP0.
    ctl.on_setup_req(&dev.interface, &set_line_coding);
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);
    try std.testing.expectEqual(listened, dev.listened);

    // A packet on EP0 OUT is not read, and the line coding stays what it was.
    dev.rx_packet = &.{ 0x80, 0x25, 0x00, 0x00, 2, 2, 7 };
    ctl.on_buffer(&dev.interface, comptime types.Endpoint.out(.ep0));
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.asBytes(&drivers.CDC.LineCoding.init),
        std.mem.asBytes(&ctl.drivers().?.serial.line_coding),
    );
}

test "the data stage of a control write is collected over its packets" {
    // EP0 packets of 8 bytes, and a driver that takes up to 20 bytes.
    const cfg = comptime blk: {
        var c = test_options();
        c.device_capabilities.max_packet_size0 = 8;
        c.device_capabilities.max_packet_size = 8;
        break :blk c;
    };
    const Controller = DeviceController(cfg, &.{test_configuration(.{ .data = TestDataDriver{} })});
    const ep0_out = comptime types.Endpoint.out(.ep0);
    const bytes = [20]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20 };

    var dev: TestDevice = .{
        .interface = .{ .vtable = &TestDevice.vtable_control_out },
        .packet_size = 8,
    };
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const driver = &ctl.drivers().?.data;

    // 20 bytes: 8, 8 and 4. The controller listens for each packet and answers after the
    // last, which is the one that carries the last byte of wLength.
    {
        const written = dev.written;
        const listened = dev.listened;
        ctl.on_setup_req(&dev.interface, &test_data_request(1, 20));
        dev.rx_packet = bytes[0..8];
        ctl.on_buffer(&dev.interface, ep0_out);
        dev.rx_packet = bytes[8..16];
        ctl.on_buffer(&dev.interface, ep0_out);
        try std.testing.expectEqual(listened + 3, dev.listened);
        try std.testing.expectEqual(written, dev.written);
        try std.testing.expectEqual(null, driver.data_len);
        dev.rx_packet = bytes[16..20];
        ctl.on_buffer(&dev.interface, ep0_out);
        try std.testing.expectEqual(listened + 3, dev.listened);
        try std.testing.expectEqual(written + 1, dev.written);
        try std.testing.expectEqualSlices(u8, &bytes, driver.data[0..driver.data_len.?]);
    }

    // 16 bytes end on a full packet: wLength says that it was the last.
    {
        const written = dev.written;
        ctl.on_setup_req(&dev.interface, &test_data_request(1, 16));
        dev.rx_packet = bytes[0..8];
        ctl.on_buffer(&dev.interface, ep0_out);
        try std.testing.expectEqual(written, dev.written);
        dev.rx_packet = bytes[8..16];
        ctl.on_buffer(&dev.interface, ep0_out);
        try std.testing.expectEqual(written + 1, dev.written);
        try std.testing.expectEqual(16, driver.data_len);
    }

    // The host sends less than it announced: the short packet ends the data stage.
    {
        const written = dev.written;
        ctl.on_setup_req(&dev.interface, &test_data_request(1, 20));
        dev.rx_packet = bytes[0..8];
        ctl.on_buffer(&dev.interface, ep0_out);
        dev.rx_packet = bytes[8..11];
        ctl.on_buffer(&dev.interface, ep0_out);
        try std.testing.expectEqual(written + 1, dev.written);
        try std.testing.expectEqual(11, driver.data_len);
    }

    // The host sends more than it announced: refused, and the driver is not asked.
    {
        const written = dev.written;
        ctl.on_setup_req(&dev.interface, &test_data_request(1, 4));
        dev.rx_packet = bytes[0..8];
        ctl.on_buffer(&dev.interface, ep0_out);
        try std.testing.expectEqual(written, dev.written);
        try std.testing.expectEqual(11, driver.data_len);
    }

    // Data the driver refuses gets no status stage.
    {
        const written = dev.written;
        ctl.on_setup_req(&dev.interface, &test_data_request(1, 2));
        dev.rx_packet = &.{ 0xFF, 0 };
        ctl.on_buffer(&dev.interface, ep0_out);
        try std.testing.expectEqual(written, dev.written);
        try std.testing.expectEqual(11, driver.data_len);
    }

    // More than the driver takes, a request it does not know, and a request without data:
    // answered when the SETUP packet arrives, and nobody listens on EP0.
    {
        const written = dev.written;
        const listened = dev.listened;
        ctl.on_setup_req(&dev.interface, &test_data_request(1, 21));
        ctl.on_setup_req(&dev.interface, &test_data_request(2, 4));
        try std.testing.expectEqual(written, dev.written);
        ctl.on_setup_req(&dev.interface, &test_data_request(1, 0));
        try std.testing.expectEqual(written + 1, dev.written);
        try std.testing.expectEqual(listened, dev.listened);
    }
}

test "a new setup request drops a control write whose data had not all arrived" {
    const cfg = comptime blk: {
        var c = test_options();
        c.device_capabilities.max_packet_size0 = 8;
        c.device_capabilities.max_packet_size = 8;
        break :blk c;
    };
    const Controller = DeviceController(cfg, &.{test_configuration(.{ .data = TestDataDriver{} })});
    const ep0_out = comptime types.Endpoint.out(.ep0);

    var dev: TestDevice = .{
        .interface = .{ .vtable = &TestDevice.vtable_control_out },
        .packet_size = 8,
    };
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const driver = &ctl.drivers().?.data;

    // The first packet of 20 bytes, then the host gives up and asks for a descriptor.
    ctl.on_setup_req(&dev.interface, &test_data_request(1, 20));
    dev.rx_packet = &.{ 1, 2, 3, 4, 5, 6, 7, 8 };
    ctl.on_buffer(&dev.interface, ep0_out);
    ctl.on_setup_req(&dev.interface, &test_get_descriptor(0x0100, 18));
    const written = dev.written;
    const listened = dev.listened;

    // A packet on EP0 OUT now belongs to nothing: not read, not answered.
    dev.rx_packet = &.{ 9, 10, 11, 12 };
    ctl.on_buffer(&dev.interface, ep0_out);
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqual(listened, dev.listened);
    try std.testing.expectEqual(null, driver.data_len);

    // And the next control write starts from its own first byte.
    ctl.on_setup_req(&dev.interface, &test_data_request(1, 4));
    dev.rx_packet = &.{ 21, 22, 23, 24 };
    ctl.on_buffer(&dev.interface, ep0_out);
    try std.testing.expectEqualSlices(u8, &.{ 21, 22, 23, 24 }, driver.data[0..driver.data_len.?]);
}

test "a bus reset drops a control write whose data had not all arrived" {
    const cfg = comptime blk: {
        var c = test_options();
        c.device_capabilities.max_packet_size0 = 8;
        c.device_capabilities.max_packet_size = 8;
        break :blk c;
    };
    const Controller = DeviceController(cfg, &.{test_configuration(.{ .data = TestDataDriver{} })});
    const ep0_out = comptime types.Endpoint.out(.ep0);

    var dev: TestDevice = .{
        .interface = .{ .vtable = &TestDevice.vtable_control_out },
        .packet_size = 8,
    };
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));

    // The first packet of 20 bytes, then the bus is reset.
    ctl.on_setup_req(&dev.interface, &test_data_request(1, 20));
    dev.rx_packet = &.{ 1, 2, 3, 4, 5, 6, 7, 8 };
    ctl.on_buffer(&dev.interface, ep0_out);
    ctl.on_bus_reset(&dev.interface);
    const written = dev.written;
    const listened = dev.listened;

    // A packet on EP0 OUT now belongs to nothing. It would be the second of three, after
    // which the controller listens for the third: it does not, and it answers nothing.
    dev.rx_packet = &.{ 9, 10, 11, 12, 13, 14, 15, 16 };
    ctl.on_buffer(&dev.interface, ep0_out);
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqual(listened, dev.listened);

    // Configured again, the next control write starts from its own first byte.
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const driver = &ctl.drivers().?.data;
    try std.testing.expectEqual(null, driver.data_len);
    ctl.on_setup_req(&dev.interface, &test_data_request(1, 4));
    dev.rx_packet = &.{ 21, 22, 23, 24 };
    ctl.on_buffer(&dev.interface, ep0_out);
    try std.testing.expectEqualSlices(u8, &.{ 21, 22, 23, 24 }, driver.data[0..driver.data_len.?]);
}

test "software EP0 delivers a control write before acknowledging it" {
    const Controller = DeviceController(
        test_options(),
        &.{test_configuration(.{ .serial = drivers.CDC{} })},
    );
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const set_line_coding: types.SetupPacket = .{
        .request_type = @bitCast(@as(u8, 0x21)),
        .request = 0x20,
        .value = .from(0),
        .index = .from(0),
        .length = .from(7),
    };
    dev.control.setup(&set_line_coding);
    const written = dev.written;
    ctl.on_setup_req(&dev.interface, &set_line_coding);
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expect(dev.control.out_packet());
    dev.rx_packet = &.{ 0x00, 0xc2, 0x01, 0x00, 0, 0, 8 }; // 115200, 8N1
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expect(!dev.control.needs_stall());
    try std.testing.expect(!dev.control.out_data);
    try std.testing.expectEqual(written + 1, dev.written);
    try std.testing.expectEqual(0, dev.last_written_len);

    // An incomplete line coding is refused after the data callback, rather than ACKed.
    dev.control.setup(&set_line_coding);
    ctl.on_setup_req(&dev.interface, &set_line_coding);
    try std.testing.expect(dev.control.out_packet());
    dev.rx_packet = &.{ 1, 2, 3 };
    ctl.on_buffer(&dev.interface, .out(.ep0));
    try std.testing.expect(dev.control.needs_stall());
}

test "software EP0 stalls unhandled requests and clears the decision at SETUP" {
    const Controller = DeviceController(
        test_options(),
        &.{test_configuration(.{ .serial = drivers.CDC{} })},
    );
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_control_out } };
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    for ([_]u8{ 0x21, 0xa1 }) |request_type| {
        const unknown: types.SetupPacket = .{
            .request_type = @bitCast(request_type),
            .request = 0xff,
            .value = .from(0),
            .index = .from(0),
            .length = .from(7),
        };
        dev.control.setup(&unknown);
        ctl.on_setup_req(&dev.interface, &unknown);
        try std.testing.expect(dev.control.needs_stall());
        const get = test_get_descriptor(0x0100, 18);
        dev.control.setup(&get);
        ctl.on_setup_req(&dev.interface, &get);
        try std.testing.expect(!dev.control.needs_stall());
        try std.testing.expect(!dev.control.out_packet()); // status OUT
    }
}

fn suspend_test_controller(comptime remote_wakeup: bool) type {
    var options = test_options();
    options.device_capabilities.supports_remote_wakeup = remote_wakeup;
    options.on_suspend = SuspendTestEvents.on_suspend;
    options.on_resume = SuspendTestEvents.on_resume;
    return DeviceController(options, &.{Configuration(.{
        .attributes = .{ .self_powered = false, .can_remote_wakeup = remote_wakeup },
        .max_current_ma = 50,
    }, .{ .serial = drivers.CDC{} })});
}

const HaltTestController = DeviceController(test_options(), &.{test_configuration(.{ .serial = drivers.CDC{} })});
const halt_test_cdc = HaltTestController.config_descriptor.drv.serial;

fn test_standard_request(recipient: types.RequestType.Recipient, request: types.SetupRequest, index: u16, value: u16) types.SetupPacket {
    const read = request == .get_status;
    return .{
        .request_type = .{ .recipient = recipient, .type = .standard, .direction = if (read) .in else .out },
        .request = @backingInt(request),
        .value = .from(value),
        .index = .from(index),
        .length = .from(if (read) 2 else 0),
    };
}

fn test_endpoint_request(request: types.SetupRequest, ep: types.Endpoint) types.SetupPacket {
    return test_standard_request(.endpoint, request, @as(u8, @bitCast(ep)), 0);
}

fn expect_setup_reply(ctl: anytype, dev: *TestDevice, setup: types.SetupPacket, reply: ?[]const u8) !void {
    const writes = dev.written;
    dev.control.setup(&setup);
    ctl.on_setup_req(&dev.interface, &setup);
    try std.testing.expectEqual(reply == null, dev.control.needs_stall());
    try std.testing.expectEqual(writes + @intFromBool(reply != null), dev.written);
    if (reply) |bytes| try std.testing.expectEqualSlices(u8, bytes, dev.last_written_data[0..dev.last_written_len]);
}

test "endpoint halt requests change only the addressed endpoint and always clear its toggle" {
    var ctl: HaltTestController = .init;
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const in = halt_test_cdc.ep_in.endpoint;
    const out = halt_test_cdc.ep_out.endpoint;

    for ([_]types.Endpoint{ in, out }) |ep| {
        const calls = dev.stall_calls;
        try expect_setup_reply(&ctl, &dev, test_endpoint_request(.set_feature, ep), ack);
        try std.testing.expect(dev.interface.halted.contains(ep));
        try std.testing.expect(dev.stalled.contains(ep));
        try std.testing.expectEqual(ep, dev.last_stall_ep.?);
        try expect_setup_reply(&ctl, &dev, test_endpoint_request(.set_feature, ep), ack);
        try std.testing.expectEqual(calls + 1, dev.stall_calls);
        try expect_setup_reply(&ctl, &dev, test_endpoint_request(.get_status, ep), &.{ 1, 0 });
        try expect_setup_reply(&ctl, &dev, test_endpoint_request(.get_status, if (ep.dir == .in) out else in), &.{ 0, 0 });

        for (0..2) |_| {
            try expect_setup_reply(&ctl, &dev, test_endpoint_request(.clear_feature, ep), ack);
            try std.testing.expect(!dev.interface.halted.contains(ep));
            try std.testing.expect(!dev.stalled.contains(ep));
            try std.testing.expectEqual(ep, dev.last_stall_ep.?);
        }
        // Both clears call the port to reset the data toggle, including the second clear.
        try std.testing.expectEqual(calls + 3, dev.stall_calls);
        try expect_setup_reply(&ctl, &dev, test_endpoint_request(.get_status, ep), &.{ 0, 0 });
    }
}

test "endpoint halt requests report a port failure as a request error" {
    var ctl: HaltTestController = .init;
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const ep = halt_test_cdc.ep_in.endpoint;

    dev.stall_error = error.NotSupported;
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.set_feature, ep), nak);
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.clear_feature, ep), nak);
    try std.testing.expectError(error.NotSupported, dev.interface.ep_halt(ep));
    try std.testing.expectEqual(3, dev.stall_calls);
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.get_status, ep), &.{ 0, 0 });

    dev.stall_error = null;
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.set_feature, ep), ack);
    dev.stall_error = error.Unavailable;
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.clear_feature, ep), nak);
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.get_status, ep), &.{ 1, 0 });
}

test "endpoint requests reject unopened addresses and validate EP0 and legacy port requests" {
    var ctl: HaltTestController = .init;
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    const in = halt_test_cdc.ep_in.endpoint;
    for ([_]types.SetupRequest{ .get_status, .set_feature, .clear_feature }) |request| {
        try expect_setup_reply(&ctl, &dev, test_endpoint_request(request, in), nak);
    }
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    for ([_]types.SetupRequest{ .get_status, .set_feature, .clear_feature }) |request| {
        try expect_setup_reply(&ctl, &dev, test_endpoint_request(request, .in(.ep15)), nak);
    }
    for ([_]types.Endpoint{ .in(.ep0), .out(.ep0) }) |ep0| {
        try expect_setup_reply(&ctl, &dev, test_endpoint_request(.get_status, ep0), &.{ 0, 0 });
        try expect_setup_reply(&ctl, &dev, test_endpoint_request(.set_feature, ep0), nak);
        try expect_setup_reply(&ctl, &dev, test_endpoint_request(.clear_feature, ep0), ack);
    }
    var invalid = test_endpoint_request(.get_status, in);
    invalid.index = .from(invalid.index.native() | 0x100);
    try expect_setup_reply(&ctl, &dev, invalid, nak);
    invalid = test_endpoint_request(.get_status, in);
    invalid.length = .from(1);
    try expect_setup_reply(&ctl, &dev, invalid, nak);
    invalid = test_endpoint_request(.set_feature, in);
    invalid.value = .from(0x100);
    try expect_setup_reply(&ctl, &dev, invalid, nak);
    invalid = test_endpoint_request(.clear_feature, in);
    invalid.length = .from(1);
    try expect_setup_reply(&ctl, &dev, invalid, nak);
    try std.testing.expectEqual(0, dev.stall_calls);

    var legacy_ctl: HaltTestController = .init;
    var legacy: TestDevice = .{};
    legacy_ctl.on_setup_req(&legacy.interface, &test_set_configuration(1));
    try expect_setup_reply(&legacy_ctl, &legacy, test_endpoint_request(.get_status, in), &.{ 0, 0 });
    try expect_setup_reply(&legacy_ctl, &legacy, test_endpoint_request(.set_feature, in), nak);
    try expect_setup_reply(&legacy_ctl, &legacy, test_endpoint_request(.clear_feature, in), nak);
    try std.testing.expectError(error.NotSupported, legacy.interface.ep_halt(in));
}

test "isochronous endpoints have no halt feature" {
    var ctl: HaltTestController = .init;
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const iso: types.Endpoint = .in(.ep5);
    dev.interface.ep_open(&.{
        .endpoint = iso,
        .attributes = .{ .transfer_type = .Isochronous, .usage = .data },
        .max_packet_size = .from(64),
        .interval = 1,
    });

    // USB 2.0 §5.6.5: no handshake, so no Halt. Requests are refused and the status stays clear.
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.set_feature, iso), nak);
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.clear_feature, iso), nak);
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.get_status, iso), &.{ 0, 0 });
    try std.testing.expectError(error.NotSupported, dev.interface.ep_halt(iso));
    try std.testing.expect(!dev.interface.halted.contains(iso));
    try std.testing.expectEqual(0, dev.stall_calls);

    // Reopening the same number as a bulk endpoint makes it haltable again.
    dev.interface.ep_open(&.bulk(iso, 64));
    try dev.interface.ep_halt(iso);
    try std.testing.expect(dev.interface.halted.contains(iso));
}

test "class halt rejects unopened endpoints, EP0 and calls during configuration init" {
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    const ep = halt_test_cdc.ep_in.endpoint;
    try std.testing.expectError(error.NotOpen, dev.interface.ep_halt(ep));

    // Mark EP0 open to exercise the EP0 guard independently of the opened check.
    for ([_]types.Endpoint{ .in(.ep0), .out(.ep0) }) |ep0| {
        dev.interface.opened.set(ep0, true);
        try std.testing.expectError(error.NotOpen, dev.interface.ep_halt(ep0));
    }

    dev.interface.opened.set(ep, true);
    dev.interface.configuring = true;
    try std.testing.expectError(error.NotOpen, dev.interface.ep_halt(ep));

    try std.testing.expectEqual(0, dev.stall_calls);
    try std.testing.expectEqual(0, dev.interface.halted.bits.count());
}

test "configuration selection and bus reset retire endpoint halts" {
    var ctl: HaltTestController = .init;
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    const endpoints = [_]types.Endpoint{ halt_test_cdc.ep_in.endpoint, halt_test_cdc.ep_out.endpoint };
    for (0..3) |step| {
        ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
        for (endpoints) |ep| try dev.interface.ep_halt(ep);
        switch (step) {
            0 => ctl.on_setup_req(&dev.interface, &test_set_configuration(1)),
            1 => ctl.on_setup_req(&dev.interface, &test_set_configuration(0)),
            2 => ctl.on_bus_reset(&dev.interface),
            else => unreachable,
        }
        for (endpoints) |ep| {
            try std.testing.expect(!dev.interface.halted.contains(ep));
            try std.testing.expect(!dev.stalled.contains(ep));
            try std.testing.expectEqual(step == 0, dev.interface.opened.contains(ep));
            try expect_setup_reply(&ctl, &dev, test_endpoint_request(.get_status, ep), if (step == 0) &.{ 0, 0 } else nak);
        }
    }
}

test "reopening a halted endpoint in the active configuration clears its halt" {
    var ctl: HaltTestController = .init;
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const desc = &halt_test_cdc.ep_in;
    const ep = desc.endpoint;
    try dev.interface.ep_halt(ep);
    try dev.interface.ep_halt(halt_test_cdc.ep_out.endpoint);
    dev.interface.ep_open(desc);

    try std.testing.expect(dev.interface.opened.contains(ep));
    try std.testing.expect(!dev.stalled.contains(ep));
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.get_status, ep), &.{ 0, 0 });
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.get_status, halt_test_cdc.ep_out.endpoint), &.{ 1, 0 });
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.set_feature, ep), ack);
    try std.testing.expect(dev.stalled.contains(ep));
    try std.testing.expectEqual(3, dev.stall_calls);
}

test "device feature requests use all of wValue and report the remote wakeup enable bit" {
    const get = test_standard_request(.device, .get_status, 0, 0);
    var disabled: HaltTestController = .init;
    var enabled: suspend_test_controller(true) = .init;
    var dev: TestDevice = .{};
    for ([_]types.SetupRequest{ .set_feature, .clear_feature }) |request| {
        try expect_setup_reply(&disabled, &dev, test_standard_request(.device, request, 0, 1), nak);
        for ([_]u16{ 0, 0x0100, 0x0101 }) |invalid|
            try expect_setup_reply(&enabled, &dev, test_standard_request(.device, request, 0, invalid), nak);
    }
    try expect_setup_reply(&disabled, &dev, get, &.{ 0, 0 });
    try expect_setup_reply(&enabled, &dev, get, &.{ 0, 0 });
    const set = test_standard_request(.device, .set_feature, 0, 1);
    try expect_setup_reply(&enabled, &dev, set, ack);
    for ([_]u16{ 1, 1, 0 }) |value| {
        try expect_setup_reply(&enabled, &dev, test_set_configuration(value), ack);
        try expect_setup_reply(&enabled, &dev, get, &.{ 2, 0 });
    }
    try expect_setup_reply(&enabled, &dev, test_standard_request(.device, .clear_feature, 0, 1), ack);
    try expect_setup_reply(&enabled, &dev, get, &.{ 0, 0 });
    try expect_setup_reply(&enabled, &dev, set, ack);
    enabled.on_bus_reset(&dev.interface);
    try expect_setup_reply(&enabled, &dev, get, &.{ 0, 0 });
}

test "clearing an unhalted CDC OUT endpoint preserves its pending packet" {
    const out = halt_test_cdc.ep_out.endpoint;
    var ctl: HaltTestController = .init;
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    try expect_setup_reply(&ctl, &dev, test_set_configuration(1), ack);
    const serial = &ctl.drivers().?.serial;

    dev.rx_packet = "abc";
    dev.pending_out = out;
    try expect_setup_reply(&ctl, &dev, test_endpoint_request(.clear_feature, out), ack);
    if (dev.pending_out != null) ctl.on_buffer(&dev.interface, out);

    var received: [3]u8 = undefined;
    try std.testing.expectEqual(0, serial.read(&received)); // Stage the completed packet from the HAL.
    try std.testing.expectEqualStrings("abc", received[0..serial.read(&received)]);
    try std.testing.expectEqual(0, serial.read(&received));
}

const SuspendTestEvents = struct {
    var events: [8]u8 = undefined;
    var len: usize = 0;

    fn on_suspend() void {
        events[len] = 's';
        len += 1;
    }

    fn on_resume() void {
        events[len] = 'r';
        len += 1;
    }

    fn expect(expected: []const u8) !void {
        try std.testing.expectEqualStrings(expected, events[0..len]);
    }
};

fn test_remote_wakeup_feature(request: types.SetupRequest) types.SetupPacket {
    return test_standard_request(.device, request, 0, @backingInt(types.FeatureSelector.DeviceRemoteWakeup));
}

test "remote wakeup feature requests require an advertised capability" {
    inline for ([_]bool{ false, true }) |advertised| {
        SuspendTestEvents.len = 0;
        var ctl: suspend_test_controller(advertised) = .init;
        var dev: TestDevice = .{};
        for ([_]types.SetupRequest{ .set_feature, .clear_feature }) |request| {
            ctl.on_suspend(&dev.interface);
            try expect_setup_reply(&ctl, &dev, test_remote_wakeup_feature(request), if (advertised) ack else nak);
            try std.testing.expect(!ctl.suspended());
        }
        try SuspendTestEvents.expect("srsr");
    }
}

test "remote wakeup status survives configuration selection and clears on reset" {
    SuspendTestEvents.len = 0;
    var ctl: suspend_test_controller(true) = .init;
    var dev: TestDevice = .{};
    const get = test_standard_request(.device, .get_status, 0, 0);
    try expect_setup_reply(&ctl, &dev, test_remote_wakeup_feature(.set_feature), ack);
    for ([_]u16{ 1, 1, 0 }) |value| {
        ctl.on_suspend(&dev.interface);
        try expect_setup_reply(&ctl, &dev, test_set_configuration(value), ack);
        try std.testing.expect(!ctl.suspended());
        try expect_setup_reply(&ctl, &dev, get, &.{ 2, 0 });
    }
    ctl.on_suspend(&dev.interface);
    ctl.on_bus_reset(&dev.interface);
    try expect_setup_reply(&ctl, &dev, get, &.{ 0, 0 });
    try SuspendTestEvents.expect("srsrsrsr");
}

test "bus reset reports resume from suspend and from a wakeup in progress" {
    for ([_]bool{ false, true }) |waking| {
        SuspendTestEvents.len = 0;
        var ctl: suspend_test_controller(true) = .init;
        var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_wakeup } };
        ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
        try expect_setup_reply(&ctl, &dev, test_remote_wakeup_feature(.set_feature), ack);
        ctl.on_suspend(&dev.interface);
        if (waking) try ctl.remote_wakeup(&dev.interface);
        ctl.on_bus_reset(&dev.interface);
        try std.testing.expect(!ctl.suspended());
        try std.testing.expect(ctl.drivers() == null);
        ctl.on_resume(&dev.interface);
        try SuspendTestEvents.expect("sr");
    }
}

test "remote wakeup checks phase, support, configuration and host permission in order" {
    SuspendTestEvents.len = 0;
    var ctl: suspend_test_controller(true) = .init;
    var dev: TestDevice = .{};
    try std.testing.expectError(error.NotSuspended, ctl.remote_wakeup(&dev.interface));
    ctl.on_suspend(&dev.interface);
    try std.testing.expectError(error.NotSupported, ctl.remote_wakeup(&dev.interface));
    dev.interface.vtable = &TestDevice.vtable_wakeup;
    try std.testing.expectError(error.NotConfigured, ctl.remote_wakeup(&dev.interface));
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    ctl.on_suspend(&dev.interface);
    try std.testing.expectError(error.NotEnabledByHost, ctl.remote_wakeup(&dev.interface));
    try std.testing.expectEqual(0, dev.resume_calls);

    try expect_setup_reply(&ctl, &dev, test_remote_wakeup_feature(.set_feature), ack);
    ctl.on_suspend(&dev.interface);
    for ([_]RemoteWakeupError{ error.Timeout, error.NotSuspended }) |err| {
        dev.signal_error = err;
        try std.testing.expectError(err, ctl.remote_wakeup(&dev.interface));
        try std.testing.expect(ctl.suspended());
    }
    dev.signal_error = null;
    try ctl.remote_wakeup(&dev.interface);
    try std.testing.expect(ctl.suspended());
    dev.signal_error = error.NotSuspended;
    try std.testing.expectError(error.NotSuspended, ctl.remote_wakeup(&dev.interface));
    try std.testing.expectEqual(4, dev.resume_calls);
    dev.signal_error = null;
    try ctl.remote_wakeup(&dev.interface);
    try std.testing.expect(ctl.suspended());
    try std.testing.expectEqual(5, dev.resume_calls);
}

test "a remote wakeup and repeated events preserve one resume per suspend" {
    SuspendTestEvents.len = 0;
    var ctl: suspend_test_controller(true) = .init;
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_wakeup } };
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    try expect_setup_reply(&ctl, &dev, test_remote_wakeup_feature(.set_feature), ack);
    const serial = &ctl.drivers().?.serial;
    try std.testing.expectEqual(1, serial.write("x"));
    try std.testing.expect(serial.flush());
    ctl.on_resume(&dev.interface);
    ctl.on_suspend(&dev.interface);
    ctl.on_suspend(&dev.interface);
    try ctl.remote_wakeup(&dev.interface);
    ctl.on_buffer(&dev.interface, suspend_test_controller(true).config_descriptor.drv.serial.ep_in.endpoint);
    try std.testing.expect(ctl.suspended());
    try SuspendTestEvents.expect("s");
    ctl.on_suspend(&dev.interface);
    try ctl.remote_wakeup(&dev.interface);
    try SuspendTestEvents.expect("s");

    try expect_setup_reply(&ctl, &dev, test_standard_request(.device, .get_status, 0, 0), &.{ 2, 0 });
    try std.testing.expect(!ctl.suspended());
    ctl.on_resume(&dev.interface);
    try SuspendTestEvents.expect("sr");
    ctl.on_suspend(&dev.interface);
    ctl.on_resume(&dev.interface);
    try SuspendTestEvents.expect("srsr");
}

test "a class halt calls only ep_set_stall and leaves CDC awaiting completion" {
    const in = halt_test_cdc.ep_in.endpoint;
    var ctl: HaltTestController = .init;
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const serial = &ctl.drivers().?.serial;
    try std.testing.expectEqual(5, serial.write("first"));
    try std.testing.expect(serial.flush());

    const writes = dev.written;
    const listens = dev.listened;
    const reads = dev.read_calls;
    const address = dev.address;
    dev.record_endpoint_calls = true;
    try dev.interface.ep_halt(in);
    try dev.interface.ep_halt(in);
    try std.testing.expectEqualStrings("s", dev.endpoint_calls[0..dev.endpoint_calls_len]);
    try std.testing.expectEqual(writes, dev.written);
    try std.testing.expectEqual(listens, dev.listened);
    try std.testing.expectEqual(reads, dev.read_calls);
    try std.testing.expectEqual(address, dev.address);

    try std.testing.expectEqual(4, serial.write("next"));
    try std.testing.expect(!serial.flush());
    ctl.on_buffer(&dev.interface, in);
    try std.testing.expect(serial.flush());
}

test "SET_CONFIGURATION with the current value opens the endpoints again" {
    const Controller = DeviceController(
        test_options(),
        &.{test_configuration(.{ .serial = drivers.CDC{} })},
    );
    var dev: TestDevice = .{};
    var ctl: Controller = .init;

    // Three endpoints: notification IN, data OUT, data IN. The driver listens once on start.
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    try std.testing.expectEqual(3, dev.opened);
    try std.testing.expectEqual(1, dev.listened);

    try expect_setup_reply(&ctl, &dev, test_line_state(1), ack);
    try std.testing.expectEqual(drivers.CDC.Runtime.Phase.open, ctl.drivers().?.serial.session().phase);

    // The host selects the same configuration again, which puts its data toggles back at
    // DATA0. Only `ep_open` does that on the device's side, and the driver starts over.
    const generation = ctl.get_configuration_generation();
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    try std.testing.expect(ctl.drivers() != null);
    try std.testing.expectEqual(6, dev.opened);
    try std.testing.expectEqual(2, dev.listened);
    try std.testing.expect(ctl.get_configuration_generation() != generation);
    try std.testing.expect(!ctl.drivers().?.serial.session().dtr);
    try std.testing.expectEqual(drivers.CDC.Runtime.Phase.initial, ctl.drivers().?.serial.session().phase);

    // Deselecting twice opens nothing and leaves no driver.
    ctl.on_setup_req(&dev.interface, &test_set_configuration(0));
    ctl.on_setup_req(&dev.interface, &test_set_configuration(0));
    try std.testing.expect(ctl.drivers() == null);
    try std.testing.expectEqual(6, dev.opened);
}

fn test_line_state(value: u16) types.SetupPacket {
    return .{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .out },
        .request = @backingInt(drivers.CDC.ManagementRequestType.SetControlLineState),
        .index = .from(halt_test_cdc.itf_notifi.interface_number),
        .length = .from(0),
        .value = .from(value),
    };
}

test "the configuration generation changes at every accepted selection and reset only" {
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    var ctl: HaltTestController = .init;
    var last = ctl.get_configuration_generation();
    const Step = enum { select, reselect, refused, line_state, deselect, deselect_again, reset };
    for ([_]Step{ .select, .reselect, .refused, .line_state, .deselect, .deselect_again, .select, .reset }) |step| {
        switch (step) {
            .select, .reselect => ctl.on_setup_req(&dev.interface, &test_set_configuration(1)),
            .refused => try expect_setup_reply(&ctl, &dev, test_set_configuration(2), nak),
            .line_state => try expect_setup_reply(&ctl, &dev, test_line_state(1), ack),
            .deselect, .deselect_again => ctl.on_setup_req(&dev.interface, &test_set_configuration(0)),
            .reset => ctl.on_bus_reset(&dev.interface),
        }
        const now = ctl.get_configuration_generation();
        try std.testing.expectEqual(step == .refused or step == .line_state, now == last);
        last = now;
    }
}

test "a DTR edge that detaches retires the configuration in software with no reply" {
    var dev: TestDevice = .{
        .interface = .{ .vtable = &TestDevice.vtable_halt, .retire_by_detach = true },
        .retire_fail_call = 1,
        .retire_error = error.Detached,
    };
    var ctl: HaltTestController = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    // The first rise on a detach controller retires nothing.
    try expect_setup_reply(&ctl, &dev, test_line_state(1), ack);
    try std.testing.expectEqual(0, dev.retire_calls);

    const generation = ctl.get_configuration_generation();
    const written = dev.written;
    const listened = dev.listened;
    dev.record_endpoint_calls = true;
    ctl.on_setup_req(&dev.interface, &test_line_state(0));
    try std.testing.expectEqual(DeviceInterface.Lifetime.detached, dev.interface.lifetime);
    try std.testing.expectEqualStrings("r", dev.endpoint_calls[0..dev.endpoint_calls_len]);
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expectEqual(listened, dev.listened);
    try std.testing.expectEqual(0, dev.closed);
    try std.testing.expect(ctl.drivers() == null);
    try std.testing.expect(ctl.get_configuration_generation() != generation);
    try std.testing.expect(!dev.interface.opened.contains(halt_test_cdc.ep_in.endpoint));

    // The fresh attachment's reset starts a new lifetime without closing old endpoints.
    ctl.on_bus_reset(&dev.interface);
    try std.testing.expect(dev.interface.live());
    try std.testing.expectEqual(0, dev.closed);
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    try std.testing.expectEqual(drivers.CDC.Runtime.Phase.initial, ctl.drivers().?.serial.session().phase);
}

test "a close at the touch rate that detaches is read under the next configuration" {
    var dev: TestDevice = .{
        .interface = .{ .vtable = &TestDevice.vtable_halt, .retire_by_detach = true },
        .retire_fail_call = 1,
        .retire_error = error.Detached,
    };
    var ctl: HaltTestController = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    var coding: drivers.CDC.LineCoding = .init;
    coding.bit_rate = .from(drivers.CDC.touch_bit_rate);
    ctl.on_setup_req(&dev.interface, &.{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .out },
        .request = @backingInt(drivers.CDC.ManagementRequestType.SetLineCoding),
        .value = .from(0),
        .index = .from(halt_test_cdc.itf_notifi.interface_number),
        .length = .from(@sizeOf(drivers.CDC.LineCoding)),
    });
    dev.rx_packet = std.mem.asBytes(&coding);
    ctl.on_buffer(&dev.interface, comptime types.Endpoint.out(.ep0));
    try std.testing.expectEqual(drivers.CDC.touch_bit_rate, ctl.drivers().?.serial.line_coding.bit_rate.native());
    try expect_setup_reply(&ctl, &dev, test_line_state(1), ack);

    // The fall detaches: the configuration is retired in software, then the fresh
    // attachment is reset and configured again.
    ctl.on_setup_req(&dev.interface, &test_line_state(0));
    try std.testing.expect(ctl.drivers() == null);
    ctl.on_bus_reset(&dev.interface);
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));

    const serial = &ctl.drivers().?.serial;
    try std.testing.expectEqual(drivers.CDC.LineCoding.init.bit_rate.native(), serial.line_coding.bit_rate.native());
    try std.testing.expectEqual(drivers.CDC.Closes{ .count = 1, .touches = 1 }, serial.closes());
}

test "a reset inside a DTR edge hides the drivers until the reset branch retires them once" {
    inline for (.{ 1, 2 }) |fail_call| {
        var dev: TestDevice = .{
            .interface = .{ .vtable = &TestDevice.vtable_halt },
            .retire_fail_call = fail_call,
            .retire_error = error.Unavailable,
        };
        var ctl: HaltTestController = .init;
        ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
        const generation = ctl.get_configuration_generation();
        const written = dev.written;
        ctl.on_setup_req(&dev.interface, &test_line_state(1));
        try std.testing.expectEqual(fail_call, dev.retire_calls);
        try std.testing.expectEqual(DeviceInterface.Lifetime.unavailable, dev.interface.lifetime);
        try std.testing.expectEqual(written, dev.written);
        try std.testing.expect(ctl.drivers() == null);
        try std.testing.expectEqual(0, dev.closed);

        ctl.on_bus_reset(&dev.interface);
        try std.testing.expectEqual(1, dev.closed);
        try std.testing.expect(dev.interface.live());
        try std.testing.expect(ctl.drivers() == null);
        try std.testing.expectEqual(generation +% 1, ctl.get_configuration_generation());
    }
}

test "a reset latched after a DTR edge retired the pair withholds the reply" {
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt }, .reset_after_retire = true };
    var ctl: HaltTestController = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const written = dev.written;
    ctl.on_setup_req(&dev.interface, &test_line_state(1));
    try std.testing.expectEqual(2, dev.retire_calls);
    try std.testing.expectEqual(written, dev.written);
    try std.testing.expect(!dev.control.needs_stall());
}

test "completions are not dispatched once the port revoked the configuration" {
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    var ctl: HaltTestController = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    const serial = &ctl.drivers().?.serial;
    try std.testing.expectEqual(4, serial.write("data"));
    try std.testing.expect(serial.flush());
    try std.testing.expect(!serial.session().tx_idle);
    dev.interface.revoke(.unavailable);
    ctl.on_buffer(&dev.interface, halt_test_cdc.ep_in.endpoint);
    try std.testing.expect(!serial.session().tx_idle);
    try std.testing.expectEqual(drivers.CDC.Runtime.Phase.fault, serial.session().phase);
}

test "SET_CONFIGURATION stalls unadvertised values without touching endpoints" {
    const advertised = HaltTestController.config_descriptor.first.configuration_value;
    const ep = halt_test_cdc.ep_in.endpoint;
    var dev: TestDevice = .{ .interface = .{ .vtable = &TestDevice.vtable_halt } };
    var ctl: HaltTestController = .init;
    for ([_]u16{ 0, advertised }) |selected| {
        try expect_setup_reply(&ctl, &dev, test_set_configuration(selected), ack);
        if (selected != 0) try expect_setup_reply(&ctl, &dev, test_endpoint_request(.set_feature, ep), ack);
        const opened = dev.opened;
        const closed = dev.closed;
        for ([_]u16{ 2, 0x0101 }) |invalid| {
            try expect_setup_reply(&ctl, &dev, test_set_configuration(invalid), nak);
            try std.testing.expectEqual(opened, dev.opened);
            try std.testing.expectEqual(closed, dev.closed);
            try std.testing.expectEqual(selected != 0, ctl.drivers() != null);
            try expect_setup_reply(&ctl, &dev, test_endpoint_request(.get_status, ep), if (selected != 0) &.{ 1, 0 } else nak);
        }
    }
}

test "reconfiguration and deconfiguration close the old endpoints before reuse" {
    const Controller = DeviceController(
        test_options(),
        &.{test_configuration(.{ .serial = drivers.CDC{} })},
    );
    var dev: TestDevice = .{ .record_endpoint_calls = true };
    var ctl: Controller = .init;
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    try std.testing.expectEqual(0, dev.closed);
    try std.testing.expect(dev.data_armed);
    // OUT opens before init listens, then the two IN endpoints open.
    try std.testing.expectEqualStrings("oloo", dev.endpoint_calls[0..dev.endpoint_calls_len]);
    ctl.on_setup_req(&dev.interface, &test_set_configuration(1));
    try std.testing.expectEqual(1, dev.closed);
    // Closure must precede both reuse (open) and the new driver's listen.
    try std.testing.expectEqualStrings("oloocoloo", dev.endpoint_calls[0..dev.endpoint_calls_len]);
    ctl.on_setup_req(&dev.interface, &test_set_configuration(0));
    try std.testing.expectEqual(2, dev.closed);
    try std.testing.expect(!dev.data_armed);
    try std.testing.expectEqualStrings("oloocolooc", dev.endpoint_calls[0..dev.endpoint_calls_len]);
    ctl.on_setup_req(&dev.interface, &test_set_configuration(0));
    try std.testing.expectEqual(2, dev.closed);
}
