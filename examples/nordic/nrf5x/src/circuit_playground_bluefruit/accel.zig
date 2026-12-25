//! The board's LIS3DH: TWIM0 on its internal bus, and INT1 through GPIOTE
//! channel 0. The root file routes the GPIOTE interrupt to `interrupt`.
const std = @import("std");
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const IMU = microzig.drivers.base.IMU;
const LIS3DH = microzig.drivers.sensor.LIS3DH;

/// The driver accepts at most half the chip's FIFO.
pub const max_batch = 16;
/// Enough for the whole FIFO in one transfer.
pub const fifo_bytes = 32 * 6;
pub const Stream = LIS3DH.Stream(max_batch);

const scl_hz = 400_000;
const Bus = hal.drivers.I2C_DMA_Device(8, fifo_bytes);
const bus = hal.i2cdma.num(0);
const channel: hal.gpiote.Channel = @fromBackingInt(0);

var adapter: Bus = .init(bus, .from_ms(20));
var clock: hal.drivers.ClockDevice = .{};
var int1: hal.drivers.GPIO_Device = .{ .pin = board.accel_int1 };
pub var stream: Stream = undefined;

/// Written by the interrupt.
var edges: u32 = 0;

/// Set up the bus and the interrupt pin. The driver is not initialized yet.
pub fn open() !IMU {
    try bus.apply(.{ .scl_pin = board.accel_scl, .sda_pin = board.accel_sda, .frequency = .@"400000" });
    board.accel_scl.set_input_buffer(.connect);
    board.accel_sda.set_input_buffer(.connect);
    try int1.digital_io().set_direction(.input);
    stream = .create(adapter.i2c_device(), board.accel_address, clock.clock_device(), int1.digital_io(), scl_hz, Bus.max_read_bytes);
    // LIS3DH DocID17530 Rev 2 §8.13: INT1 is active high after `init`.
    try channel.configure_event(board.accel_int1, .rising);
    channel.set_interrupt(true);
    microzig.cpu.interrupt.clear_pending(.GPIOTE);
    microzig.cpu.interrupt.enable(.GPIOTE);
    return stream.imu();
}

pub fn interrupt() callconv(.c) void {
    if (!channel.event_pending()) return;
    channel.clear_event();
    @atomicStore(u32, &edges, edges +% 1, .monotonic);
    stream.interrupt();
}

/// Release the interrupt pin and the bus. Stop the driver first.
pub fn close() void {
    microzig.cpu.interrupt.disable(.GPIOTE);
    channel.disable();
    bus.reset();
}

/// Rising edges of INT1 while the bus was open. Only differences are meaningful.
pub fn int1_edges() u32 {
    return @atomicLoad(u32, &edges, .monotonic);
}

/// Read registers behind the driver's back. Bit 7 of the subaddress makes the
/// chip advance to the next register (DocID17530 Rev 2 §6.1.1).
pub fn read_registers(first: u7, out: []u8) !void {
    const command = @as(u8, first) | (if (out.len > 1) @as(u8, 0x80) else 0);
    try adapter.i2c_device().write_then_read(board.accel_address, &.{command}, out);
}

/// Write a register behind the driver's back. Only `init` brings the driver and
/// the chip together again.
pub fn write_register(register: u7, value: u8) !void {
    try adapter.i2c_device().write(board.accel_address, &.{ register, value });
}

/// A motion event in words, for `{f}`.
pub const EventText = struct {
    event: IMU.MotionEvent,

    pub fn format(text: EventText, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (text.event) {
            .tap => |tap| try writer.print("{s} on {s} axis, {s} direction", .{
                if (tap.double) "double tap" else "tap", @tagName(tap.axis), if (tap.negative) "negative" else "positive",
            }),
            .orientation => |change| try writer.print("orientation {s}", .{@tagName(change.face)}),
            else => try writer.writeAll(@tagName(text.event)),
        }
    }
};
