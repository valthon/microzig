const std = @import("std");
const Radio = @import("../base/IEEE802154_Radio.zig");
const Sniffer = @import("Sniffer.zig");
const pcapng = @import("pcapng.zig");
const testing = std.testing;

const frame: Radio.RxFrame = .{
    .bytes = &.{ 0x01, 0x02, 0x03 },
    .fcs = .{ 0xab, 0xcd },
    .fcs_ok = false,
    .channel = 25,
    .rssi = -42,
    .lqi = 174,
    .timestamp_us = 1,
};

fn expect_hex(hex: []const u8, actual: []const u8) !void {
    var expected: [512]u8 = undefined;
    var len: usize = 0;
    var words = std.mem.tokenizeAny(u8, hex, " \n");
    while (words.next()) |word| {
        len += (try std.fmt.hexToBytes(expected[len..], word)).len;
    }
    try testing.expectEqualSlices(u8, expected[0..len], actual);
}

test "pcapng section and interface golden bytes" {
    try expect_hex(
        \\0a0d0d0a 2c000000 4d3c2b1a 01000000 ffffffffffffffff
        \\01000500 69643d6142000000 00000000 2c000000
    , pcapng.section("id=aB").bytes());
    try expect_hex(
        \\01000000 20000000 1b010000 bb000000
        \\09000100 06000000 00000000 20000000
    , pcapng.interface().bytes());
}

test "pcapng timed bad FCS packet with all options and untimed good FCS packet" {
    try expect_hex(
        \\06000000 84000000 00000000 44332211 88776655 41000000 41000000
        \\00003c00 00000100 01000000 01000400 000028c2 03000300 19000000
        \\05000800 e803000000000000 06000800 e8f1020000000000 0a000100 ae000000
        \\010203abcd000000 02000400 01000001 04000800 0504030201000000
        \\01000100 78000000 00000000 84000000
    , pcapng.packet(frame, 0x1122334455667788, 0x0102030405, "x").bytes());
    var untimed = frame;
    untimed.fcs_ok = true;
    untimed.timestamp_us = null;
    try expect_hex(
        \\06000000 6c000000 00000000 00000000 09000000 29000000 29000000
        \\00002400 00000100 01000000 01000400 000028c2 03000300 19000000
        \\0a000100 ae000000 010203abcd000000 02000400 01000000
        \\01001000 74696d657374616d703d706f6c6c6564 00000000 6c000000
    , pcapng.packet(untimed, 9, 0, "timestamp=polled").bytes());
}

test "pcapng statistics golden bytes" {
    try expect_hex(
        \\05000000 40000000 00000000 01000000 02000000
        \\01000500 7374617473000000
        \\04000800 0700000000000000 05000800 0300000000000000
        \\00000000 40000000
    , pcapng.statistics(0x100000002, 7, 3, "stats").bytes());
}

