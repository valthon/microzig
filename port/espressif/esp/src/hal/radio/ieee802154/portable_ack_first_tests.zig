//! Host tests of the enhanced ACK ahead of its frame's settlement
//! (esp-openthread.md proposal 17).
const std = @import("std");
const core = @import("portable_core.zig");
const enhanced_mac = @import("portable_enhanced.zig");
const ack_first = @import("portable_ack_first.zig");
const lifecycle = @import("portable_lifecycle.zig");
const steps = @import("portable_ack_step_tests.zig");
const wire = core.wire;
const security = @import("security.zig");
const codec = enhanced_mac.codec;
const Radio = @import("drivers").base.IEEE802154_Radio;

const t = std.testing;
const TestMac = core.TestMac;
const Ticks = ack_first.Ticks;
const entry = enhanced_mac.irq_entry_allowance_us * ack_first.ticks_per_us;
const allowance = ack_first.sample_allowance_us * ack_first.ticks_per_us;

test "the date of an END is the one its sample took" {
    if (!core.enhanced) return error.SkipZigTest;
    // The last start makes every date and difference wrap.
    for ([_]Ticks{ 100_000, std.math.maxInt(Ticks) - 40 }) |start| {
        var samples: ack_first.Samples = .{ .last = start -% 7 };
        samples.begin_service();
        const first = samples.take(start);
        try t.expectEqual(start -% entry, first);
        const second = samples.take(start +% 500);
        try t.expectEqual(start -% allowance, second);
        try t.expectEqual(start +% 500 -% allowance, samples.take(start +% 900));
        samples.begin_service();
        try t.expectEqual(start +% 1_000 -% entry, samples.take(start +% 1_000));
    }

    // The evidence keeps its date while the executor goes on sampling.
    var state: core.State = .{ .installed = true, .phase = .R };
    var mac: TestMac = .{};
    mac.set_ticks(80_003);
    const service = mac.read(&state, .service);
    mac.set_ticks(80_777);
    const guard = mac.read(&state, .guard);
    mac.set_ticks(81_001);
    // The startup snapshot reads no latches, so it is nobody's previous one.
    _ = mac.read(&state, .startup);
    const final = mac.read(&state, .final);
    try t.expectEqual(@as(Ticks, 80_003 - entry), service.extended.date);
    try t.expectEqual(@as(Ticks, 80_003 - allowance), guard.extended.date);
    try t.expectEqual(@as(Ticks, 80_777 - allowance), final.extended.date);
}

test "a park's wait dates an END from its last poll without one" {
    if (!core.enhanced) return error.SkipZigTest;
    const Poll = TestMac.Poll;
    const end: core.Bits = .{ .rx_end = true };
    const before: Ticks = 64_000;
    const Case = struct { polls: []const Poll, previous: Ticks };
    for ([_]Case{
        // The first poll shows it: the sample before the wait stays the previous one.
        .{ .polls = &.{.{ .at = 64_100, .bits = end }}, .previous = before },
        .{ .polls = &.{ .{ .at = 64_100 }, .{ .at = 64_250, .bits = end } }, .previous = 64_100 },
        .{ .polls = &.{ .{ .at = 64_100 }, .{ .at = 64_250 }, .{ .at = 64_301, .bits = .{ .rx_end = true, .our_ack = true } } }, .previous = 64_250 },
        // Without END, whatever ends the wait is recorded like any other poll.
        .{ .polls = &.{ .{ .at = 64_100 }, .{ .at = 64_250, .bits = .{ .our_ack = true } } }, .previous = 64_250 },
        .{ .polls = &.{ .{ .at = 64_100 }, .{ .at = 64_250, .bits = .{ .rx_abort = true } } }, .previous = 64_250 },
        // An SFD alone does not end it.
        .{ .polls = &.{ .{ .at = 64_100, .bits = .{ .rx_sfd = true } }, .{ .at = 64_250, .bits = .{ .rx_sfd = true, .rx_end = true } } }, .previous = 64_100 },
    }) |case| {
        var state: core.State = .{ .installed = true, .phase = .R };
        var mac: TestMac = .{ .polls = case.polls };
        mac.begin_service();
        mac.set_ticks(before);
        _ = mac.read(&state, .service);
        mac.wait_park_progress(1_000_000);
        try t.expectEqual(@as(usize, 0), mac.polls.len);
        mac.set_ticks(65_000);
        try t.expectEqual(case.previous -% allowance, mac.read(&state, .service).extended.date);
    }
}

