//! Self-test of the IEEE 802.15.4 driver on two boards. This image runs on the
//! XIAO MG24 and leads. A XIAO nRF52840 with the image of
//! examples/nordic/nrf5x/src/selftest/ieee802154_mg24_peer.zig sends what the
//! trials need, and reports what was on the air.
//!
//! A trial starts with a task frame, whose SFD is time zero on both boards. Each
//! board then does its half of the case (ieee802154_selftest/cases.zig), and this
//! image fetches the peer's report and judges (ieee802154_selftest/judge.zig).
//! Frames that get lost on the air repeat a trial. Every wait here ends by
//! `hal.time`. The README has how to run it, and
//! docs/design/efr32-ieee802154.md what each part is for.
const std = @import("std");
const mz = @import("microzig");
const selftest = @import("selftest.zig");
const plan = @import("ieee802154_selftest/plan.zig");
const running = @import("ieee802154_selftest/runner.zig");
const options = @import("selftest_options");
const time = mz.hal.time;
const radioaes = mz.hal.radioaes;
const Interface = mz.drivers.base.IEEE802154_Radio;
const protocol = plan.protocol;
const cases = plan.cases;
const judge = plan.judge;
const Case = cases.Case;
const Local = judge.Local;
const Message = protocol.Message;
const Request = running.Request;

pub const microzig_options: mz.Options = .{ .hal = .{
    .radio = .{},
    .ieee802154_enhanced = true,
    .claims = &.{radioaes.resources()},
} };
pub const panic = mz.panic;

comptime {
    mz.export_startup();
}

const injection = @import("ieee802154_selftest/injection.zig").Wrapper(mz.hal.radio.rail_calls, mz.hal.radio.rail.calls(true), struct {
    pub const cycles = mz.hal.clocks.cycles;
    pub const cycles_per_us = mz.hal.clocks.rates.cpu / std.time.us_per_s;
});
const Driver = mz.hal.radio.ieee802154.Radio(mz.drivers, injection.calls, true, .{ .rx_slots = cases.rx_slots });
var driver: Driver = undefined;

/// Null runs them all.
const only: ?cases.Part = if (options.part.len == 0)
    null
else
    std.meta.stringToEnum(cases.Part, options.part) orelse
        @compileError("There is no part '" ++ options.part ++ "' in src/ieee802154_selftest/cases.zig");

const name = "ieee802154_selftest";
const channel = protocol.channel;

/// For the runner.
const host = struct {
    pub const Cipher = struct {
        key: [16]u8,

        pub fn encrypt(self: *const Cipher, output: *[16]u8, input: *const [16]u8) radioaes.Error!void {
            return radioaes.encrypt_block(&self.key, input, output);
        }
    };

    /// The driver's `now_us` without its mask.
    pub fn now() u64 {
        return time.get_time_since_boot() +% clock_offset();
    }

    /// From `hal.time` to the driver's clock.
    pub fn clock_offset() u64 {
        return Driver.chip.clock.offset;
    }
};
const now = host.now;

/// The peer turns to its next task that long after the window.
const report_after_us = 1_500;
const answer_us = 25_000;
const fetches = 12;
const hello_period_us = 100_000;
const complain_period_us = 5_000_000;
/// A peer that was there and is gone.
const absence_limit_us = 30_000_000;
/// Trials in a row without a report, before the peer is looked for.
const silent_trials = 4;
const shown_failures = 8;
/// Trials with nothing else wrong than a section or callback that was too long.
const shown_long = 2;

