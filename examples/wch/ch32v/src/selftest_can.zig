//! Open USB CDC and send a byte to start the QT Py silent-loopback checks.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;
const can = hal.can;
const usb = microzig.core.usb;
const time = microzig.drivers.time;
const clock = hal.time;
const can_regs = microzig.chip.peripherals.CAN1;

pub const ch32v_can: can.Use = .can1;
/// The image runs USBD, and with it the EP0 gate service on vector 36 ("WCH PMA SETUP slot
/// against a merged data stage" in docs/design/usb-device.md).
pub const ch32v_usbd = true;
pub const std_options = microzig.std_options(.{});

pub const microzig_options: microzig.Options = .{ .hal = .{ .timebase = .systick } };

comptime {
    _ = microzig.export_startup();
}

const Configuration = usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
    .{ .serial = usb.drivers.CDC{} },
);
const Device = hal.usb.PolledConfigured(board.usb_setup, .{}, .{
    .device_triple = .unspecified,
    .vendor = .{ .id = 0x1209, .str = "MicroZig" },
    .product = .{ .id = 0x0001, .str = board.product_string },
    .bcd_device = .v1_00,
    .serial = board.selftest_serial_string,
    .device_capabilities = hal.usb.device_capabilities,
}, Configuration);
const Controller = Device.Controller;

const standard: can.Identifier = .{ .standard = 0x123 };
const extended: can.Identifier = .{ .extended = 0x1234567 };
const filters = [_]can.Filter{
    .{ .kind = .{ .mask32 = .{ .id = standard.pack(false), .mask = 0xffff_fffc } }, .fifo = .fifo0 },
    .{ .kind = .{ .mask32 = .{ .id = extended.pack(false), .mask = 0xffff_fffc } }, .fifo = .fifo1 },
};
const payload = [8]u8{ 0x00, 0xff, 0x12, 0x34, 0x56, 0x78, 0xa5, 0x5a };

var device: Device = undefined;
var controller: Controller = .init;
var bus: can.Instance(.can1) = .{};
var ring: [1]can.Frame = undefined;

pub fn main() void {
    board.init();
    device.init();

    while (true) {
        pump_usb();
        if (identity()) |current| {
            var trigger: [16]u8 = undefined;
            if (controller.drivers().?.serial.read(&trigger) != 0) {
                owner = current;
                report("USB CDC received start byte", "", true);
                // clocks.zig uses PPRE1=/2 for the board's 48 MHz HSI PLL setup.
                run(comptime .init(24_000_000, 1_000_000, 875), "1 Mbit/s", true);
                run(comptime .init(24_000_000, 125_000, 875), "125 kbit/s", false);
            }
        }
    }
}

/// One pass at one bit rate. `label` and the check name are written as separate pieces of
/// the same line, so the two passes share one copy of the code and of each name.
noinline fn run(timing: can.Timing, label: []const u8, faulted_teardown_last: bool) void {
    // A failed earlier run may still own the controller.
    bus.deinit(deadline()) catch {
        report(label, " pending deinit", false);
        return;
    };
    bus.init(.{ .timing = timing, .mode = .silent_loopback }, &filters, &ring) catch {
        report(label, " init", false);
        return;
    };
    report(label, " init", true);
    report(label, " standard DLC 0-8", frames(standard, false));
    report(label, " extended DLC 0-8", frames(extended, false));
    report(label, " standard remote DLC 0-8", frames(standard, true));
    report(label, " extended remote DLC 0-8", frames(extended, true));
    report(label, " filters route FIFO0/FIFO1 and reject unmatched IDs", filter_routes());
    report(label, " FIFO overrun reported before retained frames", overflow());
    report(label, " sleep rejects TX and wake resumes loopback", sleep_wake());
    if (faulted_teardown_last) {
        report(label, " faulted teardown resets CAN", faulted_teardown());
        return;
    }
    bus.deinit(deadline()) catch {
        report(label, " deinit", false);
        return;
    };
    report(label, " deinit", true);
}

fn frames(id: can.Identifier, remote: bool) bool {
    for (0..9) |dlc| {
        if (!send(.{ .id = id, .remote = remote, .dlc = @intCast(dlc), .data = payload })) return false;
        const frame = receive_frame() orelse return false;
        if (!std.meta.eql(id, frame.id) or frame.remote != remote or frame.dlc != dlc) return false;
        const expected: []const u8 = if (remote) &(@as([8]u8, @splat(0))) else payload[0..dlc];
        if (!std.mem.eql(u8, frame.data[0..expected.len], expected)) return false;
    }
    return true;
}

fn filter_routes() bool {
    // One frame fills the software ring. While full, the next accepted
    // frame must stay in its assigned hardware FIFO.
    for ([_]can.Identifier{ standard, extended, .{ .standard = 0x124 } }, 0..) |id, i| {
        if (!send(.{ .id = standard, .dlc = 0 }) or !send(.{ .id = id, .dlc = 0 })) return false;
        const route_limit = clock.deadline_after(.from_ms(2));
        const expected0: u2 = @intFromBool(i == 0);
        const expected1: u2 = @intFromBool(i == 1);
        while (true) {
            const f0 = can_regs.RFIFO0.read().FMP0;
            const f1 = can_regs.RFIFO1.read().FMP1;
            if (f0 > expected0 or f1 > expected1) return false;
            if (route_limit.is_reached_by(clock.get_time_since_boot())) {
                if (i < 2) return false;
                break;
            }
            if (i < 2 and f0 == expected0 and f1 == expected1) break;
            pump_usb();
        }
        if ((bus.receive() catch return false) == null) return false;
        if (i < 2) {
            const frame = receive_frame() orelse return false;
            if (!std.meta.eql(frame.id, id)) return false;
        }
    }
    return true;
}