const FakeRadio = struct {
    state: Radio.State = .disabled,
    now: u64 = 100,
    events: [32]Radio.Event = undefined,
    queued: usize = 0,
    next: usize = 0,
    busy: bool = false,
    bad_fcs_cap: bool = true,
    promiscuous: bool = false,
    bad_fcs: bool = false,
    continuous_sets: usize = 0,
    enables: usize = 0,
    sleeps: usize = 0,
    receive_attempts: usize = 0,
    channel: u8 = 0,
    enable_error: ?Radio.Error = null,
    enable_fault: bool = false,
    receive_error: ?Radio.Error = null,
    receive_fault: bool = false,
    sleep_error: ?Radio.Error = null,
    abort_on_sleep: bool = false,

    fn interface(self: *FakeRadio) Radio {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn fake(ptr: *anyopaque) *FakeRadio {
        return @ptrCast(@alignCast(ptr));
    }

    fn push(self: *FakeRadio, event: Radio.Event) void {
        self.events[self.queued] = event;
        self.queued += 1;
    }

    fn get_state(ptr: *anyopaque) Radio.State {
        return fake(ptr).state;
    }

    fn clock(ptr: *anyopaque) u64 {
        return fake(ptr).now;
    }

    fn capability(ptr: *anyopaque) Radio.Capabilities {
        return .{ .rx_on_when_idle = true, .bad_fcs_delivery = fake(ptr).bad_fcs_cap };
    }

    fn enable(ptr: *anyopaque) Radio.Error!void {
        const self = fake(ptr);
        self.enables += 1;
        if (self.enable_error) |err| {
            if (self.enable_fault) self.push(.{ .fault = .{ .reason = .radio_timeout } });
            return err;
        }
        self.state = .sleep;
    }

    fn sleep(ptr: *anyopaque) Radio.Error!void {
        const self = fake(ptr);
        self.sleeps += 1;
        if (self.sleep_error) |err| return err;
        if (self.abort_on_sleep) self.push(.{ .rx_error = .aborted });
        self.state = .sleep;
    }

    fn disable(ptr: *anyopaque) Radio.Error!void {
        fake(ptr).state = .disabled;
    }

    fn receive(ptr: *anyopaque, ch: u8) Radio.Error!void {
        const self = fake(ptr);
        if (!self.promiscuous or self.continuous_sets != 1 or self.state == .disabled)
            @panic("receive before passive radio setup");
        self.receive_attempts += 1;
        if (self.busy) return error.Busy;
        if (self.receive_error) |err| {
            if (self.receive_fault) {
                self.state = .disabled;
                self.push(.{ .fault = .{ .reason = .radio_timeout } });
            }
            return err;
        }
        self.state = .receive;
        self.channel = ch;
    }

    fn continuous(ptr: *anyopaque, on: bool) Radio.Error!void {
        const self = fake(ptr);
        if (!on or self.state != .disabled) @panic("continuous RX must be set while disabled");
        self.continuous_sets += 1;
    }

    fn set_promiscuous(ptr: *anyopaque, on: bool) void {
        const self = fake(ptr);
        if (self.state == .receive) @panic("settings changed during receive");
        self.promiscuous = on;
    }

    fn get_promiscuous(ptr: *anyopaque) bool {
        return fake(ptr).promiscuous;
    }

    fn set_bad_fcs(ptr: *anyopaque, on: bool) Radio.Error!void {
        const self = fake(ptr);
        if (!self.bad_fcs_cap) return error.Unsupported;
        self.bad_fcs = on;
    }

    fn poll(ptr: *anyopaque, mode: Radio.PollMode) ?Radio.Event {
        if (mode != .drain) @panic("sniffer must drain faults");
        const self = fake(ptr);
        if (self.next == self.queued) {
            self.next = 0;
            self.queued = 0;
            return null;
        }
        const event = self.events[self.next];
        self.next += 1;
        if (event == .fault) self.state = .disabled;
        return event;
    }

    fn unused(_: *anyopaque) i8 {
        @panic("unexpected radio call");
    }

    const vtable: Radio.VTable = .{
        .capabilities = capability,
        .now_us = clock,
        .state = get_state,
        .receive_sensitivity = unused,
        .enable = enable,
        .disable = disable,
        .sleep = sleep,
        .receive = receive,
        .transmit = struct {
            fn call(_: *anyopaque, _: *const Radio.TxRequest) Radio.Error!void {
                @panic("sniffer transmitted");
            }
        }.call,
        .rssi = unused_rssi,
        .poll = poll,
        .fault_pending = struct {
            fn call(_: *anyopaque) Radio.FaultPending {
                @panic("unexpected radio call");
            }
        }.call,
        .set_notify = struct {
            fn call(_: *anyopaque, _: ?Radio.Notify) void {
                @panic("sniffer registered a notification");
            }
        }.call,
        .set_pan_id = unused_short,
        .set_short_address = unused_short,
        .set_extended_address = struct {
            fn call(_: *anyopaque, _: [8]u8) void {
                @panic("unexpected radio call");
            }
        }.call,
        .set_pan_coordinator = struct {
            fn call(_: *anyopaque, _: bool) void {
                @panic("unexpected radio call");
            }
        }.call,
        .set_promiscuous = set_promiscuous,
        .get_promiscuous = get_promiscuous,
        .set_deliver_bad_fcs = set_bad_fcs,
        .set_rx_on_when_idle = continuous,
        .set_tx_power = unused_power,
        .get_tx_power = unused,
        .set_cca_threshold = unused_power,
        .get_cca_threshold = unused_rssi,
    };

    fn unused_short(_: *anyopaque, _: u16) void {
        @panic("unexpected radio call");
    }

    fn unused_power(_: *anyopaque, _: i8) Radio.Error!void {
        @panic("unexpected radio call");
    }

    fn unused_rssi(_: *anyopaque) Radio.Error!i8 {
        @panic("unexpected radio call");
    }
};

const Output = struct {
    buf: [2048]u8 = undefined,
    len: usize = 0,

    fn take(sniffer: *Sniffer) Output {
        var capture: Output = .{};
        while (sniffer.output().len != 0) {
            const chunk = sniffer.output();
            @memcpy(capture.buf[capture.len..][0..chunk.len], chunk);
            capture.len += chunk.len;
            sniffer.consume(chunk.len);
        }
        return capture;
    }

    fn bytes(self: *const Output) []const u8 {
        return self.buf[0..self.len];
    }

    fn contains(self: *const Output, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.bytes(), needle) != null;
    }

    fn read_blocks(self: *const Output, expected: []const u32) !void {
        var bytes_left = self.bytes();
        for (expected) |kind| {
            try testing.expect(bytes_left.len >= 12);
            try testing.expectEqual(kind, std.mem.readInt(u32, bytes_left[0..4], .little));
            const len = std.mem.readInt(u32, bytes_left[4..8], .little);
            try testing.expect(len >= 12 and len <= bytes_left.len and len % 4 == 0);
            try testing.expectEqual(len, std.mem.readInt(u32, bytes_left[len - 4 ..][0..4], .little));
            bytes_left = bytes_left[len..];
        }
        try testing.expectEqual(0, bytes_left.len);
    }
};