const Bench = struct {
    radio: Interface,
    nonce: u32,
    session: u16 = 0,
    trial: u16 = 0,
    counters: judge.Session = .{},
    /// Faults and refused calls outside the window of a trial.
    problems: u32 = 0,
    resting: bool = false,
    /// The driver has a control frame, and owes one terminal for it.
    sending: bool = false,
    sent: ?Interface.TxStatus = null,
    sent_at: u64 = 0,

    fn start(self: *Bench) !void {
        try running.set_up(self.radio);
        self.rest();
        if (self.problems != 0) return error.Refused;
    }

    // Control frames

    /// Asks once for a session, and says whether the peer has answered.
    fn hello(self: *Bench) bool {
        const began = now();
        if (self.send(&.{ .hello = self.nonce }) == null) return false;
        while (self.hear(began + hello_period_us)) |message| switch (message) {
            .welcome => |welcome| if (welcome.nonce == self.nonce) {
                self.session = welcome.session;
                return true;
            },
            else => {},
        };
        return false;
    }

    /// Until the peer answers, or false after the limit.
    fn meet(self: *Bench, limit_us: ?u64) bool {
        const began = now();
        var complain_at = began + complain_period_us;
        while (!self.hello()) {
            const at = now();
            if (limit_us) |limit| if (at - began >= limit) return false;
            if (at < complain_at) continue;
            complain_at = at + complain_period_us;
            selftest.print(name ++ ": FAIL (peer not heard, waiting)\r\n", .{});
        }
        return true;
    }

    /// Returns the end of its SFD.
    fn send(self: *Bench, message: *const Message) ?u64 {
        var bytes: [protocol.max_frame_len]u8 = undefined;
        const len = message.encode(.dut, .peer, &bytes);
        if (!self.insist(.{ .transmit = &.{ .bytes = bytes[0..len], .channel = channel, .max_frame_retries = 0 } })) return null;
        self.sent = null;
        self.sending = true;
        defer self.sending = false;
        const began = now();
        while (self.sent == null and now() - began < running.terminal_limit_us) self.wait();
        if (self.sent == null) self.problem("control frame", error.NoTerminal);
        return if (self.sent == .sent) self.sent_at else null;
    }

    /// The next control frame. Valid until the next `poll`.
    fn hear(self: *Bench, deadline: u64) ?Message {
        while (now() < deadline) {
            var message: ?Message = null;
            if (self.poll(&message)) if (message) |heard| return heard;
        }
        return null;
    }

    fn fetch(self: *Bench) ?protocol.Report {
        var collector: protocol.Collector = .{ .session = self.session, .trial = self.trial };
        for (0..fetches) |_| {
            _ = self.send(&.{ .fetch = .{ .session = self.session, .trial = self.trial, .part = collector.next } }) orelse continue;
            const deadline = now() + answer_us;
            while (self.hear(deadline)) |message| {
                if (collector.take(&message)) break;
                if (message == .unknown and message.unknown.session == self.session and message.unknown.trial == self.trial) {
                    // It has missed the task, or a reset has made it forget the session.
                    _ = self.hello();
                    return null;
                }
            }
            if (collector.finished()) return collector.result();
        }
        return null;
    }

    /// Whether the peer has the outcome in its log.
    fn tell(self: *Bench, outcome: protocol.Outcome) bool {
        for (0..fetches) |_| {
            _ = self.send(&.{ .outcome = .{ .session = self.session, .outcome = outcome } }) orelse continue;
            const deadline = now() + answer_us;
            while (self.hear(deadline)) |message| switch (message) {
                .outcome_noted => |noted| if (noted.part == outcome.part) return true,
                // A reset has made it forget the session.
                .unknown => {
                    _ = self.hello();
                    break;
                },
                else => {},
            };
        }
        return false;
    }

    // Events

    /// Takes one event between trials, or false if there is none.
    fn poll(self: *Bench, message: *?Message) bool {
        switch (self.radio.poll() orelse return false) {
            .rx => |*frame| if (frame.fcs_ok) {
                message.* = Message.decode(frame.bytes, .peer, .dut);
            },
            .tx_done => |done| {
                if (!self.sending or self.sent != null) self.problem("terminal without a request", done.status);
                self.sent = done.status;
                self.sent_at = done.timestamp_us orelse 0;
            },
            .fault => |fault| {
                self.problem("fault outside a trial", fault.reason);
                self.sent = .failed;
                if (!self.resting) self.rest();
            },
            else => {},
        }
        return true;
    }

    /// Takes an event that nobody needs.
    pub fn wait(self: *Bench) void {
        var ignored: ?Message = null;
        _ = self.poll(&ignored);
    }

    // Calls

    /// A refusal here is a failure of the run.
    fn insist(self: *Bench, request: Request) bool {
        running.insist(self.radio, &request, self, now) catch |failure| {
            self.problem(@tagName(request), failure);
            return false;
        };
        return true;
    }

    fn problem(self: *Bench, what: []const u8, reason: anytype) void {
        self.problems += 1;
        if (self.problems <= shown_failures) selftest.print(name ++ ": {s}: {t}\r\n", .{ what, reason });
    }

    // Trials

    fn rest(self: *Bench) void {
        self.resting = true;
        defer self.resting = false;
        running.rest(self.radio, self, now) catch |failure| self.problem("rest", failure);
    }

    /// False if the task did not go out.
    fn run(self: *Bench, case: *const Case, local: *Local) bool {
        self.trial +%= 1;
        running.set_all(self.radio, &case.setup) catch |failure| self.problem("settings", failure);
        const origin = self.send(&.{ .task = .{ .session = self.session, .trial = self.trial, .script = case.script } }) orelse return false;
        const impossible = driver.impossible_events;
        runner.run(self.radio, case, origin, local);
        local.impossible_events = driver.impossible_events -% impossible;
        const report_at = origin + case.script.window + report_after_us;
        self.rest();
        while (now() < report_at) self.wait();
        return true;
    }
};

