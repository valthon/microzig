//! The rules of table 6 in docs/design/efr32-ieee802154.md, each at its limits.
const std = @import("std");
const drivers = @import("radio_drivers");
const rail = @import("rail_calls.zig");
const rules = @import("ieee802154_rules.zig");
const Frames = rules.Frames(drivers);
const Interface = drivers.base.IEEE802154_Radio;
const mac = drivers.ieee802154;

const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

const pan = 0x1234;
const own_extended: [8]u8 = @splat(7);
const settings: mac.frame.Filter = .{ .pan = pan, .short = 1, .extended = own_extended };

const Mode = enum(u2) { none = 0, short = 2, extended = 3 };

const Shape = struct {
    frame_type: u3 = 1,
    version: u2 = 0,
    destination: Mode = .short,
    source: Mode = .short,
    compressed: bool = true,
    level: u3 = 0,
    ack: bool = true,
    sequence: bool = true,
    header_ies: bool = false,
    payload: []const u8 = &.{},
    destination_pan: u16 = pan,

    const Built = struct { buffer: [Interface.max_frame_len]u8 = @splat(0), len: usize = 0, header: usize = 0 };

    fn legal(self: *const Shape) bool {
        if (self.version == 2) return true;
        return self.sequence and !self.header_ies and
            (!self.compressed or (self.destination != .none and self.source != .none)) and
            (self.level == 0 or self.version == 1);
    }

    /// `header` is what the ACK needs: up to the source address, or the auxiliary
    /// security header of a version 2 frame.
    fn build(self: *const Shape) Built {
        var out: Built = .{};
        const fcf = @as(u16, self.frame_type) | @as(u16, @intFromBool(self.level != 0)) << 3 |
            @as(u16, @intFromBool(self.ack)) << 5 | @as(u16, @intFromBool(self.compressed)) << 6 |
            @as(u16, @intFromBool(!self.sequence)) << 8 | @as(u16, @intFromBool(self.header_ies)) << 9 |
            @as(u16, @backingInt(self.destination)) << 10 | @as(u16, self.version) << 12 |
            @as(u16, @backingInt(self.source)) << 14;
        put(&out, &.{ @truncate(fcf), @truncate(fcf >> 8) });
        if (self.sequence) put(&out, &.{9});
        const both_extended = self.destination == .extended and self.source == .extended;
        const destination_pan = if (self.version < 2)
            self.destination != .none
        else if (self.destination == .none)
            self.source == .none and self.compressed
        else if (self.source == .none or both_extended)
            !self.compressed
        else
            true;
        const source_pan = self.source != .none and !self.compressed and
            !(self.version == 2 and both_extended);
        if (destination_pan) put(&out, &.{ @truncate(self.destination_pan), @truncate(self.destination_pan >> 8) });
        put(&out, switch (self.destination) {
            .none => &.{},
            .short => &.{ 1, 0 },
            .extended => &own_extended,
        });
        if (source_pan) put(&out, &.{ 0x34, 0x12 });
        put(&out, switch (self.source) {
            .none => &.{},
            .short => &.{ 2, 0 },
            .extended => &@as([8]u8, @splat(9)),
        });
        out.header = out.len;
        if (self.level != 0) {
            put(&out, &.{ 0x08 | @as(u8, self.level), 5, 0, 0, 0, 1 });
            if (self.version == 2) out.header = out.len;
        }
        // A CSL IE and the termination that announces a payload without IEs.
        if (self.header_ies) put(&out, &.{ 0x04, 0x0d, 1, 0, 2, 0, 0x80, 0x3f });
        put(&out, self.payload);
        out.len += mac.ccm.mic_len(self.level);
        return out;
    }

    fn put(out: *Built, bytes: []const u8) void {
        @memcpy(out.buffer[out.len..][0..bytes.len], bytes);
        out.len += bytes.len;
    }
};

test "CSMA settings follow the request" {
    try expect_equal(rail.Csma{ .min_exponent = 0, .max_exponent = 0, .tries = 1 }, rules.csma(0).?);
    for (1..6) |backoffs| {
        const found = rules.csma(@intCast(backoffs)).?;
        try expect_equal(rail.Csma{ .min_exponent = 3, .max_exponent = 5, .tries = @intCast(backoffs + 1) }, found);
    }
    try expect(rules.csma(6) == null);
    // Without a backoff RAIL has no other delay either.
    try expect_equal(0, rules.csma(0).?.backoff_us());
    try expect_equal(320, rules.csma(1).?.backoff_us());
    try expect(rules.csma(255) == null);
}