/// The entries that take the mask and then sample the MAC. Each starts a
/// service once in every section that samples.
const entries = .{
    .{ @embedFile("portable.zig"), .{
        .{ "irq_entry", 1 },
        .{ "init", 1 },
        .{ "deinit", 1 },
        .{ "close", 1 },
        .{ "finish_with", 1 },
        .{ "park_for_peer", 1 },
        .{ "enable_pair_checked", 1 },
        .{ "disable_pair_masked", 1 },
        .{ "pause_begin_service_locked", 1 },
        .{ "observe", 1 },
        .{ "dispatch_section", 1 },
        .{ "dispatch_pause", 1 },
        .{ "arm_status_masked", 1 },
        .{ "dispatch_echo_section", 1 },
        .{ "poll_section", 1 },
        .{ "rssi_masked", 1 },
    } },
    .{ @embedFile("portable_lifecycle.zig"), .{
        .{ "enable_checked", 2 },
        .{ "enable_running", 1 },
        .{ "disable_masked", 1 },
    } },
    .{ @embedFile("../ieee802154_pause.zig"), .{
        .{ "next_locked", 1 },
    } },
};

/// Calls that sample the MAC under a mask that their caller holds.
const sampling = [_][]const u8{
    "dispatch_locked(",     "retire_client_locked(", "service_locked()",
    ".state.dispatch(",     ".state.park(",          "dispatch_interrupt(",
    "bench_wait_owed_ack(", "restore_peer_park(",
};
const start_calls = [_][]const u8{ "begin_service()", "begin_service_locked()" };

/// The text of a function: up to the brace at its own indentation.
pub fn function(source: []const u8, name: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const code = std.mem.trimStart(u8, line, " ");
        const at = std.mem.indexOf(u8, code, "fn ") orelse continue;
        const rest = code[at + 3 ..];
        if (!std.mem.startsWith(u8, rest, name) or rest.len == name.len or rest[name.len] != '(') continue;
        const start = @intFromPtr(line.ptr) - @intFromPtr(source.ptr);
        const indent = line.len - code.len;
        while (lines.next()) |next| {
            if (next.len == indent + 1 and next[indent] == '}' and std.mem.trimStart(u8, next, " ").len == 1)
                return source[start .. @intFromPtr(next.ptr) - @intFromPtr(source.ptr)];
        }
    }
    return error.FunctionNotFound;
}

fn starts_in(text: []const u8) usize {
    var count: usize = 0;
    for (start_calls) |call| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, text, at, call)) |found| : (at = found + 1) count += 1;
    }
    return count;
}

fn first_of(text: []const u8, needles: []const []const u8) ?usize {
    var first: ?usize = null;
    for (needles) |needle| if (std.mem.indexOf(u8, text, needle)) |at| {
        first = @min(first orelse at, at);
    };
    return first;
}

test "every entry starts its service after its waits and before it samples" {
    inline for (entries) |file| {
        const source, const functions = file;
        var total: usize = 0;
        inline for (functions) |listed| {
            const name, const count = listed;
            const text = try function(source, name);
            errdefer std.debug.print("{s}\n", .{name});
            try t.expectEqual(@as(usize, count), starts_in(text));
            total += count;
            // Each section that samples: from its start, no wait that gives
            // the mask up, and nothing sampled before it.
            var rest = text;
            while (first_of(rest, &start_calls)) |at| {
                const section = rest[0..at];
                if (std.mem.lastIndexOf(u8, section, "enter_critical_section()") orelse std.mem.lastIndexOf(u8, section, "Platform.mask()")) |mask|
                    try t.expectEqual(@as(?usize, null), first_of(section[mask..], &sampling));
                rest = rest[at + 1 ..];
                const next = std.mem.indexOf(u8, rest, "cs.leave()") orelse rest.len;
                try t.expect(std.mem.indexOf(u8, rest[0..next], "wait_for_cleanup_locked()") == null);
                try t.expect(std.mem.indexOf(u8, rest[0..next], "wake.wait(") == null);
            }
        }
        // Nothing below the entries starts one.
        try t.expectEqual(total, starts_in(source));
    }
    for ([_][]const u8{ @embedFile("portable_core.zig"), @embedFile("portable_mac.zig") }) |source| {
        const production = source[0 .. std.mem.indexOf(u8, source, "pub const TestMac = struct {") orelse source.len];
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, production, at, "begin_service()")) |found| : (at = found + 1) {
            // The executor's own wrapper.
            try t.expect(std.mem.endsWith(u8, production[0..found], "self.extended.samples."));
        }
    }
}

/// Ends of a service in `text`.
fn ends_in(text: []const u8) usize {
    return std.mem.count(u8, text, "end_service(") + std.mem.count(u8, text, "end_service_locked()");
}