var bench: Bench = undefined;
var runner: running.Runner(injection, host) = undefined;
var local_store: Local = .{};

const Total = struct { trials: u32 = 0, failures: u32 = 0, parts: u32 = 0 };

pub fn main() void {
    selftest.reopen_console();
    driver.init() catch |failure| return stop("init", failure);
    // Differs from the nonce before a reset, so the peer drops the old session.
    var nonce: [4]u8 = undefined;
    if (!injection.entropy(&nonce)) return stop("entropy", error.Refused);
    bench = .{ .radio = driver.ieee802154_radio(), .nonce = std.mem.readInt(u32, &nonce, .little) };
    bench.start() catch |failure| return stop("start", failure);
    selftest.print(name ++ ": channel {d}, {s}\r\n", .{ channel, if (only) |part| @tagName(part) else "all parts" });

    _ = bench.meet(null);
    // It measures the masked sections, and a debugger that detaches after the reset
    // stops it.
    mz.hal.clocks.start_cycle_counter();
    selftest.print(name ++ ": peer found, session 0x{x:0>4}\r\n", .{bench.session});
    var total: Total = .{};
    var results: selftest.Results = .{};
    const began = now();
    for (std.enums.values(cases.Part)) |part| {
        if (only != null and part != only) continue;
        const there = run_part(part, &total, &results);
        if (!there) {
            results.failures.add("peer lost");
            break;
        }
    }
    const passed = results.failures.passed();
    selftest.print(name ++ ": {d} parts, {d} trials, {d} failed, {d} s {s}\r\n", .{
        total.parts, total.trials, total.failures, (now() - began) / std.time.us_per_s, if (passed) "PASS" else "FAIL",
    });
    tell(.{ .part = protocol.Outcome.whole, .passed = passed, .trials = narrow(total.trials), .failures = narrow(total.failures) });
    bench.radio.disable() catch |failure| selftest.print(name ++ ": disable: {t}\r\n", .{failure});
    results.repeat(name);
}

/// The peer only repeats the outcome, which does not depend on it.
fn tell(outcome: protocol.Outcome) void {
    const what = if (std.enums.fromInt(cases.Part, outcome.part)) |part| @tagName(part) else "all";
    selftest.print("  {s}: {s} by the peer\r\n", .{ what, if (bench.tell(outcome)) "confirmed" else "not confirmed" });
}

fn narrow(count: u32) u16 {
    return std.math.lossyCast(u16, count);
}