test "staged frames hold no protected plaintext" {
    const secret: [40]u8 = @splat(0xa5);
    for (0..8) |level| for ([_]bool{ false, true }) |ies| for ([_]Mode{ .none, .short, .extended }) |source| for ([_]bool{ false, true }) |sequence| {
        const shape: Shape = .{
            .version = 2,
            .source = source,
            .sequence = sequence,
            .ack = false,
            .level = @intCast(level),
            .header_ies = ies,
            .payload = &secret,
        };
        const frame = shape.build();
        const bytes = frame.buffer[0..frame.len];
        const secured = mac.ccm.mic_len(@intCast(level)) != 0;
        const plan = try mac.keys.TxPlan.prepare(bytes, if (secured) .assign_counter else .none);
        const first = Frames.first_rewritten(&plan);
        var fifo: [rail.tx_fifo_len]u8 = @splat(0xee);
        rules.stage(&fifo, bytes, first);
        try expect_equal(bytes.len + 2, fifo[0]);
        const shown = first orelse bytes.len;
        try std.testing.expectEqualSlices(u8, bytes[0..shown], fifo[1..][0..shown]);
        for (fifo[1 + shown .. 1 + bytes.len]) |byte| try expect_equal(0, byte);
        if (secured) {
            try expect_equal(plan.aux + 1, first.?);
            try expect(std.mem.findScalar(u8, fifo[1..][0..bytes.len], 0xa5) == null);
        } else if (ies and level == 0) {
            try expect_equal(plan.csl_offset.?, first.?);
        } else try expect(first == null);
        // The rewrite leaves nothing behind.
        rules.rewrite(&fifo, bytes, first orelse 0);
        try std.testing.expectEqualSlices(u8, bytes, fifo[1..][0..bytes.len]);
    };
}

test "a resend is sealed again and sent again as it is" {
    const frame = (Shape{ .version = 2, .level = 5, .header_ies = true, .payload = "secret" }).build();
    var plan = try mac.keys.TxPlan.prepare(frame.buffer[0..frame.len], .assign_counter);
    try expect(!Frames.is_settled(&plan));
    plan.sealed_ok = true;
    // A new attempt has a new CSL phase.
    try expect(!Frames.is_settled(&plan));
    plan.csl_offset = null;
    try expect(Frames.is_settled(&plan));
}

test "late rewrite verdict" {
    for (3..Interface.max_frame_len) |first| {
        const before: u8 = @intCast(rail.tx_fifo_len - @min(first + 3, rail.tx_fifo_len));
        for (0..first + 2) |taken|
            try expect_equal(taken < first, rules.rewrite_in_time(before, @intCast(before + taken), first));
    }
}

test "unsent counters return" {
    var keys: mac.keys.Keys = .{};
    try keys.install(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 100 });
    const key = keys.lookup(1).?;
    const first = key.take().?;
    try expect(!Frames.counter_is_spent(&keys, 1, first, false));
    try expect_equal(100, key.next);
    try expect(Frames.counter_is_spent(&keys, 1, key.take().?, true));
    try expect_equal(101, key.next);
    // A later one is out.
    const second = key.take().?;
    _ = key.take().?;
    try expect(Frames.counter_is_spent(&keys, 1, second, false));
    try expect_equal(103, key.next);
    // The key is gone.
    const third = key.take().?;
    keys.wipe();
    try expect(Frames.counter_is_spent(&keys, 1, third, false));
    // The last value stands for none.
    try keys.install(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 0xffff_fffe });
    try expect_equal(0xffff_fffe, keys.lookup(1).?.take().?.counter);
    try expect(keys.lookup(1).?.take() == null);
}