test "every section that samples ends with one look" {
    // The entries: one end for each start, on every way out. It is the
    // section's first defer after the mask's, so nothing that the section
    // does, a client's callback included, comes after it.
    inline for (entries) |file| {
        const source, const functions = file;
        var total: usize = 0;
        inline for (functions) |listed| {
            const name, const count = listed;
            const entry_name = comptime if (std.mem.eql(u8, name, "pause_begin_service_locked")) "pause_end_service_locked" else name;
            const text = try function(source, entry_name);
            errdefer std.debug.print("{s}\n", .{entry_name});
            try t.expectEqual(@as(usize, count), ends_in(text[std.mem.indexOfScalar(u8, text, '\n').?..]));
            total += count;
            // The interrupt's entry has one way out, and the pause worker's
            // pair of services is held by `next_locked`.
            if (comptime std.mem.eql(u8, entry_name, "irq_entry") or std.mem.eql(u8, entry_name, "pause_end_service_locked")) {
                const start = first_of(text, &start_calls) orelse 0;
                const end = first_of(text[start..], &.{"end_service("}).?;
                try t.expectEqual(null, first_of(text[start..][0..end], &.{ "try ", "return" }));
                continue;
            }
            var rest = text;
            while (first_of(rest, &.{ "end_service(", "end_service_locked()" })) |at| {
                const line = std.mem.lastIndexOfScalar(u8, rest[0..at], '\n').?;
                try t.expect(std.mem.startsWith(u8, std.mem.trimStart(u8, rest[line + 1 ..], " "), "defer "));
                const taken = @max(std.mem.lastIndexOf(u8, rest[0..line], "enter_critical_section()") orelse 0, std.mem.lastIndexOf(u8, rest[0..line], "Platform.mask()") orelse 0);
                const ahead = rest[taken..line];
                if (taken != 0) {
                    // A bench image's own cleanup may follow it.
                    const bench_defers = std.mem.count(u8, ahead, "defer if (bench_shared_reset)");
                    try t.expectEqual(1 + bench_defers, std.mem.count(u8, ahead, "defer "));
                    try t.expect(std.mem.indexOf(u8, ahead, "defer cs.leave()") != null);
                }
                rest = rest[at + 1 ..];
                // Nothing leaves between the start and the end's defer.
                if (first_of(ahead, &start_calls)) |start| {
                    const between = ahead[std.mem.indexOfScalarPos(u8, ahead, start, ';').?..];
                    try t.expectEqual(null, first_of(between, &sampling));
                    try t.expectEqual(null, first_of(between, &.{ "try ", "return" }));
                } else {
                    try t.expectEqual(null, first_of(ahead, &sampling));
                    const start = first_of(rest, &start_calls) orelse return error.MissingServiceStart;
                    try t.expectEqual(null, first_of(rest[0..start], &sampling));
                }
            }
        }
        try t.expectEqual(total, ends_in(source));
    }
    if (!core.enhanced) return;

    // The reducer: every call from every state that has a receiver, left by
    // success and by an error.
    const calls = [_]core.Call{
        .deinit,
        .{ .enable = true },
        .disable,
        .sleep,
        .{ .receive = 12 },
        .{ .receive = 9 },
        .{ .receive_at = .{ .channel = 11, .start = 500_000, .duration = 5_000 } },
        .{ .scan = .{ .channel = 11, .duration = 200 } },
        .{ .scan = .{ .channel = 11, .duration = 0 } },
        .cca,
        .rssi,
        .now_us,
        .state,
        .fault_pending,
        .get_promiscuous,
        .capabilities,
        .{ .poll = .preserve_fault },
        .{ .poll = .drain },
        .{ .notify = null },
        .{ .setting = .{ .pan = 7 } },
        .{ .setting = .{ .idle = true } },
        .{ .setting = .{ .match_add = .{ .short = 3 } } },
        .{ .setting = .{ .match_enabled = true } },
        .{ .setting = .{ .promiscuous = true } },
        .{ .tx = .{ .len = 0, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } },
    };
    var sampled_count: usize = 0;
    var failed_count: usize = 0;
    for (std.enums.values(steps.Where)) |where| for (calls) |call| {
        errdefer std.debug.print("{t} {t}\n", .{ where, call });
        var bench: steps.Bench = .{};
        try bench.start(where);
        const mac = &bench.mac;
        const reads = mac.raw_reads;
        const looks = mac.looks;
        var event: ?Radio.Event = null;
        mac.begin_service();
        const reply = bench.state.dispatch(mac, &call, &event);
        const sampled = mac.raw_reads != reads;
        try t.expectEqual(looks, mac.looks);
        mac.end_service(&bench.state, .call);
        const live = bench.state.data != null and (bench.state.phase == .R or bench.state.phase == .B);
        try t.expectEqual(@intFromBool(sampled and live), mac.looks - looks);
        sampled_count += @intFromBool(sampled and live);
        failed_count += @intFromBool(sampled and live and reply == .failure);
    };
    try t.expect(sampled_count > 20 and failed_count > 3);
}

