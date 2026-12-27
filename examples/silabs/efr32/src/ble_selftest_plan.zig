const std = @import("std");

// SYSTEM_GetUnique returns the factory EUI-64 (platform.zig).
// The Bluetooth address keeps the OUI and the low three device bytes.
pub fn address(high: u32, low: u32) [7]u8 {
    var result: [7]u8 = undefined;
    result[0] = 0;
    std.mem.writeInt(u24, result[1..4], @truncate(high >> 8), .big);
    std.mem.writeInt(u24, result[4..7], @truncate(low), .big);
    return result;
}

// Core Vol 4 Part E §§7.4.2, 7.7.14. Check the complete event, status,
// command credits and opcode before inspecting the bitmap.
pub fn complete(data: []const u8, opcode: u16, len: usize) bool {
    return data.len == 6 + len and data[0] == 0x0e and data[1] == len + 4 and
        data[2] != 0 and std.mem.readInt(u16, data[3..5], .little) == opcode and data[5] == 0;
}

pub fn supported(data: []const u8) bool {
    if (!complete(data, 0x1002, 64)) return false;
    const bits = data[6..];
    // Core Vol 4 Part E §6.27. Reset, LE Set Event Mask and LE Read Buffer Size.
    return bits[5] & 0x80 != 0 and bits[25] & 3 == 3;
}

test "public address is in host order" {
    try std.testing.expectEqual([7]u8{ 0, 1, 2, 3, 4, 5, 6 }, address(0x010203ff, 0xfe040506));
}

test "only successful, credited command completes with the required commands" {
    var event = [_]u8{ 14, 68, 1, 2, 16, 0 } ++ @as([64]u8, @splat(0));
    try std.testing.expect(!supported(&event));
    event[11] = 128;
    event[31] = 3;
    try std.testing.expect(supported(&event));
    for (0..event.len) |n| try std.testing.expect(!supported(event[0..n]));
    for ([_]usize{ 0, 1, 2, 3, 4, 5, 31 }) |i| {
        event[i] ^= 1;
        try std.testing.expect(!supported(&event));
        event[i] ^= 1;
    }
}

pub const attempts = 3;
pub fn retry(status: ?u8, reason: ?u8, attempt: usize, remaining_ms: u64, losses: *u32) bool {
    if ((status != null and status != 0 and status != 0x3e) or
        (reason != null and reason != 0x3e) or (status != 0x3e and reason != 0x3e)) return false;
    losses.* += 1;
    return attempt < attempts and remaining_ms != 0;
}

test "count only establishment losses, including the last attempt" {
    var losses: u32 = 0;
    try std.testing.expect(retry(0x3e, null, 1, 10, &losses));
    try std.testing.expect(retry(0, 0x3e, 2, 10, &losses));
    try std.testing.expect(!retry(0, 0x3e, 3, 10, &losses));
    try std.testing.expect(!retry(0x3e, null, 1, 0, &losses));
    try std.testing.expect(!retry(0, 8, 1, 10, &losses));
    try std.testing.expect(!retry(null, null, 1, 10, &losses));
    try std.testing.expectEqual(4, losses);
}

pub const mg_name = "MZ-MG24";
pub const h2_name = "MZ-MG24-H2";
pub const swap = "scan MG24";

pub fn report_matches(data: []const u8, local: [7]u8) bool {
    if (data.len != mg_name.len + 6 or !std.mem.eql(u8, data[6..], mg_name)) return false;
    for (data[0..6], 0..) |byte, i| if (byte != local[6 - i]) return false;
    return local[0] == 0;
}

pub const Verdict = enum { PASS, FAIL, SKIP, NO_PEER };
pub fn judge(err: ?anyerror, expired: bool, fault: bool) Verdict {
    if (expired or fault) return .FAIL;
    if (err) |failure| return if (failure == error.MissingPeer) .NO_PEER else .FAIL;
    return .PASS;
}