test "RAIL's ACK flag is not enough" {
    const packet: rail.Packet = .{ .len = 5, .crc_passed = true, .is_ack = true, .channel = 11, .rssi = 0, .lqi = 0, .sync_end = 0 };
    const sent = try mac.frame.parse((Shape{}).build().buffer[0..9]);
    try expect_equal(.ours, Frames.judge_ack(&packet, sent, &.{ 0x02, 0, 9 }));
    try expect_equal(.foreign, Frames.judge_ack(&packet, sent, &.{ 0x02, 0, 10 }));
    var other = packet;
    other.is_ack = false;
    // RAIL forgets to mark it behind another frame.
    try expect_equal(.ours, Frames.judge_ack(&other, sent, &.{ 0x02, 0, 9 }));
    try expect_equal(.none, Frames.judge_ack(&other, sent, &.{ 0x02, 0, 10 }));
    other.crc_passed = false;
    try expect_equal(.none, Frames.judge_ack(&other, sent, &.{ 0x02, 0, 9 }));
    other = packet;
    other.crc_passed = false;
    // RAIL has ended its wait with it all the same.
    try expect_equal(.foreign, Frames.judge_ack(&other, sent, &.{ 0x02, 0, 9 }));

    // An enhanced ACK names the sender of the frame.
    const enhanced = (Shape{ .version = 2 }).build();
    const asked = try mac.frame.parse(enhanced.buffer[0..enhanced.len]);
    try expect_equal(.ours, Frames.judge_ack(&packet, asked, &.{ 0x02, 0x28, 9, 0x34, 0x12, 2, 0 }));
    try expect_equal(.foreign, Frames.judge_ack(&packet, asked, &.{ 0x02, 0x28, 9, 0x34, 0x12, 3, 0 }));
    try expect_equal(.foreign, Frames.judge_ack(&packet, asked, &.{ 0x02, 0, 9 }));
}

test "delivery follows the shared filter" {
    const broadcast_pan = (Shape{ .destination_pan = 0xffff }).build();
    try expect(Frames.accepts(false, broadcast_pan.buffer[0..broadcast_pan.len], &settings));
    const foreign_pan = (Shape{ .destination_pan = 0x4321 }).build();
    try expect(!Frames.accepts(false, foreign_pan.buffer[0..foreign_pan.len], &settings));

    var reserved = (Shape{}).build();
    reserved.buffer[1] = 0x84;
    try expect(!Frames.accepts(false, reserved.buffer[0..reserved.len], &settings));

    const no_destination = (Shape{ .destination = .none, .compressed = false }).build();
    try expect(!Frames.accepts(false, no_destination.buffer[0..no_destination.len], &settings));
    var open = settings;
    open.accept_unaddressed = true;
    try expect(Frames.accepts(false, no_destination.buffer[0..no_destination.len], &open));

    const no_source = (Shape{ .source = .none, .compressed = false }).build();
    try expect(Frames.accepts(false, no_source.buffer[0..no_source.len], &settings));

    // The sniffer sees what the parser does not know, and an ACK that stands
    // is an acceptance.
    open.promiscuous = true;
    try expect(Frames.accepts(false, reserved.buffer[0..reserved.len], &open));
    try expect(Frames.accepts(true, foreign_pan.buffer[0..foreign_pan.len], &settings));
}

test "decide an ACK from part of a frame" {
    const modes = std.enums.values(Mode);
    for ([_]u3{ 1, 3 }) |frame_type| for (0..3) |version| for (0..8) |level| for (modes) |destination| for (modes) |source| {
        for ([_]bool{ false, true }) |compressed| for ([_]bool{ false, true }) |ies| for ([_]bool{ false, true }) |sequence| {
            const shape: Shape = .{
                .frame_type = frame_type,
                .version = @intCast(version),
                .level = @intCast(level),
                .destination = destination,
                .source = source,
                .compressed = compressed,
                .header_ies = ies,
                .sequence = sequence,
                .payload = &.{ 4, 1, 2, 3, 4, 5, 6 },
            };
            if (!shape.legal()) continue;
            const frame = shape.build();
            const bytes = frame.buffer[0..frame.len];
            const whole = try mac.frame.parse(bytes);
            const clear_command = version < 2 and frame_type == 3 and level == 0;
            const enough = frame.header + @intFromBool(clear_command);
            for (0..frame.len + 1) |len| {
                var part: Frames.Part = undefined;
                const known = part.read(bytes[0..len], frame.len);
                try expect_equal(len >= enough, known);
                if (!known) continue;
                const header = &part.header;
                try expect_equal(whole.frame_type, header.frame_type);
                try expect_equal(whole.version, header.version);
                try expect_equal(whole.sequence, header.sequence);
                try expect_equal(whole.ack_requested, header.ack_requested);
                try expect_equal(whole.destination_pan, header.destination_pan);
                try expect_equal(whole.source_pan, header.source_pan);
                try expect_equal(whole.destination, header.destination);
                try expect_equal(whole.source, header.source);
                try expect_equal(whole.security_enabled, header.security_enabled);
                try expect_equal(whole.auxiliary_offset, header.auxiliary_offset);
                if (version == 2) try expect_equal(whole.security, header.security);
                try expect_equal(mac.frame.filter_header(&whole, &settings), mac.frame.filter_header(header, &settings));
                var table: Frames.SourceMatch = .{};
                table.enabled = true;
                try expect_equal(
                    mac.frame.frame_pending(&whole, bytes, true, table.contains(&whole.source)),
                    table.pending(header, part.bytes()),
                );
            }
        };
    };
    // No address mode is reserved, and no level is zero.
    var part: Frames.Part = undefined;
    try expect(!part.read(&.{ 0x61, 0x84, 9, 0x34, 0x12, 1, 0, 2, 0 }, 9));
    try expect(!part.read(&.{ 0x69, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0, 0, 0, 0, 0, 0, 0 }, 40));
}