test "a call that only reads answers as a dispatch does and takes no sample" {
    if (!core.enhanced) return error.SkipZigTest;
    const calls = [_]core.Call{ .now_us, .state, .fault_pending, .get_promiscuous, .get_tx_power, .get_cca_threshold };
    for (std.enums.values(steps.Where)) |where| for ([_]bool{ true, false }) |installed| for (calls) |call| {
        errdefer std.debug.print("{t} {t}\n", .{ where, call });
        var bench: steps.Bench = .{};
        try bench.start(where);
        // Nothing is pending, so the dispatch has nothing to settle.
        const mac = &bench.mac;
        bench.state.installed = installed;
        const reads = mac.raw_reads;
        const observed = bench.state.observe(mac, call);
        try t.expectEqual(reads, mac.raw_reads);
        var event: ?Radio.Event = null;
        mac.begin_service();
        const dispatched = bench.state.dispatch(mac, &call, &event);
        mac.end_service(&bench.state, .call);
        try t.expectEqualDeep(dispatched, observed);
    };
}

test "every function that takes the mask and samples starts a service" {
    // The Enable of a pair's startup runs in phase D, which samples nothing.
    // The bench holds the mask around an ordinary entry, and the last one is
    // the pause worker's host fixture.
    const exempt = [_][]const u8{ "enable_pair_startup", "bench_coex_break", "retire_mac" };
    inline for (entries) |file| {
        const source, const functions = file;
        var lines = std.mem.splitScalar(u8, source, '\n');
        next: while (lines.next()) |line| {
            const code = std.mem.trimStart(u8, line, " ");
            if (!std.mem.endsWith(u8, code, "{")) continue;
            const at = std.mem.indexOf(u8, code, "fn ") orelse continue;
            const paren = std.mem.indexOfScalarPos(u8, code, at, '(') orelse continue;
            const name = code[at + 3 .. paren];
            if (name.len == 0 or std.mem.eql(u8, name, "Adapter")) continue;
            const text = try function(source, name);
            if (std.mem.indexOf(u8, text, "enter_critical_section()") == null and std.mem.indexOf(u8, text, "Platform.mask()") == null) continue;
            const body = text[std.mem.indexOfScalar(u8, text, '\n') orelse continue ..];
            if (first_of(body, &sampling) == null) continue;
            for (exempt) |known| if (std.mem.eql(u8, name, known)) continue :next;
            inline for (functions) |listed| if (std.mem.eql(u8, name, listed[0])) continue :next;
            std.debug.print("{s} samples without a service of its own\n", .{name});
            return error.MissingServiceStart;
        }
    }
}

test "a service starts once per mask" {
    if (!core.enhanced) return error.SkipZigTest;
    // One mask around two dispatches, as the pause worker's Sleep and resume
    // or a bench holds it: only the first sample is dated by the entry.
    var state: core.State = .{};
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    try t.expectEqual(core.Reply.ok, state.dispatch(&mac, &.{ .init = true }, &event));
    try t.expectEqual(core.Reply.ok, state.dispatch(&mac, &.{ .enable = true }, &event));
    mac.dates = .{};
    for (0..2) |_| {
        mac.begin_service();
        for ([_]core.Call{ .{ .receive = 15 }, .sleep, .{ .receive = 20 } }) |call| {
            mac.now += 10;
            try t.expectEqual(core.Reply.ok, state.dispatch(&mac, &call, &event));
        }
        state.dispatch_interrupt(&mac);
        try t.expect(mac.dates.later > 3);
        try t.expectEqual(@as(usize, 1), mac.dates.first);
        mac.dates = .{};
    }
}

