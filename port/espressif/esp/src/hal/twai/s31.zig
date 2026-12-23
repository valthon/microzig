const std = @import("std");
const common = @import("../twai.zig");
const Budget = @import("../gdma/s31.zig").Budget;

pub const Pins = struct {
    tx: u6,
    rx: u6,

    fn contains(self: Pins, pin: u6) bool {
        return self.tx == pin or self.rx == pin;
    }
};

pub const Claim = struct {
    owner: *anyopaque,
    pins: Pins,

    pub fn check(claims: [2]?Claim, index: u1, pins: Pins) error{Busy}!void {
        if (claims[index] != null) return error.Busy;
        if (claims[1 - index]) |peer| {
            if (peer.pins.contains(pins.tx) or peer.pins.contains(pins.rx)) return error.Busy;
        }
    }

    pub fn verify(claim: ?Claim, owner: *const anyopaque, pins: Pins) error{Unavailable}!void {
        const current = claim orelse return error.Unavailable;
        if (current.owner != owner or !std.meta.eql(current.pins, pins)) return error.Unavailable;
    }
};

pub const Timing = struct {
    source_hz: u32,
    brp: u8,
    prop: u7,
    ph1: u6,
    ph2: u6,
    sjw: u5,

    pub fn init(source_hz: u32, bitrate: common.Bitrate) error{InvalidConfig}!Timing {
        const rate = @backingInt(bitrate);
        for ([_]u32{ 20, 16 }) |quanta| {
            const divisor = quanta * rate;
            const brp = source_hz / divisor;
            if (brp == 0 or brp > 255 or source_hz % divisor != 0) continue;
            const segment = if (quanta == 20) @as(u6, 15) else 12;
            const ph1 = segment * 3 / 4;
            return .{
                .source_hz = source_hz,
                .brp = @intCast(brp),
                .prop = segment - ph1,
                .ph1 = ph1,
                .ph2 = @intCast(quanta - 1 - segment),
                .sjw = 1,
            };
        }
        return error.InvalidConfig;
    }

    pub fn valid(self: Timing) bool {
        return self.source_hz != 0 and self.brp != 0 and self.ph1 != 0 and self.ph2 != 0 and
            self.sjw != 0 and self.sjw <= self.ph1 and self.sjw <= self.ph2;
    }
};

pub const Filter = union(enum) {
    accept_all: void,
    single: struct { id: common.Identifier, mask: common.Identifier },
    dual: [2]u11,

    pub fn standard(id: u11) Filter {
        return .{ .single = .{ .id = .{ .standard = id }, .mask = .{ .standard = 0x7ff } } };
    }

    pub fn extended(id: u29) Filter {
        return .{ .single = .{ .id = .{ .extended = id }, .mask = .{ .extended = 0x1fff_ffff } } };
    }

    pub fn dual_standard(first: u11, second: u11) Filter {
        return .{ .dual = .{ first, second } };
    }

    pub const Words = struct {
        a: u29 = 0,
        a_mask: u29 = 0,
        b: u29 = 0,
        b_mask: u29 = 0,
        control: u32,
    };

    pub fn words(self: Filter) error{InvalidConfig}!Words {
        return switch (self) {
            .accept_all => .{ .control = 0x03 },
            .single => |filter| blk: {
                if (std.meta.activeTag(filter.id) != std.meta.activeTag(filter.mask)) return error.InvalidConfig;
                break :blk .{
                    .a = identifier_word(filter.id),
                    .a_mask = identifier_word(filter.mask),
                    .control = if (filter.id == .standard) 0x01 else 0x02,
                };
            },
            .dual => |ids| .{
                .a = identifier_word(.{ .standard = ids[0] }),
                .a_mask = 0x7ff << 18,
                .b = identifier_word(.{ .standard = ids[1] }),
                .b_mask = 0x7ff << 18,
                .control = 0x11,
            },
        };
    }
};

fn identifier_word(id: common.Identifier) u29 {
    return switch (id) {
        .standard => |base| @as(u29, base) << 18,
        .extended => |extended| extended,
    };
}

// ESP-IDF v6.1.1 soc/esp32s31/register/soc/twaifd_struct.h, twaifd_frame_buffer_t.
pub const Format = packed struct(u32) {
    dlc: u4,
    reserved0: u1 = 0,
    rtr: bool,
    ide: bool,
    fd: bool = false,
    reserved1: u1 = 0,
    brs: bool = false,
    esi: bool = false,
    count: u5 = 0,
    reserved2: u16 = 0,

    pub fn following_words(self: Format) error{AlignmentLost}!u5 {
        if (self.count < 3 or self.count > 19) return error.AlignmentLost;
        return self.count;
    }

    fn len(self: Format) usize {
        return if (self.rtr) 0 else @min(self.dlc, 8);
    }
};

