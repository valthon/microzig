const std = @import("std");

pub const Error = error{ Overrun, Timeout, Parity, Framing };

pub const Action = enum { wait, read_byte, report_overrun };

pub fn status(overrun: bool, ready: bool, drain_after_overrun: bool) Action {
    if (overrun and !drain_after_overrun) return .report_overrun;
    return if (ready) .read_byte else .wait;
}

pub fn byte(data: u8, parity: bool, framing: bool) error{ Parity, Framing }!u8 {
    if (parity) return error.Parity;
    if (framing) return error.Framing;
    return data;
}

pub const Frame = struct { data: u8, parity: bool = false, framing: bool = false };

/// Specialize the sequence on its register operations and deadline. Firmware
/// supplies direct MMIO operations. Host models script reads, clears and pops
/// in order and can advance the deadline after each observation.
pub inline fn read(registers: anytype, limit: anytype, drain_after_overrun: *bool) Error!u8 {
    for (0..@max(limit.budget, 1)) |_| {
        const ready = registers.data_ready();
        const overrun = registers.overrun();
        switch (status(overrun, ready, drain_after_overrun.*)) {
            .report_overrun => {
                registers.clear_overrun();
                drain_after_overrun.* = true;
                return error.Overrun;
            },
            .read_byte => {
                const frame = registers.pop();
                drain_after_overrun.* = false;
                return byte(frame.data, frame.parity, frame.framing);
            },
            .wait => {},
        }
        if (limit.expired()) break;
    }
    return error.Timeout;
}

test "receive status prioritizes a new overrun unless a byte is owed" {
    try std.testing.expectEqual(Action.report_overrun, status(true, true, false));
    try std.testing.expectEqual(Action.report_overrun, status(true, false, false));
    try std.testing.expectEqual(Action.wait, status(true, false, true));
    try std.testing.expectEqual(Action.wait, status(false, false, true));
    try std.testing.expectEqual(Action.read_byte, status(false, true, true));
    try std.testing.expectEqual(Action.read_byte, status(false, true, false));
    try std.testing.expectEqual(Action.wait, status(false, false, false));
}

test "a permanently full and overrunning receiver alternates overrun and data" {
    var drain_after_overrun = false;
    for ([_]Action{ .report_overrun, .read_byte, .report_overrun, .read_byte }) |expected| {
        const action = status(true, true, drain_after_overrun);
        try std.testing.expectEqual(expected, action);
        drain_after_overrun = action == .report_overrun;
    }
}

test "receive data carries the errors for the byte removed from the FIFO" {
    try std.testing.expectError(error.Parity, byte(0xa5, true, false));
    try std.testing.expectError(error.Framing, byte(0xa5, false, true));
    try std.testing.expectError(error.Parity, byte(0xa5, true, true));
    try std.testing.expectEqual(@as(u8, 0xa5), try byte(0xa5, false, false));
}

test "USART acknowledges overflow before popping and uses per-frame errors" {
    const Event = union(enum) {
        status: bool,
        flags: bool,
        clear,
        data: Frame,
        expired: bool,
    };
    const Script = struct {
        const Model = @This();
        events: []const Event,

        fn next(self: *@This(), comptime field: []const u8) @FieldType(Event, field) {
            const event = self.events[0];
            self.events = self.events[1..];
            return @field(event, field);
        }

        fn data_ready(self: *@This()) bool {
            return self.next("status");
        }

        fn overrun(self: *@This()) bool {
            return self.next("flags");
        }

        fn clear_overrun(self: *@This()) void {
            self.next("clear");
        }

        fn pop(self: *@This()) Frame {
            return self.next("data");
        }

        const Deadline = struct {
            script: *Model,
            budget: u32 = 2,

            fn expired(self: @This()) bool {
                return self.script.next("expired");
            }
        };
    };
    var script: Script = .{ .events = &.{
        .{ .status = true },  .{ .flags = true },  .clear,
        .{ .status = true },  .{ .flags = true },  .{ .data = .{ .data = 0x55, .parity = true } },
        .{ .status = true },  .{ .flags = false }, .{ .data = .{ .data = 0xa5 } },
        .{ .status = false }, .{ .flags = false }, .{ .expired = true },
    } };
    const limit: Script.Deadline = .{ .script = &script };
    var drain = false;
    try std.testing.expectError(error.Overrun, read(&script, limit, &drain));
    try std.testing.expectError(error.Parity, read(&script, limit, &drain));
    try std.testing.expectEqual(@as(u8, 0xa5), try read(&script, limit, &drain));
    try std.testing.expectError(error.Timeout, read(&script, limit, &drain));
    try std.testing.expectEqual(@as(usize, 0), script.events.len);
}