test "the lifecycle slots start a service in each section they mask" {
    if (!core.enhanced) return error.SkipZigTest;
    const Device = struct {
        const Self = @This();
        const Platform = struct {
            pub const RfBinding = struct {
                pub const Lease = struct {
                    pub fn start(_: *Lease, _: void) Radio.Error!i8 {
                        return 0;
                    }
                    pub fn stop(_: *Lease, _: void) void {}
                };
            };
            pub fn mask() struct {
                pub fn leave(_: @This()) void {}
            } {
                return .{};
            }
            pub fn route_busy(_: *Self) bool {
                return false;
            }
            pub fn routed(self: *Self) bool {
                return self.state.phase != .D;
            }
            pub fn rf_hardware(_: *Self) void {}
            pub fn rf_started(_: *Self, _: i8) void {}
            pub fn rf_stopping(_: *Self) void {}
            pub fn configure_mac(_: *Self) void {}
        };
        const Lifecycle = lifecycle.Adapter(Self, Platform);
        state: core.State = .{},
        executor: TestMac = .{},
        rf: Lifecycle.Rf = .{},
    };
    var device: Device = .{};
    var unused: ?Radio.Event = null;
    try t.expectEqual(core.Reply.ok, device.state.dispatch(&device.executor, &.{ .init = true }, &unused));
    device.executor.begin_service();
    device.executor.samples.state = .later;
    try Device.Lifecycle.enable_checked(&device);
    try t.expectEqual(.first, device.executor.samples.state);
    device.executor.dates = .{};
    // Enabled already: the first section dispatches. It ends with a look at
    // the receiver, and so does one that an error leaves.
    try t.expectEqual(core.Reply.ok, device.state.dispatch(&device.executor, &.{ .receive = 11 }, &unused));
    device.executor.dates = .{};
    try t.expectEqual(0, device.executor.looks);
    try Device.Lifecycle.enable_checked(&device);
    try t.expectEqual(@as(usize, 1), device.executor.dates.first);
    try t.expectEqual(1, device.executor.looks);
    try Device.Lifecycle.disable(&device);
    try t.expectEqual(@as(usize, 2), device.executor.dates.first);
    // No receiver is left to look at.
    try t.expectEqual(1, device.executor.looks);
}

fn slice_offset(bytes: []const u8, part: []const u8) u32 {
    return @intCast(@intFromPtr(part.ptr) - @intFromPtr(bytes.ptr));
}

/// Compares one frame's facts with `wire.parse`. Returns whether both accept.
fn expect_same_parse(bytes: []const u8) !bool {
    var facts: ack_first.Facts = undefined;
    const accepted = ack_first.parse(bytes.ptr, @intCast(bytes.len), &facts);
    const expected = wire.parse(bytes) catch {
        if (accepted) return error.AcceptedTooMuch;
        return false;
    };
    if (!accepted) return error.RefusedTooMuch;
    const h = expected.fields;
    try t.expectEqual(h.version, facts.version());
    try t.expectEqual(h.sequence, facts.sequence_number());
    try t.expectEqual(h.destination_pan orelse ack_first.absent, facts.destination_pan);
    try t.expectEqual(h.source_pan orelse ack_first.absent, facts.source_pan);
    try t.expectEqual(h.destination.len, facts.destination_len);
    if (h.destination.len != 0) try t.expectEqual(slice_offset(bytes, h.destination), facts.destination);
    try t.expectEqual(h.source.len, facts.source_len);
    if (h.source.len != 0) try t.expectEqual(slice_offset(bytes, h.source), facts.source);
    if (h.auxiliary) |aux| {
        try t.expectEqual(aux.level, facts.level);
        try t.expectEqual(aux.id.mode, facts.key_mode);
        if (aux.id.mode != 0) try t.expectEqual(aux.id.index, facts.key_index);
    } else try t.expectEqual(0, facts.level);
    try t.expectEqual(expected.payload_start, facts.payload);
    try t.expectEqual(expected.payload_end, facts.end);
    try t.expectEqual(wire.possible_data_request(bytes), facts.polls(bytes.ptr));
    try expect_same_reception(bytes, &facts);
    return true;
}

/// The filter and the ACK rule of the parsed frame, against `wire.receive`,
/// for a receiver that the frame names, one next to it and one without a PAN.
fn expect_same_reception(bytes: []const u8, facts: *const ack_first.Facts) !void {
    const h = (try wire.parse(bytes)).fields;
    const pan = h.destination_pan orelse h.source_pan orelse 0x1234;
    var short: u16 = 0x2345;
    var extended: [8]u8 = @splat(9);
    if (h.destination.len == 2) short = std.mem.readInt(u16, h.destination[0..2], .little);
    if (h.destination.len == 8) extended = h.destination[0..8].*;
    var other = extended;
    other[7] ^= 1;
    for ([_]u16{ pan, pan ^ 1, 0xffff }) |filter_pan| for ([_]bool{ true, false }) |own| for (0..4) |flags| {
        const filter: wire.Filter = .{
            .pan = filter_pan,
            .short = if (own) short else short ^ 1,
            .extended = if (own) extended else other,
            .coordinator = flags & 1 != 0,
            .accept_unaddressed = flags & 2 != 0,
        };
        const expected = wire.receive(filter, bytes, true);
        const ack = ack_first.owed(facts, bytes.ptr, &filter);
        try t.expectEqual(expected.ack, ack);
        try t.expectEqual(expected.deliver, ack != .none or ack_first.delivers(facts, bytes.ptr, &filter));
    };
}