pub fn encode(frame: common.Frame) [6]u32 {
    const format: Format = .{ .dlc = frame.dlc, .rtr = frame.rtr, .ide = frame.id == .extended };
    var words: [6]u32 = .{ @bitCast(format), identifier_word(frame.id), 0, 0, 0, 0 };
    for (frame.data[0..format.len()], 0..) |byte, i| {
        words[4 + i / 4] |= @as(u32, byte) << @intCast((i % 4) * 8);
    }
    return words;
}

pub fn decode(format: Format, id: u32, payload: [2]u32) error{InvalidFrame}!common.Frame {
    const len = format.len();
    if (format.fd or format.brs or format.count != 3 + (len + 3) / 4) return error.InvalidFrame;
    var frame: common.Frame = .{
        .id = if (format.ide) .{ .extended = @truncate(id) } else .{ .standard = @truncate(id >> 18) },
        .dlc = format.dlc,
        .rtr = format.rtr,
    };
    for (frame.data[0..len], 0..) |*byte, i| byte.* = @truncate(payload[i / 4] >> @intCast((i % 4) * 8));
    return frame;
}

pub const TxState = enum(u4) {
    ready = 1,
    transmitting = 2,
    aborting = 3,
    ok = 4,
    failed = 6,
    aborted = 7,
    empty = 8,
    _,

    pub fn live(self: TxState) bool {
        return self == .ready or self == .transmitting or self == .aborting;
    }

    pub fn retired(self: TxState) bool {
        return self == .ok or self == .failed or self == .aborted;
    }
};

pub const Terminal = enum { sent, tx_failed, bus_off, aborted, failed };
fn terminal(state: TxState, bus_off: bool, counter_advanced: bool) ?Terminal {
    return switch (state) {
        .ready, .transmitting, .aborting => null,
        .ok => .sent,
        .failed => if (!bus_off) .tx_failed else if (counter_advanced) .sent else .bus_off,
        .aborted => .aborted,
        else => .failed,
    };
}

pub const Tx = struct {
    baseline: u32,
    abort_requested: bool = false,
    terminal: ?Terminal = null,

    pub fn observe(self: *Tx, state: TxState, bus_off: bool, counter_advanced: bool) bool {
        if (self.terminal != null) return false;
        self.terminal = terminal(state, bus_off, counter_advanced);
        if (state == .aborting) self.abort_requested = true;
        return state == .ready or state == .transmitting;
    }

    pub fn collect(tx: *?Tx, check: error{Timeout}!void) error{ Timeout, Pending, NotTransmitting }!Terminal {
        try check;
        const reservation = tx.* orelse return error.NotTransmitting;
        const result = reservation.terminal orelse return error.Pending;
        tx.* = null;
        return result;
    }
};

pub fn budget(sample: u64, deadline_us: u64, ticks_per_us: u52) error{ Timeout, InvalidDeadline }!Budget {
    if (ticks_per_us == 0) return error.InvalidDeadline;
    const now_us = sample / ticks_per_us;
    if (deadline_us <= now_us) return error.Timeout;
    const span = std.math.cast(u32, deadline_us - now_us) orelse return error.InvalidDeadline;
    const polls = @min(@as(u64, span) *| ticks_per_us, std.math.maxInt(u32));
    return Budget.init(@truncate(sample - sample % ticks_per_us), span, @intCast(polls), ticks_per_us) catch
        return error.InvalidDeadline;
}

test "TWAI timing and filter words" {
    const t = std.testing;
    const timing = try Timing.init(40_000_000, .mbps1);
    try t.expectEqual(Timing{ .source_hz = 40_000_000, .brp = 2, .prop = 4, .ph1 = 11, .ph2 = 4, .sjw = 1 }, timing);
    try t.expectEqual(@as(u6, 3), (try Timing.init(32_000_000, .mbps1)).ph2);
    try t.expectError(error.InvalidConfig, Timing.init(39_999_999, .mbps1));
    const dual = try Filter.dual_standard(0x321, 0x6a5).words();
    try t.expectEqual(Filter.Words{ .a = 0x321 << 18, .b = 0x6a5 << 18, .a_mask = 0x7ff << 18, .b_mask = 0x7ff << 18, .control = 0x11 }, dual);
    const extended = try Filter.extended(0x12345678).words();
    try t.expectEqual(Filter.Words{ .a = 0x12345678, .a_mask = 0x1fff_ffff, .control = 2 }, extended);
}