test "report identifies the complete local name and the public address in air order" {
    const local = [_]u8{ 0, 1, 2, 3, 4, 5, 6 };
    var data = [_]u8{ 6, 5, 4, 3, 2, 1 } ++ mg_name.*;
    try std.testing.expect(report_matches(&data, local));
    for (0..data.len) |i| {
        try std.testing.expect(!report_matches(data[0..i], local));
        data[i] ^= 1;
        try std.testing.expect(!report_matches(&data, local));
        data[i] ^= 1;
    }
}

test "only a clean absent scan excuses the peer" {
    try std.testing.expectEqual(Verdict.PASS, judge(null, false, false));
    try std.testing.expectEqual(Verdict.NO_PEER, judge(error.MissingPeer, false, false));
    try std.testing.expectEqual(Verdict.FAIL, judge(error.MissingPeer, true, false));
    try std.testing.expectEqual(Verdict.FAIL, judge(error.MissingPeer, false, true));
    try std.testing.expectEqual(Verdict.FAIL, judge(error.Timeout, false, false));
}

pub const notifications = 3;
pub const acknowledged = "received 3";
pub const Sequence = struct {
    received: u32 = 0,
    wrong: bool = false,
    pub fn push(self: *Sequence, data: []const u8) void {
        self.received +%= 1;
        if (data.len != 4 or self.received > notifications or std.mem.readInt(u32, data[0..4], .little) != self.received) self.wrong = true;
    }
};

test "counted notifications reject gaps, duplicates, short and surplus values" {
    var seq: Sequence = .{};
    for (1..notifications + 1) |i| seq.push(&.{ @intCast(i), 0, 0, 0 });
    try std.testing.expect(!seq.wrong);
    seq.push(&.{ 4, 0, 0, 0 });
    try std.testing.expect(seq.wrong);
    for ([_][]const u8{ &.{1}, &.{ 1, 0, 0, 0 }, &.{ 3, 0, 0, 0 }, &.{ 2, 0, 1, 0 } }) |bad| {
        seq = .{};
        seq.push(&.{ 1, 0, 0, 0 });
        seq.push(bad);
        try std.testing.expect(seq.wrong);
    }
}

// Test only. Both IO callbacks accept automatically and the central checks
// the two independently recorded numbers over the encrypted bearer.
pub fn proof(resuming: bool, pairings: u32, number: ?u32) ![5]u8 {
    if (resuming) {
        if (pairings != 0 or number != null) return error.Repaired;
        return .{ 'B', 0, 0, 0, 0 };
    }
    if (pairings != 1 or number == null or number.? >= 1000000) return error.Comparison;
    var bytes: [5]u8 = undefined;
    bytes[0] = 'N';
    std.mem.writeInt(u32, bytes[1..5], number.?, .little);
    return bytes;
}

test "a fresh numeric comparison and a restored bond have distinct proofs" {
    try std.testing.expectEqual([5]u8{ 'N', 0, 0, 0, 0 }, try proof(false, 1, 0));
    try std.testing.expectEqual([5]u8{ 'B', 0, 0, 0, 0 }, try proof(true, 0, null));
    try std.testing.expectError(error.Comparison, proof(false, 1, null));
    try std.testing.expectError(error.Comparison, proof(false, 1, 1000000));
    try std.testing.expectError(error.Repaired, proof(true, 1, null));
    try std.testing.expectError(error.Repaired, proof(true, 0, 123456));
}

pub const silence = "radio off";
pub const recovered = "radio back";
pub const pause_ms = 5000;
pub const reply_grace_ms = 300;

// Core Vol 1 Part F §2.8, Connection Timeout. The H2 leaves the link up
// briefly for the Write Response. The event must precede its return.
pub fn supervision(reason: ?u8, ms: u64, timeout_ms: u32) bool {
    return reason == 0x08 and timeout_ms != 0 and ms >= timeout_ms and ms < pause_ms;
}