fn reach(sniffer: *Sniffer, fake: *FakeRadio, phase: Sniffer.Phase) !void {
    if (phase != .idle) {
        fake.busy = phase == .tuning;
        try testing.expect(sniffer.command("start channels=15 fcs=all id=aB time=500", 0));
        const begin = Output.take(sniffer);
        try begin.read_blocks(if (phase == .tuning) &.{ 0x0a0d0d0a, 1 } else &.{ 0x0a0d0d0a, 1, 5 });
        try testing.expect(begin.contains("id=aB"));
        try testing.expectEqual(phase != .tuning, begin.contains("ok start"));
        if (phase == .recovering) {
            fake.now += 1;
            fake.push(.{ .fault = .{ .reason = .radio_timeout } });
            sniffer.step(1);
        }
    }
    try testing.expectEqual(phase, sniffer.phase);
}

test "entry point by phase matrix" {
    const cases = [_]struct {
        line: []const u8,
        idle: []const u8,
        active: []const u8,
    }{
        .{ .line = "start channels=22 id=F0", .idle = "ok start", .active = "ok start" },
        .{ .line = "tune channels=18,20-22 dwell=10", .idle = "error tune idle", .active = "ok tune" },
        .{ .line = "stop", .idle = "ok stop", .active = "ok stop" },
        .{ .line = "status", .idle = "ok status", .active = "ok status" },
        .{ .line = "start channels=26-11", .idle = "error start invalid", .active = "error start invalid" },
        .{ .line = "nope", .idle = "error unknown command", .active = "error unknown command" },
    };
    for (std.enums.values(Sniffer.Phase)) |phase| {
        for (cases, 0..) |case, index| {
            var fake: FakeRadio = .{};
            var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
            var sniffer = try Sniffer.init(fake.interface(), &ring);
            try reach(&sniffer, &fake, phase);
            const enabled = fake.enables;
            const sleeps = fake.sleeps;
            // The start that led to tuning is still unanswered, so only start and stop get in.
            const refused = phase == .tuning and index != 0 and index != 2;
            if (refused) try testing.expect(!sniffer.command(case.line, 4));
            fake.busy = false;
            if (refused) {
                sniffer.step(5);
                try testing.expect(Output.take(&sniffer).contains("ok start channel=15"));
            }
            try testing.expect(sniffer.command(case.line, 5));
            if (index == 1 and phase != .idle) {
                try testing.expectEqual(0, sniffer.output().len);
                sniffer.step(100_001);
            }
            const answer = Output.take(&sniffer);
            try testing.expect(answer.contains(if (phase == .idle) case.idle else case.active));
            switch (index) {
                0 => {
                    try answer.read_blocks(&.{ 0x0a0d0d0a, 1, 5 });
                    try testing.expect(answer.contains("id=F0"));
                    try testing.expectEqual(22, fake.channel);
                    try testing.expect(!fake.bad_fcs);
                    try testing.expectEqual(.capturing, sniffer.phase);
                    try testing.expectEqual(enabled + @intFromBool(phase == .idle or phase == .recovering), fake.enables);
                    try testing.expectEqual(sleeps + @intFromBool(phase == .tuning or phase == .capturing), fake.sleeps);
                    try testing.expectEqual(1, fake.continuous_sets);
                },
                1 => {
                    try testing.expectEqual(if (phase == .idle) Sniffer.Phase.idle else .capturing, sniffer.phase);
                    if (phase != .idle) {
                        try testing.expectEqual(18, fake.channel);
                        try testing.expect(answer.contains("ok tune channel=18"));
                    }
                },
                2 => {
                    try testing.expectEqual(.idle, sniffer.phase);
                    try testing.expectEqual(sleeps + @intFromBool(phase == .tuning or phase == .capturing), fake.sleeps);
                    sniffer.step(1_000_001);
                    try testing.expectEqual(enabled, fake.enables);
                },
                else => try testing.expectEqual(if (refused) .capturing else phase, sniffer.phase),
            }
            if (index != 0) {
                if (phase == .idle) {
                    try testing.expect(std.mem.endsWith(u8, answer.bytes(), "\r\n"));
                } else {
                    try answer.read_blocks(&.{5});
                }
            }
        }
    }
}

