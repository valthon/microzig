//! Line framing and bounded USB writes for the CDC examples.
const microzig = @import("microzig");
const nrf = microzig.hal;
const time = nrf.time;
const CDC = microzig.core.usb.drivers.CDC;

pub const Lines = @import("lines").Lines;

/// One configuration of the device and one CDC terminal session within it. Text that belongs to
/// an identity is never sent under another: callers capture it when an operation starts and
/// carry it through every write of that operation.
pub const Identity = packed struct(u64) {
    configuration: u32,
    session: u32,

    pub fn eql(a: ?Identity, b: ?Identity) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return x.configuration == y.configuration and x.session == y.session;
    }

    /// The identity as the connection number `Lines.sync` takes: equal only for equal identities.
    pub fn key(of: ?Identity) ?u64 {
        return if (of) |x| @bitCast(x) else null;
    }

    /// The identity that `key` made `connection`, such as the one a `Lines` last saw.
    pub fn from_key(connection: ?u64) ?Identity {
        return if (connection) |x| @bitCast(x) else null;
    }
};

pub fn poll(device: *nrf.usbd.USBD, controller: anytype) void {
    device.poll(controller);
    // USBD can tear down on VBUS loss without notifying the controller. The
    // CDC-only controller owns fixed storage, so drop its old configuration.
    // A new connection must enumerate before the watchdog is fed again.
    // Carry the configuration identity across, so that the old one never comes back.
    if (!device.is_connected() and controller.drivers() != null) {
        const generation = controller.get_configuration_generation();
        controller.* = .init;
        controller.configuration_generation = generation +% 1;
    }
}

/// Borrow this runtime only until the next poll.
pub fn serial(device: *const nrf.usbd.USBD, controller: anytype) ?*CDC.Runtime {
    if (!device.is_connected()) return null;
    const drivers = controller.drivers() orelse return null;
    return &drivers.serial;
}

/// The current identity, or null without a configured CDC runtime. It changes only in `poll`.
pub fn identity(device: *const nrf.usbd.USBD, controller: anytype) ?Identity {
    const cdc = serial(device, controller) orelse return null;
    return .{ .configuration = controller.get_configuration_generation(), .session = cdc.session().generation };
}

/// The runtime, while `owner` is still the current identity.
pub fn serial_for(device: *const nrf.usbd.USBD, controller: anytype, owner: Identity) ?*CDC.Runtime {
    if (!Identity.eql(identity(device, controller), owner)) return null;
    return serial(device, controller);
}

/// Stop after 100 ms without accepting any new bytes. `owner` is the identity of the operation
/// the bytes belong to. Returns false, with the rest dropped, once it is no longer current:
/// the USB connection, the configuration or the terminal session changed.
pub fn write_all(device: *nrf.usbd.USBD, controller: anytype, owner: Identity, bytes: []const u8) bool {
    var last_progress = time.get_time_since_boot().to_us();
    var rest = bytes;
    while (serial_for(device, controller, owner)) |cdc| {
        const accepted = cdc.write(rest);
        rest = rest[accepted..];
        if (rest.len == 0 and cdc.flush()) return true;
        const now = time.get_time_since_boot().to_us();
        if (accepted != 0) {
            last_progress = now;
        } else if (now - last_progress >= 100_000) {
            return true;
        }
        poll(device, controller);
    }
    return false;
}