fn overflow() bool {
    // One software slot plus three hardware slots. The fifth frame overruns.
    for (0..5) |i| {
        var frame: can.Frame = .{ .id = standard, .dlc = 1 };
        frame.data[0] = @intCast(i);
        if (!send(frame)) return false;
    }
    if (bus.receive()) |_| {
        return false;
    } else |err| {
        if (err != error.RxOverrun) return false;
    }
    for (0..4) |i| {
        const frame = receive_frame() orelse return false;
        if (frame.dlc != 1 or frame.data[0] != i or !std.meta.eql(frame.id, standard)) return false;
    }
    return (bus.receive() catch return false) == null;
}

fn sleep_wake() bool {
    const expired: time.Deadline = .init_absolute(clock.get_time_since_boot());
    if (bus.sleep(expired)) |_| {
        return false;
    } else |err| {
        if (err != error.Timeout) return false;
    }
    bus.sleep(deadline()) catch return false;
    // At 48 MHz HCLK and 24 MHz PCLK1, one microsecond leaves no
    // request-write budget. The following transmit must still see sleep.
    if (bus.wake(clock.deadline_after(.from_us(1)))) |_| {
        return false;
    } else |err| {
        if (err != error.Timeout) return false;
    }
    const frame: can.Frame = .{ .id = standard, .dlc = 8, .data = payload };
    const rejected = if (bus.transmit(frame)) |ticket| blk: {
        bus.abort(ticket) catch return false;
        break :blk false;
    } else |err| err == error.NotStarted;
    bus.wake(deadline()) catch return false;
    if (!rejected or !send(frame)) return false;
    const looped_back = receive_frame() orelse return false;
    if (!std.meta.eql(frame, looped_back)) return false;
    bus.recover(.init_absolute(clock.get_time_since_boot())) catch return false;
    return true;
}

fn faulted_teardown() bool {
    const expired: time.Deadline = .init_absolute(clock.get_time_since_boot());
    const timed_out = if (bus.deinit(expired)) |_| false else |err| err == error.Timeout;
    const blocked = if (bus.wake(deadline())) |_| false else |err| err == error.Faulted;
    // Faulted reset must complete even when the supplied deadline is expired.
    bus.deinit(expired) catch return false;
    return timed_out and blocked;
}

fn send(frame: can.Frame) bool {
    const ticket = bus.transmit(frame) catch return false;
    const limit = deadline();
    while (!limit.is_reached_by(clock.get_time_since_boot())) {
        pump_usb();
        if (limit.is_reached_by(clock.get_time_since_boot())) break;
        if (bus.poll_transmit(ticket) catch return false) |result|
            return result == .ok and !limit.is_reached_by(clock.get_time_since_boot());
    }
    bus.abort(ticket) catch return false;
    return false;
}

fn receive_frame() ?can.Frame {
    const limit = deadline();
    while (!limit.is_reached_by(clock.get_time_since_boot())) {
        pump_usb();
        if (limit.is_reached_by(clock.get_time_since_boot())) return null;
        if (bus.receive() catch return null) |frame|
            return if (limit.is_reached_by(clock.get_time_since_boot())) null else frame;
    }
    return null;
}

fn deadline() time.Deadline {
    return clock.deadline_after(.from_ms(50));
}

fn pump_usb() void {
    device.poll(false, &controller);
}

/// A terminal session: the core configuration generation and the CDC session generation.
const Identity = struct { configuration: u32, session: u32 };

/// The session whose start byte began the run. Its result lines go only there.
var owner: ?Identity = null;

fn identity() ?Identity {
    const drivers = controller.drivers() orelse return null;
    return .{
        .configuration = controller.get_configuration_generation(),
        .session = drivers.serial.session().generation,
    };
}

/// Writes the line "PASS <label><name>\r\n" or "FAIL <label><name>\r\n", piece by piece.
noinline fn report(label: []const u8, name: []const u8, ok: bool) void {
    const pieces = [_][]const u8{ if (ok) "PASS " else "FAIL ", label, name, "\r\n" };
    var piece: usize = 0;
    var pending: []const u8 = pieces[0];
    const limit = deadline();
    while (!limit.is_reached_by(clock.get_time_since_boot())) {
        pump_usb();
        if (limit.is_reached_by(clock.get_time_since_boot())) return;
        // A session that ended takes the rest of the line with it.
        const current = identity() orelse return;
        if (!std.meta.eql(current, owner orelse return)) return;
        const serial = &controller.drivers().?.serial;
        while (true) {
            pending = pending[serial.write(pending)..];
            if (pending.len != 0 or piece + 1 == pieces.len) break;
            piece += 1;
            pending = pieces[piece];
        }
        if (serial.flush() and pending.len == 0 and piece + 1 == pieces.len) return;
    }
}