test "TWAI TX words and classical RX lengths" {
    const t = std.testing;
    try t.expectEqual([6]u32{ 5, 0x123 << 18, 0, 0, 0x04030201, 5 }, encode(.{
        .id = .{ .standard = 0x123 },
        .dlc = 5,
        .data = .{ 1, 2, 3, 4, 5, 0xff, 0xff, 0xff },
    }));
    try t.expectEqual([6]u32{ 0x6f, 0x12345678, 0, 0, 0, 0 }, encode(.{
        .id = .{ .extended = 0x12345678 },
        .dlc = 15,
        .rtr = true,
        .data = @splat(0xff),
    }));
    for (0..16) |dlc| {
        for ([_]bool{ false, true }) |rtr| {
            const len = if (rtr) 0 else @min(dlc, 8);
            var format: Format = .{ .dlc = @intCast(dlc), .rtr = rtr, .ide = true, .count = @intCast(3 + (len + 3) / 4) };
            const payload: [2]u32 = @splat(0xaaaaaaaa);
            const frame = try decode(format, 0x12345678, payload);
            try t.expectEqual(dlc, frame.dlc);
            for (frame.data, 0..) |byte, i| try t.expectEqual(@as(u8, if (i < len) 0xaa else 0), byte);
            format.fd = true;
            try t.expectError(error.InvalidFrame, decode(format, 0, payload));
            format.fd = false;
            format.brs = true;
            try t.expectError(error.InvalidFrame, decode(format, 0, payload));
            format.brs = false;
            format.count -= 1;
            try t.expectError(error.InvalidFrame, decode(format, 0, payload));
        }
    }
}

test "TWAI TX results and bounded waits" {
    const t = std.testing;
    try t.expectEqual(.sent, terminal(.ok, true, false).?);
    try t.expectEqual(.sent, terminal(.failed, true, true).?);
    try t.expectEqual(.bus_off, terminal(.failed, true, false).?);
    try t.expectEqual(.aborted, terminal(.aborted, true, false).?);
    try t.expectEqual(.failed, terminal(.empty, false, false).?);
    try t.expectEqual(null, terminal(.aborting, true, false));
    try t.expectError(error.Timeout, budget(31, 1, 16));
    try t.expectError(error.InvalidDeadline, budget(0, @as(u64, 1) << 32, 16));
    var wait = try budget(31, 2, 16);
    try t.expect(!wait.expired(31));
    try t.expect(wait.expired(32));
}

test "TWAI record boundary bounds" {
    const t = std.testing;
    for (0..32) |count| {
        const format: Format = .{ .dlc = 0, .rtr = false, .ide = false, .count = @intCast(count) };
        if (count >= 3 and count <= 19) {
            try t.expectEqual(count, try format.following_words());
        } else try t.expectError(error.AlignmentLost, format.following_words());
    }
}

test "TWAI expiry keeps an immediately cached result for one collection" {
    const t = std.testing;
    var tx: ?Tx = .{ .baseline = 42 };
    try t.expect(!tx.?.observe(.ok, false, false));
    try t.expectError(error.Timeout, Tx.collect(&tx, error.Timeout));
    try t.expect(!tx.?.observe(.failed, true, false));
    try t.expectEqual(.sent, try Tx.collect(&tx, {}));
    try t.expectError(error.NotTransmitting, Tx.collect(&tx, {}));
}

test "TWAI owner and both pad reservations survive refused admission and release" {
    const t = std.testing;
    var bank0: u8 = 0;
    var bank1: u8 = 0;
    const pins: Pins = .{ .tx = 2, .rx = 3 };
    const claims: [2]?Claim = .{ .{ .owner = &bank0, .pins = pins }, null };
    try t.expectError(error.Busy, Claim.check(claims, 0, .{ .tx = 4, .rx = 5 }));
    try Claim.verify(claims[0], &bank0, pins);
    try t.expectError(error.Busy, Claim.check(claims, 1, .{ .tx = 4, .rx = 2 }));
    try Claim.verify(claims[0], &bank0, pins);
    try t.expectError(error.Busy, Claim.check(claims, 1, .{ .tx = 3, .rx = 5 }));
    try Claim.verify(claims[0], &bank0, pins);
    try t.expectError(error.Unavailable, Claim.verify(claims[0], &bank1, pins));
    try t.expectError(error.Unavailable, Claim.verify(claims[0], &bank0, .{ .tx = 2, .rx = 4 }));
    try Claim.verify(claims[0], &bank0, pins);
    try Claim.check(claims, 1, .{ .tx = 4, .rx = 4 });
}
