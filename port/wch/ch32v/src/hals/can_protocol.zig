//! CAN 2.0 frame and WCH register encodings, shared with the host tests.
const std = @import("std");
const flags = @import("flag_clear.zig");

pub const Identifier = union(enum) {
    standard: u11,
    extended: u29,

    /// RM §24.7.9: STID, EXID, IDE, RTR, TXRQ.
    pub fn pack(self: Identifier, remote: bool) u32 {
        const id = switch (self) {
            .standard => |id| @as(u32, id) << 21,
            .extended => |id| @as(u32, id) << 3 | 4,
        };
        return id | (@as(u32, @intFromBool(remote)) << 1);
    }

    fn unpack(word: u32) Identifier {
        return if (word & 4 == 0) .{ .standard = @truncate(word >> 21) } else .{ .extended = @truncate(word >> 3) };
    }
};

pub const Frame = struct {
    id: Identifier,
    remote: bool = false,
    dlc: u4,
    data: [8]u8 = @splat(0),

    pub fn pack_data(self: Frame) error{InvalidDlc}![2]u32 {
        if (self.dlc > 8) return error.InvalidDlc;
        var bytes: [8]u8 = @splat(0);
        if (!self.remote) @memcpy(bytes[0..self.dlc], self.data[0..self.dlc]);
        return .{ std.mem.readInt(u32, bytes[0..4], .little), std.mem.readInt(u32, bytes[4..8], .little) };
    }

    pub fn unpack(id: u32, dlc: u4, low: u32, high: u32) Frame {
        var frame: Frame = .{ .id = .unpack(id), .remote = id & 2 != 0, .dlc = dlc };
        if (!frame.remote) {
            std.mem.writeInt(u32, frame.data[0..4], low, .little);
            std.mem.writeInt(u32, frame.data[4..8], high, .little);
            @memset(frame.data[@min(dlc, 8)..], 0);
        }
        return frame;
    }
};

pub const Timing = struct {
    brp: u10,
    ts1: u4,
    ts2: u3,
    sjw: u2,

    pub fn init(comptime pclk1_hz: u32, comptime bitrate: u32, comptime sample_point_permille: u16) Timing {
        @setEvalBranchQuota(10_000);
        return comptime compute(pclk1_hz, bitrate, sample_point_permille) orelse
            @compileError("CAN cannot achieve this bitrate and sample point");
    }

    pub fn valid(self: Timing) bool {
        const ts1 = @as(u32, self.ts1) + 1;
        const ts2 = @as(u32, self.ts2) + 1;
        const sjw = @as(u32, self.sjw) + 1;
        return ts1 + ts2 + 1 >= 8 and ts2 >= 2 and sjw < ts1 and sjw <= ts2;
    }

    pub fn divisor(self: Timing) u32 {
        return (@as(u32, self.brp) + 1) * (@as(u32, self.ts1) + self.ts2 + 3);
    }

    fn compute(clock: u32, bitrate: u32, sample: u16) ?Timing {
        if (bitrate == 0 or bitrate > 1_000_000 or clock == 0 or sample >= 1000) return null;
        var best: ?Timing = null;
        var best_delta: u32 = 1001;
        var best_quanta: u32 = 1;
        // On ties keep the larger number of quanta.
        var quanta: u32 = 25;
        while (quanta >= 8) : (quanta -= 1) {
            const rate = bitrate * quanta;
            if (clock % rate != 0) continue;
            const prescaler = clock / rate;
            if (prescaler > 1024) continue;
            for (2..9) |segment2| {
                if (segment2 + 1 >= quanta) break;
                const segment1 = quanta - @as(u32, @intCast(segment2)) - 1;
                if (segment1 < 2 or segment1 > 16) continue;
                const delta = @abs(@as(i32, @intCast((segment1 + 1) * 1000)) -
                    @as(i32, @intCast(quanta * sample)));
                if (delta > 1000 or delta * best_quanta >= best_delta * quanta) continue;
                best = .{ .brp = @intCast(prescaler - 1), .ts1 = @intCast(segment1 - 1), .ts2 = @intCast(segment2 - 1), .sjw = 0 };
                best_delta = delta;
                best_quanta = quanta;
            }
        }
        return best;
    }
};