test "event by phase matrix" {
    const events = [_]Radio.Event{
        .{ .rx = frame },
        .{ .rx_error = .overrun },
        .{ .rx_error = .aborted },
        .{ .rx_error = .fcs },
        .{ .rx_error = .window_ended },
        .{ .fault = .{ .reason = .radio_timeout, .count = 2 } },
        .{ .tx_started = .{ .timestamp_us = 0, .attempt = 1 } },
        .{ .tx_done = .{ .status = .sent, .timestamp_us = 0 } },
        .{ .energy_scan_done = -20 },
        .{ .energy_scan_failed = error.Aborted },
        .{ .cca_done = true },
    };
    for (std.enums.values(Sniffer.Phase)) |phase| {
        for (events) |event| {
            var fake: FakeRadio = .{};
            var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
            var sniffer = try Sniffer.init(fake.interface(), &ring);
            try reach(&sniffer, &fake, phase);
            const faults = sniffer.totals.faults;
            fake.push(event);
            sniffer.step(10);
            try testing.expectEqual(0, fake.queued);
            const active = phase != .idle;
            const result = Output.take(&sniffer);
            try result.read_blocks(if (active and event == .rx) &.{6} else &.{});
            const known_fcs_drop = event == .rx_error and event.rx_error == .fcs;
            try testing.expectEqual(@intFromBool(active and (event == .rx or known_fcs_drop)), sniffer.totals.received);
            try testing.expectEqual(@intFromBool(active and event == .rx_error and event.rx_error == .overrun), sniffer.totals.overruns);
            try testing.expectEqual(@intFromBool(active and event == .rx_error and event.rx_error == .aborted), sniffer.totals.aborted);
            try testing.expectEqual(@intFromBool(active and known_fcs_drop), sniffer.totals.dropped);
            try testing.expectEqual(faults + if (event == .fault) @as(u64, 2) else 0, sniffer.totals.faults);
            try testing.expectEqual(if (event == .fault and active) .recovering else phase, sniffer.phase);
            if (phase == .recovering and event == .fault) try testing.expectEqual(2, sniffer.retries);
        }
    }
}