test "a command without its octet is decided at its end" {
    const frame = (Shape{ .frame_type = 3 }).build();
    var part: Frames.Part = undefined;
    try expect(part.read(frame.buffer[0..frame.len], frame.len));
    try expect(!(Frames.SourceMatch{}).pending(&part.header, part.bytes()));
}

test "pending is decided on the command" {
    var table: Frames.SourceMatch = .{};
    const poll = (Shape{ .frame_type = 3, .payload = &.{4} }).build();
    const other = (Shape{ .frame_type = 3, .payload = &.{1} }).build();
    const data = (Shape{ .payload = &.{4} }).build();
    const secured = (Shape{ .frame_type = 3, .version = 1, .level = 5, .payload = &.{1} }).build();
    const enhanced = (Shape{ .version = 2 }).build();
    const Case = struct { frame: *const Shape.Built, possible: bool };
    // Without source matching every poll may have something waiting.
    for ([_]enum { off, unknown, matched }{ .off, .unknown, .matched }) |state| {
        table.enabled = state != .off;
        if (state == .matched) try table.add(.{ .short = 2 });
        for ([_]Case{
            .{ .frame = &poll, .possible = true },
            .{ .frame = &other, .possible = false },
            .{ .frame = &data, .possible = false },
            .{ .frame = &secured, .possible = true },
            .{ .frame = &enhanced, .possible = true },
        }) |case| {
            var part: Frames.Part = undefined;
            try expect(part.read(case.frame.buffer[0..case.frame.len], case.frame.len));
            try expect_equal(case.possible and state != .unknown, table.pending(&part.header, part.bytes()));
        }
    }
}

test "source match entries" {
    var table: Frames.SourceMatch = .{};
    const extended: Interface.Address = .{ .extended = own_extended };
    try table.add(.{ .short = 2 });
    try table.add(.{ .short = 2 });
    try table.add(extended);
    try expect(table.contains(&@as(?Interface.Address, .{ .short = 2 })));
    try expect(table.contains(&@as(?Interface.Address, extended)));
    try expect(!table.contains(&@as(?Interface.Address, null)));
    try table.remove(.{ .short = 2 });
    try std.testing.expectError(error.NotFound, table.remove(.{ .short = 2 }));
    table.clear(.extended);
    try expect(!table.contains(&@as(?Interface.Address, extended)));
    for (0..table.short.len) |i| try table.add(.{ .short = @intCast(i) });
    try std.testing.expectError(error.NoSpace, table.add(.{ .short = 0x100 }));
    try table.add(.{ .short = 0 });
}

test "no ACK without a sequence number" {
    const frame = (Shape{ .version = 2, .sequence = false }).build();
    var part: Frames.Part = undefined;
    try expect(part.read(frame.buffer[0..frame.len], frame.len));
    try expect_equal(.accept, mac.frame.filter_header(&part.header, &settings));
}