test "supervision requires a timely Connection Timeout, never a clean termination" {
    try std.testing.expect(supervision(8, 2560, 2560));
    try std.testing.expect(!supervision(8, 2559, 2560));
    try std.testing.expect(!supervision(8, pause_ms, 2560));
    try std.testing.expect(!supervision(0x13, 2700, 2560));
    try std.testing.expect(!supervision(null, 2700, 2560));
}

// A zero wait before the cutoff still permits one nonblocking receive.
// At the cutoff even nonblocking drain loops must exit the host.
pub fn receive_limit(now: u64, until: u64, ms: u32) ?u32 {
    if (now >= until) return null;
    return @intCast(@min(until - now, ms));
}

test "part cutoff bounds blocking receives and stops nonblocking drains" {
    try std.testing.expectEqual(@as(?u32, 0), receive_limit(99, 100, 0));
    try std.testing.expectEqual(@as(?u32, 1), receive_limit(99, 100, 1000));
    try std.testing.expectEqual(@as(?u32, 10), receive_limit(5, 100, 10));
    try std.testing.expect(receive_limit(100, 100, 0) == null);
    try std.testing.expect(receive_limit(101, 100, 20) == null);
}

pub const Overall = enum {
    PASS,
    FAIL,
    INCOMPLETE,

    pub fn include(self: Overall, part: Verdict) Overall {
        if (self == .FAIL or part == .FAIL) return .FAIL;
        if (part == .NO_PEER or part == .SKIP) return .INCOMPLETE;
        return self;
    }

    pub fn finish(self: Overall, fault: bool, crypto_failures: u32) Overall {
        return if (fault or crypto_failures != 0) .FAIL else self;
    }
};

test "only a complete run with a clean final snapshot passes" {
    const pass = Overall.PASS.include(.PASS);
    try std.testing.expectEqual(Overall.PASS, pass.finish(false, 0));
    const absent = pass.include(.NO_PEER).include(.SKIP);
    try std.testing.expectEqual(Overall.INCOMPLETE, absent.finish(false, 0));
    try std.testing.expectEqual(Overall.INCOMPLETE, pass.include(.SKIP).include(.PASS));
    try std.testing.expectEqual(Overall.FAIL, pass.include(.FAIL).include(.SKIP).finish(false, 0));
    for ([_]Overall{ pass, absent }) |result| {
        try std.testing.expectEqual(Overall.FAIL, result.finish(true, 0));
        try std.testing.expectEqual(Overall.FAIL, result.finish(false, 1));
    }
}

pub const load = "load";
pub const stream_len = 64;
pub const Stream = struct {
    seen: u64 = 0,
    wrong: bool = false,

    pub fn observe(self: *Stream, data: []const u8) void {
        const n = if (data.len == 4) std.mem.readInt(u32, data[0..4], .little) else 0;
        if (n == 0 or n > stream_len) {
            self.wrong = true;
            return;
        }
        if (n != @popCount(self.seen) + 1) self.wrong = true;
        self.seen |= @as(u64, 1) << @intCast(n - 1);
    }
    pub fn advanced(self: Stream, missing_before: u8) bool {
        return missing_before < stream_len and self.losses() < missing_before;
    }
    pub fn losses(self: Stream) u8 {
        return stream_len - @popCount(self.seen);
    }
};

test "stream loss counts distinct numbers even across duplicates" {
    var stream: Stream = .{};
    for (1..65) |i| stream.observe(&.{ @intCast(i), 0, 0, 0 });
    try std.testing.expect(!stream.wrong and stream.losses() == 0);
    try std.testing.expect(!stream.advanced(stream_len));
    try std.testing.expect(!stream.advanced(0));
    try std.testing.expect(stream.advanced(1));
    stream = .{};
    for ([_]u8{ 1, 3, 3, 65 }) |i| stream.observe(&.{ i, 0, 0, 0 });
    try std.testing.expect(stream.wrong and stream.losses() == 62);
}