test "tune is answered when the radio accepts the channel or recovery fails" {
    for ([_]bool{ false, true }) |fails| {
        var fake: FakeRadio = .{};
        var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
        var sniffer = try Sniffer.init(fake.interface(), &ring);
        try reach(&sniffer, &fake, .capturing);
        fake.busy = true;
        try testing.expect(sniffer.command("tune channels=20", 1));
        // Frames and statistics of the old channel go on.
        fake.push(.{ .rx = frame });
        sniffer.step(1_000_000);
        const waiting = Output.take(&sniffer);
        try waiting.read_blocks(&.{ 6, 5 });
        try testing.expect(waiting.contains("stats channel=15"));
        try testing.expect(!sniffer.command("status", 1_000_001));

        fake.busy = false;
        if (fails) {
            fake.receive_error = error.Timeout;
            for (0..5) |retry| sniffer.step(1_000_002 + retry * 100_000);
            const ending = Output.take(&sniffer);
            try ending.read_blocks(&.{5});
            try testing.expect(ending.contains("error capture fault channel=15"));
            try testing.expect(sniffer.command("status", 2_000_000));
        } else {
            // The old channel's frames fill the ring, so the reply waits for room.
            for (0..16) |_| fake.push(.{ .rx = frame });
            sniffer.step(1_000_002);
            try testing.expectEqual(20, fake.channel);
            try testing.expect(!Output.take(&sniffer).contains("ok tune"));
            sniffer.step(1_000_003);
            const tuned = Output.take(&sniffer);
            try tuned.read_blocks(&.{5});
            try testing.expect(tuned.contains("ok tune channel=20"));
        }
    }
}

test "stop and start replace an unanswered tune" {
    for ([_][]const u8{ "stop", "start channels=21" }) |line| {
        var fake: FakeRadio = .{};
        var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
        var sniffer = try Sniffer.init(fake.interface(), &ring);
        try reach(&sniffer, &fake, .capturing);
        fake.busy = true;
        try testing.expect(sniffer.command("tune channels=20", 1));
        fake.busy = false;
        try testing.expect(sniffer.command(line, 2));
        sniffer.step(3);
        try testing.expect(sniffer.command("status", 4));
        const answers = Output.take(&sniffer);
        try testing.expect(answers.contains("ok status"));
        try testing.expect(!answers.contains("ok tune"));
    }
}

test "busy retries once per step and hopping measures dwell from acceptance" {
    var fake: FakeRadio = .{ .busy = true };
    var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
    var sniffer = try Sniffer.init(fake.interface(), &ring);
    try testing.expect(sniffer.command("start channels=15,11,11-13 dwell=10", 0));
    try testing.expectEqual(1, fake.receive_attempts);
    sniffer.step(100);
    try testing.expectEqual(2, fake.receive_attempts);
    fake.busy = false;
    sniffer.step(200);
    try testing.expectEqual(15, fake.channel);
    sniffer.step(10_199);
    try testing.expectEqual(3, fake.receive_attempts);
    for ([_]u8{ 11, 12, 13, 15 }) |channel| {
        sniffer.step(sniffer.hop_at);
        try testing.expectEqual(channel, fake.channel);
    }
}

test "old frames and aborted receptions precede the stop reply and restart discards old bytes" {
    var fake: FakeRadio = .{};
    var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
    var sniffer = try Sniffer.init(fake.interface(), &ring);
    try reach(&sniffer, &fake, .capturing);
    fake.push(.{ .rx = frame });
    fake.abort_on_sleep = true;
    try testing.expect(sniffer.command("stop", 5));
    const ending = Output.take(&sniffer);
    try ending.read_blocks(&.{ 6, 5 });
    try testing.expect(ending.contains("ok stop channel=15 received=1 dropped=0 overruns=0 aborted=1 faults=0"));
    try testing.expect(sniffer.command("status", 6));
    fake.push(.{ .rx = frame });
    try testing.expect(sniffer.command("start channels=12 id=12", 7));
    const restarted = Output.take(&sniffer);
    try restarted.read_blocks(&.{ 0x0a0d0d0a, 1, 5 });
    try testing.expect(restarted.contains("ok start channel=12 received=0 dropped=0 overruns=0 aborted=0 faults=0"));
}