test "a cancel reaches the ACK between the SFD and its end" {
    const sfd_end: u64 = 1_000;
    const over: u64 = 2_000;
    const Case = struct { asked: u64, agreed: u64, reaches: rules.Certainty };
    for ([_]Case{
        .{ .asked = 0, .agreed = 0, .reaches = .no },
        .{ .asked = 990, .agreed = 999, .reaches = .no },
        .{ .asked = 999, .agreed = 1_000, .reaches = .maybe },
        .{ .asked = 1_000, .agreed = 1_004, .reaches = .yes },
        .{ .asked = 1_990, .agreed = 1_999, .reaches = .yes },
        .{ .asked = 1_999, .agreed = 2_000, .reaches = .maybe },
        .{ .asked = 2_000, .agreed = 2_004, .reaches = .no },
    }) |case| try expect_equal(case.reaches, rules.cancel_reaches(case.asked, case.agreed, sfd_end, over));
}

test "wait only for an ACK that is owed" {
    const all = [_]rules.Certainty{ .no, .maybe, .yes };
    for ([_]bool{ false, true }) |asked| for (all) |cancelled| for (all) |paused| {
        const owed: rules.Certainty = if (!asked) .no else switch (@max(@backingInt(cancelled), @backingInt(paused))) {
            0 => .yes,
            1 => .maybe,
            else => .no,
        };
        try expect_equal(owed, rules.ack_is_owed(asked, cancelled, paused));
    };
}

test "timed admission bounds" {
    const at: u64 = 0x1_0000_0100;
    // Commitment ahead of the wanted preamble, across the wrap of RAIL's clock.
    try expect_equal(at - 160 - 750, rules.commit_time(at, false));
    try expect_equal(at - 160 - 1200, rules.commit_time(at, true));
    try expect_equal(0, rules.commit_time(100, false));
    try expect_equal(at - 158, rules.start_tick(at));
    for ([_]bool{ false, true }) |cca| {
        const least: u64 = if (cca) 897 else 443;
        try expect(rules.is_in_time(at - 160 - least, at, cca));
        try expect(!rules.is_in_time(at - 160 - least + 1, at, cca));
        try expect(!rules.is_in_time(at, at, cca));
        try expect(!rules.is_in_time(at + 5_000, at, cca));
        try expect(!rules.is_in_time(0, 100, cca));
    }
    try expect(rules.can_schedule(at - 158 - 150, at - 158));
    try expect(!rules.can_schedule(at - 158 - 149, at - 158));
    try expect(!rules.can_schedule(at, at - 158));

    try expect(rules.is_plannable(5, 5 + (1 << 31)));
    try expect(!rules.is_plannable(5, 6 + (1 << 31)));
    try expect(rules.is_plannable(at, 0));

    // Never early, and late by the published bound at most.
    try expect(!rules.is_punctual(at - 161, at));
    try expect(rules.is_punctual(at - 160, at));
    try expect(rules.is_punctual(at - 156, at));
    try expect(!rules.is_punctual(at - 155, at));
}

test "RAIL's times near a 64-bit one" {
    const near: u64 = 0x5_0000_0010;
    try expect_equal(near, rules.widen(near, 0x10));
    try expect_equal(0x4_ffff_fff0, rules.widen(near, 0xffff_fff0));
    try expect_equal(0x5_7fff_ffff, rules.widen(near, 0x7fff_ffff));
    try expect_equal(0x4_8000_0011, rules.widen(near, 0x8000_0011));
    // Nothing lies before zero.
    try expect_equal(0xffff_fff0, rules.widen(0x10, 0xffff_fff0));
}