pub const Filter = struct {
    kind: union(enum) {
        mask32: struct { id: u32, mask: u32 },
        list32: [2]u32,
        mask16: [2]struct { id: u16, mask: u16 },
        list16: [4]u16,
    },
    fifo: enum { fifo0, fifo1 },

    pub const accept_all: Filter = .{ .kind = .{ .mask32 = .{ .id = 0, .mask = 0 } }, .fifo = .fifo0 };

    /// RM §24.5.6: 16-bit keys retain EXID[17:15].
    pub fn pack16(id: Identifier, remote: bool) u16 {
        const rtr = @as(u16, @intFromBool(remote)) << 4;
        return switch (id) {
            .standard => |v| (@as(u16, v) << 5) | rtr,
            .extended => |v| (@as(u16, @truncate(v >> 13)) & 0xffe0) | rtr | 8 | @as(u16, @intCast((v >> 15) & 7)),
        };
    }

    pub fn encode(self: Filter) struct { words: [2]u32, wide: bool, list: bool } {
        return switch (self.kind) {
            .mask32 => |v| .{ .words = .{ v.id, v.mask }, .wide = true, .list = false },
            .list32 => |v| .{ .words = v, .wide = true, .list = true },
            .mask16 => |v| .{ .words = .{ pair(v[0].id, v[0].mask), pair(v[1].id, v[1].mask) }, .wide = false, .list = false },
            .list16 => |v| .{ .words = .{ pair(v[0], v[1]), pair(v[2], v[3]) }, .wide = false, .list = true },
        };
    }

    fn pair(low: u16, high: u16) u32 {
        return @as(u32, high) << 16 | low;
    }
};

pub const ErrorState = enum { active, warning, passive, bus_off };

fn state_from_counters(tec: u16, rec: u16) ErrorState {
    if (tec >= 256) return .bus_off;
    if (tec >= 128 or rec >= 128) return .passive;
    if (tec >= 96 or rec >= 96) return .warning;
    return .active;
}

pub fn state_from_status(status: u32) ErrorState {
    // RM §24.7.7: these flags expose thresholds beyond the counter fields.
    const tec: u16 = if (status & 4 != 0) 256 else if (status & 2 != 0) 128 else if (status & 1 != 0) 96 else 0;
    return state_from_counters(tec, 0);
}

/// Keep the first sampled protocol error until the application reads it.
pub const ErrorLatch = struct {
    code: u3 = 0,
    // A post-clear sample can already describe a still-pending IRQ. Keep
    // its identity across take() so that acknowledging it cannot replay it.
    sampled_pending: ?u32 = null,

    pub fn record(self: *ErrorLatch, code: u3) void {
        if (self.code == 0 and code != 0 and code != 7) self.code = code;
    }

    pub fn before_acknowledgement(self: *ErrorLatch, status: u32) void {
        if (status != self.sampled_pending) self.record(@truncate(status >> 4));
        self.sampled_pending = null;
    }

    pub fn after_acknowledgement(self: *ErrorLatch, before: u32, after: u32, reasserted: bool) void {
        // An unchanged status was not sampled after the clear. A newly
        // asserted ERRI in that case still needs its own acknowledgement.
        if (after == before) return;

        const code: u3 = @truncate(after >> 4);
        self.record(code);
        if (reasserted and code != 0 and code != 7) self.sampled_pending = after;
    }

    pub fn take(self: *ErrorLatch) u3 {
        const code = self.code;
        self.code = 0;
        return code;
    }
};

test "can: first sampled LEC stays latched until reported" {
    var latch: ErrorLatch = .{};
    latch.record(7);
    latch.record(0);
    latch.record(2);
    latch.record(6);
    try std.testing.expectEqual(2, latch.take());
    try std.testing.expectEqual(0, latch.take());
    latch.record(6);
    try std.testing.expectEqual(6, latch.take());
}