pub const Sweep = struct {
    survived: ?bool = null,
    failure: ?anyerror = null,
    probe: ?anyerror = null,
    cleanup: ?anyerror = null,

    pub fn passed(self: Sweep) bool {
        return self.survived == true and self.failure == null and self.probe == null and self.cleanup == null;
    }
};

test "readback survival is independent of probe failure and cleanup" {
    var result: Sweep = .{};
    try std.testing.expect(!result.passed());
    result.survived = true;
    try std.testing.expect(result.passed());
    result.probe = error.NoRadioInterrupt;
    try std.testing.expect(!result.passed() and result.survived == true);
    result.probe = null;
    result.cleanup = error.Timeout;
    try std.testing.expect(!result.passed() and result.survived == true);
}

pub const FlashCase = struct {
    // Core Vol 4 Part E §7.8.12 units.
    interval: u16,
    latency: u16,
    timeout: u16,

    pub fn pages(self: FlashCase) u32 {
        const effective = @as(u32, self.interval) * 1250 * (1 + self.latency);
        return (@as(u32, self.timeout) * 5000 -| effective) / 28000;
    }
};
// A link loses a packet now and then without a cause in the chip. Each timeout
// therefore spans several connection events, also after the longest erase.
pub const flash_cases = [_]FlashCase{
    .{ .interval = 12, .latency = 0, .timeout = 20 },
    .{ .interval = 320, .latency = 0, .timeout = 200 },
    .{ .interval = 32, .latency = 3, .timeout = 50 },
};

test "erase budget applies latency before taking whole pages" {
    for (flash_cases, [_]u32{ 3, 21, 3 }) |profile, pages| try std.testing.expectEqual(pages, profile.pages());
    const default: FlashCase = .{ .interval = 40, .latency = 0, .timeout = 256 };
    try std.testing.expectEqual(43, default.pages());
}

// Core Vol 4 Part E §§7.8.10–11, 7.8.16. Public address in HCI order.
pub fn accept_peer(peer_address: [6]u8) [10]u8 {
    return [_]u8{ 0x11, 0x20, 7, 0 } ++ peer_address;
}

pub fn scan_parameters(filtered: bool) [10]u8 {
    // Same interval/window as Host.scan. Passive for the nonconnectable reports.
    return .{ 0x0b, 0x20, 7, @intFromBool(!filtered), 0x60, 0, 0x30, 0, 0, @intFromBool(filtered) };
}

test "peer filter preserves HCI address order and restores active all-device scanning" {
    try std.testing.expectEqual([10]u8{ 17, 32, 7, 0, 1, 2, 3, 4, 5, 6 }, accept_peer(.{ 1, 2, 3, 4, 5, 6 }));
    try std.testing.expectEqual(1, scan_parameters(true)[9]);
    try std.testing.expectEqual(0, scan_parameters(false)[9]);
    try std.testing.expectEqual(1, scan_parameters(false)[3]);
}

pub const flood = "fill";
pub const priming = 8;
pub const stall_ms = 11000;
pub fn report(sent: u32) [31]u8 {
    var data: [31]u8 = @splat(0);
    data[0..6].* = .{ 30, 0xff, 'M', 'G', '2', '4' };
    std.mem.writeInt(u32, data[6..10], sent, .little);
    return data;
}

pub const Backlog = struct {
    received: u32 = 0,
    reports: u32 = 0,
    wrong: bool = false,

    pub fn push(self: *Backlog, data: []const u8) void {
        self.received += 1;
        if (data.len != 4 or std.mem.readInt(u32, data[0..4], .little) != self.received) self.wrong = true;
    }

    pub fn full(self: Backlog, held: u32, stalled: u16, reference: ?u32) bool {
        return !self.wrong and self.reports >= 10 and stalled >= stall_ms and
            held != 0 and self.received -| priming == held and (reference == null or reference.? == held);
    }
};