test "window order" {
    const lead = rules.window_open_lead_us;
    const Windows = rules.Windows;
    var windows: Windows = .{};
    // The lead, and the end.
    windows.record(11, 10_000, 1_000);
    try expect_equal(10_000 - lead, windows.deadline().?);
    windows.advance(10_000 - lead - 1);
    try expect(windows.wanted() == null);
    windows.advance(10_000 - lead);
    try expect_equal(11, windows.wanted().?);
    try expect_equal(11_000, windows.deadline().?);
    windows.advance(10_999);
    try expect_equal(11, windows.wanted().?);
    windows.advance(11_000);
    try expect(windows.wanted() == null and windows.deadline() == null);

    // The pending one is replaced, and a successor replaces an earlier successor.
    windows.record(11, 20_000, 1_000);
    windows.record(12, 21_000, 5_000);
    windows.advance(20_500);
    try expect(windows.wanted() == null);
    windows.advance(21_000);
    windows.record(13, 23_000, 1_000);
    windows.record(14, 24_000, 1_000);
    try expect_equal(12, windows.wanted().?);
    windows.advance(23_500);
    try expect_equal(12, windows.wanted().?);
    windows.advance(24_000 - lead);
    try expect_equal(14, windows.wanted().?);
    windows.advance(25_000);
    try expect(windows.wanted() == null);

    // A successor within the lead keeps the receiver on.
    windows.record(11, 30_000, 1_000);
    windows.advance(30_000);
    windows.record(11, 31_000 + lead, 1_000);
    windows.advance(31_000);
    try expect_equal(11, windows.wanted().?);
    windows = .{};
    windows.record(11, 30_000, 1_000);
    windows.advance(30_000);
    windows.record(11, 31_001 + lead, 1_000);
    windows.advance(31_000);
    try expect(windows.wanted() == null);

    // One that has passed is dropped, zero cancels, sleep keeps the pending one.
    windows.advance(40_000);
    try expect(windows.next == null and windows.open == null);
    windows.record(11, 50_000, 5_000);
    windows.advance(50_000);
    windows.record(12, 60_000, 1_000);
    windows.sleep();
    try expect(windows.wanted() == null);
    windows.advance(60_000);
    try expect_equal(12, windows.wanted().?);
    windows.record(12, 61_000, 0);
    try expect(windows.wanted() == null and windows.deadline() == null);

    // The end of time is an end.
    windows.record(11, std.math.maxInt(u64) - 5, 100);
    windows.advance(std.math.maxInt(u64) - 5);
    try expect_equal(11, windows.wanted().?);
}

test "a timed transmit keeps the window that listens" {
    const lead = rules.window_open_lead_us;
    var windows: rules.Windows = .{};
    windows.record(11, 10_000, 1_000);
    windows.advance(10_000);
    windows.transmit_admitted(true);
    windows.record(12, 10_500, 1_000);
    windows.advance(10_500);
    try expect_equal(11, windows.wanted().?);
    // The successor counts as open, and does not listen before the transmit ends.
    windows.advance(11_000);
    try expect(windows.wanted() == null);
    try expect_equal(12, windows.open.?.channel);
    windows.transmit_ended(11_200);
    try expect_equal(12, windows.wanted().?);
    // One that has passed by then is dropped.
    windows = .{};
    windows.record(11, 10_000, 1_000);
    windows.transmit_admitted(false);
    windows.advance(10_000);
    try expect(windows.wanted() == null);
    windows.transmit_ended(11_000);
    try expect(windows.wanted() == null and windows.open == null);
    // A deadline that has nothing to do yet is none.
    windows = .{};
    windows.record(11, 10_000, 5_000);
    windows.advance(10_000);
    windows.transmit_admitted(true);
    windows.record(12, 11_000, 1_000);
    windows.advance(11_000 - lead);
    try expect_equal(15_000, windows.deadline().?);
    // Afterwards the window gives way to its successor again.
    windows.transmit_ended(10_600);
    windows.advance(11_000 - lead);
    try expect_equal(12, windows.wanted().?);
}

test "a start is earned at the SFD" {
    const start: u64 = 10_000;
    try expect(rules.start_is_earned(start, .{ .stopped = .{ .at = start + 160 } }));
    try expect(!rules.start_is_earned(start, .{ .stopped = .{ .at = start + 159 } }));
    try expect(rules.start_is_earned(start, .{ .stopped = .{ .at = start + 159, .waited = true } }));
    try expect(rules.start_is_earned(start, .underflow));
    try expect(rules.start_is_earned(start, .sent));
    // Whatever is known of the preamble.
    try expect(rules.start_is_earned(null, .underflow));
    try expect(rules.start_is_earned(null, .sent));
    try expect(!rules.start_is_earned(null, .{ .stopped = .{ .at = start, .waited = true } }));

    // Nothing is stopped between its preamble and its SFD.
    try expect_equal(start + 160, rules.cut_until(.tx, start, 9_000, start + 1).?);
    try expect_equal(9_000 + 160 + 95, rules.cut_until(.tx, null, 9_000, 9_001).?);
    try expect(rules.cut_until(.armed, null, 9_000, 9_000 - 31) == null);
    try expect_equal(9_000 + 160 + 95, rules.cut_until(.armed, null, 9_000, 9_000 - 30).?);
    try expect(rules.cut_until(.other, null, 9_000, 9_000) == null);
}

