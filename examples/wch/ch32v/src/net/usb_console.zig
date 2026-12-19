//! Console output on a USBHS CDC serial port, polled from the main loop.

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

/// How long DTR must stay set before output starts. On a Windows host with pyserial, the
/// first bytes sent right after DTR rose were lost, likely to the purge pyserial does on open.
const open_settle_ms = 200;
var dtr_since_ms: ?u64 = null;
var open = false;

/// Whether a program on the host has had the port open (DTR set) for `open_settle_ms`.
/// Output waits for that: on a Windows host, lines sent before the program opened the port
/// never reached it.
pub fn is_open() bool {
    return open and controller.drivers() != null;
}

/// Advance USB, send buffered bytes and discard input. `now_ms` is any monotonic
/// millisecond clock.
pub fn poll(now_ms: u64) void {
    device.poll(false, &controller);
    const drivers = controller.drivers() orelse {
        dtr_since_ms = null;
        open = false;
        return;
    };
    if (drivers.serial.dtr) {
        const since = dtr_since_ms orelse now_ms;
        dtr_since_ms = since;
        open = now_ms -% since >= open_settle_ms;
    } else {
        dtr_since_ms = null;
        open = false;
    }
    // Bytes staged before the port closed wait for the next settled open.
    if (open) _ = drivers.serial.flush();
    var discarded: [64]u8 = undefined;
    _ = drivers.serial.read(&discarded);
}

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