test "require full report queue, ordered backlog and peer backpressure" {
    var q: Backlog = .{ .reports = 9, .received = priming };
    q.push(&.{ 9, 0, 0, 0 });
    q.reports += 1;
    try std.testing.expect(q.full(1, stall_ms, null));
    q.received = priming;
    try std.testing.expect(!q.full(0, stall_ms, null));
    q.received = 28;
    try std.testing.expect(!q.full(20, 750, null));
    try std.testing.expect(!q.full(20, stall_ms, 19));
    try std.testing.expect(!q.full(19, stall_ms, null));
    try std.testing.expect(q.full(20, stall_ms, 20));
    q.reports -= 1;
    try std.testing.expect(!q.full(20, stall_ms, null));
    q.reports += 1;
    q.push(&.{ 30, 0, 0, 0 });
    try std.testing.expect(!q.full(21, stall_ms, null));
}

pub const plaintext = "MG24 canary";
pub const Direction = enum(u8) { tx = 'T', rx = 'R' };

pub fn contains_marker(data: []const u8) bool {
    return std.mem.find(u8, data, plaintext) != null;
}

pub fn target(dir: Direction, encrypt: bool, data: []const u8) bool {
    // ATT Write Command or Read Response, including the L2CAP header.
    return switch (dir) {
        .tx => encrypt and data.len == 7 + plaintext.len and data[4] == 0x52 and std.mem.eql(u8, data[7..], plaintext),
        .rx => !encrypt and data.len == 5 + plaintext.len,
    };
}

// Core Vol 1 Part F §2.61, Connection Terminated due to MIC Failure.
pub fn engine_report(dir: Direction, local: ?u8, report_data: []const u8) bool {
    if (report_data.len != 4 or report_data[0] != 'V' or report_data[1] != @backingInt(dir) or report_data[2] != 0) return false;
    return if (dir == .tx) report_data[3] == 0x3d else local == 0x3d;
}

test "the receiver must attribute the link end to MIC failure" {
    const tx = [_]u8{ 'V', 'T', 0, 0x3d };
    try std.testing.expect(engine_report(.tx, 8, &tx));
    try std.testing.expect(!engine_report(.rx, 0x3d, &tx));
    try std.testing.expect(!engine_report(.tx, 0x3d, &.{ 'V', 'T', 0, 8 }));
    try std.testing.expect(!engine_report(.rx, 8, &.{ 'V', 'R', 0, 0x3d }));
    try std.testing.expect(!engine_report(.rx, 0x3d, &.{ 'V', 'R', 1, 8 }));
    try std.testing.expect(engine_report(.rx, 0x3d, &.{ 'V', 'R', 0, 8 }));
}

pub fn unexpected(total: u32, injected: u32) u32 {
    return if (total >= injected) total - injected else 1;
}

test "engine probe matches only the selected packet and never excuses an extra failure" {
    const packet = [_]u8{ 14, 0, 4, 0, 0x52, 6, 0 } ++ plaintext.*;
    try std.testing.expect(contains_marker(packet[4..]));
    try std.testing.expect(target(.tx, true, &packet));
    try std.testing.expect(!target(.tx, false, &packet));
    try std.testing.expect(!target(.tx, true, packet[1..]));
    try std.testing.expect(target(.rx, false, packet[2..]));
    try std.testing.expect(!target(.rx, true, packet[2..]));
    try std.testing.expect(unexpected(2, 2) == 0 and unexpected(3, 2) == 1 and unexpected(1, 2) != 0);
}

