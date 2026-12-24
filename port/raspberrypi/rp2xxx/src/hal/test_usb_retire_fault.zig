//! Observe the panic of a CDC session boundary whose buffer fence never completes,
//! before the process terminates: the controller is held in reset first, and DPRAM is
//! not touched after the failed fence. See "CDC ACM terminal sessions" in
//! docs/design/usb-device.md.
const std = @import("std");
const usb = @import("usb.zig");
const microzig = @import("microzig");
const usb_core = microzig.core.usb;
const peripherals = microzig.chip.peripherals;
const resets = microzig.hal.resets;
const time = microzig.hal.time;
/// `fail_in`: the OUT retirement succeeds and the IN abort never reports DONE.
/// Otherwise the OUT completion is latched but its writeback never comes.
const fail_in = @import("usb-retire-fault-options").fail_in;

pub const panic = std.debug.FullPanic(check_panic);

const Dpram = [@sizeOf(@TypeOf(peripherals.USB_DPRAM.*))]u8;
var at_last_clock: ?Dpram = null;
var ep_in: u4 = 0;
var ep_out: u4 = 0;

// The fences are bounded by the clock: the last clock read before the panic is the
// failed wait's last deadline check.
fn record_dpram(_: u64) void {
    at_last_clock = std.mem.asBytes(peripherals.USB_DPRAM).*;
}

const Control = packed struct(u32) {
    LENGTH: u10,
    AVAILABLE: u1,
    STALL: u1,
    PID: u1,
    FULL: u1,
    reserved: u18,
};

fn buffer_control(num: u4, out: bool) *volatile Control {
    const words: *volatile [32]Control = @ptrCast(&peripherals.USB_DPRAM.EP0_IN_BUFFER_CONTROL);
    return &words[2 * @as(usize, num) + @intFromBool(out)];
}

fn bit(num: u4, out: bool) u32 {
    return @as(u32, 1) << (2 * @as(u5, num) + @intFromBool(out));
}

fn fail(comptime reason: []const u8) noreturn {
    std.debug.print(reason ++ "\n", .{});
    std.process.exit(1);
}

fn check_panic(message: []const u8, _: ?usize) noreturn {
    const expected = if (fail_in)
        "USB endpoint abort timed out: reset required"
    else
        "USB OUT writeback timed out: reset required";
    if (!std.mem.eql(u8, message, expected)) {
        std.debug.print("unexpected panic: {s}\n", .{message});
        std.process.exit(1);
    }
    if (resets.reset_done(.only(.usbctrl))) fail("USBCTRL is not held in reset at the panic");
    if (peripherals.USB.SIE_CTRL.read().PULLUP_EN != 0) fail("the pull-up is still on at the panic");
    const last = at_last_clock orelse fail("the fence was never waited for");
    if (!std.mem.eql(u8, &last, std.mem.asBytes(peripherals.USB_DPRAM)))
        fail("DPRAM changed after the failed fence");
    // The old IN packet is still armed: no retirement wrote it.
    const in = buffer_control(ep_in, false).*;
    if (in.AVAILABLE != 1 or in.LENGTH != 4) fail("the armed IN packet was rewritten");
    const out = buffer_control(ep_out, true).*;
    if (fail_in) {
        // The OUT retirement before the IN fence scrubbed and rearmed the listen.
        if (out.AVAILABLE != 1 or out.FULL != 0 or out.LENGTH != 64 or out.PID != 1)
            fail("the OUT retirement did not complete before the IN fence");
    } else if (out.AVAILABLE != 1) fail("the OUT buffer was rewritten without its writeback");
    std.process.exit(0);
}

const Device = usb.Polled(.{ .sync_noops = 0 });
const Controller = usb_core.DeviceController(.{
    .bcd_usb = .v2_00,
    .device_triple = .unspecified,
    .vendor = .{ .id = 0x1209, .str = "MicroZig" },
    .product = .{ .id = 1, .str = "test" },
    .bcd_device = .v1_00,
    .serial = "0",
    .device_capabilities = Device.device_capabilities,
}, &.{usb_core.Configuration(.{
    .attributes = .{ .self_powered = false },
    .max_current_ma = 50,
}, .{ .serial = usb_core.drivers.CDC{} })});

fn dispatch(dev: *Device, controller: *Controller, setup: usb_core.types.SetupPacket) void {
    const words: [2]u32 = @bitCast(setup);
    peripherals.USB_DPRAM.SETUP_PACKET_LOW.write_raw(words[0]);
    peripherals.USB_DPRAM.SETUP_PACKET_HIGH.write_raw(words[1]);
    peripherals.USB.INTS.modify(.{ .SETUP_REQ = 1 });
    peripherals.USB.SIE_STATUS.latch(.{ .SETUP_REC = 1 });
    dev.poll(controller);
}

fn line_state(dtr: bool) usb_core.types.SetupPacket {
    return .{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .out },
        .request = @backingInt(usb_core.drivers.CDC.ManagementRequestType.SetControlLineState),
        .value = .from(@intFromBool(dtr)),
        .index = .from(0),
        .length = .from(0),
    };
}

pub fn main() !void {
    var dev = Device.init();
    var controller: Controller = .init;
    dispatch(&dev, &controller, .{
        .request_type = .{ .recipient = .device, .type = .standard, .direction = .out },
        .request = @backingInt(usb_core.types.SetupRequest.set_configuration),
        .value = .from(1),
        .index = .from(0),
        .length = .from(0),
    });
    const serial = &(controller.drivers() orelse return error.NotConfigured).serial;
    ep_in = @backingInt(serial.descriptor.ep_in.endpoint.num);
    ep_out = @backingInt(serial.descriptor.ep_out.endpoint.num);
    dispatch(&dev, &controller, line_state(true));
    if (serial.session().phase != .open) return error.RiseFailed;
    if (serial.write("old!") != 4 or !serial.flush()) return error.WriteFailed;
    if (buffer_control(ep_in, false).AVAILABLE != 1) return error.PacketNotArmed;

    if (fail_in) {
        const out = buffer_control(ep_out, true);
        var state = out.*;
        state.AVAILABLE = 0;
        state.FULL = 1;
        state.LENGTH = 3;
        out.* = state;
        peripherals.USB.EP_ABORT.withheld = bit(ep_in, false);
    }
    // In both cases the OUT completion is latched; without `fail_in` its STATUS
    // writeback never follows.
    peripherals.USB.BUFF_STATUS.raw |= bit(ep_out, true);
    time.on_clock = record_dpram;
    dispatch(&dev, &controller, line_state(false));
    return error.FaultReturned;
}