const Form = struct {
    fcf0: u8,
    fcf1: u8,
    control: u8 = 0,
    ies: []const u8 = &.{},
    payload: []const u8 = &.{},

    /// The address and security lengths that the frame control field implies,
    /// whether or not the grammar allows the combination.
    fn write(form: Form, out: *[125]u8) []u8 {
        const a = form.fcf0;
        const b = form.fcf1;
        const dst = b >> 2 & 3;
        const src = b >> 6;
        const lengths = [4]usize{ 0, 3, 2, 8 };
        const legacy = b >> 4 & 3 < 2;
        const compressed = a & 0x40 != 0;
        var len: usize = 2 + @as(usize, @intFromBool(b & 1 == 0)) + lengths[dst] + lengths[src];
        if (if (legacy) dst != 0 else if (dst == 0) src == 0 and compressed else !((src == 0 or (src == 3 and dst == 3)) and compressed)) len += 2;
        if (src != 0 and !compressed and (legacy or src != 3 or dst != 3)) len += 2;
        for (out[2..len], 2..) |*byte, i| byte.* = @truncate(i * 37 + 11);
        out[0] = a;
        out[1] = b;
        if (a & 8 != 0) {
            out[len] = form.control;
            const key = [4]usize{ 0, 1, 5, 9 };
            const aux = 5 + key[form.control >> 3 & 3];
            for (out[len + 1 ..][0 .. aux - 1], 1..) |*byte, i| byte.* = @truncate(i * 19 + 5);
            len += aux;
        }
        for ([_][]const u8{ form.ies, form.payload }) |part| {
            @memcpy(out[len..][0..part.len], part);
            len += part.len;
        }
        if (a & 8 != 0) {
            const mic = security.mic_len(@truncate(form.control));
            for (out[len..][0..mic], 0..) |*byte, i| byte.* = @truncate(i * 7 + 0x7e);
            len += mic;
        }
        return out[0..len];
    }
};

test "the one parse accepts what wire.parse accepts" {
    if (!core.enhanced) return error.SkipZigTest;
    const ie_lists = [_][]const u8{
        &.{}, // The list is missing, or ends with the frame.
        &.{ 0x80, 0x3f },
        &.{ 0x00, 0x3f, 0x00, 0xf8 },
        &.{ 0x04, 0x0d, 1, 2, 3, 4, 0x80, 0x3f },
        &.{ 0x04, 0x0d, 1, 2, 3, 4 },
        &.{ 0x81, 0x00, 9, 0x00, 0x3f, 0x02, 0x90, 5, 6, 0x00, 0xf8 },
        &.{ 0x01, 0x3f, 0 }, // A terminator with a length.
        &.{ 0x02, 0x80, 1, 2 }, // A payload IE among the header IEs.
        &.{ 0x00, 0x3f, 0x01, 0x10, 5 }, // A header IE among the payload IEs.
        &.{ 0x00, 0x3f, 0x01, 0xf8, 5 }, // A payload terminator with a length.
        &.{ 0x7f, 0x00, 1 }, // Longer than the frame.
    };
    const payloads = [_][]const u8{ &.{}, &.{4}, &.{ 5, 4 }, &.{ 4, 1, 2 } };
    var bytes: [125]u8 = undefined;
    var accepted: usize = 0;
    for (0..256) |a| for (0..256) |b| {
        // Neither the pending nor the ACK bit changes the grammar.
        if (a & 0x30 != 0) continue;
        const controls: []const u8 = if (a & 8 != 0) &.{ 0, 1, 0x0a, 0x13, 0x1b, 4, 0x0c, 0x0d, 0x16, 0x1f, 0x2d, 0x4d, 0x8d } else &.{0};
        const lists = if (b & 2 != 0) &ie_lists else ie_lists[0..1];
        for (controls) |control| for (lists, 0..) |ies, i| for (payloads, 0..) |payload, j| {
            // Each list with one payload, and the shortest with all of them.
            if (i > 2 and j != (i + a) % payloads.len) continue;
            const frame = (Form{ .fcf0 = @intCast(a), .fcf1 = @intCast(b), .control = control, .ies = ies, .payload = payload }).write(&bytes);
            if (try expect_same_parse(frame)) {
                accepted += 1;
                for (0..frame.len) |len| _ = try expect_same_parse(frame[0..len]);
            }
        };
    };
    try t.expect(accepted > 1_000);

    // Broadcast and unassigned addresses and PANs, which the pattern misses.
    for ([_]u8{ 0x40, 0x61, 0x63 }) |a| for ([_]u8{ 0x88, 0x98, 0xa8, 0xac, 0xb8 }) |b| for ([_]u16{ 0xffff, 0xfffe, 0xfffd }) |value| for ([_]usize{ 2, 3, 4, 5 }) |at| {
        const frame = (Form{ .fcf0 = a, .fcf1 = b, .payload = &.{4} }).write(&bytes);
        std.mem.writeInt(u16, frame[at..][0..2], value, .little);
        _ = try expect_same_parse(frame);
    };

    const longest = (Form{ .fcf0 = 0x41, .fcf1 = 0x88 }).write(&bytes);
    @memset(bytes[longest.len..], 0);
    try t.expect(try expect_same_parse(&bytes));
    const too_long: [126]u8 = (bytes ++ .{0});
    try t.expect(!try expect_same_parse(&too_long));

    // Octets at random after a plausible start, to reach lists that no table names.
    var prng = std.Random.DefaultPrng.init(0x154);
    for (0..200_000) |_| {
        prng.random().bytes(&bytes);
        bytes[0] &= 0x4b;
        bytes[1] = bytes[1] & 0xcf | 0x20;
        _ = try expect_same_parse(bytes[0..prng.random().uintAtMost(usize, bytes.len)]);
    }
}

