const std = @import("std");
const microzig = @import("microzig");
const board = microzig.board;
const usb = microzig.core.usb;

/// The image runs USBD, and with it the EP0 gate service on vector 36 ("WCH PMA SETUP slot
/// against a merged data stage" in docs/design/usb-device.md).
/// The roots that use this console re-export it.
pub const ch32v_usbd = true;
const clock = microzig.hal.time;
const USB_Device = microzig.hal.usb.PolledConfigured(board.usb_setup, .{}, .{
    .bcd_usb = .v2_00,
    .device_triple = .unspecified,
    .vendor = .{ .id = 0x1209, .str = "MicroZig" },
    .product = .{ .id = 0x0001, .str = board.product_string },
    .bcd_device = .v1_00,
    .serial = board.selftest_serial_string,
    .device_capabilities = microzig.hal.usb.device_capabilities,
}, Configuration);
const Controller = USB_Device.Controller;

const Configuration = usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
    .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "Self-test CDC", .itf_data_str = "Self-test data" } },
);

var device: USB_Device = undefined;
var controller: Controller = .init;

pub fn init() void {
    board.init();
    device.init();
}

/// A terminal session: the core configuration generation and the CDC session generation.
const Identity = struct { configuration: u32, session: u32 };

/// The session whose byte started the current run. Its report goes only there.
var owner: ?Identity = null;

fn identity() ?Identity {
    const drivers = controller.drivers() orelse return null;
    return .{
        .configuration = controller.get_configuration_generation(),
        .session = drivers.serial.session().generation,
    };
}

/// Wait for a byte from the host so reset reports go to an open terminal: the
/// session that sent it.
pub fn wait_for_host() void {
    while (true) {
        device.poll(false, &controller);
        const current = identity() orelse continue;
        var command: [64]u8 = undefined;
        if (controller.drivers().?.serial.read(&command) != 0) {
            owner = current;
            return;
        }
    }
}

/// What one `read` took.
pub const Received = struct {
    bytes: []const u8 = "",
    /// The bytes come from another session than the last ones: a partial line belongs to
    /// a session that has ended.
    new_session: bool = false,
};

/// Takes what the host has sent, without waiting. The session that sent it owns the run
/// from then on, so `print` writes there.
pub fn read(buffer: []u8) Received {
    const current = identity() orelse return .{};
    const bytes = buffer[0..controller.drivers().?.serial.read(buffer)];
    if (bytes.len == 0) return .{};
    const new_session = !std.meta.eql(owner, @as(?Identity, current));
    owner = current;
    return .{ .bytes = bytes, .new_session = new_session };
}

/// The CDC port's closes at 1200 baud since image start and its terminal session, or null
/// while the device is not configured.
pub fn port() ?board.uf2_loader.Host.Port {
    const drivers = controller.drivers() orelse return null;
    return .{
        .touches = drivers.serial.closes().touches,
        .configuration = controller.get_configuration_generation(),
        .session = drivers.serial.session().generation,
    };
}

/// A bounded CDC write. Wait for packet completion so reset checks can start
/// as soon as this returns and the last line has reached the host. Returns
/// `error.Disconnected` once the session `wait_for_host` saw has ended.
pub fn print(comptime fmt: []const u8, args: anytype) error{ Disconnected, Timeout }!void {
    try print_checkpoint({}, fmt, args);
}

pub fn print_checkpoint(checkpoint: anytype, comptime fmt: []const u8, args: anytype) !void {
    const packet_size = microzig.hal.usb.device_capabilities.max_packet_size;
    comptime if (!@import("selftest_line.zig").fits(packet_size, fmt, @TypeOf(args)))
        @compileError("CDC report exceeds one packet: " ++ fmt);

    var buffer: [packet_size]u8 = undefined;
    const bytes = std.mem.print(&buffer, fmt ++ "\r\n", args) catch unreachable;
    const deadline = clock.deadline_after(.from_ms(1000));
    try queue_line(bytes, deadline);
    if (@TypeOf(checkpoint) != void) try checkpoint.queued();
    _ = try wait_tx_ready(deadline);
}

const Deadline = microzig.drivers.time.Deadline;
const Serial = @TypeOf(controller.drivers().?.serial);

noinline fn wait_tx_ready(deadline: Deadline) error{ Disconnected, Timeout }!*Serial {
    while (true) {
        try deadline.check(clock.get_time_since_boot());
        const current = identity() orelse return error.Disconnected;
        if (!std.meta.eql(current, owner orelse return error.Disconnected)) return error.Disconnected;
        const serial = &controller.drivers().?.serial;
        if (serial.tx_ready.load(.acquire)) return serial;
        device.poll(false, &controller);
    }
}

noinline fn queue_line(bytes: []const u8, deadline: Deadline) error{ Disconnected, Timeout }!void {
    const serial = try wait_tx_ready(deadline);
    // With the endpoint idle, the complete line fits in the empty staging
    // buffer and flush queues the entire line in one packet.
    const written = serial.write(bytes);
    const flushed = serial.flush();
    if (written != bytes.len or !flushed) unreachable;
}

pub fn check(pass: bool, comptime name: []const u8, comptime fmt: []const u8, args: anytype) !void {
    try check_checkpoint({}, pass, name, fmt, args);
}

pub fn check_checkpoint(checkpoint: anytype, pass: bool, comptime name: []const u8, comptime fmt: []const u8, args: anytype) !void {
    const verdict: *const [4]u8 = if (pass) "PASS" else "FAIL";
    try print_checkpoint(checkpoint, "{s} " ++ name ++ " " ++ fmt, .{verdict} ++ args);
}

pub fn poll() void {
    device.poll(false, &controller);
}

pub fn poll_for(duration: microzig.drivers.time.Duration) void {
    const deadline = clock.deadline_after(duration);
    while (true) {
        deadline.check(clock.get_time_since_boot()) catch return;
        poll();
    }
}

pub fn idle() noreturn {
    while (true) device.poll(false, &controller);
}

pub fn software_reset() noreturn {
    // RM V2.5 §9.5.4.5, PFIC configuration register KEY3 and RSTSYS.
    microzig.chip.peripherals.PFIC.CFGR.write(.{ .KEYCODE = 0xbeef, .RESETSYS = 1 });
    while (true) asm volatile ("nop");
}
