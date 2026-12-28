//! Console output on a USBHS CDC serial port, polled from the main loop.

const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const usb = microzig.core.usb;

// The USBHS HAL keeps the first 64 bytes of the pool for itself, gives EP0 64 and every other
// endpoint 512 (`init` and `ep_open` in hals/usbhs.zig). CDC opens three: notification IN,
// data OUT and data IN.
const Device = hal.usb.Polled(.{}, .{ .prefer_high_speed = false, .buffer_bytes = 64 + 64 + 3 * 512 });
const Controller = usb.DeviceController(.{
    .bcd_usb = .v2_00,
    .device_triple = .unspecified,
    .vendor = .{ .id = 0x1209, .str = "MicroZig" },
    .product = .{ .id = 0x0001, .str = "CH32V307 console" },
    .bcd_device = .v1_00,
    .serial = "someserial",
    .device_capabilities = Device.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 200 },
    .{ .serial = usb.drivers.CDC{} },
)});

var device: Device = undefined;
var controller: Controller = .init;

pub fn init() void {
    hal.clocks.enable_usbhs_clock(.{
        .ref_source = .hse,
        .ref_source_hz = microzig.board.clock_preset.hse_frequency.?,
    });
    device.init();
}

/// A terminal session: the core configuration generation and the CDC session generation.
/// Bytes queued for one session never reach another.
pub const Identity = struct {
    configuration: u32,
    session: u32,

    pub fn eql(a: ?Identity, b: ?Identity) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return x.configuration == y.configuration and x.session == y.session;
    }
};

/// The current session, or null while the device is not configured.
pub fn identity() ?Identity {
    const drivers = controller.drivers() orelse return null;
    return .{
        .configuration = controller.get_configuration_generation(),
        .session = drivers.serial.session().generation,
    };
}

/// How long DTR must stay set before output starts. On a Windows host with pyserial, the
/// first bytes sent right after DTR rose were lost, likely to the purge pyserial does on open.
const open_settle_ms = 200;
var dtr_since_ms: ?u64 = null;
var open = false;
/// The session `dtr_since_ms` and `open` describe.
var observed: ?Identity = null;

/// Whether a program on the host has had the port open (DTR set) for `open_settle_ms`
/// in the current session. Output waits for that: on a Windows host, lines sent before
/// the program opened the port never reached it.
pub fn is_open() bool {
    return open and observed != null and Identity.eql(observed, identity());
}

/// Advance USB, send buffered bytes and discard input. `now_ms` is any monotonic
/// millisecond clock.
pub fn poll(now_ms: u64) void {
    device.poll(false, &controller);
    const current = identity();
    if (!Identity.eql(current, observed)) {
        // A new configuration or session: the settle interval starts again at the DTR
        // rise seen in it, even when the host closed and reopened within this one poll.
        observed = current;
        dtr_since_ms = null;
        open = false;
    }
    const drivers = controller.drivers() orelse return;
    if (drivers.serial.session().phase == .open) {
        const since = dtr_since_ms orelse now_ms;
        dtr_since_ms = since;
        open = now_ms -% since >= open_settle_ms;
    } else {
        dtr_since_ms = null;
        open = false;
    }
    // Bytes are staged only while the port is settled open (`Port.is_writeable`). A DTR fall
    // drops any still staged (`CDC.retire`).
    if (open) _ = drivers.serial.flush();
    var discarded: [64]u8 = undefined;
    _ = drivers.serial.read(&discarded);
}

/// The session the bytes in a log queue belong to: the one they were queued for, or the
/// first open one that took any of them. Unowned bytes wait for the first open session.
pub const QueueOwner = struct {
    owner: ?Identity = null,

    /// Clear `queue` if the session its bytes belong to has ended.
    pub fn sync(self: *QueueOwner, queue: anytype) void {
        const owner = self.owner orelse return;
        if (Identity.eql(owner, identity())) return;
        queue.clear();
        self.owner = null;
    }

    /// Give the bytes in `queue`, and those queued after them, to `session`.
    pub fn bind(self: *QueueOwner, queue: anytype, session: Identity) void {
        self.sync(queue);
        if (self.owner == null) self.owner = session;
        std.debug.assert(Identity.eql(self.owner, session));
    }

    /// Send queued bytes to the current session while it is open; drop them once their
    /// session has ended.
    pub fn drain(self: *QueueOwner, queue: anytype) void {
        self.sync(queue);
        if (!is_open() or queue.len == 0) return;
        self.bind(queue, observed.?);
        queue.drain(Port{});
    }
};

pub const Port = struct {
    pub fn is_writeable(_: Port) bool {
        if (!is_open()) return false;
        const drivers = controller.drivers() orelse return false;
        return drivers.serial.tx_end < drivers.serial.tx_data.len;
    }

    pub fn write_byte(_: Port, byte: u8) void {
        const drivers = controller.drivers() orelse return;
        _ = drivers.serial.write(&.{byte});
    }
};
