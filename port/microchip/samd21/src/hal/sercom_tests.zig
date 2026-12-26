//! Runs the state machines of two drivers on one SERCOM, with the real claim between them.
const std = @import("std");
const sercom = @import("sercom.zig");
const testing = std.testing;

/// Each has `start(seat)`, the `init` of a driver, and `exchange()`, one complete use of the block. A
/// driver with `keeps_claim` holds the block until `stop()`.
const benches = .{
    @import("spi_tests.zig").Bench,
    @import("i2c_tests.zig").Bench,
    @import("uart_tests.zig").Bench,
    @import("ws2812_tests.zig").Bench,
};

fn keeps_claim(comptime Bench: type) bool {
    return @hasDecl(Bench, "keeps_claim");
}

/// One driver's place at the block. Both have the same pins, so each `detach` takes them from both.
pub const Seat = struct {
    index: u1,

    var sharing: sercom.Sharing(Registers) = undefined;
    var masked: bool = undefined;
    var settings: ?u1 = undefined;
    var pins: ?u1 = undefined;

    var users: [2]sercom.User = undefined;
    var frames: [2]Frame = undefined;

    /// Moves a claim that ends by itself.
    pub const Frame = struct {
        context: *anyopaque,
        advance: *const fn (*anyopaque) void,
    };

    fn advance_of(comptime index: u1) *const fn () void {
        return &struct {
            fn advance() void {
                std.debug.assert(masked);
                frames[index].advance(frames[index].context);
            }
        }.advance;
    }

    fn detach() void {
        std.debug.assert(masked);
        pins = null;
    }

    const Registers = struct {
        const CriticalSection = struct {
            was_masked: bool,

            pub fn leave(cs: CriticalSection) void {
                masked = cs.was_masked;
            }
        };

        pub fn enter_critical_section(_: Registers) CriticalSection {
            defer masked = true;
            return .{ .was_masked = masked };
        }

        pub fn reset(_: Registers) error{Timeout}!void {
            settings = null;
        }
    };

    pub fn clear_block() void {
        sharing = .{ .io = .{} };
        users = @splat(.{ .detach = &detach });
        masked = false;
        settings = null;
        pins = null;
    }

    pub fn enter(seat: Seat) error{Busy}!void {
        try sharing.enter(&users[seat.index]);
    }

    pub fn acquire(seat: Seat) error{Busy}!sercom.Acquired {
        return sharing.acquire(&users[seat.index]);
    }

    pub fn release(seat: Seat) void {
        sharing.release(&users[seat.index]);
    }

    pub fn leave(seat: Seat) void {
        sharing.leave(&users[seat.index]);
    }

    pub fn is_free(_: Seat) bool {
        return sharing.owner == null;
    }

    pub fn advance(_: Seat) bool {
        return sharing.advance();
    }

    /// For a driver whose claim ends by itself, before its first claim.
    pub fn set_frame(seat: Seat, frame: Frame) void {
        frames[seat.index] = frame;
        users[seat.index].advance = switch (seat.index) {
            inline else => |index| advance_of(index),
        };
    }

    /// The driver has put its settings in the block and attached its pins.
    pub fn configure(seat: Seat) void {
        settings = seat.index;
        pins = seat.index;
    }

    /// The driver has put its settings in the block, and attaches its pins later.
    pub fn set_up(seat: Seat) void {
        settings = seat.index;
    }

    pub fn attach(seat: Seat) void {
        seat.check_settings();
        pins = seat.index;
    }

    pub fn is_attached(seat: Seat) bool {
        return pins == seat.index;
    }

    /// The driver returns its own pins.
    pub fn detach_pins(seat: Seat) void {
        const cs = sharing.io.enter_critical_section();
        defer cs.leave();
        users[seat.index].detach();
    }

    pub fn check_settings(seat: Seat) void {
        if (settings != seat.index) @panic("the block has the settings of another driver");
    }

    /// For each byte that a driver moves.
    pub fn check(seat: Seat) void {
        seat.check_settings();
        if (pins != seat.index) @panic("the block moves a byte without its pins");
    }
};

test "a driver that starts on a block that another one uses" {
    inline for (benches) |First| inline for (benches) |Second| {
        if (comptime !keeps_claim(First) and !keeps_claim(Second)) {
            Seat.clear_block();
            var first: First = .{};
            var second: Second = .{};
            try first.start(.{ .index = 0 });
            try first.exchange();
            try second.start(.{ .index = 1 });
            try first.exchange();
            try second.exchange();
            try first.exchange();
        }
    };
}

test "a driver that keeps the block, before and after another one" {
    inline for (benches) |Keeper| inline for (benches) |Other| {
        if (comptime keeps_claim(Keeper) and !keeps_claim(Other)) {
            Seat.clear_block();
            var keeper: Keeper = .{};
            var other: Other = .{};
            try keeper.start(.{ .index = 0 });
            try keeper.exchange();
            try testing.expectError(error.Busy, other.start(.{ .index = 1 }));
            try keeper.exchange();
            keeper.stop();
            try other.start(.{ .index = 1 });
            try other.exchange();
            try keeper.start(.{ .index = 0 });
            try testing.expectError(error.Busy, other.exchange());
            try keeper.exchange();
            keeper.stop();
            try other.exchange();
        }
    };
}

test "a driver that starts while another one holds the block" {
    inline for (benches) |First| inline for (benches) |Second| {
        if (comptime !keeps_claim(First)) {
            Seat.clear_block();
            var first: First = .{};
            var second: Second = .{};
            const seat: Seat = .{ .index = 0 };
            try first.start(seat);
            try first.exchange();
            try testing.expectEqual(sercom.Acquired.ready, try seat.acquire());
            const attached = seat.is_attached();
            try testing.expectError(error.Busy, second.start(.{ .index = 1 }));
            seat.check_settings();
            try testing.expectEqual(attached, seat.is_attached());
            seat.release();
            try first.exchange();
            try second.start(.{ .index = 1 });
            try second.exchange();
        }
    };
}