pub const Progress = struct {
    pub const magic = 0x424c4532;
    pub const max_boots = 3;
    const sysreq = 1 << 6;
    const setamper: u32 = 1 << 13;
    boots: u32 = 1,
    elapsed: u32 = 0,
    passed: bool = true,
    confirmed: u32 = 0,
    losses: u32 = 0,
    token: u32 = 0,

    // RM §12.5.16 POR or PIN overrides any retained progress. A debugger's reset
    // is a SYSREQ too, and has no record: it starts a new test. Only SYSREQ may
    // consume a committed record, once per deliberate reset. The chip reports
    // SETAMPER along with it.
    pub fn after_reset(cause: u32, words: [7]u32) !Progress {
        if (cause & 3 != 0 or words[0] != magic) return .{};
        if (cause & ~setamper != sysreq or words[1] == 0 or words[1] >= max_boots or
            words[2] >= 60000 or words[3] > 1 or words[5] >= words[1]) return error.BootLimit;
        return .{ .boots = words[1] + 1, .elapsed = words[2], .passed = words[3] == 1, .token = words[4], .confirmed = words[5], .losses = words[6] };
    }
    pub fn record(self: Progress) [7]u32 {
        return .{ magic, self.boots, self.elapsed, @intFromBool(self.passed), self.token, self.confirmed, self.losses };
    }
    pub fn confirm(self: *Progress, reply: []const u8) bool {
        var expected = self.request(self.boots - 1);
        expected[0] = 'Y';
        if (!std.mem.eql(u8, reply, &expected)) return false;
        self.confirmed += 1;
        return true;
    }

    pub fn request(self: Progress, boot: u32) [6]u8 {
        var data = [_]u8{ 'X', @intCast(boot), 0, 0, 0, 0 };
        std.mem.writeInt(u32, data[2..6], self.token, .little);
        return data;
    }
};

test "a later timeout cannot stand in for an earlier missing report" {
    var second: Progress = .{ .boots = 2, .token = 17 };
    try std.testing.expect(!second.confirm(&.{ 'N', 1, 17, 0, 0, 0 }));
    var third = try Progress.after_reset(64, second.record());
    try std.testing.expect(!third.confirm(&.{ 'Y', 1, 17, 0, 0, 0 }));
    try std.testing.expect(!third.confirm(&.{ 'Y', 2, 18, 0, 0, 0 }));
    try std.testing.expect(third.confirm(&.{ 'Y', 2, 17, 0, 0, 0 }));
    try std.testing.expectEqual(1, third.confirmed);
}

test "two software resets carry failure, a third stops, other resets start again" {
    const first: Progress = .{ .passed = false, .elapsed = 3000, .token = 17, .losses = 2 };
    const second = try Progress.after_reset(64, first.record());
    const last = try Progress.after_reset(0x2040, second.record());
    try std.testing.expect(!last.passed and last.losses == 2 and last.boots == 3 and last.token == 17 and last.elapsed == 3000);
    try std.testing.expectError(error.BootLimit, Progress.after_reset(64, last.record()));
    try std.testing.expectError(error.BootLimit, Progress.after_reset(2 << 6, second.record()));
    // Consumed, or never written.
    try std.testing.expectEqual(Progress{}, try Progress.after_reset(64, @splat(0)));
    try std.testing.expectEqual(Progress{}, try Progress.after_reset(64, @splat(0xffff_ffff)));
    for ([_]u32{ 1, 2, 65, 66 }) |cause| try std.testing.expectEqual(Progress{}, try Progress.after_reset(cause, last.record()));
}

pub fn fault_timeout(reason: ?u8, elapsed: u64, timeout: u32) bool {
    return reason == 8 and timeout != 0 and elapsed + 50 >= timeout and elapsed < timeout + 1000;
}

test "fault requires the peer's supervision timeout near the injection" {
    try std.testing.expect(fault_timeout(8, 2510, 2560));
    try std.testing.expect(!fault_timeout(8, 2509, 2560));
    try std.testing.expect(!fault_timeout(8, 3560, 2560));
    try std.testing.expect(!fault_timeout(0x13, 2560, 2560));
}