const HostCipher = struct {
    aes: @TypeOf(std.crypto.core.aes.Aes128.initEnc(@as([16]u8, @splat(0)))),
    fail_at: ?usize = null,
    calls: usize = 0,

    fn init(key: [16]u8) HostCipher {
        return .{ .aes = std.crypto.core.aes.Aes128.initEnc(key) };
    }

    pub fn encrypt(self: *HostCipher, state: *[4]u32) error{Timeout}!void {
        defer self.calls += 1;
        if (self.calls == self.fail_at) return error.Timeout;
        var block: [16]u8 = undefined;
        for (state, 0..) |word, i| std.mem.writeInt(u32, block[i * 4 ..][0..4], word, .little);
        self.aes.encrypt(&block, &block);
        for (state, 0..) |*word, i| word.* = std.mem.readInt(u32, block[i * 4 ..][0..4], .little);
    }
};

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var bytes: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch unreachable;
    return bytes;
}

test "the MIC over the ACK buffer gives the known answers of Annex C and of AES-CCM" {
    if (!core.enhanced) return error.SkipZigTest;
    const key = hex("c0c1c2c3c4c5c6c7c8c9cacbcccdcecf");
    const extended = hex("010000000048deac");
    // Annex C.2.1 of IEEE 802.15.4-2006, a beacon that is all authenticated
    // data. Then the levels over 33 octets of the shared CCM* vectors.
    const count_up = comptime blk: {
        var bytes: [33]u8 = undefined;
        for (&bytes, 0..) |*byte, i| byte.* = i;
        break :blk bytes;
    };
    const cases = [_]struct { level: u3, data: []const u8, mic: []const u8 }{
        .{ .level = 2, .data = &hex("08d0842143010000000048deac020500000055cf000051525354"), .mic = &hex("223bc1ec841ab553") },
        .{ .level = 1, .data = &count_up, .mic = &hex("7ad45160") },
        .{ .level = 2, .data = &count_up, .mic = &hex("f1ca2811f8936483") },
        .{ .level = 3, .data = &count_up, .mic = &hex("27b9e587adf23e8be30ac674f9bad024") },
    };
    for (cases) |case| {
        var buffer: [128]u8 align(4) = @splat(0xa5);
        const len = case.data.len;
        @memcpy(buffer[2..][0..len], case.data);
        var cipher: HostCipher = .init(key);
        try ack_first.authenticate(&cipher, &buffer, &extended, 5, case.level, @intCast(len));
        try t.expectEqualSlices(u8, case.data, buffer[2..][0..len]);
        try t.expectEqualSlices(u8, case.mic, buffer[2 + len ..][0..case.mic.len]);
        // Every AES call can time out, and none of them leaves a part of a MIC.
        for (0..cipher.calls) |fail_at| {
            var failing: HostCipher = .init(key);
            failing.fail_at = fail_at;
            @memcpy(buffer[2..][0..len], case.data);
            try t.expectError(error.Timeout, ack_first.authenticate(&failing, &buffer, &extended, 5, case.level, @intCast(len)));
            for (buffer[2 + len ..][0..4]) |octet| try t.expect(octet == 0 or octet == 0xa5);
        }
    }
}