/// False if the peer is gone.
fn run_part(part: cases.Part, total: *Total, results: *selftest.Results) bool {
    const count = cases.count(part);
    const began = now();
    var tally: judge.Tally = .{};
    var longest_mask: cases.Times = .initFill(0);
    var longest_callback: u32 = 0;
    var busy: u32 = 0;
    var shown: u32 = 0;
    var silent: u32 = 0;
    var there = true;
    bench.problems = 0;
    var index: u32 = 0;
    while (index < count and there) : (index += 1) {
        const case = cases.case(part, index);
        busy += @intFromBool(case.is_busy());
        while (true) {
            const local = &local_store;
            local.* = .{};
            const ran = bench.run(&case, local);
            const report = if (ran) bench.fetch() else null;
            const judgement: judge.Judgement = if (ran)
                judge.judge(&case, local, if (report) |*heard| heard else null, &bench.counters)
            else
                .{ .verdict = .{ .lost = .task } };
            if (case.expect.long_mask == null) for (std.enums.values(cases.Section)) |section|
                longest_mask.set(section, @max(longest_mask.get(section), local.longest_mask_us.get(section)));
            longest_callback = @max(longest_callback, local.longest_callback_us);
            const next = tally.add(&case, &judgement);
            const show = switch (judgement.verdict) {
                .pass => false,
                .lost => next == .done,
                .fail => |reason| reason != case.expect.provoke,
            };
            const long = judgement.long_mask or judgement.long_callback;
            if (long and !show and tally.long_masks + tally.long_callbacks <= shown_long) explain(part, index, &case, &judgement, local);
            if (show) {
                shown += 1;
                if (shown <= shown_failures) explain(part, index, &case, &judgement, local);
            }
            silent = if (report == null) silent + 1 else 0;
            if (silent >= silent_trials) {
                silent = 0;
                there = bench.meet(absence_limit_us);
            }
            if (next == .done or !there) break;
        }
    }

    const crowded = 2 * busy > count;
    const passed = tally.passed(count, crowded) and bench.problems == 0;
    selftest.print("{t}: {d} trials, {d} failed, {d} repeated, {d} given up", .{ part, tally.trials, tally.failures, tally.repeats, tally.given_up });
    if (tally.controls != 0) selftest.print(", control broke {d} of {d}", .{ tally.provoked, tally.controls });
    for ([_][]const u8{ "cancels", "aborts" }, tally.optional, tally.acted) |what, trials, acted|
        if (trials != 0) selftest.print(", {d} of {d} {s} delayed", .{ acted, trials, what });
    if (bench.problems != 0) selftest.print(", {d} problems between trials", .{bench.problems});
    show_range("good at", tally.good, "");
    show_range("not good at", tally.other, "");
    show_range("late by", tally.lateness, " us");
    show_range("ACK after", tally.ack_delay, " us");
    show_range("unseen before close", tally.unseen, " us");
    show_range("stop", tally.stop_us, " us");
    show_range("CSL off by", tally.csl_error, " us");
    show_range("ACK weaker by", tally.power_step, " dB");
    show_range("level", tally.level, " dBm");
    for ([_][]const u8{ "mask", "mask at a start" }, std.enums.values(cases.Section)) |what, section|
        if (longest_mask.get(section) != 0) selftest.print(", {s} {d} us", .{ what, longest_mask.get(section) });
    if (longest_callback != 0) selftest.print(", callback {d} us", .{longest_callback});
    if (tally.long_masks != 0) selftest.print(", mask too long {d} times", .{tally.long_masks});
    if (tally.long_callbacks != 0) selftest.print(", callback too long {d} times", .{tally.long_callbacks});
    for (judge.Tally.causes, tally.lost) |what, times| if (times != 0) selftest.print(", no result by {s} {d}", .{ what, times });
    if (tally.exceeded(crowded)) |loss| selftest.print(", too many by {t}", .{loss});
    selftest.print(", {d} s {s}\r\n", .{ (now() - began) / std.time.us_per_s, if (passed) "PASS" else "FAIL" });

    total.parts += 1;
    total.trials += tally.trials;
    total.failures += tally.failures + tally.given_up;
    if (!passed) results.failures.add(@tagName(part));
    if (there) tell(.{
        .part = @backingInt(part),
        .passed = passed,
        .trials = narrow(tally.trials),
        .failures = narrow(tally.failures + tally.given_up),
    });
    return there;
}

fn show_range(comptime what: []const u8, range: judge.Range, comptime unit: []const u8) void {
    if (range.is_empty()) return;
    selftest.print(", " ++ what ++ " {d}..{d}" ++ unit, .{ range.min, range.max });
}

fn explain(part: cases.Part, index: u32, case: *const Case, judgement: *const judge.Judgement, local: *const Local) void {
    selftest.print("  {t} {d}", .{ part, index });
    if (case.value) |value| selftest.print(" at {d}", .{value});
    switch (judgement.verdict) {
        .pass => {},
        .lost => |loss| selftest.print(": no result by {t}", .{loss}),
        .fail => |reason| selftest.print(": {t}", .{reason}),
    }
    for (local.done) |done| if (done) |end| selftest.print(", {t} at {?d}", .{ end.status, end.at });
    for (local.rx[0..local.rx_count]) |rx| selftest.print(", rx {?d} at {?d}{s}", .{ rx.sequence, rx.at, if (rx.ack_sent) " ACKed" else "" });
    if (local.closed_at) |at| selftest.print(", closed at {?d}..{d}", .{ local.closing_at, at });
    if (local.injected_at) |at| selftest.print(", {t} at {d}", .{ case.injection.kind, at });
    if (local.level) |level| selftest.print(", level {d}", .{level});
    if (local.reason) |reason| selftest.print(", fault {t}", .{reason});
    for (local.calls) |called| if (called) |call| {
        if (call.failure) |failure| selftest.print(", call {t}", .{failure});
        selftest.print(", call {d}..{d}", .{ call.before, call.after });
    };
    const masks = &local.longest_mask_us;
    selftest.print(", mask {d} us and {d} us at a start{s}, callback {d} us{s}\r\n", .{
        masks.get(.beside),        masks.get(.start),                                if (judgement.long_mask) " too long" else "",
        local.longest_callback_us, if (judgement.long_callback) " too long" else "",
    });
}

fn stop(comptime step: []const u8, failure: anyerror) void {
    while (true) {
        selftest.print(name ++ ": FAIL (" ++ step ++ ": {t})\r\n", .{failure});
        time.sleep_us(complain_period_us);
    }
}