test "radio fault report is deferred past saved frames and uses per-frame clock and channel" {
    var fake: FakeRadio = .{};
    var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
    var sniffer = try Sniffer.init(fake.interface(), &ring);
    try reach(&sniffer, &fake, .capturing);
    fake.push(.{ .fault = .{ .reason = .radio_timeout, .count = 2 } });
    fake.push(.{ .rx_error = .overrun });
    fake.push(.{ .rx_error = .aborted });
    fake.push(.{ .rx = frame });
    sniffer.step(50);
    const older = Output.take(&sniffer);
    const expected = pcapng.packet(frame, 401, 0, "overruns=1 aborted=1 faults=0");
    try testing.expectEqualSlices(u8, expected.bytes(), older.bytes());
    sniffer.step(100_049);
    try testing.expectEqual(1, fake.enables);
    fake.now = 200;
    sniffer.step(100_050);
    try testing.expectEqual(.capturing, sniffer.phase);
    var untimed = frame;
    untimed.timestamp_us = null;
    const next = pcapng.packet(untimed, 100_500, 0, "overruns=0 aborted=0 faults=2 timestamp=polled");
    fake.push(.{ .rx = untimed });
    sniffer.step(100_051);
    const recovered = Output.take(&sniffer);
    try testing.expectEqualSlices(u8, next.bytes(), recovered.bytes());
    // The radio clock stood still during recovery. The wall clock did not.
    var timed = frame;
    timed.timestamp_us = 201;
    fake.push(.{ .rx = timed });
    sniffer.step(100_052);
    const later = Output.take(&sniffer);
    const last = pcapng.packet(timed, 100_501, 0, "");
    try testing.expectEqualSlices(u8, last.bytes(), later.bytes());
}

test "failed enable attempts exhaust recovery with or without a reported fault" {
    for ([_]bool{ false, true }) |reports_fault| {
        var fake: FakeRadio = .{ .enable_fault = reports_fault };
        var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
        var sniffer = try Sniffer.init(fake.interface(), &ring);
        try reach(&sniffer, &fake, .recovering);
        fake.enable_error = error.HardwareFault;
        for (1..4) |retry| {
            sniffer.step(retry * 100_000);
            try testing.expectEqual(retry, fake.enables);
            sniffer.step(retry * 100_000 + 1);
            try testing.expectEqual(retry + 1, fake.enables);
        }
        const ending = Output.take(&sniffer);
        try ending.read_blocks(&.{5});
        try testing.expect(ending.contains("error capture fault"));
        try testing.expectEqual(.idle, sniffer.phase);
        sniffer.step(2_000_000);
        try testing.expectEqual(4, fake.enables);
    }
}

test "ring pressure preserves whole blocks, replies and the next delivered drop count" {
    var fake: FakeRadio = .{};
    var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
    var sniffer = try Sniffer.init(fake.interface(), &ring);
    try reach(&sniffer, &fake, .capturing);
    const packet = pcapng.packet(frame, 401, 0, "");
    const capacity = ring.len / packet.len;
    for (0..capacity + 2) |_| fake.push(.{ .rx = frame });
    sniffer.step(1);
    try testing.expectEqual(2, sniffer.totals.dropped);

    try testing.expect(sniffer.command("status", 2));
    fake.push(.{ .rx_error = .overrun });
    fake.push(.{ .rx = frame });
    sniffer.step(3);
    try testing.expectEqual(3, sniffer.totals.dropped);
    const full = Output.take(&sniffer);
    for (0..capacity) |i|
        try testing.expectEqualSlices(u8, packet.bytes(), full.bytes()[i * packet.len ..][0..packet.len]);
    try testing.expectEqual(capacity * packet.len, full.len);

    fake.push(.{ .rx = frame });
    sniffer.step(4);
    const released = Output.take(&sniffer);
    try released.read_blocks(&.{ 5, 6 });
    try testing.expect(released.contains("ok status channel=15"));
    try testing.expect(released.contains("overruns=1 aborted=0 faults=0"));
    const first_len = std.mem.readInt(u32, released.buf[4..8], .little);
    const with_loss = pcapng.packet(frame, 401, 3, "overruns=1 aborted=0 faults=0");
    try testing.expectEqualSlices(u8, with_loss.bytes(), released.bytes()[first_len..]);
    try testing.expectEqual(0, sniffer.losses.dropped);
}