test "one snapshot judges a frame" {
    const Answer = rules.AckAnswer;
    const powers = [_]i8{ 0, 10 };
    const answers = answers: {
        var all: [8]Answer = undefined;
        for (&all, 0..) |*answer, i| answer.* = .{ .ack = i & 1 != 0, .pending = i & 2 != 0, .power = powers[i >> 2] };
        break :answers all;
    };
    for (answers) |then| for (answers) |now| for ([_]bool{ false, true }) |receiving| {
        const same = then.ack == now.ack and then.pending == now.pending and then.power == now.power;
        try expect_equal(then.ack and !same and receiving, rules.setting_cancels(then, now, receiving));
    };

    const changed: u64 = 0x2_0000_0005;
    try expect(rules.ended_before(changed - 1, changed));
    try expect(!rules.ended_before(changed, changed));
    try expect(!rules.ended_before(changed + (1 << 31), changed));
    try expect(!rules.ended_before(changed + (1 << 31) + 1, changed));
}

test "each frame finds the value of its end" {
    const History = rules.History(u8, 8);
    const len: usize = History.len;
    var history: History = .{ .present = 0 };
    try expect_equal(0, history.at(0).*);
    // The same value is no change.
    history.change(&0, 50);
    try expect_equal(len, history.room());
    for (0..len) |i| {
        try expect_equal(len - i, history.room());
        history.change(&@intCast(i + 1), 100 * (i + 1));
    }
    try expect_equal(0, history.room());
    for (0..len + 1) |i| {
        try expect_equal(i, history.at(100 * i).*);
        try expect_equal(i, history.at(100 * i + 99).*);
    }
    // With no room left only the newest of the earlier ones is given up.
    history.change(&99, 5_000);
    for (0..len - 1) |i| try expect_equal(i, history.at(100 * i + 99).*);
    try expect_equal(len, history.at(100 * len - 1).*);
    try expect_equal(len, history.at(4_999).*);
    try expect_equal(99, history.at(5_000).*);
    history.forget(299);
    try expect_equal(2, history.at(299).*);
    history.forget(300);
    try expect_equal(3, history.at(300).*);
    try expect_equal(len, history.at(4_999).*);
    try expect_equal(3, history.room());
    history.forget(5_000);
    try expect_equal(99, history.at(0).*);
    try expect_equal(len, history.room());
}

test "an interrupted sample is no drift" {
    const limit = rules.clock_sample_us;
    const bound = rules.drift_bound_us;
    var clock: rules.Clock = .{ .offset = 0x1_0000_0000 - 5_000 };
    const Sample = rules.Clock.Sample;
    const before: u64 = 5_000;
    const sample = struct {
        fn at(rail_after: i64, length: u64) Sample {
            const time: u64 = 0x1_0000_0000;
            return .{ .before = before, .rail = @truncate(time +% @as(u64, @bitCast(rail_after))), .after = before + length };
        }
    }.at;
    try expect_equal(.good, clock.judge(sample(0, limit)).verdict);
    try expect_equal(.unusable, clock.judge(sample(0, limit + 1)).verdict);
    // RAIL's reading can lie anywhere in the interval, and as far beyond it as the bound.
    for ([_]i64{ 0, limit, -bound, limit + bound }) |rail_after| {
        const found = clock.judge(sample(rail_after, limit));
        try expect_equal(.good, found.verdict);
        try expect_equal(0x1_0000_0000 +% @as(u64, @bitCast(rail_after)), found.time);
    }
    for ([_]i64{ -bound - 1, limit + bound + 1 }) |rail_after| {
        const found = clock.judge(sample(rail_after, limit));
        try expect_equal(.stalled, found.verdict);
        try expect_equal(0x1_0000_0000 + limit, found.time);
    }
    // Tries that are too long say nothing about the clocks, and the time goes on.
    const long = clock.judge(sample(500_000, 90));
    try expect_equal(.unusable, long.verdict);
    try expect_equal(0x1_0000_0000 + 90, long.time);
    // The two ways to tell the time never step back between them.
    try expect_equal(0x1_0000_0000 + 90, clock.note(long.time));
    try expect_equal(0x1_0000_0000 + 90, clock.note(0x1_0000_0000 + 60));
}