test "can: preserve the first post-clear LEC without replaying its pending interrupt" {
    var latch: ErrorLatch = .{};
    const first = 0x0001_0030;
    const later = 0x0002_0040;

    latch.before_acknowledgement(0);
    latch.after_acknowledgement(0, first, true);
    try std.testing.expectEqual(3, latch.take());
    latch.before_acknowledgement(first);
    latch.after_acknowledgement(first, first, false);
    try std.testing.expectEqual(0, latch.take());

    latch.before_acknowledgement(0);
    latch.after_acknowledgement(0, first, true);
    latch.before_acknowledgement(later);
    latch.after_acknowledgement(later, later, false);
    try std.testing.expectEqual(3, latch.take());

    latch.before_acknowledgement(0);
    latch.after_acknowledgement(0, first, true);
    try std.testing.expectEqual(3, latch.take());
    latch.before_acknowledgement(later);
    latch.after_acknowledgement(later, later, false);
    try std.testing.expectEqual(4, latch.take());
}

test "can: reasserted ACK errors with unchanged counters report again" {
    var latch: ErrorLatch = .{};
    const passive_ack_error = 0x0080_0032;
    latch.before_acknowledgement(passive_ack_error);
    latch.after_acknowledgement(passive_ack_error, passive_ack_error, true);
    try std.testing.expectEqual(3, latch.take());

    latch.before_acknowledgement(passive_ack_error);
    latch.after_acknowledgement(passive_ack_error, passive_ack_error, false);
    try std.testing.expectEqual(3, latch.take());
    try std.testing.expectEqual(0, latch.take());
}

pub const TxResult = enum { ok, arbitration_lost, @"error", aborted };

/// RM §24.7.3: Only RQCP makes the corresponding result flags final.
/// Hardware can complete before an ABRQ write takes effect.
pub fn tx_completion(status: u32, mailbox: usize) ?TxResult {
    const completed = status >> @as(u5, @intCast(mailbox * 8));
    if (completed & 1 == 0) return null;
    if (completed & 2 != 0) return .ok;
    if (completed & 4 != 0) return .arbitration_lost;
    if (completed & 8 != 0) return .@"error";
    return .aborted;
}

pub fn tx_clear_mask(mailbox: usize) u32 {
    return flags.rw1(0x000f_0f0f, @as(u32, 0xff) << @as(u5, @intCast(8 * mailbox)));
}

// RM §24.7.4: acknowledge FOVR independently of FULL and RFOM.
const fifo_overrun = 1 << 4;

pub fn capture_receive_overrun(count: *u32, fifo: anytype, status: u32) void {
    if (status & fifo_overrun != 0) {
        count.* +|= 1;
        fifo.write_raw(rx_clear_mask(fifo_overrun));
    }
}

pub fn check_receive_overrun(count: *u32, fifos: anytype) error{RxOverrun}!void {
    inline for (fifos) |fifo| capture_receive_overrun(count, fifo, fifo.raw);
    if (count.* != 0) {
        count.* = 0;
        return error.RxOverrun;
    }
}