test "an ACK built in place equals the shared builder's" {
    if (!core.enhanced) return error.SkipZigTest;
    const own = hex("1122334455667788");
    const key = hex("c0c1c2c3c4c5c6c7c8c9cacbcccdcecf");
    const Peer = Radio.Peer;
    const sample_us: u64 = 123_456;
    const reference_us: u64 = std.math.maxInt(u64) - 40;
    var bytes: [125]u8 = undefined;
    var built_count: usize = 0;
    for (0..256) |b| for ([_]u8{ 0x21, 0x61, 0x23, 0x63 }) |a| for (0..8) |level| for (0..16) |features| {
        // Version 2, with a destination.
        if (b >> 4 & 3 != 2 or b >> 2 & 3 < 2 or b >> 6 == 1 or level == 4) continue;
        const request = (Form{
            .fcf0 = a | @as(u8, if (level != 0) 8 else 0),
            .fcf1 = @intCast(b & ~@as(usize, 2)),
            .control = @intCast(8 | level),
            .payload = &.{4},
        }).write(&bytes);
        const header = try codec.frame.parse(request);
        if (header.sequence == null and header.source == null) continue;
        const csl_on = features & 1 != 0;
        const probe_on = features & 2 != 0;
        // The metrics that a probing peer can ask for, at most two of them.
        const metrics: Radio.LinkMetrics = @bitCast(@as(u8, ([_]u8{ 1, 2, 4, 6 })[features >> 2]));
        var peer: Peer = .{ .short = 0xfffd, .extended = @splat(0) };
        if (header.source) |source| switch (source) {
            .short => |short| peer.short = short,
            .extended => |extended| peer.extended = extended,
        };
        var shared: codec.keys.State = .{ .sample_us = sample_us };
        if (csl_on) shared.csl = .{ .period = 3_000, .peer = peer };
        // Another peer first, and the source in the last entry.
        shared.probes[2] = .{ .peer = .{ .short = 0x0102, .extended = own }, .metrics = .{ .lqi = true, .link_margin = false, .rssi = false } };
        if (probe_on) shared.probes[15] = .{ .peer = peer, .metrics = metrics };
        var peers: ack_first.Peers = .{};
        peers.rebuild(&shared);
        const pending = b & 0x40 != 0;
        // The second value rounds both metrics up from one half.
        const rssi = ([_]i8{ -61, -65, -128, 127 })[level & 3];
        const counter: u32 = 0x89abcdef;

        var expected: [codec.frame.max_ack_frame_len]u8 = undefined;
        const csl: codec.ack.Csl = .{ .config = if (csl_on) &shared.csl.? else undefined, .sample_us = sample_us, .reference_us = reference_us };
        const probing: codec.ack.Probing = .{ .peer = &peer, .metrics = metrics, .lqi = 0xc3, .rssi_dbm = rssi, .sensitivity_dbm = -104 };
        const shared_ack = try codec.ack.build_with_correlation(.esp, &expected, &header, &.{
            .frame_pending = pending,
            .counter = counter,
            .csl = if (csl_on) &csl else null,
            .probing = if (probe_on) &probing else null,
        });
        if (level != 0 and level < 4) {
            const Cipher = struct {
                aes: HostCipher,
                pub fn encrypt(self: *@This(), out: *[16]u8, in: *const [16]u8) !void {
                    self.aes.aes.encrypt(out, in);
                }
            };
            var cipher: Cipher = .{ .aes = .init(key) };
            try codec.ccm.seal(&cipher, .{ .extended = own, .counter = counter, .level = @intCast(level) }, expected[0..shared_ack.header_len], &.{}, &.{}, expected[shared_ack.header_len..shared_ack.len]);
        }

        var facts: ack_first.Facts = undefined;
        try t.expect(ack_first.parse(request.ptr, @intCast(request.len), &facts));
        const source: ack_first.Address = .read(request.ptr + facts.source, facts.source_len);
        var buffer: [128]u8 align(4) = @splat(0xa5);
        const len = ack_first.build(&buffer, &facts, source, &peers, &shared, &.{
            .pending = pending,
            .counter = counter,
            .reference_us = reference_us,
            .lqi = 0xc3,
            .rssi = rssi,
            .sensitivity = -104,
        });
        try t.expectEqual(shared_ack.header_len, len);
        if (level != 0 and level < 4) {
            var cipher: HostCipher = .init(key);
            try ack_first.authenticate(&cipher, &buffer, &own, counter, @intCast(level), len);
        }
        const phr = ack_first.close(&buffer, len, @intCast(level));
        try t.expectEqual(shared_ack.len + Radio.fcs_len, phr);
        try t.expectEqualSlices(u8, expected[0..shared_ack.len], buffer[ack_first.phr_at + 1 ..][0..shared_ack.len]);
        try t.expectEqualSlices(u8, &.{ 0, 0 }, buffer[ack_first.phr_at + 1 + shared_ack.len ..][0..2]);
        built_count += 1;
    };
    try t.expect(built_count > 1_000);
}

test "an empty entry matches no address, an all-zero one included" {
    if (!core.enhanced) return error.SkipZigTest;
    const zero: ack_first.Address = .read(&@as([8]u8, @splat(0)), 8);
    var table: ack_first.Extended = .{};
    try t.expectEqual(null, table.find(zero));
    table.set(3, &@splat(0));
    try t.expectEqual(3, table.find(zero));
    table.set(3, null);
    try t.expectEqual(null, table.find(zero));
    const other = hex("0102030405060708");
    table.set(15, &other);
    try t.expectEqual(15, table.find(.read(&other, 8)));
}