test "a new offset never goes back" {
    const Sample = rules.Clock.Sample;
    const run = rules.clock_run_us;
    const start = struct {
        fn pair(clock: *rules.Clock, hal: u64, reading: u32, hal_run: u64, rail_run: u32) bool {
            const first: Sample = .{ .before = hal, .rail = reading, .after = hal + 2 };
            const second: Sample = .{ .before = hal + hal_run, .rail = reading +% rail_run, .after = hal + hal_run + 2 };
            return clock.restart(&first, &second);
        }
    }.pair;
    const now: u64 = 0x3_0000_2000;
    const hal = 9_000;
    const old: rules.Clock = .{ .offset = now - hal, .last = now };

    // Ahead: by a halt of two seconds, and across the wrap.
    for ([_]u64{ 2_000_000, 0xf000_0000 }) |ahead| {
        var clock = old;
        try expect(start(&clock, hal, @truncate(now + ahead), run + 2, run + 2));
        const later: Sample = .{ .before = hal + 500, .rail = @truncate(now + ahead + 500), .after = hal + 502 };
        const found = clock.judge(later);
        try expect_equal(.good, found.verdict);
        try expect_equal(now + ahead + 500, found.time);
    }
    // Behind the last value: nearly a whole turn further.
    {
        var clock = old;
        try expect(start(&clock, hal, @truncate(now - 5_000), run + 2, run + 2));
        const second = now - 5_000 + run + 2;
        try expect_equal(second + (1 << 32), clock.judge(.{ .before = hal + run + 2, .rail = @truncate(second), .after = hal + run + 4 }).time);
    }
    // No drift, but a last value that is a little ahead of RAIL: no turn is skipped.
    {
        var clock = old;
        clock.last = now + run + 2 + 15;
        try expect(start(&clock, hal, @truncate(now), run + 2, run + 2));
        const found = clock.judge(.{ .before = hal + 500, .rail = @truncate(now + 500), .after = hal + 502 });
        try expect_equal(now + 500, found.time);
    }
    // A clock that stands still or runs wrong keeps the old offset.
    for ([_]u32{ 0, run / 2, run + 50, 5 * run }) |rail_run| {
        var clock = old;
        try expect(!start(&clock, hal, 0x5000_0000, run + 2, rail_run));
        try expect_equal(old, clock);
    }
    // So do samples that are too near to tell, or too long.
    {
        var clock = old;
        try expect(!start(&clock, hal, 0x5000_0000, run, run));
        const long: Sample = .{ .before = hal, .rail = 0x5000_0000, .after = hal + rules.clock_sample_us + 1 };
        const short: Sample = .{ .before = hal + 500, .rail = 0x5000_0000 + 500, .after = hal + 502 };
        try expect(!clock.restart(&long, &short));
        try expect_equal(old, clock);
    }
}

test "no deadline is armed in the past" {
    const now: u64 = 0x1_ffff_fff0;
    const Arming = rules.Arming;
    const soon: Arming = .{ .time = 20, .mode = .delay, .expires = now + 20 };
    try expect_equal(soon, rules.arming(0, now));
    try expect_equal(soon, rules.arming(now, now));
    try expect_equal(soon, rules.arming(now + 19, now));
    try expect_equal(Arming{ .time = 0x4, .mode = .absolute, .expires = now + 20 }, rules.arming(now + 20, now));
    const far = now + (1 << 30);
    const furthest: Arming = .{ .time = @truncate(far), .mode = .absolute, .expires = far };
    try expect_equal(furthest, rules.arming(far, now));
    try expect_equal(furthest, rules.arming(far + 1, now));
    try expect_equal(furthest, rules.arming(std.math.maxInt(u64), now));
}

test "ACK CSL phase" {
    // Three octets have arrived with the PHR, which says 20 with the FCS.
    const now: u64 = 0x1_0000_0000;
    const end = rules.arrival_end(now, 3, 20);
    try expect_equal(now - 96 - 7 + 21 * 32, end.latest);
    try expect_equal(now - 96 - 24 + 21 * 32, end.middle);
    try expect_equal(end.middle + 190 + 160, rules.ack_reference(end.middle));
    try expect_equal(end.latest + 190 + 192 + 32 * 5, rules.ack_end(end.latest, 5));
    // A phase of zero is a whole period, and half a unit rounds up.
    const reference = rules.ack_reference(end.middle);
    try expect_equal(3_125, mac.ack.csl_phase(3_125, reference, reference).?);
    try expect_equal(1, mac.ack.csl_phase(3_125, reference, reference + 80).?);
    try expect_equal(3_125, mac.ack.csl_phase(3_125, reference, reference + 79).?);
}