test "periodic stats, final stats under pressure and rejected starts" {
    var fake: FakeRadio = .{};
    var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
    var sniffer = try Sniffer.init(fake.interface(), &ring);
    try reach(&sniffer, &fake, .capturing);
    sniffer.step(999_999);
    try testing.expectEqual(0, sniffer.output().len);
    sniffer.step(1_000_000);
    const periodic = Output.take(&sniffer);
    try periodic.read_blocks(&.{5});
    try testing.expect(periodic.contains("stats channel=15"));

    for (0..16) |_| fake.push(.{ .rx = frame });
    sniffer.step(1_000_001);
    try testing.expect(sniffer.command("stop", 1_000_002));
    try testing.expectEqual(.idle, sniffer.phase);
    try testing.expect(sniffer.pending_reply != null);
    _ = Output.take(&sniffer);
    sniffer.step(1_000_003);
    const ending = Output.take(&sniffer);
    try ending.read_blocks(&.{5});
    try testing.expect(ending.contains("ok stop"));
    try testing.expect(ending.contains("received=16 dropped=7"));

    fake.bad_fcs_cap = false;
    try testing.expect(sniffer.command("start channels=15 fcs=all", 1_000_004));
    const unsupported = Output.take(&sniffer);
    try testing.expect(unsupported.contains("error start unsupported"));
    try testing.expectEqual(.idle, sniffer.phase);
    try testing.expect(sniffer.command("start channels=15", 1_000_005));
    try testing.expectEqual(.capturing, sniffer.phase);
    fake.receive_error = error.Timeout;
    try testing.expect(sniffer.command("start channels=12", 1_000_006));
    const failed = Output.take(&sniffer);
    try testing.expect(failed.contains("error start radio"));
    try testing.expect(std.mem.startsWith(u8, failed.bytes(), "error"));
    try testing.expectEqual(.idle, sniffer.phase);
}

test "a full ring cannot starve periodic stats" {
    var fake: FakeRadio = .{};
    var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
    var sniffer = try Sniffer.init(fake.interface(), &ring);
    try reach(&sniffer, &fake, .capturing);
    for (0..16) |_| fake.push(.{ .rx = frame });
    sniffer.step(1_000_000);
    try testing.expect(!Output.take(&sniffer).contains("stats"));
    for (0..16) |_| fake.push(.{ .rx = frame });
    sniffer.step(1_000_001);
    try testing.expect(Output.take(&sniffer).contains("stats channel=15"));
}

test "command rejects malformed options and range endpoints" {
    const Command = @import("command.zig");
    for ([_][]const u8{
        "start",                     "start channels=10",           "start channels=27",                           "start channels=11,,12",
        "start channels=11-12-13",   "start channels=11-",          "start channels=-11",                          "start channels=15 channels=16",
        "start channels=15 dwell=9", "start channels=15 dwell=+10", "start channels=15 time=18446744073709551616", "start channels=15 id=xyz",
        "start channels=15 fcs=bad", "start channels=15 unknown=1", "tune channels=15 id=12",                      "status extra",
        "stop extra",
    }) |line| try testing.expect(Command.parse(line) == .invalid);
    const start = Command.parse("start channels=11-26 dwell=4294967295 id=aB time=18446744073709551615 fcs=all").start;
    try testing.expectEqual(16, start.channels.len);
    try testing.expectEqual(4_294_967_295_000, start.channels.dwell_us);
    try testing.expectEqual(std.math.maxInt(u64), start.time_us.?);
}

test "restart supersedes an unread reply even when the output ring is full" {
    var fake: FakeRadio = .{};
    var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
    var sniffer = try Sniffer.init(fake.interface(), &ring);
    try reach(&sniffer, &fake, .capturing);
    for (0..16) |_| fake.push(.{ .rx = frame });
    sniffer.step(1);
    // The host accepted a fragment before it stopped reading.
    sniffer.consume(3);
    try testing.expect(sniffer.command("status", 2));
    try testing.expect(sniffer.pending_reply != null);
    try testing.expect(sniffer.command("start channels=21 id=abcd", 3));
    const fresh = Output.take(&sniffer);
    try fresh.read_blocks(&.{ 0x0a0d0d0a, 1, 5 });
    try testing.expect(fresh.contains("id=abcd"));
    try testing.expect(fresh.contains("ok start channel=21 received=0 dropped=0"));
}

test "untimed frames use application time while the radio is disabled" {
    var fake: FakeRadio = .{};
    var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
    var sniffer = try Sniffer.init(fake.interface(), &ring);
    try reach(&sniffer, &fake, .recovering);
    var untimed = frame;
    untimed.timestamp_us = null;
    fake.push(.{ .rx = untimed });
    sniffer.step(20);
    const saved = Output.take(&sniffer);
    const expected = pcapng.packet(untimed, 520, 0, "timestamp=polled");
    try testing.expectEqualSlices(u8, expected.bytes(), saved.bytes());
}