test "can: receive reports pending FIFO overruns before releasing a retained frame" {
    const Fifo = struct {
        raw: u32,
        last_write: u32 = 0,

        fn write_raw(self: *@This(), mask: u32) void {
            self.last_write = mask;
            self.raw &= ~mask;
        }
    };

    // FULL and one retained hardware frame are also pending on each FIFO.
    for ([_][2]u32{ .{ 0x19, 0x09 }, .{ 0x09, 0x19 }, .{ 0x19, 0x19 } }) |status| {
        var fifo0: Fifo = .{ .raw = status[0] };
        var fifo1: Fifo = .{ .raw = status[1] };
        const fifos = .{ &fifo0, &fifo1 };
        var count: u32 = 0; // The ISR has not serviced either FIFO.
        var ring_count: usize = 1;
        const report = check_receive_overrun(&count, fifos);
        if (report) |_| ring_count -= 1 else |_| {}
        try testing.expectError(error.RxOverrun, report);
        try testing.expectEqual(1, ring_count);
        try testing.expectEqual(0x09, fifo0.raw);
        try testing.expectEqual(0x09, fifo1.raw);
        try testing.expectEqual(status[0] & 0x10, fifo0.last_write);
        try testing.expectEqual(status[1] & 0x10, fifo1.last_write);
        // A delayed ISR sees the acknowledgements and cannot count them twice.
        capture_receive_overrun(&count, &fifo0, fifo0.raw);
        capture_receive_overrun(&count, &fifo1, fifo1.raw);
        try check_receive_overrun(&count, fifos);

        // An overrun already captured by the ISR is still reported once.
        fifo0.raw |= fifo_overrun;
        capture_receive_overrun(&count, &fifo0, fifo0.raw);
        try testing.expectError(error.RxOverrun, check_receive_overrun(&count, fifos));
        try check_receive_overrun(&count, .{});
    }
}

pub fn rx_clear_mask(status: u32) u32 {
    return flags.rw1(0x18, status);
}

const testing = std.testing;

test "can: identifier pack round trip" {
    for ([_]Identifier{ .{ .standard = 0x7ff }, .{ .extended = 0x1fff_ffff }, .{ .extended = 0 } }) |id| {
        try testing.expectEqual(id, Identifier.unpack(id.pack(false)));
        try testing.expect(Frame.unpack(id.pack(true), 0, 0, 0).remote);
    }
}

test "can: dlc above 8 reads 8 bytes" {
    for (9..16) |dlc| {
        const frame = Frame.unpack(0, @intCast(dlc), 0x04030201, 0x08070605);
        try testing.expectEqual(dlc, frame.dlc);
        try testing.expectEqual([8]u8{ 1, 2, 3, 4, 5, 6, 7, 8 }, frame.data);
        try testing.expectError(error.InvalidDlc, frame.pack_data());
    }
}

test "can: remote frame packs no data" {
    const frame: Frame = .{ .id = .{ .standard = 42 }, .remote = true, .dlc = 8, .data = @splat(42) };
    try testing.expectEqual([2]u32{ 0, 0 }, try frame.pack_data());
    const received = Frame.unpack(frame.id.pack(true), frame.dlc, 1, 1);
    try testing.expectEqual(@as(u4, 8), received.dlc);
    try testing.expectEqual(@as([8]u8, @splat(0)), received.data);
}

test "can: timing rejects out-of-range segments" {
    try testing.expect(!(Timing{ .brp = 0, .ts1 = 4, .ts2 = 0, .sjw = 0 }).valid());
    try testing.expect(!(Timing{ .brp = 0, .ts1 = 3, .ts2 = 1, .sjw = 0 }).valid());
    try testing.expect(!(Timing{ .brp = 0, .ts1 = 5, .ts2 = 1, .sjw = 2 }).valid());
    try testing.expect(!(Timing{ .brp = 0, .ts1 = 3, .ts2 = 3, .sjw = 3 }).valid());
    try testing.expect((Timing{ .brp = 0, .ts1 = 4, .ts2 = 3, .sjw = 3 }).valid());
    try testing.expectEqual(null, Timing.compute(8_000_000, 1_000_000, 125));
    try testing.expectEqual(null, Timing.compute(36_000_000, 1_000_001, 875));
    try testing.expectEqual(null, Timing.compute(36_000_000, 999_999, 875));
    try testing.expectEqual(null, Timing.compute(36_000_000, 500_000, 999));
}

