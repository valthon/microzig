//! Observe the public IN submission panic before the process terminates.
const std = @import("std");
const usb = @import("usb.zig");
const microzig = @import("microzig");
const usb_core = microzig.core.usb;
const peripherals = microzig.chip.peripherals;
const dpram = peripherals.USB_DPRAM;

var armed: ?u32 = null;
pub const panic = std.debug.FullPanic(check_panic);

fn check_panic(message: []const u8, _: ?usize) noreturn {
    if (!std.mem.eql(u8, message, "USB IN buffer is still available to the controller")) {
        std.debug.print("unexpected panic: {s}\n", .{message});
        std.process.exit(1);
    }
    if (armed == null or dpram.EP0_IN_BUFFER_CONTROL.raw != armed.? or
        !std.mem.eql(u8, dpram.data[0..4], "old!"))
    {
        std.debug.print("busy IN submission changed the armed packet or buffer control\n", .{});
        std.process.exit(1);
    }
    std.process.exit(0);
}

/// Arms "old!" as the reply to a control read, as core does at SETUP dispatch.
const Controller = struct {
    written: usb_core.types.PacketLength = 0,

    pub fn on_setup_req(self: *@This(), itf: *usb_core.DeviceInterface, _: *const usb_core.types.SetupPacket) void {
        self.written = itf.ep_writev(.ep0, &.{ "o", "ld!" });
    }
    pub fn on_buffer(_: *@This(), _: *usb_core.DeviceInterface, comptime _: usb_core.types.Endpoint) void {}
    pub fn on_bus_reset(_: *@This(), _: *usb_core.DeviceInterface) void {}
};

pub fn main() !void {
    var dev = usb.Polled(.{ .sync_noops = 0 }).init();
    const itf = &dev.interface;
    // EP0 publishes only for a current request: dispatch a GET_DESCRIPTOR first.
    var controller: Controller = .{};
    dpram.SETUP_PACKET_LOW.write_raw(0x0100_0680);
    dpram.SETUP_PACKET_HIGH.write_raw(4 << 16);
    peripherals.USB.SIE_STATUS.latch(.{ .SETUP_REC = 1 });
    dev.poll(&controller);
    if (controller.written != 4 or
        dpram.EP0_IN_BUFFER_CONTROL.read().AVAILABLE_0 != 1 or
        !std.mem.eql(u8, dpram.data[0..4], "old!")) return error.PacketNotArmed;
    armed = dpram.EP0_IN_BUFFER_CONTROL.raw;
    _ = itf.ep_writev(.ep0, &.{ "n", "ew!" });
    return error.BusySubmissionReturned;
}