test "stop supersedes a pending reply and retires capture or recovery immediately" {
    for ([_]Sniffer.Phase{ .capturing, .recovering }) |phase| {
        var fake: FakeRadio = .{};
        var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
        var sniffer = try Sniffer.init(fake.interface(), &ring);
        try reach(&sniffer, &fake, phase);
        for (0..16) |_| fake.push(.{ .rx = frame });
        sniffer.step(2);
        try testing.expect(sniffer.command("status", 3));
        try testing.expect(sniffer.pending_reply != null);
        try testing.expect(!sniffer.command("tune channels=11", 4));
        try testing.expect(sniffer.command("stop", 5));
        try testing.expectEqual(.idle, sniffer.phase);
        try testing.expectEqual(if (phase == .capturing) Radio.State.sleep else .disabled, fake.state);
        try testing.expect(sniffer.pending_reply != null);
        const old = Output.take(&sniffer);
        try testing.expect(!old.contains("ok status"));
        sniffer.step(2_000_000);
        try testing.expectEqual(1, fake.enables);
        try testing.expectEqual(1, fake.receive_attempts);
        const ending = Output.take(&sniffer);
        try ending.read_blocks(&.{5});
        try testing.expect(ending.contains("ok stop channel=15 received=16 dropped=7"));
    }
}

test "stop seals admission when sleep cannot stop RX" {
    var fake: FakeRadio = .{};
    var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
    var sniffer = try Sniffer.init(fake.interface(), &ring);
    try reach(&sniffer, &fake, .capturing);
    fake.sleep_error = error.Busy;
    fake.push(.{ .rx = frame });
    try testing.expect(sniffer.command("stop", 5));
    try testing.expectEqual(.disabled, fake.state);
    try testing.expectEqual(.idle, sniffer.phase);
    const ending = Output.take(&sniffer);
    try ending.read_blocks(&.{ 6, 5 });
    try testing.expect(ending.contains("ok stop channel=15 received=1"));
}

test "failed RX resumptions exhaust recovery with or without a driver fault" {
    for ([_]bool{ false, true }) |reports_fault| {
        var fake: FakeRadio = .{ .receive_fault = reports_fault };
        var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
        var sniffer = try Sniffer.init(fake.interface(), &ring);
        try reach(&sniffer, &fake, .recovering);
        fake.receive_error = error.Timeout;
        for (1..4) |retry| {
            sniffer.step(retry * 100_000 + 1);
            try testing.expectEqual(retry + 1, fake.enables);
            try testing.expectEqual(retry + 1, fake.receive_attempts);
        }
        try testing.expectEqual(.idle, sniffer.phase);
        const ending = Output.take(&sniffer);
        try ending.read_blocks(&.{5});
        try testing.expect(ending.contains("error capture fault channel=15 received=0 dropped=0 overruns=0 aborted=0 faults=4"));
        sniffer.step(2_000_000);
        try testing.expectEqual(4, fake.enables);
    }
}

test "only successful RX clears the recovery budget" {
    var fake: FakeRadio = .{};
    var ring: [Sniffer.minimum_output_capacity]u8 = undefined;
    var sniffer = try Sniffer.init(fake.interface(), &ring);
    try reach(&sniffer, &fake, .recovering);
    fake.enable_error = error.HardwareFault;
    sniffer.step(100_001);
    try testing.expectEqual(@as(?u32, 1), sniffer.retries);

    fake.enable_error = null;
    fake.busy = true;
    sniffer.step(200_001);
    try testing.expectEqual(.tuning, sniffer.phase);
    try testing.expectEqual(@as(?u32, 1), sniffer.retries);
    fake.push(.{ .fault = .{ .reason = .radio_timeout } });
    sniffer.step(200_002);
    try testing.expectEqual(.recovering, sniffer.phase);
    try testing.expectEqual(@as(?u32, 2), sniffer.retries);

    fake.busy = false;
    sniffer.step(300_002);
    try testing.expectEqual(.capturing, sniffer.phase);
    try testing.expectEqual(null, sniffer.retries);
    fake.push(.{ .fault = .{ .reason = .radio_timeout } });
    sniffer.step(300_003);
    try testing.expectEqual(@as(?u32, 0), sniffer.retries);
}
