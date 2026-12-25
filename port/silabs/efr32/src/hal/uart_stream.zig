const arithmetic = @import("time_arithmetic.zig");

/// Adapt one stationary UART using a fresh deadline for each stream call.
pub fn Adapter(comptime Uart: type, comptime StreamDevice: type, comptime Clock: type) type {
    return struct {
        uart: ?*Uart,
        budget: u32,

        pub fn init(uart_handle: *Uart, timeout_us: u32) error{ NotConnected, InvalidTimeout }!@This() {
            if (!uart_handle.is_open()) return error.NotConnected;
            const budget = arithmetic.cycle_budget_hz(timeout_us, Clock.cpu_hz) orelse return error.InvalidTimeout;
            return .{ .uart = uart_handle, .budget = budget };
        }

        pub fn retire(self: *@This()) void {
            self.uart = null;
        }

        pub fn stream_device(self: *@This()) StreamDevice {
            return .{ .ptr = self, .vtable = &.{
                .connect_fn = connect,
                .disconnect_fn = disconnect,
                .readv_fn = read,
                .writev_fn = write,
            } };
        }

        fn connect(context: *anyopaque) StreamDevice.ConnectError!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const uart_handle = self.uart orelse return error.IoError;
            if (!uart_handle.is_open()) return error.IoError;
        }

        fn disconnect(_: *anyopaque) void {}

        fn read(context: *anyopaque, chunks: [][]u8) StreamDevice.ReadError!usize {
            const self: *@This() = @ptrCast(@alignCast(context));
            const uart_handle = self.uart orelse return error.NotConnected;
            return uart_handle.readv(chunks, .{ .start = Clock.cycles(), .budget = self.budget }) catch |err| return map_error(err);
        }

        fn write(context: *anyopaque, chunks: []const []const u8) StreamDevice.WriteError!usize {
            const self: *@This() = @ptrCast(@alignCast(context));
            const uart_handle = self.uart orelse return error.NotConnected;
            return uart_handle.writev(chunks, .{ .start = Clock.cycles(), .budget = self.budget }) catch |err| return map_error(err);
        }

        fn map_error(err: Uart.OperationError) error{ IoError, Timeout, NotConnected } {
            return switch (err) {
                error.Timeout => error.Timeout,
                error.NotConnected => error.NotConnected,
                else => error.IoError,
            };
        }
    };
}

test "stream connects only when open, maps failures and retires without touching UART" {
    const testing = @import("std").testing;
    const Device = struct {
        const ConnectError = error{IoError};
        const ReadError = error{ IoError, NotConnected, Timeout };
        const WriteError = ReadError;

        ptr: *anyopaque,
        vtable: *const struct {
            connect_fn: *const fn (*anyopaque) ConnectError!void,
            disconnect_fn: *const fn (*anyopaque) void,
            readv_fn: *const fn (*anyopaque, [][]u8) ReadError!usize,
            writev_fn: *const fn (*anyopaque, []const []const u8) WriteError!usize,
        },
    };
    const Deadline = struct { start: u32, budget: u32 };
    const Serial = struct {
        const OperationError = error{ Framing, Timeout, NotConnected };
        open: bool = true,
        next_error: ?OperationError = null,
        deadline: Deadline = undefined,

        fn is_open(self: *@This()) bool {
            return self.open;
        }

        fn readv(self: *@This(), chunks: []const []u8, limit: Deadline) OperationError!usize {
            self.deadline = limit;
            if (self.next_error) |err| return err;
            return chunks[0].len;
        }

        fn writev(self: *@This(), chunks: []const []const u8, limit: Deadline) OperationError!usize {
            self.deadline = limit;
            if (self.next_error) |err| return err;
            return chunks[0].len;
        }
    };
    const Clock = struct {
        var now: u32 = 0;

        const cpu_hz = 38_400_000;

        fn cycles() u32 {
            return now;
        }
    };
    var uart: Serial = .{};
    const Binding = Adapter(Serial, Device, Clock);
    try testing.expectError(error.InvalidTimeout, Binding.init(&uart, 60_000_000));
    var binding = try Binding.init(&uart, 5001);
    const device = binding.stream_device();
    try device.vtable.connect_fn(device.ptr);
    device.vtable.disconnect_fn(device.ptr);
    try testing.expect(uart.open);

    Clock.now = 3;
    try testing.expectEqual(@as(usize, 1), try device.vtable.writev_fn(device.ptr, &.{ "x", "y" }));
    try testing.expectEqual(Deadline{ .start = 3, .budget = 192_039 }, uart.deadline);
    Clock.now = 9;
    var bytes: [1]u8 = undefined;
    var chunks = [_][]u8{&bytes};
    uart.next_error = error.Framing;
    try testing.expectError(error.IoError, device.vtable.readv_fn(device.ptr, &chunks));
    try testing.expectEqual(Deadline{ .start = 9, .budget = 192_039 }, uart.deadline);
    uart.next_error = error.Timeout;
    try testing.expectError(error.Timeout, device.vtable.writev_fn(device.ptr, &.{"x"}));

    uart.open = false;
    try testing.expectError(error.IoError, device.vtable.connect_fn(device.ptr));
    try testing.expectError(error.NotConnected, Binding.init(&uart, 5001));
    uart.open = true;
    binding.retire();
    try testing.expectError(error.IoError, device.vtable.connect_fn(device.ptr));
    try testing.expectError(error.NotConnected, device.vtable.readv_fn(device.ptr, &chunks));
    try testing.expectError(error.NotConnected, device.vtable.writev_fn(device.ptr, &.{"x"}));
    device.vtable.disconnect_fn(device.ptr);
    try testing.expect(uart.open);
}