test "can: timing exact for 125k..1M at 36/72 MHz PCLK1" {
    inline for (.{ 36_000_000, 72_000_000 }) |clock| {
        inline for (.{ 125_000, 250_000, 500_000, 1_000_000 }) |rate| {
            const timing = Timing.init(clock, rate, 875);
            const quanta = @as(u32, timing.ts1) + timing.ts2 + 3;
            const sample_error = @abs((@as(i32, timing.ts1) + 2) * 1000 - @as(i32, @intCast(quanta * 875)));
            try testing.expect(timing.valid());
            try testing.expectEqual(clock, rate * timing.divisor());
            try testing.expect(sample_error <= 1000);
        }
    }
}

test "can: error state from counters" {
    try testing.expectEqual(.active, state_from_counters(95, 95));
    try testing.expectEqual(.warning, state_from_counters(127, 127));
    try testing.expectEqual(.passive, state_from_counters(128, 0));
    try testing.expectEqual(.passive, state_from_counters(0, 128));
    try testing.expectEqual(.passive, state_from_counters(255, 255));
    try testing.expectEqual(.bus_off, state_from_counters(256, 0));
    try testing.expectEqual(.bus_off, state_from_status(7));
}

test "can: filter bit layout" {
    const id: Identifier = .{ .extended = (0x321 << 18) | (5 << 15) | 123 };
    try testing.expectEqual(@as(u16, (0x321 << 5) | 0x1d), Filter.pack16(id, true));
    try testing.expectEqual((0x321 << 21) | (5 << 18) | (123 << 3) | 6, id.pack(true));
    const mask: Filter = .{ .kind = .{ .mask16 = .{ .{ .id = 1, .mask = 2 }, .{ .id = 3, .mask = 4 } } }, .fifo = .fifo1 };
    try testing.expectEqual([2]u32{ 0x0002_0001, 0x0004_0003 }, mask.encode().words);
    const list: Filter = .{ .kind = .{ .list16 = .{ 1, 2, 3, 4 } }, .fifo = .fifo0 };
    try testing.expectEqual(mask.encode().words, list.encode().words);
    try testing.expectEqual([2]u32{ 0, 0 }, Filter.accept_all.encode().words);
}

test "can: mailbox priority model" {
    // RM §24.5.2: arbitration bits first, mailbox index for identical IDs.
    const Model = struct {
        fn key(id: Identifier, mailbox: u2) u64 {
            return (@as(u64, id.pack(false)) << 2) | mailbox;
        }
    };
    try testing.expect(Model.key(.{ .standard = 1 }, 2) < Model.key(.{ .standard = 2 }, 0));
    try testing.expect(Model.key(.{ .standard = 1 }, 0) < Model.key(.{ .standard = 1 }, 2));
    try testing.expect(Model.key(.{ .standard = 1 }, 2) < Model.key(.{ .extended = 1 << 18 }, 0));
    try testing.expect(Model.key(.{ .extended = 1 << 18 }, 2) < Model.key(.{ .standard = 2 }, 0));
}

test "can: flag clear masks" {
    try testing.expectEqual(0x0000_000f, tx_clear_mask(0));
    try testing.expectEqual(0x0000_0f00, tx_clear_mask(1));
    try testing.expectEqual(0x000f_0000, tx_clear_mask(2));
    try testing.expectEqual(0x18, rx_clear_mask(0xff));
    try testing.expectEqual(0x10, rx_clear_mask(0x32));
}

test "can: abort request cannot override a latched transmit outcome" {
    for (0..3) |mailbox| {
        const shift: u5 = @intCast(8 * mailbox);
        const abort_request = @as(u32, 0x80) << shift;
        try testing.expectEqual(null, tx_completion(abort_request | (@as(u32, 8) << shift), mailbox));
        try testing.expectEqual(.ok, tx_completion(abort_request | (@as(u32, 3) << shift), mailbox));
        try testing.expectEqual(.arbitration_lost, tx_completion(abort_request | (@as(u32, 5) << shift), mailbox));
        try testing.expectEqual(.@"error", tx_completion(abort_request | (@as(u32, 9) << shift), mailbox));
        try testing.expectEqual(.aborted, tx_completion(abort_request | (@as(u32, 1) << shift), mailbox));
    }
}
